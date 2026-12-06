// The whole UI, declared once a frame. Nothing here is retained: Loom keeps the
// nodes, this file only says what they are from the state on `Thor`.
package thor

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

import "../editview"
import "../font"
import "../platform"
import "../render"
import "../setting"
import "../textedit"
import "../theme"
import ui "../vendor/loom/loom"

TERMINAL_STRIP_NAME_MAX :: 140
// Width of the bar between two dock panels, which is also its drag area.
DOCK_SPLITTER_WIDTH     :: 3

// What the status bar shows. A field left zero hides its segment.
Status_Info :: struct {
    branch:        string,
    file_name:     string,
    file_path:     string,
    language:      string,
    build_target:  string, // the `-target:` value of an Odin file; "" for another file
    own_target:    bool,   // the file has its own build target
    line:          int,
    column:        int,
    indent_width:  int,
    indent_spaces: bool,
    zoom:          int,
    line_ending:   string,
    encoding:      string,
    file_open:     bool,
    read_only:     bool, // a hex view: no caret, save state or indentation
    modified:      bool,
    saving:        bool,
    busy:          bool,
    busy_message:  string,
    message:       string,
    is_error:      bool,
    diagnostic:    string,
    jump_count:    int,
    jump_up:       bool,
    jump_active:   bool,
}

// One editor tab.
Tab_Info :: struct {
    name:     string,
    // The file's own path; `name` is the disambiguated label, so the icon reads
    // the type from here. Borrowed.
    path:     string,
    tooltip:  string,
    modified: bool,
    loading:  bool,
    binary:   bool,
}

// Thor's palette drives Loom's, so a themed control needs no colour of its own.
thor_push_theme :: proc(thor: ^Thor) {
    t := thor.theme
    ui.set_theme(
        ui.Theme{
            name = t.name,
            dark = theme.color_luminance(t.background) < 0.5,
            bg = t.background,
            surface = t.second_background,
            raised = t.buttons,
            overlay = t.active,
            border = t.border,
            divider = theme.color_mix(t.background, t.border, 0.5),
            text = t.foreground,
            text_muted = t.muted_color,
            text_faint = t.disabled,
            accent = t.accent_color,
            accent_hover = theme.color_shade(t.accent_color, 0.12),
            accent_text = theme.color_on(t.accent_color),
            selection = t.selection_background,
            success = t.success_color,
            warning = t.warning_color,
            danger = t.danger_color,
            info = t.info_color,
            scrollbar = t.disabled,
            scrollbar_hover = t.muted_color,
            shadow = t.contrast,
        },
    )
}

thor_frame :: proc(thor: ^Thor) {
    thor_set_ui_scale(thor.config.general.font_size)
    thor_push_theme(thor)
    thor.region_rects = {}
    // Before the tree: a global chord must win over whatever holds the focus.
    thor_frame_shortcuts(thor)

    ui.scope(
        {
            key = "shell",
            props = {
                w = ui.Grow(1),
                h = ui.Grow(1),
                dir = .Column,
                bg = thor.theme.background,
                font = thor.font_ui,
                font_size = f32(thor.config.general.font_size),
                color = thor.theme.foreground,
            },
        },
    )

    thor_titlebar(thor)
    thor_workspace(thor)
    thor_statusbar(thor)
    thor_overlays(thor)
    thor_window_grips(thor)

    // A request the frame did not reach (a pane that is not on screen) would
    // otherwise sit and steal the next frame's focus.
    thor.focus_request = ""
}

// Every modal and floating view, in the order they stack. Each returns at once
// when its own state says it is closed.
@(private = "file")
thor_overlays :: proc(thor: ^Thor) {
    thor_git_panel_view(thor)
    thor_problems_view(thor)
    thor_undo_history_view(thor)
    thor_settings_view(thor)
    thor_theme_editor_view(thor)
    thor_color_picker_view(thor)
    thor_permission_view(thor)
    thor_select_view(thor)
    thor_find_view(thor)
    thor_palette_view(thor)
    thor_menu_view(thor)
    thor_tip_card_view(thor)
    thor_lua_notice_view(thor)
    thor_tutorial_view(thor)
    thor_whats_new_view(thor)
}

@(private = "file")
Window_Grip :: struct {
    edges:  Window_Edges,
    cursor: ui.Cursor,
}

@(private = "file")
WINDOW_GRIPS := [8]Window_Grip{
    {{.Left}, .Resize_H},
    {{.Right}, .Resize_H},
    {{.Top}, .Resize_V},
    {{.Bottom}, .Resize_V},
    {{.Left, .Top}, .Resize_NWSE},
    {{.Right, .Bottom}, .Resize_NWSE},
    {{.Right, .Top}, .Resize_NESW},
    {{.Left, .Bottom}, .Resize_NESW},
}

// Thin strips along the window edges that resize it. Declared last, so they win
// the hit test over whatever sits at the edge.
@(private = "file")
thor_window_grips :: proc(thor: ^Thor) {
    if !thor_window_resizable(thor) {
        thor_window_resize_end(thor)
        return
    }
    view   := ui.viewport()
    edge   := tk(5)
    corner := tk(12)
    for grip, i in WINDOW_GRIPS {
        r: ui.Rect
        switch grip.edges {
        case {.Left}:
            r = {0, corner, edge, view.y - 2 * corner}
        case {.Right}:
            r = {view.x - edge, corner, edge, view.y - 2 * corner}
        case {.Top}:
            r = {corner, 0, view.x - 2 * corner, edge}
        case {.Bottom}:
            r = {corner, view.y - edge, view.x - 2 * corner, edge}
        case {.Left, .Top}:
            r = {0, 0, corner, corner}
        case {.Right, .Bottom}:
            r = {view.x - corner, view.y - corner, corner, corner}
        case {.Right, .Top}:
            r = {view.x - corner, 0, corner, corner}
        case {.Left, .Bottom}:
            r = {0, view.y - corner, corner, corner}
        }
        ui.push_id_int(i64(i))
        it := ui.leaf(
            {
                key = "window-grip",
                flags = {.Draggable},
                props = {position = .Fixed, inset = {l = r.x, t = r.y}, w = ui.Px(r.w), h = ui.Px(r.h), cursor = grip.cursor},
            },
        )
        ui.pop_id()
        if it.pressed {
            thor_window_resize_begin(thor, grip.edges)
        } else if it.dragging && thor.frame_pass == 0 && thor.window_resize.edges == grip.edges {
            thor_window_resize_move(thor)
        }
        if it.released && thor.window_resize.edges == grip.edges {
            thor_window_resize_end(thor)
        }
    }
}

// An icon is a glyph of an icon family, so it draws as ordinary text and needs
// no escape out of the declarative pass. The glyph goes in the temp allocator:
// the node holds the string until the draw, and the frame frees it after.
thor_icon :: proc(name: string) -> (text: string, family: string) {
    owner, code, ok := font.icon_glyph(name)
    if !ok {
        return "", ""
    }
    buffer, width := utf8.encode_rune(code)
    return strings.clone(string(buffer[:width]), context.temp_allocator), owner
}

// Font handle for an icon family. The active pack decides the family per name,
// so the primary handle cannot serve them all; register_family de-duplicates,
// so a repeat call costs a scan over the few families in play.
thor_icon_font :: proc(thor: ^Thor, family: string) -> ui.Font {
    if family == "" || family == font.ICON_FAMILY {
        return thor.font_icons
    }
    return render.register_family(&thor.backend, family)
}

// `key` only matters where two icons are siblings under one node; the default
// keeps every other call site to one word. `min_w` holds the icon open in a row
// that shrinks.
thor_icon_label :: proc(thor: ^Thor, name: string, color: ui.Color, size: f32 = 16, key := "icon", min_w: f32 = 0) {
    text, family := thor_icon(name)
    ui.label(text, {key = key, props = {color = color, font = thor_icon_font(thor, family), font_size = size, text_wrap = .None, min_w = min_w}})
}

// The hammer mark, fit to `height` at the texture's own aspect. Draws nothing
// while the texture is missing, which is what a headless run sees.
thor_logo_image :: proc(thor: ^Thor, key: string, height: f32) {
    tex := thor.top_logo_texture
    if tex.id == 0 || tex.width == 0 || tex.height == 0 {
        return
    }
    ui.image(render.register_texture(&thor.backend, tex), {key = key, props = {w = ui.Px(height * f32(tex.width) / f32(tex.height)), h = ui.Px(height)}})
}

@(private = "file")
MENU_LABELS := [?]string{"File", "Edit", "View", "Git", "Help"}

