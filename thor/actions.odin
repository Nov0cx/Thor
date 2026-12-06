package thor


import "../editview"
import "../platform"
import "../plugin"
import "../setting"
import ui "../vendor/loom/loom"
thor_minimize_window :: proc() {
    platform.window_minimize()
}

thor_toggle_maximize :: proc(thor: ^Thor) {
    // IsWindowMaximized() can report false after MaximizeWindow() on an
    // undecorated window, so track the state ourselves to keep the toggle symmetric.
    if thor.window_maximized {
        platform.window_restore()
    } else {
        platform.window_maximize()
    }
    thor.window_maximized = !thor.window_maximized
}

// Follows a maximize or restore the OS did (Win+Up, a snap, a double click), so
// the titlebar toggle and the session see it.
thor_poll_window_state :: proc(thor: ^Thor) {
    if !platform.window_resized() {
        return
    }
    if zoomed, known := thor_window_zoomed(); known {
        thor.window_maximized = zoomed
    }
}

thor_toggle_fullscreen :: proc(_: ^Thor) {
    platform.window_toggle_borderless()
}

// Matches one global app chord and tells the tutorial its action ran.
thor_app_key_hit :: proc(thor: ^Thor, bind: setting.Keybind, action: string, event: ui.Key_Event) -> bool {
    if !setting.keybind_matches(bind, event.key, event.mods, thor.chord_lead) {
        return false
    }
    thor_note_action(thor, action)
    return true
}

// App-level shortcuts, read from the key stream before the tree is built, so
// they work no matter what holds the focus.
thor_global_key :: proc(thor: ^Thor, event: ui.Key_Event) -> bool {
    // A pending chord prefix lives only while this path reads the keys; a modal
    // or a focused terminal drops it.
    pending := thor.chord_pending
    thor.chord_pending = {}

    // The pane picker owns the keyboard until a pane is picked.
    if thor.pane_pick.open {
        thor_pane_pick_key(thor, event)
        return true
    }

    // While the Settings modal is open it owns the keyboard (Escape closes it,
    // and a keybinding row may be capturing a chord), so no global shortcut fires.
    if thor.settings_open {
        return false
    }
    // The git modal owns the keyboard the same way (the commit box is typed in).
    if thor.git_open {
        return false
    }
    // So do the theme window and the color picker over it (Escape closes them,
    // and the picker's hex field is typed in). A bound theme command still runs
    // in the window.
    if thor.theme_editor_open || thor.color_picker_open {
        if thor.theme_editor_open && !thor.color_picker_open && !thor.palette_open && !thor.select_open && event.action != .Release {
            return thor_dispatch_app_bind(thor, event, "theme_")
        }
        return false
    }

    // A focused terminal is a real terminal: the chord belongs to the shell.
    if thor_terminal_owns_key(thor, event) {
        return false
    }

    chord := setting.keybind_to_string(setting.Keybind{key = event.key, mods = event.mods}, context.temp_allocator)

    // A release only reaches the plugins: every shortcut here acts on the press.
    if event.action == .Release {
        thor.chord_pending = pending
        if chord == "" {
            return false
        }
        return plugin.manager_dispatch_key_up(&thor.plugins, chord, event.mods)
    }

    // A held key only continues the undo/redo trail; every other shortcut here
    // is a one-shot that must not fire once per repeat tick.
    if event.action == .Repeat {
        if pending.key != .None {
            thor.chord_pending = pending
            return true
        }
        return thor_global_undo_redo(thor, event)
    }

    if pending.key != .None {
        return thor_chord_second_key(thor, pending, event)
    }
    // The first press of a two-step bind waits for the second.
    if setting.keybind_is_lead(&thor.config, event.key, event.mods) {
        thor.chord_pending = {event.key, event.mods}
        return true
    }

    // Let plugins observe every key press. The chord matches thor.keybind's
    // format; observing without consuming lets the real action below still run.
    if chord != "" {
        if plugin.manager_dispatch_key(&thor.plugins, chord, event.mods) {
            return true
        }
    }
    return thor_global_press(thor, event)
}

