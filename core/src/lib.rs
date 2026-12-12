//! rlcore — the Rust core of Rustlift. C ABI, every call returns a JSON string
//! that the caller frees with `rl_free`. Shape: {"ok":true,"data":...} or {"ok":false,"error":"..."}.

pub mod agent;
pub mod archive;
pub mod assistant;
pub mod convert;
pub mod dupes;
pub mod eject;
pub mod index;
pub mod lexicon;
pub mod list;
pub mod media;
pub mod nav;
pub mod offload;
pub mod ops;
pub mod palette;
pub mod pending;
pub mod projects;
pub mod rename;
pub mod settings;
pub mod shelf;
pub mod space;
pub mod volumes;

use serde::Serialize;
use std::ffi::{CStr, CString, c_char};
use std::path::{Path, PathBuf};

fn reply<T: Serialize>(r: Result<T, String>) -> *mut c_char {
    let v = match r {
        Ok(data) => serde_json::json!({ "ok": true, "data": data }),
        Err(e) => serde_json::json!({ "ok": false, "error": e }),
    };
    CString::new(v.to_string()).unwrap_or_default().into_raw()
}

/// # Safety
/// `p` must be NULL or a valid NUL-terminated string.
unsafe fn arg(p: *const c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    // SAFETY: guaranteed by the caller.
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

/// Frees a string returned by any `rl_*` call.
///
/// # Safety
/// `p` must come from an `rl_*` call and be freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_free(p: *mut c_char) {
    if !p.is_null() {
        // SAFETY: allocated by CString::into_raw in `reply`.
        drop(unsafe { CString::from_raw(p) });
    }
}

/// # Safety
/// `path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_list_dir(path: *const c_char, show_hidden: bool) -> *mut c_char {
    let path = unsafe { arg(path) };
    reply(list::list_dir(Path::new(&path), show_hidden).map_err(|e| e.to_string()))
}

fn parse_paths(json: &str) -> Result<Vec<PathBuf>, String> {
    serde_json::from_str::<Vec<String>>(json).map(|v| v.into_iter().map(PathBuf::from).collect()).map_err(|e| e.to_string())
}

/// `srcs_json` is a JSON array of paths. Returns the job id.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_job_start(kind: u8, srcs_json: *const c_char, dest_dir: *const c_char) -> *mut c_char {
    let (srcs, dest) = unsafe { (arg(srcs_json), arg(dest_dir)) };
    let k = if kind == 1 { ops::Kind::Move } else { ops::Kind::Copy };
    reply(parse_paths(&srcs).map(|s| ops::start_job(k, s, PathBuf::from(dest))))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_job_status(id: u64) -> *mut c_char {
    reply(ops::get_job(id).map(|j| j.status()).ok_or_else(|| "немає такого завдання".to_string()))
}

