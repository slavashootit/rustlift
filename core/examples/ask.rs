//! Manual check of the assistant from the terminal: `cargo run --release --example ask -- "запит" ...`.
use rlcore::{assistant, index};

fn main() {
    let dir = std::path::PathBuf::from(std::env::var("HOME").unwrap()).join("Library/Application Support/Rustlift/index");
    index::init(&dir);
    let (today, _) = assistant::local_today();
    for q in std::env::args().skip(1) {
        let plan = assistant::understand(&q, today, &assistant::disk_names());
        let chips: Vec<String> = plan.chips.iter().map(|c| format!("{}: {}", c.0, c.1)).collect();
        let a = assistant::run(plan, 5);
        let v = serde_json::to_value(&a).unwrap();
        println!("«{q}» → {} | знайдено {}", chips.join(" · "), v["results"]["total"]);
        for h in v["results"]["hits"].as_array().unwrap().iter().take(3) {
            println!("    {}", h["path"].as_str().unwrap_or(""));
        }
    }
}
