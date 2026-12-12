//! Dry run of project discovery on the real folders: `cargo run --release --example projects`.
use rlcore::{index, projects};

fn main() {
    let home = std::path::PathBuf::from(std::env::var("HOME").unwrap());
    index::init(&home.join("Library/Application Support/Rustlift/index"));
    let cats = index::catalogs();
    let found = projects::discover(&home.join("Documents/Claude/Projects"), &cats);
    let mut reg = projects::Registry::default();
    projects::merge(&mut reg, found);
    let act = projects::activity(&reg, &cats);
    let mut ps = reg.projects.clone();
    ps.sort_by_key(|p| -act[&p.id]);
    for p in ps {
        let media: Vec<&str> = p.folders.iter().skip(1).map(|f| f.split("/PROJECTS/").nth(1).unwrap_or(f)).collect();
        println!("{:<26} {:>10}  {}  {}", p.name, act[&p.id], media.join(" + "), p.notes.join("; "));
    }
}
