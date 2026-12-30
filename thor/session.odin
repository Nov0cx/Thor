package thor

// Per-workspace session state (open files, active tab, panel layout) persisted
// under <exe>/sessions/, keyed by absolute workspace path. The personal,
// ephemeral counterpart to the committable .thor/ config; no workspace init needed.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:os"
import "core:strings"

import "../atomicfile"
import "../editview"
import "../platform"
import "../prof"
import "../textedit"
import ui "../vendor/loom/loom"

// Where a file was left: caret and top row, as 0-based line and byte column.
File_View :: struct {
    line:     int,
    col:      int,
    top_line: int,
}

// On-disk shape of a session. Field names are the JSON keys.
@(private = "file")
Session :: struct {
    workspace:         string,
    open_files:        []string,
    // One entry per open_files entry; absent in an older session.
    file_views:        []File_View `json:",omitempty"`,
    active_file:       int,
    explorer_visible:  bool,
    console_visible:   bool,
    explorer_width:    f32,
    console_height:    f32,
    window_maximized:  bool,
    // Pane layout name; absent in a session written before layouts, which
    // the split_* fields describe.
    layout:            string,
    // Tab position each pane shows, pane 1 first.
    pane_files:        []int,
    col_weight:        [LAYOUT_MAX_COLUMNS]f32,
    row_weight:        [LAYOUT_MAX_COLUMNS][LAYOUT_MAX_ROWS]f32,
    // Read only, from a session written before layouts.
    split_visible:     bool `json:",omitempty"`,
    split_ratio:       f32  `json:",omitempty"`,
    split_second_file: int  `json:",omitempty"`,
    // Pane that had focus. An absent field reads as 0, so a session written
    // before this field restores focus to the first pane.
    active_pane:       int,
    // Name of the task the titlebar selector shows; the tasks themselves are
    // committed with the workspace, which one you last picked is not.
    active_task:       string,
    // The dock's own arrangement as Loom writes it (an ini section): which panel
    // sits in which slot, the splitter ratios, and where a panel toggled off goes
    // back to. Absent for a session written before this field, which arranges the
    // dock the default way.
    dock_layout:       string,
}

// Longest readable part a key keeps. The hash after it carries the identity, so
// a cut here only makes a name less readable, never ambiguous.
@(private = "file")
KEY_STEM_MAX :: 64

// A workspace path in its comparison form: lowercased on Windows (the only
// platform guaranteed case-insensitive), '/' separators, no trailing separator.
thor_normal_workspace :: proc(workspace_dir: string) -> string {
    cased := workspace_dir
    when ODIN_OS == .Windows {
        cased = strings.to_lower(workspace_dir, context.temp_allocator)
    }
    slashed, _ := strings.replace_all(cased, "\\", "/", context.temp_allocator)
    trimmed    := strings.trim_right(slashed, "/")
    if trimmed == "" {
        return slashed // a root path is separators only
    }
    return trimmed
}

// A workspace path as one filename-safe component: a readable part plus a hash
// of the normalized path. The readable part alone cannot identify a folder —
// every unsafe character becomes '-', so "C:\foo-bar" and "C:\foo\bar" share it
// — thus the hash is what keeps two folders apart. Keys both the session files
// and the window records, so the two always agree on a folder.
thor_path_key :: proc(workspace_dir: string, allocator := context.temp_allocator) -> string {
    normal := thor_normal_workspace(workspace_dir)
    b      := strings.builder_make(context.temp_allocator)
    for r in normal {
        if strings.builder_len(b) >= KEY_STEM_MAX {
            break
        }
        switch r {
        case 'a' ..= 'z', '0' ..= '9', '.', '_':
            strings.write_rune(&b, r)
        case:
            // Non-ASCII is a valid filename character on every target platform.
            strings.write_rune(&b, r >= 0x80 ? r : '-')
        }
    }
    return fmt.aprintf("%s-%016x", strings.to_string(b), hash.fnv64a(transmute([]u8)normal), allocator = allocator)
}

