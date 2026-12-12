//! T23 — the conversational search. Claude (the user's subscription, `claude -p`, never the paid API) talks
//! with the user and looks things up itself through three read-only tools served here over MCP (stdio JSON-RPC):
//! `search_files` (catalogs of every disk, unplugged ones too), `list_folder`, `media_info`.
//! The tools never change a file: actions stay behind a button in the window.

use crate::assistant::{self, Plan};
use crate::index::{self, Hit};
use crate::projects::{self, Project};
use crate::{media, space};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};

/// Rows a tool hands Claude at most: enough to judge, small enough to stay cheap.
pub const MAX_ROWS: usize = 60;
/// How many hits the summary (disks, types, folders) is counted over.
const SUMMARY_SCAN: usize = 20_000;

// MARK: arguments → plan

/// Tool arguments → a plan. `text` (plain words, the way the user types them) goes through the rule layer first,
/// so dates, kinds, sizes, disks and #projects come out exact; any explicit field then overrides it.
pub fn plan_from_args(args: &Value) -> Plan {
    let list = projects::for_filter();
    plan_from_args_with(args, &list)
}

pub fn plan_from_args_with(args: &Value, list: &[Project]) -> Plan {
    let text = args.get("text").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let base = if text.is_empty() {
        Plan::default()
    } else {
        let (today, _) = assistant::local_today();
        assistant::understand_p(&text, today, &assistant::disk_names(), list)
    };
    let mut v = serde_json::to_value(&base).unwrap_or(json!({}));
    if let (Some(dst), Some(src)) = (v.as_object_mut(), args.as_object()) {
        for (k, val) in src {
            if matches!(k.as_str(), "text" | "limit" | "chips") || val.is_null() {
                continue;
            }
            // An empty field from Claude means «not said», not «clear what the words gave».
            let empty = val.as_str() == Some("") || val.as_array().is_some_and(|a| a.is_empty()) || val.as_f64() == Some(0.0);
            if empty && dst.get(k).is_some_and(|d| !d.is_null()) {
                continue;
            }
            dst.insert(k.clone(), val.clone());
        }
    }
    let mut p: Plan = serde_json::from_value(v).unwrap_or(base);
    // Words: Claude's own list replaces the rule layer's only when given.
    p.words.retain(|w| !w.trim().is_empty());
    p
}

// MARK: tools

fn gb(b: u64) -> String {
    let g = b as f64 / 1_073_741_824.0;
    if g >= 1.0 {
        format!("{:.1} ГБ", g).replace('.', ",")
    } else {
        format!("{:.0} МБ", (b as f64 / 1_048_576.0).max(if b > 0 { 1.0 } else { 0.0 }))
    }
}

fn day(t: i64) -> String {
    let z = (t + assistant::local_today().1).div_euclid(86400);
    let d = assistant::civil_from_days(z);
    format!("{}-{:02}-{:02}", d.0, d.1, d.2)
}

/// Which disks are plugged in now (any of the catalog's top folders exists).
pub fn online_map() -> HashMap<String, bool> {
    index::catalogs()
        .iter()
        .map(|c| {
            let a = c.space();
            let on = a.roots.iter().any(|&r| Path::new(&c.nodes[r as usize].name).exists());
            (c.uuid.clone(), on)
        })
        .collect()
}

fn media_line(m: &media::MediaInfo) -> String {
    if m.kind != "video" && m.kind != "audio" {
        return String::new();
    }
    let mut s = Vec::new();
    if m.width > 0 {
        let short = m.width.min(m.height);
        let tag = if short >= 2160 { "4K".to_string() } else if short >= 1440 { "2.7K".into() } else if short >= 1080 { "FullHD".into() } else { format!("{}p", short) };
        s.push(format!("{tag} {}x{}", m.width, m.height));
    }
    if m.fps > 0.0 {
        s.push(format!("{}fps", (m.fps * 100.0).round() / 100.0));
    }
    if m.duration > 0.0 {
        s.push(assistant::dur(m.duration));
    }
    if !m.codec.is_empty() {
        s.push(m.codec.clone());
    }
    if !m.hdr.is_empty() {
        s.push(m.hdr.clone());
    }
    s.join(" ")
}

fn row(h: &Hit, on: bool, m: Option<&media::MediaInfo>) -> String {
    let size = if h.is_dir { "тека".to_string() } else { gb(h.size) };
    let where_ = if on { h.volume.clone() } else { format!("{} (у шухляді)", h.volume) };
    let media = m.map(media_line).filter(|s| !s.is_empty()).map(|s| format!(" | {s}")).unwrap_or_default();
    format!("{size} | {} | {where_}{media} | {}", day(h.mtime), h.path)
}

