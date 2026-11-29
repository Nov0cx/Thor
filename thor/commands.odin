package thor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

import "../atomicfile"
import "../editview"
import "../font"
import "../lang/lsp"
import "../lockfree"
import "../luaconf"
import "../platform"
import "../prof"
import "../setting"
import "../shell"
import "../textedit"
import "../theme"
import ui "../vendor/loom/loom"
// A global app chord: its keybinds.lua name, the live binding and the built-in default.
App_Key :: struct {
    name:    string,
    key:     ^setting.Keybind,
    default: setting.Keybind,
}

// The global app chords of thor_global_key. The slice is in the temp allocator.
thor_app_keys :: proc(thor: ^Thor) -> []App_Key {
    keys := [?]App_Key{
        {"command_palette", &thor.command_palette_key, {key = .Period, mods = {.Ctrl}}},
        {"quick_open", &thor.quick_open_key, {key = .Tab, mods = {.Ctrl}}},
        {"toggle_fullscreen", &thor.fullscreen_key, {key = .F12}},
        {"toggle_console", &thor.console_toggle_key, {key = .T, mods = {.Ctrl}}},
        {"find", &thor.find_key, {key = .F, mods = {.Ctrl}}},
        {"replace", &thor.replace_key, {key = .R, mods = {.Ctrl}}},
        {"focus_editor", &thor.focus_editor_key, {key = .E, mods = {.Ctrl, .Shift}}},
        {"focus_explorer", &thor.focus_explorer_key, {key = .B, mods = {.Ctrl, .Shift}}},
        {"focus_terminal", &thor.focus_terminal_key, {key = .T, mods = {.Ctrl, .Shift}}},
        {"trim_trailing_whitespace", &thor.trim_whitespace_key, {key = .W, mods = {.Ctrl, .Shift}}},
        {"format_document", &thor.format_key, {key = .L, mods = {.Ctrl, .Alt}}},
        {"format_selection", &thor.format_selection_key, {key = .L, mods = {.Ctrl, .Alt, .Shift}}},
        {"align_at_char", &thor.align_char_key, {key = .A, mods = {.Ctrl, .Shift}}},
        {"goto_line", &thor.goto_line_key, {key = .G, mods = {.Ctrl}}},
        {"goto_definition", &thor.goto_def_key, {key = .Enter, mods = {.Alt}}},
        {"goto_type_definition", &thor.goto_type_def_key, {key = .Enter, mods = {.Alt, .Shift}}},
        {"peek_definition", &thor.peek_def_key, {key = .F12, mods = {.Alt}}},
        {"goto_symbol", &thor.goto_symbol_key, {key = .O, mods = {.Ctrl, .Shift}}},
        {"goto_workspace_symbol", &thor.goto_workspace_symbol_key, {key = .Q, mods = {.Ctrl}}},
        {"find_references", &thor.find_references_key, {key = .F10}},
        {"signature_help", &thor.signature_help_key, {key = .Space, mods = {.Ctrl, .Shift}}},
        {"package_doc", &thor.package_doc_key, {key = .F3}},
        {"code_actions", &thor.code_actions_key, {key = .U, mods = {.Ctrl, .Shift}}},
        // Ctrl+Alt+Left/Right, not the browsers' plain Alt+Left/Right: those two are
        // already line_start / line_end.
        {"jump_back", &thor.jump_back_key, {key = .Left, mods = {.Ctrl, .Alt}}},
        {"jump_forward", &thor.jump_forward_key, {key = .Right, mods = {.Ctrl, .Alt}}},
        {"last_file", &thor.last_file_key, {key = .E, mods = {.Ctrl}}},
        {"toggle_split", &thor.split_key, {}},
        {"focus_pane_1", &thor.focus_pane_keys[0], {key = .Num_1, mods = {.Ctrl}}},
        {"focus_pane_2", &thor.focus_pane_keys[1], {key = .Num_2, mods = {.Ctrl}}},
        {"focus_pane_3", &thor.focus_pane_keys[2], {key = .Num_3, mods = {.Ctrl}}},
        {"focus_pane_4", &thor.focus_pane_keys[3], {key = .Num_4, mods = {.Ctrl}}},
        {"focus_pane_5", &thor.focus_pane_keys[4], {key = .Num_5, mods = {.Ctrl}}},
        {"focus_pane_6", &thor.focus_pane_keys[5], {key = .Num_6, mods = {.Ctrl}}},
        {"file_to_pane_1", &thor.file_to_pane_keys[0], {key = .Num_1, mods = {.Ctrl, .Shift}}},
        {"file_to_pane_2", &thor.file_to_pane_keys[1], {key = .Num_2, mods = {.Ctrl, .Shift}}},
        {"file_to_pane_3", &thor.file_to_pane_keys[2], {key = .Num_3, mods = {.Ctrl, .Shift}}},
        {"file_to_pane_4", &thor.file_to_pane_keys[3], {key = .Num_4, mods = {.Ctrl, .Shift}}},
        {"file_to_pane_5", &thor.file_to_pane_keys[4], {key = .Num_5, mods = {.Ctrl, .Shift}}},
        {"file_to_pane_6", &thor.file_to_pane_keys[5], {key = .Num_6, mods = {.Ctrl, .Shift}}},
        {"focus_next_pane", &thor.focus_next_pane_key, {key = .F6}},
        {"focus_previous_pane", &thor.focus_previous_pane_key, {key = .F6, mods = {.Shift}}},
        {"next_layout", &thor.next_layout_key, {key = .F1, mods = {.Ctrl}}},
        {"close_tab", &thor.close_tab_key, {key = .W, mods = {.Ctrl}}},
        {"next_tab", &thor.next_tab_key, {key = .Page_Down, mods = {.Ctrl}}},
        {"previous_tab", &thor.previous_tab_key, {key = .Page_Up, mods = {.Ctrl}}},
        {"toggle_explorer", &thor.toggle_explorer_key, {key = .B, mods = {.Ctrl}}},
    }
    out  := make([]App_Key, len(keys), context.temp_allocator)
    copy(out, keys[:])
    return out
}

// Applies the configurable settings to the live widgets. Called at startup and
// on reload, so both paths stay in sync.
thor_apply_settings :: proc(thor: ^Thor) {
    prof.proc_scope()
    // The editing keys: the built-in chord unless a keybinds.lua names one. An
    // empty chord in a file takes the key away.
    setting.keybind_warn_lead_conflicts(&thor.config)
    editview.keymap_reset()
    for action in editview.Action {
        if kb, ok := setting.keybind(&thor.config, editview.action_name(action)); ok && action != .None {
            editview.keymap_bind(action, {kb.key, kb.mods}, {kb.lead.key, kb.lead.mods})
        }
    }
    // The app keys: the built-in chord unless a keybinds.lua names one.
    app_keys := thor_app_keys(thor)
    for entry in app_keys {
        kb, ok := setting.keybind(&thor.config, entry.name)
        entry.key^ = ok ? kb : entry.default
    }

    // Resolve each bindable app command's chord from config; an absent or empty
    // entry leaves it unbound (KEY_NULL), so it stays key-less until the user sets one.
    for &bind in thor.app_binds {
        if kb, ok := setting.keybind(&thor.config, bind.action); ok {
            bind.key = kb
        } else {
            bind.key = setting.Keybind{}
        }
    }

    for &editor in thor.editors {
        editview.editor_set_font_size(&editor, cast(i32)setting.font_size(&thor.config))
        editor.indent_guides = setting.indent_guides(&thor.config)
        editor.relative_lines = setting.relative_line_numbers(&thor.config)
    }
    thor_terminals_apply_font(thor)
    textedit.set_default_tab_width(setting.tab_width(&thor.config))
    textedit.set_default_hard_tabs(!setting.insert_spaces(&thor.config))
    for file in thor.open_files {
        thor_apply_indent(thor, file)
        thor_apply_lexical(thor, file)
    }
    font.set_tab_width(setting.tab_width(&thor.config))
    font.set_ligatures(setting.ligatures(&thor.config))
    ui.set_tooltips_enabled(setting.tooltips(&thor.config))
    ui.set_reduce_motion(setting.reduce_motion(&thor.config))
    thor_apply_right_alt(thor)
    // After the chords above are resolved: each tooltip carries the one its
    // control is bound to.
    thor_apply_language_settings(thor)
    thor_palette_refresh_shortcuts(thor)
}