// Session file for a workspace: sessions/<path-key>.json.
@(private = "file")
thor_session_file :: proc(workspace_dir: string, allocator := context.temp_allocator) -> string {
    return strings.concatenate({"sessions/", thor_path_key(workspace_dir), ".json"}, allocator)
}

// The session file of the key that came before the hash: separators and the
// drive colon mapped to '-' and nothing else.
@(private = "file")
thor_legacy_session_file :: proc(workspace_dir: string, allocator := context.temp_allocator) -> string {
    lower := strings.to_lower(workspace_dir, context.temp_allocator)
    b     := strings.builder_make(context.temp_allocator)
    for r in lower {
        switch r {
        case ':', '/', '\\':
            strings.write_rune(&b, '-')
        case:
            strings.write_rune(&b, r)
        }
    }
    return strings.concatenate({"sessions/", strings.to_string(b), ".json"}, allocator)
}

// Moves a session written under the old key onto the new name, so an upgrade
// keeps a workspace's open files. That key was ambiguous, so the file can hold
// another folder's session — the workspace it records settles it.
@(private = "file")
thor_migrate_legacy_session :: proc(workspace_dir: string) {
    path   := thor_session_file(workspace_dir)
    legacy := thor_legacy_session_file(workspace_dir)
    if legacy == path || os.exists(path) || !os.exists(legacy) {
        return
    }
    data, read_err := os.read_entire_file(legacy, context.temp_allocator)
    if read_err != nil {
        return
    }
    session: Session
    if err := json.unmarshal(data, &session, allocator = context.temp_allocator); err != nil {
        return
    }
    if thor_normal_workspace(session.workspace) != thor_normal_workspace(workspace_dir) {
        return
    }
    if err := os.rename(legacy, path); err != nil {
        log.warnf("Could not move session %q to %q: %v", legacy, path, err)
    }
}

// Records the workspace of the most recent session, so a launch with no path
// argument reopens it. Lives next to the session files, i.e. relative to the
// exe directory.
@(private = "file")
LAST_WORKSPACE_FILE :: "sessions/last.txt"

// The workspace the last session ran in (owned), or "" when none is recorded or
// the folder is gone. Read at startup, after the CWD moved to the exe directory.
thor_last_workspace :: proc() -> string {
    data, read_err := os.read_entire_file(LAST_WORKSPACE_FILE, context.temp_allocator)
    if read_err != nil {
        return ""
    }
    path := strings.trim_space(string(data))
    if path == "" || !os.is_dir(path) {
        return ""
    }
    return strings.clone(path)
}

// Points the last-workspace record at `workspace`, so a bare launch reopens it.
// Written on every session save and right after a folder switch, so an unclean
// exit still comes back to the folder that was open.
thor_record_last_workspace :: proc(workspace: string) {
    // A pointer that a power loss damages only costs the reopen, so it skips the disk flush.
    if err := atomicfile.write(LAST_WORKSPACE_FILE, transmute([]u8)workspace, durable = false); err != nil {
        log.errorf("Could not write %q: %v", LAST_WORKSPACE_FILE, err)
    }
}

// Recently opened workspaces, most recent first, for the welcome page's
// picker. Lives next to the session files, i.e. relative to the exe directory.
RECENT_WORKSPACES_FILE :: "sessions/recent.json"
RECENT_WORKSPACES_MAX  :: 10

// The recorded recent workspaces (owned clones), pruned of folders that no
// longer exist. Missing or malformed file is an empty list.
thor_recent_workspaces :: proc(allocator := context.allocator) -> []string {
    data, read_err := os.read_entire_file(RECENT_WORKSPACES_FILE, context.temp_allocator)
    if read_err != nil {
        return nil
    }
    paths: []string
    if err := json.unmarshal(data, &paths, allocator = context.temp_allocator); err != nil {
        log.warnf("Ignoring malformed %q: %v", RECENT_WORKSPACES_FILE, err)
        return nil
    }
    kept := make([dynamic]string, 0, len(paths), allocator)
    for p in paths {
        if os.is_dir(p) {
            append(&kept, strings.clone(p, allocator))
        }
    }
    return kept[:]
}

