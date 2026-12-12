//! T18: the `ui` part of the settings — mouse, column presets, shelf place, folded sections; old files keep working.
use rlcore::settings::{self, COLUMNS, Col, ColPreset, PRESET_PLAIN, PRESET_VIDEO, Settings};
use serde_json::json;

#[test]
fn defaults_compact_columns_and_mouse() {
    let s = Settings::default();
    let plain = s.ui.presets.iter().find(|p| p.name == PRESET_PLAIN).unwrap();
    let shown: Vec<&str> = plain.cols.iter().filter(|c| c.shown).map(|c| c.id.as_str()).collect();
    assert_eq!(shown, vec!["name", "mtime", "kind", "size"]);
    assert!(plain.cols.iter().find(|c| c.id == "size").unwrap().width <= 70, "Розмір вузький");
    let video = s.ui.presets.iter().find(|p| p.name == PRESET_VIDEO).unwrap();
    let vshown: Vec<&str> = video.cols.iter().filter(|c| c.shown).map(|c| c.id.as_str()).collect();
    assert!(vshown.contains(&"dur") && vshown.contains(&"fps") && !vshown.contains(&"codec"), "Кодек типово прихований");
    assert_eq!(s.ui.preset, PRESET_PLAIN);
    assert!(s.ui.mouse.back_forward);
    assert_eq!(s.ui.mouse.middle, "newTab");
    assert_eq!(s.ui.shelf, "right");
    assert_eq!(s.clone().normalize(), s);
}

#[test]
fn old_file_without_ui_gets_defaults() {
    let (s, _) = settings::from_value(&json!({"version": 2, "look": {"accent": "teal"}}));
    assert_eq!(s.look.accent, "teal");
    assert_eq!(s.ui, settings::Ui::default());
}

#[test]
fn normalize_presets_and_values() {
    let mut s = Settings::default();
    s.ui.mouse.middle = "fly".into();
    s.ui.mouse.hwheel = "zoom".into();
    s.ui.shelf = "left".into();
    s.ui.collapsed = vec!["disks".into(), "zzz".into(), "disks".into()];
    s.ui.presets = vec![
        ColPreset {
            name: "  Мій  ".into(),
            cols: vec![
                Col { id: "size".into(), width: 5, shown: true },
                Col { id: "name".into(), width: 5000, shown: false },
                Col { id: "bogus".into(), width: 50, shown: true },
                Col { id: "size".into(), width: 99, shown: false },
            ],
        },
        ColPreset { name: "Мій".into(), cols: vec![] },
        ColPreset { name: "".into(), cols: vec![] },
    ];
    s.ui.preset = "Немає".into();
    let n = s.normalize();
    assert_eq!(n.ui.mouse.middle, "newTab");
    assert_eq!(n.ui.mouse.hwheel, "scroll");
    assert_eq!(n.ui.shelf, "right");
    assert_eq!(n.ui.collapsed, vec!["disks".to_string()]);
    let names: Vec<&str> = n.ui.presets.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, vec!["Мій", PRESET_PLAIN, PRESET_VIDEO], "повтори й порожні геть, вбудовані повертаються");
    let mine = &n.ui.presets[0];
    assert_eq!(mine.cols.len(), COLUMNS.len());
    assert_eq!(mine.cols[0].id, "size", "свій порядок лишається");
    assert_eq!(mine.cols[0].width, 30);
    let name = mine.cols.iter().find(|c| c.id == "name").unwrap();
    assert!(name.shown && name.width == 900, "Назва завжди видима, ширина в межах");
    assert_eq!(n.ui.preset, PRESET_PLAIN);
}

#[test]
fn save_and_reopen_keeps_ui() {
    let dir = std::env::temp_dir().join(format!("rl-ui-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let f = dir.join("settings.json");
    let mut s = Settings::default();
    s.ui.shelf = "top".into();
    s.ui.mouse.hwheel = "tabs".into();
    s.ui.preset = PRESET_VIDEO.into();
    s.ui.presets[0].cols.swap(1, 3);
    settings::save(&f, &s).unwrap();
    let o = settings::open(&f);
    assert_eq!(o.settings.ui, s.clone().normalize().ui);
    let _ = std::fs::remove_dir_all(&dir);
}
