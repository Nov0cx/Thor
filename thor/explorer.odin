// The file explorer: a lazily loaded directory tree with multi-selection,
// drag-to-move and git status tinting. State lives on `Thor`; `thor_explorer_view`
// declares the visible rows from it each frame.
package thor

import "core:os"
import "core:slice"
import "core:strings"

import "../atomicfile"
import "../prof"
import ui "../vendor/loom/loom"

// Width of the fold-chevron column, held open on every row.
EXPLORER_CHEVRON_W :: f32(16)
EXPLORER_ICON      :: f32(16)
// Width of the git status letter at the right edge of a file row.
EXPLORER_STATUS_W  :: f32(12)

Explorer_Node :: struct {
    name:        string, // owned
    path:        string, // owned, full path
    is_dir:      bool,
    expanded:    bool,
    loaded:      bool,           // directory contents read from disk
    load_failed: bool,           // the last read of this directory failed
    parent:      ^Explorer_Node, // nil for the root; used for keyboard navigation
    children:    [dynamic]^Explorer_Node,
}

@(private = "file")
Explorer_Row :: struct {
    node:  ^Explorer_Node,
    depth: int,
}

Explorer :: struct {
    root:             ^Explorer_Node,        // owned
    // Visible rows in draw order, kept between frames. Every change to the node
    // tree or its expanded set must set rows_dirty.
    rows:             [dynamic]Explorer_Row, // owned
    rows_dirty:       bool,
    selected_path:    string, // owned; the row the caret sits on
    // Full selection, always holding selected_path. Ctrl-click toggles a row in
    // or out, shift-click takes the range from select_anchor. Keys are owned.
    multi_selected:   map[string]bool,
    select_anchor:    string,          // owned; row a shift-click ranges from
    // Left-button drag-to-move. `sources` is filled on press and cleared on
    // release; `dragging` only flips once the press leaves the row it started on.
    drag_sources:     [dynamic]string, // owned
    dragging:         bool,
    drag_target:      string, // owned; "" when the hover is not a valid drop
    // Pressing inside a multi-selection keeps it whole so the group can be
    // dragged; a release without a drag collapses it to the pressed row.
    pending_collapse: string, // owned
    // Last frame's panel rect and the folder the hovered row drops into. A drop
    // from the shell lands after the frame that saw the cursor, so the answer is
    // read from here rather than hit-tested again.
    panel_rect:       ui.Rect,
    hover_dir:        string, // owned; "" when nothing is hovered
}

thor_explorer_init :: proc(thor: ^Thor, root_path: string) {
    prof.proc_scope()
    e := &thor.explorer
    e.rows = make([dynamic]Explorer_Row)
    e.multi_selected = make(map[string]bool)
    e.drag_sources = make([dynamic]string)
    explorer_make_root(e, root_path)
}

thor_explorer_destroy :: proc(thor: ^Thor) {
    e := &thor.explorer
    if e.root != nil {
        explorer_node_destroy(e.root)
        e.root = nil
    }
    delete(e.rows)
    explorer_clear_selection(e)
    delete(e.multi_selected)
    explorer_clear_drag_sources(e)
    delete(e.drag_sources)
    delete(e.selected_path)
    delete(e.select_anchor)
    delete(e.drag_target)
    delete(e.pending_collapse)
    delete(e.hover_dir)
}

// Repoints the tree at another directory: the old nodes, selection and scroll
// position go with the folder they belonged to.
thor_explorer_set_root :: proc(thor: ^Thor, root_path: string) {
    e := &thor.explorer
    if e.root != nil {
        explorer_node_destroy(e.root)
    }
    explorer_make_root(e, root_path)

    explorer_clear_selection(e)
    delete(e.selected_path)
    e.selected_path = ""
    delete(e.select_anchor)
    e.select_anchor = ""

    explorer_clear_drag_sources(e)
    delete(e.drag_target)
    e.drag_target = ""
    delete(e.pending_collapse)
    e.pending_collapse = ""
    e.dragging = false
    explorer_set_hover_dir(e, "")
}

