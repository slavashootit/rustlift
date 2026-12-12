//! Disk space from a catalog: folder sizes, what kind of data fills them, and what heavy media
//! could leave the system disk. Works for unplugged disks too: only the catalog is read.

use crate::index::Catalog;
use serde::Serialize;
use std::collections::VecDeque;
use std::time::Instant;

pub const KINDS: [&str; 6] = ["video", "photo", "audio", "project", "archive", "other"];
const OTHER: usize = 5;
const NONE: u32 = u32::MAX;

pub fn kind_of(name: &str) -> usize {
    let Some((_, ext)) = name.rsplit_once('.') else { return OTHER };
    match ext.to_ascii_lowercase().as_str() {
        "mov" | "mp4" | "m4v" | "mxf" | "mkv" | "avi" | "mts" | "m2ts" | "webm" | "mpg" | "mpeg" | "3gp" | "braw" | "r3d"
        | "insv" | "lrv" | "hevc" => 0,
        "jpg" | "jpeg" | "png" | "heic" | "tif" | "tiff" | "dng" | "webp" | "exr" | "cr2" | "cr3" | "arw" | "nef" | "raf"
        | "orf" | "rw2" | "gif" | "bmp" => 1,
        "wav" | "mp3" | "aac" | "m4a" | "flac" | "aif" | "aiff" | "ogg" | "opus" => 2,
        "drp" | "drt" | "dra" | "blend" | "blend1" | "psd" | "psb" | "aep" | "prproj" | "fcpxml" | "c4d" | "fbx" | "glb"
        | "obj" | "usdz" | "abc" => 3,
        "zip" | "rar" | "7z" | "tar" | "gz" | "tgz" | "bz2" | "xz" | "dmg" | "iso" | "pkg" => 4,
        _ => OTHER,
    }
}

/// Totals for every node of one catalog, computed once and cached on the catalog.
pub struct Agg {
    pub size: Vec<u64>,
    pub files: Vec<u32>,
    pub newest: Vec<i64>,
    /// Byte split by kind, only for folders (`slot[i]` indexes it).
    slot: Vec<u32>,
    dist: Vec<[u64; 6]>,
    /// Children of node i: `kids[start[i]..start[i + 1]]`.
    start: Vec<u32>,
    kids: Vec<u32>,
    pub roots: Vec<u32>,
}

impl Agg {
    pub fn build(c: &Catalog) -> Agg {
        let n = c.nodes.len();
        let mut start = vec![0u32; n + 1];
        let mut roots = Vec::new();
        for (i, node) in c.nodes.iter().enumerate() {
            if node.parent == NONE || node.parent as usize >= n {
                roots.push(i as u32);
            } else {
                start[node.parent as usize + 1] += 1;
            }
        }
        for i in 0..n {
            start[i + 1] += start[i];
        }
        let mut fill = start.clone();
        let mut kids = vec![0u32; start[n] as usize];
        for (i, node) in c.nodes.iter().enumerate() {
            let p = node.parent as usize;
            if node.parent != NONE && p < n {
                kids[fill[p] as usize] = i as u32;
                fill[p] += 1;
            }
        }
        // Breadth-first order from the roots, then fold sizes bottom-up.
        let mut order = Vec::with_capacity(n);
        let mut q: VecDeque<u32> = roots.iter().copied().collect();
        while let Some(i) = q.pop_front() {
            order.push(i);
            q.extend(&kids[start[i as usize] as usize..start[i as usize + 1] as usize]);
        }
        let mut size = vec![0u64; n];
        let mut files = vec![0u32; n];
        let mut newest = vec![0i64; n];
        let mut slot = vec![NONE; n];
        let mut dist: Vec<[u64; 6]> = Vec::new();
        for (i, node) in c.nodes.iter().enumerate() {
            if node.is_dir {
                slot[i] = dist.len() as u32;
                dist.push([0; 6]);
            } else {
                size[i] = node.size;
                files[i] = 1;
                newest[i] = node.mtime;
            }
        }
        for &i in order.iter().rev() {
            let i = i as usize;
            let p = c.nodes[i].parent;
            if p == NONE || p as usize >= n {
                continue;
            }
            let p = p as usize;
            size[p] += size[i];
            files[p] += files[i];
            newest[p] = newest[p].max(newest[i]);
            let add = if c.nodes[i].is_dir { dist[slot[i] as usize] } else {
                let mut d = [0; 6];
                d[kind_of(&c.nodes[i].name)] = c.nodes[i].size;
                d
            };
            let ps = slot[p] as usize;
            for k in 0..6 {
                dist[ps][k] += add[k];
            }
        }
        Agg { size, files, newest, slot, dist, start, kids, roots }
    }

