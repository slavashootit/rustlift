//! Other spellings of a search word (T28), no models: «alfatech» finds «Альфатех», «музика» finds «music».
//! Three sources: a small built-in dictionary of media/office words (both ways), the user's own aliases file
//! (`aliases.txt` next to the index: one group per line, `альфатех = alfatech = alfatek`) and spelling by rules
//! (Ukrainian ↔ Latin, several variants because «х» is «kh», «h» or «ch»).

use std::path::Path;
use std::sync::OnceLock;
use unicode_normalization::UnicodeNormalization;

/// Words that mean the same; any member finds every other. Lowercase. Ukrainian stems are fine («рахунок»).
const BUILTIN: &[&[&str]] = &[
    &["музика", "music", "audio", "аудіо"],
    &["відео", "video"],
    &["фото", "photo", "photos", "image", "images", "зображення", "картинка"],
    &["документ", "document", "doc", "docs"],
    &["звіт", "report"],
    &["договір", "contract", "agreement"],
    &["рахунок", "invoice", "bill"],
    &["пропозиція", "offer", "proposal"],
    &["презентація", "presentation", "slides"],
    &["сценарій", "script", "scenario"],
    &["субтитри", "subtitles", "captions", "subs"],
    &["рендер", "render", "renders"],
    &["чернетка", "draft", "drafts"],
    &["фінал", "final"],
    &["проєкт", "project", "проект"],
    &["архів", "archive"],
    &["резервна", "backup", "бекап"],
    &["логотип", "logo", "лого"],
    &["банер", "banner"],
    &["реклама", "ad", "ads", "advert", "promo"],
    &["огляд", "review", "overview"],
    &["інтерв'ю", "інтервʼю", "interview", "інтерв"],
    &["інтро", "intro"],
    &["аутро", "outro"],
    &["звук", "sound", "sfx"],
    &["голос", "voice", "voiceover", "озвучка"],
    &["текст", "text"],
    &["прайс", "price", "pricelist", "ціни"],
    &["каталог", "catalog", "catalogue"],
    &["інструкція", "manual", "instruction", "guide"],
    &["дрон", "drone"],
    &["навантажувач", "loader", "forklift", "telehandler"],
    &["трактор", "tractor"],
    &["зразок", "sample", "example"],
    &["таблиця", "table", "spreadsheet"],
    &["скріншот", "screenshot", "screen"],
    &["заставка", "bumper", "title"],
    &["перехід", "transition"],
    &["тест", "test"],
    &["нотатки", "notes"],
    &["завдання", "task", "tasks", "тз"],
    &["клієнт", "client", "customer"],
    &["фонова", "background", "бекграунд"],
    &["ескіз", "sketch"],
    &["макет", "mockup", "layout"],
    &["шрифт", "font"],
    &["колір", "color", "colour"],
    &["референс", "reference", "ref"],
    &["тека", "folder"],
    &["завантаження", "downloads", "download"],
    &["робочий", "work"],
    &["готове", "ready", "done"],
    &["вертикальне", "vertical", "9x16", "9-16", "9_16"],
    &["горизонтальне", "horizontal", "16x9", "16-9", "16_9"],
    // Picture sizes people write both ways.
    &["4к", "4k", "2160p", "uhd"],
    &["фулхд", "fullhd", "full hd", "1080p", "fhd"],
    &["2к", "2k", "1440p"],
];

fn user_groups() -> &'static OnceLock<Vec<Vec<String>>> {
    static G: OnceLock<Vec<Vec<String>>> = OnceLock::new();
    &G
}

/// Reads `aliases.txt` (once). A missing file is fine: only the built-in words work.
pub fn load(path: &Path) {
    user_groups().get_or_init(|| {
        let Ok(text) = std::fs::read_to_string(path) else { return Vec::new() };
        text.lines()
            .map(|l| l.split('#').next().unwrap_or(""))
            .map(|l| l.split('=').map(|w| w.trim().nfc().collect::<String>().to_lowercase()).filter(|w| !w.is_empty()).collect::<Vec<_>>())
            .filter(|g| g.len() >= 2)
            .collect()
    });
}