/// `search_files`: the plan as understood, a summary over everything found and up to `limit` rows.
pub fn tool_search(args: &Value) -> String {
    let list = projects::for_filter();
    let plan = plan_from_args_with(args, &list);
    let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(30).clamp(1, MAX_ROWS as u64) as usize;
    search_text(plan, limit, &list)
}

pub fn search_text(plan: Plan, limit: usize, list: &[Project]) -> String {
    let a = assistant::run_with(plan, SUMMARY_SCAN, list);
    let on = online_map();
    let mut out = String::new();
    let chips: Vec<String> = a.plan.chips.iter().map(|(k, v)| format!("{k}: {v}")).collect();
    out += &format!("Зрозумів: {}\n", chips.join(" · "));
    let hits = &a.results.hits;
    if a.results.total == 0 {
        out += "Нічого не знайдено. Спробуй інші слова (синонім, англійською, коротша основа), ширші дати або без фільтра.\n";
        return out;
    }
    out += &format!(
        "Знайдено {}{}. Показано {} ({}).\n",
        a.results.total,
        if a.results.total > hits.len() { format!(" (зведення — по перших {})", hits.len()) } else { String::new() },
        limit.min(hits.len()),
        match a.plan.sort.as_str() { "size" => "найбільші спершу", "oldest" => "найстаріші спершу", "name" => "за назвою", "duration" => "найдовші спершу", _ => "найкращий збіг, далі найновіші" }
    );
    // Summary: disks, types, folders.
    let mut disks: Vec<(String, usize, u64, bool)> = Vec::new();
    let mut exts: HashMap<String, (usize, u64)> = HashMap::new();
    let mut dirs: HashMap<String, (usize, u64)> = HashMap::new();
    for h in hits {
        let o = *on.get(&h.uuid).unwrap_or(&false);
        match disks.iter_mut().find(|d| d.0 == h.volume) {
            Some(d) => { d.1 += 1; d.2 += h.size; }
            None => disks.push((h.volume.clone(), 1, h.size, o)),
        }
        let e = if h.is_dir { "теки".to_string() } else { h.name.rsplit_once('.').map(|x| format!(".{}", x.1.to_lowercase())).unwrap_or_else(|| "без розширення".into()) };
        let x = exts.entry(e).or_default();
        x.0 += 1;
        x.1 += h.size;
        let parent = h.path.rsplit_once('/').map(|x| x.0.to_string()).unwrap_or_default();
        let x = dirs.entry(parent).or_default();
        x.0 += 1;
        x.1 += h.size;
    }
    let total: u64 = hits.iter().map(|h| h.size).sum();
    out += &format!("Разом {}. Диски: {}\n", gb(total), disks.iter().map(|d| format!("{} {} шт · {}{}", d.0, d.1, gb(d.2), if d.3 { "" } else { " (у шухляді)" })).collect::<Vec<_>>().join("; "));
    let mut ex: Vec<_> = exts.into_iter().collect();
    ex.sort_by_key(|e| std::cmp::Reverse(e.1.0));
    out += &format!("Типи: {}\n", ex.iter().take(8).map(|(e, (n, s))| format!("{e} {n} ({})", gb(*s))).collect::<Vec<_>>().join(", "));
    let mut dl: Vec<_> = dirs.into_iter().collect();
    dl.sort_by_key(|e| std::cmp::Reverse(e.1.0));
    out += "Теки, де найбільше:\n";
    for (d, (n, s)) in dl.iter().take(6) {
        out += &format!("  {n} шт · {} — {d}\n", gb(*s));
    }
    // Rows, with media data for video/audio (cache, or ffprobe for plugged-in disks).
    let shown: Vec<&Hit> = hits.iter().take(limit).collect();
    let av: Vec<usize> = (0..shown.len())
        .filter(|&i| {
            let n = shown[i].name.to_lowercase();
            let e = n.rsplit_once('.').map(|x| x.1).unwrap_or("");
            !shown[i].is_dir && (assistant::VIDEO.contains(&e) || assistant::AUDIO.contains(&e))
        })
        .collect();
    let infos = media::known(&av.iter().map(|&i| PathBuf::from(&shown[i].path)).collect::<Vec<_>>());
    let mut by: HashMap<usize, media::MediaInfo> = HashMap::new();
    for (i, m) in av.into_iter().zip(infos) {
        if let Some(m) = m {
            by.insert(i, m);
        }
    }
    out += "Файли (розмір | дата зміни | диск | медіа | шлях):\n";
    for (i, h) in shown.iter().enumerate() {
        out += &row(h, *on.get(&h.uuid).unwrap_or(&false), by.get(&i));
        out.push('\n');
    }
    out
}

