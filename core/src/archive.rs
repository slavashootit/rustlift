//! Archives (T16): compress to zip/7z, extract into a folder of its own, look inside an archive as if it were a
//! folder, take out only what is needed, passwords through stdin, split volumes.
//!
//! The tool is `7zz`. Originals never change: everything is written into our hidden `.rlarc-…` next to the result
//! and only then renamed to the final name. Zip names without the UTF-8 flag (Windows zips: CP866, CP1125, CP1251)
//! are read from the zip's own central directory, because `7zz` on macOS shows them as CP437 and writes them with
//! invalid bytes escaped to U+EF00+byte; after extraction such names are turned into the real ones.

use crate::convert::{free_name, tool};
use crate::list::{Entry, Listing};
use crate::ops::{self, Job};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::Duration;
use unicode_normalization::UnicodeNormalization;

pub const NEED_PASSWORD: &str = "need-password";
pub const WRONG_PASSWORD: &str = "wrong-password";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Fmt {
    Zip,
    SevenZ,
    Rar,
    Tar,
    /// tar.gz / tar.xz / tar.bz2: a tar inside a compressed stream.
    TarComp,
    /// gz / xz / bz2 of one file.
    Single,
}

const SUFFIXES: [(&str, Fmt); 14] = [
    (".tar.gz", Fmt::TarComp),
    (".tgz", Fmt::TarComp),
    (".tar.xz", Fmt::TarComp),
    (".txz", Fmt::TarComp),
    (".tar.bz2", Fmt::TarComp),
    (".tbz2", Fmt::TarComp),
    (".tbz", Fmt::TarComp),
    (".zip", Fmt::Zip),
    (".7z", Fmt::SevenZ),
    (".rar", Fmt::Rar),
    (".tar", Fmt::Tar),
    (".gz", Fmt::Single),
    (".xz", Fmt::Single),
    (".bz2", Fmt::Single),
];

fn lname(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().nfc().collect::<String>().to_lowercase()).unwrap_or_default()
}

fn kind_of_name(n: &str) -> Option<Fmt> {
    for (s, f) in SUFFIXES {
        if n.len() > s.len() && n.ends_with(s) {
            return Some(f);
        }
    }
    None
}

/// "x.7z.001" → ("x.7z", 1, 3 digits).
fn numbered(n: &str) -> Option<(&str, u32, usize)> {
    let (base, num) = n.rsplit_once('.')?;
    if num.len() >= 2 && num.len() <= 4 && num.bytes().all(|b| b.is_ascii_digit()) && kind_of_name(base).is_some() {
        return Some((base, num.parse().ok()?, num.len()));
    }
    None
}

/// "x.part01.rar" → ("x", 1, 2 digits).
fn rar_part(n: &str) -> Option<(&str, u32, usize)> {
    let stem = n.strip_suffix(".rar")?;
    let (base, part) = stem.rsplit_once(".part")?;
    if !part.is_empty() && part.len() <= 4 && part.bytes().all(|b| b.is_ascii_digit()) {
        return Some((base, part.parse().ok()?, part.len()));
    }
    None
}

/// "x.z01" → ("x", 1).
fn zip_part(n: &str) -> Option<(&str, u32)> {
    let (base, ext) = n.rsplit_once('.')?;
    let d = ext.strip_prefix('z')?;
    if d.len() == 2 && d.bytes().all(|b| b.is_ascii_digit()) && !base.is_empty() {
        return Some((base, d.parse().ok()?));
    }
    None
}

/// The archive format of a file by its name (any volume of a split archive counts).
pub fn kind(p: &Path) -> Option<Fmt> {
    let n = lname(p);
    if let Some((base, _, _)) = numbered(&n) {
        return kind_of_name(base);
    }
    if zip_part(&n).is_some() {
        return Some(Fmt::Zip);
    }
    kind_of_name(&n)
}

pub fn is_archive(p: &Path) -> bool {
    kind(p).is_some()
}

/// The real (on-disk) name of a sibling with the given lowercase name, if it exists.
fn sibling(dir: &Path, want: &str) -> Option<PathBuf> {
    // Read the folder (not `exists`): on a case-insensitive disk that would hand back our lowercase spelling.
    fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).find(|p| lname(p) == want)
}

/// For any volume of a split archive: the first one, which `7zz` opens (it picks up the rest itself).
pub fn first_volume(p: &Path) -> PathBuf {
    let n = lname(p);
    let dir = p.parent().unwrap_or(Path::new("/"));
    let found = if let Some((base, _, w)) = numbered(&n) {
        sibling(dir, &format!("{base}.{:0w$}", 1))
    } else if let Some((base, _, w)) = rar_part(&n) {
        sibling(dir, &format!("{base}.part{:0w$}.rar", 1))
    } else if let Some((base, _)) = zip_part(&n) {
        sibling(dir, &format!("{base}.zip"))
    } else {
        None
    };
    found.unwrap_or_else(|| p.to_path_buf())
}

/// All volumes of the archive that exist, first first (one item for an ordinary archive).
pub fn volumes(first: &Path) -> Vec<PathBuf> {
    let n = lname(first);
    let dir = first.parent().unwrap_or(Path::new("/"));
    let mut v: Vec<(u32, PathBuf)> = Vec::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            let m = lname(&p);
            let num = if let (Some((b0, _, _)), Some((b1, k, _))) = (numbered(&n), numbered(&m)) {
                (b0 == b1).then_some(k)
            } else if let (Some((b0, _, _)), Some((b1, k, _))) = (rar_part(&n), rar_part(&m)) {
                (b0 == b1).then_some(k)
            } else if let Some(base) = n.strip_suffix(".zip") {
                if m == n { Some(u32::MAX) } else { zip_part(&m).and_then(|(b, k)| (b == base).then_some(k)) }
            } else {
                (m == n).then_some(0)
            };
            if let Some(k) = num {
                v.push((k, p));
            }
        }
    }
    v.sort();
    if v.is_empty() {
        return vec![first.to_path_buf()];
    }
    // A split zip opens from its .zip (the last part), but reading starts at .z01.
    if let Some(i) = v.iter().position(|(k, _)| *k == u32::MAX) {
        let z = v.remove(i);
        v.insert(0, z);
    }
    v.into_iter().map(|(_, p)| p).collect()
}

/// A gap in the numbering of a split archive: the name of the first missing volume.
pub fn missing_volume(first: &Path) -> Option<String> {
    let n = lname(first);
    let real = first.file_name()?.to_string_lossy().into_owned();
    let vols = volumes(first);
    let nums: Vec<u32> = vols
        .iter()
        .filter_map(|p| {
            let m = lname(p);
            numbered(&m).map(|x| x.1).or_else(|| rar_part(&m).map(|x| x.1)).or_else(|| zip_part(&m).map(|x| x.1))
        })
        .collect();
    let (start, name_of): (u32, Box<dyn Fn(u32) -> String>) = if let Some((_, _, w)) = numbered(&n) {
        let stem = real[..real.len() - w - 1].to_string();
        (1, Box::new(move |k| format!("{stem}.{k:0w$}")))
    } else if let Some((_, _, w)) = rar_part(&n) {
        let stem = real[..real.len() - w - 4].to_string();
        (1, Box::new(move |k| format!("{stem}{k:0w$}.rar")))
    } else if n.ends_with(".zip") && !nums.is_empty() {
        let stem = real[..real.len() - 4].to_string();
        (1, Box::new(move |k| format!("{stem}.z{k:02}")))
    } else {
        return None;
    };
    let max = *nums.iter().max()?;
    (start..=max).find(|k| !nums.contains(k)).map(name_of)
}

