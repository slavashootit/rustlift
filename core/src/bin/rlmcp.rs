//! `rlmcp` — Rustlift's read-only search tools for Claude (T23), MCP over stdio.
//! Claude Code starts it from the config the window writes; it loads the catalogs once and answers
//! search_files / list_folder / media_info until Claude closes stdin.
use rlcore::{agent, index, media};
use std::path::PathBuf;

fn main() {
    let home = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    let base = std::env::var("RUSTLIFT_DATA").map(PathBuf::from).unwrap_or_else(|_| home.join("Library/Application Support/Rustlift"));
    index::init(&base.join("index"));
    media::use_cache_file(&base.join("media-cache.json"));
    if std::env::args().nth(1).as_deref() == Some("--prompt") {
        println!("{}", agent::system_prompt());
        return;
    }
    let stdin = std::io::stdin();
    agent::serve(stdin.lock(), std::io::stdout());
}
