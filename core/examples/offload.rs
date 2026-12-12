// T26 by hand: `cargo run --release --example offload -- plan|run <картка> [<тека>]`
// History: RUSTLIFT_OFFLOAD_HISTORY or the real ~/Library/Application Support/Rustlift/offload.json.
use rlcore::{offload, ops};
use std::path::Path;

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    if a.len() < 2 {
        eprintln!("offload plan|run <картка> [<тека>]");
        std::process::exit(2);
    }
    let (root, dest) = (Path::new(&a[1]), Path::new(a.get(2).map(String::as_str).unwrap_or("")));
    let hist = offload::history_file("");
    match a[0].as_str() {
        "plan" => match offload::plan(root, dest, "", &hist) {
            Ok(mut p) => {
                let items = std::mem::take(&mut p.items);
                p.card.clips.clear();
                println!("{}", serde_json::to_string(&p).unwrap());
                for i in items {
                    eprintln!("{:7} {} → {}", i.action, i.rel, i.dest);
                }
            }
            Err(e) => { println!("{{\"error\":{e:?}}}"); std::process::exit(1) }
        },
        "run" => {
            let (_, job) = ops::register_job();
            let mut r = offload::run(&job, root, dest, "", &hist);
            for i in &r.items {
                eprintln!("{:7} {} → {}{}", i.status, i.rel, i.dest, i.error.as_ref().map(|e| format!(" ({e})")).unwrap_or_default());
            }
            r.items.clear();
            println!("{}", serde_json::to_string(&r).unwrap());
            if !r.safe_to_format { std::process::exit(1) }
        }
        _ => { eprintln!("plan|run"); std::process::exit(2) }
    }
}
