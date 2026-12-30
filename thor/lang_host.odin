package thor

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../atomicfile"
import "../editview"
import "../lang"
import "../lang/lsp"
import "../lang/odin"
import "../platform"
import "../plugin"
import "../prof"
import "../setting"
import "../textedit"
import ui "../vendor/loom/loom"

// The directory of the Odin analyzer's tree cache: user/cache/odin beside the binary. Temp-allocated.
thor_odin_cache_dir :: proc() -> string {
    dir := setting.USER_DIR
    if exe, err := os.get_executable_path(context.temp_allocator); err == nil {
        if joined, jerr := filepath.join({os.dir(exe), setting.USER_DIR}, context.temp_allocator); jerr == nil {
            dir = joined
        }
    }
    path, jerr := filepath.join({dir, "cache", "odin"}, context.temp_allocator)
    if jerr != nil {
        return setting.USER_DIR + "/cache/odin"
    }
    abs, aerr := filepath.abs(path, context.temp_allocator)
    return aerr == nil ? abs : path
}

// Points both editor panes at the handlers that answer them. Called once at
// startup: the panes are values on Thor and outlive every frame's tree.
thor_wire_editors :: proc(thor: ^Thor) {
    for &pane_editor in thor.editors {
        thor_wire_editor(thor, &pane_editor)
    }
}

// Points one editor at the handlers that answer it.
thor_wire_editor :: proc(thor: ^Thor, editor: ^editview.Editor) {
    {
        editview.editor_set_on_save(editor, thor_request_save, thor)
        editview.editor_set_on_goto_definition(editor, thor_editor_goto_definition, thor)
        editview.editor_set_on_hover(editor, thor_editor_hover, thor)
        editview.editor_set_on_signature(editor, thor_editor_signature_help, thor)
        editview.editor_set_on_completion(editor, thor_editor_completion, thor)
        editview.editor_set_on_completion_accept(editor, thor_completion_accept, thor)
        editview.editor_set_on_type(editor, thor_editor_on_type, thor)
        editview.editor_set_on_clipboard(editor, thor_clipboard_note, thor)
        editview.editor_set_on_action(editor, thor_editor_action_note, thor)
        editor.wrap = true
    }
}

// How long a transient statusline notice stays up.
STATUS_MESSAGE_SECS :: 3.0

// How long the analyzer must stay busy before the statusline says so.
LANG_BUSY_DELAY_SECS :: 0.25

// Reads the analyzer's in-flight work for the statusline indicator. Called once
// per frame, after the results of the frame are reaped.
thor_poll_lang_busy :: proc(thor: ^Thor) {
    thor_lang_busy_update(thor, lang.manager_busy_kinds(&thor.lang_manager), platform.time())
}

// Folds this frame's in-flight kinds into the indicator state. The flag waits
// for LANG_BUSY_DELAY_SECS of unbroken work, so the kinds that fire while typing
// do not flash a spinner on every keystroke.
thor_lang_busy_update :: proc(thor: ^Thor, kinds: bit_set[lang.Request_Kind], now: f64) {
    if kinds == {} {
        thor.lang_busy_kinds = {}
        thor.lang_busy_shown = false
        return
    }
    if thor.lang_busy_kinds == {} {
        thor.lang_busy_since = now
    }
    thor.lang_busy_kinds = kinds
    thor.lang_busy_shown = now - thor.lang_busy_since >= LANG_BUSY_DELAY_SECS
}

// Labels the indicator after the most user-visible kind in flight, so a
// workspace scan reads as one even when the passes that run while typing are
// alongside it.
thor_lang_busy_label :: proc(kinds: bit_set[lang.Request_Kind]) -> string {
    switch {
    case .Rename in kinds:
        return "Renaming..."
    case .Resolve_Action in kinds:
        return "Refactoring..."
    case .References in kinds:
        return "Finding references..."
    case .Workspace_Symbols in kinds:
        return "Scanning workspace..."
    case .Definition in kinds, .Type_Definition in kinds, .Declaration in kinds, .Document_Symbols in kinds, .Hover in kinds, .Package_Doc in kinds:
        return "Resolving..."
    case .Code_Actions in kinds:
        return "Looking for fixes..."
    case .Format in kinds, .Format_Range in kinds:
        return "Formatting..."
    case .Diagnostics in kinds:
        return "Checking..."
    }
    return "Analyzing..."
}

// Pushes the master switch and the per-feature gate onto the manager, which
// enforces them on every dispatch. A feature that goes off has its in-flight
// work cancelled by the manager; what it already put on screen is dropped here.
thor_apply_language_settings :: proc(thor: ^Thor) {
    enabled  := setting.language_enabled(&thor.config)
    features := setting.language_features(&thor.config)
    before   := thor_language_gate(thor)
    lang.manager_set_enabled(&thor.lang_manager, enabled)
    lang.manager_set_features(&thor.lang_manager, features)
    server_on := false
    for id in lang.manager_gate_ids(&thor.lang_manager) {
        on, gate_features := thor_backend_gate(thor, &thor.config, id)
        was_on            := thor.lsp_client != nil && lsp.client_server_enabled(thor.lsp_client, id)
        if lang.manager_set_gate(&thor.lang_manager, id, on, gate_features) && on && !was_on && thor.lsp_client != nil {
            server_on = server_on || lsp.client_server_enabled(thor.lsp_client, id)
        }
    }
    // A server turned on again closed its documents when it went off.
    if server_on {
        thor_remirror_open_files(thor)
    }
    after := thor_language_gate(thor)
    if after == before {
        return
    }

    if .Diagnostics not_in after {
        for file in thor.open_files {
            thor_clear_file_diagnostics(file)
            file.diagnostics_revision = 0
        }
    }
    if .Syntax_Diagnostics not_in after {
        for file in thor.open_files {
            thor_clear_file_syntax_diagnostics(file)
        }
    }
    if .Inlay_Hints not_in after {
        for file in thor.open_files {
            thor_clear_file_inlays(file)
        }
    }
    if .Document_Highlight not_in after {
        thor_clear_occurrences(thor)
    }
    if .Semantic_Tokens not_in after {
        for file in thor.open_files {
            // Re-merged by the per-frame highlight pass, now without the overlay.
            thor_clear_file_semantic(file)
        }
    }
    // The editors are told once per bind whether semantic completion exists, so
    // a change to that answer only reaches them through a re-bind.
    for pane in 0 ..< len(thor.pane_file) {
        thor_bind_pane(thor, pane, keep_view = true)
    }
}

// One backend's effective admin gate: what the config layers state, and the
// backend's own default for every key none of them states. An LSP server takes
// its default from its lsp.lua entry, so a server turned off there reads as off
// in Settings and can be turned back on; the Odin engine has no such file and
// defaults to fully on. Shared by thor_apply_language_settings and the Settings
// rows, so what the modal shows is what the seam enforces.
thor_backend_gate :: proc(thor: ^Thor, config: ^setting.Settings, id: string) -> (enabled: bool, features: bit_set[lang.Request_Kind]) {
    enabled, features = lang.manager_gate_defaults(&thor.lang_manager, id)
    state, found := setting.backend_state(config, id)
    if !found {
        return
    }
    if state.enabled_set {
        enabled = state.enabled
    }
    features = (features - state.features_set) + (state.features & state.features_set)
    return
}

// The kinds the manager currently lets through, master switch included.
@(private = "file")
thor_language_gate :: proc(thor: ^Thor) -> bit_set[lang.Request_Kind] {
    if !lang.manager_enabled(&thor.lang_manager) {
        return {}
    }
    return lang.manager_features(&thor.lang_manager)
}

// The key the lang seam routes a file by: its bare name when a backend claims
// that name ("Makefile", "CMakeLists.txt"), else its extension. The same shape
// as thor_highlight_key, and the name wins for the same reason — a file whose
// extension names the wrong language must still reach its own server.
thor_lang_key :: proc(thor: ^Thor, name: string) -> string {
    if base := thor_file_base(name); lang.manager_claims(&thor.lang_manager, base) {
        return base
    }
    return thor_file_extension(name)
}

// Registers every backend, in precedence order: the in-client Odin engine first,
// so it wins for .odin files and the LSP backend serves the languages it
// configures; a server that sets "override" for .odin takes the front instead.
// The one place a backend is added. `replace` swaps the set of a running manager.
thor_register_backends :: proc(thor: ^Thor, replace := false) {
    first  := odin.engine_backend(thor.odin_engine)
    second := lsp.client_backend(thor.lsp_client)
    if lsp.client_overrides(thor.lsp_client, ".odin") {
        first, second = second, first
    }
    if replace {
        lang.manager_set_backends(&thor.lang_manager, first, second)
        return
    }
    lang.manager_register(&thor.lang_manager, first)
    lang.manager_register(&thor.lang_manager, second)
}

// Rebuilds the LSP client against the new workspace root on a folder switch.
// Only the LSP side: lsp.client_create reads the server tables once, so a stale
// Client would keep talking to the old root, while the Odin engine re-validates
// its own config per request.
thor_reload_lang :: proc(thor: ^Thor) {
    // No worker may be inside resolve on the old Client when it is destroyed
    // — the same guarantee manager_destroy gives every backend at shutdown.
    lang.manager_cancel_all(&thor.lang_manager)
    for lang.manager_busy(&thor.lang_manager) {
        lang.manager_dispatch(&thor.lang_manager, nil, nil)
        time.sleep(time.Millisecond)
    }
    lang.manager_dispatch(&thor.lang_manager, nil, nil)

    if old, found := lang.manager_backend_named(&thor.lang_manager, "lsp"); found && old.destroy != nil {
        old.destroy(old.data)
    }

    thor.lsp_client = lsp.client_create(thor.workspace_dir, thor_lsp_workspace_trusted(thor))
    // The new workspace's .thor/lsp.lua can flip "override" for .odin, so the
    // order is decided again.
    thor_register_backends(thor, replace = true)
    // A freshly built Client's servers all start admin_enabled == true, so the
    // per-backend toggle is re-pushed here: the earlier push in this same
    // workspace switch went to the Client that was just replaced.
    thor_apply_language_settings(thor)

    thor_remirror_open_files(thor)

    thor_lsp_clear_probes(thor)
    thor_lsp_mark_clean(thor)
    thor_lsp_clear_health(thor)
    if thor_settings_is_open(thor) {
        thor_populate_settings_view(thor)
    }
}

// Re-opens every loaded buffer on the backends and drops what the old ones left
// on screen. The buffers still read as mirrored after a client rebuild, so
// without this a file the editor holds is known to no server. thor_open_folder
// closes every file first, which is why this never showed there.
@(private = "file")
thor_remirror_open_files :: proc(thor: ^Thor) {
    for file in thor.open_files {
        if !file.loaded {
            continue
        }
        file.lang_open = false
        file.lang_revision = 0
        thor_clear_file_diagnostics(file)
        file.diagnostics_revision = 0
        thor_clear_file_syntax_diagnostics(file)
        thor_clear_file_semantic(file)
        thor_lang_notify(thor, file, .Opened)
    }
}

// Drains the Manager so no worker is inside a backend's resolve. What
// thor_reload_lang and a per-server restart both need before they touch a
// server's pump — the same guarantee manager_destroy gives at shutdown.
@(private = "file")
thor_drain_lang_manager :: proc(thor: ^Thor) {
    lang.manager_cancel_all(&thor.lang_manager)
    for lang.manager_busy(&thor.lang_manager) {
        lang.manager_dispatch(&thor.lang_manager, nil, nil)
        time.sleep(time.Millisecond)
    }
    lang.manager_dispatch(&thor.lang_manager, nil, nil)
}