/// The word is the group member, or one of them is its stem or it is the member's stem (рахунки ~ рахунок).
fn same(w: &str, m: &str) -> bool {
    if w == m {
        return true;
    }
    let (a, b): (Vec<char>, Vec<char>) = (w.chars().collect(), m.chars().collect());
    let min = a.len().min(b.len());
    if min < 4 {
        return false;
    }
    let common = a.iter().zip(b.iter()).take_while(|(x, y)| x == y).count();
    common >= 4.max(min - 2) && common + 3 >= a.len().max(b.len())
}

/// The other spellings of `word` (lowercase, already stemmed or not): translations and aliases, then rule spellings.
/// Never contains `word` itself; at most 12.
pub fn alternatives(word: &str) -> Vec<String> {
    let w: String = word.nfc().collect::<String>().to_lowercase();
    let mut out: Vec<String> = Vec::new();
    let push = |s: String, out: &mut Vec<String>| {
        if s != w && !s.is_empty() && !out.contains(&s) && out.len() < 12 {
            out.push(s);
        }
    };
    if w.chars().count() < 2 || w.starts_with('.') {
        return out;
    }
    let groups = BUILTIN.iter().map(|g| g.iter().map(|s| s.to_string()).collect::<Vec<_>>()).chain(user_groups().get().into_iter().flatten().cloned());
    for g in groups {
        if g.iter().any(|m| same(&w, m)) {
            for m in &g {
                push(m.clone(), &mut out);
            }
        }
    }
    let cyr = w.chars().any(is_cyrillic);
    let lat = w.chars().any(|c| c.is_ascii_alphabetic());
    // Spelling by rules, from the word and from what it was translated to (the alias of a brand: альфатех → alfatech).
    if w.chars().count() < 3 {
        return out;
    }
    if cyr && !lat {
        for v in to_latin(&w) {
            push(v, &mut out);
        }
    } else if lat && !cyr {
        for v in to_cyrillic(&w) {
            push(v, &mut out);
        }
    }
    out
}

fn is_cyrillic(c: char) -> bool {
    ('а'..='я').contains(&c) || "іїєґʼ'’".contains(c)
}

/// Variants of the spelling: each letter has a list of renderings, the first is the commonest.
fn expand(parts: Vec<Vec<&'static str>>) -> Vec<String> {
    let mut acc: Vec<String> = vec![String::new()];
    for opts in parts {
        let mut next: Vec<String> = Vec::new();
        for a in &acc {
            for o in &opts {
                next.push(format!("{a}{o}"));
            }
            if next.len() > 24 {
                break;
            }
        }
        acc = next;
        acc.truncate(24);
    }
    acc.sort_by_key(|s| s.len());
    acc.dedup();
    acc
}

fn to_latin(w: &str) -> Vec<String> {
    let mut parts: Vec<Vec<&'static str>> = Vec::new();
    for c in w.chars() {
        let o: Vec<&'static str> = match c {
            'а' => vec!["a"], 'б' => vec!["b"], 'в' => vec!["v"], 'г' => vec!["h", "g"], 'ґ' => vec!["g"], 'д' => vec!["d"],
            'е' => vec!["e"], 'є' => vec!["ye", "ie", "e"], 'ж' => vec!["zh"], 'з' => vec!["z"], 'и' => vec!["y", "i"],
            'і' => vec!["i"], 'ї' => vec!["yi", "i"], 'й' => vec!["y", "i", "j"], 'к' => vec!["k"], 'л' => vec!["l"],
            'м' => vec!["m"], 'н' => vec!["n"], 'о' => vec!["o"], 'п' => vec!["p"], 'р' => vec!["r"], 'с' => vec!["s"],
            'т' => vec!["t"], 'у' => vec!["u"], 'ф' => vec!["f"], 'х' => vec!["kh", "h", "ch", "x"], 'ц' => vec!["ts", "c"],
            'ч' => vec!["ch"], 'ш' => vec!["sh"], 'щ' => vec!["shch", "sch"], 'ь' | 'ʼ' | '\'' | '’' => vec![""],
            'ю' => vec!["yu", "iu", "u"], 'я' => vec!["ya", "ia", "a"], 'ы' => vec!["y"], 'э' => vec!["e"], 'ё' => vec!["yo"],
            _ => return Vec::new(),
        };
        parts.push(o);
    }
    expand(parts)
}

