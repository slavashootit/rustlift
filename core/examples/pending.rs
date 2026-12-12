//! Manual check of the "waits for a disk" queue (T9) against the real registry.
//! `pending list` — what waits; `pending add copy|move <dest> <src>...` — queue as the window would;
//! `pending retry <id>`, `pending cancel <id>` — the sidebar's right-click actions.
//! Uses ~/Library/Application Support/Rustlift/{volumes.json,pending.json}; quit Rustlift first.

use rlcore::ops::Kind;
use rlcore::pending::Queue;
use rlcore::volumes::Volume;
use std::path::PathBuf;

fn main() {
    let home = std::env::var("HOME").unwrap();
    let dir = PathBuf::from(home).join("Library/Application Support/Rustlift");
    let vols: Vec<Volume> = std::fs::read(dir.join("volumes.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    // The registry has no "online" flag on disk: a disk is plugged in when its mount point exists.
    let vols: Vec<Volume> = vols.into_iter().map(|mut v| { v.online = std::path::Path::new(&v.path).exists(); v }).collect();
    let mut q = Queue::open(&dir.join("pending.json"));
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("add") if args.len() >= 4 => {
            let kind = if args[1] == "move" { Kind::Move } else { Kind::Copy };
            let srcs: Vec<PathBuf> = args[3..].iter().map(PathBuf::from).collect();
            let a = q.add(kind, &srcs, &PathBuf::from(&args[2]), &vols).expect("queue");
            println!("зараз: {:?}", a.now);
            match a.task {
                Some(t) => println!("у черзі #{}: {} файлів, чекає {:?}", t.id, t.files, t.missing),
                None => println!("черга не потрібна"),
            }
        }
        Some("retry") if args.len() == 2 => match q.retry(args[1].parse().unwrap_or(0), &vols) {
            Ok(t) => println!("#{} знову чекає {:?}", t.id, t.missing),
            Err(e) => println!("не вийшло: {e}"),
        },
        Some("cancel") if args.len() == 2 => println!("прибрано: {}", q.cancel(args[1].parse().unwrap_or(0)).unwrap_or(false)),
        _ => {
            for t in &q.tasks {
                println!("#{} {} {} файлів → {} [{}] {}", t.id, t.kind, t.files, t.dest.shown(), t.state, t.note);
            }
            if q.tasks.is_empty() {
                println!("черга порожня");
            }
        }
    }
}