@(private = "file")
thor_titlebar :: proc(thor: ^Thor) {
    // The empty part of the bar moves the window; the controls on it take their own presses.
    bar := ui.scope(
        {
            key = "titlebar",
            flags = {.Draggable},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Titlebar)),
                dir = .Row,
                align = .Center,
                gap = tk_gap(.M, .None),
                pad = tk_pad(.L, .M),
                bg = thor.theme.second_background,
            },
        },
    )

    logo := ui.begin(
        thor_control(
            thor,
            {
                key = "logo",
                flags = {.Clickable},
                props = {
                    w = ui.Px(tk_w(.Swatch_Large)),
                    h = ui.Px(tk_h(.Control)),
                    justify = .Center,
                    align = .Center,
                    radius = tk_rad(.Control),
                    cursor = .Pointer,
                },
                hover = {bg = thor.theme.buttons},
            },
        ),
    )
    thor_logo_image(thor, "mark", 22)
    ui.end()
    thor_tip(thor, logo.id, "Settings")
    if logo.clicked {
        thor_cmd_open_settings_gui(thor)
    }

    thor.region_rects[.Titlebar] = bar.rect
    if bar.pressed && bar.press_count >= 2 {
        thor_toggle_maximize(thor)
    } else if bar.pressed {
        thor_window_drag_begin(thor)
    } else if bar.dragging && thor.frame_pass == 0 {
        thor_window_drag_move(thor)
    }
    menu_bar: ui.Rect
    for label, i in MENU_LABELS {
        ui.push_id_int(i64(i))
        it := thor_text_button(thor, label, {key = "menu", props = {w = ui.Px(tk_w(.Menu))}})
        thor_menu_tip(thor, it.id, i)
        ui.pop_id()
        menu_bar = i == 0 ? it.rect : thor_rect_union(menu_bar, it.rect)
        if it.clicked {
            thor.menu_anchor = {it.rect.x, it.rect.y + it.rect.h}
            thor_open_titlebar_menu(thor, i)
        }
    }
    thor.region_rects[.Menu_Bar] = menu_bar

    thor_plugin_buttons(thor)
    ui.spacer()
    thor_task_controls(thor)
    thor_update_button(thor)
    thor_ext_update_button(thor)

    if thor_titlebar_button(thor, "minus", "min", tip = "Minimize") {
        thor_minimize_window()
    }
    if thor_titlebar_button(thor, "square", "max", tip = "Maximize or restore") {
        thor_toggle_maximize(thor)
    }
    if thor_titlebar_button(thor, "x", "close", danger = true, tip = "Close the window") {
        thor.should_close = true
    }
}

// The five built-in dropdowns, in MENU_LABELS order.
@(private = "file")
thor_open_titlebar_menu :: proc(thor: ^Thor, index: int) {
    switch index {
    case 0:
        thor_open_file_menu(thor)
    case 1:
        thor_open_edit_menu(thor)
    case 2:
        thor_open_view_menu(thor)
    case 3:
        thor_open_git_menu(thor)
    case 4:
        thor_open_help_menu(thor)
    }
}

// Buttons plugins added, in registration order, just after Help.
@(private = "file")
thor_plugin_buttons :: proc(thor: ^Thor) {
    for pb, index in thor.plugin_buttons {
        ui.push_id_int(i64(index))
        it := thor_text_button(thor, pb.label, {key = "plugin-button"})
        ui.pop_id()
        if it.clicked {
            thor.menu_anchor = {it.rect.x, it.rect.y + it.rect.h}
            if len(pb.entries) > 0 {
                thor_plugin_menu_open(pb)
            } else {
                thor_plugin_button_click(pb)
            }
            return
        }
    }
}

// The task selector, its dropdown and the run button.
@(private = "file")
thor_task_controls :: proc(thor: ^Thor) {
    if thor.workspace_dir == "" {
        return
    }

    if add := thor_text_button(thor, "+", {key = "task-add", props = {w = ui.Px(tk_w(.Task_Button)), pad = {}}}); add.clicked {
        thor_cmd_add_task(thor)
        return
    } else {
        thor_tip(thor, add.id, "Add a task to the workspace", thor_action_shortcut(thor, "add_task"))
    }

    sel := thor_text_button(
        thor,
        thor_task_selector_label(thor),
        {key = "task-select", props = {max_w = tk(220), bg = thor.theme.buttons, text_wrap = .Ellipsis}, hover = {bg = thor.theme.active}},
    )
    thor_task_select_tip(thor, sel.id)
    if sel.clicked {
        thor.menu_anchor = {sel.rect.x, sel.rect.y + sel.rect.h}
        thor_open_tasks_menu(thor)
        return
    }

    run := ui.begin(
        thor_control(
            thor,
            {
                key = "task-run",
                flags = {.Clickable},
                props = {w = ui.Px(tk_w(.Task_Button)), h = ui.Px(tk_h(.Control)), justify = .Center, align = .Center, radius = tk_rad(.Control)},
                hover = {bg = thor.theme.buttons},
            },
        ),
    )
    thor_icon_label(thor, "player-play", thor.theme.success_color, 14)
    ui.end()
    thor_tip(thor, run.id, "Run the selected task", thor_action_shortcut(thor, "run_selected_task"))
    if run.clicked {
        thor_note_action(thor, "run_selected_task")
        thor_click_run_task(thor)
    }
}

// Shown only while an update is found or installing.
@(private = "file")
thor_update_button :: proc(thor: ^Thor) {
    label, icon, shown := thor_update_button_state(thor)
    if !shown {
        return
    }
    it := ui.begin(
        thor_control(
            thor,
            {
                key = "update",
                flags = {.Clickable},
                props = {
                    h = ui.Px(tk_h(.Control)),
                    dir = .Row,
                    align = .Center,
                    gap = tk_gap(.S, .None),
                    pad = tk_pad(.M, .None),
                    radius = tk_rad(.Control),
                    bg = thor.theme.buttons,
                },
                hover = {bg = thor.theme.active},
            },
        ),
    )
    thor_icon_label(thor, icon, thor.theme.accent_color, 14)
    ui.label(label, {key = "text", props = {color = thor.theme.foreground, text_wrap = .None}})
    if percent := thor_update_percent(thor); thor.update_state == .Installing && thor_update_phase(thor) == .Downloading && percent >= 0 {
        thor_update_bar(thor, percent)
    }
    ui.end()
    thor_tip(
        thor,
        it.id,
        thor.update_state == .Installing ? "Installing the update. Thor restarts when it is done" : "A new version is available. Click to install it",
    )
    if it.clicked {
        thor_click_update(thor)
    }
}

// A thin bar for the share of the update that is downloaded.
@(private = "file")
thor_update_bar :: proc(thor: ^Thor, percent: int) {
    UPDATE_BAR_WIDTH :: 48
    bar_w := tk(UPDATE_BAR_WIDTH)
    bar_h := tk_sp(.XS)
    ui.begin({key = "update_bar", props = {w = ui.Px(bar_w), h = ui.Px(bar_h), dir = .Row, radius = tk_pill(bar_h), bg = thor.theme.background}})
    ui.begin({key = "update_fill", props = {w = ui.Px(bar_w * f32(percent) / 100), h = ui.Px(bar_h), radius = tk_pill(bar_h), bg = thor.theme.accent_color}})
    ui.end()
    ui.end()
}

// Shown only while a plugin or theme update is waiting.
@(private = "file")
thor_ext_update_button :: proc(thor: ^Thor) {
    pending := thor_ext_pending_count(thor)
    if pending == 0 {
        return
    }
    it := ui.begin(
        thor_control(
            thor,
            {
                key = "ext_update",
                flags = {.Clickable},
                props = {
                    h = ui.Px(tk_h(.Control)),
                    dir = .Row,
                    align = .Center,
                    gap = tk_gap(.S, .None),
                    pad = tk_pad(.M, .None),
                    radius = tk_rad(.Control),
                    bg = thor.theme.buttons,
                },
                hover = {bg = thor.theme.active},
            },
        ),
    )
    thor_icon_label(thor, "puzzle", thor.theme.accent_color, 14)
    ui.label(fmt.tprintf("%d", pending), {key = "text", props = {color = thor.theme.foreground, text_wrap = .None}})
    ui.end()
    thor_tip(thor, it.id, "Plugin or theme updates are available. Click to see them")
    if it.clicked {
        thor_click_ext_updates(thor)
    }
}

@(private = "file")
thor_titlebar_button :: proc(thor: ^Thor, icon, key: string, danger := false, tip := "") -> bool {
    return thor_icon_button(thor, icon, key, tip = tip, danger = danger, w = tk_w(.Titlebar_Button)).clicked
}

@(private = "file")
thor_workspace :: proc(thor: ^Thor) {
    view := thor_workspace_view(thor)

    // No workspace, no panels: the welcome page takes the whole area.
    if view.welcome {
        thor_welcome_view(thor)
        return
    }

    dock := ui.dockspace(
        "main",
        {mode = .In_Window, tab_height = tk_h(.Tabs), splitter = DOCK_SPLITTER_WIDTH, splitter_hit = TK_SPLITTER_GRAB},
        {props = {w = ui.Grow(1), h = ui.Grow(1)}},
    )
    thor_seed_dock(thor, dock)

    thor.explorer_open = signal_get(&thor.explorer_visible)
    thor.console_open = signal_get(&thor.console_visible)

    // A narrow window hides the explorer and leaves the user's choice as it is.
    narrow := ui.viewport().x < EXPLORER_HIDE_W
    if narrow {
        hidden := false
        ui.panel(dock, EXPLORER_PANEL, &hidden)
        thor_explorer_hidden(thor)
    } else if ui.panel(dock, EXPLORER_PANEL, &thor.explorer_open) {
        thor_explorer_view(thor)
        ui.end_panel()
    } else {
        thor_explorer_hidden(thor)
    }
    // The editor holds its place: no dock tab above its own tab strip, and no
    // drag out of the middle of the layout.
    if ui.panel(dock, EDITOR_PANEL, flags = {.No_Tab, .Fixed}) {
        thor_editor_column(thor, view)
        ui.end_panel()
    }
    if ui.panel(dock, CONSOLE_PANEL, &thor.console_open) {
        thor_console_panel(thor)
        ui.end_panel()
    } else {
        // A panel that is not declared holds no focus, and the global chords
        // read that flag before the tree is built. console.focused is set only
        // inside the body, so clear it here or it stays true behind another tab.
        thor.console_focused = false
        if console := thor_active_console(thor); console != nil {
            console.focused = false
        }
    }
    if thor_plugin_dock_visible(thor, .Right) && ui.panel(dock, PLUGIN_RIGHT_PANEL) {
        thor_plugin_dock_view(thor, .Right)
        ui.end_panel()
    }
    if thor_plugin_dock_visible(thor, .Bottom) && ui.panel(dock, PLUGIN_BOTTOM_PANEL) {
        thor_plugin_dock_view(thor, .Bottom)
        ui.end_panel()
    }

    // A panel the user asked to raise is not declared while it sits behind
    // another tab, thus the request waits here until the dock holds its tab.
    if thor.dock_focus_request != "" && ui.dock_focus(dock, thor.dock_focus_request) {
        thor.dock_focus_request = ""
    }

    // A panel the user closed from its own tab puts the signal back, so the
    // View menu and the keybind agree with what is on screen.
    signal_set(&thor.explorer_visible, thor.explorer_open)
    signal_set(&thor.console_visible, thor.console_open)
}