// Reloads the config from disk and re-applies it live: keybinds, sizes, the
// workspace tasks, and — when their setting changed — the active theme and text
// font. Also rebaselines
// the auto-reload watcher and refreshes the Settings modal if it is open. Shared
// by the reload command, the Settings modal, and the file-change poll loop.
thor_reload_settings :: proc(thor: ^Thor) {
    old_theme          := strings.clone(thor.config.general.theme, context.temp_allocator)
    old_font           := strings.clone(thor.config.general.font, context.temp_allocator)
    old_icon_pack      := strings.clone(thor.config.general.icon_pack, context.temp_allocator)
    old_file_icon_pack := strings.clone(thor.config.general.file_icon_pack, context.temp_allocator)

    setting.destroy(&thor.config)
    thor_load_config(thor, thor.workspace_dir)

    // A hand edit of the theme file reloads it too, unless the theme window holds
    // unsaved changes.
    theme_edited := thor_theme_file_sig(thor_theme_configured_name(thor)) != thor.theme_file_sig
    if thor.config.general.theme != old_theme || (theme_edited && !(thor.theme_editor_open && thor_theme_dirty(thor))) {
        thor_load_active_theme(thor)
        thor_apply_theme(thor)
        if thor.theme_editor_open {
            thor_theme_editor_rebaseline(thor)
        }
    }
    if thor.config.general.font != old_font && thor.config.general.font != "" {
        if !thor_set_font(thor.config.general.font) {
            log.warnf("Configured font %q is not available; using the default", thor.config.general.font)
        }
    }
    if thor.config.general.icon_pack != old_icon_pack && thor.config.general.icon_pack != "" {
        if !font.icon_set_active_pack(PRIMARY_ICON_PACK_GROUP, thor.config.general.icon_pack) {
            log.warnf("Configured icon pack %q is not available; using the default", thor.config.general.icon_pack)
        }
    }
    if thor.config.general.file_icon_pack != old_file_icon_pack && thor.config.general.file_icon_pack != "" {
        if !font.icon_set_active_pack(FILE_ICON_PACK_GROUP, thor.config.general.file_icon_pack) {
            log.warnf("Configured file icon pack %q is not available; using the default", thor.config.general.file_icon_pack)
        }
    }

    thor_apply_settings(thor)
    // file_languages may have moved a file to another language.
    for file in thor.open_files {
        file.highlighted = false
        file.folds_ready = false
    }
    thor.file_targets_pending = true
    thor_load_tasks(thor)
    // The tips and the chords they name both came from the config just replaced.
    thor_refresh_tip_cards(thor)
    thor_settings_mark_clean(thor)
    thor_report_ignored_keys(thor)
    if thor_settings_is_open(thor) {
        thor_populate_settings_view(thor)
    }
}

// Directory holding a workspace's config, i.e. <workspace>/.thor.
thor_workspace_config_dir :: proc(workspace_dir: string, allocator := context.temp_allocator) -> string {
    return strings.concatenate({workspace_dir, "/.thor"}, allocator)
}

// What a settings write that did not land reports. The install directory can be
// read-only, and a change that only shows on screen is a change the next start
// loses without a word.
SETTINGS_SAVE_FAILED :: "Could not save settings. Check the file for errors"

// Reports a settings write that did not land. A key the file sets in code
// cannot be patched, so that file opens for hand editing.
thor_settings_save_failed :: proc(thor: ^Thor, path: string, err: luaconf.Patch_Error) {
    #partial switch err {
    case .Computed:
        thor_flash_status(thor, "This setting is set by code in the file. Edit it by hand", is_error = true)
        thor_open_file(thor, path)
    case .Invalid:
        thor_flash_status(thor, "The settings file has an error. Fix it, then try again", is_error = true)
        thor_open_file(thor, path)
    case:
        thor_flash_status(thor, SETTINGS_SAVE_FAILED, is_error = true)
    }
}

// The settings.lua a GUI change of `key` writes to. In the Settings modal the
// scope tab decides: General is user/, This folder the local file and Project
// .thor/. Elsewhere a project key goes to .thor/ when the folder has one, and
// every other key to user/. Never settings/, which a build and an update replace.
thor_active_settings_path :: proc(thor: ^Thor, key: string) -> string {
    if thor_settings_is_open(thor) {
        switch thor_settings_scope(&thor.settings) {
        case .General:
        case .Folder:
            return thor_local_settings_path(thor.workspace_dir)
        case .Project:
            return thor_workspace_config_path(thor, setting.SETTINGS_FILE)
        }
    } else if thor.workspace_initialized && setting.is_workspace_key(key) {
        return thor_workspace_config_path(thor, setting.SETTINGS_FILE)
    }
    return setting.USER_SETTINGS
}

// Keybinds are personal: a rebind always goes to user/.
thor_active_keybinds_path :: proc(thor: ^Thor) -> string {
    return strings.concatenate({setting.USER_DIR, "/", setting.KEYBINDS_FILE}, context.temp_allocator)
}

// The lsp.lua a GUI change writes to: .thor/ on the Project tab or, outside the
// modal, when the folder has one; else user/.
thor_active_lsp_path :: proc(thor: ^Thor) -> string {
    workspace := thor.workspace_initialized
    if thor_settings_is_open(thor) {
        workspace = thor_settings_scope(&thor.settings) == .Project
    }
    if workspace {
        return thor_workspace_config_path(thor, lsp.WORKSPACE_CONFIG)
    }
    return strings.concatenate({setting.USER_DIR, "/", lsp.WORKSPACE_CONFIG}, context.temp_allocator)
}

@(private = "file")
thor_workspace_config_path :: proc(thor: ^Thor, name: string) -> string {
    return strings.concatenate({thor_workspace_config_dir(thor.workspace_dir), "/", name}, context.temp_allocator)
}

// The personal settings of one folder: user/workspaces/<path-key>.lua.
thor_local_settings_path :: proc(workspace_dir: string, allocator := context.temp_allocator) -> string {
    return strings.concatenate({setting.USER_DIR, "/workspaces/", thor_path_key(workspace_dir), ".lua"}, allocator)
}

// Loads the shipped settings/ defaults, overlays the user/ layer the GUI writes,
// the project keys of the workspace's .thor/ when initialized (recorded in
// workspace_initialized), then the local file of the folder. Shared by startup and reload.
thor_load_config :: proc(thor: ^Thor, workspace_dir: string) {
    prof.proc_scope()
    thor.config = setting.load(setting.GLOBAL_DIR)
    setting.load_overlay(&thor.config, setting.USER_DIR, .User)
    cfg_dir := thor_workspace_config_dir(workspace_dir)
    thor.workspace_initialized = os.is_dir(cfg_dir)
    if thor.workspace_initialized {
        setting.load_overlay(&thor.config, cfg_dir, .Workspace)
    }
    if workspace_dir != "" {
        setting.load_local(&thor.config, thor_local_settings_path(workspace_dir))
    }
}