// Moves `workspace` to the front of the recent list, dropping any existing
// entry for the same folder and capping the list at RECENT_WORKSPACES_MAX.
// Called whenever a workspace becomes active.
thor_record_recent_workspace :: proc(workspace: string) {
    prof.proc_scope()
    if workspace == "" {
        return
    }
    if !os.is_dir("sessions") {
        if err := os.make_directory("sessions"); err != nil {
            log.errorf("Could not create sessions dir: %v", err)
            return
        }
    }
    existing := thor_recent_workspaces(context.temp_allocator)
    normal   := thor_normal_workspace(workspace)
    kept     := make([dynamic]string, 0, len(existing) + 1, context.temp_allocator)
    append(&kept, workspace)
    for p in existing {
        if thor_normal_workspace(p) == normal {
            continue
        }
        if len(kept) >= RECENT_WORKSPACES_MAX {
            continue
        }
        append(&kept, p)
    }
    data, err := json.marshal(kept[:], {pretty = true}, context.temp_allocator)
    if err != nil {
        log.errorf("Could not marshal recent workspaces: %v", err)
        return
    }
    // Written before the first frame; a list that a power loss damages reads as empty.
    if werr := atomicfile.write(RECENT_WORKSPACES_FILE, data, durable = false); werr != nil {
        log.errorf("Could not write %q: %v", RECENT_WORKSPACES_FILE, werr)
    }
}

// Empties the recent workspace list.
thor_clear_recent_workspaces :: proc() -> bool {
    if !os.is_dir("sessions") {
        return true
    }
    if err := atomicfile.write(RECENT_WORKSPACES_FILE, transmute([]byte)string("[]"), durable = false); err != nil {
        log.errorf("Could not write %q: %v", RECENT_WORKSPACES_FILE, err)
        return false
    }
    return true
}

// Writes the current open files and panel layout to this workspace's session
// file, and points the last-workspace record at it. Called on shutdown, before
// any open-file state is torn down.
thor_save_session :: proc(thor: ^Thor) {
    prof.proc_scope()
    if thor.wait_mode {
        return
    }
    if !os.is_dir("sessions") {
        if err := os.make_directory("sessions"); err != nil {
            log.errorf("Could not create sessions dir: %v", err)
            return
        }
    }

    paths := make([dynamic]string, 0, len(thor.open_files), context.temp_allocator)
    views := make([dynamic]File_View, 0, len(thor.open_files), context.temp_allocator)
    for file in thor.open_files {
        if os.is_dir(file.path) {
            continue // a folder has no buffer; it would come back as a blank tab
        }
        append(&paths, file.path)
        append(&views, thor_file_view(thor, file))
    }

    session := Session{
        workspace = thor.workspace_dir,
        open_files = paths[:],
        file_views = views[:],
        active_file = thor.pane_file[0],
        explorer_visible = signal_get(&thor.explorer_visible),
        console_visible = signal_get(&thor.console_visible),
        explorer_width = thor.explorer_width,
        console_height = thor.console_height,
        window_maximized = thor.window_maximized,
        layout = LAYOUT_NAMES[thor.layout],
        pane_files = thor.pane_file[:thor_pane_count(thor)],
        col_weight = thor.col_weight,
        row_weight = thor.row_weight,
        active_pane = thor.active_pane,
        active_task = thor.active_task_name,
        dock_layout = thor_dock_layout(thor),
    }

    data, err := json.marshal(session, {pretty = true}, context.temp_allocator)
    if err != nil {
        log.errorf("Could not marshal session: %v", err)
        return
    }
    path := thor_session_file(thor.workspace_dir)
    if werr := atomicfile.write(path, data); werr != nil {
        log.errorf("Could not write session %q: %v", path, werr)
    }
    if thor.launch_dropped_held && thor.workspace_dir == "" {
        return
    }
    thor_record_last_workspace(thor.workspace_dir)
}

