package thor

import "core:fmt"
import "core:log"
import "core:strings"

import "../lang"
import "../lang/lsp"
import "../plugin"

// The "Language servers" settings category: what every configured server is,
// what state it is in, and the actions that get it working. It replaces the
// seven bundled "*-setup" plugins — the PATH check is native here
// (lsp.executable_find, no process spawn) and an install runs in the console.

// The sidebar entry this file fills. Named so a command can open Settings on it.
LSP_CATEGORY :: "language_servers"

// Row id prefix for every action row here, so one handler tells them apart from
// the plugin, backend and feature rows settings_ui.odin owns.
@(private = "file")
LSP_ACTION_PREFIX :: "lsp_action:"

// What one action does, and to which server. `argument` is a server id for the
// per-server verbs and a file path for Open.
@(private = "file")
Lsp_Action :: enum {
    Restart,
    Add,
    Rescan,
    Install,
    Docs,
    Setup,
    Open,
}

@(private = "file")
LSP_ACTION_NAMES := [Lsp_Action]string{
    .Restart = "restart",
    .Add = "add",
    .Rescan = "rescan",
    .Install = "install",
    .Docs = "docs",
    .Setup = "setup",
    .Open = "open",
}

// Whether a program was found on PATH, kept between populates. The lookup stats
// every PATH directory, and the catalog holds dozens of servers, so it is not
// repeated for a row that only changed its toggle.
Lsp_Probe :: struct {
    exe:       string, // owned
    installed: bool,
}

@(private = "file")
thor_lsp_action_id :: proc(action: Lsp_Action, argument: string) -> string {
    return strings.concatenate({LSP_ACTION_PREFIX, LSP_ACTION_NAMES[action], ":", argument}, context.temp_allocator)
}

// The action and argument a row id names, if it names one.
@(private = "file")
thor_lsp_action_name :: proc(id: string) -> (action: Lsp_Action, argument: string, ok: bool) {
    if !strings.has_prefix(id, LSP_ACTION_PREFIX) {
        return .Restart, "", false
    }
    rest  := id[len(LSP_ACTION_PREFIX):]
    colon := strings.index_byte(rest, ':')
    if colon < 0 {
        return .Restart, "", false
    }
    for name, candidate in LSP_ACTION_NAMES {
        if name == rest[:colon] {
            return candidate, rest[colon + 1:], true
        }
    }
    return .Restart, "", false
}

// A server's own fold group. The feature group beside it keeps the id
// settings_ui.odin already gives it, so a fold the user set survives this.
@(private = "file")
thor_lsp_group :: proc(id: string) -> string {
    return strings.concatenate({"language_servers.", id}, context.temp_allocator)
}

// Opens Settings on this category, for the command and the menu row.
thor_cmd_open_language_servers :: proc(data: rawptr) {
    thor_open_settings_view(cast(^Thor)data, LSP_CATEGORY)
}

// Picks one configured server and restarts it, for the palette. Ids, not
// display names: an id is the key lsp.lua names it by, and the picker is where
// a user who edits that file looks.
thor_cmd_restart_one_language_server :: proc(data: rawptr) {
    thor := cast(^Thor)data
    ids  := lsp.client_server_ids(thor.lsp_client, context.temp_allocator)
    if len(ids) == 0 {
        thor_flash_status(thor, "No language servers are configured", is_error = true)
        return
    }
    thor_palette_pick(thor, "Restart which language server?", ids, thor_lsp_pick_restart, thor)
}

@(private = "file")
thor_lsp_pick_restart :: proc(data: rawptr, choice: string) {
    thor_request_server_restart(cast(^Thor)data, choice)
}

// Builds the whole category. Called from thor_populate_settings_view, so it is
// rebuilt on open, on a scope switch and after every change.
thor_populate_lsp_category :: proc(thor: ^Thor) {
    view := &thor.settings
    thor_settings_begin_category(view, LSP_CATEGORY, "Language servers", "server")

    thor_lsp_populate_problems(thor)

    thor_settings_add_action(view, thor_lsp_action_id(.Restart, ""), "Restart language servers", "Restart")
    thor_settings_add_action(view, thor_lsp_action_id(.Add, ""), "Add a server...", "Add")
    thor_settings_add_action(view, thor_lsp_action_id(.Rescan, ""), "Look for installed servers again", "Scan")

    for id in lsp.client_server_ids(thor.lsp_client, context.temp_allocator) {
        thor_lsp_populate_server(thor, id)
    }
}

