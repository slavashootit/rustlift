//! T15: the settings model — defaults, normalization, migration, a damaged or newer file, atomic save, contrast.
#![allow(clippy::field_reassign_with_default)]

use rlcore::settings::{self, ACCENTS, CONTEXT, DARK, FEATURES, LIGHT, SECTIONS, Settings, Shown, contrast, token};
use serde_json::json;
use std::fs;
use std::path::PathBuf;

struct Lab(PathBuf);
impl Lab {
    fn new(n: &str) -> Lab {
        let p = std::env::temp_dir().join(format!("rl-settings-{n}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        Lab(p)
    }
    fn file(&self) -> PathBuf {
        self.0.join("settings.json")
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn defaults_are_as_before() {
    let s = Settings::default();
    assert_eq!(s.version, 2);
    // The Claude conversation in search starts off (T28); every other feature is on.
    assert!(FEATURES.iter().all(|f| s.on(f) == (*f != "claude")));
    assert_eq!(s.look.accent, "amber");
    assert_eq!(s.look.theme, "dark");
    assert_eq!(s.look.panes, 2);
    // T29: the size bar is on by default, and a file written before T29 (no such key) reads as on.
    assert!(s.look.size_bar);
    let old = rlcore::settings::from_value(&serde_json::from_str(r#"{"version":2,"look":{"accent":"amber","theme":"dark","density":"normal","font":13,"panes":2,"motion":"system"}}"#).unwrap()).0;
    assert!(old.look.size_bar);
    // Sections that existed before T15 show; «Проєкти» (rejected) and the new «Полиця» row do not.
    let shown: Vec<&str> = s.sidebar.iter().filter(|x| x.shown).map(|x| x.id.as_str()).collect();
    assert_eq!(shown, vec!["favorites", "smart", "tools", "pending", "trash", "disks"]);
    assert_eq!(s.toolbar, vec!["back", "forward", "viewmode", "space.flexible", "jump", "shelf", "search"]);
    assert_eq!(s.context.len(), CONTEXT.len());
    assert_eq!(s.clone().normalize(), s);
}

#[test]
fn normalize_keeps_order_drops_unknown_and_adds_missing() {
    let mut s = Settings::default();
    s.sidebar = vec![
        Shown { id: "disks".into(), shown: true },
        Shown { id: "nonsense".into(), shown: true },
        Shown { id: "favorites".into(), shown: false },
        Shown { id: "disks".into(), shown: false },
    ];
    s.toolbar = vec!["search".into(), "search".into(), "zzz".into(), "space.fixed".into(), "space.fixed".into(), "back".into()];
    s.features.insert("unknown".into(), false);
    s.features.remove("dupes");
    s.look.font = 40;
    s.look.accent = "neon".into();
    s.look.panes = 7;
    let n = s.normalize();
    let ids: Vec<&str> = n.sidebar.iter().map(|x| x.id.as_str()).collect();
    assert_eq!(ids.len(), SECTIONS.len());
    assert_eq!(&ids[..2], &["disks", "favorites"]);
    assert!(!n.sidebar[1].shown, "user's «hidden» kept");
    assert!(n.sidebar[0].shown, "first of the repeats wins");
    // Missing ones come after their default predecessor.
    let p = |id: &str| ids.iter().position(|x| *x == id).unwrap();
    assert!(p("projects") == p("favorites") + 1);
    assert_eq!(n.toolbar, vec!["search", "space.fixed", "space.fixed", "back"]);
    assert!(!n.features.contains_key("unknown") && n.on("dupes"));
    assert_eq!((n.look.font, n.look.accent.as_str(), n.look.panes), (16, "amber", 2));
}

#[test]
fn migrates_version_one() {
    let lab = Lab::new("migrate");
    fs::write(lab.file(), json!({
        "accent": "#2fd8d0", "theme": "light", "font_size": 15,
        "hidden_sections": ["tools", "smart"], "disabled": ["dupes", "claude"],
        "sidebar": ["disks", "favorites"]
    }).to_string()).unwrap();
    let o = settings::open(&lab.file());
    assert_eq!(o.state, "migrated");
    let s = &o.settings;
    assert_eq!((s.look.accent.as_str(), s.look.theme.as_str(), s.look.font), ("teal", "light", 15));
    assert!(!s.on("dupes") && !s.on("claude") && s.on("space"));
    assert_eq!(s.sidebar[0].id, "disks");
    assert!(!s.sidebar.iter().find(|x| x.id == "tools").unwrap().shown);
    assert!(!s.sidebar.iter().find(|x| x.id == "smart").unwrap().shown);
    // Written back in the new shape; opening again is plain «ok».
    let again = settings::open(&lab.file());
    assert_eq!(again.state, "ok");
    assert_eq!(&again.settings, s);
    assert!(fs::read_to_string(lab.file()).unwrap().contains("\"version\": 2"));
}

#[test]
fn damaged_file_is_set_aside_and_defaults_start() {
    let lab = Lab::new("broken");
    fs::write(lab.file(), b"{\"version\": 2, \"look\": {").unwrap();
    let o = settings::open(&lab.file());
    assert_eq!(o.state, "broken");
    assert_eq!(o.settings, Settings::default());
    assert!(o.note.contains("пошкоджений"));
    assert!(!lab.file().exists());
    let aside: Vec<_> = fs::read_dir(&lab.0).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    assert!(aside.iter().any(|n| n.starts_with("settings.json.broken-")), "{aside:?}");
    // Not JSON at all, and a JSON that is not an object.
    fs::write(lab.file(), b"\x00\xff garbage").unwrap();
    assert_eq!(settings::open(&lab.file()).state, "broken");
    fs::write(lab.file(), b"[1,2,3]").unwrap();
    assert_eq!(settings::open(&lab.file()).state, "broken");
    // No file: defaults, nothing written.
    let none = Lab::new("none");
    assert_eq!(settings::open(&none.file()).state, "new");
    assert!(!none.file().exists());
}

#[test]
fn newer_file_is_read_but_not_rewritten() {
    let lab = Lab::new("newer");
    let text = json!({"version": 9, "look": {"accent": "sky", "theme": "light"}, "hologram": true}).to_string();
    fs::write(lab.file(), &text).unwrap();
    let o = settings::open(&lab.file());
    assert_eq!(o.state, "newer");
    assert_eq!(o.settings.look.accent, "sky");
    assert_eq!(fs::read_to_string(lab.file()).unwrap(), text);
}

#[test]
fn save_is_atomic_and_normalized() {
    let lab = Lab::new("save");
    let mut s = Settings::default();
    s.look.accent = "lilac".into();
    s.features.insert("changes".into(), false);
    s.context.retain(|c| c.id != "trash");
    let w = settings::save(&lab.file(), &s).unwrap();
    assert!(w.context.iter().any(|c| c.id == "trash"), "missing item restored");
    assert!(!lab.0.join("settings.json.tmp").exists());
    let back = settings::open(&lab.file());
    assert_eq!(back.state, "ok");
    assert_eq!(back.settings, w);
    assert!(!back.settings.on("changes"));
}

#[test]
fn accents_and_light_tokens_have_contrast() {
    let (dbg, dchrome, dpanel) = (token(DARK, "bg"), token(DARK, "chrome"), token(DARK, "panel"));
    let (lbg, lchrome, lpanel) = (token(LIGHT, "bg"), token(LIGHT, "chrome"), token(LIGHT, "panel"));
    assert!(ACCENTS.len() >= 6 && ACCENTS[0].id == "amber" && ACCENTS[0].dark == "#f4b43c");
    for a in ACCENTS {
        for bg in [dbg, dchrome, dpanel] {
            assert!(contrast(a.dark, bg) >= 4.5, "{} on dark {bg}: {:.2}", a.id, contrast(a.dark, bg));
        }
        for bg in [lbg, lchrome, lpanel] {
            assert!(contrast(a.light, bg) >= 4.5, "{} on light {bg}: {:.2}", a.id, contrast(a.light, bg));
        }
        assert!(contrast(token(DARK, "onAccent"), a.dark) >= 4.5, "text on {} (dark)", a.id);
        assert!(contrast(token(LIGHT, "onAccent"), a.light) >= 4.5, "text on {} (light)", a.id);
    }
    // Light theme text roles.
    for role in ["fg", "fg2", "muted", "ok", "bad"] {
        for bg in [lbg, lchrome, lpanel] {
            assert!(contrast(token(LIGHT, role), bg) >= 4.5, "light {role} on {bg}: {:.2}", contrast(token(LIGHT, role), bg));
        }
    }
    for role in ["fg", "fg2"] {
        assert!(contrast(token(DARK, role), dbg) >= 7.0);
    }
    // Small grey text in the dark theme too (package 11: #7d7b74 was 4.39:1 on the background).
    for bg in [dbg, dchrome, dpanel, token(DARK, "cassette")] {
        assert!(contrast(token(DARK, "muted"), bg) >= 4.5, "dark muted on {bg}: {:.2}", contrast(token(DARK, "muted"), bg));
    }
    assert!((contrast("#ffffff", "#000000") - 21.0).abs() < 0.01);
}