// Re-reads the root level from disk, keeping the expansion state of
// subdirectories that still exist.
thor_explorer_refresh :: proc(thor: ^Thor) {
    e := &thor.explorer
    if e.root == nil {
        return
    }
    expanded := make(map[string]bool, context.temp_allocator)
    explorer_collect_expanded(e.root, &expanded)

    for child in e.root.children {
        explorer_node_destroy(child)
    }
    clear(&e.root.children)
    explorer_load_children(e.root)
    explorer_apply_expanded(e.root, &expanded)
    e.rows_dirty = true
    explorer_set_hover_dir(e, "")
}

// The explorer is not declared this frame: a drop cannot land in it.
thor_explorer_hidden :: proc(thor: ^Thor) {
    e := &thor.explorer
    e.panel_rect = {}
    explorer_set_hover_dir(e, "")
}

// Keeps an owned copy of `dir`, replacing the old one only when it changes.
@(private = "file")
explorer_set_hover_dir :: proc(e: ^Explorer, dir: string) {
    if dir == e.hover_dir {
        return
    }
    delete(e.hover_dir)
    e.hover_dir = dir == "" ? "" : strings.clone(dir)
}

// The rows currently selected, in a temporary slice by default.
thor_explorer_selection :: proc(thor: ^Thor, allocator := context.temp_allocator) -> []string {
    e     := &thor.explorer
    paths := make([dynamic]string, 0, len(e.multi_selected), allocator)
    for path in e.multi_selected {
        append(&paths, path)
    }
    return paths[:]
}

// The caret row, or "" when nothing is selected.
thor_explorer_selected :: proc(thor: ^Thor) -> string {
    return thor.explorer.selected_path
}

@(private = "file")
explorer_make_root :: proc(e: ^Explorer, root_path: string) {
    e.root = new(Explorer_Node)
    e.root.name = strings.clone(root_path)
    e.root.path = strings.clone(root_path)
    e.root.is_dir = true
    e.root.expanded = true
    explorer_load_children(e.root)
    e.rows_dirty = true
}

@(private = "file")
explorer_node_less :: proc(a, b: ^Explorer_Node) -> bool {
    if a.is_dir != b.is_dir {
        return a.is_dir
    }

    a_name := a.name
    b_name := b.name
    for len(a_name) > 0 && len(b_name) > 0 {
        a_byte := a_name[0]
        b_byte := b_name[0]
        if a_byte >= 'A' && a_byte <= 'Z' {
            a_byte += 32
        }
        if b_byte >= 'A' && b_byte <= 'Z' {
            b_byte += 32
        }
        if a_byte != b_byte {
            return a_byte < b_byte
        }
        a_name = a_name[1:]
        b_name = b_name[1:]
    }
    return len(a_name) < len(b_name)
}

@(private = "file")
explorer_load_children :: proc(node: ^Explorer_Node) {
    node.loaded = true
    node.load_failed = false

    handle, open_err := os.open(node.path)
    if open_err != nil {
        node.load_failed = true
        return
    }
    defer os.close(handle)

    infos, read_err := os.read_dir(handle, -1, context.temp_allocator)
    if read_err != nil {
        node.load_failed = true
        return
    }

    for info in infos {
        if info.name == ".git" || atomicfile.is_temp_name(info.name) {
            continue
        }
        child := new(Explorer_Node)
        child.name = strings.clone(info.name)
        child.path = strings.clone(info.fullpath)
        // A link or junction to a folder lists as one.
        child.is_dir = info.type == .Directory || (info.type == .Symlink && os.is_dir(info.fullpath))
        child.parent = node
        append(&node.children, child)
    }

    slice.sort_by(node.children[:], explorer_node_less)
}