// Run-loop head: rebuilds the LSP client when an lsp.lua layer changed or the
// user asked for a restart, and restarts one server when a row or the palette
// asked for that. Never inline in an event — both drain the manager and stop a
// pump a dispatch would be standing on, the same reason thor_reload_plugins is
// deferred.
thor_poll_lang_reload :: proc(thor: ^Thor) {
    if thor.lang_reload_pending {
        thor.lang_reload_pending = false
        // A whole rebuild supersedes one server's restart.
        delete(thor.lang_restart_id)
        thor.lang_restart_id = ""
        thor_reload_lang(thor)
        return
    }
    if thor.lang_restart_id == "" {
        return
    }
    id := thor.lang_restart_id
    thor.lang_restart_id = ""
    defer delete(id)

    thor_drain_lang_manager(thor)
    if !lsp.client_restart_server(thor.lsp_client, id) {
        return
    }
    thor_remirror_open_files(thor)
    thor_lsp_clear_health(thor)
    if thor_settings_is_open(thor) {
        thor_populate_settings_view(thor)
    }
}

// Command / panel action: start every language server again against the config
// as it now reads on disk.
thor_cmd_restart_language_servers :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor.lang_reload_pending = true
    thor_flash_status(thor, "Restarting language servers")
}

// Asks for one server to be restarted at the head of the next frame. Deferred
// for the same reason a whole reload is: the drain it needs must not run inside
// the event callback that asked for it.
thor_request_server_restart :: proc(thor: ^Thor, id: string) {
    if id == "" {
        return
    }
    delete(thor.lang_restart_id)
    thor.lang_restart_id = strings.clone(id)
    name := id
    if status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false); found {
        name = status.name
    }
    thor_flash_status(thor, fmt.tprintf("Restarting %s", name))
}

// The last state the health poll saw for one server, so only a change is
// reported.
Lsp_Health :: struct {
    id:    string, // owned
    state: lsp.Server_State,
}

// How often the server states are read. A start, a crash and a give-up are all
// slower than this by orders of magnitude.
@(private = "file")
LSP_HEALTH_INTERVAL :: 1.0

// What a state change is worth saying, if anything. Pure, so the rule is
// testable with no Client: `ok` false means the change is not worth a notice.
thor_lsp_health_flash :: proc(previous, current: lsp.Server_State) -> (message: string, is_error: bool, ok: bool) {
    if previous == current {
        return "", false, false
    }
    #partial switch current {
    case .Failed:
        if previous == .Crashed {
            return "%s stopped answering and will not be started again", true, true
        }
        return "%s did not start — see Settings > Language Servers", true, true
    case .Crashed:
        return "%s stopped answering; restarting", true, true
    case .Ready:
        // Only worth saying when it is the recovery from one of the above.
        if previous == .Crashed {
            return "%s is answering again", false, true
        }
    }
    return "", false, false
}

// Run-loop tick: says once when a server gives up, crashes or comes back. One
// atomic load per server, so the throttle is about noise and not cost.
thor_poll_lsp_health :: proc(thor: ^Thor) {
    now := platform.time()
    if now - thor.lsp_health_poll_time < LSP_HEALTH_INTERVAL {
        return
    }
    thor.lsp_health_poll_time = now

    for id in lsp.client_server_ids(thor.lsp_client, context.temp_allocator) {
        status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false)
        if !found {
            continue
        }
        at := -1
        for entry, index in thor.lsp_health {
            if entry.id == id {
                at = index
                break
            }
        }
        if at < 0 {
            append(&thor.lsp_health, Lsp_Health{id = strings.clone(id), state = status.state})
            continue
        }
        previous := thor.lsp_health[at].state
        thor.lsp_health[at].state = status.state
        if format, is_error, say := thor_lsp_health_flash(previous, status.state); say {
            thor_flash_status(thor, fmt.tprintf(format, status.name), is_error)
        }
    }
}

// Drops what the poll remembers, so the servers a rebuild made are reported
// from scratch rather than against the states of the ones it replaced. The ids
// are owned, so this is not a plain `clear`.
thor_lsp_clear_health :: proc(thor: ^Thor) {
    for entry in thor.lsp_health {
        delete(entry.id)
    }
    clear(&thor.lsp_health)
}

thor_lsp_health_destroy :: proc(thor: ^Thor) {
    thor_lsp_clear_health(thor)
    delete(thor.lsp_health)
    thor.lsp_health = nil
}

// Mirrors one buffer event onto a backend that tracks documents; a backend that
// defines no `notify` sees none of this. The mirror runs on
// `Open_File.lang_open`: `.Opened` needs loaded text, `.Changed` and `.Saved`
// need a mirror already, `.Closed` ends it. A save sends the pending text first,
// so the server saves what it last saw.
thor_lang_notify :: proc(thor: ^Thor, file: ^Open_File, event: lang.Doc_Event) {
    switch event {
    case .Opened:
        if file.lang_open || !file.loaded || thor_big_file(file) {
            return
        }
        file.lang_open = true
        ext := thor_lang_key(thor, file.name)
        file.lang_revision = file.state.revision
        // textedit.text borrows the buffer snapshot; manager_notify copies what
        // it keeps before returning, so the slice never outlives this call.
        lang.manager_notify(&thor.lang_manager, .Opened, file.path, ext, textedit.text(&file.state), file.state.revision)
    case .Changed:
        if !file.lang_open || file.lang_revision == file.state.revision || thor_big_file(file) {
            return
        }
        file.lang_revision = file.state.revision
        ext := thor_lang_key(thor, file.name)
        lang.manager_notify(&thor.lang_manager, .Changed, file.path, ext, textedit.text(&file.state), file.state.revision)
    case .Saved:
        if !file.lang_open {
            return
        }
        thor_lang_notify(thor, file, .Changed)
        ext := thor_lang_key(thor, file.name)
        lang.manager_notify(&thor.lang_manager, .Saved, file.path, ext, "", file.state.revision)
    case .Closed:
        if !file.lang_open {
            return
        }
        file.lang_open = false
        ext := thor_lang_key(thor, file.name)
        lang.manager_notify(&thor.lang_manager, .Closed, file.path, ext, "", file.state.revision)
    }
}

// One pass over the open buffers, once per frame: at most one change
// notification per file, so a burst of keystrokes in one frame costs one.
thor_sync_lang_documents :: proc(thor: ^Thor) {
    prof.proc_scope()
    for file in thor.open_files {
        thor_lang_notify(thor, file, .Changed)
    }
}

// Alt+Enter: resolve the symbol under the caret in the active file, or in the peek when it has the focus.
thor_goto_definition :: proc(thor: ^Thor) {
    if thor.peek.open && thor.focus_owner == PEEK_KEY && thor.peek.file != nil && thor.peek.file.loaded {
        file  := thor.peek.file
        caret := textedit.primary_cursor(&file.state).caret
        thor_peek_close(thor)
        thor_focus_pane(thor, thor.peek.pane)
        thor_dispatch_goto(thor, file, caret)
        return
    }
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    thor_dispatch_goto(thor, file, textedit.primary_cursor(&file.state).caret)
}

// Alt+Shift+Enter: the declaration of the type of the symbol under the caret, in the active file or the peek.
thor_goto_type_definition :: proc(thor: ^Thor) {
    if thor.peek.open && thor.focus_owner == PEEK_KEY && thor.peek.file != nil && thor.peek.file.loaded {
        file  := thor.peek.file
        caret := textedit.primary_cursor(&file.state).caret
        thor_peek_close(thor)
        thor_focus_pane(thor, thor.peek.pane)
        thor_dispatch_goto(thor, file, caret, .Type_Definition)
        return
    }
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    thor_dispatch_goto(thor, file, textedit.primary_cursor(&file.state).caret, .Type_Definition)
}

// The declaration of the symbol under the caret in the active file; the definition where no backend tells the two apart.
thor_goto_declaration :: proc(thor: ^Thor) {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    ext  := thor_lang_key(thor, file.name)
    kind := lang.manager_allows(&thor.lang_manager, ext, .Declaration) ? lang.Request_Kind.Declaration : lang.Request_Kind.Definition
    thor_dispatch_goto(thor, file, textedit.primary_cursor(&file.state).caret, kind)
}

// Ctrl+Click: the editor hands back the buffer it was clicked in and the byte
// offset under the cursor. A document link opens; else match the buffer to its open file and dispatch.
thor_editor_goto_definition :: proc(data: rawptr, state: ^textedit.State, offset: int) {
    thor := cast(^Thor)data
    for file in thor.open_files {
        if &file.state == state {
            if target, linked := thor_link_at(file, offset); linked {
                thor_open_link(thor, target)
                return
            }
            thor_dispatch_goto(thor, file, offset)
            return
        }
    }
}

// Sends a Definition, Declaration or Type_Definition request for `file` at `offset`. A snapshot of the buffer
// goes with it, so the worker never races later edits; the manager clones the
// strings, so the temp source is fine to hand over.
@(private = "file")
thor_dispatch_goto :: proc(thor: ^Thor, file: ^Open_File, offset: int, kind := lang.Request_Kind.Definition) {
    if !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    id     := lang.manager_request_latest(&thor.lang_manager, kind, file.path, ext, source, offset, file.state.revision, thor.workspace_dir)
    thor_request_slot_set(&thor.goto_request, id, file.path)
}

// The request a one-consumer result answers and the file it was asked from.
Request_Slot :: struct {
    id:   u64,
    path: string, // owned
}

@(private = "file")
thor_request_slot_set :: proc(slot: ^Request_Slot, id: u64, path: string) {
    delete(slot.path)
    slot.id, slot.path = id, id != 0 ? strings.clone(path) : ""
}

// Whether `res` answers the slot's request while the file it was asked from is
// still active at the same revision. Clears the slot when the id matches.
@(private)
thor_request_slot_take :: proc(thor: ^Thor, slot: ^Request_Slot, res: ^lang.Result) -> bool {
    if res.id == 0 || res.id != slot.id {
        return false
    }
    path := slot.path
    slot.id, slot.path = 0, ""
    defer delete(path)
    file := thor_active_open_file(thor)
    return file != nil && file.loaded && thor_same_path(file.path, path) && file.state.revision == res.revision
}

// A row's jump target in the Go to Symbol picker: the file and byte offset to
// jump to when the row is chosen. Kept in the same order as the picker items, so
// the pick callback maps the chosen index straight to it.
Doc_Symbol :: struct {
    path:   string, // owned
    offset: int,
}

// Ctrl+Shift+O: list the active file's top-level symbols in a fuzzy picker. The
// request is async; thor_on_lang_result opens the picker when it lands.
thor_goto_symbol :: proc(thor: ^Thor) {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    id     := lang.manager_request_latest(&thor.lang_manager, .Document_Symbols, file.path, ext, source, 0, file.state.revision, thor.workspace_dir)
    thor_request_slot_set(&thor.doc_symbols_request, id, file.path)
}

// Shared by thor_goto_workspace_symbol and thor_workspace_symbol_query_changed:
// the active buffer's ext/path/source/revision when it names a language Thor
// covers, or a bare ".odin" scope with no active file so Ctrl+Q still works.
// `source` is a fresh textedit borrow each call, never held past it.
@(private = "file")
thor_workspace_symbol_scope :: proc(thor: ^Thor) -> (ext, path, source: string, revision: u64) {
    ext = ".odin"
    if file := thor_active_open_file(thor); file != nil && file.loaded {
        if e := thor_lang_key(thor, file.name); lang.manager_allows(&thor.lang_manager, e, .Workspace_Symbols) {
            ext = e
            path = file.path
            source = textedit.text(&file.state)
            revision = file.state.revision
        }
    }
    return
}

// Ctrl+Q: list every top-level symbol across the workspace in a fuzzy picker.
// The active buffer (if it's an Odin file) seeds the request with its unsaved
// source and path; otherwise the scan runs over the workspace's .odin files with
// a bare ".odin" extension so it works even with no Odin file focused.
thor_goto_workspace_symbol :: proc(thor: ^Thor) {
    ext, path, source, revision := thor_workspace_symbol_scope(thor)
    if !lang.manager_allows(&thor.lang_manager, ext, .Workspace_Symbols) {
        return
    }
    thor.workspace_symbols_typing = false
    thor.workspace_symbols_needs_query = ext != ".odin"

    id: u64
    if !thor.workspace_symbols_needs_query {
        // The scan reads and parses every .odin file off-thread, which takes a
        // beat on a big workspace; the loading picker below keeps the chord
        // instant regardless.
        id = lang.manager_request_latest(&thor.lang_manager, .Workspace_Symbols, path, ext, source, 0, revision, thor.workspace_dir)
        if id == 0 {
            return
        }
    }
    thor.workspace_symbols_request_id = id
    thor_palette_pick_rich_loading(thor, "Go to symbol...", thor_pick_symbol, thor, thor_workspace_symbol_query_changed, thor)
    if thor.workspace_symbols_needs_query {
        // A server-backed workspace/symbol answers an empty query with nothing
        // (pyright, gopls, clangd): skip that round trip entirely and land the
        // picker straight in its "type to search" state; on_query_changed
        // dispatches the first real request once the user types.
        thor_palette_pick_rich_set(thor, {}, "Type to search workspace symbols…")
    }
}