/// The archive's name without archive suffixes: "Звіт.tar.gz" → "Звіт", "x.7z.001" → "x", "x.part1.rar" → "x".
pub fn archive_stem(p: &Path) -> String {
    let real: String = p.file_name().map(|n| n.to_string_lossy().nfc().collect()).unwrap_or_default();
    let mut cut = real.len();
    let low = real.to_lowercase();
    let mut n = low.as_str();
    if let Some((base, _, _)) = numbered(n) {
        n = base;
    }
    if let Some((base, _, _)) = rar_part(n) {
        n = base;
    } else if let Some((base, _)) = zip_part(n) {
        n = base;
    } else if let Some(s) = SUFFIXES.iter().find(|(s, _)| n.len() > s.len() && n.ends_with(s)) {
        n = &n[..n.len() - s.0.len()];
    }
    // Lowercasing keeps byte lengths for Cyrillic and Latin; fall back to the full name otherwise.
    if low.len() == real.len() {
        cut = n.len();
    }
    let s = real[..cut].trim().to_string();
    if s.is_empty() { "Архів".into() } else { s }
}

// ---------- code pages ----------

const CP437: &str = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";
const CP866: &str = "АБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯабвгдежзийклмноп░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀рстуфхцчшщъыьэюяЁёЄєЇїЎў°∙·√№¤■\u{a0}";
const CP1125_TAIL: &str = "ЁёҐґЄєІіЇї·√№¤■\u{a0}";
const CP1251: &str = "ЂЃ‚ѓ„…†‡€‰Љ‹ЊЌЋЏђ‘’“”•–—\u{fffd}™љ›њќћџ\u{a0}ЎўЈ¤Ґ¦§Ё©Є«¬\u{ad}®Ї°±Ііґµ¶·ё№є»јЅѕїАБВГДЕЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯабвгдежзийклмнопрстуфхцчшщъыьэюя";

fn table(cs: &str) -> &'static [char] {
    static T: OnceLock<HashMap<&'static str, Vec<char>>> = OnceLock::new();
    let t = T.get_or_init(|| {
        let mut m = HashMap::new();
        m.insert("cp437", CP437.chars().collect());
        m.insert("cp866", CP866.chars().collect());
        let mut c1125: Vec<char> = CP866.chars().collect();
        c1125.truncate(112);
        c1125.extend(CP1125_TAIL.chars());
        m.insert("cp1125", c1125);
        m.insert("cp1251", CP1251.chars().collect());
        m
    });
    &t[if t.contains_key(cs) { cs } else { "cp437" }]
}

/// Bytes of a name in a code page (`utf-8`, `cp437`, `cp866`, `cp1125`, `cp1251`) → text.
pub fn decode(raw: &[u8], cs: &str) -> String {
    if cs == "utf-8" {
        return String::from_utf8_lossy(raw).into_owned();
    }
    let t = table(cs);
    raw.iter().map(|&b| if b < 128 { b as char } else { t[(b - 128) as usize] }).collect()
}

fn is_cyr_letter(c: char) -> bool {
    matches!(c, 'А'..='я' | 'Ё' | 'ё' | 'Є' | 'є' | 'І' | 'і' | 'Ї' | 'ї' | 'Ґ' | 'ґ')
}

/// The code page of zip names that have no UTF-8 flag: real UTF-8 (macOS `zip`), else the Cyrillic code page that
/// gives the most letters and the least box drawing; nothing convincing → CP437 (the zip standard).
pub fn pick_charset(names: &[&[u8]]) -> &'static str {
    let foreign: Vec<&[u8]> = names.iter().copied().filter(|n| n.iter().any(|&b| b >= 128)).collect();
    if foreign.is_empty() || foreign.iter().all(|n| std::str::from_utf8(n).is_ok()) {
        return "utf-8";
    }
    let score = |cs: &str| -> i64 {
        foreign
            .iter()
            .flat_map(|n| decode(n, cs).chars().collect::<Vec<_>>())
            .map(|c| {
                if c.is_ascii() {
                    0
                } else if is_cyr_letter(c) {
                    if c.is_lowercase() { 3 } else { 2 }
                } else {
                    -4
                }
            })
            .sum()
    };
    let mut best = ("cp437", 0i64);
    for cs in ["cp866", "cp1125", "cp1251"] {
        let s = score(cs);
        if s > best.1 {
            best = (cs, s);
        }
    }
    best.0
}

// ---------- zip central directory ----------

pub struct ZipItem {
    pub raw: Vec<u8>,
    pub utf8: bool,
    pub size: u64,
    pub packed: u64,
    pub mtime: i64,
    pub encrypted: bool,
}

fn u16le(b: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([b[i], b[i + 1]])
}
fn u32le(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]])
}
fn u64le(b: &[u8], i: usize) -> u64 {
    u64::from_le_bytes(b[i..i + 8].try_into().unwrap())
}

/// Local time parts → seconds since 1970.
fn local_epoch(y: i32, mo: i32, d: i32, h: i32, mi: i32, s: i32) -> i64 {
    // SAFETY: a zeroed tm is valid; mktime only reads and normalizes it.
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = y - 1900;
    tm.tm_mon = mo - 1;
    tm.tm_mday = d;
    tm.tm_hour = h;
    tm.tm_min = mi;
    tm.tm_sec = s;
    tm.tm_isdst = -1;
    unsafe { libc::mktime(&mut tm) as i64 }
}

fn dos_time(date: u16, time: u16) -> i64 {
    let (d, t) = (date as i32, time as i32);
    if d == 0 {
        return 0;
    }
    local_epoch(1980 + (d >> 9), (d >> 5) & 15, d & 31, t >> 11, (t >> 5) & 63, (t & 31) * 2)
}