// The open file whose buffer `state` is, or nil.
thor_file_of_state :: proc(thor: ^Thor, state: ^textedit.State) -> ^Open_File {
    if state == nil {
        return nil
    }
    for file in thor.open_files {
        if &file.state == state {
            return file
        }
    }
    return nil
}

// Where `file` is now. A file still loading keeps what its restore holds.
@(private = "file")
thor_file_view :: proc(thor: ^Thor, file: ^Open_File) -> File_View {
    if !file.loaded {
        return file.restore_pending ? file.restore : File_View{}
    }
    caret := textedit.primary_cursor(&file.state).caret
    line  := textedit.state_line_index(&file.state, caret)
    top   := file.view_top
    for pane in 0 ..< thor_pane_count(thor) {
        if editor := thor_pane_editor(thor, pane); editor.state == &file.state {
            top = editview.editor_top_offset(editor)
            break
        }
    }
    return {line = line, col = max(caret - textedit.state_line_start(&file.state, line), 0), top_line = textedit.state_line_index(&file.state, top)}
}

// Applies the view a session restore left on a file whose text just landed.
// Positions past the end of a file that shrank land on its last line.
thor_apply_file_view :: proc(file: ^Open_File) {
    if !file.restore_pending {
        return
    }
    file.restore_pending = false
    count := textedit.state_line_count(&file.state)
    if count <= 0 {
        return
    }
    text  := textedit.text(&file.state)
    line  := clamp(file.restore.line, 0, count - 1)
    start := textedit.state_line_start(&file.state, line)
    end   := len(text)
    if line + 1 < count {
        end = max(textedit.state_line_start(&file.state, line + 1) - 1, start)
    }
    textedit.set_single_cursor(&file.state, clamp(start + max(file.restore.col, 0), start, end))
    top_line := clamp(file.restore.top_line, 0, count - 1)
    file.view_top = textedit.state_line_start(&file.state, top_line)
}

// What the dock holds now, for the session file. A workspace whose dock was
// never arranged this run — the welcome page, or a save before the first frame —
// keeps the layout it restored rather than writing an empty one over it.
@(private = "file")
thor_dock_layout :: proc(thor: ^Thor) -> string {
    if !thor.dock_seeded {
        return thor.dock_layout
    }
    b := strings.builder_make(context.temp_allocator)
    ui.dock_save(thor.dock_id, strings.to_writer(&b))
    return strings.to_string(b)
}

// A saved tab position moved through `remap`, or -1 when that entry was
// dropped. An out-of-range position is returned as it was, for the caller's
// own bounds check to reject.
@(private = "file")
thor_session_index :: proc(remap: []int, saved: int) -> int {
    if saved < 0 || saved >= len(remap) {
        return saved
    }
    return remap[saved]
}