// The palette's on_query_changed hook: re-dispatches Workspace_Symbols with the
// typed text as `req.query`, so a large workspace carries back the matches
// rather than every symbol. Debounced like completion; the picker keeps its
// current rows (re-marked loading) until the new ones land.
@(private = "file")
thor_workspace_symbol_query_changed :: proc(data: rawptr, query: string) {
    thor                        := cast(^Thor)data
    ext, path, source, revision := thor_workspace_symbol_scope(thor)
    if !lang.manager_allows(&thor.lang_manager, ext, .Workspace_Symbols) {
        return
    }
    id := lang.manager_request_debounced(
        &thor.lang_manager,
        .Workspace_Symbols,
        path,
        ext,
        source,
        0,
        revision,
        thor.workspace_dir,
        lang.DEBOUNCE_TYPING,
        "",
        query,
    )
    if id == 0 {
        return
    }
    thor.workspace_symbols_request_id = id
    thor.workspace_symbols_typing = true
    thor_palette_set_loading(thor)
}

// F10: list every usage of the symbol under the caret in a fuzzy picker — its
// uses, not its declaration. The scan re-parses workspace files off-thread, so
// the picker opens in a loading state and thor_update_references fills it.
thor_find_references :: proc(thor: ^Thor) {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    id     := lang.manager_request_latest(
        &thor.lang_manager,
        .References,
        file.path,
        ext,
        source,
        textedit.primary_cursor(&file.state).caret,
        file.state.revision,
        thor.workspace_dir,
    )
    if id == 0 {
        return
    }
    thor.references_request_id = id
    thor_palette_pick_rich_loading(thor, "References...", thor_pick_symbol, thor)
}

// Ctrl+R: rename the symbol under the caret across the workspace. Prompts for
// the new name (prefilled with the current one) in the palette;
// thor_confirm_symbol_rename dispatches the request once it is confirmed.
// Reports whether the prompt opened, so the chord can fall back to find/replace
// when there is no symbol to rename.
thor_rename_symbol :: proc(thor: ^Thor) -> bool {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return false
    }
    // manager_allows, not manager_supports: with rename gated off the chord must
    // fall back to find and replace rather than answer nothing.
    if !lang.manager_allows(&thor.lang_manager, thor_lang_key(thor, file.name), .Rename) {
        return false
    }
    cursor     := textedit.primary_cursor(&file.state)
    source     := textedit.text(&file.state)
    lo, hi, ok := textedit.word_range_at(source, cursor.caret)
    if !ok || thor_offset_in_literal(thor, file, source, lo, hi) {
        return false
    }
    // A selection that is not exactly this word — part of one, or a span across
    // several — means a text replace is wanted, not a symbol rename. Selecting
    // the word itself (a double-click) is how a symbol gets picked, so that one
    // still renames.
    if textedit.has_selection(cursor) {
        sel_lo, sel_hi := textedit.selection_range(cursor)
        if sel_lo != lo || sel_hi != hi {
            return false
        }
    }
    thor_palette_prompt(thor, "Rename symbol", thor_confirm_symbol_rename, thor, source[lo:hi])
    return true
}

// True when the highlighter marks byte `lo` as part of a string or a comment.
@(private = "file")
thor_offset_in_literal :: proc(thor: ^Thor, file: ^Open_File, source: string, lo, hi: int) -> bool {
    key := thor_file_highlight_key(thor, file)
    if !plugin.supports(&thor.plugins, key) {
        return false
    }
    spans, _, _ := plugin.highlight_range(&thor.plugins, file.path, source, key, lo, hi, context.temp_allocator)
    for span in spans {
        if span.start <= lo && lo < span.end && (span.role == "strings" || span.role == "comments") {
            return true
        }
    }
    return false
}

// Dispatches the Rename request once the user confirms a new name. The caret is
// re-read here (the prompt held focus, so the buffer has not moved) and the
// buffer's path and revision are remembered, so thor_apply_rename can tell the
// file the edits were computed against from the others they touch.
@(private = "file")
thor_confirm_symbol_rename :: proc(data: rawptr, input: string) {
    thor     := cast(^Thor)data
    new_name := strings.trim_space(input)
    if new_name == "" {
        return
    }
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    // Picking the symbol by double-clicking it leaves the caret on the word's
    // trailing boundary, where the node the backend reads is whichever token the
    // parse tree hands back; its start is unambiguously inside the identifier.
    offset := textedit.primary_cursor(&file.state).caret
    if lo, _, ok := textedit.word_range_at(source, offset); ok {
        offset = lo
    }
    id := lang.manager_request_latest(&thor.lang_manager, .Rename, file.path, ext, source, offset, file.state.revision, thor.workspace_dir, new_name)
    if id == 0 {
        return
    }
    thor.rename_request_id = id
    delete(thor.rename_path)
    thor.rename_path = strings.clone(file.path)
}

// One file a set of edits touches, gathered while they are validated: the file's
// current content (its buffer when open, its bytes on disk when not) and the
// edits landing in it.
@(private)
Edit_Target :: struct {
    path:      string,     // canonical; temp-allocated
    file:      ^Open_File, // nil when the file is not open in the editor
    text:      string,     // current content with CRLF collapsed — the space engine offsets are in
    // A file that is not open is rewritten on disk: `disk_text` is what it holds
    // byte for byte (what an undo restores) and `ending` is what a rewrite emits.
    disk_text: string,
    ending:    Line_Ending,
    edits:     [dynamic]lang.Text_Edit, // temp-allocated; the edits borrow the caller's strings
}

// What one recorded entry did to its file, so a move knows how to reverse it.
// `.Text` is the zero value: an edit set with no resource operation records
// exactly what it always did.
@(private)
Edit_Undo_Kind :: enum {
    Text,    // the content changed
    Created, // the file was made
    Renamed, // the file moved to new_path
    Deleted, // the file was removed
}

// One file the last applied edit set touched, and what it takes to move it in
// either direction. An open file rides its own buffer entry, `revision` proving
// that entry is still on top of its stack; a file that was not open carries both
// `before` and `after`, since a disk copy has no history. A copy that changed
// since matches neither and is refused rather than clobbered.
@(private)
Edit_Undo_File :: struct {
    kind:     Edit_Undo_Kind,
    path:     string, // owned, canonical; a rename's source
    new_path: string, // owned; .Renamed only, "" otherwise
    open:     bool,
    revision: u64,    // open files: the buffer revision the last move left behind
    before:   string, // owned; the content from before the move
    after:    string, // owned; the content the move wrote
    existed:  bool,   // .Created: the target already held `before` and was overwritten
}

// One loaded buffer and its revision when the live edit set last moved.
@(private)
Edit_Stamp :: struct {
    path:     string, // owned
    revision: u64,
}

// What one applied edit set has done so far.
@(private = "file")
Apply_Run :: struct {
    record:     [dynamic]Edit_Undo_File, // owned until thor_commit_edit_undo takes it
    reversible: bool,
    applied:    int,
    files:      int,
}

// One step of an edit set: a resource operation, or the text edits [lo, hi).
@(private = "file")
Apply_Step :: struct {
    op:     ^lang.Resource_Op, // nil for a text batch
    lo, hi: int,
}

// Applies a backend's edits and resource operations. The changes run in the order
// their `seq` gives (a WorkspaceEdit's `documentChanges` array); a set with no
// `seq` runs as Create, the edits, Rename, Delete. Each batch of text edits is
// checked right before it is written, so a set with no resource operation is all
// or none; a later failure keeps what already ran undoable. Open files change
// through the buffer, closed ones on disk. `origin` is the buffer the edits were
// made against, at revision `snapshot`. A false `ok` with `applied > 0` means a
// write failed after others landed. A target that cannot be restored (a
// directory) drops the Ctrl+Z record.
@(private)
thor_apply_edits :: proc(thor: ^Thor, edits: []lang.Text_Edit, origin: string, snapshot: u64, resource_ops: []lang.Resource_Op = nil) -> (
    applied: int,
    files: int,
    ok: bool,
    reason: string,
) {
    if path, dirty := thor_resource_ops_hit_dirty(thor, resource_ops); dirty {
        return 0, 0, false, fmt.tprintf("save %s first", thor_file_base(path))
    }
    run   := Apply_Run{record = make([dynamic]Edit_Undo_File), reversible = true}
    steps := thor_edit_steps(edits, resource_ops)

    failed := false
    for step in steps {
        if step.op != nil {
            ok, reason = thor_apply_resource_op(thor, &run, step.op)
        } else {
            ok, reason = thor_apply_text_batch(thor, &run, edits[step.lo:step.hi], origin, snapshot)
        }
        if !ok {
            failed = true
            break
        }
    }
    if len(resource_ops) > 0 {
        thor_refresh_after_resource_ops(thor)
    }
    if !thor_commit_edit_undo(thor, run.record, run.reversible) {
        thor_free_edit_undo(run.record[:])
        delete(run.record)
    }
    if failed {
        return run.applied, run.files, false, reason
    }
    return run.applied, run.files, true, ""
}

// The first open buffer with unsaved changes that `ops` would delete or overwrite.
// Checked before any step, so the set's own text edits do not count.
@(private = "file")
thor_resource_ops_hit_dirty :: proc(thor: ^Thor, ops: []lang.Resource_Op) -> (path: string, dirty: bool) {
    for op in ops {
        target: string
        switch op.kind {
        case .Delete:
            target = op.path
        case .Create:
            target = op.overwrite ? op.path : ""
        case .Rename:
            target = op.overwrite && !thor_same_path(op.path, op.new_path) ? op.new_path : ""
        }
        if target == "" {
            continue
        }
        if file := thor_open_file_at(thor, target); file != nil && thor_file_dirty(file) {
            return target, true
        }
    }
    return "", false
}

// The order to apply `edits` and `ops` in, as steps. Edits of one `seq` are one
// batch.
@(private = "file")
thor_edit_steps :: proc(edits: []lang.Text_Edit, ops: []lang.Resource_Op) -> []Apply_Step {
    steps   := make([dynamic]Apply_Step, context.temp_allocator)
    ordered := false
    for edit in edits {
        ordered ||= edit.seq != 0
    }
    for op in ops {
        ordered ||= op.seq != 0
    }

    if !ordered {
        for &op in ops {
            if op.kind == .Create {
                append(&steps, Apply_Step{op = &op})
            }
        }
        if len(edits) > 0 {
            append(&steps, Apply_Step{lo = 0, hi = len(edits)})
        }
        for &op in ops {
            if op.kind == .Rename {
                append(&steps, Apply_Step{op = &op})
            }
        }
        for &op in ops {
            if op.kind == .Delete {
                append(&steps, Apply_Step{op = &op})
            }
        }
        return steps[:]
    }

    // Both lists are in `seq` order and no two changes share one.
    ei, oi := 0, 0
    for ei < len(edits) || oi < len(ops) {
        take_op := ei >= len(edits) || (oi < len(ops) && ops[oi].seq < edits[ei].seq)
        if take_op {
            append(&steps, Apply_Step{op = &ops[oi]})
            oi += 1
            continue
        }
        lo := ei
        for ei < len(edits) && edits[ei].seq == edits[lo].seq {
            ei += 1
        }
        append(&steps, Apply_Step{lo = lo, hi = ei})
    }
    return steps[:]
}