/// Reads the central directory of a zip (zip64 too). Fails on anything unusual — the caller then asks `7zz`.
pub fn read_zip(p: &Path) -> io::Result<Vec<ZipItem>> {
    let bad = || io::Error::other("не схоже на zip");
    let mut f = File::open(p)?;
    let len = f.metadata()?.len();
    let tail_len = len.min(65_557 + 22);
    f.seek(SeekFrom::Start(len - tail_len))?;
    let mut tail = vec![0u8; tail_len as usize];
    f.read_exact(&mut tail)?;
    let pos = (0..tail.len().saturating_sub(21)).rev().find(|&i| u32le(&tail, i) == 0x0605_4b50).ok_or_else(bad)?;
    let e = &tail[pos..];
    let this_disk = u16le(e, 4) as u32;
    let mut cd_disk = u16le(e, 6) as u32;
    let mut count = u16le(e, 10) as u64;
    let mut cd_size = u32le(e, 12) as u64;
    let mut cd_off = u32le(e, 16) as u64;
    let eocd_abs = len - tail_len + pos as u64;
    let mut this = this_disk;
    if count == 0xFFFF || cd_size == 0xFFFF_FFFF || cd_off == 0xFFFF_FFFF {
        // zip64: the locator sits right before the end record.
        if pos < 20 || u32le(&tail, pos - 20) != 0x0706_4b50 {
            return Err(bad());
        }
        let z64 = u64le(&tail, pos - 20 + 8);
        f.seek(SeekFrom::Start(z64))?;
        let mut r = [0u8; 56];
        f.read_exact(&mut r)?;
        if u32le(&r, 0) != 0x0606_4b50 {
            return Err(bad());
        }
        this = u32le(&r, 16);
        cd_disk = u32le(&r, 20);
        count = u64le(&r, 32);
        cd_size = u64le(&r, 40);
        cd_off = u64le(&r, 48);
    }
    if cd_disk != this || cd_size > 512 * 1024 * 1024 {
        return Err(bad());
    }
    // Self-extracting or prefixed zips: offsets are shifted by the prefix.
    let shift = eocd_abs.saturating_sub(cd_size).saturating_sub(cd_off);
    let shift = if cd_off + cd_size + shift <= len && shift < len { shift } else { 0 };
    f.seek(SeekFrom::Start(cd_off + shift))?;
    let mut cd = vec![0u8; cd_size as usize];
    f.read_exact(&mut cd)?;
    let mut out = Vec::with_capacity(count as usize);
    let mut i = 0usize;
    while i + 46 <= cd.len() && u32le(&cd, i) == 0x0201_4b50 {
        let flags = u16le(&cd, i + 8);
        let (time, date) = (u16le(&cd, i + 12), u16le(&cd, i + 14));
        let mut packed = u32le(&cd, i + 20) as u64;
        let mut size = u32le(&cd, i + 24) as u64;
        let (nl, xl, cl) = (u16le(&cd, i + 28) as usize, u16le(&cd, i + 30) as usize, u16le(&cd, i + 32) as usize);
        let end = i + 46 + nl + xl + cl;
        if end > cd.len() {
            return Err(bad());
        }
        let mut raw = cd[i + 46..i + 46 + nl].to_vec();
        let mut utf8 = flags & 0x800 != 0;
        let mut mtime = dos_time(date, time);
        let extra = &cd[i + 46 + nl..i + 46 + nl + xl];
        let mut j = 0;
        while j + 4 <= extra.len() {
            let (id, sz) = (u16le(extra, j), u16le(extra, j + 2) as usize);
            let d = &extra[(j + 4).min(extra.len())..(j + 4 + sz).min(extra.len())];
            match id {
                0x0001 => {
                    let mut k = 0;
                    if size == 0xFFFF_FFFF && d.len() >= k + 8 {
                        size = u64le(d, k);
                        k += 8;
                    }
                    if packed == 0xFFFF_FFFF && d.len() >= k + 8 {
                        packed = u64le(d, k);
                    }
                }
                0x5455 if !d.is_empty() && d[0] & 1 != 0 && d.len() >= 5 => mtime = u32le(d, 1) as i32 as i64,
                0x7075 if d.len() > 5 && d[0] == 1 && std::str::from_utf8(&d[5..]).is_ok() => {
                    raw = d[5..].to_vec();
                    utf8 = true;
                }
                _ => {}
            }
            j += 4 + sz;
        }
        out.push(ZipItem { raw, utf8, size, packed, mtime, encrypted: flags & 1 != 0 });
        i = end;
    }
    Ok(out)
}

// ---------- the archive as a tree ----------

#[derive(Clone, Debug, Serialize)]
pub struct Item {
    /// Inner path as shown, '/' separated, NFC, no trailing slash.
    pub path: String,
    /// The same path as `7zz` names it (differs for non-UTF-8 zip names).
    pub raw: String,
    pub is_dir: bool,
    pub size: u64,
    pub packed: u64,
    pub mtime: i64,
    pub encrypted: bool,
}

#[derive(Clone)]
struct Cached {
    key: (u64, i64, i64),
    items: Arc<Vec<Item>>,
    charset: &'static str,
}

fn cache() -> &'static Mutex<HashMap<PathBuf, Cached>> {
    static C: OnceLock<Mutex<HashMap<PathBuf, Cached>>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(HashMap::new()))
}

fn key_of(p: &Path) -> (u64, i64, i64) {
    fs::metadata(p).map(|m| (m.len(), m.mtime(), m.mtime_nsec())).unwrap_or((0, 0, 0))
}

/// macOS clutter that never belongs in a listing, an extraction or a new archive.
pub fn is_junk(inner: &str) -> bool {
    inner.split('/').any(|c| c == "__MACOSX" || c == ".DS_Store" || c.starts_with("._"))
}

fn norm(p: &str) -> String {
    p.trim_start_matches("./").trim_matches('/').nfc().collect()
}

/// Every item of the archive (implicit parent folders added, macOS clutter left out). Cached by size and date.
pub fn items(archive: &Path, password: Option<&str>) -> Result<(Arc<Vec<Item>>, &'static str), String> {
    let archive = first_volume(archive);
    let key = key_of(&archive);
    if let Some(c) = cache().lock().unwrap().get(&archive)
        && c.key == key
    {
        return Ok((c.items.clone(), c.charset));
    }
    if let Some(m) = missing_volume(&archive) {
        return Err(format!("Бракує тому {m}"));
    }
    let fmt = kind(&archive).ok_or("це не архів")?;
    let (mut list, charset) = match (fmt, read_zip(&archive)) {
        (Fmt::Zip, Ok(z)) => {
            let foreign: Vec<&[u8]> = z.iter().filter(|i| !i.utf8).map(|i| i.raw.as_slice()).collect();
            let cs = pick_charset(&foreign);
            let v = z
                .iter()
                .map(|i| {
                    let (shown, raw) = if i.utf8 {
                        let s = String::from_utf8_lossy(&i.raw).into_owned();
                        (s.clone(), s)
                    } else {
                        (decode(&i.raw, cs), escape(&i.raw))
                    };
                    let is_dir = shown.ends_with('/');
                    Item {
                        path: norm(&shown.replace('\\', "/")),
                        raw: raw.trim_end_matches('/').to_string(),
                        is_dir,
                        size: i.size,
                        packed: i.packed,
                        mtime: i.mtime,
                        encrypted: i.encrypted,
                    }
                })
                .collect();
            (v, cs)
        }
        _ => (list_7z(&archive, fmt, password)?, "utf-8"),
    };
    list.retain(|i| !i.path.is_empty() && !is_junk(&i.path));
    // Implicit parent folders.
    let mut have: HashMap<String, usize> = list.iter().enumerate().map(|(k, i)| (i.path.clone(), k)).collect();
    let mut extra = Vec::new();
    for i in &list {
        let shown: Vec<&str> = i.path.split('/').collect();
        let raw: Vec<&str> = i.raw.split('/').collect();
        for k in (1..shown.len()).rev() {
            let pp = shown[..k].join("/");
            if have.contains_key(&pp) {
                break;
            }
            let rr = if raw.len() == shown.len() { raw[..k].join("/") } else { pp.clone() };
            have.insert(pp.clone(), usize::MAX);
            extra.push(Item { path: pp, raw: rr, is_dir: true, size: 0, packed: 0, mtime: i.mtime, encrypted: false });
        }
    }
    list.extend(extra);
    let items = Arc::new(list);
    cache().lock().unwrap().insert(archive.clone(), Cached { key, items: items.clone(), charset });
    Ok((items, charset))
}