// Restores this workspace's session: panel layout, reopened files, and active
// tab. Missing or malformed is a no-op. Must run after the UI is built and
// before thor_apply_layout_state.
thor_restore_session :: proc(thor: ^Thor) {
    prof.proc_scope()
    if thor.workspace_dir == "" || thor.wait_mode {
        return
    }
    // The dock belongs to the workspace, so it is re-arranged for this one: from
    // the layout below when there is one, from the default when the file is
    // missing or malformed. Dropped here, before any early return, or the
    // outgoing folder's layout would be saved over this one's.
    delete(thor.dock_layout)
    thor.dock_layout = ""
    thor.dock_seeded = false
    // The panes belong to the workspace too. The files open later, so this
    // only names the layout; thor_bind_extra_panes fills the panes.
    configured, forced := thor_configured_layout(thor)
    thor.layout = forced ? configured : .Single
    thor_pane_reset_weights(thor)
    thor.pane_file = -1
    thor.active_pane = 0

    thor_migrate_legacy_session(thor.workspace_dir)
    path           := thor_session_file(thor.workspace_dir)
    data, read_err := os.read_entire_file(path, context.temp_allocator)
    if read_err != nil {
        return
    }

    session: Session
    if err := json.unmarshal(data, &session, allocator = context.temp_allocator); err != nil {
        log.warnf("Ignoring malformed session %q: %v", path, err)
        return
    }

    // Layout first, so the panels come up sized and visible as saved. Guard the
    // sizes so a zeroed/absent field can't collapse a panel.
    if session.explorer_width > 0 {
        thor.explorer_width = session.explorer_width
    }
    if session.console_height > 0 {
        thor.console_height = session.console_height
    }
    // Applied by the next thor_seed_dock, not here: the dock space only exists
    // inside a frame, and a restore runs outside one.
    if session.dock_layout != "" {
        thor.dock_layout = strings.clone(session.dock_layout)
    }
    signal_set(&thor.explorer_visible, session.explorer_visible)
    signal_set(&thor.console_visible, session.console_visible)
    // The pane_layout setting, when it names one, wins over the session.
    saved_files := session.pane_files
    old_second  := [2]int{session.active_file, session.split_second_file}
    if session.layout != "" {
        if layout, ok := layout_from_name(session.layout); ok && !forced {
            thor.layout = layout
        }
        thor_restore_weights(thor, session.col_weight, session.row_weight)
    } else if session.split_visible {
        if !forced {
            thor.layout = .Columns2
        }
        if session.split_ratio > 0 && session.split_ratio < 1 {
            thor.col_weight[0] = session.split_ratio
            thor.col_weight[1] = 1 - session.split_ratio
        }
        saved_files = old_second[:]
    }
    if thor.layout != .Single {
        thor.last_multi_layout = thor.layout
    }
    if session.window_maximized {
        platform.window_maximize()
        thor.window_maximized = true
    }
    // Ignored when the task is gone from tasks.json; the selector falls back.
    thor_select_task(thor, session.active_task)

    // A folder an older build let open would come back as a blank tab and be
    // saved again. Drop it here; the pane fields are positions in this list, so
    // they move with it. Not routed to thor_open_folder_request: restore runs
    // inside init, where that path can raise the picker or spawn a window.
    kept  := make([dynamic]string, 0, len(session.open_files), context.temp_allocator)
    remap := make([]int, len(session.open_files), context.temp_allocator)
    for p, i in session.open_files {
        if os.is_dir(p) {
            log.warnf("Dropping directory %q from the restored session", p)
            remap[i] = -1
            continue
        }
        if !os.exists(p) {
            log.infof("Dropping deleted file %q from the restored session", p)
            remap[i] = -1
            continue
        }
        remap[i] = len(kept)
        append(&kept, p)
    }
    active := thor_session_index(remap, session.active_file)

    // Reopen in saved order; each open sets itself active, so the saved active
    // tab is applied last.
    for p in kept {
        thor_open_file(thor, p)
    }
    // Views are parallel to open_files; a missing or short list leaves a file at the top.
    for p, i in session.open_files {
        if i >= len(session.file_views) || remap[i] < 0 {
            continue
        }
        if file, _ := thor_find_open_file(thor, p); file != nil {
            file.restore, file.restore_pending = session.file_views[i], true
        }
    }
    if active >= 0 && active < len(thor.open_files) {
        thor_set_active_file(thor, active)
    }
    // The other panes' files, bound after the UI is up by thor_bind_extra_panes,
    // which also fills the ones left unset.
    count := thor_pane_count(thor)
    for saved, pane in saved_files {
        if pane == 0 || pane >= count {
            continue
        }
        if index := thor_session_index(remap, saved); index >= 0 && index < len(thor.open_files) {
            thor.pane_file[pane] = index
        }
    }
    // The focus must move with it: thor_sync_active_pane re-reads the pane off
    // ui_context every frame and would snap back to pane 0.
    if session.active_pane > 0 && session.active_pane < count {
        thor.active_pane = session.active_pane
        thor.focus_request = thor_pane_key(session.active_pane)
        thor_sync_active_signal(thor)
    }
}