@(private = "file")
thor_apply_resource_op :: proc(thor: ^Thor, run: ^Apply_Run, op: ^lang.Resource_Op) -> (ok: bool, reason: string) {
    switch op.kind {
    case .Create:
        existed   := os.exists(op.path)
        // The one case thor_create_resource leaves the file alone.
        untouched := existed && op.ignore_if_exists && !op.overwrite
        before: string
        if existed && !untouched {
            if data, rerr := os.read_entire_file(op.path, context.temp_allocator); rerr == nil && !os.is_dir(op.path) {
                before = string(data)
            } else {
                run.reversible = false
            }
        }
        if cok, creason := thor_create_resource(op.path, op.overwrite, op.ignore_if_exists); !cok {
            return false, creason
        }
        if untouched {
            return true, ""
        }
        append(&run.record, Edit_Undo_File{kind = .Created, path = strings.clone(op.path), existed = existed, before = strings.clone(before)})
    case .Rename:
        // An overwriting rename destroys what stood at the target, which no
        // record here can put back.
        if op.overwrite && os.exists(op.new_path) && !thor_same_path(op.path, op.new_path) {
            run.reversible = false
        }
        if rok, rreason := thor_rename_resource(thor, op.path, op.new_path, op.overwrite); !rok {
            return false, rreason
        }
        if thor_same_path(op.path, op.new_path) {
            return true, "" // thor_rename_resource made this a no-op
        }
        append(&run.record, Edit_Undo_File{kind = .Renamed, path = strings.clone(op.path), new_path = strings.clone(op.new_path)})
    case .Delete:
        before: string
        if data, rerr := os.read_entire_file(op.path, context.temp_allocator); rerr == nil && !os.is_dir(op.path) {
            before = string(data)
        } else if os.exists(op.path) {
            run.reversible = false // a directory, or bytes that would not read
        }
        if dok, dreason := thor_delete_resource(thor, op.path); !dok {
            return false, dreason
        }
        append(&run.record, Edit_Undo_File{kind = .Deleted, path = strings.clone(op.path), before = strings.clone(before)})
    }
    return true, ""
}

// One batch of text edits: every edit is checked against the files as they are
// now, then each file is written.
@(private = "file")
thor_apply_text_batch :: proc(thor: ^Thor, run: ^Apply_Run, edits: []lang.Text_Edit, origin: string, snapshot: u64) -> (ok: bool, reason: string) {
    targets := make([dynamic]Edit_Target, context.temp_allocator)
    for edit in edits {
        index, found := thor_edit_target(thor, &targets, edit.path, origin, snapshot)
        if !found {
            return false, "save the affected files first"
        }
        target := &targets[index]
        if edit.start < 0 || edit.start > edit.end || edit.end > len(target.text) || target.text[edit.start:edit.end] != edit.old_text {
            return false, "the files changed under it"
        }
        append(&target.edits, edit)
    }
    for &target in targets {
        // Stable: two inserts at one offset land in the order the backend gave.
        slice.stable_sort_by(target.edits[:], proc(a, b: lang.Text_Edit) -> bool {
            return a.start != b.start ? a.start < b.start : a.end < b.end
        })
        for i in 1 ..< len(target.edits) {
            if target.edits[i].start < target.edits[i - 1].end {
                return false, "the edits overlap"
            }
        }
    }

    for &target in targets {
        run.files += 1
        if len(target.edits) == 0 {
            continue
        }
        if target.file != nil {
            ranges := make([dynamic]textedit.Replace, context.temp_allocator)
            for edit in target.edits {
                append(&ranges, textedit.Replace{start = edit.start, end = edit.end, text = edit.new_text})
            }
            // No undo entry is pushed when nothing lands, so nothing to reverse.
            if n := textedit.replace_ranges(&target.file.state, ranges[:]); n > 0 {
                run.applied += n
                append(&run.record, Edit_Undo_File{path = strings.clone(target.path), open = true, revision = target.file.state.revision})
            }
            continue
        }
        // Not open: splice the edits (ascending, non-overlapping) into the file's
        // bytes and write it back. The watcher picks the change up from there.
        b    := strings.builder_make(context.temp_allocator)
        last := 0
        for edit in target.edits {
            strings.write_string(&b, target.text[last:edit.start])
            strings.write_string(&b, edit.new_text)
            last = edit.end
        }
        strings.write_string(&b, target.text[last:])
        // The splice works in LF; the file goes back with the endings it had.
        written := thor_to_disk_text(strings.to_string(b), target.ending, context.temp_allocator)
        if werr := atomicfile.write(target.path, transmute([]byte)written); werr != nil {
            return false, "a file could not be written"
        }
        append(&run.record, Edit_Undo_File{path = strings.clone(target.path), before = strings.clone(target.disk_text), after = strings.clone(written)})
        run.applied += len(target.edits)
    }
    return true, ""
}

// What the explorer and the git status have to be told after a file appeared,
// moved or went away.
@(private = "file")
thor_refresh_after_resource_ops :: proc(thor: ^Thor) {
    thor_explorer_refresh(thor)
    thor_refresh_git_status(thor)
}

// Publishes the reversal record, and reports whether it took ownership of it.
// An unreversible set drops the older record too: ctrl+z must not reverse a set
// that no longer describes the tree.
@(private = "file")
thor_commit_edit_undo :: proc(thor: ^Thor, record: [dynamic]Edit_Undo_File, reversible: bool) -> bool {
    if !reversible {
        thor_clear_edit_undo(thor)
        thor_clear_edit_redo(thor)
        return false
    }
    if len(record) == 0 {
        return false
    }
    thor_set_edit_undo(thor, record)
    return true
}

// Replaces the reversal record, freeing the one it supersedes: only the most
// recent edit set is undoable this way. A fresh edit set also makes the redo
// chain moot, the way a buffer edit clears its own redo stack.
@(private = "file")
thor_set_edit_undo :: proc(thor: ^Thor, record: [dynamic]Edit_Undo_File) {
    thor_clear_edit_undo(thor)
    thor_clear_edit_redo(thor)
    thor.edit_undo = record
    thor_stamp_open_files(thor)
}

// Records the revision of every loaded buffer.
@(private = "file")
thor_stamp_open_files :: proc(thor: ^Thor) {
    thor_clear_edit_stamp(thor)
    thor.edit_stamp = make([dynamic]Edit_Stamp)
    for file in thor.open_files {
        if file.loaded && !file.closed {
            append(&thor.edit_stamp, Edit_Stamp{path = strings.clone(file.path), revision = file.state.revision})
        }
    }
}

@(private = "file")
thor_clear_edit_stamp :: proc(thor: ^Thor) {
    for stamp in thor.edit_stamp {
        delete(stamp.path)
    }
    delete(thor.edit_stamp)
    thor.edit_stamp = nil
}

// Whether ctrl+z in the focused buffer moves the live edit set: the buffer is
// part of the set, or has not changed since the set last moved. With no buffer
// focused the set moves.
@(private = "file")
thor_edit_set_owns_focus :: proc(thor: ^Thor, record: []Edit_Undo_File) -> bool {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return true
    }
    for entry in record {
        if entry.kind == .Text && entry.open && thor_same_path(entry.path, file.path) {
            return true
        }
    }
    for stamp in thor.edit_stamp {
        if thor_same_path(stamp.path, file.path) {
            return stamp.revision == file.state.revision
        }
    }
    return false
}

@(private)
thor_clear_edit_undo :: proc(thor: ^Thor) {
    thor_free_edit_undo(thor.edit_undo[:])
    delete(thor.edit_undo)
    thor.edit_undo = nil
    thor_clear_edit_stamp(thor)
}

@(private)
thor_clear_edit_redo :: proc(thor: ^Thor) {
    thor_free_edit_undo(thor.edit_redo[:])
    delete(thor.edit_redo)
    thor.edit_redo = nil
    thor_clear_edit_stamp(thor)
}

@(private = "file")
thor_free_edit_undo :: proc(entries: []Edit_Undo_File) {
    for entry in entries {
        delete(entry.path)
        delete(entry.new_path)
        delete(entry.before)
        delete(entry.after)
    }
}

// True when any entry moved a file rather than its content, so the explorer and
// the git status have to be refreshed after the move.
@(private = "file")
thor_record_moves_files :: proc(record: []Edit_Undo_File) -> bool {
    for entry in record {
        if entry.kind != .Text {
            return true
        }
    }
    return false
}

// Reverses the last applied edit set across every file it touched, buffers and
// on-disk copies alike. Returns false — touching nothing — when any of them has
// moved on since; Ctrl+Z falls through to the focused buffer's own undo then.
// Walked backwards: the applier's phase order was Create, edits, Rename, Delete,
// and reversing it in place would undo a rename before the delete that followed it.
thor_undo_last_edits :: proc(thor: ^Thor) -> bool {
    if !thor_edit_set_owns_focus(thor, thor.edit_undo[:]) || !thor_edits_still_apply(thor, thor.edit_undo[:], forward = true) {
        return false
    }

    failed := false
    #reverse for &entry in thor.edit_undo {
        switch entry.kind {
        case .Text:
            if entry.open {
                file := thor_open_file_at(thor, entry.path)
                textedit.undo(&file.state)
                entry.revision = file.state.revision // what a redo has to still find
                continue
            }
            if werr := atomicfile.write(entry.path, transmute([]byte)entry.before); werr != nil {
                failed = true
            }
        case .Created:
            // Overwritten targets get their bytes back; a file the set made goes.
            if entry.existed {
                if werr := atomicfile.write(entry.path, transmute([]byte)entry.before); werr != nil {
                    failed = true
                }
            } else if dok, _ := thor_delete_resource(thor, entry.path); !dok {
                failed = true
            }
        case .Renamed:
            if rok, _ := thor_rename_resource(thor, entry.new_path, entry.path, false); !rok {
                failed = true
            }
        case .Deleted:
            if werr := atomicfile.write(entry.path, transmute([]byte)entry.before); werr != nil {
                failed = true
            }
        }
        if failed {
            thor_flash_status(thor, "Undo incomplete: a file could not be written", is_error = true)
            break
        }
    }

    files  := len(thor.edit_undo)
    record := thor.edit_undo
    thor.edit_undo = nil
    if thor_record_moves_files(record[:]) {
        thor_refresh_after_resource_ops(thor)
    }
    if failed {
        // Half reversed: there is no consistent state left to redo back to.
        thor_free_edit_undo(record[:])
        delete(record)
    } else {
        thor_clear_edit_redo(thor)
        thor.edit_redo = record
        thor_stamp_open_files(thor)
        thor_flash_status(thor, fmt.tprintf("Undid the edits in %d files", files))
    }
    return true
}

// Re-applies the edit set the last cross-file undo took back, on the terms of thor_undo_last_edits.
thor_redo_last_edits :: proc(thor: ^Thor) -> bool {
    if !thor_edit_set_owns_focus(thor, thor.edit_redo[:]) || !thor_edits_still_apply(thor, thor.edit_redo[:], forward = false) {
        return false
    }

    failed := false
    for &entry in thor.edit_redo {
        switch entry.kind {
        case .Text:
            if entry.open {
                file := thor_open_file_at(thor, entry.path)
                textedit.redo(&file.state)
                entry.revision = file.state.revision // what a later undo has to find
                continue
            }
            if werr := atomicfile.write(entry.path, transmute([]byte)entry.after); werr != nil {
                failed = true
            }
        case .Created:
            if werr := atomicfile.write(entry.path, transmute([]byte)entry.after); werr != nil {
                failed = true
            }
        case .Renamed:
            if rok, _ := thor_rename_resource(thor, entry.path, entry.new_path, false); !rok {
                failed = true
            }
        case .Deleted:
            if dok, _ := thor_delete_resource(thor, entry.path); !dok {
                failed = true
            }
        }
        if failed {
            thor_flash_status(thor, "Redo incomplete: a file could not be written", is_error = true)
            break
        }
    }

    files  := len(thor.edit_redo)
    record := thor.edit_redo
    thor.edit_redo = nil
    if thor_record_moves_files(record[:]) {
        thor_refresh_after_resource_ops(thor)
    }
    if failed {
        thor_free_edit_undo(record[:])
        delete(record)
    } else {
        thor_clear_edit_undo(thor)
        thor.edit_undo = record
        thor_stamp_open_files(thor)
        thor_flash_status(thor, fmt.tprintf("Redid the edits in %d files", files))
    }
    return true
}

