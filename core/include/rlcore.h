// C interface of the Rust core. Every char* result is JSON; free it with rl_free.
#include <stdbool.h>
#include <stdint.h>
void rl_free(char *p);
char *rl_version(void);
char *rl_list_dir(const char *path, bool show_hidden);
char *rl_job_start(uint8_t kind, const char *srcs_json, const char *dest_dir); // kind: 0 copy, 1 move
char *rl_job_status(uint64_t id);
char *rl_job_files(uint64_t id);
void rl_job_pause(uint64_t id, uint8_t paused);
void rl_job_move(uint64_t id, uint8_t up);
void rl_job_cancel(uint64_t id);
char *rl_mkdir(const char *dir, const char *name);
char *rl_rename(const char *path, const char *new_name);
char *rl_volumes_merge(const char *registry, const char *mounted_json);
char *rl_volume_forget(const char *registry, const char *key);
char *rl_media_probe(const char *cache_file, const char *paths_json);
char *rl_index_init(const char *dir);
char *rl_index_scan(const char *uuid, const char *name, const char *roots_json);
char *rl_index_status(void);
char *rl_index_search(const char *query, uint32_t limit);
char *rl_index_live(const char *paths_json);
char *rl_space_tree(const char *uuid, const char *path, uint32_t limit);
char *rl_space_advice(const char *uuid, uint32_t min_mb, uint32_t limit);
char *rl_dupes_start(uint32_t min_mb, const char *uuids_json, const char *cache_file);
char *rl_dupes_status(void);
char *rl_dupes_result(void);
void rl_dupes_cancel(void);
char *rl_pending_open(const char *file);
char *rl_pending_add(uint8_t kind, const char *srcs_json, const char *dest_dir, const char *volumes_json); // {now, task}
char *rl_pending_poll(const char *volumes_json); // {tasks, started, notices}
char *rl_pending_list(void);
char *rl_pending_cancel(uint64_t id);
char *rl_pending_retry(uint64_t id, const char *volumes_json);
char *rl_pending_retarget(uint64_t id, const char *dest_dir, const char *volumes_json);
char *rl_convert_targets(const char *paths_json);
char *rl_convert_start(const char *paths_json, const char *opts_json);
char *rl_archive_dir(const char *path, const char *password, bool show_hidden); // Listing | need-password | wrong-password
char *rl_archive_split(const char *path); // {archive, inner} | null
char *rl_archive_kind(const char *path); // {archive, first, default_name}
char *rl_archive_extract(const char *opts_json); // {archive, items, dest, password} → job id
char *rl_archive_compress(const char *opts_json); // {paths, format, name} → job id
char *rl_archive_default_name(const char *paths_json);
char *rl_archive_peek(const char *opts_json); // {archive, items: [inner], password} → path
char *rl_projects_open(const char *file, const char *root, bool rediscover);
char *rl_projects_save(const char *file, const char *registry_json);
char *rl_assist(const char *text, uint32_t limit);
char *rl_projects_suggest(const char *typed, uint32_t limit); // [{name, folders, score}]
char *rl_projects_source(const char *file, const char *root);
char *rl_assist_plan(const char *plan_json, uint32_t limit);
char *rl_agent_prompt(void);                                      // T23: system prompt for the search conversation
char *rl_agent_final(const char *text);                           // T23: {reply, show, action, folder_name, suggestions, structured}
char *rl_agent_run(const char *args_json, uint32_t limit);        // T23: search_files args → {plan, results}
char *rl_refine(const char *prev_json, const char *text, uint32_t limit); // T23: instant follow-up → {plan, results} or error
char *rl_rename_preview(const char *paths_json, const char *spec_json); // T11: {rows, changed, conflicts}
char *rl_rename_apply(const char *paths_json, const char *spec_json);   // [[old, new]]
char *rl_rename_pairs(const char *pairs_json);                          // all-or-nothing, for ⌘Z
char *rl_winfix_scan(const char *paths_json);                           // {issues, scanned, problems}
char *rl_winfix_apply(const char *paths_json);                          // [[old, new]]
char *rl_eject_check(const char *mount, const char *uuid, bool holders); // T12: {jobs, holders, siblings, exfat, nfd, nfd_warning…}
char *rl_eject(const char *mount, const char *uuid, bool all, bool force); // T12: {ok, ejected, error, dissenters}
char *rl_nav_open(const char *file);                                       // T13: folders known
char *rl_nav_visit(const char *path);
char *rl_nav_jump(const char *query, uint32_t limit, const char *volumes_json); // {hits:[{path,name,volume,state,source,visits,last,score}], forgotten, millis}
char *rl_nav_changed(const char *range, const char *volumes_json, const char *live_json); // today|yesterday|week → {total, disks, groups}
char *rl_shelf_open(const char *file, const char *volumes_json);         // {rows, here, drawer, gone, bytes}
char *rl_shelf_add(const char *adds_json, const char *volumes_json);
char *rl_shelf_remove(const char *paths_json, const char *volumes_json);
char *rl_shelf_clear(const char *volumes_json);
char *rl_shelf_state(const char *volumes_json);
char *rl_shelf_moved(const char *pairs_json, bool drop, const char *volumes_json);
char *rl_settings_open(const char *file);                    // T15: {settings, state: ok|new|migrated|newer|broken, note}
char *rl_settings_save(const char *file, const char *json);  // normalized settings as written
char *rl_settings_defaults(void);
char *rl_settings_palette(void);                             // {accents:[{id,name,dark,light}], dark:{role:hex}, light:{role:hex}}
char *rl_palette_rank(const char *items_json, const char *query, uint32_t limit); // T17: [{id, score}]
char *rl_offload_plan(const char *root, const char *dest, const char *card_id, const char *history);  // T26: {card, items, to_copy, before, need, free, enough…}
char *rl_offload_start(const char *root, const char *dest, const char *card_id, const char *history); // T26: job id
char *rl_offload_report(uint64_t id);                                                                 // T26: {items, copied, failed, safe_to_format…}
char *rl_offload_mute(const char *card_id, const char *history, bool on);