@(private = "file")
explorer_node_destroy :: proc(node: ^Explorer_Node) {
    for child in node.children {
        explorer_node_destroy(child)
    }
    delete(node.children)
    delete(node.name)
    delete(node.path)
    free(node)
}

@(private = "file")
explorer_collect_expanded :: proc(node: ^Explorer_Node, expanded: ^map[string]bool) {
    for child in node.children {
        if child.is_dir && child.expanded {
            expanded[strings.clone(child.path, context.temp_allocator)] = true
            explorer_collect_expanded(child, expanded)
        }
    }
}

@(private = "file")
explorer_apply_expanded :: proc(node: ^Explorer_Node, expanded: ^map[string]bool) {
    for child in node.children {
        if child.is_dir && child.path in expanded {
            child.expanded = true
            if !child.loaded {
                explorer_load_children(child)
            }
            explorer_apply_expanded(child, expanded)
        }
    }
}

// The rows in draw order, borrowed and invalidated by the next expand, collapse
// or refresh. Rebuilds only when the row list is stale.
@(private = "file")
explorer_visible_rows :: proc(e: ^Explorer) -> []Explorer_Row {
    if e.root == nil {
        return nil
    }
    if e.rows_dirty {
        clear(&e.rows)
        explorer_collect_rows(e.root, 0, &e.rows)
        e.rows_dirty = false
    }
    return e.rows[:]
}

@(private = "file")
explorer_collect_rows :: proc(node: ^Explorer_Node, depth: int, rows: ^[dynamic]Explorer_Row) {
    for child in node.children {
        append(rows, Explorer_Row{node = child, depth = depth})
        if child.is_dir && child.expanded {
            explorer_collect_rows(child, depth + 1, rows)
        }
    }
}

// Opens or shuts a folder, reading it from disk on first open. The only way
// expansion changes, so the row list cannot go stale unnoticed.
@(private = "file")
explorer_set_expanded :: proc(e: ^Explorer, node: ^Explorer_Node, expanded: bool) {
    if node.expanded == expanded {
        return
    }
    node.expanded = expanded
    // A read that failed is retried on the next open: the folder may have been
    // locked, or gone, only for the moment.
    if expanded && (!node.loaded || node.load_failed) {
        explorer_load_children(node)
    }
    e.rows_dirty = true
}

@(private = "file")
explorer_clear_selection :: proc(e: ^Explorer) {
    for path in e.multi_selected {
        delete(path)
    }
    clear(&e.multi_selected)
}

@(private = "file")
explorer_add_selected :: proc(e: ^Explorer, path: string) {
    if path in e.multi_selected {
        return
    }
    e.multi_selected[strings.clone(path)] = true
}

@(private = "file")
explorer_remove_selected :: proc(e: ^Explorer, path: string) {
    // delete_key drops the entry but hands back nothing, so the owned key has to
    // be found by content before it can be freed.
    for key in e.multi_selected {
        if key == path {
            delete_key(&e.multi_selected, key)
            delete(key)
            return
        }
    }
}

// Replaces the selection with a single row; plain clicks and keyboard
// navigation both collapse the selection this way.
@(private = "file")
explorer_select_single :: proc(e: ^Explorer, path: string) {
    // Cloned up front: `path` may alias a string the clears below free.
    kept := strings.clone(path, context.temp_allocator)
    explorer_clear_selection(e)
    delete(e.selected_path)
    e.selected_path = strings.clone(kept)
    delete(e.select_anchor)
    e.select_anchor = strings.clone(kept)
    e.multi_selected[strings.clone(kept)] = true
}

// Ctrl-click: adds or removes one row, leaving the rest of the selection alone.
@(private = "file")
explorer_select_toggle :: proc(e: ^Explorer, path: string) {
    if path in e.multi_selected {
        explorer_remove_selected(e, path)
        if e.selected_path == path {
            delete(e.selected_path)
            e.selected_path = ""
            for remaining in e.multi_selected {
                e.selected_path = strings.clone(remaining)
                break
            }
        }
        return
    }
    explorer_add_selected(e, path)
    delete(e.selected_path)
    e.selected_path = strings.clone(path)
    delete(e.select_anchor)
    e.select_anchor = strings.clone(path)
}