/// Lists a non-zip archive (or a zip we could not read) with `7zz l -slt`.
fn list_7z(archive: &Path, fmt: Fmt, password: Option<&str>) -> Result<Vec<Item>, String> {
    let job = Job::default();
    let out = run_chain(&job, chain(archive, fmt, &["l", "-slt"], None)?, None, password, &|_| {})?;
    let mut items = Vec::new();
    let mut started = false;
    let mut cur: BTreeMap<&str, String> = BTreeMap::new();
    let mut flush = |cur: &mut BTreeMap<&str, String>| {
        if let Some(p) = cur.get("Path") {
            let is_dir = cur.get("Folder").is_some_and(|f| f == "+") || cur.get("Attributes").is_some_and(|a| a.starts_with('D'));
            items.push(Item {
                path: norm(p),
                raw: p.trim_end_matches('/').to_string(),
                is_dir,
                size: cur.get("Size").and_then(|s| s.parse().ok()).unwrap_or(0),
                packed: cur.get("Packed Size").and_then(|s| s.parse().ok()).unwrap_or(0),
                mtime: cur.get("Modified").map(|s| parse_time(s)).unwrap_or(0),
                encrypted: cur.get("Encrypted").is_some_and(|e| e == "+"),
            });
        }
        cur.clear();
    };
    for line in &out.stdout {
        if line.starts_with("----------") {
            started = true;
            cur.clear();
            continue;
        }
        if !started {
            continue;
        }
        if line.trim().is_empty() {
            flush(&mut cur);
            continue;
        }
        // Blank separator lines are not kept by the reader: a new "Path" starts a new item.
        if line.starts_with("Path =") {
            flush(&mut cur);
        }
        if let Some((k, v)) = line.split_once(" = ") {
            let k: &'static str = match k {
                "Path" => "Path",
                "Folder" => "Folder",
                "Attributes" => "Attributes",
                "Size" => "Size",
                "Packed Size" => "Packed Size",
                "Modified" => "Modified",
                "Encrypted" => "Encrypted",
                _ => continue,
            };
            cur.insert(k, v.to_string());
        } else if line.strip_suffix(" =") == Some("Path") {
            cur.insert("Path", String::new());
        }
    }
    flush(&mut cur);
    // A single compressed file (x.gz) lists its one item; a nameless one gets the archive's own name.
    if fmt == Fmt::Single {
        for i in &mut items {
            if i.path.is_empty() {
                i.path = archive_stem(archive);
            }
        }
    }
    Ok(items)
}

fn parse_time(s: &str) -> i64 {
    let s = s.trim();
    let n = |a: usize, b: usize| s.get(a..b).and_then(|x| x.parse::<i32>().ok());
    match (n(0, 4), n(5, 7), n(8, 10), n(11, 13), n(14, 16), n(17, 19)) {
        (Some(y), Some(mo), Some(d), Some(h), Some(mi), Some(se)) => local_epoch(y, mo, d, h, mi, se),
        _ => 0,
    }
}

/// `path` that runs through an archive file: ("/x/a.zip", "Тека/b") — or None for an ordinary path.
pub fn split(path: &Path) -> Option<(PathBuf, String)> {
    if fs::metadata(path).is_ok_and(|m| m.is_dir()) {
        return None;
    }
    let mut cur = path.to_path_buf();
    let mut rest: Vec<String> = Vec::new();
    loop {
        if let Ok(m) = fs::metadata(&cur) {
            if m.is_file() && is_archive(&cur) {
                rest.reverse();
                return Some((cur, rest.join("/")));
            }
            return None;
        }
        rest.push(cur.file_name()?.to_string_lossy().into_owned());
        cur = cur.parent()?.to_path_buf();
    }
}

/// One folder of an archive as an ordinary listing; entries' paths run through the archive ("…/a.zip/Тека/b.txt").
pub fn dir(path: &Path, password: Option<&str>, show_hidden: bool) -> Result<Listing, String> {
    let (archive, inner) = split(path).ok_or("це не архів")?;
    let inner = norm(&inner);
    let (items, _) = items(&archive, password)?;
    if !inner.is_empty() && !items.iter().any(|i| i.is_dir && i.path == inner) {
        return Err("у архіві немає такої теки".into());
    }
    let base = archive.to_string_lossy().into_owned();
    let mut entries = Vec::new();
    for i in items.iter() {
        let parent = i.path.rsplit_once('/').map(|x| x.0).unwrap_or("");
        if parent != inner {
            continue;
        }
        let name = i.path.rsplit_once('/').map(|x| x.1).unwrap_or(&i.path).to_string();
        let hidden = name.starts_with('.');
        if hidden && !show_hidden {
            continue;
        }
        let ext = if i.is_dir { String::new() } else { Path::new(&name).extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default() };
        entries.push(Entry {
            path: format!("{base}/{}", i.path),
            name,
            is_dir: i.is_dir,
            is_link: false,
            hidden,
            size: if i.is_dir { 0 } else { i.size },
            mtime: i.mtime,
            ext,
        });
    }
    let listing_path = if inner.is_empty() { base } else { format!("{base}/{inner}") };
    Ok(Listing { path: listing_path, entries })
}

// ---------- running 7zz ----------

fn seven() -> Result<PathBuf, String> {
    tool("7zz").or_else(|| tool("7z")).ok_or_else(|| "немає програми 7zz — постав «Картинки, PDF, архіви» в Налаштуваннях (⌘,) → Додатково".to_string())
}

/// The commands that read the archive: one `7zz`, or for tar.gz & co. `7zz x -so` piped into `7zz … -si -ttar`.
fn chain(archive: &Path, fmt: Fmt, args: &[&str], out_dir: Option<&Path>) -> Result<Vec<Command>, String> {
    let bin = seven()?;
    let mut tail: Vec<OsString> = args.iter().map(OsString::from).collect();
    if let Some(o) = out_dir {
        let mut s = OsString::from("-o");
        s.push(o);
        tail.push(s);
    }
    if fmt == Fmt::TarComp {
        let mut a = Command::new(&bin);
        a.args(["x", "-so", "-bso0", "-bsp2", "-y"]).arg(archive);
        let mut b = Command::new(&bin);
        b.args(&tail).args(["-si", "-ttar"]);
        Ok(vec![a, b])
    } else {
        let mut a = Command::new(&bin);
        a.args(&tail).arg(archive);
        Ok(vec![a])
    }
}

