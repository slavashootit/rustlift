// cargo run --release --example nav -- [today|yesterday|week] ["запит для ⌘P"…]
// Read-only look at the real catalogs: «Що змінилось» and the catalog part of ⌘P (empty history, nothing saved).
use rlcore::{index, nav, volumes::Volume};
use std::path::{Path, PathBuf};

fn main() {
    let sup = PathBuf::from(std::env::var("HOME").unwrap()).join("Library/Application Support/Rustlift");
    let t = std::time::Instant::now();
    index::init(&sup.join("index"));
    println!("каталоги: {:.0} мс", t.elapsed().as_secs_f64() * 1000.0);
    // The registry, with "online" checked right now (read only).
    let mut vols: Vec<Volume> = std::fs::read(sup.join("volumes.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    for v in &mut vols { v.online = !v.path.is_empty() && Path::new(&v.path).exists(); }
    let mut args = std::env::args().skip(1);
    let range = args.next().unwrap_or_else(|| "today".into());
    let c = nav::changed_named(&range, &vols, &[]);
    println!("«{range}»: {} файлів у {} теках на {} дисках за {:.0} мс", c.total, c.groups.len(), c.disks, c.millis);
    let mut big: Vec<_> = c.groups.iter().collect();
    big.sort_by_key(|a| std::cmp::Reverse(a.count));
    println!("  найбільші групи:");
    for g in big.iter().take(15) {
        println!("  {:>5}  {} | {}", g.count, g.volume, g.folder);
    }
    println!("  найсвіжіші:");
    for g in c.groups.iter().take(8) {
        println!("  {:>5}  {} | {}", g.count, g.volume, g.folder);
    }
    for q in args {
        let mut h = nav::History::default();
        let j = nav::jump(&mut h, &q, 8, &vols, nav::now());
        println!("⌘P «{q}»: {} за {:.1} мс", j.hits.len(), j.millis);
        for x in &j.hits { println!("    [{}] {} | {}", x.state, x.volume, x.path); }
    }
}
