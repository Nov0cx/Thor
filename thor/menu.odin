// The popup menu shared by the titlebar dropdowns and every context menu. An
// opener fills the item list and names an anchor; `thor_menu_view` declares it
// until a pick, an outside click or Escape closes it.
package thor

import ui "../vendor/loom/loom"

MENU_MIN_W :: f32(180)

// One row. `title`, `shortcut` and `action` are borrowed: every opener passes a
// literal, and the list is rebuilt on the next open. `action` is the keybinds
// name the row's chord comes from; the view resolves it, since a chord string
// answers from the temp allocator and an item outlives the frame.
Menu_Item :: struct {
    title:     string,
    shortcut:  string,
    action:    string,
    run:       proc(data: rawptr),
    data:      rawptr,
    enabled:   bool,
    separator: bool,
    submenu:   []Menu_Item, // borrowed; a row with children opens a flyout
}

Menu :: struct {
    items:         [dynamic]Menu_Item,
    anchor:        ui.Vec2,
    // The control the menu drops from; a zero rect for a menu at a point.
    from:          ui.Rect,
    // Box size of the last frame, zero until the first layout.
    size:          ui.Vec2,
    // Pane key the focus goes back to when the menu closes.
    return_focus:  string,
    // The box takes the focus on the next frame, so no pane reads keys under it.
    focus_pending: bool,
    // Row whose flyout is open, -1 for none.
    sub_open:      int,
    // Rect of that row, the flyout anchor.
    sub_from:      ui.Rect,
    // Flyout size of the last frame, zero until the first layout.
    sub_size:      ui.Vec2,
}

thor_menu_init :: proc(thor: ^Thor) {
    thor.menu.items = make([dynamic]Menu_Item)
}

thor_menu_destroy :: proc(thor: ^Thor) {
    delete(thor.menu.items)
}

thor_menu_clear :: proc(thor: ^Thor) {
    clear(&thor.menu.items)
}

thor_menu_add :: proc(thor: ^Thor, title: string, run: proc(data: rawptr), data: rawptr, enabled := true, action := "", shortcut := "") {
    append(&thor.menu.items, Menu_Item{title = title, shortcut = shortcut, action = action, run = run, data = data, enabled = enabled})
}

// Adds a row that opens `items` in a flyout. `items` is borrowed and must live while the menu is open.
thor_menu_add_submenu :: proc(thor: ^Thor, title: string, items: []Menu_Item, enabled := true) {
    append(&thor.menu.items, Menu_Item{title = title, submenu = items, enabled = enabled})
}

thor_menu_add_separator :: proc(thor: ^Thor) {
    append(&thor.menu.items, Menu_Item{separator = true})
}

// Shows the filled list with its top left corner at `position`. A menu that
// flips at the window edge does not cover `from`, the control it drops from.
thor_menu_open :: proc(thor: ^Thor, position: ui.Vec2, from := ui.Rect{}) {
    if !thor.menu_open {
        thor.menu.return_focus = thor.focus_owner
    }
    thor.menu.anchor = position
    thor.menu.from = from
    thor.menu.size = {}
    thor.menu.sub_open = -1
    thor.menu.sub_size = {}
    thor.menu.focus_pending = true
    thor.menu_open = true
}

thor_menu_close :: proc(thor: ^Thor) {
    if !thor.menu_open {
        return
    }
    thor.menu_open = false
    if thor.menu.return_focus != "" {
        thor.focus_request = thor.menu.return_focus
    }
}

thor_menu_is_open :: proc(thor: ^Thor) -> bool {
    return thor.menu_open
}

