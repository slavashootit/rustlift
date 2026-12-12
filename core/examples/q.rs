// cargo run --release --example q -- "запит" ["ще запит"…]
// The same path as the search field: the assistant's fast layer (with #проєкт and project names), then the catalogs.
use rlcore::{assistant, index, projects};

fn main() {
    let dir = dirs();
    let t = std::time::Instant::now();
    index::init(&dir);
    println!("завантаження каталогів: {:.0} мс", t.elapsed().as_secs_f64() * 1000.0);
    for s in index::status() { println!("  {} — {} об'єктів", s.name, s.files); }
    let t = std::time::Instant::now();
    let list = projects::for_filter();
    println!("проєктів для фільтра: {} за {:.0} мс", list.len(), t.elapsed().as_secs_f64() * 1000.0);
    let (today, _) = assistant::local_today();
    for q in std::env::args().skip(1) {
        let plan = assistant::understand_p(&q, today, &assistant::disk_names(), &list);
        let a = assistant::run_with(plan, 8, &list);
        let chips: Vec<String> = a.plan.chips.iter().map(|(k, v)| format!("{k}: {v}")).collect();
        println!("«{q}»: {}", chips.join(" · "));
        println!("  знайдено {} за {:.1} мс", a.results.total, a.results.millis);
        for h in &a.results.hits { println!("    {} | {}", h.volume, h.path); }
    }
}
fn dirs() -> std::path::PathBuf {
    std::path::PathBuf::from(std::env::var("HOME").unwrap()).join("Library/Application Support/Rustlift/index")
}