/// Every file of a copy / move with its progress (empty for other jobs).
#[unsafe(no_mangle)]
pub extern "C" fn rl_job_files(id: u64) -> *mut c_char {
    reply(ops::get_job(id).map(|j| j.files()).ok_or_else(|| "немає такого завдання".to_string()))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_job_pause(id: u64, paused: u8) {
    ops::pause_job(id, paused != 0);
}

/// One place up (`up` = 1) or down in the queue.
#[unsafe(no_mangle)]
pub extern "C" fn rl_job_move(id: u64, up: u8) {
    ops::move_job(id, up != 0);
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_job_cancel(id: u64) {
    ops::cancel_job(id);
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_mkdir(dir: *const c_char, name: *const c_char) -> *mut c_char {
    let (dir, name) = unsafe { (arg(dir), arg(name)) };
    reply(ops::make_dir(Path::new(&dir), &name).map(|p| p.to_string_lossy().into_owned()).map_err(|e| e.to_string()))
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_rename(path: *const c_char, new_name: *const c_char) -> *mut c_char {
    let (path, name) = unsafe { (arg(path), arg(new_name)) };
    reply(ops::rename(Path::new(&path), &name).map(|p| p.to_string_lossy().into_owned()).map_err(|e| e.to_string()))
}

/// `mounted_json` is a JSON array of volumes; returns mounted + remembered offline disks.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_volumes_merge(registry: *const c_char, mounted_json: *const c_char) -> *mut c_char {
    let (reg, json) = unsafe { (arg(registry), arg(mounted_json)) };
    let r = serde_json::from_str::<Vec<volumes::Volume>>(&json)
        .map_err(|e| e.to_string())
        .and_then(|m| volumes::merge(Path::new(&reg), m).map_err(|e| e.to_string()));
    reply(r)
}

/// Forgets an unplugged disk: removes it from the registry and drops its catalog. `key` is the uuid
/// (or `name:<name>` for disks without one).
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_volume_forget(registry: *const c_char, key: *const c_char) -> *mut c_char {
    let (reg, key) = unsafe { (arg(registry), arg(key)) };
    index::forget(&key);
    reply(volumes::forget(Path::new(&reg), &key).map_err(|e| e.to_string()))
}

/// `paths_json` is a JSON array of paths; `cache_file` is where results are remembered.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_media_probe(cache_file: *const c_char, paths_json: *const c_char) -> *mut c_char {
    let (cache, json) = unsafe { (arg(cache_file), arg(paths_json)) };
    if !cache.is_empty() {
        media::use_cache_file(Path::new(&cache));
    }
    reply(parse_paths(&json).map(|p| media::probe_many(&p)))
}

/// Loads saved catalogs from `dir`. Call once at start.
///
/// # Safety
/// `dir` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_index_init(dir: *const c_char) -> *mut c_char {
    let dir = unsafe { arg(dir) };
    index::init(Path::new(&dir));
    reply(Ok::<_, String>(index::status()))
}

/// Starts scanning a disk in the background. `roots_json` is a JSON array of folders.
///
/// # Safety
/// All arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_index_scan(uuid: *const c_char, name: *const c_char, roots_json: *const c_char) -> *mut c_char {
    let (uuid, name, roots) = unsafe { (arg(uuid), arg(name), arg(roots_json)) };
    reply(parse_paths(&roots).map(|r| index::start_scan(uuid, name, r)))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_index_status() -> *mut c_char {
    reply(Ok::<_, String>(index::status()))
}

/// Tells the search about paths that just changed (created, modified, renamed or removed): found at once, before any rescan.
///
/// # Safety
/// `paths_json` must be a valid NUL-terminated string (a JSON array of paths).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_index_live(paths_json: *const c_char) -> *mut c_char {
    let json = unsafe { arg(paths_json) };
    reply(parse_paths(&json).map(|p| index::live_add(&p.iter().map(|x| x.to_string_lossy().into_owned()).collect::<Vec<_>>())))
}

/// # Safety
/// `query` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_index_search(query: *const c_char, limit: u32) -> *mut c_char {
    let q = unsafe { arg(query) };
    reply(Ok::<_, String>(index::search(&q, limit as usize)))
}

/// Understands a request with the fast rule layer and runs the search. Returns {plan, results}.
///
/// # Safety
/// `text` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_assist(text: *const c_char, limit: u32) -> *mut c_char {
    let text = unsafe { arg(text) };
    let (today, _) = assistant::local_today();
    let list = projects::for_filter();
    let plan = assistant::understand_p(&text, today, &assistant::disk_names(), &list);
    reply(Ok::<_, String>(assistant::run_with(plan, limit as usize, &list)))
}

/// Projects a typed `#…` could mean, best first: [{name, folders, score}] (T8).
///
/// # Safety
/// `typed` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_projects_suggest(typed: *const c_char, limit: u32) -> *mut c_char {
    let typed = unsafe { arg(typed) };
    let out: Vec<serde_json::Value> = projects::suggest(&typed, limit as usize)
        .into_iter()
        .map(|(p, score)| serde_json::json!({ "name": p.name, "folders": p.folders, "score": score }))
        .collect();
    reply(Ok::<_, String>(out))
}