EXPLORER_PANEL      :: "Explorer"
// Below this window width the explorer is hidden.
EXPLORER_HIDE_W     :: f32(800)
EDITOR_PANEL        :: "Editor"
CONSOLE_PANEL       :: "Terminal"
PLUGIN_RIGHT_PANEL  :: "Panels"
PLUGIN_BOTTOM_PANEL :: "Output"

// The workspace's saved arrangement, or the starting one when it has none. Once
// per workspace: after this the dock keeps whatever the user dragged it into,
// and thor_dock_layout writes that back to the session. The reset is what makes
// a folder switch land on the new folder's layout — dock_split splits what is
// already there rather than replacing it.
@(private = "file")
thor_seed_dock :: proc(thor: ^Thor, dock: ui.Dock_Id) {
    if thor.dock_seeded {
        return
    }
    thor.dock_seeded = true
    thor.dock_id = dock
    ui.dock_reset(dock)
    if thor.dock_layout != "" && ui.dock_load(dock, transmute([]byte)thor.dock_layout) {
        return
    }

    left, rest := ui.dock_split(dock, "", .Left, thor.explorer_width / max(ui.viewport().x, 1))
    ui.dock_panel(dock, EXPLORER_PANEL, left)
    ui.dock_panel(dock, EDITOR_PANEL, rest, {.No_Tab, .Fixed})

    _, bottom := ui.dock_split(dock, EDITOR_PANEL, .Bottom, thor.console_height / max(ui.viewport().y, 1))
    ui.dock_panel(dock, CONSOLE_PANEL, bottom)
}

// The terminal strip over the active terminal, or over the line that says there
// is none yet.
@(private = "file")
thor_console_panel :: proc(thor: ^Thor) {
    panel := ui.scope({key = "console-panel", props = {w = ui.Grow(1), h = ui.Grow(1), dir = .Column, bg = thor.theme.background}})
    thor.region_rects[.Console] = panel.rect
    thor_terminal_strip(thor)

    console := thor_active_console(thor)
    if console == nil {
        thor.console_focused = false
        ui.label("No terminal", {key = "no-terminal", props = {pad = tk_pad(.L, .M), color = thor.theme.muted_color}})
        return
    }
    thor_console_view(thor, console)
}

// One pill per terminal, with the add button at the right end. The panel's own
// dock tab hides the panel, so the strip carries no chevron. Shift + wheel
// scrolls it, as it does the dock's tab bar.
@(private = "file")
thor_terminal_strip :: proc(thor: ^Thor) {
    ui.scope(
        {
            key = "terminal-strip",
            flags = {.Clip, .Scroll_X, .No_Bars},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Bar)),
                dir = .Row,
                align = .Center,
                gap = tk_gap(.XXS, .None),
                pad = tk_pad(.XS, .None),
                bg = thor.theme.second_background,
            },
        },
    )

    active       := thor_terminal_tab_active(thor)
    select_index := -1
    close_index  := -1
    menu_index   := -1

    for i in 0 ..< thor_terminal_tab_count(thor) {
        info := thor_terminal_tab_info(thor, i)
        on   := i == active

        ui.push_id_int(i64(i))
        it  := ui.begin(
            {
                key = "tab",
                flags = {.Clickable, .Draggable, .Group},
                props = {
                    h = ui.Px(tk_h(.Row_Compact)),
                    dir = .Row,
                    align = .Center,
                    gap = tk_gap(.S, .None),
                    pad = tk_pad(.M, .None),
                    radius = tk_rad(.Popup),
                    bg = on ? thor.theme.background : thor.theme.second_background,
                    cursor = .Pointer,
                },
                hover = {bg = on ? thor.theme.background : thor.theme.buttons},
            },
        )
        // Status dot: red once the shell is gone, dim while it runs.
        dot := on ? thor.theme.muted_color : thor.theme.disabled
        if info.modified {
            dot = thor.theme.danger_color
        } else if info.loading {
            dot = thor.theme.info_color
        }
        ui.leaf({key = "dot", props = {w = ui.Px(tk_w(.Dot)), h = ui.Px(tk_w(.Dot)), radius = tk_pill(tk_w(.Dot)), bg = dot}})
        ui.label(info.name, {props = {max_w = tk(TERMINAL_STRIP_NAME_MAX), color = on ? thor.theme.foreground : thor.theme.muted_color, text_wrap = .Ellipsis}})
        close := ui.begin(
            thor_control(
                thor,
                {
                    key = "close",
                    flags = {.Clickable},
                    props = {w = ui.Px(tk_w(.Tab_Close)), h = ui.Px(tk_w(.Tab_Close)), justify = .Center, align = .Center, radius = tk_rad(.Control)},
                    hover = {bg = thor.theme.danger_color},
                },
            ),
        )
        thor_icon_label(thor, "x", thor.theme.muted_color, 12)
        ui.end()
        ui.end()
        // The close button sits inside the pill, so the pill's own tip would
        // come up over it as well. The inner one wins.
        thor_tip(thor, close.id, "Close terminal")
        if !close.hovered {
            thor_tip(thor, it.id, info.tooltip)
        }
        ui.pop_id()

        // The list is rebuilt below, so a close waits until the loop is done.
        if close.clicked || it.middle_clicked {
            close_index = i
        } else if it.right_clicked {
            menu_index = i
        } else if it.clicked {
            select_index = i
        }
    }

    ui.spacer()
    add := ui.begin(
        thor_control(
            thor,
            {
                key = "add",
                flags = {.Clickable},
                props = {
                    w = ui.Px(tk_w(.Icon)),
                    h = ui.Px(tk_h(.Row_Compact)),
                    justify = .Center,
                    align = .Center,
                    radius = tk_rad(.Control),
                    cursor = .Pointer,
                },
                hover = {bg = thor.theme.buttons},
            },
        ),
    )
    thor_icon_label(thor, "plus", thor.theme.muted_color, 14)
    ui.end()
    thor_tip(thor, add.id, "New terminal")

    if close_index >= 0 {
        thor_terminal_tab_close(thor, close_index)
    } else if menu_index >= 0 {
        thor_terminal_tab_context_menu(thor, menu_index, ui.mouse_pos())
    } else if select_index >= 0 {
        thor_terminal_tab_select(thor, select_index)
    } else if add.clicked {
        // The shell list drops out of the button, as a titlebar menu does.
        thor.menu_anchor = {add.rect.x, add.rect.y + add.rect.h}
        thor_terminal_tab_add(thor, add.rect)
    }
}

@(private = "file")
thor_editor_column :: proc(thor: ^Thor, view: Workspace_View) {
    column := ui.scope({key = "editors", props = {w = ui.Grow(1), h = ui.Grow(1), dir = .Column}})
    // A drag released here opens the dropped rows as tabs; thor_tree_drag_out
    // reads the rect after the frame that saw the release.
    thor.editor_rect = column.rect
    thor_tabbar(thor)

    panes := ui.scope({key = "panes", props = {w = ui.Grow(1), h = ui.Grow(1), dir = .Row}})
    thor.panes_area = panes.rect
    thor.pane_rect = {}
    layout := thor.layout
    cols   := layout_columns(layout)
    // The rects are from the last frame. The first frame has none, so the
    // slots share the row by Grow.
    col_w  := thor_pane_sizes(thor.col_weight[:], cols, panes.rect.w - f32(cols - 1) * PANE_HANDLE_WIDTH)
    for col in 0 ..< cols {
        ui.push_id_int(i64(col))
        defer ui.pop_id()
        if col > 0 {
            thor_pane_handle(thor, "col_handle", .Row, thor.col_weight[:cols], col - 1, panes.rect.w)
        }
        w: ui.Size = ui.Grow(1)
        if panes.rect.w > 0 && col < cols - 1 {
            w = ui.Px(col_w[col])
        }
        stack := ui.scope({key = "column", props = {w = w, h = ui.Grow(1), dir = .Column}})
        rows  := LAYOUT_ROWS[layout][col]
        row_h := thor_pane_sizes(thor.row_weight[col][:], rows, stack.rect.h - f32(rows - 1) * PANE_HANDLE_WIDTH)
        first := layout_first_pane(layout, col)
        for row in 0 ..< rows {
            ui.push_id_int(i64(row))
            defer ui.pop_id()
            if row > 0 {
                thor_pane_handle(thor, "row_handle", .Column, thor.row_weight[col][:rows], row - 1, stack.rect.h)
            }
            h: ui.Size = ui.Grow(1)
            if stack.rect.h > 0 && row < rows - 1 {
                h = ui.Px(row_h[row])
            }
            pane := first + row
            slot := ui.scope({key = "slot", props = {w = ui.Grow(1), h = h}})
            thor.pane_rect[pane] = slot.rect
            thor_workspace_pane(thor, view, pane, thor_pane_key(pane))
        }
    }
    thor_pane_overlays(thor)
}