// Reports the personal keys a .thor/settings.lua set and which were not applied.
// Reports a set once, so a reload with the same file stays quiet.
thor_report_ignored_keys :: proc(thor: ^Thor) {
    names := strings.join(thor.config.ignored_keys[:], ", ", context.temp_allocator)
    if names == thor.ignored_keys_reported {
        return
    }
    delete(thor.ignored_keys_reported)
    thor.ignored_keys_reported = strings.clone(names)
    if names == "" {
        return
    }
    log.warnf(".thor/settings.lua sets personal settings, which are not applied: %s", names)
    thor_flash_status(thor, fmt.tprintf(".thor/settings.lua sets %s. Personal settings come from your own settings only", names))
}

// Starter contents for a new .thor/settings.lua: the current defaults, so the
// file is a ready-to-edit template.
@(private = "file")
WORKSPACE_SETTINGS_TEMPLATE :: "-- Project settings, shared with everyone who opens this folder.\n-- Theme, font and other personal settings are not read here.\nreturn {\n    tab_width = 4,\n    insert_spaces = true,\n    format_on_save = false,\n}\n"

// Promotes the current folder to a workspace: creates <workspace>/.thor/ with a
// starter settings.lua and reloads so the overlay applies immediately.
thor_cmd_init_workspace :: proc(data: rawptr) {
    thor    := cast(^Thor)data
    cfg_dir := thor_workspace_config_dir(thor.workspace_dir)
    if !os.is_dir(cfg_dir) {
        if err := os.make_directory(cfg_dir); err != nil {
            log.errorf("Could not create workspace dir %q: %v", cfg_dir, err)
            return
        }
    }
    settings_path := strings.concatenate({cfg_dir, "/", setting.SETTINGS_FILE}, context.temp_allocator)
    if !os.exists(settings_path) {
        if err := os.write_entire_file(settings_path, transmute([]u8)string(WORKSPACE_SETTINGS_TEMPLATE)); err != nil {
            log.errorf("Could not write %q: %v", settings_path, err)
        }
    }
    thor_reload_settings(thor)
}

thor_toggle_command_palette :: proc(thor: ^Thor) {
    if thor_palette_is_open(thor) {
        thor_palette_close(thor)
    } else {
        thor_palette_open(thor)
    }
}

// Quick-open: jumps straight into the palette's file search.
thor_quick_open :: proc(thor: ^Thor) {
    thor_palette_open_files(thor)
}

// Chord label for a keybind action; "" when unbound (no shortcut shown). Also
// the dim second line of a control's tooltip, which the view declares.
thor_action_shortcut :: proc(thor: ^Thor, action: string) -> string {
    if kb, ok := setting.keybind(&thor.config, action); ok {
        return setting.keybind_to_string(kb, context.temp_allocator)
    }
    return ""
}

// The name a keybind action shows in the UI: its palette title, else the id in
// sentence case ("add_cursor_above" -> "Add cursor above"). Temp-allocated.
thor_action_title :: proc(thor: ^Thor, action: string) -> string {
    for cmd in thor.palette.commands {
        if cmd.action == action {
            return cmd.title
        }
    }
    for cmd in thor.plugin_commands {
        if cmd.action == action {
            return cmd.title
        }
    }
    words, _ := strings.replace_all(action, "_", " ", context.temp_allocator)
    if words == "" {
        return words
    }
    head := strings.to_upper(words[:1], context.temp_allocator)
    return strings.concatenate({head, words[1:]}, context.temp_allocator)
}

// A palette command that is also globally keybindable by its config action
// name. Only commands with no editor-local key belong here (see app_binds).
App_Bind :: struct {
    action: string, // config key; borrowed static literal
    key:    setting.Keybind,
    run:    proc(data: rawptr),
    data:   rawptr,
}

// Registers a palette command that can also be bound to a key. `action` is the
// keybinds.lua name; most ship empty, so they stay unbound until the user sets
// a chord.
@(private = "file")
thor_add_bindable_command :: proc(thor: ^Thor, title, action: string, run: proc(data: rawptr), data: rawptr) {
    thor_palette_add(thor, title, run, data, action = action)
    append(&thor.app_binds, App_Bind{action = action, run = run, data = data})
}

// Runs the app command bound to this chord, if any. Called from thor_global_key
// after the built-in binds, so a user-set chord invokes an otherwise key-less
// command. Unbound entries (KEY_NULL) never match a real press. A `prefix`
// limits the match to the actions it starts.
thor_dispatch_app_bind :: proc(thor: ^Thor, event: ui.Key_Event, prefix := "") -> bool {
    for bind in thor.app_binds {
        if bind.key.key != .None && strings.has_prefix(bind.action, prefix) && setting.keybind_matches(bind.key, event.key, event.mods, thor.chord_lead) {
            thor_note_action(thor, bind.action)
            if bind.run != nil {
                bind.run(bind.data)
            }
            return true
        }
    }
    return false
}