fn to_cyrillic(w: &str) -> Vec<String> {
    let cs: Vec<char> = w.chars().collect();
    let mut parts: Vec<Vec<&'static str>> = Vec::new();
    let mut i = 0;
    while i < cs.len() {
        let rest: String = cs[i..].iter().take(4).collect();
        let (opts, n): (Vec<&'static str>, usize) = if rest.starts_with("shch") {
            (vec!["щ"], 4)
        } else if rest.starts_with("sch") {
            (vec!["щ", "ск"], 3)
        } else {
            let two: String = cs[i..].iter().take(2).collect();
            match two.as_str() {
                "zh" => (vec!["ж"], 2), "kh" => (vec!["х"], 2), "ch" => (vec!["х", "ч"], 2), "sh" => (vec!["ш"], 2),
                "ts" => (vec!["ц"], 2), "ya" => (vec!["я"], 2), "yu" => (vec!["ю"], 2), "ye" => (vec!["є", "е"], 2),
                "yi" => (vec!["ї"], 2), "ou" => (vec!["у"], 2), "oo" => (vec!["у"], 2), "ee" => (vec!["і"], 2),
                "ph" => (vec!["ф"], 2), "ck" => (vec!["к"], 2), "ia" => (vec!["ія", "я"], 2), "iu" => (vec!["ю"], 2),
                "ie" => (vec!["є", "іє"], 2), "th" => (vec!["т"], 2),
                _ => {
                    let o: Vec<&'static str> = match cs[i] {
                        'a' => vec!["а"], 'b' => vec!["б"], 'c' => vec!["к", "ц", "с"], 'd' => vec!["д"], 'e' => vec!["е"],
                        'f' => vec!["ф"], 'g' => vec!["г", "ґ"], 'h' => vec!["г", "х"], 'i' => vec!["і", "и"], 'j' => vec!["дж", "й"],
                        'k' => vec!["к"], 'l' => vec!["л", "ль"], 'm' => vec!["м"], 'n' => vec!["н"], 'o' => vec!["о"],
                        'p' => vec!["п"], 'q' => vec!["к"], 'r' => vec!["р"], 's' => vec!["с"], 't' => vec!["т"],
                        'u' => vec!["у"], 'v' => vec!["в"], 'w' => vec!["в", "у"], 'x' => vec!["кс"], 'y' => vec!["и", "і", "й"],
                        'z' => vec!["з"],
                        _ => return Vec::new(),
                    };
                    (o, 1)
                }
            }
        };
        parts.push(opts);
        i += n;
    }
    expand(parts)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn brand_and_words_both_ways() {
        assert!(alternatives("alfatech").contains(&"альфатех".to_string()), "{:?}", alternatives("alfatech"));
        assert!(alternatives("альфатех").contains(&"alfatech".to_string()), "{:?}", alternatives("альфатех"));
        assert!(alternatives("manitou").contains(&"маніту".to_string()), "{:?}", alternatives("manitou"));
        assert!(alternatives("маніт").iter().any(|a| "manitou".starts_with(a.as_str())));
    }

    #[test]
    fn translation_and_stems() {
        assert!(alternatives("музика").contains(&"music".to_string()));
        assert!(alternatives("music").contains(&"музика".to_string()));
        assert!(alternatives("рахунки").contains(&"invoice".to_string()));
        assert!(alternatives("договір").contains(&"contract".to_string()));
        assert!(alternatives("4к").contains(&"4k".to_string()));
        assert!(alternatives("1080p").contains(&"фулхд".to_string()));
    }

    #[test]
    fn short_words_and_extensions_are_left_alone() {
        assert!(alternatives("ab").is_empty());
        assert!(alternatives("я").is_empty());
        assert!(alternatives(".wav").is_empty());
        assert!(alternatives("a1b2").iter().all(|s| !s.is_empty()));
    }

    #[test]
    fn never_too_many() {
        assert!(alternatives("щасливий").len() <= 12);
    }
}
