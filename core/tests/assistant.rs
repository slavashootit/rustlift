use rlcore::assistant::{understand, Plan, Ymd, days_from_civil, civil_from_days};

fn u(q: &str) -> Plan {
    understand(q, Ymd(2026, 12, 4), &["Macintosh HD".to_string(), "KINGSTON".to_string(), "WORK_SSD".to_string()])
}

#[test]
fn dates_roundtrip() {
    for d in [Ymd(2026, 12, 4), Ymd(2024, 2, 29), Ymd(1999, 1, 1)] {
        assert_eq!(civil_from_days(days_from_civil(d)), d);
    }
}

#[test]
fn main_example() {
    let p = u("знайди всі дрони з демо 512 за вересень і склади в одну теку для монтажу");
    assert_eq!(p.words, ["дрон", "демо", "512"]);
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-09-01", "2026-09-30"));
    assert_eq!(p.action, "collect_copy");
    assert_eq!(p.folder_name, "Монтаж_дрон_демо_512");
    assert_eq!(p.kind, "", "\"теку\" after an action is the destination, not a filter");
    assert!(p.chips.iter().any(|(k, v)| k == "Коли" && v == "01.09.2026–30.09.2026"), "{:?}", p.chips);
}

#[test]
fn many_requests() {
    let p = u("відео більше 2 гіга на кінгстоні за минулий тиждень");
    assert_eq!(p.kind, "video");
    assert_eq!(p.min_size_mb, 2048.0);
    assert_eq!(p.disk, "KINGSTON");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-11-23", "2026-11-29"));
    assert!(p.words.is_empty(), "{:?}", p.words);

    let p = u("фотки зернятко червень");
    assert_eq!((p.kind.as_str(), p.words.clone()), ("photo", vec!["зернятк".to_string()]));
    assert_eq!(p.date_from, "2026-06-01");

    // A month still ahead this year means last year.
    let p = u("рендери грудень");
    assert_eq!(p.date_from, "2026-12-01");
    let p = u("сніг лютий 2025");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2025-02-01", "2025-02-28"));

    let p = u("перенеси всі кліпи сьогодні в «Вхідні 738»");
    assert_eq!((p.action.as_str(), p.folder_name.as_str(), p.kind.as_str()), ("collect_move", "Вхідні 738", "video"));
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-12-04", "2026-12-04"));

    let p = u("проєкти давінчі альфатех цього місяця");
    assert_eq!(p.kind, "davinci");
    assert_eq!(p.words, ["проєкт", "альфатех"]);
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-12-01", "2026-12-04"));

    let p = u("музика за останні 7 днів");
    assert_eq!((p.kind.as_str(), p.date_from.as_str()), ("audio", "2026-11-28"));

    let p = u("відкрий презентацію стан .pptx");
    assert_eq!(p.action, "open");
    assert_eq!((p.kind.as_str(), p.words.clone()), ("slides", vec!["стан".to_string(), ".pptx".to_string()]));

    let p = u("теки демо на ссд");
    assert_eq!((p.kind.as_str(), p.disk.as_str()), ("folder", "WORK_SSD"));

    let p = u("торік обліт >500мб");
    assert_eq!((p.date_from.as_str(), p.min_size_mb), ("2025-01-01", 500.0));

    let p = u("склади фото склад сарни");
    assert_eq!(p.action, "collect_copy");
    assert_eq!(p.words, ["склад", "сарн"], "noun \"склад\" stays a search word");
    assert_eq!(p.folder_name, "Зібране_склад_сарн");

    let p = u("дрон @kingston тека");
    assert_eq!((p.disk.as_str(), p.kind.as_str()), ("KINGSTON", "folder"));

    let p = u("липень");
    assert_eq!(p.date_from, "2026-07-01");
    let p = u("липа травичка");
    assert!(p.date_from.is_empty() && p.words == ["липа", "травичк"], "{p:?}");
}

