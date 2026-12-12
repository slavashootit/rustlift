// T17: ⌘K palette ranking.
use rlcore::palette::{Item, rank};

fn it(id: &str, title: &str, group: &str) -> Item {
    Item { id: id.into(), title: title.into(), group: group.into(), ..Default::default() }
}

fn items() -> Vec<Item> {
    vec![
        it("nav.jump", "Перейти до теки…", "Перейти"),
        it("go.downloads", "Завантаження", "Перейти"),
        it("go.desktop", "Робочий стіл", "Перейти"),
        it("file.newFolder", "Нова тека", "Файли"),
        Item { words: vec!["trash".into()], ..it("file.trash", "У Кошик", "Файли") },
        it("shelf.toggle", "Кошик збирання", "Вигляд"),
        it("file.finder", "Показати у Finder", "Файли"),
        it("convert.jpg", "Перетворити в JPG", "Перетворити"),
        it("convert.png", "Перетворити в PNG", "Перетворити"),
        it("convert.telegram", "Відео для Telegram", "Перетворити"),
        it("archive.zip", "Стиснути в zip", "Архіви"),
        it("archive.extract", "Розпакувати сюди", "Архіви"),
        it("disk.eject.k", "Вийняти KINGSTON", "Диски"),
        it("tool.space", "Місце на дисках", "Диски"),
        it("tool.dupes", "Дублікати на всіх дисках", "Знайти тут"),
        it("view.hidden", "Показати приховані", "Вигляд"),
        it("app.settings", "Налаштування…", "Вигляд"),
    ]
}

fn ids(items: &[Item], q: &str) -> Vec<String> {
    rank(items, q, 50).into_iter().map(|h| h.id).collect()
}

#[test]
fn empty_query_context_then_recent_then_order() {
    let mut v = items();
    v[7].context = true; // a HEIC is selected → «в JPG», «в PNG» on top
    v[8].context = true;
    v[16].recent = Some(0);
    v[3].recent = Some(1);
    let r = ids(&v, "");
    assert_eq!(&r[..5], &["convert.jpg", "convert.png", "app.settings", "file.newFolder", "nav.jump"]);
    assert_eq!(r.len(), v.len());
}

#[test]
fn letters_layout_and_synonyms() {
    let v = items();
    assert_eq!(ids(&v, "jpg"), vec!["convert.jpg"], "лише JPG, без випадкових «озп» у довгих назвах");
    assert_eq!(ids(&v, "джпг")[0], "convert.jpg", "українською");
    assert_eq!(ids(&v, "озп")[0], "convert.jpg", "jpg у кириличній розкладці");
    assert_eq!(ids(&v, "eject")[0], "disk.eject.k");
    assert_eq!(ids(&v, "вийм")[0], "disk.eject.k");
    assert_eq!(ids(&v, "dbqv")[0], "disk.eject.k", "«вийм» в англійській розкладці");
    assert_eq!(ids(&v, "zip")[0], "archive.zip");
    assert_eq!(ids(&v, "unzip")[0], "archive.extract");
    assert_eq!(ids(&v, "тг")[0], "convert.telegram");
    assert_eq!(ids(&v, "settings")[0], "app.settings");
    assert_eq!(ids(&v, "нов тек")[0], "file.newFolder", "кілька слів, обидва мусять знайтися");
    assert_eq!(ids(&v, "видалити")[0], "file.trash");
    assert!(!ids(&v, "видалити").contains(&"shelf.toggle".to_string()), "«видалити» не веде до полиці");
    assert_eq!(ids(&v, "полиця")[0], "shelf.toggle");
    assert_eq!(ids(&v, "дублі")[0], "tool.dupes");
    assert_eq!(ids(&v, "прихов")[0], "view.hidden");
    assert!(ids(&v, "щосьзовсіміншене").is_empty(), "нема збігу — порожньо (далі рядок помічника)");
    // Letters in order (a typo-friendly last resort).
    assert_eq!(ids(&v, "мсцдск")[0], "tool.space");
    // NFD typed (macOS dictation) finds NFC titles.
    let nfd: String = unicode_normalization::UnicodeNormalization::nfd("Вийняти").collect();
    assert_eq!(ids(&v, &nfd)[0], "disk.eject.k");
}

#[test]
fn context_and_recent_lift_equal_matches() {
    let mut v = items();
    // «перетвор» fits three conversions equally; the selected file's kind goes first, then the recent one.
    let plain = ids(&v, "перетвор");
    assert_eq!(&plain[..2], &["convert.jpg", "convert.png"]);
    v[9].context = true;
    assert_eq!(ids(&v, "перетвор")[0], "convert.telegram", "контекст першим");
    v[9].context = false;
    v[8].recent = Some(0);
    assert_eq!(ids(&v, "перетвор")[0], "convert.png", "нещодавнє вище");
    // A much better text match still beats context: «zip» → archive.zip even when JPG fits the selection.
    v[7].context = true;
    assert_eq!(ids(&v, "zip")[0], "archive.zip");
}

#[test]
fn limit_and_stable_order() {
    let v = items();
    assert_eq!(rank(&v, "", 3).len(), 3);
    let r = ids(&v, "перейти");
    assert_eq!(r[0], "nav.jump");
    assert_eq!(ids(&v, "перейти"), r, "той самий запит — той самий порядок");
}