// Shift-click: selects every visible row between the anchor and `path`, keeping
// the anchor so a second shift-click re-ranges from the same starting row.
@(private = "file")
explorer_select_range :: proc(e: ^Explorer, path: string) {
    rows := explorer_visible_rows(e)
    anchor_index, target_index := -1, -1
    for row, index in rows {
        if row.node.path == e.select_anchor {
            anchor_index = index
        }
        if row.node.path == path {
            target_index = index
        }
    }
    if target_index < 0 {
        return
    }
    if anchor_index < 0 {
        anchor_index = target_index
    }
    lo := min(anchor_index, target_index)
    hi := max(anchor_index, target_index)

    explorer_clear_selection(e)
    for index in lo ..= hi {
        explorer_add_selected(e, rows[index].node.path)
    }
    delete(e.selected_path)
    e.selected_path = strings.clone(path)
    if e.select_anchor == "" {
        e.select_anchor = strings.clone(path)
    }
}

@(private = "file")
explorer_clear_drag_sources :: proc(e: ^Explorer) {
    for path in e.drag_sources {
        delete(path)
    }
    clear(&e.drag_sources)
}

// True when `path` is `ancestor` itself or lives somewhere inside it.
// Case-insensitive on Windows, and it treats the two separators as equal since paths come
// straight from os.read_dir without being canonicalized.
explorer_path_within :: proc(path, ancestor: string) -> bool {
    if len(path) < len(ancestor) {
        return false
    }
    for i in 0 ..< len(ancestor) {
        pb := path[i]
        ab := ancestor[i]
        if pb == '/' {
            pb = '\\'
        }
        if ab == '/' {
            ab = '\\'
        }
        when ODIN_OS == .Windows {
            if pb >= 'A' && pb <= 'Z' {
                pb += 32
            }
            if ab >= 'A' && ab <= 'Z' {
                ab += 32
            }
        }
        if pb != ab {
            return false
        }
    }
    if len(path) == len(ancestor) {
        return true
    }
    next := path[len(ancestor)]
    return next == '/' || next == '\\'
}

// Folder a shell drop at `point` lands in, from the row the last frame hovered.
// False when the pointer is not over the panel.
thor_explorer_drop_target_at :: proc(thor: ^Thor, point: ui.Vec2) -> (string, bool) {
    e := &thor.explorer
    if !ui.rect_contains(e.panel_rect, point) {
        return "", false
    }
    if e.hover_dir != "" {
        return e.hover_dir, true
    }
    return e.root != nil ? e.root.path : "", e.root != nil
}

// Folder a drop on `node` would land in: the folder itself, or a file's parent.
@(private = "file")
explorer_drop_dir :: proc(e: ^Explorer, node: ^Explorer_Node) -> string {
    if node == nil {
        return e.root != nil ? e.root.path : ""
    }
    if node.is_dir {
        return node.path
    }
    if node.parent != nil {
        return node.parent.path
    }
    return e.root != nil ? e.root.path : ""
}