/// Where the project filter takes projects from (registry file, folder of project texts).
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_projects_source(file: *const c_char, root: *const c_char) -> *mut c_char {
    let (file, root) = unsafe { (arg(file), arg(root)) };
    projects::set_source(Path::new(&file), Path::new(&root));
    reply(Ok::<_, String>(true))
}

/// Runs a plan produced elsewhere (Claude). Returns {plan, results}.
///
/// # Safety
/// `plan_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_assist_plan(plan_json: *const c_char, limit: u32) -> *mut c_char {
    let json = unsafe { arg(plan_json) };
    reply(
        serde_json::from_str::<assistant::Plan>(&json)
            .map_err(|e| format!("план не розібрано: {e}"))
            .map(|p| assistant::run(p, limit as usize)),
    )
}

/// T23: the system prompt for the conversational search (today, disks, projects, rules).
#[unsafe(no_mangle)]
pub extern "C" fn rl_agent_prompt() -> *mut c_char {
    reply(Ok::<_, String>(agent::system_prompt()))
}

/// T23: reads Claude's last message → {reply, show, action, folder_name, suggestions, structured}.
///
/// # Safety
/// `text` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_agent_final(text: *const c_char) -> *mut c_char {
    let text = unsafe { arg(text) };
    reply(Ok::<_, String>(agent::parse_final(&text)))
}

/// T23: runs search_files arguments (from Claude's `show` or its last tool call) → {plan, results}.
///
/// # Safety
/// `args_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_agent_run(args_json: *const c_char, limit: u32) -> *mut c_char {
    let json = unsafe { arg(args_json) };
    reply(
        serde_json::from_str::<serde_json::Value>(&json)
            .map_err(|e| format!("аргументи не розібрано: {e}"))
            .map(|v| {
                let list = projects::for_filter();
                assistant::run_with(agent::plan_from_args_with(&v, &list), limit as usize, &list)
            }),
    )
}

/// T23: a follow-up that only narrows the previous plan («лише відео», «без чернеток») → {plan, results},
/// or an error when it needs Claude.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_refine(prev_json: *const c_char, text: *const c_char, limit: u32) -> *mut c_char {
    let (prev, text) = unsafe { (arg(prev_json), arg(text)) };
    let Ok(prev) = serde_json::from_str::<assistant::Plan>(&prev) else { return reply(Err::<(), _>("план не розібрано".to_string())) };
    let (today, _) = assistant::local_today();
    let list = projects::for_filter();
    reply(
        assistant::refine(&prev, &text, today, &assistant::disk_names(), &list)
            .map(|p| assistant::run_with(p, limit as usize, &list))
            .ok_or_else(|| "потрібен Claude".to_string()),
    )
}

/// Space map of one folder of a catalog ("" = the disk's top).
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_space_tree(uuid: *const c_char, path: *const c_char, limit: u32) -> *mut c_char {
    let (uuid, path) = unsafe { (arg(uuid), arg(path)) };
    reply(index::catalog(&uuid).ok_or_else(|| "каталогу цього диска ще нема".to_string()).and_then(|c| space::tree(&c, &path, limit as usize)))
}

/// Heavy media that could leave a disk, biggest first.
///
/// # Safety
/// `uuid` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_space_advice(uuid: *const c_char, min_mb: u32, limit: u32) -> *mut c_char {
    let uuid = unsafe { arg(uuid) };
    reply(index::catalog(&uuid).ok_or_else(|| "каталогу цього диска ще нема".to_string()).map(|c| space::advice(&c, min_mb as u64 * 1_000_000, limit as usize)))
}