// The pane picker's numbers, or the outline of the pane a drag would drop into.
@(private = "file")
thor_pane_overlays :: proc(thor: ^Thor) {
    picking := thor.pane_pick.open
    target  := -1
    if thor.tab_drag >= 0 || (thor.explorer.dragging && thor.explorer.drag_target == "") {
        target = thor_pane_at(thor, ui.mouse_pos())
    }
    if !picking && target < 0 {
        return
    }
    for pane in 0 ..< thor_pane_count(thor) {
        r := thor.pane_rect[pane]
        if r.w <= 0 || (!picking && pane != target) {
            continue
        }
        ui.push_id_int(i64(pane))
        defer ui.pop_id()
        flags: ui.Flags = {.Floating, .Pass_Through}
        if picking {
            flags = {.Floating, .Clickable}
        }
        it := ui.begin(
            {
                key = "pane_overlay",
                flags = flags,
                props = {
                    position = .Fixed,
                    inset = {l = r.x, t = r.y},
                    w = ui.Px(r.w),
                    h = ui.Px(r.h),
                    justify = .Center,
                    align = .Center,
                    bg = ui.Color{thor.theme.contrast.r, thor.theme.contrast.g, thor.theme.contrast.b, 70},
                    border = {width = ui.all(2), color = thor.theme.accent_color},
                    cursor = picking ? .Pointer : .Default,
                },
            },
        )
        ui.label(
            PANE_NUMBERS[pane],
            {
                key = "number",
                props = {
                    w = ui.Px(tk(64)),
                    h = ui.Px(tk(64)),
                    radius = tk_rad(.Card),
                    bg = thor.theme.accent_color,
                    color = thor.theme.background,
                    font_size = tk_font(thor, .Display),
                    text_align = .Center,
                    text_align_v = .Center,
                },
            },
        )
        ui.end()
        if picking && it.clicked {
            thor_pane_pick_finish(thor, pane)
        }
    }
}

// A bar between two slots. A drag moves the boundary after weights[i], a double
// click evens the group. along is the axis of the slots, avail their shared length.
@(private = "file")
thor_pane_handle :: proc(thor: ^Thor, key: string, along: ui.Direction, weights: []f32, i: int, avail: f32) {
    row := along == .Row
    it  := ui.leaf(
        {
            key = key,
            flags = {.Clickable, .Draggable},
            hit_pad = (TK_SPLITTER_GRAB - PANE_HANDLE_WIDTH) / 2,
            props = {
                w = row ? ui.Px(PANE_HANDLE_WIDTH) : ui.Grow(1),
                h = row ? ui.Grow(1) : ui.Px(PANE_HANDLE_WIDTH),
                bg = thor.theme.border,
                cursor = row ? .Resize_H : .Resize_V,
            },
            hover = {bg = thor.theme.accent_color},
        },
    )
    if it.double_clicked {
        for &w in weights {
            w = 1
        }
        return
    }
    if it.pressed {
        thor.pane_grab = {weights[i], weights[i + 1]}
    }
    if it.dragging && avail > 0 {
        moved := row ? ui.mouse_pos().x - it.drag_start.x : ui.mouse_pos().y - it.drag_start.y
        thor_pane_drag_weights(weights, i, thor.pane_grab, moved, avail)
    }
}

// One slot of the editor column: the source, an image, a model, or the rendered
// markdown beside the source.
@(private = "file")
thor_workspace_pane :: proc(thor: ^Thor, view: Workspace_View, pane: int, key: string) {
    switch view.pane[pane] {
    case .Markdown:
        thor_markdown_pane(thor, view.files[pane], key)
    case .Pdf:
        thor_pdf_pane(thor, view.files[pane], key)
    case .Image:
        thor_image_view(thor, &thor.image_view[pane], view.files[pane], key)
    case .Model:
        thor_model_view(thor, &thor.model_view[pane], view.files[pane], key)
    case .Hex:
        thor_hex_view(thor, &thor.hex_view[pane], view.files[pane], key)
    case .Editor:
        thor_editor_pane(thor, thor_pane_editor(thor, pane), pane, key)
    }
}

@(private = "file")
thor_tabbar :: proc(thor: ^Thor) {
    bar := ui.scope(
        {key = "tabbar", flags = {.Clip}, props = {w = ui.Grow(1), h = ui.Px(tk_h(.Tabs)), dir = .Row, align = .Stretch, bg = thor.theme.second_background}},
    )
    thor.region_rects[.Tabbar] = bar.rect

    active       := signal_get(&thor.active_file)
    select_index := -1
    close_index  := -1
    menu_index   := -1
    drop_index, drop_pane := -1, -1

    for i in 0 ..< len(thor.open_files) {
        info := thor_tab_info(thor, i)
        on   := i == active

        ui.push_id_int(i64(i))
        it   := ui.begin(
            {
                key = "tab",
                flags = {.Clickable, .Draggable, .Group},
                props = {
                    h = ui.Grow(1),
                    dir = .Row,
                    align = .Center,
                    gap = tk_gap(.S, .None),
                    pad = tk_pad(.L, .None),
                    bg = on ? thor.theme.background : thor.theme.second_background,
                    border = {width = {0, 0, 0, on ? 2 : 0}, color = thor.theme.accent_color},
                },
                hover = {bg = thor.theme.buttons},
            },
        )
        // The icon takes the language's vendor colour, as the explorer's does;
        // an unknown type follows the tab's own text, so an inactive tab dims
        // whole.
        text := on ? thor.theme.foreground : thor.theme.muted_color
        base := thor_file_base(info.path)
        if info.binary {
            thor_icon_label(thor, "binary", text, 14, "ficon")
        } else {
            thor_icon_label(thor, thor_file_icon(base), thor_file_icon_tint(base, text), 14, "ficon")
        }
        // Ellipsis, not None: a full strip squeezes every tab, and a label that
        // cannot shrink runs under its own close button.
        ui.label(info.name, {props = {color = text, text_wrap = .Ellipsis}})
        thor_tab_pane_badges(thor, i)
        if info.modified {
            ui.leaf({key = "dot", props = {w = ui.Px(tk_w(.Dot)), h = ui.Px(tk_w(.Dot)), radius = tk_pill(tk_w(.Dot)), bg = thor.theme.accent_color}})
        }
        close := ui.begin(
            thor_control(
                thor,
                {
                    key = "close",
                    flags = {.Clickable},
                    props = {w = ui.Px(tk_w(.Tab_Close)), h = ui.Px(tk_w(.Tab_Close)), justify = .Center, align = .Center, radius = tk_rad(.Control)},
                    hover = {bg = thor.theme.danger_color},
                },
            ),
        )
        thor_icon_label(thor, "x", thor.theme.muted_color, 12)
        ui.end()
        ui.end()
        // The close button sits inside the tab, so the tab's own tip would come
        // up over it as well. The inner one wins.
        thor_tip(thor, close.id, "Close tab")
        if !close.hovered {
            thor_tip(thor, it.id, info.tooltip)
        }
        ui.pop_id()

        // A tab dragged onto a pane opens there.
        if it.dragging {
            thor.tab_drag = i
        }
        if it.released && thor.tab_drag == i {
            thor.tab_drag = -1
            if pane := thor_pane_at(thor, ui.mouse_pos()); pane >= 0 {
                drop_index, drop_pane = i, pane
            }
            continue
        }

        // The list is rebuilt below, so a close waits until the loop is done.
        if close.clicked || it.middle_clicked {
            close_index = i
        } else if it.right_clicked {
            menu_index = i
        } else if it.clicked {
            select_index = i
        }
    }

    if drop_index >= 0 {
        thor_show_file_in_pane(thor, drop_index, drop_pane)
    } else if close_index >= 0 {
        thor_request_close_file(thor, close_index)
    } else if menu_index >= 0 {
        thor_tab_context_menu(thor, menu_index, ui.mouse_pos())
    } else if select_index >= 0 {
        thor_set_active_file(thor, select_index)
    }
}

// The numbers of the panes that show tab `index`, when there is more than one pane.
@(private = "file")
thor_tab_pane_badges :: proc(thor: ^Thor, index: int) {
    count := thor_pane_count(thor)
    if count < 2 {
        return
    }
    for pane in 0 ..< count {
        if thor.pane_file[pane] != index {
            continue
        }
        on := pane == thor.active_pane
        ui.push_id_int(i64(pane))
        ui.label(
            PANE_NUMBERS[pane],
            {
                key = "pane",
                props = {
                    min_w = tk_w(.Tab_Close),
                    h = ui.Px(tk_w(.Tab_Close)),
                    pad = tk_pad(.XXS, .None),
                    radius = tk_rad(.Control),
                    bg = on ? thor.theme.accent_color : thor.theme.buttons,
                    color = on ? thor.theme.background : thor.theme.muted_color,
                    font_size = tk_font(thor, .Small),
                    text_align = .Center,
                },
            },
        )
        ui.pop_id()
    }
}

// The interaction with the left-button results kept only when the mouse made
// them. Loom also reports a press, a release and a click when Enter or Space
// activates the focused node, and a pane that takes those keys has no use for it.
thor_mouse_only :: proc(thor: ^Thor, it: ui.Interaction) -> ui.Interaction {
    out   := it
    input := thor.ui_context.input
    if .Left not_in input.mouse_pressed {
        out.pressed = false
    }
    if .Left not_in input.mouse_released {
        out.released = false
        out.clicked = false
    }
    return out
}