thor_menu_view :: proc(thor: ^Thor) {
    if !thor.menu_open {
        return
    }
    m := &thor.menu

    if ui.take_key(.Escape) {
        if m.sub_open >= 0 {
            m.sub_open = -1
        } else {
            thor_menu_close(thor)
        }
        return
    }
    if m.sub_open >= len(m.items) {
        m.sub_open = -1
    }

    // The backdrop catches a click anywhere else, which dismisses the menu.
    backdrop := ui.scope(
        {key = "menu-backdrop", flags = {.Floating, .Clickable}, props = {position = .Fixed, inset = {0, 0, 0, 0}, w = ui.Grow(1), h = ui.Grow(1), z = 500}},
    )

    // Kept inside the window: a menu near the right or bottom edge flips back.
    // The size is a frame behind, so the first frame draws at the anchor.
    vp := ui.viewport()
    x, y := m.anchor.x, m.anchor.y
    if m.size.x > 0 {
        has_from := m.from.w > 0 && m.from.h > 0
        if x + m.size.x > vp.x {
            x = has_from ? m.from.x + m.from.w - m.size.x : vp.x - m.size.x
            x = max(x, 0)
        }
        if y + m.size.y > vp.y {
            y = max((has_from ? m.from.y : m.anchor.y) - m.size.y, 0)
        }
    }
    picked: Menu_Item

    {
        box := ui.scope(
            {
                key = "menu-box",
                focus_scope = true,
                flags = {.Clickable, .Focusable},
                props = {
                    position = .Fixed,
                    inset = {l = x, t = y},
                    w = ui.FIT,
                    min_w = tk(MENU_MIN_W),
                    h = ui.FIT,
                    dir = .Column,
                    pad = tk_pad_all(.XS),
                    bg = thor.theme.second_background,
                    radius = tk_rad(.Popup),
                    border = {width = ui.all(1), color = thor.theme.border},
                    shadow = tk_shadow(thor, .Popup),
                },
            },
        )
        m.size = {box.rect.w, box.rect.h}
        if m.focus_pending {
            ui.set_focus(box.id)
            m.focus_pending = false
        }

        for item, i in m.items {
            ui.push_id_int(i64(i))
            row := menu_row(thor, item)
            if row.picked {
                picked = item
            }
            if item.submenu != nil && item.enabled && (row.hover_entered || row.clicked) {
                m.sub_open = i
                m.sub_from = row.rect
                m.sub_size = {}
            } else if row.hover_entered && !item.separator && m.sub_open != i {
                m.sub_open = -1
            }
            ui.pop_id()
        }
    }

    if m.sub_open >= 0 {
        if sub_picked, ok := menu_flyout(thor, m.items[m.sub_open].submenu, vp); ok {
            picked = sub_picked
        }
    }

    if picked.run != nil {
        thor_menu_close(thor)
        if picked.action != "" {
            thor_note_action(thor, picked.action)
        }
        picked.run(picked.data)
        return
    }
    if backdrop.clicked {
        thor_menu_close(thor)
    }
}

// The flyout of the open submenu row, beside it and kept inside the window.
@(private = "file")
menu_flyout :: proc(thor: ^Thor, items: []Menu_Item, vp: ui.Vec2) -> (picked: Menu_Item, ok: bool) {
    m    := &thor.menu
    from := m.sub_from
    x, y := from.x + from.w, from.y - f32(tk_sp(.XS))
    if m.sub_size.x > 0 {
        if x + m.sub_size.x > vp.x {
            x = max(from.x - m.sub_size.x, 0)
        }
        if y + m.sub_size.y > vp.y {
            y = max(vp.y - m.sub_size.y, 0)
        }
    }
    box := ui.scope(
        {
            key = "menu-flyout",
            flags = {.Clickable},
            props = {
                position = .Fixed,
                inset = {l = x, t = y},
                w = ui.FIT,
                min_w = tk(MENU_MIN_W),
                h = ui.FIT,
                dir = .Column,
                pad = tk_pad_all(.XS),
                bg = thor.theme.second_background,
                radius = tk_rad(.Popup),
                border = {width = ui.all(1), color = thor.theme.border},
                shadow = tk_shadow(thor, .Popup),
            },
        },
    )
    m.sub_size = {box.rect.w, box.rect.h}
    for item, i in items {
        ui.push_id_int(i64(i))
        if menu_row(thor, item).picked {
            picked, ok = item, true
        }
        ui.pop_id()
    }
    return
}

@(private = "file")
Menu_Row :: struct {
    picked:        bool,
    clicked:       bool,
    hover_entered: bool,
    rect:          ui.Rect,
}

// One row. A separator, a disabled row and a submenu row are never picked.
@(private = "file")
menu_row :: proc(thor: ^Thor, item: Menu_Item) -> Menu_Row {
    if item.separator {
        ui.leaf({key = "sep", props = {w = ui.Grow(1), h = ui.Px(1), margin = tk_pad(.S, .XS), bg = thor.theme.border}})
        return {}
    }

    it := ui.scope(
        {
            key = "item",
            flags = item.enabled ? {.Clickable} : {},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Row)),
                dir = .Row,
                align = .Center,
                gap = tk_gap(.XL, .None),
                pad = tk_pad(.M, .None),
                radius = tk_rad(.Control),
                bg = ui.Color{0, 0, 0, 0},
                cursor = item.enabled ? .Pointer : .Not_Allowed,
            },
            hover = {bg = item.enabled ? thor.theme.buttons : nil},
            transition = TK_ROW_FADE,
        },
    )
    ui.label(item.title, {key = "title", props = {w = ui.Grow(1), color = item.enabled ? thor.theme.foreground : thor.theme.disabled, text_wrap = .None}})
    chord := item.shortcut
    if item.submenu != nil {
        chord = "›"
    } else if chord == "" {
        chord = thor_action_shortcut(thor, item.action)
    }
    if chord != "" {
        ui.label(chord, {key = "sc", props = {color = thor.theme.muted_color, text_wrap = .None}})
    }
    return {picked = item.enabled && item.submenu == nil && it.clicked, clicked = it.clicked, hover_entered = it.hover_entered, rect = it.rect}
}