    pub fn children(&self, i: u32) -> &[u32] {
        &self.kids[self.start[i as usize] as usize..self.start[i as usize + 1] as usize]
    }

    pub fn dist(&self, c: &Catalog, i: u32) -> [u64; 6] {
        if c.nodes[i as usize].is_dir {
            self.dist[self.slot[i as usize] as usize]
        } else {
            let mut d = [0; 6];
            d[kind_of(&c.nodes[i as usize].name)] = c.nodes[i as usize].size;
            d
        }
    }

    fn main_kind(&self, c: &Catalog, i: u32) -> &'static str {
        let d = self.dist(c, i);
        let (k, v) = d.iter().enumerate().max_by_key(|(_, v)| **v).unwrap();
        if *v == 0 { KINDS[OTHER] } else { KINDS[k] }
    }
}

#[derive(Serialize, Debug, Clone)]
pub struct Item {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub files: u32,
    pub mtime: i64,
    pub kind: &'static str,
}

#[derive(Serialize, Debug)]
pub struct Crumb {
    pub name: String,
    pub path: String,
}

#[derive(Serialize, Debug)]
pub struct Share {
    pub kind: &'static str,
    pub bytes: u64,
}

#[derive(Serialize, Debug)]
pub struct Tree {
    pub uuid: String,
    pub volume: String,
    pub scanned_at: i64,
    /// Folder shown ("" = the whole catalog when it has several roots).
    pub path: String,
    /// The disk's own root, for breadcrumbs ("" when there are several roots).
    pub root: String,
    /// Folders from the top of the disk down to `path`, for breadcrumbs (the disk itself not included).
    pub crumbs: Vec<Crumb>,
    pub size: u64,
    pub files: u32,
    pub dist: Vec<Share>,
    pub children: Vec<Item>,
    pub rest_count: usize,
    pub rest_size: u64,
    pub millis: f64,
}

fn item(c: &Catalog, a: &Agg, i: u32) -> Item {
    let n = &c.nodes[i as usize];
    let name = if n.parent == NONE { n.name.trim_end_matches('/').rsplit('/').next().unwrap_or(&n.name).to_string() } else { n.name.clone() };
    Item {
        name,
        path: c.path_of(i),
        is_dir: n.is_dir,
        size: a.size[i as usize],
        files: a.files[i as usize],
        mtime: if n.is_dir { a.newest[i as usize] } else { n.mtime },
        kind: a.main_kind(c, i),
    }
}

/// Finds the node for `path`, or None for the virtual top of a multi-root catalog.
fn locate(c: &Catalog, a: &Agg, path: &str) -> Result<Option<u32>, String> {
    let path = path.trim_end_matches('/');
    if path.is_empty() {
        return Ok(if a.roots.len() == 1 { Some(a.roots[0]) } else { None });
    }
    let want: String = unicode_normalization::UnicodeNormalization::nfc(path).collect();
    let root = a
        .roots
        .iter()
        .copied()
        .filter(|&r| {
            let rp = c.nodes[r as usize].name.trim_end_matches('/');
            want == rp || want.starts_with(&format!("{rp}/")) || rp.is_empty()
        })
        .max_by_key(|&r| c.nodes[r as usize].name.len())
        .ok_or_else(|| format!("теки «{path}» нема в каталозі"))?;
    let rp = c.nodes[root as usize].name.trim_end_matches('/').to_string();
    let mut cur = root;
    for part in want[rp.len()..].split('/').filter(|s| !s.is_empty()) {
        cur = *a
            .children(cur)
            .iter()
            .find(|&&k| c.nodes[k as usize].name == part)
            .ok_or_else(|| format!("теки «{path}» нема в каталозі"))?;
    }
    Ok(Some(cur))
}

/// The node for a full path, if the catalog has it.
pub fn find(c: &Catalog, path: &str) -> Option<u32> {
    if path.trim_end_matches('/').is_empty() {
        return None;
    }
    locate(c, c.space(), path).ok().flatten()
}