thor_explorer_view :: proc(thor: ^Thor) {
    e    := &thor.explorer
    rows := explorer_visible_rows(e)

    panel := ui.scope(
        {
            key = "explorer",
            flags = {.Clip, .Scroll_Y, .Clickable, .Focusable},
            props = {w = ui.Grow(1), h = ui.Grow(1), dir = .Column, bg = thor.theme.second_background},
        },
    )
    thor.region_rects[.Explorer] = panel.rect
    if panel.focused {
        thor.focus_owner = "explorer"
    }
    if thor.focus_request == "explorer" {
        ui.set_focus(panel.id)
        thor.focus_request = ""
    }

    if len(rows) == 0 {
        ui.label("No files", {key = "empty", props = {pad = tk_pad(.L, .M), color = thor.theme.muted_color}})
        if panel.right_clicked {
            explorer_right_click_root(thor)
        }
        return
    }

    // A drop lands where the pointer is, so the target is recomputed each frame
    // the drag runs and read once on the release.
    hovered: ^Explorer_Node
    released := false
    // Loom draws the scroll bar over the rows, so a row keeps clear of it.
    overflow := f32(len(rows)) * tk_h(.Row) > panel.rect.h

    {
        first, last := ui.virtual(len(rows), tk_h(.Row))
        defer ui.end_virtual()

        for index in first ..< last {
            row := rows[index]
            ui.push_id_int(i64(index))
            it := explorer_row(thor, row.node, row.depth, overflow)
            ui.pop_id()

            if it.hovered {
                hovered = row.node
            }
            if it.pressed {
                // A row is not focusable, so a press on one would drop the focus.
                ui.set_focus(panel.id)
                explorer_press(thor, row.node, ui.mods())
            }
            if it.dragging {
                e.dragging = true
            }
            if it.released {
                released = true
            }
            if it.right_clicked {
                explorer_right_click(thor, row.node)
            }
            if it.clicked {
                explorer_click(thor, row.node)
            }
        }
    }

    if panel.right_clicked {
        explorer_right_click_root(thor)
    }

    e.panel_rect = panel.rect
    explorer_set_hover_dir(e, hovered != nil ? explorer_drop_dir(e, hovered) : "")

    explorer_drag(thor, panel, hovered, released)
    if ui.focus_within(panel.node) {
        explorer_keys(thor)
    }
}

@(private = "file")
explorer_row :: proc(thor: ^Thor, node: ^Explorer_Node, depth: int, overflow: bool) -> ui.Interaction {
    e    := &thor.explorer
    on   := node.path in e.multi_selected
    drop := e.dragging && e.drag_target == node.path

    it := ui.scope(
        {
            key = "row",
            flags = {.Clickable, .Draggable, .Group},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Row)),
                dir = .Row,
                align = .Center,
                gap = tk_gap(.XS, .None),
                pad = {l = tk_sp(.S) + f32(depth) * tk_sp(.XL), r = tk_sp(.S) + (overflow ? ui.BAR_W : 0)},
                bg = on ? thor.theme.selection_background : ui.Color{0, 0, 0, 0},
                border = {width = ui.all(drop ? 1 : 0), color = thor.theme.accent_color},
                cursor = .Pointer,
            },
            hover = {bg = on ? thor.theme.selection_background : thor.theme.buttons},
            transition = TK_ROW_FADE,
        },
    )

    // One guide per level above this row, down the middle of that level's chevron
    // column, so a deep row reads back to the folder that holds it.
    for level in 0 ..< depth {
        x := tk_sp(.S) + f32(level) * tk_sp(.XL) + tk(EXPLORER_CHEVRON_W) * 0.5
        ui.paint_rect({x, 0, 1, tk_h(.Row)}, thor.theme.tree)
    }

    // The chevron column is reserved on a file row as well, so a file icon and a
    // folder icon sit at the same indent.
    ui.begin(
        {
            key = "chevron",
            props = {w = ui.Px(tk(EXPLORER_CHEVRON_W)), min_w = tk(EXPLORER_CHEVRON_W), h = ui.Px(tk_h(.Row)), justify = .Center, align = .Center},
        },
    )
    if node.is_dir {
        thor_icon_label(thor, node.expanded ? "chevron-down" : "chevron-right", thor.theme.muted_color)
    }
    ui.end()

    if node.is_dir {
        thor_icon_label(thor, node.expanded ? "folder-open" : "folder", thor.theme.accent_color, key = "folder", min_w = tk(EXPLORER_ICON))
    } else {
        // The icon carries the language's vendor colour; unknown types keep the
        // neutral one.
        tint := thor_file_icon_tint(node.name, thor.theme.muted_color)
        thor_icon_label(thor, thor_file_icon(node.name), tint, min_w = tk(EXPLORER_ICON))
    }

    status := thor_tree_git_status(thor, node.path, node.is_dir)
    color  := node.is_dir ? thor.theme.foreground : thor.theme.primary_text_color
    if node.load_failed {
        color = thor.theme.danger_color
    } else if status != .None {
        color = explorer_status_color(thor, status)
    }

    ui.label(node.name, {key = "name", props = {w = ui.Grow(1), color = color, text_wrap = .Ellipsis}})

    // Files only: a folder keeps the tint alone. The fixed width keeps the
    // letter whole when a long name shrinks the row.
    if status != .None && !node.is_dir {
        ui.label(
            git_status_letter(status),
            {key = "status", props = {w = ui.Px(tk(EXPLORER_STATUS_W)), min_w = tk(EXPLORER_STATUS_W), text_align = .End, color = color, text_wrap = .None}},
        )
    }

    // The path, since a deep row is indented far enough to hide it, plus the git
    // state the tint and the letter only hint at.
    detail := node.load_failed ? "Could not be read" : git_status_name(status)
    thor_tip(thor, it.id, node.path, detail, .Right)
    return it
}

