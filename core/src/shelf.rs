//! «Кошик збирання» (T13): a shelf of references to files from any folder or disk, unplugged ones included.
//! Nothing moves until an action runs; the actions themselves are ordinary core jobs (or T9 «waits for a disk»).

use crate::pending;
use crate::volumes::Volume;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use unicode_normalization::UnicodeNormalization;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Item {
    pub path: String,
    pub name: String,
    pub parent: String,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub is_dir: bool,
    /// Volume key (UUID or "name:X"); "" = the Mac's own disk.
    #[serde(default)]
    pub vol: String,
    #[serde(default)]
    pub volume: String,
    #[serde(default)]
    pub added: i64,
}

/// What the window knows about a dropped thing: just a path, or a search hit with its disk (it may be unplugged).
#[derive(Deserialize, Clone, Debug, Default)]
pub struct Add {
    pub path: String,
    #[serde(default)]
    pub uuid: String,
    #[serde(default)]
    pub volume: String,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub is_dir: bool,
}

#[derive(Serialize, Debug, Clone)]
pub struct Row {
    #[serde(flatten)]
    pub item: Item,
    /// "here" | "drawer" (its disk is unplugged) | "gone" (its disk is here, the file is not)
    pub state: String,
}

#[derive(Serialize, Debug, Default)]
pub struct State {
    pub rows: Vec<Row>,
    pub here: usize,
    pub drawer: usize,
    pub gone: usize,
    pub bytes: u64,
}

#[derive(Default, Debug)]
pub struct Shelf {
    pub file: Option<PathBuf>,
    pub items: Vec<Item>,
}

fn same(a: &str, b: &str) -> bool {
    a == b || a.nfc().eq(b.nfc())
}

impl Shelf {
    pub fn open(file: &Path) -> Shelf {
        let items = fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        Shelf { file: Some(file.to_path_buf()), items }
    }

    pub fn save(&self) -> io::Result<()> {
        let Some(f) = &self.file else { return Ok(()) };
        if let Some(d) = f.parent() {
            fs::create_dir_all(d)?;
        }
        let tmp = f.with_extension("json.tmp");
        fs::write(&tmp, serde_json::to_vec_pretty(&self.items)?)?;
        fs::rename(tmp, f)
    }

    /// Adds references; repeats (same path, NFC or NFD) are skipped. Returns how many were new.
    pub fn add(&mut self, adds: &[Add], vols: &[Volume], at: i64) -> usize {
        let mut n = 0;
        for a in adds {
            let path = a.path.trim_end_matches('/').to_string();
            if path.is_empty() || self.items.iter().any(|i| same(&i.path, &path)) {
                continue;
            }
            let p = Path::new(&path);
            let loc = pending::classify(p, vols);
            let (size, is_dir) = match fs::metadata(p) {
                Ok(m) => (if m.is_dir() { 0 } else { m.len() }, m.is_dir()),
                Err(_) => (a.size, a.is_dir),
            };
            let (vol, volume) = if !loc.vol.is_empty() {
                (loc.vol, loc.volume)
            } else if !a.uuid.is_empty() && !p.exists() {
                (a.uuid.clone(), a.volume.clone())
            } else {
                (String::new(), String::new())
            };
            self.items.push(Item {
                name: p.file_name().map(|s| s.to_string_lossy().nfc().collect()).unwrap_or_else(|| path.clone()),
                parent: p.parent().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default(),
                path,
                size,
                is_dir,
                vol,
                volume,
                added: at,
            });
            n += 1;
        }
        n
    }

    pub fn remove(&mut self, paths: &[String]) -> usize {
        let n = self.items.len();
        self.items.retain(|i| !paths.iter().any(|p| same(&i.path, p)));
        n - self.items.len()
    }

    /// After a move: `drop` = the shelf's own «move here» (the references go); otherwise they follow the files.
    pub fn moved(&mut self, pairs: &[(String, String)], drop: bool) -> usize {
        let mut n = 0;
        if drop {
            let from: Vec<String> = pairs.iter().map(|p| p.0.clone()).collect();
            return self.remove(&from);
        }
        for (a, b) in pairs {
            if let Some(i) = self.items.iter_mut().find(|i| same(&i.path, a)) {
                let p = Path::new(b);
                i.path = b.clone();
                i.parent = p.parent().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
                n += 1;
            }
        }
        n
    }

    pub fn state(&self, vols: &[Volume]) -> State {
        let mut st = State::default();
        for i in &self.items {
            let here = Path::new(&i.path).exists();
            let state = if here {
                "here"
            } else if !i.vol.is_empty() && !vols.iter().any(|v| v.online && crate::volumes::key(v) == i.vol) {
                "drawer"
            } else {
                "gone"
            };
            match state {
                "here" => st.here += 1,
                "drawer" => st.drawer += 1,
                _ => st.gone += 1,
            }
            st.bytes += i.size;
            st.rows.push(Row { item: i.clone(), state: state.into() });
        }
        st
    }
}

fn global() -> &'static Mutex<Shelf> {
    static S: OnceLock<Mutex<Shelf>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(Shelf::default()))
}

pub fn open_global(file: &Path, vols: &[Volume]) -> State {
    let mut s = global().lock().unwrap();
    *s = Shelf::open(file);
    s.state(vols)
}

/// Runs `f` on the app's shelf, saves it and returns the new state.
pub fn with(vols: &[Volume], f: impl FnOnce(&mut Shelf)) -> Result<State, String> {
    let mut s = global().lock().unwrap();
    f(&mut s);
    s.save().map_err(|e| e.to_string())?;
    Ok(s.state(vols))
}