// Registers every palette command. Titles use a "Category: Action" convention
// so fuzzy search on the category works too.
thor_register_commands :: proc(thor: ^Thor) {
    thor_palette_add(thor, "View: Toggle explorer", thor_cmd_toggle_explorer, thor, action = "toggle_explorer")
    thor_palette_add(thor, "View: Toggle terminal", thor_cmd_toggle_console, thor, action = "toggle_console")
    thor_palette_add(thor, "View: Zoom in", thor_cmd_zoom_in, thor, action = "zoom_in")
    thor_palette_add(thor, "View: Zoom out", thor_cmd_zoom_out, thor, action = "zoom_out")
    thor_add_bindable_command(thor, "View: Reset zoom", "reset_zoom", thor_cmd_zoom_reset, thor)
    thor_add_bindable_command(thor, "View: Toggle maximize", "toggle_maximize", thor_cmd_toggle_maximize, thor)
    thor_palette_add(thor, "View: Toggle fullscreen", thor_cmd_toggle_fullscreen, thor, action = "toggle_fullscreen")
    thor_add_bindable_command(thor, "View: Toggle word wrap", "toggle_word_wrap", thor_cmd_toggle_wrap, thor)
    thor_add_bindable_command(thor, "View: Toggle whitespace", "toggle_whitespace", thor_cmd_toggle_whitespace, thor)
    thor_palette_add(thor, "View: Toggle split editor", thor_cmd_toggle_split, thor, action = "toggle_split")
    thor_add_bindable_command(thor, "View: Pane layout...", "pick_layout", thor_cmd_pick_layout, thor)
    thor_add_bindable_command(thor, "View: Change language of file...", "change_language", thor_cmd_change_language, thor)
    thor_palette_add(thor, "View: Next pane layout", thor_cmd_next_layout, thor, action = "next_layout")
    thor_palette_add(thor, "View: Focus next pane", thor_cmd_focus_next_pane, thor, action = "focus_next_pane")
    thor_palette_add(thor, "View: Focus previous pane", thor_cmd_focus_previous_pane, thor, action = "focus_previous_pane")
    thor_add_bindable_command(thor, "View: Open active file to the side", "open_to_side", thor_cmd_open_to_side, thor)
    thor_add_bindable_command(thor, "View: Show active file in pane...", "pick_pane", thor_cmd_pick_pane, thor)
    thor_add_bindable_command(thor, "View: Toggle Markdown preview", "toggle_markdown_preview", thor_cmd_toggle_markdown_preview, thor)
    thor_add_bindable_command(thor, "View: Toggle LaTeX PDF preview", "toggle_latex_preview", thor_cmd_toggle_latex_preview, thor)
    thor_add_bindable_command(thor, "LaTeX: Build", "latex_build", thor_cmd_latex_build, thor)
    thor_add_bindable_command(thor, "LaTeX: Go to PDF position", "latex_forward_search", thor_cmd_latex_forward_search, thor)
    thor_palette_add(thor, "View: Recenter", thor_cmd_recenter, thor, action = "recenter")

    thor_add_bindable_command(thor, "Terminal: New terminal", "new_terminal", thor_cmd_new_terminal, thor)
    thor_add_bindable_command(thor, "Terminal: Close terminal", "close_terminal", thor_cmd_close_terminal, thor)
    thor_add_bindable_command(thor, "Terminal: Next terminal", "next_terminal", thor_cmd_next_terminal, thor)
    thor_add_bindable_command(thor, "Terminal: Restart shell", "restart_shell", thor_cmd_restart_shell, thor)
    thor_add_bindable_command(thor, "Terminal: Select shell", "select_shell", thor_cmd_select_shell, thor)

    thor_add_bindable_command(thor, "File: Open file", "open_file", thor_cmd_open_file, thor)
    thor_add_bindable_command(thor, "File: Open folder", "open_folder", thor_cmd_open_folder, thor)
    thor_add_bindable_command(thor, "File: Open folder in new window", "open_folder_new_window", thor_cmd_open_folder_new_window, thor)
    thor_add_bindable_command(thor, "File: New file", "new_file", thor_cmd_new_file, thor)
    thor_add_bindable_command(thor, "File: New folder", "new_folder", thor_cmd_new_folder, thor)
    thor_palette_add(thor, "File: Save", thor_cmd_save, thor, action = "save")
    thor_add_bindable_command(thor, "File: Save all", "save_all", thor_cmd_save_all, thor)
    thor_add_bindable_command(thor, "File: Rename file", "rename_file", thor_cmd_rename_file, thor)
    thor_add_bindable_command(thor, "File: Reload from disk", "reload_from_disk", thor_cmd_reload_from_disk, thor)
    thor_palette_add(thor, "File: Close tab", thor_cmd_close_tab, thor, action = "close_tab")
    thor_add_bindable_command(thor, "File: Close all tabs", "close_all_tabs", thor_cmd_close_all, thor)
    thor_add_bindable_command(thor, "File: Close workspace", "close_workspace", thor_cmd_close_workspace, thor)
    thor_palette_add(thor, "File: Next tab", thor_cmd_next_tab, thor, action = "next_tab")
    thor_palette_add(thor, "File: Previous tab", thor_cmd_prev_tab, thor, action = "previous_tab")
    thor_palette_add(thor, "File: Switch to last file", thor_cmd_last_file, thor, action = "last_file")
    thor_add_bindable_command(thor, "File: Use LF line endings", "line_endings_lf", thor_cmd_line_endings_lf, thor)
    thor_add_bindable_command(thor, "File: Use CRLF line endings", "line_endings_crlf", thor_cmd_line_endings_crlf, thor)
    thor_add_bindable_command(thor, "File: Show indentation", "show_indentation", thor_cmd_show_indentation, thor)
    thor_add_bindable_command(thor, "File: Copy path", "copy_path", thor_cmd_copy_path, thor)
    thor_add_bindable_command(thor, "File: Reveal in File Explorer", "reveal_in_explorer", thor_cmd_reveal, thor)

    // These switch the palette into another input mode instead of closing it.
    thor_palette_add(thor, "Go to file", thor_palette_goto_file_command, thor, action = "quick_open")
    thor_palette_add(thor, "Go to line", thor_palette_goto_line_command, thor, action = "goto_line")

    thor_palette_add(thor, "Find", thor_cmd_find, thor, action = "find")
    thor_add_bindable_command(thor, "Find in files", "find_in_files", thor_cmd_find_in_files, thor)
    thor_palette_add(thor, "Replace", thor_cmd_replace, thor, action = "replace")

    // Undo/redo have editor-local keys, so plain palette entries rather than
    // thor_add_bindable_command.
    thor_palette_add(thor, "Edit: Undo", thor_cmd_undo, thor, action = "undo")
    thor_palette_add(thor, "Edit: Redo", thor_cmd_redo, thor, action = "redo")
    thor_palette_add(thor, "Edit: Undo earlier", thor_cmd_undo_earlier, thor, action = "undo_earlier")
    thor_palette_add(thor, "Edit: Undo later", thor_cmd_undo_later, thor, action = "undo_later")
    thor_add_bindable_command(thor, "Edit: Undo history", "undo_history", thor_cmd_undo_history, thor)
    thor_palette_add(thor, "Edit: Toggle line comment", thor_cmd_toggle_comment, thor, action = "toggle_line_comment")
    thor_palette_add(thor, "Edit: Toggle block comment", thor_cmd_toggle_block_comment, thor, action = "toggle_block_comment")
    thor_add_bindable_command(thor, "Edit: Clipboard history...", "clipboard_history", thor_cmd_clipboard_history, thor)
    thor_add_bindable_command(thor, "Edit: Clear clipboard history", "clear_clipboard_history", thor_cmd_clear_clipboard_history, thor)
    thor_palette_add(thor, "Edit: Select all", thor_cmd_select_all, thor, action = "select_all")
    thor_palette_add(thor, "Edit: Duplicate line", thor_cmd_duplicate_line, thor, action = "duplicate_line_down")
    thor_palette_add(thor, "Edit: Delete line", thor_cmd_delete_line, thor, action = "delete_line")
    thor_palette_add(thor, "Edit: Delete to line end", thor_cmd_delete_to_line_end, thor, action = "delete_to_line_end")
    thor_palette_add(thor, "Edit: Delete to line start", thor_cmd_delete_to_line_start, thor, action = "delete_to_line_start")
    thor_palette_add(thor, "Edit: Join lines", thor_cmd_join_lines, thor, action = "join_lines")
    thor_palette_add(thor, "Edit: Move line up", thor_cmd_move_line_up, thor, action = "move_line_up")
    thor_palette_add(thor, "Edit: Move line down", thor_cmd_move_line_down, thor, action = "move_line_down")
    thor_palette_add(thor, "Edit: Uppercase", thor_cmd_uppercase, thor, action = "uppercase")
    thor_palette_add(thor, "Edit: Lowercase", thor_cmd_lowercase, thor, action = "lowercase")
    thor_palette_add(thor, "Edit: Capitalize", thor_cmd_capitalize, thor, action = "capitalize")
    thor_palette_add(thor, "Edit: Trim trailing whitespace", thor_cmd_trim_whitespace, thor, action = "trim_trailing_whitespace")
    thor_palette_add(thor, "Edit: Format document", thor_cmd_format_document, thor, action = "format_document")
    thor_palette_add(thor, "Edit: Format selection", thor_cmd_format_selection, thor, action = "format_selection")
    thor_palette_add(thor, "Edit: Align at character", thor_cmd_align_at_char, thor, action = "align_at_char")

    thor_palette_add(thor, "Selection: Add cursor above", thor_cmd_add_cursor_above, thor, action = "add_cursor_above")
    thor_palette_add(thor, "Selection: Add cursor below", thor_cmd_add_cursor_below, thor, action = "add_cursor_below")
    thor_palette_add(thor, "Go to matching bracket", thor_cmd_matching_bracket, thor, action = "matching_bracket")
    thor_palette_add(thor, "Peek definition", thor_cmd_peek_definition, thor, action = "peek_definition")
    thor_palette_add(thor, "Go to type definition", thor_cmd_goto_type_definition, thor, action = "goto_type_definition")
    thor_palette_add(thor, "Go to symbol in file", thor_cmd_goto_symbol, thor, action = "goto_symbol")
    thor_palette_add(thor, "Go to symbol in workspace", thor_cmd_goto_workspace_symbol, thor, action = "goto_workspace_symbol")
    thor_palette_add(thor, "Go back", thor_cmd_jump_back, thor, action = "jump_back")
    thor_palette_add(thor, "Go forward", thor_cmd_jump_forward, thor, action = "jump_forward")
    thor_add_bindable_command(thor, "Show incoming calls", "incoming_calls", thor_cmd_incoming_calls, thor)
    thor_add_bindable_command(thor, "Show outgoing calls", "outgoing_calls", thor_cmd_outgoing_calls, thor)
    thor_add_bindable_command(thor, "Show supertypes", "supertypes", thor_cmd_supertypes, thor)
    thor_add_bindable_command(thor, "Show subtypes", "subtypes", thor_cmd_subtypes, thor)
    thor_add_bindable_command(thor, "Go to implementations", "goto_implementations", thor_cmd_implementations, thor)
    thor_add_bindable_command(thor, "Go to declaration", "goto_declaration", thor_cmd_goto_declaration, thor)
    thor_add_bindable_command(thor, "Selection: Expand", "expand_selection", thor_cmd_expand_selection, thor)
    thor_add_bindable_command(thor, "Selection: Shrink", "shrink_selection", thor_cmd_shrink_selection, thor)
    thor_add_bindable_command(thor, "View: Toggle reference counts", "toggle_code_lens", thor_cmd_toggle_code_lens, thor)
    thor_palette_add(thor, "Find all references", thor_cmd_find_references, thor, action = "find_references")
    thor_palette_add(thor, "Signature help", thor_cmd_signature_help, thor, action = "signature_help")
    thor_palette_add(thor, "Show package documentation", thor_cmd_package_doc, thor, action = "package_doc")
    thor_palette_add(thor, "Rename symbol", thor_cmd_rename_symbol, thor, action = "replace")
    thor_palette_add(thor, "Code actions", thor_cmd_code_actions, thor, action = "code_actions")

    thor_add_bindable_command(thor, "Fold: Toggle fold", "toggle_fold", thor_cmd_toggle_fold, thor)
    thor_add_bindable_command(thor, "Fold: Fold all", "fold_all", thor_cmd_fold_all, thor)
    thor_add_bindable_command(thor, "Fold: Unfold all", "unfold_all", thor_cmd_unfold_all, thor)

    thor_add_bindable_command(thor, "Tasks: Run selected task", "run_selected_task", thor_cmd_run_active_task, thor)
    thor_add_bindable_command(thor, "Tasks: Run task", "run_task", thor_cmd_run_task, thor)
    thor_add_bindable_command(thor, "Tasks: Add task", "add_task", thor_cmd_add_task, thor)
    thor_add_bindable_command(thor, "Tasks: Remove task", "remove_task", thor_cmd_remove_task, thor)
    thor_add_bindable_command(thor, "Tasks: Edit tasks", "edit_tasks", thor_cmd_edit_tasks, thor)

    thor_add_bindable_command(thor, "Help: Tutorial", "tutorial", thor_cmd_tutorial, thor)
    thor_add_bindable_command(thor, "Help: Documentation", "docs", thor_cmd_docs, thor)
    thor_add_bindable_command(thor, "Help: Go to documentation page", "docs_page", thor_cmd_docs_page, thor)
    thor_add_bindable_command(thor, "Help: Open documentation in browser", "docs_browser", thor_cmd_docs_browser, thor)
    thor_add_bindable_command(thor, "Help: What's new", "whats_new", thor_cmd_whats_new, thor)
    thor_add_bindable_command(thor, "Settings: Toggle file manager menu entry", "toggle_shell_menu", thor_cmd_toggle_shell_menu, thor)
    thor_add_bindable_command(thor, "Help: Check for updates", "check_for_updates", thor_cmd_check_for_updates, thor)
    thor_add_bindable_command(thor, "Help: Check for plugin and theme updates", "check_for_plugin_updates", thor_cmd_check_for_plugin_updates, thor)
    thor_add_bindable_command(thor, "Settings: Open settings GUI", "open_settings_gui", thor_cmd_open_settings_gui, thor)
    thor_add_bindable_command(thor, "Language: Language servers", "open_language_servers", thor_cmd_open_language_servers, thor)
    thor_add_bindable_command(thor, "Language: Restart servers", "restart_language_servers", thor_cmd_restart_language_servers, thor)
    thor_add_bindable_command(thor, "Language: Restart one server", "restart_one_language_server", thor_cmd_restart_one_language_server, thor)
    thor_add_bindable_command(thor, "Odin: Select build target...", "select_build_target", thor_cmd_select_build_target, thor)
    thor_add_bindable_command(thor, "View: Problems", "open_problems", thor_cmd_open_problems, thor)
    thor_add_bindable_command(thor, "Git: Open Git UI", "open_git_gui", thor_cmd_open_git_view, thor)
    thor_add_bindable_command(thor, "Git: History", "open_git_history", thor_cmd_open_git_history, thor)
    thor_add_bindable_command(thor, "Git: Branches", "open_git_branches", thor_cmd_open_git_branches, thor)
    thor_add_bindable_command(thor, "Git: Pull LFS files", "git_lfs_pull", thor_cmd_git_lfs_pull, thor)
    thor_add_bindable_command(thor, "Git: Track LFS pattern", "git_lfs_track", thor_cmd_git_lfs_track, thor)
    thor_add_bindable_command(thor, "Settings: Open keybinds file", "open_keybinds", thor_cmd_open_keybinds, thor)
    thor_add_bindable_command(thor, "Settings: Open comments", "open_comments", thor_cmd_open_comments, thor)
    thor_add_bindable_command(thor, "Settings: Open settings file", "open_settings", thor_cmd_open_settings, thor)
    thor_add_bindable_command(thor, "Settings: Add font", "add_font", thor_cmd_add_font, thor)
    thor_add_bindable_command(thor, "Settings: Reload", "reload_settings", thor_cmd_reload_settings, thor)
    thor_add_bindable_command(thor, "Workspace: Initialize", "init_workspace", thor_cmd_init_workspace, thor)
    thor_add_bindable_command(thor, "Preferences: New theme", "new_theme", thor_cmd_new_theme, thor)
    thor_add_bindable_command(thor, "Preferences: Change theme", "change_theme", thor_cmd_change_theme, thor)
    thor_add_bindable_command(thor, "Preferences: Change font", "change_font", thor_cmd_change_font, thor)
    thor_add_bindable_command(thor, "Preferences: Change icon pack", "change_icon_pack", thor_cmd_change_icon_pack, thor)
    thor_add_bindable_command(thor, "Preferences: Change file icon pack", "change_file_icon_pack", thor_cmd_change_file_icon_pack, thor)
    thor_add_bindable_command(thor, "Preferences: Ligatures", "change_ligatures", thor_cmd_change_ligatures, thor)

    thor_add_bindable_command(thor, "Theme: Edit colors", "theme_editor", thor_cmd_theme_editor, thor)
    thor_add_bindable_command(thor, "Theme: Edit another theme", "theme_switch", thor_cmd_theme_switch, thor)
    thor_add_bindable_command(thor, "Theme: Save", "theme_save", thor_cmd_theme_save, thor)
    thor_add_bindable_command(thor, "Theme: Save as", "theme_save_as", thor_cmd_theme_save_as, thor)
    thor_add_bindable_command(thor, "Theme: Duplicate", "theme_duplicate", thor_cmd_theme_duplicate, thor)
    thor_add_bindable_command(thor, "Theme: Revert changes", "theme_revert", thor_cmd_theme_revert, thor)
    thor_add_bindable_command(thor, "Theme: Delete", "theme_delete", thor_cmd_theme_delete, thor)
    thor_add_bindable_command(thor, "Theme: Reset to shipped", "theme_reset", thor_cmd_theme_reset, thor)
    thor_add_bindable_command(thor, "Theme: Open theme file", "theme_open_file", thor_cmd_theme_open_file, thor)
    thor_add_bindable_command(thor, "Theme: Generate from colors", "theme_generate", thor_cmd_theme_generate, thor)
    thor_add_bindable_command(thor, "Theme: Use generated palette", "theme_use_generated", thor_cmd_theme_use_generated, thor)
    thor_add_bindable_command(thor, "Theme: Edit selected color", "theme_edit_color", thor_cmd_theme_edit_color, thor)
    thor_add_bindable_command(thor, "Theme: Reset selected color", "theme_reset_color", thor_cmd_theme_reset_color, thor)
    thor_add_bindable_command(thor, "Theme: Copy selected color", "theme_copy_color", thor_cmd_theme_copy_color, thor)
    thor_add_bindable_command(thor, "Theme: Paste selected color", "theme_paste_color", thor_cmd_theme_paste_color, thor)
}