@(private = "file")
explorer_status_color :: proc(thor: ^Thor, status: Git_Status) -> ui.Color {
    #partial switch status {
    case .Modified, .Renamed:
        return thor.theme.warning_color
    case .Added, .Untracked:
        return thor.theme.success_color
    case .Deleted, .Conflict:
        return thor.theme.danger_color
    case .Submodule:
        return thor.theme.info_color
    }
    return thor.theme.primary_text_color
}

// A press decides the selection. Ctrl and shift only adjust it: the click that
// follows must not expand the folder or open the file, which explorer_click
// sees through `suppress_click`.
@(private = "file")
explorer_press :: proc(thor: ^Thor, node: ^Explorer_Node, mods: ui.Mod_Set) {
    e := &thor.explorer
    if .Ctrl in mods {
        explorer_select_toggle(e, node.path)
        return
    }
    if .Shift in mods {
        explorer_select_range(e, node.path)
        return
    }
    // Pressing inside a multi-selection keeps it whole so the group can be
    // dragged; the release collapses it when no drag happened.
    if node.path in e.multi_selected && len(e.multi_selected) > 1 {
        delete(e.pending_collapse)
        e.pending_collapse = strings.clone(node.path)
    } else {
        explorer_select_single(e, node.path)
    }

    explorer_clear_drag_sources(e)
    for path in e.multi_selected {
        append(&e.drag_sources, strings.clone(path))
    }
}

@(private = "file")
explorer_click :: proc(thor: ^Thor, node: ^Explorer_Node) {
    e := &thor.explorer
    if e.dragging {
        return
    }
    if e.pending_collapse != "" {
        explorer_select_single(e, e.pending_collapse)
        delete(e.pending_collapse)
        e.pending_collapse = ""
    }
    if .Ctrl in ui.mods() || .Shift in ui.mods() {
        return
    }
    if node.is_dir {
        explorer_set_expanded(e, node, !node.expanded)
        return
    }
    // Alt+click opens the file to the side.
    if .Alt in ui.mods() {
        thor_open_file_in_pane(thor, node.path, thor_side_pane(thor))
        return
    }
    thor_tree_open(thor, node.path)
}

@(private = "file")
explorer_right_click :: proc(thor: ^Thor, node: ^Explorer_Node) {
    e := &thor.explorer
    if node.path not_in e.multi_selected {
        explorer_select_single(e, node.path)
    }
    thor_explorer_context_menu(thor, node.path, ui.mouse_pos())
}