/// `list_folder`: what a folder holds, from the catalog (works for unplugged disks too), biggest first.
pub fn tool_list(args: &Value) -> String {
    let path = args.get("path").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(40).clamp(1, MAX_ROWS as u64) as usize;
    if path.is_empty() {
        return "Потрібен path — повний шлях теки.".into();
    }
    let on = online_map();
    for c in index::catalogs() {
        if space::find(&c, &path).is_none() {
            continue;
        }
        let Ok(t) = space::tree(&c, &path, limit) else { continue };
        let o = *on.get(&c.uuid).unwrap_or(&false);
        let mut out = format!(
            "{} — {} · {} файлів · диск {}{} (каталог від {})\n",
            t.path, gb(t.size), t.files, c.name, if o { "" } else { " (у шухляді)" }, day(c.scanned_at)
        );
        for it in &t.children {
            if it.is_dir {
                out += &format!("  [тека] {} — {} · {} файлів · новіше {}\n", it.name, gb(it.size), it.files, day(it.mtime));
            } else {
                out += &format!("  {} — {} · {}\n", it.name, gb(it.size), day(it.mtime));
            }
        }
        if t.rest_count > 0 {
            out += &format!("  …і ще {} ({})\n", t.rest_count, gb(t.rest_size));
        }
        return out;
    }
    format!("Теки «{path}» нема в жодному каталозі. Перевір шлях (search_files з kind \"folder\" знайде теку за назвою).")
}

/// `media_info`: duration, frame, fps, codec, audio for up to 20 files.
pub fn tool_media(args: &Value) -> String {
    let paths: Vec<PathBuf> = args
        .get("paths")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).take(20).map(PathBuf::from).collect())
        .unwrap_or_default();
    if paths.is_empty() {
        return "Потрібен paths — масив повних шляхів (до 20).".into();
    }
    let infos = media::known(&paths);
    let mut out = String::new();
    for (p, m) in paths.iter().zip(infos) {
        match m {
            Some(m) => {
                let mut l = media_line(&m);
                if !m.audio.is_empty() {
                    l += &format!(" · звук {}", m.audio);
                }
                if m.bitrate > 0 {
                    l += &format!(" · {} Мбіт/с", m.bitrate / 1_000_000);
                }
                out += &format!("{} — {}\n", p.display(), if l.is_empty() { m.kind.clone() } else { l });
            }
            None => out += &format!("{} — невідомо (диск у шухляді й файл ще не перевіряли, або це не медіа)\n", p.display()),
        }
    }
    out
}

// MARK: prompt and final answer

