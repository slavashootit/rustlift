//! Registry of every disk Rustlift has seen, so unplugged ones stay visible ("у шухляді").

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Volume {
    pub uuid: String,
    pub name: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub total: u64,
    #[serde(default)]
    pub free: u64,
    #[serde(default)]
    pub fs: String,
    #[serde(default)]
    pub removable: bool,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub last_seen: i64,
    /// Mounted from a disk image (a .dmg installer and the like): shown while mounted, never remembered.
    #[serde(default)]
    pub image: bool,
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

pub fn key(v: &Volume) -> String {
    if v.uuid.is_empty() { format!("name:{}", v.name) } else { v.uuid.clone() }
}

/// Merges the mounted volumes into the registry file and returns mounted + remembered offline ones.
/// Only removable disks are remembered while offline: internal ones never go "into the drawer".
pub fn merge(registry: &Path, mounted: Vec<Volume>) -> std::io::Result<Vec<Volume>> {
    let mut known: Vec<Volume> = fs::read(registry)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    let t = now();
    let mut out = Vec::new();
    for mut v in mounted {
        v.online = true;
        v.last_seen = t;
        if v.image {
            known.retain(|k| key(k) != key(&v));
        } else if let Some(k) = known.iter_mut().find(|k| key(k) == key(&v)) {
            *k = v.clone();
        } else if v.removable {
            known.push(v.clone());
        }
        out.push(v);
    }
    for k in &mut known {
        if !out.iter().any(|v| key(v) == key(k)) {
            k.online = false;
            if k.removable {
                out.push(k.clone());
            }
        }
    }
    if let Some(dir) = registry.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = registry.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_vec_pretty(&known)?)?;
    fs::rename(tmp, registry)?;
    Ok(out)
}

/// Removes an unplugged disk from the registry (the user's «Забути диск»). A disk that is plugged in again
/// is simply remembered anew by the next `merge`.
pub fn forget(registry: &Path, key_of: &str) -> std::io::Result<bool> {
    let mut known: Vec<Volume> = fs::read(registry)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    let before = known.len();
    known.retain(|k| key(k) != key_of);
    if known.len() == before {
        return Ok(false);
    }
    let tmp = registry.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_vec_pretty(&known)?)?;
    fs::rename(tmp, registry)?;
    Ok(true)
}

#[cfg(test)]
mod forget_tests {
    use super::*;
    #[test]
    fn forget_removes_only_that_disk() {
        let dir = std::env::temp_dir().join(format!("rl-forget-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let reg = dir.join("volumes.json");
        let v = |u: &str| Volume { uuid: u.into(), name: u.into(), path: String::new(), total: 0, free: 0, fs: String::new(), removable: true, online: true, last_seen: 0, image: false };
        merge(&reg, vec![v("A"), v("B")]).unwrap();
        assert!(forget(&reg, "B").unwrap());
        assert!(!forget(&reg, "B").unwrap());
        let out = merge(&reg, vec![]).unwrap();
        assert_eq!(out.iter().map(|x| x.uuid.as_str()).collect::<Vec<_>>(), vec!["A"]);
        fs::remove_dir_all(dir).ok();
    }
}

#[cfg(test)]
mod image_tests {
    use super::*;
    #[test]
    fn disk_images_are_never_remembered() {
        let dir = std::env::temp_dir().join(format!("rl-image-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let reg = dir.join("volumes.json");
        let v = |u: &str, image: bool| Volume { uuid: u.into(), name: u.into(), path: String::new(), total: 0, free: 0, fs: String::new(), removable: true, online: true, last_seen: 0, image };
        let shown = merge(&reg, vec![v("DISK", false), v("DMG", true)]).unwrap();
        assert_eq!(shown.len(), 2);
        let later = merge(&reg, vec![]).unwrap();
        assert_eq!(later.iter().map(|x| x.uuid.as_str()).collect::<Vec<_>>(), vec!["DISK"]);
        fs::remove_dir_all(dir).ok();
    }
}
