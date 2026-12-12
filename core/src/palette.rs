//! ⌘K palette ranking (T17): actions found by a few letters, in either keyboard layout, by Ukrainian or English
//! synonyms; with an empty query — what fits the selection first, then recent, then the rest in registry order.

use crate::index;
use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

#[derive(Deserialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Item {
    pub id: String,
    pub title: String,
    pub group: String,
    /// Extra words to be found by (English names, what it does).
    pub words: Vec<String>,
    /// Fits what is selected right now.
    pub context: bool,
    /// 0 = used last; None = not used lately.
    pub recent: Option<u32>,
}

#[derive(Serialize, Debug, Clone, PartialEq)]
pub struct Hit {
    pub id: String,
    pub score: f64,
}

/// Words that mean the same thing to a person; an item with one of them is found by any of them.
const SYNONYMS: &[&[&str]] = &[
    &["jpg", "jpeg", "джпг", "джпег", "жпг"],
    &["png", "пнг"],
    &["pdf", "пдф"],
    &["heic", "хейк"],
    &["zip", "зіп", "зип", "архів", "archive", "compress", "стиснути", "запакувати"],
    &["розпакувати", "extract", "unzip", "unpack", "витягти"],
    &["eject", "вийняти", "виймання", "вийми", "unmount", "відключити"],
    &["trash", "delete", "видалити", "вилучити", "смітник"],
    &["перейменувати", "rename", "назва", "назви"],
    &["тека", "теку", "folder", "папка", "папку", "каталог", "директорія"],
    &["копіювати", "скопіювати", "copy", "копія"],
    &["перенести", "move", "перемістити"],
    &["telegram", "телеграм", "тг", "tg"],
    &["звук", "audio", "mp3", "wav", "аудіо"],
    &["відео", "video", "ролик"],
    &["приховані", "hidden", "сховані"],
    &["дублікати", "duplicates", "dupes", "копії", "однакові"],
    &["назад", "back"],
    &["вперед", "forward"],
    &["завантаження", "downloads", "загрузки"],
    &["робочий", "desktop", "стіл"],
    &["домівка", "home", "додому"],
    &["налаштування", "settings", "preferences", "prefs", "параметри"],
    &["нова", "новий", "нову", "new", "створити"],
    &["відкрити", "open"],
    &["finder", "файндер", "фаіндер"],
    &["шлях", "path"],
    &["скасувати", "undo", "відмінити"],
    &["проєкт", "проєкти", "проект", "project"],
    &["диск", "диски", "drive", "disk", "volume"],
    &["місце", "space", "storage"],
    &["пошук", "знайти", "search", "find", "шукати"],
    &["перейти", "go", "jump", "стрибнути"],
    &["панель", "панелі", "panes", "pane"],
    &["полиця", "полицю", "shelf", "збирання"],
    &["змінилось", "змінене", "changes", "changed", "сьогодні"],
    &["великі", "big", "large", "розмір"],
    &["перетворити", "convert", "конвертувати", "конвертація"],
    &["доріжки", "голос", "вокал", "мінус", "мінусовка", "барабани", "stems"],
    &["шум", "шуму", "noise", "очистити"],
    &["швидкість", "прискорити", "сповільнити", "темп", "speed", "tempo"],
    &["вкладка", "вкладці", "вкладку", "tab"],
    &["вигляд", "view", "вид"],
    &["фішка", "фішку", "feature", "увімкнути", "вимкнути", "toggle"],
    &["щільність", "density", "рядки"],
    &["помічник", "assistant", "claude", "ші", "ai"],
    &["повторити", "repeat", "again", "ще раз"],
    &["davinci", "давінчі", "resolve", "резолв"],
    &["blender", "блендер"],
    &["перегляд", "preview", "переглянути"],
    &["дублювати", "duplicate", "дубль"],
    &["windows", "віндовс", "вінда"],
];

fn low(s: &str) -> String {
    s.nfc().collect::<String>().to_lowercase()
}

fn tokens(s: &str) -> Vec<String> {
    low(s).split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).map(String::from).collect()
}