// The second press after the chord prefix `lead`. It runs the two-step bind it
// completes, or cancels the sequence; either way the key types nothing.
@(private = "file")
thor_chord_second_key :: proc(thor: ^Thor, lead: setting.Key_Step, event: ui.Key_Event) -> bool {
    if editview.key_is_modifier(event.key) {
        thor.chord_pending = lead
        return true
    }
    ui.drop_typed_text()
    if event.key == .Escape && event.mods == {} {
        return true
    }
    thor.chord_lead = lead
    defer thor.chord_lead = {}
    if thor_global_press(thor, event) {
        return true
    }
    if editor := thor_pane_editor(thor, thor.active_pane); editor.focused {
        editview.editor_key_after_lead(editor, lead.key, lead.mods, event)
    }
    return true
}

// The app chords of one press, matched against `thor.chord_lead`.
@(private = "file")
thor_global_press :: proc(thor: ^Thor, event: ui.Key_Event) -> bool {
    // The command palette toggle works no matter what is focused.
    if thor_app_key_hit(thor, thor.command_palette_key, "command_palette", event) {
        thor_toggle_command_palette(thor)
        return true
    }
    // Quick-open (file search) works no matter what is focused, and re-triggers
    // into file mode even if the palette is already open on the command list.
    if thor_app_key_hit(thor, thor.quick_open_key, "quick_open", event) {
        thor_quick_open(thor)
        return true
    }
    // Find opens on ctrl+f (works regardless of focus).
    if thor_app_key_hit(thor, thor.find_key, "find", event) {
        thor_open_find(thor, false)
        return true
    }
    // Ctrl+R renames the symbol under the caret when the language backend can,
    // and opens find/replace otherwise. With an overlay open it always means
    // replace: ctrl+r in the find bar is how the replace field is revealed.
    if thor_app_key_hit(thor, thor.replace_key, "replace", event) {
        overlay := thor_palette_is_open(thor) || thor.find_open
        if overlay || !thor_rename_symbol(thor) {
            thor_open_find(thor, true)
        }
        return true
    }
    // Go to line opens the palette in line mode regardless of focus.
    if thor_app_key_hit(thor, thor.goto_line_key, "goto_line", event) {
        thor_palette_open_line(thor)
        return true
    }
    // Go to definition (Alt+Enter) resolves the symbol under the caret.
    if thor_app_key_hit(thor, thor.goto_def_key, "goto_definition", event) {
        thor_goto_definition(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.goto_type_def_key, "goto_type_definition", event) {
        thor_goto_type_definition(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.peek_def_key, "peek_definition", event) {
        thor_peek_definition(thor)
        return true
    }
    // Escape closes a peek its own editor or its pane has the focus of, once no popup is up.
    if event.key == .Escape && event.mods == {} && thor_peek_takes_escape(thor) {
        thor_peek_close(thor)
        return true
    }
    // Go to symbol (Ctrl+Shift+O) lists the active file's top-level symbols.
    if thor_app_key_hit(thor, thor.goto_symbol_key, "goto_symbol", event) {
        thor_goto_symbol(thor)
        return true
    }
    // Go to symbol in workspace (Ctrl+Q) lists every top-level symbol in the tree.
    if thor_app_key_hit(thor, thor.goto_workspace_symbol_key, "goto_workspace_symbol", event) {
        thor_goto_workspace_symbol(thor)
        return true
    }
    // Go back / forward (Ctrl+Alt+Left / Ctrl+Alt+Right) walk the jump trail.
    if thor_app_key_hit(thor, thor.jump_back_key, "jump_back", event) {
        thor_jump_back(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.jump_forward_key, "jump_forward", event) {
        thor_jump_forward(thor)
        return true
    }
    // Find references (F10) lists every usage of the symbol under the caret.
    if thor_app_key_hit(thor, thor.find_references_key, "find_references", event) {
        thor_find_references(thor)
        return true
    }
    // Signature help (Ctrl+Shift+Space) flashes the signature of the enclosing call.
    if thor_app_key_hit(thor, thor.signature_help_key, "signature_help", event) {
        thor_signature_help(thor)
        return true
    }
    // Package documentation (F3) renders the package under the caret in the other pane.
    if thor_app_key_hit(thor, thor.package_doc_key, "package_doc", event) {
        thor_package_doc(thor)
        return true
    }
    // Code actions (ctrl+shift+u) offer the fixes available at the caret.
    if thor_app_key_hit(thor, thor.code_actions_key, "code_actions", event) {
        thor_code_actions(thor)
        return true
    }
    // Flip to the previously active file (ctrl+e), like vim's Ctrl-^.
    if thor_app_key_hit(thor, thor.last_file_key, "last_file", event) {
        thor_flip_last_file(thor)
        return true
    }
    // Toggle the editor split. An empty "toggle_split" chord never matches a press.
    if thor_app_key_hit(thor, thor.split_key, "toggle_split", event) {
        thor_toggle_split(thor)
        return true
    }
    if thor_pane_global_key(thor, event) {
        return true
    }

    // While an overlay is open it owns the keyboard (dispatched via focus),
    // so app shortcuts below are suppressed.
    if thor_palette_is_open(thor) || thor.find_open {
        return false
    }

    // Escape closes the tip of the day before anything else reads it.
    if event.key == .Escape && event.mods == {} && thor.chord_lead.key == .None && thor_tip_close_on_escape(thor) {
        return true
    }

    // User-bound app/file/view commands (unbound by default). Checked here so a
    // bound chord fires regardless of focus, like the built-in binds below.
    if thor_dispatch_app_bind(thor, event) {
        return true
    }
    when ODIN_OS == .Darwin {
        if event.key == .Comma && event.mods == {.Super} && thor.chord_lead.key == .None {
            thor_note_action(thor, "open_settings_gui")
            thor_cmd_open_settings_gui(thor)
            return true
        }
    }

    // Fullscreen toggle is a bare key (no ctrl), so it is matched before the
    // ctrl-only guard below.
    if thor_app_key_hit(thor, thor.fullscreen_key, "toggle_fullscreen", event) {
        thor_toggle_fullscreen(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.console_toggle_key, "toggle_console", event) {
        thor_toggle_console(thor)
        return true
    }

    // Focus shortcuts: open the target panel if it is collapsed, then move
    // keyboard focus to it.
    if thor_app_key_hit(thor, thor.focus_editor_key, "focus_editor", event) {
        thor_focus_editor(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.focus_explorer_key, "focus_explorer", event) {
        thor_focus_explorer(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.focus_terminal_key, "focus_terminal", event) {
        thor_focus_terminal(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.trim_whitespace_key, "trim_trailing_whitespace", event) {
        thor_cmd_trim_whitespace(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.format_key, "format_document", event) {
        thor_format_document(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.format_selection_key, "format_selection", event) {
        thor_format_selection_command(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.align_char_key, "align_at_char", event) {
        thor_cmd_align_at_char(thor)
        return true
    }
    if thor_app_key_hit(thor, thor.close_tab_key, "close_tab", event) {
        thor_request_close_file(thor, signal_get(&thor.active_file))
        return true
    }
    if thor_app_key_hit(thor, thor.next_tab_key, "next_tab", event) {
        thor_cycle_tab(thor, 1)
        return true
    }
    if thor_app_key_hit(thor, thor.previous_tab_key, "previous_tab", event) {
        thor_cycle_tab(thor, -1)
        return true
    }
    if thor_app_key_hit(thor, thor.toggle_explorer_key, "toggle_explorer", event) {
        thor_toggle_explorer(thor)
        return true
    }

    return thor_global_undo_redo(thor, event)
}

// A rename or code action that touched other files moves whole, ahead of the
// focused buffer's own history. Once the set no longer applies (the files moved
// on), these fall through to that buffer as usual — a true return here breaks
// the dispatch, so the editor never sees a claimed key and cannot move the same
// buffer twice.
@(private = "file")
thor_global_undo_redo :: proc(thor: ^Thor, event: ui.Key_Event) -> bool {
    if !(.Ctrl in event.mods) || (.Alt in event.mods) || thor.chord_lead.key != .None {
        return false
    }

    #partial switch event.key {
    case .Z:
        if (.Shift in event.mods) {
            if thor_redo_last_edits(thor) {
                thor_note_action(thor, "redo")
                return true
            }
        } else if thor_undo_last_edits(thor) {
            thor_note_action(thor, "undo")
            return true
        }
    case .Y:
        if thor_redo_last_edits(thor) {
            thor_note_action(thor, "redo")
            return true
        }
    }
    return false
}

// Switches to the previously active file, if still open. Pressing twice toggles
// back, since thor_set_active_file records the file being left.
thor_flip_last_file :: proc(thor: ^Thor) {
    target := thor.last_active_file
    if target == nil {
        return
    }
    for file, index in thor.open_files {
        if file == target {
            thor_set_active_file(thor, index)
            return
        }
    }
    thor.last_active_file = nil
}

thor_cycle_tab :: proc(thor: ^Thor, direction: int) {
    count := len(thor.open_files)
    if count == 0 {
        return
    }
    active := signal_get(&thor.active_file)
    thor_set_active_file(thor, ((active + direction) % count + count) % count)
}

// Whether the terminal takes this chord instead of the editor. Only the binds
// that move the focus back out of it still reach the editor, so a shell keeps
// ctrl + c, ctrl + d and everything else it reads.
@(private)
thor_terminal_owns_key :: proc(thor: ^Thor, event: ui.Key_Event) -> bool {
    if !thor.console_focused {
        return false
    }
    escapes := [?]setting.Keybind{
        thor.command_palette_key,
        thor.quick_open_key,
        thor.console_toggle_key,
        thor.focus_terminal_key,
        thor.focus_editor_key,
        thor.focus_explorer_key,
        thor.fullscreen_key,
        thor.focus_next_pane_key,
        thor.focus_previous_pane_key,
    }
    for bind in escapes {
        if setting.keybind_matches(bind, event.key, event.mods) {
            return false
        }
    }
    if thor_settings_chord(thor, event) {
        return false
    }
    for bind in thor.focus_pane_keys {
        if thor_digit_bind_matches(bind, event) {
            return false
        }
    }
    return true
}

// True for the chord that opens Settings: the `open_settings_gui` bind, and Cmd+, on macOS.
thor_settings_chord :: proc(thor: ^Thor, event: ui.Key_Event) -> bool {
    when ODIN_OS == .Darwin {
        if event.key == .Comma && event.mods == {.Super} {
            return true
        }
    }
    for bind in thor.app_binds {
        if bind.action == "open_settings_gui" {
            return bind.key.key != .None && setting.keybind_matches(bind.key, event.key, event.mods)
        }
    }
    return false
}

// Moves keyboard focus to the editor. The editor pane is always present, so no
// panel needs opening.
thor_focus_editor :: proc(thor: ^Thor) {
    thor.focus_request = thor_pane_key(thor.active_pane)
}

// Reveals the explorer panel if collapsed, then focuses the file tree so it can
// be driven with the arrow keys.
thor_focus_explorer :: proc(thor: ^Thor) {
    if !signal_get(&thor.explorer_visible) {
        signal_set(&thor.explorer_visible, true)
    }
    thor.focus_request = "explorer"
}

// Reveals the console panel if collapsed, raises its dock tab, then focuses it
// for command input. The focus goes on the console's own latch, not
// thor.focus_request: the panel is not declared on the frame its tab is raised,
// and a request the frame did not reach is dropped.
thor_focus_terminal :: proc(thor: ^Thor) {
    if !signal_get(&thor.console_visible) {
        signal_set(&thor.console_visible, true)
    }
    thor.dock_focus_request = CONSOLE_PANEL
    if console := thor_active_console(thor); console != nil {
        console.focus_pending = true
    }
}

thor_toggle_explorer :: proc(data: rawptr) {
    thor := cast(^Thor)data
    signal_set(&thor.explorer_visible, !signal_get(&thor.explorer_visible))
}

thor_toggle_console :: proc(data: rawptr) {
    thor := cast(^Thor)data
    signal_set(&thor.console_visible, !signal_get(&thor.console_visible))
}
