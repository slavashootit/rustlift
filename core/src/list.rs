//! Directory listing with natural sort and NFC display names.

use serde::Serialize;
use std::cmp::Ordering;
use std::fs;
use std::os::macos::fs::MetadataExt;
use std::path::Path;
use std::time::UNIX_EPOCH;
use unicode_normalization::UnicodeNormalization;

const UF_HIDDEN: u32 = 0x8000;

#[derive(Serialize, Debug, Clone)]
pub struct Entry {
    /// Name normalized to NFC, for display and search.
    pub name: String,
    /// Path exactly as the filesystem returned it (may be NFD on exFAT).
    pub path: String,
    pub is_dir: bool,
    pub is_link: bool,
    pub hidden: bool,
    pub size: u64,
    /// Seconds since 1970.
    pub mtime: i64,
    pub ext: String,
}

#[derive(Serialize, Debug)]
pub struct Listing {
    pub path: String,
    pub entries: Vec<Entry>,
}

pub fn list_dir(dir: &Path, show_hidden: bool) -> std::io::Result<Listing> {
    let mut entries = Vec::new();
    for item in fs::read_dir(dir)? {
        let Ok(item) = item else { continue };
        let raw = item.file_name().to_string_lossy().into_owned();
        let Ok(lmeta) = item.metadata() else { continue };
        let is_link = lmeta.file_type().is_symlink();
        // Follow links for type and size; a broken link stays a plain file.
        let meta = if is_link { fs::metadata(item.path()).unwrap_or(lmeta) } else { lmeta };
        let hidden = raw.starts_with('.') || meta.st_flags() & UF_HIDDEN != 0;
        if hidden && !show_hidden {
            continue;
        }
        let name: String = raw.nfc().collect();
        let is_dir = meta.is_dir();
        let ext = if is_dir {
            String::new()
        } else {
            Path::new(&name).extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
        };
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        entries.push(Entry {
            name,
            path: item.path().to_string_lossy().into_owned(),
            is_dir,
            is_link,
            hidden,
            size: if is_dir { 0 } else { meta.len() },
            mtime,
            ext,
        });
    }
    entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then_with(|| natural_cmp(&a.name, &b.name)));
    Ok(Listing { path: dir.to_string_lossy().into_owned(), entries })
}

/// "clip 2" < "clip 10", case-insensitive.
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    let (mut ai, mut bi) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (ai.peek().copied(), bi.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let na = take_number(&mut ai);
                let nb = take_number(&mut bi);
                let trimmed_a = na.trim_start_matches('0');
                let trimmed_b = nb.trim_start_matches('0');
                let ord = trimmed_a.len().cmp(&trimmed_b.len()).then_with(|| trimmed_a.cmp(trimmed_b));
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            (Some(x), Some(y)) => {
                let ord = x.to_lowercase().cmp(y.to_lowercase());
                if ord != Ordering::Equal {
                    return ord;
                }
                ai.next();
                bi.next();
            }
        }
    }
}

fn take_number(it: &mut std::iter::Peekable<std::str::Chars<'_>>) -> String {
    let mut s = String::new();
    while let Some(c) = it.peek().copied() {
        if !c.is_ascii_digit() {
            break;
        }
        s.push(c);
        it.next();
    }
    s
}