/// The system prompt for Claude: who it is, today, disks, projects, how to search, how to answer.
pub fn system_prompt() -> String {
    let (today, _) = assistant::local_today();
    let on = online_map();
    let disks: Vec<String> = index::status()
        .into_iter()
        .filter(|s| !s.name.is_empty() && s.files > 1)
        .map(|s| format!("{} ({} об'єктів, {})", s.name, s.files, if *on.get(&s.uuid).unwrap_or(&false) { "підключено" } else { "у шухляді — лише каталог" }))
        .collect();
    let projects: Vec<String> = projects::for_filter().into_iter().map(|p| p.name).take(80).collect();
    format!(
        r#"Ти — помічник пошуку файлового менеджера Rustlift на Маці користувача. Говориш українською, коротко й по-людськи, як уважний колега.
Сьогодні {}-{:02}-{:02}. Диски: {}.
Проєкти (теки клієнтів): {}.

Шукаєш ЛИШЕ інструментами: search_files (каталоги всіх дисків, і відключених), list_folder (що в теці), media_info (тривалість, кадр, fps, кодек). Файлів не змінюєш і не обіцяєш змінити: дії (зібрати в теку, перенести, відкрити) користувач робить кнопкою після твоєї відповіді.

Як шукати:
1. Почни з search_files. У "text" клади запит звичайними словами (ядро саме розбере дати, вид, розмір, диск, проєкт: «дрони вересень», «відео альфатех >2гб»). Окремі поля — лише щоб уточнити.
2. Читай зведення (диски, типи, теки). Нуль або сміття — пробуй інакше: синонім, англійською (дрон → drone, dji; рахунок → invoice), коротша основа слова, без зайвого слова, ширші дати, kind без слів, проєкт замість слова. Типові назви з камер: DJI_0001.MP4, C0001.MP4, GX010001.MP4; рендери часто в теках render, !RENDER, _RENDERS.
3. Не більше 4 викликів на відповідь. Знайшов — зупиняйся.
4. Повідомлення користувача може починатися з [Зараз у вікні: …] — це те, що він бачить (він міг звузити список сам). «Ці», «їх», «а тепер…» — про цей список.

Наприкінці відповідай ЛИШЕ одним JSON без ``` і без тексту довкола:
{{"reply":"1–3 речення: що знайшов, скільки, де, що важливо (у шухляді, найбільше, найсвіжіше); не перелічуй усі файли","show":{{аргументи search_files для списку у вікні або null}},"action":"show | collect_copy | collect_move | open","folder_name":"назва нової теки для collect_* (коротко, через _), інакше \"\"","suggestions":["2–3 короткі наступні кроки, до 4 слів кожен: «Лише 4K», «Найбільші спершу», «Склади в теку для монтажу»"]}}
"show" — саме той пошук, результати якого користувач має побачити праворуч. Питання не про файли або нічого не знайшлося — "show": null і чесна відповідь у "reply"."#,
        today.0,
        today.1,
        today.2,
        if disks.is_empty() { "—".into() } else { disks.join("; ") },
        if projects.is_empty() { "—".into() } else { projects.join("; ") },
    )
}

#[derive(Serialize, Deserialize, Default, Debug, Clone, PartialEq)]
pub struct Final {
    pub reply: String,
    /// search_files arguments for the list on the right; None = keep what is shown.
    pub show: Option<Value>,
    pub action: String,
    pub folder_name: String,
    pub suggestions: Vec<String>,
    /// False when Claude didn't answer with the JSON: `reply` then holds its plain text.
    pub structured: bool,
}

/// Reads Claude's last message: the JSON it was asked for, or plain text when it forgot.
pub fn parse_final(text: &str) -> Final {
    let t = text.trim();
    let mut out = Final::default();
    let json = t.find('{').zip(t.rfind('}')).filter(|(a, b)| a < b).and_then(|(a, b)| serde_json::from_str::<Value>(&t[a..=b]).ok());
    if let Some(v) = json.filter(|v| v.get("reply").is_some() || v.get("show").is_some()) {
        out.structured = true;
        out.reply = v.get("reply").and_then(Value::as_str).unwrap_or("").trim().to_string();
        out.show = v.get("show").filter(|s| s.is_object()).cloned();
        out.action = v.get("action").and_then(Value::as_str).unwrap_or("").to_string();
        if !matches!(out.action.as_str(), "collect_copy" | "collect_move" | "open") {
            out.action.clear();
        }
        out.folder_name = v.get("folder_name").and_then(Value::as_str).unwrap_or("").replace('/', "_").trim().to_string();
        if out.action.starts_with("collect") && out.folder_name.is_empty() {
            out.folder_name = "Зібране".into();
        }
        out.suggestions = v
            .get("suggestions")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(|s| s.trim().to_string()).filter(|s| !s.is_empty() && s.chars().count() <= 40).take(3).collect())
            .unwrap_or_default();
        // The JSON's text before it (if any) is lost on purpose: the reply field is the answer.
    } else {
        out.reply = t.trim_matches('`').trim().to_string();
    }
    out
}

/// The list to show for a final answer: its `show`, with the action folded in.
pub fn show_plan(f: &Final) -> Option<Plan> {
    let mut v = f.show.clone()?;
    if let Some(o) = v.as_object_mut()
        && !f.action.is_empty()
    {
        o.insert("action".into(), json!(f.action));
        o.insert("folder_name".into(), json!(f.folder_name));
    }
    Some(plan_from_args(&v))
}

// MARK: MCP over stdio