thor_cmd_toggle_explorer   :: proc(data: rawptr) {
    thor_toggle_explorer(cast(^Thor)data)
}
thor_cmd_toggle_console    :: proc(data: rawptr) {
    thor_toggle_console(cast(^Thor)data)
}
thor_cmd_toggle_maximize   :: proc(data: rawptr) {
    thor_toggle_maximize(cast(^Thor)data)
}
thor_cmd_toggle_fullscreen :: proc(data: rawptr) {
    thor_toggle_fullscreen(cast(^Thor)data)
}
thor_cmd_toggle_wrap       :: proc(data: rawptr) {
    editview.editor_toggle_wrap(thor_active_editor(cast(^Thor)data))
}

// Both panes, so a split does not end up with one pane marking indentation and
// the other not.
thor_cmd_toggle_whitespace :: proc(data: rawptr) {
    thor := cast(^Thor)data
    for &editor in thor.editors {
        editview.editor_toggle_whitespace(&editor)
    }
}
thor_cmd_toggle_split      :: proc(data: rawptr) {
    thor_toggle_split(cast(^Thor)data)
}

// Flips the rendered markdown preview. Only visibly does anything while a
// markdown file is active (thor_workspace_view gates the swap).
thor_cmd_toggle_markdown_preview :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor.markdown_preview = !thor.markdown_preview
}
thor_cmd_find                    :: proc(data: rawptr) {
    thor_open_find(cast(^Thor)data, false)
}
thor_cmd_replace                 :: proc(data: rawptr) {
    thor_open_find(cast(^Thor)data, true)
}
thor_cmd_save                    :: proc(data: rawptr) {
    thor_request_save(data)
}