// The pane scroll on one axis: Loom's value when it moved since the last push
// (a scrollbar drag or a clamp), else the editor's own, which a jump can set
// between frames.
thor_pane_scroll_adopt :: proc(node, pushed, own: f32) -> f32 {
    return node != pushed ? node : own
}

@(private = "file")
thor_pane_scroll_push :: proc(node: ^ui.Node, editor: ^editview.Editor, pushed: ^ui.Vec2) {
    ui.set_scroll(node, .Y, editor.scroll_y)
    ui.set_scroll(node, .X, editor.scroll_x)
    pushed^ = {editor.scroll_x, editor.scroll_y}
}

@(private = "file")
thor_editor_pane :: proc(thor: ^Thor, editor: ^editview.Editor, pane: int, key: string) {
    index := thor.pane_file[pane]
    file: ^Open_File
    if index >= 0 && index < len(thor.open_files) {
        file = thor.open_files[index]
    }
    thor_editor_view(thor, editor, file, &thor.pane_scroll[pane], key, pane)
}

// Declares an editor over `file` with its own scroll slot. `pane` is the pane it is, -1 for the peek.
thor_editor_view :: proc(thor: ^Thor, editor: ^editview.Editor, file: ^Open_File, pushed: ^ui.Vec2, key: string, pane: int) {
    // .Scroll_X and .Scroll_Y are for the scrollbars alone. .Wheel gives the pane
    // the raw delta and moves no offset itself: editview owns the scroll, and it
    // needs the wheel even at the end of the file, for zoom and for the
    // completion popup.
    it := ui.begin({
        key = key,
        flags = {.Clip, .Clickable, .Focusable, .Draggable, .Scroll_X, .Scroll_Y, .Wheel},
        // Relative, so it is the containing block of the rows: Loom resolves
        // an absolute inset against the nearest positioned ancestor, which
        // would otherwise be the dock panel above the tab strip.
        props = {position = .Relative, w = ui.Grow(1), h = ui.Grow(1), bg = thor.theme.background},
    })
    defer ui.end()
    // Enter and Space are text here, not a click at the pointer.
    it = thor_mouse_only(thor, it)

    // A scroll the pane did not push is a drag of the thumb or a click on the
    // track; the editor adopts it before it reads scroll_y again.
    editor.scroll_y = thor_pane_scroll_adopt(it.node.scroll.y, pushed.y, editor.scroll_y)
    editor.scroll_x = thor_pane_scroll_adopt(it.node.scroll.x, pushed.x, editor.scroll_x)
    defer thor_pane_scroll_push(it.node, editor, pushed)

    editor.view = it.rect
    editor.focused = it.focused
    // The severity tint a diagnostic hover card wears. Pushed per frame, so a
    // theme switch reaches it.
    editor.diagnostic_error_color = thor.theme.error_color
    editor.diagnostic_warn_color = thor.theme.warning_color
    editor.diagnostic_hint_color = thor.theme.info_color
    editview.editor_sync(editor)
    editview.editor_overlay_tick(editor)

    if it.focused {
        thor.focus_owner = key
    }
    if thor.focus_request == key {
        ui.set_focus(it.id)
        thor.focus_request = ""
    }
    thor_editor_intents(thor, editor, it)

    if editor.state == nil {
        return
    }
    editview.editor_ensure_visual_rows(editor)
    // Here, not in thor_update_files: the rows this frame's keystrokes rebuilt
    // are what the window is scoped to, and the spans are read a few lines below.
    if file != nil {
        thor_highlight_editor_file(thor, file, editor)
    }

    line_h := f32(font.line_height(editor.font_size))
    if line_h <= 0 || len(editor.visual_rows) == 0 {
        return
    }

    // Ctrl + hover marks the word go-to-definition would jump to. Resolved before
    // the text and the rows are borrowed, since the lookup reads both itself.
    link_lo, link_hi := -1, -1
    if it.hovered {
        if lo, hi, found := editview.editor_link_range(editor, ui.mouse_pos(), ui.mods()); found {
            link_lo, link_hi = lo, hi
        }
    }

    text := textedit.text(editor.state)
    rows := editor.visual_rows[:]

    // The rows are absolute and out of flow, so this states the document height
    // for Loom: it is what the scrollbars and the scroll clamp are sized from.
    // The width is the pane's own plus the sideways range, 0 with wrap on.
    content_w := f32(0)
    if range := editview.editor_max_scroll_x(editor); range > 0 {
        content_w = it.rect.w + range
    }
    ui.leaf({key = "content", props = {w = ui.Px(content_w), h = ui.Px(f32(len(rows)) * line_h)}})

    first := clamp(int(editor.scroll_y / line_h), 0, len(rows) - 1)
    last  := clamp(first + int(it.rect.h / line_h) + 2, first, len(rows))

    thor_paint_gutter(thor, editor, it, rows, first, last, line_h)

    // The text column clips, so text scrolled sideways does not draw over the
    // gutter. Everything below is in its coordinates.
    ui.begin(
        {
            key = "text",
            flags = {.Clip},
            props = {position = .Absolute, inset = {editor.gutter_width, 0, 0, 0}, w = ui.Px(max(it.rect.w - editor.gutter_width, 0)), h = ui.Px(it.rect.h)},
        },
    )
    text_x := editview.TEXT_PAD_LEFT - editor.scroll_x

    thor_paint_indent_guides(thor, editor, text, rows, first, last, line_h, text_x)
    thor_paint_occurrences(thor, editor, text, rows, first, last, line_h, text_x)
    thor_paint_links(thor, editor, text, rows, first, last, line_h, text_x)
    thor_paint_find_matches(thor, editor, text, rows, first, last, line_h, text_x)
    thor_paint_selections(thor, editor, text, rows, first, last, line_h, text_x)
    thor_paint_diagnostics(thor, editor, text, rows, first, last, line_h, text_x)

    for index in first ..< last {
        if rows[index].lens {
            thor_paint_lens_row(thor, editor, rows[index], f32(index) * line_h - editor.scroll_y, text_x)
            continue
        }
        if rows[index].spacer {
            continue
        }
        row := rows[index]
        if row.end > len(text) || row.start > row.end {
            break
        }
        row_text := text[row.start:row.end]
        buffer: [editview.MAX_ROW_SWATCHES]editview.Row_Swatch
        swatches := thor_row_swatches(row_text, buffer[:])
        spans    := thor_row_spans(editor, row_text, row.start, row.end, swatches)

        ui.push_id_int(i64(index))
        ui.leaf(
            {
                key = "row",
                text = row_text,
                spans = spans,
                props = {
                    position = .Absolute,
                    inset = {text_x, f32(index) * line_h - editor.scroll_y, 0, 0},
                    w = ui.FIT,
                    h = ui.Px(line_h),
                    color = thor.theme.foreground,
                    font = thor.font_mono,
                    font_size = f32(editor.font_size),
                    text_wrap = .None,
                    tab_size = thor_tab_px(thor, editor),
                },
            },
        )
        ui.pop_id()

        row_y := f32(index) * line_h - editor.scroll_y
        for swatch in swatches {
            gap_end := text_x + thor_row_x(editor, text, row.start, row.end, row.start + swatch.anchor, spans)
            thor_paint_swatch(editor, swatch.color, gap_end, row_y)
        }

        thor_paint_row_inlays(thor, editor, text, row, swatches, spans, text_x, row_y)
        if editor.show_whitespace {
            thor_paint_row_whitespace(thor, editor, text, row, spans, text_x, row_y)
        }
        thor_paint_row_link(thor, editor, text, row, spans, text_x, row_y, link_lo, link_hi)
        thor_paint_row_snippet_stops(thor, editor, text, row, spans, text_x, row_y)

        // On the last visual row of a collapsed start line, a pill stands in for
        // the hidden body.
        if row.line in editor.folded {
            if _, foldable := editor.foldable[row.line]; foldable {
                tail := index + 1 >= len(rows) || rows[index + 1].line != row.line
                if tail {
                    x := text_x + thor_row_x(editor, text, row.start, row.end, row.end, spans)
                    thor_paint_fold_marker(thor, editor, x, row_y)
                }
            }
        }
    }

    thor_paint_carets(thor, editor, text, rows, first, last, line_h, text_x)
    ui.end()
    if pane >= 0 && thor.peek.open && thor.peek.pane == pane {
        thor_peek_view(thor, editor, it.rect)
    }
    thor_editor_overlays(thor, editor)
}

// The "…" pill that stands in for a collapsed region, just past the end of the
// fold's start-line text.
@(private = "file")
thor_paint_fold_marker :: proc(thor: ^Thor, editor: ^editview.Editor, x, row_y: f32) {
    size   := f32(editor.font_size)
    radius := max(size * 0.09, 1.5)
    gap    := radius * 3
    box_x  := x + 8
    top    := row_y + render.half_leading(size)
    ui.paint_rect({box_x - 5, top + size * 0.15, gap * 2 + 10, size * 0.7}, thor.theme.selection_background, ui.rad(size * 0.35), true)
    cy := top + size * 0.5
    for i in 0 ..< 3 {
        ui.paint_rect({box_x + f32(i) * gap - radius, cy - radius, radius * 2, radius * 2}, thor.theme.disabled, ui.rad(radius), true)
    }
}