/// Opens the project registry (`file`), discovering projects in `root` on first start or when asked.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_projects_open(file: *const c_char, root: *const c_char, rediscover: bool) -> *mut c_char {
    let (file, root) = unsafe { (arg(file), arg(root)) };
    reply(projects::open(Path::new(&file), Path::new(&root), rediscover))
}

/// Saves the registry and returns it with fresh activity times.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_projects_save(file: *const c_char, registry_json: *const c_char) -> *mut c_char {
    let (file, json) = unsafe { (arg(file), arg(registry_json)) };
    reply(
        serde_json::from_str::<projects::Registry>(&json)
            .map_err(|e| format!("реєстр не розібрано: {e}"))
            .and_then(|r| {
                projects::save(Path::new(&file), &r)?;
                let activity = projects::activity(&r, &index::catalogs());
                Ok(projects::Loaded { registry: r, activity, added: 0 })
            }),
    )
}

/// Starts a duplicate search in the background. `uuids_json`: JSON array of catalog ids, `[]` = all.
/// `cache_file`: where hashes are remembered ("" = no cache). Returns false if one is already running.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_dupes_start(min_mb: u32, uuids_json: *const c_char, cache_file: *const c_char) -> *mut c_char {
    let (json, cache) = unsafe { (arg(uuids_json), arg(cache_file)) };
    let uuids = if json.trim().is_empty() { Ok(Vec::new()) } else { serde_json::from_str::<Vec<String>>(&json).map_err(|e| e.to_string()) };
    let cache = (!cache.is_empty()).then(|| PathBuf::from(cache));
    reply(uuids.map(|u| dupes::start(min_mb as u64 * 1_000_000, u, cache)))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_dupes_status() -> *mut c_char {
    reply(Ok::<_, String>(dupes::status()))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_dupes_result() -> *mut c_char {
    reply(dupes::result_json().ok_or_else(|| "пошук дублікатів ще не закінчено".to_string()))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_dupes_cancel() {
    dupes::cancel();
}

fn parse_vols(json: &str) -> Result<Vec<volumes::Volume>, String> {
    serde_json::from_str(json).map_err(|e| format!("диски не розібрано: {e}"))
}

/// Opens the queue of jobs that wait for a disk (T9). Returns its tasks.
///
/// # Safety
/// `file` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pending_open(file: *const c_char) -> *mut c_char {
    let file = unsafe { arg(file) };
    reply(Ok::<_, String>(pending::open_global(Path::new(&file))))
}

/// Splits a transfer into what runs now and what waits for a disk: {now: [path], task: Task|null}.
/// `volumes_json`: the registry (mounted + unplugged disks).
///
/// # Safety
/// All strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pending_add(kind: u8, srcs_json: *const c_char, dest_dir: *const c_char, volumes_json: *const c_char) -> *mut c_char {
    let (srcs, dest, vols) = unsafe { (arg(srcs_json), arg(dest_dir), arg(volumes_json)) };
    let k = if kind == 1 { ops::Kind::Move } else { ops::Kind::Copy };
    reply(parse_paths(&srcs).and_then(|s| {
        let v = parse_vols(&vols)?;
        pending::with(|q| q.add(k, &s, Path::new(&dest), &v).map_err(|e| e.to_string()))
    }))
}

/// Advances the queue for the disks mounted now: {tasks, started, notices}.
///
/// # Safety
/// `volumes_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pending_poll(volumes_json: *const c_char) -> *mut c_char {
    let vols = unsafe { arg(volumes_json) };
    reply(parse_vols(&vols).and_then(|v| pending::with(|q| Ok(q.poll(&v)))))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_pending_list() -> *mut c_char {
    reply(pending::with(|q| Ok(q.tasks.clone())))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_pending_cancel(id: u64) -> *mut c_char {
    reply(pending::with(|q| q.cancel(id).map_err(|e| e.to_string())))
}

/// # Safety
/// `volumes_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pending_retry(id: u64, volumes_json: *const c_char) -> *mut c_char {
    let vols = unsafe { arg(volumes_json) };
    reply(parse_vols(&vols).and_then(|v| pending::with(|q| q.retry(id, &v))))
}