// Opens the context menu of the workspace root, for a right click outside the rows.
@(private = "file")
explorer_right_click_root :: proc(thor: ^Thor) {
    explorer_clear_selection(&thor.explorer)
    thor_explorer_context_menu(thor, "", ui.mouse_pos())
}

// Tracks the live drag: the target folder while the pointer is inside the panel,
// and the move (or drag-out) the release performs.
@(private = "file")
explorer_drag :: proc(thor: ^Thor, panel: ui.Interaction, hovered: ^Explorer_Node, released: bool) {
    e      := &thor.explorer
    inside := ui.rect_contains(panel.rect, ui.mouse_pos())

    if e.dragging {
        target := inside ? explorer_drop_dir(e, hovered) : ""
        if target != e.drag_target {
            delete(e.drag_target)
            e.drag_target = strings.clone(target)
        }
    }

    if !released {
        return
    }
    if e.dragging {
        if e.drag_target != "" {
            for source in e.drag_sources {
                // A folder cannot be moved into itself or its own subtree.
                if explorer_path_within(e.drag_target, source) {
                    continue
                }
                thor_tree_move(thor, source, e.drag_target)
            }
        } else if len(e.drag_sources) > 0 {
            thor_tree_drag_out(thor, e.drag_sources[:], ui.mouse_pos())
        }
    } else if e.pending_collapse != "" {
        explorer_select_single(e, e.pending_collapse)
    }

    e.dragging = false
    delete(e.drag_target)
    e.drag_target = ""
    delete(e.pending_collapse)
    e.pending_collapse = ""
    explorer_clear_drag_sources(e)
}

@(private = "file")
explorer_keys :: proc(thor: ^Thor) {
    e    := &thor.explorer
    rows := explorer_visible_rows(e)
    if len(rows) == 0 {
        return
    }
    index := -1
    for row, i in rows {
        if row.node.path == e.selected_path {
            index = i
            break
        }
    }

    if ui.take_key(.Up) {
        next := index < 0 ? 0 : max(index - 1, 0)
        explorer_select_single(e, rows[next].node.path)
    }
    if ui.take_key(.Down) {
        next := index < 0 ? 0 : min(index + 1, len(rows) - 1)
        explorer_select_single(e, rows[next].node.path)
    }
    if ui.take_key(.Left) && index >= 0 {
        node := rows[index].node
        if node.is_dir && node.expanded {
            explorer_set_expanded(e, node, false)
        } else if node.parent != nil && node.parent != e.root {
            explorer_select_single(e, node.parent.path)
        }
    }
    if ui.take_key(.Right) && index >= 0 {
        node := rows[index].node
        if node.is_dir {
            if !node.expanded {
                explorer_set_expanded(e, node, true)
            } else if len(node.children) > 0 {
                explorer_select_single(e, node.children[0].path)
            }
        }
    }
    if (ui.take_key(.Enter) || ui.take_key(.Pad_Enter)) && index >= 0 {
        node := rows[index].node
        if node.is_dir {
            explorer_set_expanded(e, node, !node.expanded)
        } else {
            thor_tree_open(thor, node.path)
        }
    }
    // ctrl+enter opens the file to the side, shift+enter asks for the pane.
    if (ui.take_key(.Enter, {.Ctrl}) || ui.take_key(.Pad_Enter, {.Ctrl})) && index >= 0 && !rows[index].node.is_dir {
        thor_open_file_in_pane(thor, rows[index].node.path, thor_side_pane(thor))
    }
    if (ui.take_key(.Enter, {.Shift}) || ui.take_key(.Pad_Enter, {.Shift})) && index >= 0 && !rows[index].node.is_dir {
        thor_pane_pick_begin(thor, rows[index].node.path)
    }
    // Folders included: the confirmation sits in front of the removal, and
    // silently ignoring the key reads as a broken Delete.
    if ui.take_key(.Delete) && index >= 0 {
        thor_tree_delete(thor, rows[index].node.path)
    }
}