pub struct Out {
    pub stdout: Vec<String>,
    pub text: String,
}

/// Splits tool output into lines on \n, \r and backspaces (7zz redraws its progress with them); finds "45%".
fn reader<R: Read + Send + 'static>(mut r: R, keep_all: bool, pct: Arc<dyn Fn(f64) + Send + Sync>) -> thread::JoinHandle<(Vec<String>, Vec<String>)> {
    thread::spawn(move || {
        let (mut all, mut tail) = (Vec::new(), Vec::new());
        let mut buf = [0u8; 8192];
        let mut cur: Vec<u8> = Vec::new();
        let take = |seg: &[u8], all: &mut Vec<String>, tail: &mut Vec<String>| {
            let s = String::from_utf8_lossy(seg).into_owned();
            let t = s.trim();
            if t.is_empty() {
                return;
            }
            if let Some(p) = t.split_whitespace().next().and_then(|w| w.strip_suffix('%')).and_then(|n| n.parse::<f64>().ok()) {
                pct(p / 100.0);
                return;
            }
            if keep_all {
                all.push(s.trim_end().to_string());
            }
            tail.push(t.to_string());
            if tail.len() > 40 {
                tail.remove(0);
            }
        };
        while let Ok(n) = r.read(&mut buf) {
            if n == 0 {
                break;
            }
            for &b in &buf[..n] {
                if b == b'\n' || b == b'\r' || b == 8 {
                    take(&cur, &mut all, &mut tail);
                    cur.clear();
                } else {
                    cur.push(b);
                }
            }
        }
        take(&cur, &mut all, &mut tail);
        (all, tail)
    })
}

/// The arguments of the last commands started (never a password: that goes through stdin). Tests check them.
pub fn last_args() -> Vec<Vec<String>> {
    args_log().lock().unwrap().clone()
}

fn args_log() -> &'static Mutex<Vec<Vec<String>>> {
    static L: OnceLock<Mutex<Vec<Vec<String>>>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(Vec::new()))
}

fn remember_args(c: &Command) {
    let mut v = vec![c.get_program().to_string_lossy().into_owned()];
    v.extend(c.get_args().map(|a| a.to_string_lossy().into_owned()));
    let mut l = args_log().lock().unwrap();
    l.push(v);
    let n = l.len();
    if n > 64 {
        l.drain(..n - 64);
    }
}

/// Runs a chain of commands (each one's stdout into the next one's stdin). A password goes to the first one's stdin
/// (never into arguments). Cancel kills every command.
fn run_chain(job: &Job, mut cmds: Vec<Command>, cwd: Option<&Path>, password: Option<&str>, on_pct: &(dyn Fn(f64) + Sync)) -> Result<Out, String> {
    let last_pct = Arc::new(Mutex::new(0.0f64));
    let pct: Arc<dyn Fn(f64) + Send + Sync> = {
        let l = last_pct.clone();
        Arc::new(move |f| {
            let mut v = l.lock().unwrap();
            if f > *v {
                *v = f;
            }
        })
    };
    let n = cmds.len();
    let mut children: Vec<Child> = Vec::new();
    let mut readers = Vec::new();
    let mut prev_out: Option<std::process::ChildStdout> = None;
    for (k, c) in cmds.iter_mut().enumerate() {
        if let Some(d) = cwd {
            c.current_dir(d);
        }
        c.env("LC_ALL", "en_US.UTF-8").stdout(Stdio::piped()).stderr(Stdio::piped());
        match (k, prev_out.take()) {
            (0, _) => {
                c.stdin(if password.is_some() { Stdio::piped() } else { Stdio::null() });
            }
            (_, Some(o)) => {
                c.stdin(Stdio::from(o));
            }
            _ => {
                c.stdin(Stdio::null());
            }
        }
        remember_args(c);
        let mut ch = match c.spawn() {
            Ok(ch) => ch,
            Err(e) => {
                for mut ch in children {
                    let _ = ch.kill();
                    let _ = ch.wait();
                }
                return Err(format!("не запустився 7zz: {e}"));
            }
        };
        if k == 0
            && let (Some(pw), Some(mut si)) = (password, ch.stdin.take())
        {
            let _ = si.write_all(pw.as_bytes());
            let _ = si.write_all(b"\n");
        }
        let err = ch.stderr.take().expect("piped");
        readers.push((false, reader(err, false, pct.clone())));
        if k + 1 < n {
            prev_out = ch.stdout.take();
        } else {
            let out = ch.stdout.take().expect("piped");
            readers.push((true, reader(out, true, pct.clone())));
        }
        children.push(ch);
    }
    let mut ok = true;
    let mut cancelled = false;
    let mut done = vec![false; children.len()];
    loop {
        if job.is_cancelled() {
            for ch in &mut children {
                let _ = ch.kill();
                let _ = ch.wait();
            }
            cancelled = true;
            break;
        }
        for (k, ch) in children.iter_mut().enumerate() {
            if !done[k]
                && let Ok(Some(st)) = ch.try_wait()
            {
                done[k] = true;
                ok &= st.success();
            }
        }
        on_pct(*last_pct.lock().unwrap());
        if done.iter().all(|d| *d) {
            break;
        }
        thread::sleep(Duration::from_millis(40));
    }
    let mut stdout = Vec::new();
    let mut text = Vec::new();
    for (is_out, r) in readers {
        let (all, tail) = r.join().unwrap_or_default();
        if is_out {
            stdout = all;
        }
        text.extend(tail);
    }
    if cancelled {
        return Err("скасовано".into());
    }
    let text = text.join("\n");
    if ok { Ok(Out { stdout, text }) } else { Err(classify(&text, password.is_some())) }
}

/// 7zz's error output → a short message (or the password markers the window reacts to).
fn classify(text: &str, had_password: bool) -> String {
    if text.contains("Wrong password") {
        return if had_password { WRONG_PASSWORD.into() } else { NEED_PASSWORD.into() };
    }
    if text.contains("Enter password") || text.contains("Break signaled") {
        return NEED_PASSWORD.into();
    }
    if text.contains("Missing volume") || text.contains("Unexpected end of archive") {
        return "Архів обірвався — схоже, бракує останнього тому або файл докачано не до кінця".into();
    }
    if text.contains("Cannot open the file as archive") || text.contains("Can not open the file as archive") || text.contains("is not archive") {
        return "Це не архів або він пошкоджений".into();
    }
    if text.contains("No space left") || text.contains("Disk full") {
        return "Забракло місця на диску".into();
    }
    let lines: Vec<&str> = text
        .lines()
        .filter(|l| l.contains("ERROR") || l.contains("Error") || l.contains("error"))
        .filter(|l| !l.starts_with("Errors:") && !l.contains("Sub items Errors") && !l.contains("Archives with Errors"))
        .collect();
    let pick = if lines.is_empty() { text.lines().rev().take(3).collect::<Vec<_>>() } else { lines.into_iter().take(3).collect() };
    format!("7zz: {}", pick.join(" · "))
}