thor_cmd_line_endings_lf   :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_set_line_ending(thor, thor_active_open_file(thor), .LF)
}
thor_cmd_line_endings_crlf :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_set_line_ending(thor, thor_active_open_file(thor), .CRLF)
}

// Reports the indentation the active file uses, with the count of the lines that
// disagree so a mixed file is visible.
thor_cmd_show_indentation :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }

    info := textedit.detect_indent(&file.state)
    message: string
    switch info.style {
    case .Unknown:
        message = "Indentation: no indented line"
    case .Spaces:
        message = fmt.tprintf("Indentation: spaces (width %d), %d lines", info.width, info.space_lines)
        if info.tab_lines > 0 {
            message = fmt.tprintf("%s, %d with tabs", message, info.tab_lines)
        }
    case .Tabs:
        message = fmt.tprintf("Indentation: tabs, %d lines", info.tab_lines)
        if info.space_lines > 0 {
            message = fmt.tprintf("%s, %d with spaces", message, info.space_lines)
        }
    }
    thor_flash_status(thor, message)
}

// Zoom commands drive both panes so a command-triggered zoom keeps the split in
// sync (ctrl+scroll still zooms only the hovered pane).
thor_cmd_zoom_in  :: proc(data: rawptr) {
    thor := cast(^Thor)data
    for &editor in thor.editors {
        editview.editor_zoom(&editor, 1)
    }
}
thor_cmd_zoom_out :: proc(data: rawptr) {
    thor := cast(^Thor)data
    for &editor in thor.editors {
        editview.editor_zoom(&editor, -1)
    }
}

thor_cmd_zoom_reset :: proc(data: rawptr) {
    thor := cast(^Thor)data
    for &editor in thor.editors {
        editview.editor_set_font_size(&editor, cast(i32)setting.font_size(&thor.config))
    }
}

thor_cmd_close_tab :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_request_close_file(thor, signal_get(&thor.active_file))
}

thor_cmd_close_all :: proc(data: rawptr) {
    thor_request_close_all(cast(^Thor)data)
}

thor_cmd_next_tab :: proc(data: rawptr) {
    thor_cycle_tab(cast(^Thor)data, 1)
}
thor_cmd_prev_tab :: proc(data: rawptr) {
    thor_cycle_tab(cast(^Thor)data, -1)
}

thor_cmd_toggle_comment :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    style := setting.comment_style(&thor.config, file.name)
    if style.line != "" {
        textedit.toggle_comment(&file.state, style.line)
    } else {
        textedit.toggle_block_comment(&file.state, style.block_open, style.block_close)
    }
}

thor_cmd_toggle_block_comment :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    style := setting.comment_style(&thor.config, file.name)
    textedit.toggle_block_comment(&file.state, style.block_open, style.block_close)
}

// Editor commands operate on the active file's buffer; they no-op when no file
// is focused so the palette entries are always safe to invoke.
@(private = "file")
thor_edit_state :: proc(data: rawptr) -> ^textedit.State {
    file := thor_active_open_file(cast(^Thor)data)
    if file == nil || !file.loaded {
        return nil
    }
    return &file.state
}

// Undo takes back a cross-file edit set first, the way ctrl + z does (see
// thor_global_key), then falls back to the focused buffer's own history.
thor_cmd_undo :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if thor_undo_last_edits(thor) {
        return
    }
    if s := thor_edit_state(data); s != nil {
        textedit.undo(s)
        editview.editor_scroll_to_caret(thor_pane_editor(thor, thor.active_pane))
    }
}

thor_cmd_redo :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if thor_redo_last_edits(thor) {
        return
    }
    if s := thor_edit_state(data); s != nil {
        textedit.redo(s)
        editview.editor_scroll_to_caret(thor_pane_editor(thor, thor.active_pane))
    }
}

// Moves the focused buffer to the content made before the current one, across undo branches.
thor_cmd_undo_earlier :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if s := thor_edit_state(data); s != nil && textedit.undo_earlier(s) {
        editview.editor_scroll_to_caret(thor_pane_editor(thor, thor.active_pane))
    }
}

// Moves the focused buffer to the content made after the current one, across undo branches.
thor_cmd_undo_later :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if s := thor_edit_state(data); s != nil && textedit.undo_later(s) {
        editview.editor_scroll_to_caret(thor_pane_editor(thor, thor.active_pane))
    }
}

// True when there is something to take back: a cross-file edit set, or the
// focused buffer's own history.
thor_can_undo :: proc(thor: ^Thor) -> bool {
    if len(thor.edit_undo) > 0 {
        return true
    }
    file := thor_active_open_file(thor)
    return file != nil && file.loaded && textedit.can_undo(&file.state)
}

thor_can_redo :: proc(thor: ^Thor) -> bool {
    if len(thor.edit_redo) > 0 {
        return true
    }
    file := thor_active_open_file(thor)
    return file != nil && file.loaded && textedit.can_redo(&file.state)
}

