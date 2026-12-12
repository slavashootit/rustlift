//! T23: the conversational search — MCP tools over a made-up catalog, new plan fields, instant follow-ups,
//! reading Claude's final answer.
use rlcore::agent;
use rlcore::assistant::{self, Plan, Ymd};
use rlcore::index::{self, Catalog, Node};
use rlcore::media;
use serde_json::{Value, json};
use std::fs;
use std::path::PathBuf;
use std::sync::Once;

const NO: u32 = u32::MAX;
const K: &str = "/Volumes/RLTEST_T23_KINGSTON";
const GB: u64 = 1 << 30;

fn d(parent: u32, name: &str) -> Node { Node { parent, is_dir: true, size: 0, mtime: 1_759_000_000, name: name.into() } }
fn f(parent: u32, name: &str, size: u64, mtime: i64) -> Node { Node { parent, is_dir: false, size, mtime, name: name.into() } }

fn tmp(tag: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("rlt23-{}-{}", tag, std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn setup() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        index::init(&tmp("index"));
        // 2026-09-30 ≈ 1_759_190_400; 2026-11-15 ≈ 1_763_164_800.
        let k = vec![
            d(NO, K),                                                     // 0
            d(0, "PROJECTS"),                                             // 1
            d(1, "Альфатех"),                                              // 2
            d(2, "Дрон 30-09-2026"),                                      // 3
            f(3, "DJI_0001.MP4", 3 * GB, 1_759_230_000),                  // 4: 4K, 2:00
            f(3, "DJI_0002.MP4", GB / 2, 1_759_231_000),                  // 5: 4K, 0:20
            f(3, "DJI_0003.MP4", GB, 1_759_232_000),                      // 6: 1080, 1:30
            d(2, "!RENDER"),                                              // 7
            d(7, "1_DRAFT"),                                              // 8
            f(8, "ролик_дрон_v1.mp4", 200 << 20, 1_763_000_000),          // 9
            d(7, "3_FINAL"),                                              // 10
            f(10, "ролик_дрон_v3.mp4", 400 << 20, 1_763_100_000),         // 11
            d(1, "Стан"),                                                 // 12
            f(12, "дрон_проба.mov", 50 << 20, 1_763_164_800),             // 13
        ];
        index::insert(Catalog::new("T23-K", "RLTEST_T23_KINGSTON", 1_763_200_000, k));
        // Media data known from an earlier probe while the disk was plugged in.
        let cache = tmp("media").join("media-cache.json");
        let info = |name: &str, w: u32, h: u32, dur: f64| {
            let p = format!("{K}/PROJECTS/Альфатех/Дрон 30-09-2026/{name}");
            (p.clone(), json!({"size": 0, "mtime": 0, "info": {"path": p, "kind": "video", "duration": dur, "width": w, "height": h, "fps": 59.94,
                "vfr": false, "codec": "HEVC", "bitrate": 0, "audio": "", "bit_depth": 10, "hdr": "", "error": null}}))
        };
        let mut m = serde_json::Map::new();
        for (p, v) in [info("DJI_0001.MP4", 3840, 2160, 120.0), info("DJI_0002.MP4", 2160, 3840, 20.0), info("DJI_0003.MP4", 1920, 1080, 90.0)] {
            m.insert(p, v);
        }
        fs::write(&cache, serde_json::to_vec(&Value::Object(m)).unwrap()).unwrap();
        media::use_cache_file(&cache);
    });
}

fn plan(args: Value) -> Plan {
    agent::plan_from_args_with(&args, &[])
}

fn names(p: Plan) -> Vec<String> {
    assistant::run_with(p, 100, &[]).results.hits.into_iter().map(|h| h.name).collect()
}

#[test]
fn mcp_handshake_and_tools() {
    setup();
    let init = agent::handle(&json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})).unwrap();
    assert_eq!(init["result"]["protocolVersion"], "2025-06-18");
    assert!(init["result"]["capabilities"]["tools"].is_object());
    assert!(agent::handle(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).is_none(), "notifications get no answer");
    let list = agent::handle(&json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})).unwrap();
    let tools: Vec<&str> = list["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(tools, ["search_files", "list_folder", "media_info"]);
    let bad = agent::handle(&json!({"jsonrpc": "2.0", "id": 3, "method": "nope"})).unwrap();
    assert_eq!(bad["error"]["code"], -32601);
    let unknown = agent::handle(&json!({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "rm", "arguments": {}}})).unwrap();
    assert_eq!(unknown["result"]["isError"], true);

    // The stdio loop: one line in, one line out.
    let input = b"{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n\nnot json\n";
    let mut out = Vec::new();
    agent::serve(&input[..], &mut out);
    let lines: Vec<Value> = String::from_utf8(out).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["id"], 7);
    assert_eq!(lines[1]["error"]["code"], -32700);
}