/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pending_retarget(id: u64, dest_dir: *const c_char, volumes_json: *const c_char) -> *mut c_char {
    let (dest, vols) = unsafe { (arg(dest_dir), arg(volumes_json)) };
    reply(parse_vols(&vols).and_then(|v| pending::with(|q| q.retarget(id, Path::new(&dest), &v))))
}

/// Conversions that fit the given files (T14): `[{id, group, title, count}]`.
///
/// # Safety
/// `paths_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_convert_targets(paths_json: *const c_char) -> *mut c_char {
    let paths = unsafe { arg(paths_json) };
    reply(parse_paths(&paths).map(|p| convert::targets(&p)))
}

/// Starts a conversion as an ordinary job (status, cancel: `rl_job_status` / `rl_job_cancel`). Returns the job id.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_convert_start(paths_json: *const c_char, opts_json: *const c_char) -> *mut c_char {
    let (paths, opts) = unsafe { (arg(paths_json), arg(opts_json)) };
    reply(parse_paths(&paths).and_then(|p| {
        let o: convert::Opts = serde_json::from_str(&opts).map_err(|e| e.to_string())?;
        convert::start(p, o)
    }))
}

/// One folder of an archive as an ordinary listing (T16). Errors `need-password` / `wrong-password` ask for a password.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings (`password` may be NULL or empty).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_dir(path: *const c_char, password: *const c_char, show_hidden: bool) -> *mut c_char {
    let (path, pw) = unsafe { (arg(path), arg(password)) };
    reply(archive::dir(Path::new(&path), (!pw.is_empty()).then_some(pw.as_str()), show_hidden))
}

/// A path that runs through an archive: {archive, inner} or null.
///
/// # Safety
/// `path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_split(path: *const c_char) -> *mut c_char {
    let path = unsafe { arg(path) };
    reply(Ok::<_, String>(archive::split(Path::new(&path)).map(|(a, i)| serde_json::json!({ "archive": a, "inner": i }))))
}

/// Whether a file is an archive we open (any volume of a split one): {archive: bool, first: path}.
///
/// # Safety
/// `path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_kind(path: *const c_char) -> *mut c_char {
    let path = unsafe { arg(path) };
    let p = Path::new(&path);
    reply(Ok::<_, String>(serde_json::json!({ "archive": archive::is_archive(p), "first": archive::first_volume(p), "default_name": archive::default_name(&[p.to_path_buf()]) })))
}

/// Starts an extraction job: {archive, items, dest, password}. Returns the job id.
///
/// # Safety
/// `opts_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_extract(opts_json: *const c_char) -> *mut c_char {
    let opts = unsafe { arg(opts_json) };
    reply(serde_json::from_str::<archive::ExtractOpts>(&opts).map_err(|e| e.to_string()).and_then(archive::start_extract))
}

/// Starts a compression job: {paths, format: zip|7z, name}. Returns the job id.
///
/// # Safety
/// `opts_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_compress(opts_json: *const c_char) -> *mut c_char {
    let opts = unsafe { arg(opts_json) };
    reply(serde_json::from_str::<archive::CompressOpts>(&opts).map_err(|e| e.to_string()).and_then(archive::start_compress))
}

/// The name a new archive of these files gets ("тека", "Архів 2026-12-05").
///
/// # Safety
/// `paths_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_default_name(paths_json: *const c_char) -> *mut c_char {
    let paths = unsafe { arg(paths_json) };
    reply(parse_paths(&paths).map(|p| archive::default_name(&p)))
}

