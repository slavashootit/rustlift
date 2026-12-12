//! Manual space check from the terminal: `cargo run --release --example space -- [uuid-prefix] [path]`.
use rlcore::{index, space};

fn main() {
    let dir = dirs();
    index::init(&dir);
    let args: Vec<String> = std::env::args().skip(1).collect();
    for st in index::status() {
        if let Some(p) = args.first()
            && !st.uuid.starts_with(p.as_str())
            && !st.name.to_lowercase().contains(&p.to_lowercase())
        {
            continue;
        }
        let c = index::catalog(&st.uuid).unwrap();
        let t = space::tree(&c, args.get(1).map(String::as_str).unwrap_or(""), 12).unwrap();
        println!("== {} ({}) {} — {:.1} ГБ, {} файлів, {:.0} мс", t.volume, t.uuid, t.path, t.size as f64 / 1e9, t.files, t.millis);
        for i in &t.children {
            println!("  {:>8.2} ГБ  {:<8} {}", i.size as f64 / 1e9, i.kind, i.name);
        }
        if t.rest_count > 0 {
            println!("  {:>8.2} ГБ  ще {}", t.rest_size as f64 / 1e9, t.rest_count);
        }
        let a = space::advice(&c, 50_000_000, 8);
        println!("  поради: {} файлів, {:.1} ГБ", a.count, a.total as f64 / 1e9);
        for i in &a.items {
            println!("    {:>7.2} ГБ  {}", i.size as f64 / 1e9, i.path);
        }
    }
}

fn dirs() -> std::path::PathBuf {
    std::path::PathBuf::from(std::env::var("HOME").unwrap()).join("Library/Application Support/Rustlift/index")
}