// The Problems group, present only when a config file has something wrong with
// it. Expanded, since a problem the user has to see must not start folded.
@(private = "file")
thor_lsp_populate_problems :: proc(thor: ^Thor) {
    problems := lsp.client_diagnostics(thor.lsp_client)
    if len(problems) == 0 {
        return
    }

    view := &thor.settings
    thor_settings_begin_group(view, "language_servers.problems", "Configuration problems", value = fmt.tprintf("%d", len(problems)), tone = .Bad)
    for problem, index in problems {
        label := problem.id != "" ? problem.id : "lsp.lua"
        if problem.file != "" {
            label = fmt.tprintf("%s · %s", problem.file, label)
        }
        thor_settings_add_info(view, fmt.tprintf("lsp_info:problem:%d", index), label, problem.message, .Bad)
    }
    // The shipped file is replaced by a build and an update, so only the user layer opens.
    for path in ([?]string{lsp.USER_CONFIG}) {
        if !thor_lsp_problem_names(problems, path) {
            continue
        }
        thor_settings_add_action(view, thor_lsp_action_id(.Open, path), fmt.tprintf("Open %s", path), "Open")
    }
    thor_settings_end_group(view)
}

@(private = "file")
thor_lsp_problem_names :: proc(problems: []lsp.Config_Problem, path: string) -> bool {
    for problem in problems {
        if problem.file == path {
            return true
        }
    }
    return false
}

// One server: a fold group of what it is, what to do about it, and its features,
// whose row ids settings_ui.odin drives.
@(private = "file")
thor_lsp_populate_server :: proc(thor: ^Thor, id: string) {
    view          := &thor.settings
    status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false)
    if !found {
        return
    }
    probe := thor_lsp_probe(thor, id, status.command)
    status.exe = probe.exe
    status.installed = probe.installed

    on, features          := thor_backend_gate(thor, &thor.config, id)
    summary, summary_tone := thor_lsp_summary(status, on)

    thor_settings_begin_group(view, thor_lsp_group(id), status.name, collapsed = true, value = summary, tone = summary_tone)

    info :: proc(view: ^Settings_State, id, field, label, value: string, tone := Settings_Tone.Normal) {
        // Ids stay distinct per server, so a row always names one thing even
        // though nothing clicks an info row.
        thor_settings_add_info(view, fmt.tprintf("lsp_info:%s:%s", id, field), label, value, tone)
    }

    info(view, id, "state", "Status", lsp.server_state_name(status.state), thor_lsp_state_tone(status.state))
    info(view, id, "command", "Program", strings.join(status.command, " ", context.temp_allocator))
    if status.installed {
        info(view, id, "exe", "Installed at", status.exe)
    } else {
        info(view, id, "exe", "Installed at", "not found on PATH", .Warn)
    }
    if status.root != "" {
        info(view, id, "root", "Project root", status.root)
    }

    claimed := make([dynamic]string, context.temp_allocator)
    append(&claimed, ..status.filenames)
    append(&claimed, ..status.extensions)
    extensions := strings.join(claimed[:], " ", context.temp_allocator)
    if status.shared_with != "" {
        info(view, id, "ext", "File types", fmt.tprintf("%s — also answered by %s", extensions, status.shared_with))
    } else {
        info(view, id, "ext", "File types", extensions)
    }
    if status.last_error != "" {
        info(view, id, "error", "Last error", status.last_error, .Bad)
    }

    thor_settings_add_toggle(view, thor_language_backend_id(id), "Enabled", on)
    thor_settings_add_action(view, thor_lsp_action_id(.Restart, id), "Restart this server", "Restart")
    if !status.installed && status.install_command != "" {
        thor_settings_add_action(view, thor_lsp_action_id(.Install, id), "Install it", "Install")
    }
    if status.setup_command != "" {
        thor_settings_add_action(view, thor_lsp_action_id(.Setup, id), "Set up this project", "Configure")
    }
    if status.docs_url != "" {
        thor_settings_add_action(view, thor_lsp_action_id(.Docs, id), "Documentation", "Open")
    }
    if on {
        info(view, id, "features", "Features", fmt.tprintf("%d of %d on", card(features), len(lang.Request_Kind)))
        for kind in lang.Request_Kind {
            thor_settings_add_toggle(view, thor_language_backend_feature_id(id, kind), LANGUAGE_FEATURE_LABELS[kind], kind in features)
        }
    }
    thor_settings_end_group(view)
}

// The one line a folded group shows. Off and not-installed come before the
// running state: both mean the language has no server whatever the process did.
@(private = "file")
thor_lsp_summary :: proc(status: lsp.Server_Status, enabled: bool) -> (string, Settings_Tone) {
    switch {
    case !enabled:
        return "Off", .Normal
    case !status.installed:
        return "Not installed", .Warn
    }
    return lsp.server_state_name(status.state), thor_lsp_state_tone(status.state)
}

@(private = "file")
thor_lsp_state_tone :: proc(state: lsp.Server_State) -> Settings_Tone {
    #partial switch state {
    case .Ready:
        return .Good
    case .Crashed:
        return .Warn
    case .Failed:
        return .Bad
    }
    return .Normal
}