/// Extracts one inner item into a private temporary folder (Quick Look, open): {archive, items: [inner], password}.
///
/// # Safety
/// `opts_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_archive_peek(opts_json: *const c_char) -> *mut c_char {
    let opts = unsafe { arg(opts_json) };
    reply(serde_json::from_str::<archive::ExtractOpts>(&opts).map_err(|e| e.to_string()).and_then(|o| {
        let inner = o.items.first().cloned().unwrap_or_default();
        archive::peek(Path::new(&o.archive), &inner, o.password.as_deref().filter(|p| !p.is_empty()))
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_version() -> *mut c_char {
    reply(Ok::<_, String>(env!("CARGO_PKG_VERSION")))
}

fn pairs_out(p: Vec<(PathBuf, PathBuf)>) -> Vec<(String, String)> {
    p.into_iter().map(|(a, b)| (a.to_string_lossy().into_owned(), b.to_string_lossy().into_owned())).collect()
}

fn rename_spec(json: &str) -> Result<rename::Spec, String> {
    serde_json::from_str(json).map_err(|e| e.to_string())
}

/// Batch rename preview (T11): `{rows:[{path, old, new, error}], changed, conflicts}`.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_rename_preview(paths_json: *const c_char, spec_json: *const c_char) -> *mut c_char {
    let (paths, spec) = unsafe { (arg(paths_json), arg(spec_json)) };
    reply(parse_paths(&paths).and_then(|p| rename::preview(&p, &rename_spec(&spec)?)))
}

/// Builds the preview again and renames all-or-nothing. Returns `[[old, new]]` for ⌘Z.
///
/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_rename_apply(paths_json: *const c_char, spec_json: *const c_char) -> *mut c_char {
    let (paths, spec) = unsafe { (arg(paths_json), arg(spec_json)) };
    reply(parse_paths(&paths).and_then(|p| rename::apply(&p, &rename_spec(&spec)?)).map(pairs_out))
}

/// Runs ready `[[from, to]]` pairs all-or-nothing (⌘Z of a batch or of a Windows fix). Returns how many.
///
/// # Safety
/// `pairs_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_rename_pairs(pairs_json: *const c_char) -> *mut c_char {
    let pairs = unsafe { arg(pairs_json) };
    reply(
        serde_json::from_str::<Vec<(String, String)>>(&pairs)
            .map_err(|e| e.to_string())
            .and_then(|v| {
                let n = v.len();
                rename::run_pairs(&v.into_iter().map(|(a, b)| (PathBuf::from(a), PathBuf::from(b))).collect::<Vec<_>>()).map(|_| n)
            }),
    )
}

/// Names Windows won't take, in the items and inside them: `{issues, scanned, problems}`.
///
/// # Safety
/// `paths_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_winfix_scan(paths_json: *const c_char) -> *mut c_char {
    let paths = unsafe { arg(paths_json) };
    reply(parse_paths(&paths).map(|p| rename::win_scan(&p)))
}

/// Scans again and fixes all-or-nothing. Returns `[[old, new]]` for ⌘Z.
///
/// # Safety
/// `paths_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_winfix_apply(paths_json: *const c_char) -> *mut c_char {
    let paths = unsafe { arg(paths_json) };
    reply(parse_paths(&paths).and_then(|p| rename::win_apply(&p)).map(pairs_out))
}

/// «Безпечно вийняти» (T12): jobs, programs with open files, siblings, exFAT/NFD for the disk at `mount`.
/// `uuid` is the catalog key; `holders` = false skips lsof.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_eject_check(mount: *const c_char, uuid: *const c_char, holders: bool) -> *mut c_char {
    let (m, u) = unsafe { (arg(mount), arg(uuid)) };
    reply(eject::check(Path::new(&m), &u, holders).map(|c| {
        let warn = eject::nfd_warning(&c);
        let mut v = serde_json::to_value(&c).unwrap_or_default();
        v["nfd_warning"] = serde_json::Value::String(warn);
        v
    }))
}

/// Ejects the disk at `mount`: all volumes of its physical disk when `all`, forced only when `force`.
/// Returns `{ok, ejected, error, dissenters}`.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_eject(mount: *const c_char, uuid: *const c_char, all: bool, force: bool) -> *mut c_char {
    let (m, u) = unsafe { (arg(mount), arg(uuid)) };
    reply(eject::eject(Path::new(&m), &u, all, force))
}