// ---------- temporary folders ----------

static TMP_N: AtomicU64 = AtomicU64::new(1);

fn tmp_in(dir: &Path, ext: &str) -> PathBuf {
    let n = TMP_N.fetch_add(1, Ordering::Relaxed);
    dir.join(format!(".rlarc-{}-{n}{}{ext}", std::process::id(), if ext.is_empty() { "" } else { "." }))
}

fn is_ours(p: &Path) -> bool {
    p.file_name().is_some_and(|n| n.to_string_lossy().starts_with(".rlarc-"))
}

fn remove_ours(p: &Path) {
    if is_ours(p) {
        let _ = if fs::symlink_metadata(p).is_ok_and(|m| m.is_dir()) { fs::remove_dir_all(p) } else { fs::remove_file(p) };
    }
}

/// Removes macOS clutter (`__MACOSX`, `.DS_Store`, `._*`) — only ever inside our own temporary folder.
fn clean_junk(root: &Path) {
    if !is_ours(root) && !root.ancestors().any(is_ours) {
        return;
    }
    let Ok(rd) = fs::read_dir(root) else { return };
    for e in rd.flatten() {
        let n = e.file_name().to_string_lossy().into_owned();
        let p = e.path();
        let is_dir = e.file_type().is_ok_and(|t| t.is_dir());
        if n == "__MACOSX" || n == ".DS_Store" || n.starts_with("._") {
            let _ = if is_dir { fs::remove_dir_all(&p) } else { fs::remove_file(&p) };
        } else if is_dir {
            clean_junk(&p);
        }
    }
}

/// Raw name bytes back from 7zz's on-disk spelling: it keeps valid UTF-8 and writes every other byte as U+EF00+byte.
fn unescape(name: &str) -> Vec<u8> {
    let mut v = Vec::new();
    for c in name.chars() {
        if ('\u{EF80}'..='\u{EFFF}').contains(&c) {
            v.push((c as u32 - 0xEF00) as u8);
        } else {
            let mut b = [0u8; 4];
            v.extend(c.encode_utf8(&mut b).as_bytes());
        }
    }
    v
}

/// 7zz's own spelling of raw name bytes (what it matches arguments against and writes to disk): valid UTF-8 as is,
/// every other byte as U+EF00+byte.
pub fn escape(raw: &[u8]) -> String {
    let mut out = String::new();
    let mut i = 0;
    while i < raw.len() {
        match std::str::from_utf8(&raw[i..]) {
            Ok(s) => {
                out.push_str(s);
                break;
            }
            Err(e) => {
                let ok = e.valid_up_to();
                out.push_str(std::str::from_utf8(&raw[i..i + ok]).unwrap_or_default());
                i += ok;
                out.push(char::from_u32(0xEF00 + raw[i] as u32).unwrap_or('?'));
                i += 1;
            }
        }
    }
    out
}

/// After 7zz has extracted a zip whose names have no UTF-8 flag, gives every such file its real name (in our
/// temporary folder only; children before their folder).
fn fix_names(root: &Path, items: &[Item], charset: &str) {
    if !is_ours(root) && !root.ancestors().any(is_ours) {
        return;
    }
    if charset == "utf-8" {
        nfc_names(root);
        return;
    }
    let want: std::collections::HashSet<Vec<u8>> = items
        .iter()
        .filter(|i| i.raw != i.path)
        .flat_map(|i| i.raw.split('/').filter(|c| !c.is_ascii()).map(unescape).collect::<Vec<_>>())
        .collect();
    fn walk(dir: &Path, want: &std::collections::HashSet<Vec<u8>>, cs: &str) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        for e in rd.flatten() {
            let p = e.path();
            if e.file_type().is_ok_and(|t| t.is_dir()) {
                walk(&p, want, cs);
            }
            let name = e.file_name().to_string_lossy().into_owned();
            let bytes = unescape(&name);
            if name.chars().any(|c| ('\u{EF80}'..='\u{EFFF}').contains(&c)) || want.contains(&bytes) {
                let good: String = decode(&bytes, cs).nfc().collect();
                let to = p.with_file_name(&good);
                if good != name && !good.contains('/') && fs::symlink_metadata(&to).is_err() {
                    let _ = fs::rename(&p, &to);
                }
            }
        }
    }
    walk(root, &want, charset);
    nfc_names(root);
}

/// Windows zips (names in a Cyrillic code page, nothing encrypted) go through the native bsdtar, which turns the
/// names into UTF-8 itself: 7zz writes them escaped, and some byte runs it cannot write on APFS at all.
fn use_bsdtar(fmt: Fmt, charset: &str, all: &[Item]) -> bool {
    fmt == Fmt::Zip && charset != "utf-8" && !all.iter().any(|i| i.encrypted) && Path::new("/usr/bin/tar").is_file()
}

fn bsdtar(archive: &Path, charset: &str, out: &Path, pick: &[&Item]) -> Command {
    let mut c = Command::new("/usr/bin/tar");
    c.arg("-xf").arg(archive).arg("--options").arg(format!("zip:hdrcharset={}", charset.to_uppercase())).arg("-C").arg(out);
    for i in pick {
        // bsdtar hands back decomposed (NFD) names and matches patterns literally only when escaped.
        let p: String = i.path.nfd().collect();
        let esc: String = p.chars().flat_map(|ch| if matches!(ch, '*' | '?' | '[' | ']' | '\\') { vec!['\\', ch] } else { vec![ch] }).collect();
        c.arg(esc);
    }
    c
}

/// Folder and file names inside our temporary folder → NFC (bsdtar writes NFD).
fn nfc_names(dir: &Path) {
    if !is_ours(dir) && !dir.ancestors().any(is_ours) {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        if e.file_type().is_ok_and(|t| t.is_dir()) {
            nfc_names(&p);
        }
        let name = e.file_name().to_string_lossy().into_owned();
        let good: String = name.nfc().collect();
        if good != name {
            let _ = fs::rename(&p, p.with_file_name(good));
        }
    }
}

fn split_name(name: &str, is_dir: bool) -> (String, String) {
    match name.rfind('.') {
        Some(i) if i > 0 && !is_dir => (name[..i].to_string(), name[i + 1..].to_string()),
        _ => (name.to_string(), String::new()),
    }
}

fn reserve_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

/// Moves `from` (inside our temporary folder) to a free name in `dir`.
fn place(from: &Path, dir: &Path, name: &str) -> Result<PathBuf, String> {
    let is_dir = from.is_dir();
    let (stem, ext) = split_name(name, is_dir);
    let _g = reserve_lock().lock().unwrap();
    let dest = free_name(dir, &stem, &ext);
    fs::rename(from, &dest).map_err(|e| format!("не вдалося назвати {}: {e}", dest.display()))?;
    Ok(dest)
}

// ---------- extract ----------