#[test]
fn search_tool_summary_and_media() {
    setup();
    let t = agent::search_text(plan(json!({"words": ["dji"], "kind": "video"})), 10, &[]);
    assert!(t.contains("Знайдено 3"), "{t}");
    assert!(t.contains("RLTEST_T23_KINGSTON 3 шт · 4,5 ГБ (у шухляді)"), "{t}");
    assert!(t.contains(".mp4 3"), "{t}");
    assert!(t.contains("4K 3840x2160 59.94fps 2:00 HEVC"), "media from the cache, disk unplugged: {t}");
    assert!(t.contains("FullHD 1920x1080"), "{t}");
    let none = agent::search_text(plan(json!({"words": ["немаєтакого"]})), 10, &[]);
    assert!(none.contains("Нічого не знайдено"), "{none}");
    // Through MCP, with plain text the rule layer reads.
    let r = agent::handle(&json!({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
        "params": {"name": "search_files", "arguments": {"words": ["ролик"], "exclude": ["draft"], "limit": 5}}})).unwrap();
    let text = r["result"]["content"][0]["text"].as_str().unwrap();
    assert!(text.contains("ролик_дрон_v3.mp4") && !text.contains("ролик_дрон_v1.mp4"), "{text}");
}

#[test]
fn new_plan_fields_filter_and_sort() {
    setup();
    // exclude: by name or by a folder above («чернетки» → draft).
    let n = names(plan(json!({"words": ["дрон"], "exclude": ["чернетки"]})));
    assert!(n.contains(&"ролик_дрон_v3.mp4".to_string()) && !n.contains(&"ролик_дрон_v1.mp4".to_string()), "{n:?}");
    // max size + sort by size.
    let n = names(plan(json!({"words": ["dji"], "max_size_mb": 1100.0, "sort": "size"})));
    assert_eq!(n, ["DJI_0003.MP4", "DJI_0002.MP4"]);
    let n = names(plan(json!({"words": ["dji"], "sort": "oldest"})));
    assert_eq!(n, ["DJI_0001.MP4", "DJI_0002.MP4", "DJI_0003.MP4"]);
    // under: only inside a folder.
    let n = names(plan(json!({"kind": "video", "under": [format!("{K}/PROJECTS/Стан")]})));
    assert_eq!(n, ["дрон_проба.mov"]);
    // Media: 4K (vertical counts), duration, longest first — from the cache while the disk is unplugged.
    let n = names(plan(json!({"kind": "video", "min_height": 2160})));
    assert_eq!(n.len(), 2, "{n:?}");
    assert!(n.contains(&"DJI_0002.MP4".to_string()), "vertical 4K is 4K: {n:?}");
    let n = names(plan(json!({"kind": "video", "min_duration_s": 60.0, "sort": "duration"})));
    assert_eq!(n, ["DJI_0001.MP4", "DJI_0003.MP4"]);
    let n = names(plan(json!({"kind": "video", "max_duration_s": 30.0})));
    assert_eq!(n, ["DJI_0002.MP4"]);
    // Chips say it.
    let mut p = plan(json!({"kind": "video", "min_height": 2160, "min_duration_s": 60.0, "exclude": ["draft"], "sort": "size", "max_size_mb": 2048.0}));
    assistant::describe(&mut p);
    let chips: Vec<String> = p.chips.iter().map(|(k, v)| format!("{k}: {v}")).collect();
    for want in ["Кадр: 4K і більше", "Тривалість: від 1:00", "Без: draft", "Порядок: найбільші спершу", "Розмір: до 2 ГБ"] {
        assert!(chips.contains(&want.to_string()), "{want} in {chips:?}");
    }
    // Old plans (T4/T8) still parse.
    let old: Plan = serde_json::from_str(r#"{"words":["дрон"],"kind":"video"}"#).unwrap();
    assert_eq!(old.sort, "");
    assert!(!old.has_media_filter());
}

#[test]
fn text_args_go_through_rule_layer() {
    setup();
    let p = plan(json!({"text": "відео за вересень більше 2 гб", "sort": "size"}));
    assert_eq!(p.kind, "video");
    assert!(p.date_from.ends_with("-09-01"), "{}", p.date_from);
    assert_eq!(p.min_size_mb, 2048.0);
    assert_eq!(p.sort, "size");
    // Empty fields from Claude don't wipe what the words gave.
    let p = plan(json!({"text": "відео за вересень", "kind": "", "date_from": "", "words": []}));
    assert_eq!(p.kind, "video");
    assert!(!p.date_from.is_empty());
}

#[test]
fn list_folder_works_unplugged() {
    setup();
    let t = agent::tool_list(&json!({"path": format!("{K}/PROJECTS/Альфатех")}));
    assert!(t.contains("(у шухляді)"), "{t}");
    assert!(t.contains("[тека] Дрон 30-09-2026 — 4,5 ГБ · 3 файлів"), "{t}");
    assert!(t.find("Дрон 30-09-2026").unwrap() < t.find("!RENDER").unwrap(), "biggest first: {t}");
    assert!(agent::tool_list(&json!({"path": "/нема/такої"})).contains("нема в жодному каталозі"));
    let m = agent::tool_media(&json!({"paths": [format!("{K}/PROJECTS/Альфатех/Дрон 30-09-2026/DJI_0001.MP4"), "/нема.mp4"]}));
    assert!(m.contains("4K 3840x2160") && m.contains("/нема.mp4 — невідомо"), "{m}");
}

fn r(prev: &Plan, text: &str) -> Option<Plan> {
    assistant::refine(prev, text, Ymd(2026, 12, 4), &["Macintosh HD".to_string(), "KINGSTON".to_string()], &[])
}

#[test]
fn refine_follow_ups() {
    let prev = Plan { words: vec!["дрон".into()], ..Default::default() };
    let p = r(&prev, "а тепер лише відео").unwrap();
    assert_eq!((p.kind.as_str(), p.words.clone()), ("video", vec!["дрон".to_string()]));
    let p = r(&p, "лише 4K").unwrap();
    assert_eq!(p.min_height, 2160);
    assert_eq!(p.kind, "video", "keeps what came before");
    assert_eq!(r(&prev, "тільки 4к").unwrap().min_height, 2160);
    assert_eq!(r(&prev, "довші за хвилину").unwrap().min_duration_s, 60.0);
    assert_eq!(r(&prev, "а тепер довше 30 секунд").unwrap().min_duration_s, 30.0);
    assert_eq!(r(&prev, "коротші за 2 хв").unwrap().max_duration_s, 120.0);
    assert_eq!(r(&prev, "менше 2 гб").unwrap().max_size_mb, 2048.0);
    assert_eq!(r(&prev, "до 500 мб").unwrap().max_size_mb, 500.0);
    assert_eq!(r(&prev, "без чернеток").unwrap().exclude, ["чернеток"]);
    assert_eq!(r(&prev, "найбільші спершу").unwrap().sort, "size");
    assert_eq!(r(&prev, "а найновіші спочатку").unwrap().sort, "newest");
    assert_eq!(r(&prev, "найстаріші").unwrap().sort, "oldest");
    assert_eq!(r(&prev, "відсортуй найдовші першими").unwrap().sort, "duration");
    assert_eq!(r(&prev, "лише на кінгстоні").unwrap().disk, "KINGSTON");
    let p = r(&prev, "тільки за вересень").unwrap();
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-09-01", "2026-09-30"));
    let p = r(&prev, "склади їх у теку для монтажу").unwrap();
    assert_eq!(p.action, "collect_copy");
    assert!(!p.folder_name.is_empty());
    let p = r(&prev, "лише 4k довші за хвилину найбільші спершу").unwrap();
    assert_eq!((p.min_height, p.min_duration_s, p.sort.as_str()), (2160, 60.0, "size"));
    assert!(p.chips.iter().any(|(k, _)| k == "Кадр"), "chips are filled: {:?}", p.chips);
    // New things to look for, or nothing to change → Claude.
    assert!(r(&prev, "а де ще такі в інших проєктах").is_none());
    assert!(r(&prev, "лише з вантажівками").is_none());
    assert!(r(&prev, "дякую").is_none());
    assert!(r(&prev, "").is_none());
}

#[test]
fn final_answer_parsing() {
    let f = agent::parse_final(r#"{"reply":"Знайшов 3 відео.","show":{"words":["дрон"],"kind":"video"},"action":"collect_copy","folder_name":"Монтаж/дрон","suggestions":["Лише 4K","Найбільші спершу","Склади в теку","зайве"]}"#);
    assert!(f.structured);
    assert_eq!(f.reply, "Знайшов 3 відео.");
    assert_eq!(f.action, "collect_copy");
    assert_eq!(f.folder_name, "Монтаж_дрон", "no slashes in a folder name");
    assert_eq!(f.suggestions.len(), 3);
    assert_eq!(f.show.as_ref().unwrap()["kind"], "video");
    let p = agent::show_plan(&f).unwrap();
    assert_eq!((p.kind.as_str(), p.action.as_str(), p.folder_name.as_str()), ("video", "collect_copy", "Монтаж_дрон"));
    // JSON with words around it, an unknown action, show null.
    let f = agent::parse_final("Ось:\n```json\n{\"reply\":\"Нічого.\",\"show\":null,\"action\":\"delete\"}\n```");
    assert!(f.structured && f.show.is_none() && f.action.is_empty(), "{f:?}");
    assert!(agent::show_plan(&f).is_none());
    // Plain text: shown as is.
    let f = agent::parse_final("Не знайшов, спробуй інакше.");
    assert!(!f.structured);
    assert_eq!(f.reply, "Не знайшов, спробуй інакше.");
}

#[test]
fn prompt_has_rules() {
    setup();
    let p = agent::system_prompt();
    for want in ["Сьогодні 20", "search_files", "RLTEST_T23_KINGSTON", "у шухляді", "\"reply\"", "\"suggestions\"", "Не більше 4 викликів"] {
        assert!(p.contains(want), "{want}");
    }
}