// MARK: navigation (T13)

fn vols_or_empty(json: &str) -> Result<Vec<volumes::Volume>, String> {
    if json.trim().is_empty() { Ok(Vec::new()) } else { parse_vols(json) }
}

/// Opens the folder history file. Returns how many folders it knows.
///
/// # Safety
/// `file` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_nav_open(file: *const c_char) -> *mut c_char {
    let file = unsafe { arg(file) };
    reply(Ok::<_, String>(nav::open_global(Path::new(&file))))
}

/// One more visit of a folder (saved at once).
///
/// # Safety
/// `path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_nav_visit(path: *const c_char) -> *mut c_char {
    let path = unsafe { arg(path) };
    reply(nav::visit_global(&path))
}

/// ⌘P: folders from the history (fuzzy, frequency × recency), then from the catalogs.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_nav_jump(query: *const c_char, limit: u32, volumes_json: *const c_char) -> *mut c_char {
    let (q, vols) = unsafe { (arg(query), arg(volumes_json)) };
    reply(vols_or_empty(&vols).map(|v| nav::jump_global(&q, limit as usize, &v)))
}

/// «Що змінилось»: `range` = today | yesterday | week; `live_json` — paths seen by FSEvents since launch.
///
/// # Safety
/// All strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_nav_changed(range: *const c_char, volumes_json: *const c_char, live_json: *const c_char) -> *mut c_char {
    let (range, vols, live) = unsafe { (arg(range), arg(volumes_json), arg(live_json)) };
    reply(vols_or_empty(&vols).and_then(|v| {
        let live: Vec<String> = if live.trim().is_empty() { Vec::new() } else { serde_json::from_str(&live).map_err(|e| e.to_string())? };
        Ok(nav::changed_named(&range, &v, &live))
    }))
}

/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_open(file: *const c_char, volumes_json: *const c_char) -> *mut c_char {
    let (file, vols) = unsafe { (arg(file), arg(volumes_json)) };
    reply(vols_or_empty(&vols).map(|v| shelf::open_global(Path::new(&file), &v)))
}

/// `adds_json`: [{path, uuid?, volume?, size?, is_dir?}].
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_add(adds_json: *const c_char, volumes_json: *const c_char) -> *mut c_char {
    let (adds, vols) = unsafe { (arg(adds_json), arg(volumes_json)) };
    reply(vols_or_empty(&vols).and_then(|v| {
        let a: Vec<shelf::Add> = serde_json::from_str(&adds).map_err(|e| e.to_string())?;
        shelf::with(&v, |s| {
            s.add(&a, &v, nav::now());
        })
    }))
}

/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_remove(paths_json: *const c_char, volumes_json: *const c_char) -> *mut c_char {
    let (paths, vols) = unsafe { (arg(paths_json), arg(volumes_json)) };
    reply(vols_or_empty(&vols).and_then(|v| {
        let p: Vec<String> = serde_json::from_str(&paths).map_err(|e| e.to_string())?;
        shelf::with(&v, |s| {
            s.remove(&p);
        })
    }))
}

/// Empties the shelf (only the references; files stay where they are).
///
/// # Safety
/// `volumes_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_clear(volumes_json: *const c_char) -> *mut c_char {
    let vols = unsafe { arg(volumes_json) };
    reply(vols_or_empty(&vols).and_then(|v| shelf::with(&v, |s| s.items.clear())))
}

/// # Safety
/// `volumes_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_state(volumes_json: *const c_char) -> *mut c_char {
    let vols = unsafe { arg(volumes_json) };
    reply(vols_or_empty(&vols).and_then(|v| shelf::with(&v, |_| {})))
}