thor_cmd_select_all            :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.select_all(s)
    }
}
thor_cmd_duplicate_line        :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.duplicate_lines(s, 1)
    }
}
thor_cmd_delete_line           :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.delete_lines(s)
    }
}
thor_cmd_delete_to_line_end    :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.delete_to_line_end(s)
    }
}
thor_cmd_delete_to_line_start  :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.delete_to_line_start(s)
    }
}
thor_cmd_move_line_up          :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.move_lines(s, -1)
    }
}
thor_cmd_move_line_down        :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.move_lines(s, 1)
    }
}
thor_cmd_trim_whitespace       :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.trim_trailing_whitespace(s)
    }
}
thor_cmd_add_cursor_above      :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.add_cursor_vertical(s, -1)
    }
}
thor_cmd_add_cursor_below      :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.add_cursor_vertical(s, 1)
    }
}
thor_cmd_matching_bracket      :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.move_to_matching_bracket(s, false)
    }
}
thor_cmd_goto_symbol           :: proc(data: rawptr) {
    thor_goto_symbol(cast(^Thor)data)
}
thor_cmd_goto_workspace_symbol :: proc(data: rawptr) {
    thor_goto_workspace_symbol(cast(^Thor)data)
}
thor_cmd_jump_back             :: proc(data: rawptr) {
    thor_jump_back(cast(^Thor)data)
}
thor_cmd_jump_forward          :: proc(data: rawptr) {
    thor_jump_forward(cast(^Thor)data)
}
thor_cmd_goto_definition       :: proc(data: rawptr) {
    thor_goto_definition(cast(^Thor)data)
}
thor_cmd_peek_definition       :: proc(data: rawptr) {
    thor_peek_definition(cast(^Thor)data)
}
thor_cmd_goto_declaration      :: proc(data: rawptr) {
    thor_goto_declaration(cast(^Thor)data)
}
thor_cmd_goto_type_definition  :: proc(data: rawptr) {
    thor_goto_type_definition(cast(^Thor)data)
}
thor_cmd_find_references       :: proc(data: rawptr) {
    thor_find_references(cast(^Thor)data)
}
thor_cmd_signature_help        :: proc(data: rawptr) {
    thor_signature_help(cast(^Thor)data)
}
thor_cmd_package_doc           :: proc(data: rawptr) {
    thor_package_doc(cast(^Thor)data)
}
thor_cmd_rename_symbol         :: proc(data: rawptr) {
    _ = thor_rename_symbol(cast(^Thor)data)
}
thor_cmd_code_actions          :: proc(data: rawptr) {
    thor_code_actions(cast(^Thor)data)
}
thor_cmd_join_lines            :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.join_lines(s)
    }
}
thor_cmd_uppercase             :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.transform_case(s, .Upper)
    }
}
thor_cmd_lowercase             :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.transform_case(s, .Lower)
    }
}
thor_cmd_capitalize            :: proc(data: rawptr) {
    if s := thor_edit_state(data); s != nil {
        textedit.transform_case(s, .Title)
    }
}
// Prompts for a character, then aligns the first occurrence of it on each
// selected line into the same column (e.g. line up a block of `=` assignments).
thor_cmd_align_at_char         :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_palette_prompt(thor, "Align on character", thor_prompt_align_at_char, thor)
}

thor_prompt_align_at_char :: proc(data: rawptr, text: string) {
    if text == "" {
        return
    }
    target, _ := utf8.decode_rune_in_string(text)
    if s := thor_edit_state(data); s != nil {
        textedit.align_at_char(s, target)
    }
}

// Folding acts on the focused pane's editor (the one whose fold state the user
// sees), unlike zoom which drives both panes.
thor_cmd_toggle_fold :: proc(data: rawptr) {
    editview.editor_toggle_fold(thor_active_editor(cast(^Thor)data))
}
thor_cmd_fold_all    :: proc(data: rawptr) {
    editview.editor_fold_all(thor_active_editor(cast(^Thor)data))
}
thor_cmd_unfold_all  :: proc(data: rawptr) {
    editview.editor_unfold_all(thor_active_editor(cast(^Thor)data))
}

thor_cmd_recenter  :: proc(data: rawptr) {
    editview.editor_recenter(thor_active_editor(cast(^Thor)data))
}
thor_cmd_last_file :: proc(data: rawptr) {
    thor_flip_last_file(cast(^Thor)data)
}

// Save All: files that don't need formatting save immediately; among files
// that do, only the first dispatches right away — .Format has one consumer
// slot like every other kind, so the rest wait in format_save_queue and are
// formatted and saved one at a time as thor_finish_pending_format_save pops it.
thor_cmd_save_all :: proc(data: rawptr) {
    thor               := cast(^Thor)data
    formatting_started := thor.format_request_id != 0 || thor.format_save_pending
    for file in thor.open_files {
        if !file.loaded || file.closed || file.state.revision == file.saved_revision {
            continue
        }
        if formatting_started {
            append(&thor.format_save_queue, strings.clone(file.path))
            continue
        }
        thor_save_explicit(thor, file)
        formatting_started = thor.format_request_id != 0 || thor.format_save_pending
    }
}

// Re-reads the active file, for a disk change the watcher cannot see (a file
// outside the workspace) or a conflict prompt that was dismissed. Unsaved edits
// still raise that prompt rather than being dropped.
thor_cmd_reload_from_disk :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil {
        return
    }
    file.disk_changed = false
    thor_reload_file(thor, file)
}

thor_cmd_copy_path :: proc(data: rawptr) {
    file := thor_active_open_file(cast(^Thor)data)
    if file == nil {
        return
    }
    platform.clipboard_set(file.path)
}

thor_cmd_reveal :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil {
        return
    }
    if !thor_reveal_path(file.path) {
        thor_flash_status(thor, "Could not open the file explorer", true)
    }
}

thor_cmd_command_palette :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_palette_open(thor)
}

// The user's font manifest, read after assets/fonts/fonts.json at startup.
// assets/fonts is replaced by every build and by every update.
USER_FONTS_PATH :: setting.USER_DIR + "/fonts.json"

@(private = "file")
USER_FONTS_TEMPLATE :: "{\n    \"fonts\": {}\n}\n"

// Settings: Add Font: opens the user's font manifest, created empty when absent.
thor_cmd_add_font :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if !os.exists(USER_FONTS_PATH) {
        if !os.exists(setting.USER_DIR) {
            if err := os.make_directory(setting.USER_DIR); err != nil && !os.exists(setting.USER_DIR) {
                log.errorf("Cannot create directory %q: %v", setting.USER_DIR, err)
                thor_flash_status(thor, "Could not create the font file", is_error = true)
                return
            }
        }
        if err := os.write_entire_file(USER_FONTS_PATH, USER_FONTS_TEMPLATE); err != nil {
            log.errorf("Cannot write %q: %v", USER_FONTS_PATH, err)
            thor_flash_status(thor, "Could not create the font file", is_error = true)
            return
        }
    }
    thor_open_file(thor, USER_FONTS_PATH)
}

// File > New Theme: copies the active palette into user/themes/custom.lua and
// opens it. assets/themes is replaced by every build and by every update, so a
// hand-edited theme only survives in the user layer.
thor_cmd_new_theme :: proc(data: rawptr) {
    thor := cast(^Thor)data
    path := thor_user_theme_path("custom")
    if !os.exists(path) {
        palette := thor.theme
        // A borrowed name on a struct copy: this palette is never theme_destroy'd.
        palette.name = "Custom"
        if !theme.save(palette, path) {
            thor_flash_status(thor, "Could not create theme file", is_error = true)
            return
        }
    }
    thor_open_file(thor, path)
}

// Opens a config file for hand editing. An absent file opens as an empty table
// rather than not at all — the user layer starts empty.
@(private = "file")
thor_open_config_file :: proc(thor: ^Thor, path: string) {
    if !os.exists(path) {
        if !setting.persist_object(path) {
            thor_flash_status(thor, "Could not create the config file", is_error = true)
            return
        }
    }
    thor_open_file(thor, path)
}