// What the steps of a record checked so far leave at a path.
@(private = "file")
Sim_Kind :: enum {
    Absent,
    Content, // the file holds `text`
    Buffer,  // the open buffer moved with the set
    Moved,   // what stood at `text` stands here
}

@(private = "file")
Sim_Step :: struct {
    kind: Sim_Kind,
    path: string,
    text: string,
}

// One path after the simulated steps.
@(private = "file")
Sim_File :: struct {
    absent: bool,
    known:  bool, // the set wrote `text` there
    text:   string,
    disk:   string, // where the bytes are now, when neither absent nor known
    buffer: bool,   // the set already moved the open buffer
}

// What `path` is after `steps`, newest first. A path no step names is on disk as it is.
@(private = "file")
thor_sim_file :: proc(steps: []Sim_Step, path: string) -> Sim_File {
    path   := path
    buffer := false
    #reverse for step in steps {
        switch step.kind {
        case .Content:
            if thor_same_path(path, step.path) {
                return {known = true, text = step.text, buffer = buffer}
            }
        case .Buffer:
            buffer ||= thor_same_path(path, step.path)
        case .Absent:
            if thor_path_within(path, step.path) {
                return {absent = true}
            }
        case .Moved:
            if thor_path_within(path, step.path) {
                tail := thor_canon_path(path)[len(thor_canon_path(step.path)):]
                path = strings.concatenate({step.text, tail}, context.temp_allocator)
            }
        }
    }
    return {absent = !os.exists(path), disk = path, buffer = buffer}
}

@(private = "file")
thor_sim_holds :: proc(file: Sim_File, content: string) -> bool {
    if file.absent {
        return false
    }
    return file.known ? file.text == content : thor_file_holds(file.disk, content)
}

// True when every file in `record` still holds what the move expects, so the
// whole set can be applied. Checked before any of it is touched: a half-reversed
// rename is worse than one that was left alone. `forward` picks the side each
// closed file must currently hold — `after` to undo from, `before` to redo from.
// The entries are walked in the order the move runs them, each against what the
// ones before it leave, since one set can create, edit and rename the same file.
@(private = "file")
thor_edits_still_apply :: proc(thor: ^Thor, record: []Edit_Undo_File, forward: bool) -> bool {
    if len(record) == 0 {
        return false
    }
    steps := make([dynamic]Sim_Step, context.temp_allocator)
    for i in 0 ..< len(record) {
        entry := record[forward ? len(record) - 1 - i : i]
        if entry.kind == .Renamed {
            from := forward ? entry.new_path : entry.path
            to   := forward ? entry.path : entry.new_path
            if thor_sim_file(steps[:], from).absent || !thor_sim_file(steps[:], to).absent {
                return false
            }
            append(&steps, Sim_Step{.Moved, to, from}, Sim_Step{.Absent, from, ""})
            continue
        }

        now  := thor_sim_file(steps[:], entry.path)
        file := now.disk != "" ? thor_open_file_at(thor, now.disk) : nil
        // Undo and redo rewrite or delete the file; unsaved work in its buffer would go.
        if (entry.kind == .Created || entry.kind == .Deleted) && file != nil && !now.buffer && thor_file_dirty(file) {
            return false
        }
        switch entry.kind {
        case .Created:
            // Forward the file holds what the create wrote; backward it holds
            // what it had before, or is not there at all.
            if !forward && !entry.existed {
                if !now.absent {
                    return false
                }
            } else if !thor_sim_holds(now, forward ? entry.after : entry.before) {
                return false
            }
            if forward && !entry.existed {
                append(&steps, Sim_Step{.Absent, entry.path, ""})
            } else {
                append(&steps, Sim_Step{.Content, entry.path, forward ? entry.before : entry.after})
            }
        case .Deleted:
            if forward {
                if !now.absent {
                    return false
                }
                append(&steps, Sim_Step{.Content, entry.path, entry.before})
            } else {
                if !thor_sim_holds(now, entry.before) {
                    return false
                }
                append(&steps, Sim_Step{.Absent, entry.path, ""})
            }
        case .Text:
            if entry.open {
                // The revision proves the buffer entry is still on top: textedit
                // bumps it on every edit, undo and redo alike.
                if file == nil || (!now.buffer && file.state.revision != entry.revision) {
                    return false
                }
                append(&steps, Sim_Step{.Buffer, entry.path, ""})
                continue
            }
            if !thor_sim_holds(now, forward ? entry.after : entry.before) {
                return false
            }
            // Opened since it was rewritten: the reload that the write triggers must
            // not be able to drop unsaved work.
            if file != nil && (!file.loaded || file.state.revision != file.saved_revision) {
                return false
            }
            append(&steps, Sim_Step{.Content, entry.path, forward ? entry.before : entry.after})
        case .Renamed: // handled above
        }
    }
    return true
}

// True when the file at `path` reads back exactly `content`.
@(private = "file")
thor_file_holds :: proc(path, content: string) -> bool {
    data, err := os.read_entire_file(path, context.temp_allocator)
    return err == nil && string(data) == content
}

// Applies a rename's edits once they land.
@(private = "file")
thor_apply_rename :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.rename_request_id {
        return
    }
    thor.rename_request_id = 0
    if !res.ok || (len(res.edits) == 0 && len(res.resource_ops) == 0) {
        thor_flash_status(thor, res.message.text != "" ? fmt.tprintf("Rename refused: %s", res.message.text) : "Nothing to rename here", is_error = true)
        return
    }
    applied, files, ok, reason := thor_apply_edits(thor, res.edits[:], thor.rename_path, res.revision, res.resource_ops[:])
    if !ok {
        verb := applied > 0 ? "incomplete" : "aborted"
        thor_flash_status(thor, fmt.tprintf("Rename %s: %s", verb, reason), is_error = true)
        return
    }
    if res.file_limit > 0 {
        thor_flash_status(
            thor,
            fmt.tprintf("Renamed %d occurrences in %d files; only the first %d files were searched", applied, files, res.file_limit),
            is_error = true,
        )
        return
    }
    thor_flash_status(thor, fmt.tprintf("Renamed %d occurrences in %d files", applied, files))
}

// Finds (or creates) the target entry for `path`, reading the file's current
// content once. False refuses the whole edit set: unsaved changes the engine's
// on-disk scan never saw, an `origin` buffer edited since the request was made,
// or an unreadable file.
@(private = "file")
thor_edit_target :: proc(thor: ^Thor, targets: ^[dynamic]Edit_Target, path: string, origin: string, snapshot: u64) -> (int, bool) {
    canonical := thor_abs_path(path)
    for target, index in targets^ {
        if thor_same_path(target.path, canonical) {
            return index, true
        }
    }

    for file in thor.open_files {
        if !thor_same_path(file.path, canonical) {
            continue
        }
        if !file.loaded {
            return 0, false
        }
        if thor_same_path(canonical, origin) {
            // The buffer the edits were computed against: its offsets only hold
            // while it is still at the revision that was snapshotted.
            if file.state.revision != snapshot {
                return 0, false
            }
        } else if file.state.revision != file.saved_revision {
            return 0, false // unsaved changes; the engine measured the disk copy
        }
        append(targets, Edit_Target{
            path = canonical,
            file = file,
            // A copy: the targets are collected first and edited after, so this
            // one outlives edits made to another buffer in the same set.
            text = textedit.text_clone(&file.state, context.temp_allocator),
            edits = make([dynamic]lang.Text_Edit, context.temp_allocator),
        })
        return len(targets) - 1, true
    }

    data, rerr := os.read_entire_file(canonical, context.temp_allocator)
    if rerr != nil {
        return 0, false
    }
    disk    := string(data)
    text, _ := thor_to_buffer_text(disk)
    append(
        targets,
        Edit_Target{
            path = canonical,
            text = text,
            disk_text = disk,
            ending = thor_detect_line_ending(disk),
            edits = make([dynamic]lang.Text_Edit, context.temp_allocator),
        },
    )
    return len(targets) - 1, true
}

// Ctrl+Shift+Space: resolve the call the caret is inside and show its signature,
// with the active argument bracketed, in a popup above the caret. Async; the
// result is shown by thor_show_signature. The explicit keybind flashes when the
// caret is not in a call.
thor_signature_help :: proc(thor: ^Thor) {
    editor := thor_active_editor(thor)
    file   := thor_active_open_file(thor)
    thor_request_signature(thor, editor, file, auto = false)
}

// Editor auto-trigger: as the caret moves inside a call (typing `(`/`,`, editing
// arguments), resolve the enclosing call silently — no flash when the caret is
// not in one, and any live popup is dismissed instead.
thor_editor_signature_help :: proc(data: rawptr, editor: ^editview.Editor, state: ^textedit.State, offset: int) {
    thor := cast(^Thor)data
    for file in thor.open_files {
        if &file.state != state {
            continue
        }
        thor_request_signature(thor, editor, file, auto = true)
        return
    }
}

// Editor auto-trigger: fired by the widget after a character is typed. Finds
// the file bound to `state`, exactly like thor_editor_signature_help, and asks
// thor_format_on_type whether it applies.
thor_editor_on_type :: proc(data: rawptr, editor: ^editview.Editor, state: ^textedit.State, offset: int, char: string) {
    thor := cast(^Thor)data
    for file in thor.open_files {
        if &file.state != state {
            continue
        }
        thor_format_on_type(thor, file, offset, char)
        return
    }
}

// Dispatches a Signature_Help request for `file`'s caret, binding the result to
// `editor` now rather than to whatever is active when it lands — a pane switch
// dispatches no new request. `auto` marks the typing-driven trigger (silent on
// miss, debounced) apart from the keybind (flashes on miss, immediate).
@(private = "file")
thor_request_signature :: proc(thor: ^Thor, editor: ^editview.Editor, file: ^Open_File, auto: bool) {
    if editor == nil || file == nil || !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    caret  := textedit.primary_cursor(&file.state).caret
    id: u64
    if auto {
        id = lang.manager_request_debounced(&thor.lang_manager, .Signature_Help, file.path, ext, source, caret, file.state.revision, thor.workspace_dir)
    } else {
        id = lang.manager_request_latest(&thor.lang_manager, .Signature_Help, file.path, ext, source, caret, file.state.revision, thor.workspace_dir)
    }
    if id == 0 {
        return
    }
    thor.signature_editor = editor
    thor.signature_request_id = id
    thor.signature_auto = auto
}

// F3: render the documentation for the package the caret refers to (an import,
// a `pkg.Symbol` operand, or — failing that — the file's own package). Async;
// thor_show_package_doc opens the rendered page in the other editor pane when it
// lands. A superseded result (a newer F3) is dropped by id.
thor_package_doc :: proc(thor: ^Thor) {
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    id     := lang.manager_request_latest(
        &thor.lang_manager,
        .Package_Doc,
        file.path,
        ext,
        source,
        textedit.primary_cursor(&file.state).caret,
        file.state.revision,
        thor.workspace_dir,
    )
    if id == 0 {
        return
    }
    thor.package_doc_request_id = id
}

// Shows a rendered package-doc page in the pane the user is not editing in,
// opening the split if it was closed. Drops a superseded result by id. The page
// is a per-package temp file, outside the workspace so the analyzer never
// indexes it, reused on repeat presses.
@(private = "file")
thor_show_package_doc :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.package_doc_request_id {
        return
    }
    thor.package_doc_request_id = 0
    if !res.ok || res.doc.text == "" {
        thor_flash_status(thor, "No package documentation here", is_error = true)
        return
    }

    dir := thor_docs_dir()
    if dir == "" {
        return
    }
    if !os.exists(dir) {
        if err := os.make_directory(dir); err != nil {
            log.errorf("Could not create doc directory %q: %v", dir, err)
            thor_flash_status(thor, "Could not create the documentation folder", is_error = true)
            return
        }
    }
    stem           := thor_doc_file_stem(strings.trim_prefix(res.doc.title, "package "))
    // A .md doc so it renders as Markdown documentation (OLS-style: fenced
    // signatures + doc prose), not as an Odin source tab.
    file_name      := strings.concatenate({stem, ".md"}, context.temp_allocator)
    path, join_err := filepath.join({dir, file_name}, context.temp_allocator)
    if join_err != nil {
        log.errorf("Could not build a doc path for %q: %v", file_name, join_err)
        thor_flash_status(thor, "Could not write the documentation page", is_error = true)
        return
    }

    // The doc goes in the pane beside the one the user is editing in.
    thor_render_doc_in_pane(thor, path, res.doc.text, thor_side_pane(thor))
}