pub fn tree(c: &Catalog, path: &str, limit: usize) -> Result<Tree, String> {
    let t0 = Instant::now();
    let a = c.space();
    let at = locate(c, a, path)?;
    let (kids, size, files, dist): (Vec<u32>, u64, u32, [u64; 6]) = match at {
        Some(i) => (a.children(i).to_vec(), a.size[i as usize], a.files[i as usize], a.dist(c, i)),
        None => {
            let mut d = [0; 6];
            for &r in &a.roots {
                let x = a.dist(c, r);
                for k in 0..6 {
                    d[k] += x[k];
                }
            }
            (a.roots.clone(), a.roots.iter().map(|&r| a.size[r as usize]).sum(), a.roots.iter().map(|&r| a.files[r as usize]).sum(), d)
        }
    };
    let mut crumbs = Vec::new();
    let mut cur = at.unwrap_or(NONE);
    while cur != NONE && (cur as usize) < c.nodes.len() {
        let n = &c.nodes[cur as usize];
        let is_root = n.parent == NONE;
        if is_root && a.roots.len() == 1 {
            break;
        }
        let name = if is_root { n.name.trim_end_matches('/').rsplit('/').next().unwrap_or(&n.name).to_string() } else { n.name.clone() };
        crumbs.push(Crumb { name, path: c.path_of(cur) });
        cur = n.parent;
    }
    crumbs.reverse();
    let mut kids = kids;
    kids.sort_by(|&x, &y| a.size[y as usize].cmp(&a.size[x as usize]).then_with(|| c.nodes[x as usize].name.cmp(&c.nodes[y as usize].name)));
    let shown = kids.len().min(limit);
    let rest_size = kids[shown..].iter().map(|&k| a.size[k as usize]).sum();
    let children = kids[..shown].iter().map(|&k| item(c, a, k)).collect();
    Ok(Tree {
        uuid: c.uuid.clone(),
        volume: c.name.clone(),
        scanned_at: c.scanned_at,
        path: at.map(|i| c.path_of(i)).unwrap_or_default(),
        root: if a.roots.len() == 1 { c.path_of(a.roots[0]) } else { String::new() },
        crumbs,
        size,
        files,
        dist: KINDS.iter().zip(dist).map(|(&kind, bytes)| Share { kind, bytes }).collect(),
        children,
        rest_count: kids.len() - shown,
        rest_size,
        millis: t0.elapsed().as_secs_f64() * 1000.0,
    })
}

#[derive(Serialize, Debug)]
pub struct Advice {
    pub items: Vec<Item>,
    pub count: usize,
    pub total: u64,
}

const BUNDLES: &[&str] = &["app", "photoslibrary", "fcpbundle", "logicx", "musiclibrary", "tvlibrary", "imovielibrary", "band"];
const CODE_DIRS: &[&str] = &["target", "build", "node_modules", "DerivedData", "Pods", "vendor"];

fn movable(c: &Catalog, i: u32) -> bool {
    let n = &c.nodes[i as usize];
    if n.name.starts_with('.') {
        return false;
    }
    let mut p = n.parent;
    while p != NONE && (p as usize) < c.nodes.len() {
        let d = &c.nodes[p as usize];
        if d.parent == NONE {
            // Root of the scan: /Applications holds apps, not media.
            return !d.name.trim_end_matches('/').ends_with("/Applications");
        }
        if d.name.starts_with('.') || CODE_DIRS.contains(&d.name.as_str()) {
            return false;
        }
        if let Some((_, ext)) = d.name.rsplit_once('.')
            && BUNDLES.contains(&ext.to_ascii_lowercase().as_str())
        {
            return false;
        }
        p = d.parent;
    }
    true
}

/// Heavy media, projects and archives that could leave this disk, biggest first.
pub fn advice(c: &Catalog, min_bytes: u64, limit: usize) -> Advice {
    let a = c.space();
    let mut found: Vec<u32> = c
        .nodes
        .iter()
        .enumerate()
        .filter(|(_, n)| !n.is_dir && n.size >= min_bytes && kind_of(&n.name) != OTHER)
        .map(|(i, _)| i as u32)
        .filter(|&i| movable(c, i))
        .collect();
    found.sort_by(|&x, &y| c.nodes[y as usize].size.cmp(&c.nodes[x as usize].size));
    let total = found.iter().map(|&i| c.nodes[i as usize].size).sum();
    Advice { count: found.len(), total, items: found.iter().take(limit).map(|&i| item(c, a, i)).collect() }
}