#[derive(Deserialize, Default, Clone)]
pub struct ExtractOpts {
    pub archive: String,
    /// Inner paths to take out; empty = the whole archive.
    #[serde(default)]
    pub items: Vec<String>,
    /// Where the result goes; empty = next to the archive.
    #[serde(default)]
    pub dest: String,
    #[serde(default)]
    pub password: Option<String>,
}

impl std::fmt::Debug for ExtractOpts {
    // Never prints the password.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ExtractOpts({}, {} items → {})", self.archive, self.items.len(), self.dest)
    }
}

pub fn start_extract(o: ExtractOpts) -> Result<u64, String> {
    let archive = first_volume(Path::new(&o.archive));
    if !archive.is_file() || kind(&archive).is_none() {
        return Err("це не архів".into());
    }
    if let Some(m) = missing_volume(&archive) {
        return Err(format!("Бракує тому {m}"));
    }
    let (id, job) = ops::register_job();
    let dest = if o.dest.is_empty() { archive.parent().map(Path::to_path_buf).unwrap_or_default() } else { PathBuf::from(&o.dest) };
    job.describe("розпакування", [archive.clone(), dest]);
    thread::spawn(move || {
        let r = extract(&job, &o);
        job.finish(r);
    });
    Ok(id)
}

/// Extracts on the calling thread (tests use this directly). Pairs (archive, result) go into the job.
pub fn extract(job: &Job, o: &ExtractOpts) -> Result<(), String> {
    let archive = first_volume(Path::new(&o.archive));
    let fmt = kind(&archive).ok_or("це не архів")?;
    if let Some(m) = missing_volume(&archive) {
        return Err(format!("Бракує тому {m}"));
    }
    let dest = if o.dest.is_empty() { archive.parent().ok_or("шлях без теки")?.to_path_buf() } else { PathBuf::from(&o.dest) };
    let pw = o.password.as_deref().filter(|p| !p.is_empty());
    let total: u64 = volumes(&archive).iter().filter_map(|p| fs::metadata(p).ok()).map(|m| m.len()).sum();
    job.total_bytes.store(total, Ordering::Relaxed);
    job.total_files.store(if o.items.is_empty() { 1 } else { o.items.len() as u64 }, Ordering::Relaxed);
    job.begin();
    // Zip names need the zip's own reading; selections need 7zz's names.
    let listed = if fmt == Fmt::Zip || !o.items.is_empty() { Some(items(&archive, pw)?) } else { None };
    let tmp = tmp_in(&dest, "");
    fs::create_dir(&tmp).map_err(|e| format!("не вдалося створити тимчасову теку в {}: {e}", dest.display()))?;
    let report = |f: f64| {
        job.set_item(&archive, Some(f));
        job.done_bytes.store((f.clamp(0.0, 1.0) * total as f64) as u64, Ordering::Relaxed);
    };
    let r = (|| -> Result<Vec<PathBuf>, String> {
        let mut args = vec!["x", "-y", "-bso0", "-bsp1"];
        let mut wanted: Vec<&Item> = Vec::new();
        if let Some((all, _)) = &listed
            && !o.items.is_empty()
        {
            for want in &o.items {
                let w = norm(want);
                let it = all.iter().find(|i| i.path == w).ok_or_else(|| format!("у архіві немає «{w}»"))?;
                wanted.push(it);
            }
            args.push("-spd");
        } else {
            args.extend(["-xr!__MACOSX", "-xr!.DS_Store", "-xr!._*"]);
        }
        let charset = listed.as_ref().map(|l| l.1).unwrap_or("utf-8");
        let ran = if let Some((all, _)) = &listed
            && use_bsdtar(fmt, charset, all)
        {
            run_chain(job, vec![bsdtar(&archive, charset, &tmp, &wanted)], None, None, &report).map(|_| ())
        } else if seven().is_err() && fmt == Fmt::Zip && wanted.is_empty() && pw.is_none() {
            // No 7zz: the native ditto still opens ordinary zips.
            let st = Command::new("/usr/bin/ditto").args(["-x", "-k"]).arg(&archive).arg(&tmp).status().map_err(|e| e.to_string())?;
            if st.success() { Ok(()) } else { Err("ditto не зміг розпакувати".to_string()) }
        } else {
            let mut cmds = chain(&archive, fmt, &args, Some(&tmp))?;
            if !wanted.is_empty() {
                let last = cmds.last_mut().expect("one command at least");
                last.arg("--");
                for w in &wanted {
                    last.arg(&w.raw);
                }
            }
            run_chain(job, cmds, None, pw, &report).map(|_| ())
        };
        ran?;
        if let Some((all, _)) = &listed {
            fix_names(&tmp, all, charset);
        }
        clean_junk(&tmp);
        let mut made = Vec::new();
        if !wanted.is_empty() {
            for w in &wanted {
                let at = w.path.split('/').fold(tmp.clone(), |p, c| p.join(c));
                if fs::symlink_metadata(&at).is_err() {
                    return Err(format!("«{}» не витягнувся", w.path));
                }
                let name = w.path.rsplit('/').next().unwrap_or(&w.path).to_string();
                made.push(place(&at, &dest, &name)?);
                job.done_files.fetch_add(1, Ordering::Relaxed);
            }
            return Ok(made);
        }
        let tops: Vec<PathBuf> = fs::read_dir(&tmp).map_err(|e| e.to_string())?.flatten().map(|e| e.path()).collect();
        if tops.is_empty() {
            return Err("архів порожній".into());
        }
        if tops.len() == 1 {
            // One folder (or one file) inside: it becomes the result, no extra level.
            let name = tops[0].file_name().map(|n| n.to_string_lossy().nfc().collect::<String>()).unwrap_or_default();
            made.push(place(&tops[0], &dest, &name)?);
        } else {
            let _g = reserve_lock().lock().unwrap();
            let target = free_name(&dest, &archive_stem(&archive), "");
            fs::rename(&tmp, &target).map_err(|e| format!("не вдалося назвати {}: {e}", target.display()))?;
            made.push(target);
        }
        job.done_files.store(1, Ordering::Relaxed);
        Ok(made)
    })();
    job.set_item(&archive, None);
    remove_ours(&tmp);
    let made = r?;
    job.done_bytes.store(total, Ordering::Relaxed);
    for m in made {
        job.push_pair(&archive, &m);
    }
    Ok(())
}