// The per-session directory package-doc pages are written to: a `thor-docs`
// folder under the OS temp dir, deliberately outside any workspace so the Odin
// analyzer's workspace scan never picks the pages up as source. "" when no temp
// dir is known (then the doc is silently skipped rather than written to the CWD).
@(private = "file")
thor_docs_dir :: proc() -> string {
    base := os.get_env("TEMP", context.temp_allocator)
    if base == "" {
        base = os.get_env("TMP", context.temp_allocator)
    }
    when ODIN_OS != .Windows {
        // TEMP and TMP are Windows names; POSIX uses TMPDIR and falls back to /tmp.
        if base == "" {
            base = os.get_env("TMPDIR", context.temp_allocator)
        }
        if base == "" {
            base = "/tmp"
        }
    }
    if base == "" {
        return ""
    }
    joined, join_err := filepath.join({base, "thor-docs"}, context.temp_allocator)
    return join_err == nil ? joined : ""
}

// A filesystem-safe stem for a package's doc file: keeps identifier bytes,
// replaces anything else with '_'. Temp-allocated.
@(private = "file")
thor_doc_file_stem :: proc(name: string) -> string {
    if name == "" {
        return "package"
    }
    b := strings.builder_make(context.temp_allocator)
    for i in 0 ..< len(name) {
        c := name[i]
        if c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
            strings.write_byte(&b, c)
        } else {
            strings.write_byte(&b, '_')
        }
    }
    return strings.to_string(b)
}

// Writes `text` to `path` and shows it in editor pane `pane`, which must exist.
// An already-open doc buffer is refreshed in
// place (and kept clean so autosave never fires); a new one is opened into the
// pane without moving keyboard focus off the user's code.
@(private = "file")
thor_render_doc_in_pane :: proc(thor: ^Thor, path, text: string, pane: int) {
    if werr := atomicfile.write(path, transmute([]byte)text); werr != nil {
        log.errorf("Could not write %q: %v", path, werr)
        thor_flash_status(thor, "Could not write the documentation page", is_error = true)
        return
    }
    canonical := thor_abs_path(path)

    if file, index := thor_find_open_file(thor, canonical); file != nil {
        if file.loaded {
            textedit.set_text(&file.state, text)
            thor_mark_saved(file)
            thor_invalidate_file_derived(file)
        }
        thor.pane_file[pane] = index
        thor_bind_pane(thor, pane)
        thor_sync_active_signal(thor)
        return
    }

    // Not open yet: thor_open_file routes to the active pane, so borrow it
    // briefly to land the doc in `pane`, then restore focus/active state.
    prev := thor.active_pane
    thor.active_pane = pane
    thor_open_file(thor, canonical)
    thor.active_pane = prev
    thor_sync_active_signal(thor)
}

// Editor auto-trigger: dispatches a Completion request at `offset`, remembering
// the pane so the async result routes back to it. Returns true when one was
// dispatched, so the editor holds off on its buffer-word fallback.
thor_editor_completion :: proc(data: rawptr, editor: ^editview.Editor, state: ^textedit.State, offset: int) -> bool {
    thor := cast(^Thor)data
    for file in thor.open_files {
        if &file.state != state {
            continue
        }
        if !file.loaded {
            return false
        }
        ext := thor_lang_key(thor, file.name)
        if !lang.manager_supports(&thor.lang_manager, ext) {
            return false
        }
        source := textedit.text(&file.state)
        // Debounced: a fast typist would otherwise spawn a worker and clone the
        // whole buffer per keystroke, only for the next key to cancel it.
        id     := lang.manager_request_debounced(
            &thor.lang_manager,
            .Completion,
            file.path,
            ext,
            source,
            offset,
            file.state.revision,
            thor.workspace_dir,
            trigger = thor_completion_trigger(source, offset),
        )
        if id == 0 {
            return false
        }
        thor.completion_editor = editor
        thor.completion_request_id = id
        return true
    }
    return false
}

// The character that opened the list, when it is not part of the word being
// typed — a backend uses it to tell an explicit list from one a character asked
// for. A word character is never a trigger: the request is for the word, not for
// the letter that grew it.
@(private = "file")
thor_completion_trigger :: proc(source: string, offset: int) -> string {
    if offset <= 0 || offset > len(source) {
        return ""
    }
    c := source[offset - 1]
    if c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80 {
        return ""
    }
    return source[offset - 1:offset]
}

// Fills the completion popup once its request lands. Drops a superseded result
// (a later keystroke fired a newer request) by id, and one whose buffer snapshot
// is stale, then hands the candidates to the editor tinted by kind.
@(private = "file")
thor_update_completion :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.completion_request_id || thor.completion_editor == nil {
        return
    }
    thor.completion_request_id = 0
    editor := thor.completion_editor
    if !res.ok || len(res.completions) == 0 || editor.state == nil || editor.state.revision != res.revision {
        return
    }
    file := thor_open_file_for_state(thor, editor.state)
    if file == nil {
        return
    }
    thor_completion_take(thor, res, file)

    items := make([dynamic]editview.Completion_Item, context.temp_allocator)
    for item, i in thor.completion_items {
        append(&items, editview.Completion_Item{
            text = item.label,
            owner_id = i + 1, // zero says "the editor's own buffer word"
            insert = item.insert,
            filter = item.filter,
            start = item.start,
            end = item.end,
            snippet = item.snippet,
            color = thor_symbol_color(thor, item.kind),
            note = item.note,
        })
    }
    editview.editor_set_completions(editor, items[:], complete = !res.incomplete)
}

// Takes the candidates off a result and keeps them: the Result is freed as soon
// as this handler returns, but the popup hands one back on accept a keystroke or
// more later. The owned strings move, they are not cloned again.
@(private = "file")
thor_completion_take :: proc(thor: ^Thor, res: ^lang.Result, file: ^Open_File) {
    thor_completion_clear(thor)
    thor.completion_items = res.completions
    res.completions = nil // ownership moved; result_free must not free it twice
    thor.completion_path = strings.clone(file.path)
    thor.completion_revision = res.revision
}

@(private)
thor_completion_clear :: proc(thor: ^Thor) {
    for item in thor.completion_items {
        delete(item.label)
        delete(item.kind)
        delete(item.detail)
        delete(item.note)
        delete(item.documentation)
        delete(item.insert)
        delete(item.filter)
        delete(item.sort)
        delete(item.command)
        delete(item.arguments)
        delete(item.raw)
        for edit in item.extra_edits {
            delete(edit.path)
            delete(edit.old_text)
            delete(edit.new_text)
        }
        delete(item.extra_edits)
    }
    delete(thor.completion_items)
    thor.completion_items = nil
    thor.completion_doc_owner = 0
    thor.completion_doc_target = 0
    thor.completion_doc_request_id = 0
    delete(thor.completion_path)
    thor.completion_path = ""
    thor.completion_revision = 0
}

// The open file a widget's buffer belongs to, or nil.
@(private = "file")
thor_open_file_for_state :: proc(thor: ^Thor, state: ^textedit.State) -> ^Open_File {
    for file in thor.open_files {
        if &file.state == state {
            return file
        }
    }
    return nil
}

// How long the selection rests on a row before its documentation is asked for.
COMPLETION_DOC_DELAY :: 150 * time.Millisecond

// The candidate under the popup's selection, or nil for a buffer word.
@(private)
thor_completion_selected_item :: proc(thor: ^Thor, editor: ^editview.Editor) -> ^lang.Completion_Item {
    if editor.completion_selected < 0 || editor.completion_selected >= len(editor.completion_rows) {
        return nil
    }
    index := editor.completion_rows[editor.completion_selected].owner_id - 1
    if index < 0 || index >= len(thor.completion_items) {
        return nil
    }
    return &thor.completion_items[index]
}

// Asks the server for the selected candidate's detail and documentation once the
// selection has rested on it, and only for a candidate that carries the payload a
// resolve needs and was not asked before. First pass only: input never reaches the
// later passes of a frame.
@(private)
thor_completion_doc_update :: proc(thor: ^Thor, editor: ^editview.Editor) {
    if thor.frame_pass != 0 || thor.completion_editor != editor {
        return
    }
    item := thor_completion_selected_item(thor, editor)
    if item == nil {
        thor.completion_doc_owner = 0
        return
    }
    owner := editor.completion_rows[editor.completion_selected].owner_id
    if owner != thor.completion_doc_owner {
        thor.completion_doc_owner = owner
        thor.completion_doc_since = time.tick_now()
        return
    }
    if item.resolved || item.raw == "" || thor.completion_doc_request_id != 0 {
        return
    }
    if time.tick_since(thor.completion_doc_since) < COMPLETION_DOC_DELAY || editor.state == nil {
        return
    }
    file := thor_open_file_for_state(thor, editor.state)
    if file == nil || file.path != thor.completion_path {
        return
    }
    id := lang.manager_request_latest(
        &thor.lang_manager,
        .Resolve_Completion,
        file.path,
        thor_lang_key(thor, file.name),
        textedit.text(&file.state),
        0,
        file.state.revision,
        thor.workspace_dir,
        item = item.raw,
        backend = item.origin,
    )
    if id == 0 {
        item.resolved = true // nothing answers it; do not ask again
        return
    }
    thor.completion_doc_request_id = id
    thor.completion_doc_target = owner
}

// Keeps the detail and documentation a resolve answered with on the candidate it
// was asked for. Nothing else of the reply is used: the edits and the command only
// run when the row is accepted.
@(private = "file")
thor_merge_resolved_docs :: proc(thor: ^Thor, res: ^lang.Result) {
    thor.completion_doc_request_id = 0
    index := thor.completion_doc_target - 1
    if index < 0 || index >= len(thor.completion_items) {
        return
    }
    item := &thor.completion_items[index]
    item.resolved = true
    if !res.ok || len(res.completions) == 0 {
        return
    }
    reply := res.completions[0]
    if reply.detail != "" {
        delete(item.detail)
        item.detail = strings.clone(reply.detail)
    }
    if reply.documentation != "" {
        delete(item.documentation)
        item.documentation = strings.clone(reply.documentation)
    }
}

// Finishes an accepted candidate: the text is already in the buffer, so what is
// left is the changes it needs elsewhere (an import line), the parts a deferring
// server only fills in on resolve, and any command it named. The extra edits were
// computed against the buffer as it was before the accept, so anything at or past
// where the text landed shifts by the length it changed; thor_apply_edits then
// validates every one against what is really there and refuses the whole set
// rather than splicing half of it.
thor_completion_accept :: proc(data: rawptr, editor: ^editview.Editor, state: ^textedit.State, owner_id, at, delta: int) {
    thor  := cast(^Thor)data
    index := owner_id - 1
    if index < 0 || index >= len(thor.completion_items) {
        return
    }
    item := thor.completion_items[index]
    file := thor_open_file_for_state(thor, state)
    if file == nil || file.path != thor.completion_path {
        return
    }

    if len(item.extra_edits) > 0 {
        thor_apply_completion_edits(thor, file, item.extra_edits[:], at, delta)
    }
    if item.raw != "" {
        thor_resolve_completion(thor, file, item, at)
    }
    if item.command != "" {
        thor_run_completion_command(thor, file, item)
    }
}