/// The item's words: title (marked), group, extra words, and the synonyms of all of them.
fn haystack(it: &Item) -> Vec<(String, bool)> {
    let mut out: Vec<(String, bool)> = tokens(&it.title).into_iter().map(|t| (t, true)).collect();
    out.extend(tokens(&it.group).into_iter().map(|t| (t, false)));
    for w in &it.words {
        out.extend(tokens(w).into_iter().map(|t| (t, false)));
    }
    let mut extra = vec![];
    for group in SYNONYMS {
        let hit = group.iter().any(|m| {
            let m = low(m);
            out.iter().any(|(t, _)| *t == m || (m.chars().count() >= 4 && t.starts_with(&m)))
        });
        if hit {
            for m in *group {
                extra.extend(tokens(m).into_iter().map(|t| (t, false)));
            }
        }
    }
    out.extend(extra);
    out
}

fn subsequence(w: &str, hay: &str) -> bool {
    let mut it = hay.chars();
    w.chars().all(|c| it.any(|h| h == c))
}

/// Letters of `w` in order, starting at the beginning of one of the title's words: «мсцдск» → «Місце на дисках».
fn anchored_subsequence(w: &str, title_tokens: &[String]) -> bool {
    let Some(first) = w.chars().next() else { return false };
    let joined: String = title_tokens.concat();
    let mut at = 0;
    for t in title_tokens {
        if t.starts_with(first) && subsequence(w, &joined[at..]) {
            return true;
        }
        at += t.len();
    }
    false
}

/// How one query word fits; 0 = not at all. Letters-in-order only for the word as typed (the other layout of a
/// short word turns into noise that fits anything).
fn word_score(hay: &[(String, bool)], title_tokens: &[String], w: &str, typed: bool) -> f64 {
    let mut best: f64 = 0.0;
    for (t, in_title) in hay {
        let bonus = if *in_title { 0.5 } else { 0.0 };
        let s = if t == w {
            3.5 + bonus
        } else if t.starts_with(w) {
            3.0 + bonus
        } else if typed && w.chars().count() >= 3 && t.contains(w) {
            1.5 + bonus
        } else {
            0.0
        };
        best = best.max(s);
    }
    if best == 0.0 && typed && w.chars().count() >= 3 && anchored_subsequence(w, title_tokens) {
        best = 0.6;
    }
    best
}

fn match_score(it: &Item, hay: &[(String, bool)], query: &str) -> Option<f64> {
    let title = tokens(&it.title);
    let mut sum = 0.0;
    for w in query.split_whitespace() {
        let w = low(w);
        let alt = index::swap_layout(&w);
        let s = word_score(hay, &title, &w, true).max(if alt != w { word_score(hay, &title, &alt, false) } else { 0.0 });
        if s == 0.0 {
            return None;
        }
        sum += s;
    }
    Some(sum)
}

fn bonus(it: &Item) -> f64 {
    (if it.context { 2.0 } else { 0.0 }) + it.recent.map(|r| (1.5 - 0.15 * r as f64).max(0.3)).unwrap_or(0.0)
}

/// The palette's list for a query. Ties keep the registry order.
pub fn rank(items: &[Item], query: &str, limit: usize) -> Vec<Hit> {
    let q = query.trim();
    let mut scored: Vec<(f64, usize)> = if q.is_empty() {
        items
            .iter()
            .enumerate()
            .map(|(i, it)| {
                let s = if it.context { 100.0 } else { 0.0 } + it.recent.map(|r| 50.0 - r as f64).unwrap_or(0.0).max(0.0);
                (s, i)
            })
            .collect()
    } else {
        items
            .iter()
            .enumerate()
            .filter_map(|(i, it)| match_score(it, &haystack(it), q).map(|s| (s + bonus(it), i)))
            .collect()
    };
    scored.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal).then(a.1.cmp(&b.1)));
    scored.into_iter().take(limit).map(|(s, i)| Hit { id: items[i].id.clone(), score: (s * 100.0).round() / 100.0 }).collect()
}