// Turns one pane's frame interaction into editview intents. Positions are in
// screen space, which is what the editor works in.
@(private = "file")
thor_editor_intents :: proc(thor: ^Thor, editor: ^editview.Editor, it: ui.Interaction) {
    now := platform.time()

    if it.hover_exited {
        editview.editor_leave(editor)
    } else if it.hovered {
        editview.editor_hover(editor, ui.mouse_pos(), ui.mods(), now)
    }
    if it.wheel.y != 0 {
        // Loom counts a wheel down as positive; the editor scrolls by lines.
        editview.editor_wheel(editor, ui.mouse_pos(), -it.wheel.y, ui.mods(), now)
    }
    if it.wheel.x != 0 {
        editview.editor_wheel_x(editor, -it.wheel.x)
    }
    if it.pressed {
        editview.editor_press(editor, ui.mouse_pos(), .Left, ui.mods(), max(it.press_count, 1))
    }
    if it.right_clicked {
        editview.editor_press(editor, ui.mouse_pos(), .Right, ui.mods(), 1)
    }
    if it.dragging {
        editview.editor_drag(editor, ui.mouse_pos())
    }
    if it.released {
        editview.editor_release(editor)
    }

    if !it.focused {
        return
    }
    for &event in ui.keys() {
        if event.consumed {
            continue
        }
        if editview.editor_key(editor, event) {
            event.consumed = true
        }
    }
    for r in ui.typed_text() {
        editview.editor_text(editor, r, ui.mods())
    }
}

// Index of the first span that ends after `offset`. The spans ascend and do not overlap.
@(private = "file")
thor_first_span_after :: proc(spans: []editview.Highlight_Span, offset: int) -> int {
    lo, hi := 0, len(spans)
    for lo < hi {
        mid := (lo + hi) / 2
        if spans[mid].end <= offset {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return lo
}

// The syntax spans that fall inside one row, rebased to the row's first byte,
// with the gaps of hex swatches and inlay hints merged in as a span `lead`. A
// highlight that covers an anchor is split there, and an anchor no highlight
// covers rides on a zero-length span, so the run builder stops at every gap.
thor_row_spans :: proc(editor: ^editview.Editor, row_text: string, start, end: int, swatches: []editview.Row_Swatch) -> []ui.Text_Span {
    if end <= start {
        return nil
    }
    gaps := thor_row_gaps(editor, start, end, swatches)
    out  := make([dynamic]ui.Text_Span, 0, 16, context.temp_allocator)

    at := 0
    take_lead :: proc(gaps: []Row_Gap, at: ^int, anchor: int) -> f32 {
        if at^ < len(gaps) && gaps[at^].anchor == anchor {
            at^ += 1
            return gaps[at^ - 1].width
        }
        return 0
    }

    for h in editor.highlights[thor_first_span_after(editor.highlights[:], start):] {
        if h.start >= end {
            break
        }
        lo := max(h.start, start) - start
        hi := min(h.end, end) - start

        // Anchors before this highlight carry their gap on their own.
        for at < len(gaps) && gaps[at].anchor < lo {
            append(&out, ui.Text_Span{start = gaps[at].anchor, end = gaps[at].anchor, lead = gaps[at].width})
            at += 1
        }

        piece := lo
        lead  := take_lead(gaps, &at, lo)
        for at < len(gaps) && gaps[at].anchor < hi {
            append(&out, ui.Text_Span{start = piece, end = gaps[at].anchor, color = h.color, lead = lead})
            piece = gaps[at].anchor
            lead = gaps[at].width
            at += 1
        }
        append(&out, ui.Text_Span{start = piece, end = hi, color = h.color, lead = lead})
    }

    for ; at < len(gaps); at += 1 {
        append(&out, ui.Text_Span{start = gaps[at].anchor, end = gaps[at].anchor, lead = gaps[at].width})
    }
    if len(out) == 0 {
        return nil
    }
    return out[:]
}

// A gap in a row's laid-out text, at a row-relative byte.
Row_Gap :: struct {
    anchor: int,
    width:  f32,
}

// The swatch and inlay gaps of the row [start, end), one per anchor, ascending. Temp-allocated.
@(private)
thor_row_gaps :: proc(editor: ^editview.Editor, start, end: int, swatches: []editview.Row_Swatch) -> []Row_Gap {
    inlays: []editview.Inlay
    if len(editor.inlays) > 0 && editor.state != nil {
        inlays = editview.editor_row_inlays(editor, textedit.text(editor.state), start, end)
    }
    if len(swatches) == 0 && len(inlays) == 0 {
        return nil
    }
    gaps := make([dynamic]Row_Gap, 0, len(swatches) + len(inlays), context.temp_allocator)
    span := editview.editor_swatch_span(editor)
    i, j := 0, 0
    for i < len(swatches) || j < len(inlays) {
        gap: Row_Gap
        if j >= len(inlays) || i < len(swatches) && swatches[i].anchor <= inlays[j].offset - start {
            gap = {swatches[i].anchor, span}
            i += 1
        } else {
            gap = {inlays[j].offset - start, editview.editor_inlay_width(editor, inlays[j])}
            j += 1
        }
        if n := len(gaps); n > 0 && gaps[n - 1].anchor == gap.anchor {
            gaps[n - 1].width += gap.width
        } else {
            append(&gaps, gap)
        }
    }
    return gaps[:]
}

// Paints the inlay hints of one row: a pill with its label at the left of its gap.
@(private = "file")
thor_paint_row_inlays :: proc(
    thor: ^Thor,
    editor: ^editview.Editor,
    text: string,
    row: editview.Visual_Row,
    swatches: []editview.Row_Swatch,
    spans: []ui.Text_Span,
    text_x, row_y: f32,
) {
    inlays := editview.editor_row_inlays(editor, text, row.start, row.end)
    if len(inlays) == 0 {
        return
    }
    size   := f32(editview.editor_inlay_font_size(editor))
    line_h := f32(font.line_height(editor.font_size))
    i      := 0
    for i < len(inlays) {
        anchor := inlays[i].offset
        // The gap closes at the anchor; the swatch sits at its right end, the inlays before it.
        total: f32
        for k := i; k < len(inlays) && inlays[k].offset == anchor; k += 1 {
            total += editview.editor_inlay_width(editor, inlays[k])
        }
        for swatch in swatches {
            if row.start + swatch.anchor == anchor {
                total += editview.editor_swatch_span(editor)
            }
        }
        x := text_x + thor_row_x(editor, text, row.start, row.end, anchor, spans) - total
        for ; i < len(inlays) && inlays[i].offset == anchor; i += 1 {
            inlay := inlays[i]
            width := editview.editor_inlay_width(editor, inlay)
            left  := x + (inlay.pad_left ? editview.INLAY_MARGIN : 0)
            pill  := width - (inlay.pad_left ? editview.INLAY_MARGIN : 0) - (inlay.pad_right ? editview.INLAY_MARGIN : 0)
            top   := row_y + (line_h - size - 4) * 0.5
            ui.paint_rect({left, top, pill, size + 4}, thor.theme.second_background, ui.rad(3), true)
            ui.push_id_int(i64(inlay.offset) * 4 + i64(i % 4))
            ui.leaf(
                {
                    key = "inlay",
                    text = inlay.label,
                    props = {
                        position = .Absolute,
                        inset = {left + editview.INLAY_PAD, row_y, 0, 0},
                        w = ui.FIT,
                        h = ui.Px(line_h),
                        color = thor.theme.comments_color,
                        font = thor.font_mono,
                        font_size = size,
                        text_wrap = .None,
                    },
                },
            )
            ui.pop_id()
            x += width
        }
    }
}

// Declares the reference count of a lens row, left-aligned with the line below it.
@(private = "file")
thor_paint_lens_row :: proc(thor: ^Thor, editor: ^editview.Editor, row: editview.Visual_Row, row_y, text_x: f32) {
    lens, ok := editview.editor_row_lens(editor, row)
    if !ok {
        return
    }
    ui.push_id_int(i64(row.line))
    ui.leaf(
        {
            key = "lens",
            text = lens.label,
            props = {
                position = .Absolute,
                inset = {text_x, row_y, 0, 0},
                w = ui.FIT,
                h = ui.Px(f32(font.line_height(editor.font_size))),
                color = thor.theme.comments_color,
                font = thor.font_mono,
                font_size = f32(editview.editor_inlay_font_size(editor)),
                text_wrap = .None,
            },
        },
    )
    ui.pop_id()
}

// The swatches of one row, scanned into `out` and returned as the prefix used.
thor_row_swatches :: proc(row_text: string, out: []editview.Row_Swatch) -> []editview.Row_Swatch {
    return out[:editview.editor_scan_swatches(row_text, out)]
}

// The filled square inside a swatch's reserved gap. `x` is the pen the gap
// closes at, which is what the spans put the following text at.
@(private = "file")
thor_paint_swatch :: proc(editor: ^editview.Editor, color: ui.Color, x, row_y: f32) {
    size := f32(editor.font_size) * editview.SWATCH_SCALE
    left := x - size - editview.SWATCH_PAD
    top  := row_y + render.half_leading(f32(editor.font_size)) + (f32(editor.font_size) - size) * 0.5
    ui.paint_rect({left, top, size, size}, color, {}, true)
    ui.paint_rect({left, top, size, 1}, {0, 0, 0, 140}, {}, true)
    ui.paint_rect({left, top + size - 1, size, 1}, {0, 0, 0, 140}, {}, true)
    ui.paint_rect({left, top, 1, size}, {0, 0, 0, 140}, {}, true)
    ui.paint_rect({left + size - 1, top, 1, size}, {0, 0, 0, 140}, {}, true)
}

@(private = "file")
thor_tab_px :: proc(thor: ^Thor, editor: ^editview.Editor) -> f32 {
    width := thor.config.general.tab_width
    if width <= 0 {
        width = 4
    }
    return f32(font.measure(" ", editor.font_size, "") * i32(width))
}

// A one-pixel guide at each indentation stop of every visible row, under the
// text. The stops are whole tab widths, so they line up with the tab grid.
@(private = "file")
thor_paint_indent_guides :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    if !editor.indent_guides {
        return
    }
    step := f32(font.measure(" ", editor.font_size, "")) * f32(textedit.tab_width(editor.state))
    if step <= 0 {
        return
    }
    for index in first ..< last {
        if rows[index].spacer {
            continue
        }
        stops := editview.editor_indent_stops(editor, text, rows[index].line)
        y     := f32(index) * line_h - editor.scroll_y
        for at in 0 ..< stops {
            ui.paint_rect({text_x + f32(at) * step, y, 1, line_h}, thor.theme.tree)
        }
    }
}

@(private = "file")
thor_paint_gutter :: proc(thor: ^Thor, editor: ^editview.Editor, pane: ui.Interaction, rows: []editview.Visual_Row, first, last: int, line_h: f32) {
    ui.paint_rect({0, 0, editor.gutter_width, pane.rect.h}, thor.theme.second_background)

    caret_line := textedit.state_line_index(editor.state, textedit.primary_cursor(editor.state).caret)

    // An expanded region shows its chevron only while the gutter is hovered; a
    // collapsed one always shows one, so a fold is never invisible.
    fold_x, fold_col := editview.editor_fold_col(editor)
    mouse            := ui.mouse_pos()
    gutter_hovered   := pane.hovered && fold_col > 0 && mouse.x >= pane.rect.x && mouse.x - pane.rect.x < editor.gutter_width

    for index in first ..< last {
        if rows[index].spacer {
            continue
        }
        row := rows[index]
        y   := f32(index) * line_h - editor.scroll_y

        // Diff bar at the outer edge: full height for an added or a modified
        // line, a short strip at the top edge for a deletion, which owns no line.
        if row.line >= 0 && row.line < len(editor.diff_lines) {
            switch editor.diff_lines[row.line] {
            case .Added:
                ui.paint_rect({0, y, 3, line_h}, thor.theme.success_color)
            case .Modified:
                ui.paint_rect({0, y, 3, line_h}, thor.theme.info_color)
            case .Deleted:
                ui.paint_rect({0, y, 6, 4}, thor.theme.danger_color)
            case .None:
            }
        }

        if !row.first {
            continue
        }

        if _, foldable := editor.foldable[row.line]; foldable && fold_col > 0 {
            folded := row.line in editor.folded
            if folded || gutter_hovered {
                thor_paint_fold_chevron(thor, editor, fold_x, fold_col, y, folded)
            }
        }

        if severity, has := editview.editor_line_diagnostic(editor, row.line); has {
            color := editview.editor_severity_color(editor, severity)
            ui.paint_rect({3, y + line_h * 0.5 - 3, 6, 6}, color, ui.rad(3), true)
        }

        on    := row.line == caret_line
        // Relative numbering counts from the caret line, which still shows its
        // own number; absolute numbering counts every line from 1.
        shown := row.line + 1
        if editor.relative_lines && !on {
            shown = abs(row.line - caret_line)
        }
        label := fmt.tprintf("%d", shown)
        width := f32(font.measure(label, editor.font_size, ""))

        ui.push_id_int(i64(index))
        ui.leaf({key = "ln", text = label, props = {
            position = .Absolute,
            // Right-aligned against the gutter's inner edge.
            inset = {editor.gutter_width - editview.GUTTER_PAD_RIGHT - width, y, 0, 0},
            w = ui.FIT,
            h = ui.Px(line_h),
            color = on ? thor.theme.foreground : thor.theme.disabled,
            font = thor.font_mono,
            font_size = f32(editor.font_size),
            text_wrap = .None,
        }})
        ui.pop_id()
    }
}

// A triangle centred in the fold column: pointing right at the hidden body when
// the region is collapsed, down over the body it can hide when it is expanded.
@(private = "file")
thor_paint_fold_chevron :: proc(thor: ^Thor, editor: ^editview.Editor, col_x, col_w, row_y: f32, folded: bool) {
    cx := col_x + col_w * 0.5
    cy := row_y + render.half_leading(f32(editor.font_size)) + f32(editor.font_size) * 0.5
    s  := f32(editor.font_size) * 0.3
    points: [3]ui.Vec2
    if folded {
        points = {{cx - s * 0.5, cy - s}, {cx - s * 0.5, cy + s}, {cx + s * 0.7, cy}}
    } else {
        points = {{cx - s, cy - s * 0.5}, {cx, cy + s * 0.7}, {cx + s, cy - s * 0.5}}
    }
    ui.paint_poly(points[:], thor.theme.disabled)
}

// A squiggle under the part of every diagnostic range that falls on a visible
// row. The x of a byte matches the caret maths, so it tracks the glyphs.
@(private = "file")
thor_paint_diagnostics :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    if len(editor.diagnostics) == 0 {
        return
    }
    for index in first ..< last {
        if rows[index].spacer {
            continue
        }
        row := rows[index]
        // Seated just under the glyph box, which sits half a leading down the row.
        y   := f32(index) * line_h - editor.scroll_y + render.half_leading(f32(editor.font_size)) + f32(editor.font_size) - 1
        for d in editor.diagnostics {
            lo := max(d.start, row.start)
            hi := min(d.end, row.end)
            if lo >= hi {
                continue
            }
            x0    := text_x + thor_row_x(editor, text, row.start, row.end, lo)
            x1    := text_x + thor_row_x(editor, text, row.start, row.end, hi)
            color := editview.editor_severity_color(editor, d.severity)
            if d.severity == .Hint {
                color.a /= 2
            }
            thor_paint_squiggle(x0, x1, y, color)
        }
    }
}