thor_cmd_open_keybinds   :: proc(data: rawptr) {
    thor := cast(^Thor)data
    thor_open_config_file(thor, thor_active_keybinds_path(thor))
}
thor_cmd_open_comments   :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if thor.workspace_initialized {
        thor_open_config_file(thor, thor_workspace_config_path(thor, setting.COMMENTS_FILE))
    } else {
        thor_open_config_file(thor, strings.concatenate({setting.USER_DIR, "/", setting.COMMENTS_FILE}, context.temp_allocator))
    }
}
thor_cmd_open_settings   :: proc(data: rawptr) {
    thor_open_config_file(cast(^Thor)data, setting.USER_SETTINGS)
}
thor_cmd_reload_settings :: proc(data: rawptr) {
    thor_reload_settings(cast(^Thor)data)
}

// The cached index once it has been warmed (thor_refresh_file_index); a
// synchronous walk before then, so the palette is never empty just because
// the async warm has not landed yet — the handful of frames after a folder
// opens, or the same window right after startup.
thor_palette_list_files :: proc(data: rawptr) -> []string {
    thor := cast(^Thor)data
    if thor.file_index_ready {
        return thor.file_index[:]
    }
    files := thor_list_workspace_files(thor.workspace_dir, context.temp_allocator)
    return files[:]
}

// The files of the workspace, as absolute paths with the OS separator. A git work
// tree gives its tracked and untracked files, so what .gitignore names is left
// out; any other folder is walked.
@(private)
thor_list_workspace_files :: proc(root: string, allocator: runtime.Allocator, limit := COLLECT_FILE_MAX) -> [dynamic]string {
    output, status, ran := shell.run_status("git ls-files -z --cached --others --exclude-standard", root)
    defer delete(output)
    if !ran || status != 0 || len(output) == 0 {
        return thor_walk_workspace_files(root, allocator, limit)
    }
    files := make([dynamic]string, allocator)
    rest  := output
    for len(rest) > 0 && len(files) < limit {
        end := strings.index_byte(rest, 0)
        rel := end < 0 ? rest : rest[:end]
        rest = end < 0 ? "" : rest[end + 1:]
        if rel == "" {
            continue
        }
        native, _ := strings.replace_all(rel, "/", filepath.SEPARATOR_STRING, context.temp_allocator)
        append(&files, strings.concatenate({root, filepath.SEPARATOR_STRING, native}, allocator))
    }
    return files
}

@(private)
COLLECT_FILE_MAX :: 4000
@(private)
COLLECT_DEPTH_MAX :: 12

// Gathers file paths under root (skipping .git), capped so a huge tree can't
// stall the palette. Paths are cloned into allocator, so the result outlives
// the temp arena a worker thread would otherwise be bound by.
@(private)
thor_walk_workspace_files :: proc(root: string, allocator: runtime.Allocator, limit := COLLECT_FILE_MAX, max_depth := COLLECT_DEPTH_MAX) -> [dynamic]string {
    files := make([dynamic]string, allocator)
    thor_collect_files(root, &files, 0, limit, max_depth)
    return files
}

// Recursively appends file paths under dir into files. Returns false once the
// walk should stop entirely (the cap was hit); true means only this branch is
// done.
@(private = "file")
thor_collect_files :: proc(dir: string, files: ^[dynamic]string, depth: int, limit: int, max_depth: int) -> bool {
    if depth > max_depth {
        return true
    }

    handle, open_err := os.open(dir)
    if open_err != nil {
        return true
    }
    defer os.close(handle)

    infos, read_err := os.read_dir(handle, -1, context.allocator)
    if read_err != nil {
        return true
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    for info in infos {
        if info.name == ".git" || atomicfile.is_temp_name(info.name) {
            continue
        }
        if info.type == .Directory {
            if !thor_collect_files(info.fullpath, files, depth + 1, limit, max_depth) {
                return false
            }
        } else {
            append(files, strings.clone(info.fullpath, files.allocator))
            if len(files) >= limit {
                return false
            }
        }
    }
    return true
}

// Async quick-open file list: a worker walks the workspace tree once and
// hands the result back; the main thread swaps it in for the old one, the
// same shape as Git_Status_Job. file_index_inflight/dirty coalesce a burst of
// watcher activity into one more walk instead of one per event.
File_Index_Job :: struct {
    queue_next: ^File_Index_Job, // link in Thor.finished_file_index
    owner:      ^Thor,
    allocator:  runtime.Allocator,
    worker:     ^thread.Thread,
    root:       string,          // owned snapshot of workspace_dir at launch
    files:      [dynamic]string, // owned, with the strings in it; moved onto Thor on reap
}

// How long a watcher-driven refresh must wait since the last one, so a build
// writing into the tree cannot keep a walk permanently running.
@(private)
FILE_INDEX_INTERVAL :: 5 * time.Second

// Spawns a walk unless one is already running (coalesced into a re-run once
// it lands) or the workspace is empty.
thor_refresh_file_index :: proc(thor: ^Thor) {
    if thor.workspace_dir == "" {
        return
    }
    if thor.file_index_inflight {
        thor.file_index_dirty = true
        return
    }
    thor.file_index_inflight = true
    thor.file_index_at = time.tick_now()

    job := new(File_Index_Job)
    job.owner = thor
    job.allocator = context.allocator
    job.root = strings.clone(thor.workspace_dir, context.allocator)

    thor.inflight_jobs += 1
    job.worker = thread.create_and_start_with_poly_data(job, file_index_worker)
}

@(private = "file")
file_index_worker :: proc(job: ^File_Index_Job) {
    prof.thread_scope("file index")
    context.allocator = job.allocator
    defer free_all(context.temp_allocator)

    job.files = thor_list_workspace_files(job.root, job.allocator)

    lockfree.stack_push(&job.owner.finished_file_index, job)
}

// Drains a finished walk (called from thor_process_io). A workspace switch
// while it ran makes it the wrong folder's list, so it is thrown away rather
// than applied.
thor_apply_file_index :: proc(thor: ^Thor, job: ^File_Index_Job) {
    thread.join(job.worker)
    thread.destroy(job.worker)

    if job.root != thor.workspace_dir {
        for f in job.files {
            delete(f, job.allocator)
        }
        delete(job.files)
    } else {
        thor_clear_file_index(thor)
        thor.file_index = job.files
        thor.file_index_ready = true
    }

    delete(job.root, job.allocator)
    free(job)
    thor.file_index_inflight = false
    thor.inflight_jobs -= 1

    // A refresh landed while this one was running: run once more.
    if thor.file_index_dirty {
        thor.file_index_dirty = false
        thor_refresh_file_index(thor)
    }
}

thor_clear_file_index :: proc(thor: ^Thor) {
    for f in thor.file_index {
        delete(f)
    }
    delete(thor.file_index)
    thor.file_index = nil
    thor.file_index_ready = false
}

thor_palette_open_file :: proc(data: rawptr, path: string) {
    thor_open_file(cast(^Thor)data, path)
}

thor_palette_goto_line :: proc(data: rawptr, line: int) {
    thor := cast(^Thor)data
    file := thor_active_open_file(thor)
    if file == nil || !file.loaded {
        return
    }
    // Recorded like any other jump: this one stays inside the file, but a line
    // typed into the palette is still a place the caret was pulled away from.
    thor_jump_record(thor)
    pos := textedit.state_line_start(&file.state, line - 1)
    textedit.set_single_cursor(&file.state, pos)
    editview.editor_center_on_caret(thor_active_editor(thor))
}