// The cached PATH lookup for one server, refreshed when the command changed.
@(private = "file")
thor_lsp_probe :: proc(thor: ^Thor, id: string, command: []string) -> Lsp_Probe {
    if probe, cached := thor.lsp_probes[id]; cached {
        return probe
    }
    probe: Lsp_Probe
    if len(command) > 0 {
        probe.exe, probe.installed = lsp.executable_find(command[0], thor.workspace_dir)
    }
    thor.lsp_probes[strings.clone(id)] = probe
    return probe
}

// Drops the PATH lookups, so the next populate finds a server installed since.
thor_lsp_clear_probes :: proc(thor: ^Thor) {
    for id, probe in thor.lsp_probes {
        delete(probe.exe)
        delete(id)
    }
    clear(&thor.lsp_probes)
}

thor_lsp_probes_destroy :: proc(thor: ^Thor) {
    thor_lsp_clear_probes(thor)
    delete(thor.lsp_probes)
    thor.lsp_probes = nil
}

// An action row was pressed. Every verb here either changes nothing or defers
// its work: a reload destroys the widget tree this call stands on.
thor_on_setting_action :: proc(data: rawptr, id: string) {
    thor := cast(^Thor)data
    switch id {
    case THEME_EDITOR_SETTING:
        thor_open_theme_editor(thor)
        return
    case EXT_CHECK_NOW_ROW:
        thor_check_ext_updates(thor, manual = true)
        return
    }
    action, argument, ok := thor_lsp_action_name(id)
    if !ok {
        return
    }
    switch action {
    case .Restart:
        // The category-level row names no server and restarts them all.
        if argument == "" {
            thor_cmd_restart_language_servers(thor)
        } else {
            thor_request_server_restart(thor, argument)
        }
    case .Add:
        thor_lsp_prompt_new_server(thor)
    case .Rescan:
        thor_lsp_clear_probes(thor)
        thor_populate_settings_view(thor)
        thor_flash_status(thor, "Looked for installed language servers again")
    case .Install:
        thor_lsp_install(thor, argument)
    case .Docs:
        thor_lsp_open_docs(thor, argument)
    case .Setup:
        thor_lsp_run_setup(thor, argument)
    case .Open:
        thor_open_file(thor, argument)
    }
}

// Asks first, then runs the install in the console: an installer runs well past
// any budget a callback may hold the frame for, and its output is what the user
// needs to see when it goes wrong.
@(private = "file")
thor_lsp_install :: proc(thor: ^Thor, id: string) {
    status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false)
    if !found || status.install_command == "" {
        return
    }
    delete(thor.lsp_install_command)
    thor.lsp_install_command = strings.clone(status.install_command)
    delete(thor.lsp_install_prompt)
    thor.lsp_install_prompt = strings.clone(fmt.tprintf("Install %s with: %s", status.name, status.install_command))
    thor_palette_confirm(thor, thor.lsp_install_prompt, thor_lsp_confirm_install, thor)
}

@(private = "file")
thor_lsp_confirm_install :: proc(data: rawptr) {
    thor    := cast(^Thor)data
    command := thor.lsp_install_command
    if command == "" {
        return
    }
    console := thor_active_console(thor)
    if console == nil {
        thor_flash_status(thor, "Open a terminal first", is_error = true)
        return
    }
    if !signal_get(&thor.console_visible) {
        signal_set(&thor.console_visible, true)
    }
    if !thor_console_run_command(console, command) {
        thor_flash_status(thor, "The terminal has no shell running", is_error = true)
        return
    }
    // The PATH lookup is stale the moment the install finishes, and nothing here
    // is told when that is.
    thor_lsp_clear_probes(thor)
}

@(private = "file")
thor_lsp_open_docs :: proc(thor: ^Thor, id: string) {
    status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false)
    if !found || status.docs_url == "" {
        return
    }
    // The URL comes from lsp.lua, which a workspace can supply.
    if !thor_link_scheme_allowed(status.docs_url) {
        log.warnf("Not opening the docs_url of %q: %q is not a web address", id, status.docs_url)
        thor_flash_status(thor, "The documentation link is not a web address", is_error = true)
        return
    }
    if !thor_open_in_browser(status.docs_url) {
        thor_flash_status(thor, "Could not open the documentation", is_error = true)
    }
}

// Runs the plugin command an entry names as its project setup — clangd's
// compile_commands.json helper is the one that ships.
@(private = "file")
thor_lsp_run_setup :: proc(thor: ^Thor, id: string) {
    status, found := lsp.client_server_status(thor.lsp_client, id, context.temp_allocator, probe = false)
    if !found || status.setup_command == "" {
        return
    }
    if !plugin.manager_run_command(&thor.plugins, status.setup_command) {
        // The plugin that answers it may be waiting for its permissions, which
        // Settings' own Plugins section is where the user grants.
        thor_flash_status(thor, fmt.tprintf("No plugin answers %q — check Settings > Plugins", status.setup_command), is_error = true)
    }
}