// A triangle wave from x0 to x1 along `y`.
@(private = "file")
thor_paint_squiggle :: proc(x0, x1, y: f32, color: ui.Color) {
    AMPLITUDE :: f32(2)
    STEP      :: f32(2)
    previous := ui.Vec2{x0, y}
    x        := x0
    up       := true
    for x < x1 {
        next_x := min(x + STEP, x1)
        next_y := up ? y - AMPLITUDE : y
        ui.paint_line(previous, {next_x, next_y}, 1, color)
        previous = {next_x, next_y}
        x = next_x
        up = !up
    }
}

@(private = "file")
thor_paint_selections :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    for cursor in editor.state.cursors {
        lo, hi := cursor.anchor, cursor.caret
        if lo > hi {
            lo, hi = hi, lo
        }
        if lo == hi {
            continue
        }
        for index in first ..< last {
            if rows[index].spacer {
                continue
            }
            row := rows[index]
            a   := max(lo, row.start)
            b   := min(hi, row.end)
            if b <= a {
                continue
            }
            x0 := thor_row_x(editor, text, row.start, row.end, a)
            x1 := thor_row_x(editor, text, row.start, row.end, b)
            ui.paint_rect({text_x + x0, f32(index) * line_h - editor.scroll_y, max(x1 - x0, 2), line_h}, thor.theme.selection_background)
        }
    }
}

// Marks the uses of the symbol at the caret: a faint fill, and an accent underline on a write.
@(private = "file")
thor_paint_occurrences :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    if len(editor.occurrences) == 0 {
        return
    }
    fill := thor.theme.selection_background
    fill.a /= 2
    for occ in editor.occurrences {
        for index in first ..< last {
            if rows[index].spacer {
                continue
            }
            row := rows[index]
            a   := max(occ.start, row.start)
            b   := min(occ.end, row.end)
            if b <= a {
                continue
            }
            x0 := thor_row_x(editor, text, row.start, row.end, a)
            x1 := thor_row_x(editor, text, row.start, row.end, b)
            y  := f32(index) * line_h - editor.scroll_y
            ui.paint_rect({text_x + x0, y, max(x1 - x0, 2), line_h}, fill)
            if occ.write {
                ui.paint_rect({text_x + x0, y + line_h - 1, max(x1 - x0, 2), 1}, thor.theme.accent_color)
            }
        }
    }
}