pub fn tools_list() -> Value {
    let plan_props = json!({
        "text": {"type": "string", "description": "Запит звичайними словами, як у рядку пошуку: «дрони з весілля за вересень», «відео альфатех >2гб», «#подорож рендери». Ядро саме розбере вид, дати, розмір, диск, проєкт."},
        "words": {"type": "array", "items": {"type": "string"}, "description": "Слова, що мають бути в назві файлу або теки на шляху (основа слова: «дрон», не «дронів»; розширення з крапкою «.mov»). Замінює слова з text."},
        "kind": {"type": "string", "enum": ["", "video", "photo", "audio", "docs", "pdf", "table", "slides", "design", "renders", "archive", "davinci", "blender", "folder"]},
        "date_from": {"type": "string", "description": "РРРР-ММ-ДД, дата зміни файлу"},
        "date_to": {"type": "string", "description": "РРРР-ММ-ДД"},
        "min_size_mb": {"type": "number"},
        "max_size_mb": {"type": "number"},
        "disk": {"type": "string", "description": "Назва диска, лише якщо треба саме його"},
        "projects": {"type": "array", "items": {"type": "string"}, "description": "Назви проєктів зі списку"},
        "under": {"type": "array", "items": {"type": "string"}, "description": "Шукати лише всередині цих тек (повні шляхи)"},
        "exclude": {"type": "array", "items": {"type": "string"}, "description": "Відкинути, якщо слово є в назві чи теці: «draft», «proxy»"},
        "sort": {"type": "string", "enum": ["", "size", "newest", "oldest", "name", "duration"]},
        "min_duration_s": {"type": "number", "description": "Лише відео, довші за N секунд"},
        "max_duration_s": {"type": "number"},
        "min_height": {"type": "integer", "description": "Мінімальна менша сторона кадру: 2160 = 4K, 1080 = Full HD"},
        "limit": {"type": "integer", "description": "Скільки рядків показати тобі (до 60, типово 30)"}
    });
    json!({"tools": [
        {"name": "search_files", "description": "Пошук файлів і тек у каталогах усіх дисків користувача, і відключених теж. Повертає, як зрозумів запит, зведення (скільки, які диски, типи, теки) і рядки з розміром, датою, диском і медіаданими.", "inputSchema": {"type": "object", "properties": plan_props}},
        {"name": "list_folder", "description": "Що лежить у теці (з каталогу, працює й для відключених дисків): підтеки з розміром і кількістю файлів, файли, найбільші першими.", "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}, "limit": {"type": "integer"}}, "required": ["path"]}},
        {"name": "media_info", "description": "Тривалість, кадр, fps, кодек, звук для відео й аудіо (до 20 файлів).", "inputSchema": {"type": "object", "properties": {"paths": {"type": "array", "items": {"type": "string"}}}, "required": ["paths"]}}
    ]})
}

pub fn call_tool(name: &str, args: &Value) -> Result<String, String> {
    match name {
        "search_files" => Ok(tool_search(args)),
        "list_folder" => Ok(tool_list(args)),
        "media_info" => Ok(tool_media(args)),
        _ => Err(format!("нема такого інструмента: {name}")),
    }
}

/// One JSON-RPC message in, at most one out.
pub fn handle(msg: &Value) -> Option<Value> {
    let id = msg.get("id").cloned();
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let result = match method {
        "initialize" => {
            let v = msg.pointer("/params/protocolVersion").and_then(Value::as_str).unwrap_or("2025-06-18");
            Ok(json!({"protocolVersion": v, "capabilities": {"tools": {}}, "serverInfo": {"name": "rustlift", "version": "0.23"}}))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(tools_list()),
        "tools/call" => {
            let name = msg.pointer("/params/name").and_then(Value::as_str).unwrap_or("");
            let args = msg.pointer("/params/arguments").cloned().unwrap_or(json!({}));
            Ok(match call_tool(name, &args) {
                Ok(t) => json!({"content": [{"type": "text", "text": t}], "isError": false}),
                Err(e) => json!({"content": [{"type": "text", "text": e}], "isError": true}),
            })
        }
        "resources/list" => Ok(json!({"resources": []})),
        "prompts/list" => Ok(json!({"prompts": []})),
        _ => Err(json!({"code": -32601, "message": format!("method not found: {method}")})),
    };
    let id = id?; // notifications get no answer
    Some(match result {
        Ok(r) => json!({"jsonrpc": "2.0", "id": id, "result": r}),
        Err(e) => json!({"jsonrpc": "2.0", "id": id, "error": e}),
    })
}

/// Serves MCP over newline-delimited JSON-RPC until stdin closes.
pub fn serve(input: impl BufRead, mut output: impl Write) {
    for line in input.lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let reply = match serde_json::from_str::<Value>(&line) {
            Ok(m) => handle(&m),
            Err(e) => Some(json!({"jsonrpc": "2.0", "id": null, "error": {"code": -32700, "message": e.to_string()}})),
        };
        if let Some(r) = reply {
            let _ = writeln!(output, "{r}");
            let _ = output.flush();
        }
    }
}
