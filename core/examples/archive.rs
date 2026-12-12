//! Manual check (T16): `cargo run --release --example archive -- ls <archive[/inner]> [password]`
//! or `… -- x <archive> [dest]` (extracts next to it or into dest; originals stay).
use rlcore::archive::{self, ExtractOpts};
use rlcore::ops::Job;
use std::path::Path;

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    match a.first().map(String::as_str) {
        Some("ls") if a.len() >= 2 => match archive::dir(Path::new(&a[1]), a.get(2).map(String::as_str), true) {
            Ok(l) => {
                for e in l.entries {
                    println!("{}{:>12}  {}", if e.is_dir { "d" } else { "-" }, e.size, e.name);
                }
            }
            Err(e) => eprintln!("помилка: {e}"),
        },
        Some("items") if a.len() >= 2 => match archive::items(Path::new(&a[1]), a.get(2).map(String::as_str)) {
            Ok((v, cs)) => {
                println!("кодування: {cs}");
                for i in v.iter() {
                    println!("{} {:?} ← {:?}", if i.is_dir { "d" } else { "-" }, i.path, i.raw);
                }
            }
            Err(e) => eprintln!("помилка: {e}"),
        },
        Some("x") if a.len() >= 2 => {
            let job = Job::default();
            let o = ExtractOpts { archive: a[1].clone(), dest: a.get(2).cloned().unwrap_or_default(), ..Default::default() };
            match archive::extract(&job, &o) {
                Ok(()) => job.status().pairs.iter().for_each(|p| println!("→ {}", p.1)),
                Err(e) => eprintln!("помилка: {e}"),
            }
        }
        _ => eprintln!("archive ls|items <архів[/тека]> [пароль]  ·  archive x <архів> [куди]"),
    }
}