// Applies one candidate's edits, shifted onto the buffer as it is now.
@(private = "file")
thor_apply_completion_edits :: proc(thor: ^Thor, file: ^Open_File, edits: []lang.Text_Edit, at, delta: int) {
    shifted := make([dynamic]lang.Text_Edit, 0, len(edits), context.temp_allocator)
    for edit in edits {
        moved := edit
        if moved.start >= at {
            moved.start += delta
            moved.end += delta
        }
        append(&shifted, moved)
    }
    if _, _, ok, reason := thor_apply_edits(thor, shifted[:], file.path, file.state.revision); !ok {
        thor_flash_status(thor, fmt.tprintf("completion follow-up aborted: %s", reason), is_error = true)
    }
}

// Asks the server for the parts of the candidate it deferred. Async: the answer
// lands after the text has, so its edits are validated before they are applied.
@(private = "file")
thor_resolve_completion :: proc(thor: ^Thor, file: ^Open_File, item: lang.Completion_Item, at: int) {
    id := lang.manager_request_latest(
        &thor.lang_manager,
        .Resolve_Completion,
        file.path,
        thor_lang_key(thor, file.name),
        textedit.text(&file.state),
        at,
        file.state.revision,
        thor.workspace_dir,
        item = item.raw,
    )
    if id == 0 {
        return
    }
    thor.resolve_request_id = id
}

@(private = "file")
thor_run_completion_command :: proc(thor: ^Thor, file: ^Open_File, item: lang.Completion_Item) {
    id := lang.manager_request_latest(
        &thor.lang_manager,
        .Execute_Command,
        file.path,
        thor_lang_key(thor, file.name),
        textedit.text(&file.state),
        0,
        file.state.revision,
        thor.workspace_dir,
        command = item.command,
        command_args = item.arguments,
    )
    if id == 0 {
        return
    }
    thor.execute_command_request_id = id
    delete(thor.execute_command_title)
    thor.execute_command_title = strings.clone(item.label)
}

// Applies what completionItem/resolve filled in. The edits were computed against
// the buffer the resolve request carried — the one right after the accept — so
// they need no further shifting; thor_apply_edits still validates them, and a
// buffer the user has since typed in refuses them rather than splicing blind.
@(private = "file")
thor_apply_resolved_completion :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.resolve_request_id {
        return
    }
    thor.resolve_request_id = 0
    if !res.ok || len(res.completions) == 0 {
        return
    }
    item := res.completions[0]
    file := thor_open_file_at(thor, thor.completion_path)
    if file == nil {
        return
    }
    if len(item.extra_edits) > 0 {
        if _, _, ok, reason := thor_apply_edits(thor, item.extra_edits[:], file.path, file.state.revision); !ok {
            thor_flash_status(thor, fmt.tprintf("completion follow-up aborted: %s", reason), is_error = true)
        }
    }
    if item.command != "" {
        thor_run_completion_command(thor, file, item)
    }
}

// Asks the analyzer what every identifier in `file` is, so the highlighter can
// color the names the grammar cannot tell apart — a parameter, a local, a
// package and an undeclared typo all parse as a bare identifier. Driven by the
// highlight pass, not the caret. One request at a time: holding the slot paces
// this full-file walk to its own round trip, and the highlight pass re-asks on
// the next frame, so a file left behind by fast typing catches up on its own.
thor_request_semantic :: proc(thor: ^Thor, file: ^Open_File) {
    if thor.semantic_request_id != 0 || !file.loaded || thor_big_file(file) {
        return
    }
    if file.semantic_ready && file.semantic_revision == file.state.revision {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    source := textedit.text(&file.state)
    // Debounced as well as serialized: a fast typist would otherwise have a
    // classification in flight continuously, each one obsolete before it lands.
    id     := lang.manager_request_debounced(
        &thor.lang_manager,
        .Semantic_Tokens,
        file.path,
        ext,
        source,
        0, // whole-buffer request; there is no caret to answer about
        file.state.revision,
        thor.workspace_dir,
    )
    if id == 0 {
        return
    }
    thor.semantic_request_id = id
    delete(thor.semantic_path)
    thor.semantic_path = strings.clone(file.path)
    // What the tokens will be classified over. The merge rebases them onto the
    // live text through it, since the buffer moves on while this is in flight.
    delete(thor.semantic_source)
    thor.semantic_source = strings.clone(source)
}

// Stores a classification once it lands and marks the file's highlights stale.
// Looked up by path, since the tab may have closed while the request was in
// flight. Applied even when the buffer has moved past the revision it was
// computed at — offsets a keystroke behind beat flashing back to plain syntax
// colors — because the snapshot stored beside it lets the merge rebase them. An
// empty result still advances the revision, so a file the analyzer has nothing
// to say about is not re-asked every frame.
@(private = "file")
thor_update_semantic :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.semantic_request_id {
        return
    }
    thor.semantic_request_id = 0
    file := thor_open_file_at(thor, thor.semantic_path)
    delete(thor.semantic_path)
    thor.semantic_path = ""
    source := thor.semantic_source
    thor.semantic_source = ""
    // No backend took the request, so nothing was classified. Leaving the file
    // unanswered is what makes the highlight pass ask again.
    if file == nil || res.undispatched {
        delete(source)
        return
    }
    clear(&file.semantic)
    append(&file.semantic, ..res.tokens[:])
    delete(file.semantic_source)
    file.semantic_source = source
    file.semantic_revision = res.revision
    file.semantic_ready = true
    file.highlighted = false // re-merged by the per-frame highlight pass
}

// Frees the jump targets kept from the last symbol picker.
thor_clear_doc_symbols :: proc(thor: ^Thor) {
    for sym in thor.doc_symbols {
        delete(sym.path)
    }
    clear(&thor.doc_symbols)
}

// Mouse dwell: the editor asks the owner to resolve a hover at `offset`. The
// pane is remembered so the async result routes back to it. A snapshot of the
// buffer goes with the request, so the worker never races later edits.
thor_editor_hover :: proc(data: rawptr, editor: ^editview.Editor, state: ^textedit.State, offset: int) {
    thor := cast(^Thor)data
    for file in thor.open_files {
        if &file.state != state {
            continue
        }
        if !file.loaded {
            return
        }
        ext := thor_lang_key(thor, file.name)
        if !lang.manager_supports(&thor.lang_manager, ext) {
            return
        }
        source := textedit.text(&file.state)
        id     := lang.manager_request_latest(&thor.lang_manager, .Hover, file.path, ext, source, offset, file.state.revision, thor.workspace_dir)
        if id == 0 {
            return
        }
        thor.hover_editor = editor
        thor.hover_request_id = id
        return
    }
}

// Reaped on the main thread once per frame (see the run loop). Applies whatever
// the backend resolved; a failed go-to-definition flashes the statusline.
thor_on_lang_result :: proc(user: rawptr, res: ^lang.Result) {
    prof.proc_scope()
    thor := cast(^Thor)user
    #partial switch res.kind {
    case .Definition:
        if thor_peek_take_result(thor, res) {
            return
        }
        if !thor_request_slot_take(thor, &thor.goto_request, res) {
            return
        }
        if !res.ok {
            thor_flash_status(thor, "No definition found", is_error = true)
        } else if len(res.symbols) > 1 {
            // Several workspace files declare the name; let the user pick.
            thor_show_definition_candidates(thor, res)
        } else {
            thor_goto_location(thor, res.location.path, res.location.start)
        }
    case .Type_Definition, .Declaration:
        if !thor_request_slot_take(thor, &thor.goto_request, res) {
            return
        }
        if !res.ok {
            thor_flash_status(thor, res.kind == .Declaration ? "No declaration found" : "No type definition found", is_error = true)
        } else if len(res.symbols) > 1 {
            thor_show_definition_candidates(thor, res)
        } else {
            thor_goto_location(thor, res.location.path, res.location.start)
        }
    case .Hover:
        // Drop superseded results; only the latest request's answer may show,
        // and only while its buffer snapshot is still current.
        if res.id != thor.hover_request_id || thor.hover_editor == nil {
            return
        }
        editor := thor.hover_editor
        if res.ok && editor.state != nil && editor.state.revision == res.revision {
            editview.editor_show_hover(editor, res.hover.text, res.hover.start, res.hover.end)
        }
    case .Document_Symbols:
        if !thor_request_slot_take(thor, &thor.doc_symbols_request, res) {
            return
        }
        thor_show_symbols(thor, res, "No symbols in file")
    case .Workspace_Symbols:
        thor_update_workspace_symbols(thor, res)
    case .References:
        thor_update_references(thor, res)
    case .Signature_Help:
        thor_show_signature(thor, res)
    case .Completion:
        thor_update_completion(thor, res)
    case .Resolve_Completion:
        if res.id != 0 && res.id == thor.completion_doc_request_id {
            thor_merge_resolved_docs(thor, res)
        } else {
            thor_apply_resolved_completion(thor, res)
        }
    case .Package_Doc:
        thor_show_package_doc(thor, res)
    case .Rename:
        thor_apply_rename(thor, res)
    case .Diagnostics:
        thor_apply_diagnostics(thor, res)
    case .Syntax_Diagnostics:
        thor_apply_syntax_diagnostics(thor, res)
    case .Code_Actions:
        thor_show_code_actions(thor, res)
    case .Semantic_Tokens:
        thor_update_semantic(thor, res)
    case .Inlay_Hints:
        thor_update_inlays(thor, res)
    case .Document_Highlight:
        thor_update_occurrences(thor, res)
    case .Format:
        thor_apply_format(thor, res)
    case .Format_Range:
        thor_apply_format_range(thor, res)
    case .Format_On_Type:
        thor_apply_on_type_format(thor, res)
    case .Execute_Command:
        thor_apply_execute_command(thor, res)
    case .Resolve_Action:
        thor_apply_resolved_action(thor, res)
    case .Progress:
        thor_apply_progress(thor, res)
    case .Apply_Edit:
        thor_apply_pushed_edit(thor, res)
    case .Message:
        thor_flash_status(thor, res.message.text, res.message.error)
    case .Call_Hierarchy, .Type_Hierarchy, .Implementations:
        thor_on_symbol_list(thor, res)
    case .Selection_Range:
        thor_on_selection_chain(thor, res)
    case .Code_Lens:
        thor_on_lens(thor, res)
    case .Folding_Range:
        thor_on_lang_folds(thor, res)
    case .Document_Link:
        thor_on_links(thor, res)
    case .Linked_Editing_Range:
        thor_on_linked_ranges(thor, res)
    }
}

// Applies a server-initiated workspace/applyEdit, then answers the reply the
// server is blocked on. The server may push this unprompted, so there is no
// origin buffer: an empty `origin` never matches a real path, which validates
// every file against its own current content.
@(private = "file")
thor_apply_pushed_edit :: proc(thor: ^Thor, res: ^lang.Result) {
    _, _, ok, _ := thor_apply_edits(thor, res.edits[:], "", 0, res.resource_ops[:])
    if res.on_applied != nil {
        res.on_applied(res.token, ok)
    }
}

// Applies a server's $/progress push to the statusline. A "begin"/"report"
// step replaces the shown message; "end" clears it, so the indicator goes
// away with the work instead of freezing on its last message.
@(private = "file")
thor_apply_progress :: proc(thor: ^Thor, res: ^lang.Result) {
    delete(thor.lsp_progress_message)
    thor.lsp_progress_message = res.progress.done ? "" : strings.clone(res.progress.message)
}

// Shows the resolved signature in a popup above the caret, bracketing the active
// argument. Drops a superseded result by id. A procedure group answers with one
// entry per member, drawn one per line with the matched one marked.
@(private = "file")
thor_show_signature :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.signature_request_id || thor.signature_editor == nil {
        return
    }
    thor.signature_request_id = 0
    auto   := thor.signature_auto
    editor := thor.signature_editor
    if !res.ok || len(res.signature.entries) == 0 {
        // An auto request that finds no call just dismisses whatever popup was up
        // (the caret has moved out of the call); only the explicit keybind flashes.
        if auto {
            editview.editor_clear_signature(editor)
        } else {
            thor_flash_status(thor, "No signature found")
        }
        return
    }
    if editor.state == nil || editor.state.revision != res.revision {
        return
    }
    editview.editor_show_signature(editor, thor_signature_text(res.signature), textedit.primary_cursor(editor.state).caret)
}