/// Extracts one inner item into a private temporary folder (Quick Look, open): returns its path. Reused while the
/// archive is unchanged.
pub fn peek(archive: &Path, inner: &str, password: Option<&str>) -> Result<PathBuf, String> {
    let archive = first_volume(archive);
    let fmt = kind(&archive).ok_or("це не архів")?;
    let inner = norm(inner);
    let (all, charset) = items(&archive, password)?;
    let it = all.iter().find(|i| i.path == inner).ok_or_else(|| format!("у архіві немає «{inner}»"))?.clone();
    let (len, mt, ns) = key_of(&archive);
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in archive.to_string_lossy().bytes().chain(inner.bytes()).chain(format!("{len}{mt}{ns}").bytes()) {
        h = (h ^ b as u64).wrapping_mul(0x100_0000_01b3);
    }
    let base = std::env::temp_dir().join("rustlift-peek").join(format!("{h:016x}"));
    let at = inner.split('/').fold(base.clone(), |p, c| p.join(c));
    if fs::symlink_metadata(&at).is_ok() {
        return Ok(at);
    }
    let _ = fs::create_dir_all(base.parent().unwrap_or(&base));
    let work = base.with_file_name(format!(".rlarc-peek-{h:016x}-{}", TMP_N.fetch_add(1, Ordering::Relaxed)));
    fs::create_dir_all(&work).map_err(|e| e.to_string())?;
    let cmds = if use_bsdtar(fmt, charset, &all) {
        vec![bsdtar(&archive, charset, &work, &[&it])]
    } else {
        let mut cmds = chain(&archive, fmt, &["x", "-y", "-bso0", "-bsp1", "-spd"], Some(&work))?;
        cmds.last_mut().expect("one command at least").arg("--").arg(&it.raw);
        cmds
    };
    let job = Job::default();
    let r = run_chain(&job, cmds, None, password, &|_| {}).map(|_| {
        fix_names(&work, &all, charset);
        clean_junk(&work);
    });
    if let Err(e) = r {
        let _ = fs::remove_dir_all(&work);
        return Err(e);
    }
    let _ = fs::remove_dir_all(&base);
    fs::rename(&work, &base).map_err(|e| e.to_string())?;
    if fs::symlink_metadata(&at).is_ok() { Ok(at) } else { Err(format!("«{inner}» не витягнувся")) }
}

// ---------- compress ----------

#[derive(Deserialize, Debug, Clone)]
pub struct CompressOpts {
    pub paths: Vec<String>,
    #[serde(default = "zip_fmt")]
    pub format: String,
    /// Archive name without extension; empty = by content.
    #[serde(default)]
    pub name: String,
    /// Encrypts the archive (7z: AES-256 with hidden file names). Goes through stdin, never an argument.
    #[serde(default)]
    pub password: Option<String>,
}

fn zip_fmt() -> String {
    "zip".into()
}

/// Today's date as YYYY-MM-DD (local time).
pub fn today() -> String {
    // SAFETY: time/localtime_r with valid pointers.
    unsafe {
        let t = libc::time(std::ptr::null_mut());
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&t, &mut tm);
        format!("{:04}-{:02}-{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday)
    }
}

/// The name a new archive gets by its content: one item → its name, several → "Архів 2026-12-05".
pub fn default_name(paths: &[PathBuf]) -> String {
    match paths {
        [one] => one.file_name().map(|n| n.to_string_lossy().nfc().collect()).unwrap_or_else(|| "Архів".into()),
        _ => format!("Архів {}", today()),
    }
}

pub fn start_compress(o: CompressOpts) -> Result<u64, String> {
    let paths: Vec<PathBuf> = o.paths.iter().map(PathBuf::from).collect();
    check_compress(&paths, &o.format)?;
    seven()?;
    let (id, job) = ops::register_job();
    job.describe("стискання", &paths);
    thread::spawn(move || {
        let r = compress(&job, &o);
        job.finish(r);
    });
    Ok(id)
}

fn check_compress(paths: &[PathBuf], format: &str) -> Result<PathBuf, String> {
    if paths.is_empty() {
        return Err("нічого не вибрано".into());
    }
    if format != "zip" && format != "7z" {
        return Err(format!("невідомий формат «{format}»"));
    }
    let parent = paths[0].parent().ok_or("шлях без теки")?.to_path_buf();
    if paths.iter().any(|p| p.parent() != Some(parent.as_path())) {
        return Err("усе, що стискаємо, має лежати в одній теці".into());
    }
    if let Some(p) = paths.iter().find(|p| fs::symlink_metadata(p).is_err()) {
        return Err(format!("немає {}", p.display()));
    }
    Ok(parent)
}

/// Compresses on the calling thread (tests use this directly).
pub fn compress(job: &Job, o: &CompressOpts) -> Result<(), String> {
    let paths: Vec<PathBuf> = o.paths.iter().map(PathBuf::from).collect();
    let parent = check_compress(&paths, &o.format)?;
    let mut name = o.name.trim().to_string();
    if name.is_empty() {
        name = default_name(&paths);
    }
    let dot = format!(".{}", o.format);
    if name.to_lowercase().ends_with(&dot) {
        name.truncate(name.len() - dot.len());
    }
    if name.contains('/') || name.is_empty() {
        return Err("недопустима назва".into());
    }
    let (mut bytes, mut files) = (0u64, 0u64);
    for p in &paths {
        let (b, f) = ops::measure_content(p).map_err(|e| e.to_string())?;
        bytes += b;
        files += f;
    }
    job.total_bytes.store(bytes, Ordering::Relaxed);
    job.total_files.store(files, Ordering::Relaxed);
    job.begin();
    let tmp = tmp_in(&parent, &o.format);
    let first = paths[0].clone();
    let report = |f: f64| {
        job.set_item(&first, Some(f));
        job.done_bytes.store((f.clamp(0.0, 1.0) * bytes as f64) as u64, Ordering::Relaxed);
    };
    let pw = o.password.as_deref().filter(|p| !p.is_empty());
    if pw.is_some() && o.format == "zip" && !pw.unwrap_or("").is_ascii() {
        return Err("для zip пароль лише латиницею й цифрами — вибери 7z".into());
    }
    let mut c = Command::new(seven()?);
    c.args(["a", "-y", "-bso0", "-bsp1", "-mx=5"]).arg(format!("-t{}", o.format));
    if o.format == "zip" {
        c.arg("-mcu=on");
    }
    if pw.is_some() {
        // `-p` without a value asks on stdin («Enter» + «Verify»), so the password never shows in `ps`.
        c.arg("-p");
        c.arg(if o.format == "7z" { "-mhe=on" } else { "-mem=AES256" });
    }
    c.args(["-xr!.DS_Store", "-xr!._*", "-xr!__MACOSX", "-xr!.rlarc-*", "-xr!.rlconv-*"]).arg(&tmp).arg("--");
    for p in &paths {
        c.arg(p.file_name().unwrap_or_default());
    }
    let twice = pw.map(|p| format!("{p}\n{p}"));
    let r = run_chain(job, vec![c], Some(&parent), twice.as_deref(), &report);
    job.set_item(&first, None);
    if let Err(e) = r {
        remove_ours(&tmp);
        return Err(e);
    }
    let dest = {
        let _g = reserve_lock().lock().unwrap();
        let dest = free_name(&parent, &name, &o.format);
        if let Err(e) = fs::rename(&tmp, &dest) {
            remove_ours(&tmp);
            return Err(format!("не вдалося назвати {}: {e}", dest.display()));
        }
        dest
    };
    job.done_files.store(files, Ordering::Relaxed);
    job.done_bytes.store(bytes, Ordering::Relaxed);
    job.push_pair(&first, &dest);
    Ok(())
}
