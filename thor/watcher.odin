package thor

import "core:strings"
import "core:time"

import "../atomicfile"
import "../lang"
import "../prof"
import "../watch"

// Workspace file watcher wiring. The generic watcher (../watch) reports disk
// changes under the workspace root; here two subscribers consume them — the
// explorer (tree + git refresh), the open buffers (reload on external edits) and the
// language backends (a server's registered file watchers).

// Starts the watcher over the workspace and registers its subscribers. A watcher
// that fails to start (e.g. the workspace is not a real directory) leaves the
// editor fully functional, just without live disk updates.
thor_init_watcher :: proc(thor: ^Thor) {
    if thor.workspace_dir == "" {
        return
    }
    if !watch.watcher_init(&thor.watcher, thor.workspace_dir) {
        return
    }
    watch.watcher_subscribe(&thor.watcher, thor_watch_explorer, thor)
    watch.watcher_subscribe(&thor.watcher, thor_watch_content, thor)
    watch.watcher_subscribe(&thor.watcher, thor_watch_lang, thor)
}

// Floor between two watcher-driven git refreshes. The inflight/dirty pair
// collapses concurrent requests but has no time component, so a burst re-ran
// `git status` and `git diff` back to back for as long as it lasted.
GIT_STATUS_INTERVAL :: 250 * time.Millisecond

// Floor between two watcher-driven explorer rebuilds, so a build writing into the tree does not rebuild it every frame.
EXPLORER_REFRESH_INTERVAL :: 200 * time.Millisecond

// Run-loop tick: dispatch the buffered changes to the subscribers (which set the
// coalescing flags and kick reloads), then apply the batched explorer refresh at
// most once — a save or a `git` command can fire a burst of events. The
// quick-open index follows the same tree-shape signal, but on its own
// FILE_INDEX_INTERVAL throttle so a build writing into the tree cannot keep a
// walk permanently running. Git status has a shorter floor of its own; the flag
// stays set while it blocks, so the refresh lands on a later frame. An explicit
// action (a save, a menu refresh, a finished git op) calls
// thor_refresh_git_status directly and is never delayed.
thor_poll_watcher :: proc(thor: ^Thor) {
    prof.proc_scope()
    watch.watcher_poll(&thor.watcher)

    if thor.watch_tree_dirty && time.tick_since(thor.explorer_refresh_at) >= EXPLORER_REFRESH_INTERVAL {
        thor.watch_tree_dirty = false
        thor.explorer_refresh_at = time.tick_now()
        thor_explorer_refresh(thor)
        thor.file_index_dirty = true
    }
    if thor.watch_git_dirty && time.tick_since(thor.git_status_at) >= GIT_STATUS_INTERVAL {
        thor.watch_git_dirty = false
        thor_refresh_git_status(thor)
        // The open modal follows outside changes (a terminal commit, an
        // external editor) the same way the tree tint does.
        if thor.git_open {
            thor_git_op(thor, .Snapshot)
        }
    }
    if thor.file_index_dirty && time.tick_since(thor.file_index_at) >= FILE_INDEX_INTERVAL {
        thor.file_index_dirty = false
        thor_refresh_file_index(thor)
    }
}

thor_shutdown_watcher :: proc(thor: ^Thor) {
    prof.proc_scope()
    watch.watcher_destroy(&thor.watcher)
}

// Explorer subscriber: a created/deleted path changes the tree shape; any change
// (content included) can change git status. Both are coalesced to one refresh per
// poll via the dirty flags. A change reported on the root itself is the watcher's
// "events were lost" hint, so it refreshes the tree too. A git lock file is
// ignored: git status takes one itself, and a refresh on it never stops.
@(private = "file")
thor_watch_explorer :: proc(data: rawptr, change: watch.Change) {
    thor := cast(^Thor)data
    if thor_git_lock_path(change.path, thor.workspace_dir) || thor_atomic_temp_path(change.path) {
        return
    }
    root := thor_same_path(change.path, thor.workspace_dir)
    if change.kind != .Modified || root {
        thor.watch_tree_dirty = true
    }
    // Open buffers keep their text, so only a notice is due.
    if root && change.kind == .Deleted {
        thor_flash_status(thor, "The workspace folder was removed or moved", is_error = true)
    }
    thor.watch_git_dirty = true
}

// True for a `*.lock` file at any depth inside `<workspace>/.git/`. Either separator, mixed forms included.
thor_git_lock_path :: proc(path, workspace: string) -> bool {
    if !strings.has_suffix(path, ".lock") || workspace == "" {
        return false
    }
    base := strings.trim_right(workspace, "/\\")
    if len(path) <= len(base) {
        return false
    }
    for i in 0 ..< len(base) {
        if !thor_path_byte_equal(path[i], base[i]) {
            return false
        }
    }
    rest := path[len(base):]
    if rest[0] != '/' && rest[0] != '\\' {
        return false
    }
    rest = strings.trim_left(rest, "/\\")
    if len(rest) <= len(".git/.lock") {
        return false
    }
    for c, i in ".git/" {
        if !thor_path_byte_equal(rest[i], u8(c)) {
            return false
        }
    }
    return true
}

// True for the temp file a save writes beside its target. Either separator.
thor_atomic_temp_path :: proc(path: string) -> bool {
    base := path[strings.last_index_any(path, "/\\") + 1:]
    return atomicfile.is_temp_name(base)
}

// One path byte compare: `\` equals `/`, and Windows folds ASCII case.
@(private = "file")
thor_path_byte_equal :: proc(a, b: u8) -> bool {
    if a == b {
        return true
    }
    if (a == '/' || a == '\\') && (b == '/' || b == '\\') {
        return true
    }
    when ODIN_OS == .Windows {
        lower :: proc(c: u8) -> u8 {
            return c >= 'A' && c <= 'Z' ? c + 32 : c
        }
        return lower(a) == lower(b)
    } else {
        return false
    }
}

// Open-buffer subscriber: when a file open in a tab changes on disk, reload it.
// thor_reload_file guards the cases that must not reload (unsaved edits, our own
// save landing, an in-flight reload), so this just routes the path to its file.
@(private = "file")
thor_watch_content :: proc(data: rawptr, change: watch.Change) {
    thor := cast(^Thor)data
    if change.kind == .Deleted {
        return // a vanished file keeps its buffer so unsaved work can be re-saved
    }
    if file, _ := thor_find_open_file(thor, change.path); file != nil {
        thor_reload_file(thor, file)
    }
}

// Language subscriber: hands each change to the backends. The root's "events were lost" hint names no file.
@(private = "file")
thor_watch_lang :: proc(data: rawptr, change: watch.Change) {
    thor := cast(^Thor)data
    if thor_same_path(change.path, thor.workspace_dir) || thor_atomic_temp_path(change.path) {
        return
    }
    kind: lang.File_Change_Kind
    switch change.kind {
    case .Created:
        kind = .Created
    case .Modified:
        kind = .Changed
    case .Deleted:
        kind = .Deleted
    }
    changes := [1]lang.File_Change{{path = change.path, kind = kind}}
    lang.manager_files_changed(&thor.lang_manager, changes[:])
}