// Lays the signature entries out for the popup. A lone signature is drawn bare,
// so an ordinary call gets no marker column. Two or more are one per line with
// the matched entry marked `>`, and only that entry brackets its active
// parameter — the caret is in one argument slot. Temp-allocated;
// editor_show_signature clones it.
@(private = "file")
thor_signature_text :: proc(sig: lang.Signature_Info) -> string {
    if len(sig.entries) == 1 {
        return thor_signature_line(sig.entries[0], active = true)
    }
    b := strings.builder_make(context.temp_allocator)
    for entry, i in sig.entries {
        if i > 0 {
            strings.write_byte(&b, '\n')
        }
        active := i == sig.active
        strings.write_string(&b, active ? "> " : "  ")
        strings.write_string(&b, thor_signature_line(entry, active))
    }
    return strings.to_string(b)
}

// One entry's label, with its active parameter bracketed when the entry is the
// matched one and the backend reported a span for it.
@(private = "file")
thor_signature_line :: proc(entry: lang.Signature_Entry, active: bool) -> string {
    label := entry.label
    if !active || entry.active_end <= entry.active_start {
        return label
    }
    if entry.active_start < 0 || entry.active_end > len(label) {
        return label
    }
    return fmt.tprintf("%s[%s]%s", label[:entry.active_start], label[entry.active_start:entry.active_end], label[entry.active_end:])
}

// Fills the already-open (loading) references picker once its scan lands. Drops
// a superseded (or already-replaced/closed) result the same way workspace
// symbols does, and closes the loading picker with a flash when nothing matched.
@(private = "file")
thor_update_references :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.references_request_id {
        return
    }
    thor.references_request_id = 0
    if !thor_palette_pick_loading(thor) {
        return // picker closed or replaced by another pick; drop the result
    }
    if !res.ok || len(res.symbols) == 0 {
        thor_palette_close(thor)
        thor_flash_status(thor, "No references found")
        thor_flash_file_limit(thor, res)
        return
    }
    thor_flash_file_limit(thor, res)
    items := thor_build_reference_items(thor, res)
    thor_palette_pick_rich_set(thor, items)
}

// Says that a workspace-wide search did not reach every file.
thor_flash_file_limit :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.file_limit > 0 {
        thor_flash_status(thor, fmt.tprintf("Incomplete: only the first %d files of the workspace were searched", res.file_limit), is_error = true)
    }
}

// Builds the references picker rows: each is the source line the usage sits on,
// with its "path:line" at the right of the row. Rebuilds the jump targets
// in the same order, so the shared pick callback maps a row to file and offset.
@(private = "file")
thor_build_reference_items :: proc(thor: ^Thor, res: ^lang.Result) -> []Pick_Item {
    thor_clear_doc_symbols(thor)
    items := make([dynamic]Pick_Item, context.temp_allocator)
    for sym in res.symbols {
        append(&thor.doc_symbols, Doc_Symbol{path = strings.clone(sym.path), offset = sym.offset})
        append(&items, Pick_Item{text = sym.signature, name_len = 0, color = thor.theme.primary_text_color, note = thor_symbol_location(thor, sym)})
    }
    return items[:]
}

// Fills the already-open (loading) workspace-symbol picker once its scan lands,
// dropping a superseded or closed-picker result. An empty result from the
// native engine's always-full scan closes the picker with a flash; an empty
// typed one just empties the list, since "nothing matches this text" is not
// "nothing to show".
@(private = "file")
thor_update_workspace_symbols :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.workspace_symbols_request_id {
        return
    }
    thor.workspace_symbols_request_id = 0
    if !thor_palette_pick_loading(thor) {
        return // picker closed or replaced by another pick; drop the result
    }
    if !res.ok || len(res.symbols) == 0 {
        if thor.workspace_symbols_typing {
            thor_palette_pick_rich_set(thor, {})
            return
        }
        thor_palette_close(thor)
        thor_flash_status(thor, "No symbols in workspace")
        thor_flash_file_limit(thor, res)
        return
    }
    thor_flash_file_limit(thor, res)
    items := thor_build_symbol_items(thor, res)
    thor_palette_pick_rich_set(thor, items)
}

// Builds the rich symbol picker and opens it. Each row is the real Odin
// declaration, its name tinted by kind. The result is freed right after this
// returns, so each jump target is cloned into Thor-owned storage the pick
// callback reads on a later frame; the palette copies the display strings.
@(private = "file")
thor_show_symbols :: proc(thor: ^Thor, res: ^lang.Result, empty_message: string) {
    if !res.ok || len(res.symbols) == 0 {
        thor_flash_status(thor, empty_message)
        return
    }
    items := thor_build_symbol_items(thor, res)
    thor_palette_pick_rich(thor, "Go to symbol...", items, thor_pick_symbol, thor)
}

// A go-to-definition that resolved to several workspace declarations: lists the
// candidates in the rich picker instead of silently jumping to the first.
@(private = "file")
thor_show_definition_candidates :: proc(thor: ^Thor, res: ^lang.Result) {
    items := thor_build_symbol_items(thor, res)
    thor_palette_pick_rich(thor, "Multiple definitions...", items, thor_pick_symbol, thor)
}

// Rebuilds the picker's jump targets (doc_symbols) from a symbol result and
// returns the matching rich rows in the same order, temp-allocated (the palette
// deep-copies them). Shared by the document-symbol and workspace-symbol pickers.
thor_build_symbol_items :: proc(thor: ^Thor, res: ^lang.Result) -> []Pick_Item {
    thor_clear_doc_symbols(thor)
    items := make([dynamic]Pick_Item, context.temp_allocator)
    for sym in res.symbols {
        append(&thor.doc_symbols, Doc_Symbol{path = strings.clone(sym.path), offset = sym.offset})
        // A server-backed symbol carries no signature when it could not read the
        // declaring line (SymbolInformation has no `detail` field at all, and a
        // cross-file workspace scan needs a disk read the native engine never
        // does): fall back to the bare name rather than a row with no text.
        text := sym.signature != "" ? sym.signature : sym.name
        append(
            &items,
            Pick_Item{text = text, name_len = min(len(sym.name), len(text)), color = thor_symbol_color(thor, sym.kind), note = thor_symbol_location(thor, sym)},
        )
    }
    return items[:]
}

// Pick callback: jumps to the chosen row's file and offset. The index is into
// doc_symbols, which the palette kept in the order it was handed the items.
thor_pick_symbol :: proc(data: rawptr, index: int) {
    thor := cast(^Thor)data
    if index < 0 || index >= len(thor.doc_symbols) {
        return
    }
    sym := thor.doc_symbols[index]
    thor_goto_location(thor, sym.path, sym.offset)
}

// The longest path a symbol row's note shows before it is cut in the middle.
SYMBOL_PATH_MAX :: 40

// The location note of a symbol row: its workspace-relative path, cut in the
// middle, and 1-based line. Temp-allocated; the palette copies it.
@(private = "file")
thor_symbol_location :: proc(thor: ^Thor, sym: lang.Symbol) -> string {
    rel := thor_path_middle(thor_relative_path(sym.path, thor.workspace_dir), SYMBOL_PATH_MAX)
    return fmt.tprintf("%s:%d", rel, sym.line)
}

// Tints a symbol name by its kind, reusing the theme's syntax colors so the
// picker reads like code.
@(private)
thor_symbol_color :: proc(thor: ^Thor, kind: string) -> ui.Color {
    switch kind {
    case "function":
        return thor.theme.functions_color
    case "type":
        return thor.theme.types_color
    case "enum":
        return thor.theme.types_color
    case "constant":
        return thor.theme.constants_color
    case "var":
        return thor.theme.variables_color
    case "keyword":
        return thor.theme.keywords_color
    case "namespace":
        return thor.theme.namespaces_color
    case "field":
        return thor.theme.properties_color
    case "enum_member":
        return thor.theme.constants_color
    }
    return thor.theme.primary_text_color
}

// Posts a transient statusline notice, shown for STATUS_MESSAGE_SECS. Errors
// (is_error) are drawn in the theme's error color, other notices accented.
thor_flash_status :: proc(thor: ^Thor, message: string, is_error := false) {
    delete(thor.status_message)
    thor.status_message = strings.clone(message)
    thor.status_message_time = platform.time()
    thor.status_message_error = is_error
}

// Jumps to `offset` in the file at `path`, opening it if needed. When the target
// is still loading, the jump is deferred to thor_apply_pending_goto.
@(private)
thor_goto_location :: proc(thor: ^Thor, path: string, offset: int) {
    thor_jump_record(thor)
    canonical := thor_abs_path(path)

    if file, index := thor_find_open_file(thor, canonical); file != nil {
        thor_set_active_file(thor, index)
        if file.loaded {
            thor_place_caret(thor, file, offset)
        } else {
            thor_set_pending_goto(thor, canonical, offset)
        }
        return
    }

    // Not open: open it, then finish the jump once its buffer lands.
    thor_set_pending_goto(thor, canonical, offset)
    thor_open_file(thor, path)
}

// Jumps to LINE:COL (1-based) in the file at `path`, opening it if needed. Like
// thor_goto_location but for callers that have a line/column (console error
// output) rather than a byte offset; the offset is resolved against the buffer
// once it has loaded.
thor_goto_file_line_col :: proc(thor: ^Thor, path: string, line, col: int) {
    thor_jump_record(thor)
    canonical := thor_abs_path(path)

    if file, index := thor_find_open_file(thor, canonical); file != nil {
        thor_set_active_file(thor, index)
        if file.loaded {
            thor_place_caret(thor, file, offset_for_line_col(file, line, col))
        } else {
            thor_set_pending_goto_line_col(thor, canonical, line, col)
        }
        return
    }

    thor_set_pending_goto_line_col(thor, canonical, line, col)
    thor_open_file(thor, path)
}

// Byte offset of the (1-based) line/column within a loaded file's buffer.
@(private = "file")
offset_for_line_col :: proc(file: ^Open_File, line, col: int) -> int {
    text  := textedit.text(&file.state)
    start := textedit.state_line_start(&file.state, max(line - 1, 0)) + max(col - 1, 0)
    return clamp(start, 0, len(text))
}

// Applies a deferred jump once its file has loaded. Called each frame from
// thor_update_files, after the I/O reap that may have completed the load.
thor_apply_pending_goto :: proc(thor: ^Thor) {
    if !thor.pending_goto_active {
        return
    }
    if file, index := thor_find_open_file(thor, thor.pending_goto_path); file != nil {
        if !file.loaded && !file.load_failed {
            return // still loading; retry next frame
        }
        if !file.load_failed {
            thor_set_active_file(thor, index)
            offset := thor.pending_goto_offset
            if thor.pending_goto_line > 0 {
                offset = offset_for_line_col(file, thor.pending_goto_line, thor.pending_goto_col)
            }
            thor_place_caret(thor, file, offset)
        }
    }
    thor_clear_pending_goto(thor)
}

// Puts the caret at `offset` and centers the view on it; the one place every
// jump lands.
@(private = "file")
thor_place_caret :: proc(thor: ^Thor, file: ^Open_File, offset: int) {
    textedit.set_single_cursor(&file.state, offset)
    editor := thor_active_editor(thor)
    editview.editor_center_on_caret(editor)
}

@(private = "file")
thor_set_pending_goto :: proc(thor: ^Thor, path: string, offset: int) {
    delete(thor.pending_goto_path)
    thor.pending_goto_path = strings.clone(path)
    thor.pending_goto_offset = offset
    thor.pending_goto_line = 0
    thor.pending_goto_active = true
}

// Like thor_set_pending_goto but defers with a 1-based line/column, resolved to
// an offset against the buffer once it loads.
@(private = "file")
thor_set_pending_goto_line_col :: proc(thor: ^Thor, path: string, line, col: int) {
    delete(thor.pending_goto_path)
    thor.pending_goto_path = strings.clone(path)
    thor.pending_goto_line = line
    thor.pending_goto_col = col
    thor.pending_goto_active = true
}

@(private = "file")
thor_clear_pending_goto :: proc(thor: ^Thor) {
    delete(thor.pending_goto_path)
    thor.pending_goto_path = ""
    thor.pending_goto_active = false
    thor.pending_goto_line = 0
}