// Marks the find bar's matches in the pane it searches, and outlines the current one.
@(private = "file")
thor_paint_find_matches :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    f := &thor.find
    if !thor.find_open || f.editor != editor || len(f.matches) == 0 || first >= last {
        return
    }
    if f.match_state != editor.state || f.match_rev != editor.state.revision {
        return
    }
    lo_byte, hi_byte := rows[first].start, rows[last - 1].end
    // The matches are in byte order: the first one that can be visible is found by bisection.
    lo, hi := 0, len(f.matches)
    for lo < hi {
        mid := (lo + hi) / 2
        if f.matches[mid].end < lo_byte {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    fill := thor.theme.selection_background
    fill.a /= 2
    for i in lo ..< len(f.matches) {
        m := f.matches[i]
        if m.start > hi_byte {
            break
        }
        for index in first ..< last {
            if rows[index].spacer {
                continue
            }
            row := rows[index]
            a   := max(m.start, row.start)
            b   := min(m.end, row.end)
            if b <= a {
                continue
            }
            x0 := thor_row_x(editor, text, row.start, row.end, a)
            x1 := thor_row_x(editor, text, row.start, row.end, b)
            r  := ui.Rect{text_x + x0, f32(index) * line_h - editor.scroll_y, max(x1 - x0, 2), line_h}
            ui.paint_rect(r, fill)
            if i == f.current {
                accent := thor.theme.accent_color
                ui.paint_rect({r.x, r.y, r.w, 1}, accent)
                ui.paint_rect({r.x, r.y + r.h - 1, r.w, 1}, accent)
                ui.paint_rect({r.x, r.y, 1, r.h}, accent)
                ui.paint_rect({r.x + r.w - 1, r.y, 1, r.h}, accent)
            }
        }
    }
}

@(private = "file")
thor_paint_carets :: proc(thor: ^Thor, editor: ^editview.Editor, text: string, rows: []editview.Visual_Row, first, last: int, line_h, text_x: f32) {
    if !editor.focused {
        return
    }
    for cursor in editor.state.cursors {
        for index in first ..< last {
            if rows[index].spacer {
                continue
            }
            row := rows[index]
            if cursor.caret < row.start || cursor.caret > row.end {
                continue
            }
            if cursor.caret == row.end && editview.editor_row_continues(editor, index) {
                continue // a wrap point shows on the row it starts
            }
            x := thor_row_x(editor, text, row.start, row.end, cursor.caret)
            ui.paint_rect(
                {text_x + x, f32(index) * line_h - editor.scroll_y + render.half_leading(f32(editor.font_size)), 2, f32(editor.font_size)},
                thor.theme.accent_color,
                {},
                true,
            )
            break
        }
    }
}

// Pen x of byte `at` inside the row [row_start, row_end), including the gaps the
// row's swatches reserve before it — the same gaps the row's spans put in the
// laid-out text, so a caret, a selection and a squiggle all land on the glyphs.
// A caller that already built the spans passes them instead of a second scan.
@(private)
thor_row_x :: proc(editor: ^editview.Editor, text: string, row_start, row_end, at: int, spans: []ui.Text_Span = nil) -> f32 {
    rel := clamp(at - row_start, 0, max(row_end - row_start, 0))
    lead: f32
    if spans != nil {
        lead = ui.span_lead_before(spans, rel)
    } else if row_start < row_end && row_end <= len(text) {
        buffer: [editview.MAX_ROW_SWATCHES]editview.Row_Swatch
        swatches := thor_row_swatches(text[row_start:row_end], buffer[:])
        for swatch in swatches {
            if swatch.anchor <= rel {
                lead += editview.editor_swatch_span(editor)
            }
        }
    }
    if spans == nil && row_end <= len(text) {
        lead += editview.editor_inlay_lead(editor, text, row_start, row_end, at)
    }
    if at <= row_start || row_start >= len(text) || at > len(text) {
        return lead
    }
    return f32(font.measure(text[row_start:at], editor.font_size, "")) + lead
}

// Radians per second of the busy segment's alpha pulse.
@(private = "file")
BUSY_PULSE_RATE :: 4.0

// One status segment: an optional icon, a label, and the hover explanation the
// terse label needs. A clickable segment lights up under the pointer to say so.
@(private = "file")
thor_status_segment :: proc(thor: ^Thor, key, icon, text: string, color: ui.Color, tip := "", clickable := false) -> ui.Interaction {
    // Hoverable, not clickable: a segment that only explains itself still has
    // to be hit-tested, or the tip never comes up.
    e := ui.Element{key = key, flags = {.Hoverable}, props = {h = ui.Grow(1), dir = .Row, align = .Center, gap = tk_gap(.XS, .None), color = color}}
    if clickable {
        e.flags = {.Clickable}
        e.props.cursor = .Pointer
        e.props.pad = tk_pad(.S, .None)
        e.hover = {bg = thor.theme.buttons}
        e = thor_control(thor, e)
    }

    it := ui.begin(e)
    if icon != "" {
        thor_icon_label(thor, icon, color, 16)
    }
    if text != "" {
        ui.label(text, {key = "text", props = {text_wrap = .None}})
    }
    ui.end()
    thor_tip(thor, it.id, tip)
    return it
}

@(private = "file")
thor_statusbar :: proc(thor: ^Thor) {
    info := thor_status_info(thor)
    text := thor.theme.foreground
    dim  := thor.theme.muted_color

    bar := ui.scope(
        {
            key = "statusbar",
            flags = {.Clip},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Bar)),
                dir = .Row,
                align = .Stretch,
                gap = tk_gap(.XL, .None),
                pad = tk_pad(.L, .None),
                bg = thor.theme.second_background,
                color = dim,
            },
        },
    )
    thor.region_rects[.Statusbar] = bar.rect

    // The way back for a panel closed from its dock tab. The welcome page has no
    // dock, so it shows neither.
    if thor.workspace_dir != "" {
        if !signal_get(&thor.explorer_visible) {
            it := thor_status_segment(thor, "show-explorer", "layout-sidebar-left-expand", "", dim, clickable = true)
            thor_tip(thor, it.id, "Show explorer", thor_action_shortcut(thor, "toggle_explorer"))
            if it.clicked {
                thor_toggle_explorer(thor)
            }
        }
        if !signal_get(&thor.console_visible) {
            it := thor_status_segment(thor, "show-console", "layout-bottombar-expand", "", dim, clickable = true)
            thor_tip(thor, it.id, "Show terminal", thor_action_shortcut(thor, "toggle_console"))
            if it.clicked {
                thor_toggle_console(thor)
            }
        }
    }

    if info.branch != "" {
        thor_status_segment(thor, "branch", "git-branch", info.branch, text, "Git branch of the workspace")
    }
    if info.file_open {
        path := info.file_path != "" ? info.file_path : info.file_name
        thor_status_segment(thor, "file", "file", info.file_name, text, path)

        switch {
        case info.read_only:
            thor_status_segment(thor, "save", "lock", "Read-only", dim, "The hex view shows the bytes and does not edit them")
        case info.saving:
            thor_status_segment(thor, "save", "device-floppy", "Saving...", dim, "The file is being written to disk")
        case info.modified:
            thor_status_segment(thor, "save", "point", "Unsaved", dim, "The file has changes that are not saved")
        case:
            thor_status_segment(thor, "save", "circle-check", "Saved", dim, "The file agrees with the copy on disk")
        }
    }

    // Analyzer work in flight. The icon pulses, so it reads as ongoing without
    // a rotating spinner.
    if info.busy {
        pulse := setting.reduce_motion(&thor.config) ? 1 : 0.5 + 0.5 * math.sin(f32(platform.time()) * BUSY_PULSE_RATE)
        color := dim
        color[3] = u8(140 + 115 * pulse)
        thor_status_segment(thor, "busy", "loader-2", info.busy_message, color, "Language intelligence is working on this file")
    }

    // The relative-line jump being typed, so the count reads back before it runs.
    if info.jump_active {
        jump := fmt.tprintf("Jump %d %s", info.jump_count, info.jump_up ? "up" : "down")
        thor_status_segment(thor, "jump", "", jump, thor.theme.accent_color, "The relative jump you are typing. Enter runs it")
    }

    // The chord prefix waiting for the second key of a two-step bind.
    if thor.chord_pending.key != .None {
        lead  := setting.Keybind{key = thor.chord_pending.key, mods = thor.chord_pending.mods}
        label := fmt.tprintf("%s …", setting.keybind_to_string(lead, context.temp_allocator))
        thor_status_segment(thor, "chord", "", label, thor.theme.accent_color, "Press the second key of a two-step shortcut. Esc cancels")
    }

    // Transient notice; errors in red, everything else accented, so it stands
    // out against the segments.
    if info.message != "" {
        color := info.is_error ? thor.theme.danger_color : thor.theme.accent_color
        thor_status_segment(thor, "message", "", info.message, color)
    }

    ui.spacer()

    if !info.file_open {
        return
    }
    if info.read_only {
        thor_status_segment(thor, "hex", "binary", "Hex", dim, "The file is not text, so it shows as bytes")
        return
    }

    thor_status_segment(thor, "caret", "", fmt.tprintf("Ln %d, Col %d", info.line, info.column), text, "Line and column of the caret")
    if info.zoom > 0 {
        thor_status_segment(thor, "zoom", "", fmt.tprintf("%d%%", info.zoom), dim, "Editor zoom, against the font size in the settings")
    }
    if info.line_ending != "" {
        eol := thor_status_segment(thor, "eol", "", info.line_ending, dim, "Line endings on disk. Click to change them", clickable = true)
        if eol.clicked {
            thor_toggle_line_ending(thor)
        }
    }
    if info.encoding != "" {
        thor_status_segment(thor, "encoding", "", info.encoding, dim, "Text encoding of the file on disk")
    }
    if info.indent_width > 0 {
        label := info.indent_spaces ? "Spaces" : "Tab size"
        thor_status_segment(thor, "indent", "", fmt.tprintf("%s: %d", label, info.indent_width), dim, "Indentation the file is written with")
    }
    if info.build_target != "" {
        target_seg := thor_status_segment(
            thor,
            "target",
            "",
            info.build_target,
            info.own_target ? text : dim,
            "Build target the Odin analyzer checks this file for. Click to change it",
            clickable = true,
        )
        if target_seg.clicked {
            thor_note_action(thor, "select_build_target")
            thor_cmd_select_build_target(thor)
        }
    }
    if info.language != "" {
        lang_seg := thor_status_segment(
            thor,
            "lang",
            "",
            info.language,
            text,
            "Language of the file, and the syntax it colors with. Click to change it",
            clickable = true,
        )
        if lang_seg.clicked {
            thor_cmd_change_language(thor)
        }
    }
}

// Runs the global key hook over the frame's key stream, before the tree, so a
// chord wins over whatever holds the focus. A taken event is consumed, which
// hides it from the pane and every widget below.
@(private = "file")
thor_frame_shortcuts :: proc(thor: ^Thor) {
    for &event in ui.keys() {
        if event.consumed {
            continue
        }
        if thor_global_key(thor, event) {
            event.consumed = true
        }
    }
}