#[test]
fn everyday_kinds_not_only_video() {
    let p = u("архіви альфатех");
    assert_eq!((p.kind.as_str(), p.words.clone()), ("archive", vec!["альфатех".to_string()]));
    let p = u("рар за листопад");
    assert_eq!(p.kind, "archive");
    let p = u("тека архів");
    assert_eq!((p.kind.as_str(), p.words.clone()), ("folder", vec!["архів".to_string()]));
    let p = u("архів тека");
    assert_eq!((p.kind.as_str(), p.words.clone()), ("folder", vec!["архів".to_string()]));
    assert_eq!(u("документи за листопад").kind, "docs");
    assert_eq!(u("pdf більше 10 мб").kind, "pdf");
    assert_eq!(u("таблиці фоп").kind, "table");
    assert_eq!(u("презентації для клієнта").kind, "slides");
    assert_eq!(u("макети альфатех").kind, "design");
}

#[test]
fn renders_are_photos_and_videos_in_render_folders() {
    use rlcore::assistant::to_query;
    use rlcore::index::{self, Catalog, Node};
    let base = std::env::temp_dir().join(format!("rlrend-{}", std::process::id()));
    index::init(&base);
    let d = |parent: u32, name: &str| Node { parent, is_dir: true, size: 0, mtime: 0, name: name.into() };
    let f = |parent: u32, name: &str, mtime: i64| Node { parent, is_dir: false, size: 10, mtime, name: name.into() };
    index::insert(Catalog::new("R", "RTEST", 1, vec![
        d(u32::MAX, "/Volumes/RTEST"),   // 0
        d(0, "Альфатех"),                 // 1
        d(1, "!RENDER"),                 // 2
        d(2, "1_DRAFT"),                 // 3
        f(3, "Reel_draft.mp4", 300),
        d(2, "3_FINAL"),                 // 5
        f(5, "Poster_final.png", 200),
        d(1, "_RENDERS"),                // 7
        f(7, "old.mov", 100),
        d(1, "Footage"),                 // 9
        f(9, "raw.mp4", 400),
        d(0, "VideoRenderer.framework"), // 11
        f(11, "icon.png", 500),
        f(3, "notes.txt", 600),
    ]));
    let p = u("останні рендери");
    assert_eq!(p.kind, "renders");
    let r = index::search_query(&to_query(&p, 0), 50);
    let names: Vec<&str> = r.hits.iter().map(|h| h.name.as_str()).collect();
    assert_eq!(names, ["Reel_draft.mp4", "Poster_final.png", "old.mov"], "newest first, only photo/video in render folders");
    let _ = std::fs::remove_dir_all(&base);
}

// T28: the plain-words parser — days, bare formats, size and order in words.
#[test]
fn day_of_month_dotted_and_iso_dates() {
    let p = u("маніту 1 грудня");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-12-01", "2026-12-01"), "{:?}", p.chips);
    assert_eq!(p.words, ["маніт"], "the «1» is part of the date, not a word");
    let p = u("звіт 15 листопада 2025");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2025-11-15", "2025-11-15"));
    let p = u("фото 15.11");
    assert_eq!(p.date_from, "2026-11-15");
    let p = u("фото 20.12");
    assert_eq!(p.date_from, "2025-12-20", "a day still ahead means last year");
    let p = u("відео 2026-12-01");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-12-01", "2026-12-01"));
    let p = u("рахунок 03.12.2026");
    assert_eq!(p.date_from, "2026-12-03");
    // A month alone still means the whole month.
    let p = u("звіт листопад");
    assert_eq!((p.date_from.as_str(), p.date_to.as_str()), ("2026-11-01", "2026-11-30"));
}

#[test]
fn bare_format_size_and_order_words() {
    let p = u("музика wav");
    assert_eq!((p.kind.as_str(), p.kind_word.as_str()), ("audio", "музика"));
    assert!(p.words.contains(&".wav".to_string()), "{:?}", p.words);
    let p = u("альфатех mp4");
    assert!(p.words.contains(&".mp4".to_string()));
    let p = u("великі відео");
    assert_eq!((p.kind.as_str(), p.min_size_mb), ("video", 100.0));
    assert!(p.words.is_empty(), "{:?}", p.words);
    assert_eq!(u("найбільші відео").sort, "size");
    assert_eq!(u("найновіші фото").sort, "newest");
}