/// Files moved by a job: `[[from, to]]`; `drop` — the shelf's own «move here» (references go), else they follow.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_shelf_moved(pairs_json: *const c_char, drop: bool, volumes_json: *const c_char) -> *mut c_char {
    let (pairs, vols) = unsafe { (arg(pairs_json), arg(volumes_json)) };
    reply(vols_or_empty(&vols).and_then(|v| {
        let p: Vec<(String, String)> = serde_json::from_str(&pairs).map_err(|e| e.to_string())?;
        shelf::with(&v, |s| {
            s.moved(&p, drop);
        })
    }))
}

// MARK: settings (T15)

/// Reads the settings file (migrating, or setting a damaged file aside). Returns {settings, state, note}.
///
/// # Safety
/// `file` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_settings_open(file: *const c_char) -> *mut c_char {
    let file = unsafe { arg(file) };
    reply(Ok::<_, String>(settings::open(Path::new(&file))))
}

/// Normalizes and saves; returns what was written.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_settings_save(file: *const c_char, json: *const c_char) -> *mut c_char {
    let (file, json) = unsafe { (arg(file), arg(json)) };
    reply(
        serde_json::from_str::<serde_json::Value>(&json)
            .map_err(|e| e.to_string())
            .and_then(|v| settings::save(Path::new(&file), &settings::from_value(&v).0).map_err(|e| e.to_string())),
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_settings_defaults() -> *mut c_char {
    reply(Ok::<_, String>(settings::Settings::default()))
}

/// Accents (dark and light variants) and the theme tokens.
#[unsafe(no_mangle)]
pub extern "C" fn rl_settings_palette() -> *mut c_char {
    reply(Ok::<_, String>(settings::palette()))
}

/// ⌘K palette (T17): `items_json` = [{id, title, group, words, context, recent}] → [{id, score}], best first.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_palette_rank(items_json: *const c_char, query: *const c_char, limit: u32) -> *mut c_char {
    let (items, q) = unsafe { (arg(items_json), arg(query)) };
    reply(serde_json::from_str::<Vec<palette::Item>>(&items).map_err(|e| e.to_string()).map(|v| palette::rank(&v, &q, limit as usize)))
}

// ── T26: розвантаження картки камери ──

/// What is on a card and what a folder would get: `dest` empty — only what the history knows (the banner).
/// `card_id` empty — the core asks `diskutil`; `history` empty — the default (or RUSTLIFT_OFFLOAD_HISTORY).
///
/// # Safety
/// All arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_offload_plan(root: *const c_char, dest: *const c_char, card_id: *const c_char, history: *const c_char) -> *mut c_char {
    let (root, dest, id, h) = unsafe { (arg(root), arg(dest), arg(card_id), arg(history)) };
    reply(offload::plan(Path::new(&root), Path::new(&dest), &id, &offload::history_file(&h)))
}

/// Starts an offload as an ordinary job (`rl_job_status` / `rl_job_cancel`). Returns the job id.
///
/// # Safety
/// All arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_offload_start(root: *const c_char, dest: *const c_char, card_id: *const c_char, history: *const c_char) -> *mut c_char {
    let (root, dest, id, h) = unsafe { (arg(root), arg(dest), arg(card_id), arg(history)) };
    reply(offload::start(PathBuf::from(root), PathBuf::from(dest), id, offload::history_file(&h)))
}

/// The report of a finished offload job: per clip status and `safe_to_format`.
#[unsafe(no_mangle)]
pub extern "C" fn rl_offload_report(id: u64) -> *mut c_char {
    reply(offload::report(id).ok_or_else(|| "ще йде".to_string()))
}

/// «Не пропонувати для цього диска» (`on`) or back.
///
/// # Safety
/// Both strings must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_offload_mute(card_id: *const c_char, history: *const c_char, on: bool) -> *mut c_char {
    let (id, h) = unsafe { (arg(card_id), arg(history)) };
    reply(offload::mute(&offload::history_file(&h), &id, on))
}
