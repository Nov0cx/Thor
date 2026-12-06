// The command palette: one overlay serving six modes (command list, quick-open,
// go-to-line, a text prompt, a yes/no confirmation and a fuzzy picker). State
// lives on `Thor`; `thor_palette_view` declares it from that state each frame.
package thor

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../textedit"
import ui "../vendor/loom/loom"

// Palette entry. Mode-switching entries (Go to File/Line) pass `thor` as `data`
// and flip the mode, which keeps the palette open (see thor_palette_activate).
Palette_Command :: struct {
    title:    string, // borrowed; owned by the registrar
    shortcut: string, // owned; "" when the command has no keybind
    action:   string, // borrowed static keybinds.lua name; "" when it has none
    run:      proc(data: rawptr),
    data:     rawptr,
}

// Single-line text prompt (New File/Folder name, ...): fires on Enter.
Palette_Prompt_Proc        :: #type proc(data: rawptr, text: string)
// Yes/no confirmation (delete a file, ...): fires on Enter, cancels on Escape.
Palette_Confirm_Proc       :: #type proc(data: rawptr)
// Fuzzy pick from a caller-supplied list (theme, font, branch, ...).
Palette_Pick_Proc          :: #type proc(data: rawptr, choice: string)
// Rich fuzzy pick (symbol lists): fires with the chosen item's index into the
// caller's own slice, so the caller maps it back to its own data.
Palette_Pick_Index_Proc    :: #type proc(data: rawptr, index: int)
// Rich Pick mode only: fires after user input changes the query, so a picker
// whose rows come from a server can re-dispatch instead of only re-filtering.
Palette_Query_Changed_Proc :: #type proc(data: rawptr, query: string)
// Draws extra controls at the right of the query field, and takes their keys.
Palette_Extras_Proc        :: #type proc(thor: ^Thor)

// One row of a rich pick. `text` is drawn and fuzzy-matched whole; its leading
// `name_len` bytes take `color`, the remainder is dimmed. `detail` is a preview
// line under the list for the selected row; "" hides it.
Pick_Item :: struct {
    text:     string, // owned
    name_len: int,
    color:    ui.Color,
    detail:   string, // owned
    note:     string, // owned; dim text at the right end of the row, "" for none
    // A group header: the row names what the indented rows under it share.
    header:   bool,
    indent:   bool,
}

Palette_Mode :: enum {
    Commands,
    Files,
    Line,
    Prompt,
    Confirm,
    Pick,
}

@(private = "file")
Palette_Match :: struct {
    index: int,
    score: int,
}

PALETTE_WIDTH    :: TK_W_PALETTE
PALETTE_INPUT_H  :: f32(44)
PALETTE_MAX_ROWS :: 10
PALETTE_THUMB_W  :: f32(4)
PALETTE_TOP      :: f32(90)
// Matched characters marked in one row. A longer query still filters and scores
// in full; only the marks past this stop.
PALETTE_MARK_MAX :: 64

Palette :: struct {
    mode:                  Palette_Mode,
    commands:              [dynamic]Palette_Command,
    // Files and plain Pick mode: the candidate list. Owned.
    files:                 [dynamic]string,
    query:                 [dynamic]u8, // owned; ui.input edits it in place
    matches:               [dynamic]Palette_Match,
    selected:              int,
    scroll:                int,
    // Pane key the focus goes back to when the palette closes.
    return_focus:          string,
    // Set by an open, consumed by the view: the input takes the keyboard on the
    // frame it first appears.
    focus_pending:         bool,
    // Placeholder (Prompt/Pick) or message (Confirm). Borrowed from the opener.
    prompt_label:          string,
    prompt_run:            Palette_Prompt_Proc,
    prompt_data:           rawptr,
    confirm_run:           Palette_Confirm_Proc,
    confirm_cancel:        Palette_Confirm_Proc,
    confirm_data:          rawptr,
    pick_run:              Palette_Pick_Proc,
    pick_data:             rawptr,
    pick_items:            [dynamic]Pick_Item, // owned
    pick_rich:             bool,
    // True while a rich pick waits for rows computed off the main thread.
    pick_loading:          bool,
    // Shown instead of a bare empty list when a load lands with no rows. Owned.
    pick_hint:             string,
    pick_index_run:        Palette_Pick_Index_Proc,
    // The rows are an answer to the query already: every row stays, in order.
    pick_unfiltered:       bool,
    on_query_changed:      Palette_Query_Changed_Proc,
    on_query_changed_data: rawptr,
    extras:                Palette_Extras_Proc,
}

thor_palette_init :: proc(thor: ^Thor) {
    p := &thor.palette
    p.commands = make([dynamic]Palette_Command)
    p.files = make([dynamic]string)
    p.query = make([dynamic]u8)
    p.matches = make([dynamic]Palette_Match)
    p.pick_items = make([dynamic]Pick_Item)
}

thor_palette_destroy :: proc(thor: ^Thor) {
    p := &thor.palette
    palette_clear_files(p)
    delete(p.files)
    palette_clear_pick_items(p)
    delete(p.pick_items)
    thor_palette_clear_commands(thor)
    delete(p.commands)
    delete(p.query)
    delete(p.matches)
}

// Appends a command. `title` and `action` must outlive the palette; the chord
// label comes from `action`, else `shortcut`, which is copied.
thor_palette_add :: proc(thor: ^Thor, title: string, run: proc(data: rawptr), data: rawptr, shortcut := "", action := "") {
    label := action != "" ? thor_action_shortcut(thor, action) : shortcut
    sc    := label == "" ? "" : strings.clone(label)
    append(&thor.palette.commands, Palette_Command{title = title, shortcut = sc, action = action, run = run, data = data})
}

// Labels every command with the chord its action is bound to now.
thor_palette_refresh_shortcuts :: proc(thor: ^Thor) {
    for &command in thor.palette.commands {
        if command.action == "" {
            continue
        }
        delete(command.shortcut)
        label := thor_action_shortcut(thor, command.action)
        command.shortcut = label == "" ? "" : strings.clone(label)
    }
}

thor_palette_clear_commands :: proc(thor: ^Thor) {
    for command in thor.palette.commands {
        if len(command.shortcut) > 0 {
            delete(command.shortcut)
        }
    }
    clear(&thor.palette.commands)
}

thor_palette_is_open :: proc(thor: ^Thor) -> bool {
    return thor.palette_open
}

thor_palette_open :: proc(thor: ^Thor) {
    palette_show(thor, .Commands)
}

// Opens straight into Files mode (quick-open), so searching files to open is
// one chord.
thor_palette_open_files :: proc(thor: ^Thor) {
    palette_show(thor, .Files, reset = false)
    palette_enter_files(thor)
}

// Opens straight into Line mode (go-to-line).
thor_palette_open_line :: proc(thor: ^Thor) {
    palette_show(thor, .Line)
}

thor_palette_close :: proc(thor: ^Thor) {
    p := &thor.palette
    if !thor.palette_open {
        return
    }
    thor.palette_open = false
    // A confirmation dismissed unanswered reports itself, so its caller can drop
    // whatever it was asking about. Confirming clears the hook first.
    if p.mode == .Confirm && p.confirm_cancel != nil {
        cancel := p.confirm_cancel
        p.confirm_cancel = nil
        cancel(p.confirm_data)
    }
    if p.return_focus != "" {
        thor.focus_request = p.return_focus
    }
}

// Opens the palette as a single-line text prompt. `label` is the placeholder
// (borrowed); `run` fires with the typed text on Enter. `initial` prefills it.
thor_palette_prompt :: proc(thor: ^Thor, label: string, run: Palette_Prompt_Proc, data: rawptr, initial := "") {
    p := &thor.palette
    p.prompt_label = label
    p.prompt_run = run
    p.prompt_data = data
    palette_show(thor, .Prompt)
    if len(initial) > 0 {
        append(&p.query, initial)
        palette_refilter(thor)
    }
}

// Opens the palette as a yes/no confirmation. `run` fires on Enter; Escape or an
// outside click dismisses, firing `on_cancel` when one is given.
thor_palette_confirm :: proc(thor: ^Thor, message: string, run: Palette_Confirm_Proc, data: rawptr, on_cancel: Palette_Confirm_Proc = nil) {
    p := &thor.palette
    palette_show(thor, .Confirm)
    p.prompt_label = message
    p.confirm_run = run
    p.confirm_cancel = on_cancel
    p.confirm_data = data
}

// Opens a fuzzy picker over `items`; `run` fires with the chosen string. Items
// are copied, so the caller keeps ownership of its slice.
thor_palette_pick :: proc(thor: ^Thor, label: string, items: []string, run: Palette_Pick_Proc, data: rawptr) {
    p := &thor.palette
    palette_clear_files(p)
    for item in items {
        append(&p.files, strings.clone(item))
    }
    palette_clear_pick_items(p)
    p.prompt_label = label
    p.pick_run = run
    p.pick_data = data
    p.pick_rich = false
    p.pick_loading = false
    palette_show(thor, .Pick)
}

// Opens a rich fuzzy picker (symbol rows); `run` fires with the chosen item's
// index into `items`. Items are deep-copied.
thor_palette_pick_rich :: proc(thor: ^Thor, label: string, items: []Pick_Item, run: Palette_Pick_Index_Proc, data: rawptr) {
    p := &thor.palette
    palette_set_pick_items(p, items)
    p.prompt_label = label
    p.pick_index_run = run
    p.pick_data = data
    p.pick_rich = true
    p.pick_loading = false
    palette_show(thor, .Pick)
}

// Opens a rich pick whose rows are still being computed off-thread. The picker
// appears at once with a loading hint; thor_palette_pick_rich_set lands the
// rows. Enter on the empty list is a harmless no-op until then.
thor_palette_pick_rich_loading :: proc(
    thor: ^Thor,
    label: string,
    run: Palette_Pick_Index_Proc,
    data: rawptr,
    on_query_changed: Palette_Query_Changed_Proc = nil,
    on_query_changed_data: rawptr = nil,
) {
    p := &thor.palette
    palette_clear_pick_items(p)
    p.prompt_label = label
    p.pick_index_run = run
    p.pick_data = data
    p.pick_rich = true
    p.pick_loading = true
    palette_show(thor, .Pick)
    p.on_query_changed = on_query_changed
    p.on_query_changed_data = on_query_changed_data
}

// True while a rich pick is open and still waiting for its async rows. The owner
// checks this before applying a landing result, so a scan that finishes after
// the picker closed (or another one opened) is dropped.
thor_palette_pick_loading :: proc(thor: ^Thor) -> bool {
    p := &thor.palette
    return thor.palette_open && p.mode == .Pick && p.pick_rich && p.pick_loading
}

// Marks an open rich pick as waiting for a fresh set of rows again, without
// clearing the ones already showing, for an on_query_changed hook that
// re-dispatches. A no-op outside Rich Pick mode.
thor_palette_set_loading :: proc(thor: ^Thor) {
    p := &thor.palette
    if p.mode == .Pick && p.pick_rich {
        p.pick_loading = true
    }
}

// Fills an open loading rich pick with its rows, keeping the typed query and
// re-ranking against it. No-op unless a loading pick is open, so a stale result
// cannot clobber a picker the user has moved on from.
thor_palette_pick_rich_set :: proc(thor: ^Thor, items: []Pick_Item, hint: string = "") {
    if !thor_palette_pick_loading(thor) {
        return
    }
    p := &thor.palette
    palette_set_pick_items(p, items)
    p.pick_loading = false
    if len(items) == 0 && hint != "" {
        p.pick_hint = strings.clone(hint)
    }
    palette_refilter(thor)
}

// Keeps every row of an open rich pick whatever the query is, for rows a scan
// made from the query itself.
thor_palette_set_unfiltered :: proc(thor: ^Thor) {
    p := &thor.palette
    if p.mode == .Pick && p.pick_rich {
        p.pick_unfiltered = true
    }
}

// Selects the row of item `index` in the open picker and scrolls it into view.
thor_palette_select_item :: proc(thor: ^Thor, index: int) {
    p := &thor.palette
    for match, row in p.matches {
        if match.index == index {
            p.selected = 0
            p.scroll = 0
            palette_move(thor, row)
            return
        }
    }
}

// Types `text` into the open palette, as if the user did.
thor_palette_set_query :: proc(thor: ^Thor, text: string) {
    p := &thor.palette
    clear(&p.query)
    append(&p.query, text)
    palette_query_changed(thor)
}

// Command hooks (registered with data = the Thor) that switch modes in place.
thor_palette_goto_file_command :: proc(data: rawptr) {
    palette_enter_files(cast(^Thor)data)
}

thor_palette_goto_line_command :: proc(data: rawptr) {
    palette_reset(cast(^Thor)data, .Line)
}

@(private = "file")
palette_show :: proc(thor: ^Thor, mode: Palette_Mode, reset := true) {
    p := &thor.palette
    // A confirmation replaced unanswered is dismissed, so its caller can drop what it asked about.
    if thor.palette_open && p.mode == .Confirm && p.confirm_cancel != nil {
        cancel := p.confirm_cancel
        p.confirm_cancel = nil
        cancel(p.confirm_data)
    }
    // A command that opens a nested mode runs while the palette already has the
    // focus; capturing then would point return_focus at the palette itself.
    if !thor.palette_open {
        p.return_focus = thor.focus_owner
    }
    thor.palette_open = true
    p.focus_pending = true
    if reset {
        palette_reset(thor, mode)
    }
}

@(private = "file")
palette_reset :: proc(thor: ^Thor, mode: Palette_Mode) {
    p := &thor.palette
    p.mode = mode
    // Belongs to the picker that is closing; only an opener that wants one sets
    // it again, after this call.
    p.on_query_changed = nil
    p.on_query_changed_data = nil
    p.extras = nil
    p.pick_unfiltered = false
    clear(&p.query)
    p.selected = 0
    p.scroll = 0
    palette_refilter(thor)
}

@(private = "file")
palette_enter_files :: proc(thor: ^Thor) {
    p := &thor.palette
    palette_clear_files(p)
    // Open files lead the list, so an empty query offers them first.
    seen := make(map[string]bool, allocator = context.temp_allocator)
    for file in thor.open_files {
        if file.path == "" || file.path in seen || !strings.has_prefix(file.path, thor.workspace_prefix) {
            continue
        }
        seen[file.path] = true
        append(&p.files, strings.clone(file.path))
    }
    for path in thor_palette_list_files(thor) {
        if path not_in seen {
            append(&p.files, strings.clone(path))
        }
    }
    palette_reset(thor, .Files)
}

@(private = "file")
palette_clear_files :: proc(p: ^Palette) {
    for path in p.files {
        delete(path)
    }
    clear(&p.files)
}

@(private = "file")
palette_set_pick_items :: proc(p: ^Palette, items: []Pick_Item) {
    palette_clear_pick_items(p)
    for item in items {
        append(
            &p.pick_items,
            Pick_Item{
                text = strings.clone(item.text),
                name_len = item.name_len,
                color = item.color,
                detail = item.detail == "" ? "" : strings.clone(item.detail),
                note = item.note == "" ? "" : strings.clone(item.note),
                header = item.header,
                indent = item.indent,
            },
        )
    }
}

@(private = "file")
palette_clear_pick_items :: proc(p: ^Palette) {
    for item in p.pick_items {
        delete(item.text)
        if len(item.detail) > 0 {
            delete(item.detail)
        }
        if len(item.note) > 0 {
            delete(item.note)
        }
    }
    clear(&p.pick_items)
    if p.pick_hint != "" {
        delete(p.pick_hint)
        p.pick_hint = ""
    }
}

// Path shown and matched in Files mode: workspace-relative.
@(private = "file")
palette_display :: proc(thor: ^Thor, index: int) -> string {
    p := &thor.palette
    switch p.mode {
    case .Commands:
        return p.commands[index].title
    case .Files:
        return strings.trim_prefix(p.files[index], thor.workspace_prefix)
    case .Pick:
        return p.pick_rich ? p.pick_items[index].text : p.files[index]
    case .Line, .Prompt, .Confirm:
        return ""
    }
    return ""
}

@(private = "file")
palette_source_count :: proc(thor: ^Thor) -> int {
    p := &thor.palette
    switch p.mode {
    case .Commands:
        return len(p.commands)
    case .Files:
        return len(p.files)
    case .Pick:
        return p.pick_rich ? len(p.pick_items) : len(p.files)
    case .Line, .Prompt, .Confirm:
        return 0
    }
    return 0
}

// Rebuilds matches from the query: empty keeps source order, else fuzzy-ranked.
@(private = "file")
palette_refilter :: proc(thor: ^Thor) {
    p := &thor.palette
    clear(&p.matches)
    query := string(p.query[:])
    if p.mode == .Pick && p.pick_unfiltered {
        query = ""
    }
    for i in 0 ..< palette_source_count(thor) {
        if score, ok := fuzzy_score(query, palette_display(thor, i)); ok {
            append(&p.matches, Palette_Match{index = i, score = score})
        }
    }
    if len(query) > 0 {
        slice.stable_sort_by(p.matches[:], proc(a, b: Palette_Match) -> bool {
            return a.score > b.score
        })
    }
    p.selected = 0
    p.scroll = 0
}

// Re-filters and, in Rich Pick mode with a hook installed, tells the owner the
// query changed. Never called from the reset a picker opens with.
@(private = "file")
palette_query_changed :: proc(thor: ^Thor) {
    p := &thor.palette
    palette_refilter(thor)
    if p.mode == .Pick && p.on_query_changed != nil {
        p.on_query_changed(p.on_query_changed_data, string(p.query[:]))
    }
}

@(private = "file")
palette_move :: proc(thor: ^Thor, delta: int) {
    p     := &thor.palette
    count := len(p.matches)
    if count == 0 {
        return
    }
    p.selected = clamp(p.selected + delta, 0, count - 1)
    if p.selected < p.scroll {
        p.scroll = p.selected
    } else if p.selected >= p.scroll + PALETTE_MAX_ROWS {
        p.scroll = p.selected - PALETTE_MAX_ROWS + 1
    }
}

@(private = "file")
palette_activate :: proc(thor: ^Thor) {
    p := &thor.palette
    switch p.mode {
    case .Commands:
        if p.selected < 0 || p.selected >= len(p.matches) {
            return
        }
        command := p.commands[p.matches[p.selected].index]
        thor_note_action(thor, command.action != "" ? command.action : command.title)
        if command.run != nil {
            command.run(command.data)
        }
        // Mode-switching commands (Go to File / Line) keep the palette open;
        // anything else runs and dismisses it.
        if p.mode == .Commands {
            thor_palette_close(thor)
        }
    case .Files:
        if p.selected < 0 || p.selected >= len(p.matches) {
            return
        }
        // Copy: closing the palette may free the list.
        path := strings.clone(p.files[p.matches[p.selected].index], context.temp_allocator)
        thor_palette_close(thor)
        thor_palette_open_file(thor, path)
    case .Line:
        line, ok := strconv.parse_int(string(p.query[:]))
        thor_palette_close(thor)
        if ok && line > 0 {
            thor_palette_goto_line(thor, line)
        }
    case .Prompt:
        // Copy and close first: the callback may open the next prompt, which
        // resets the query the text points into.
        text := strings.clone(strings.trim_space(string(p.query[:])), context.temp_allocator)
        run  := p.prompt_run
        data := p.prompt_data
        thor_palette_close(thor)
        if text != "" && run != nil {
            run(data, text)
        }
    case .Confirm:
        run  := p.confirm_run
        data := p.confirm_data
        p.confirm_cancel = nil // answered: the dismissal hook must not fire
        thor_palette_close(thor)
        if run != nil {
            run(data)
        }
    case .Pick:
        if p.selected < 0 || p.selected >= len(p.matches) {
            return
        }
        index := p.matches[p.selected].index
        if p.pick_rich {
            run  := p.pick_index_run
            data := p.pick_data
            thor_palette_close(thor)
            if run != nil {
                run(data, index)
            }
            return
        }
        choice := strings.clone(p.files[index], context.temp_allocator)
        run    := p.pick_run
        data   := p.pick_data
        thor_palette_close(thor)
        if run != nil {
            run(data, choice)
        }
    }
}

@(private = "file")
palette_placeholder :: proc(thor: ^Thor, p: ^Palette) -> string {
    switch p.mode {
    case .Commands:
        return "Type a command"
    case .Files:
        return "Go to file"
    case .Line:
        file := thor_active_open_file(thor)
        if file == nil || !file.loaded {
            return "Go to line"
        }
        caret := textedit.primary_cursor(&file.state).caret
        line  := textedit.state_line_index(&file.state, caret) + 1
        return fmt.tprintf("Go to line 1 to %d (current %d)", textedit.state_line_count(&file.state), line)
    case .Prompt, .Pick:
        return p.prompt_label
    case .Confirm:
        return ""
    }
    return ""
}

thor_palette_view :: proc(thor: ^Thor) {
    if !thor.palette_open {
        return
    }
    p := &thor.palette

    // The backdrop covers the window, so a click outside the box dismisses.
    ui.scope(
        {
            key = "palette-backdrop",
            flags = {.Floating, .Clickable},
            props = {position = .Fixed, inset = {0, 0, 0, 0}, w = ui.Grow(1), h = ui.Grow(1), dir = .Column, align = .Center, z = 460, bg = tk_scrim(.Card)},
        },
    )

    palette_box(thor)

    palette_keys(thor)
    _ = p
}

@(private = "file")
palette_box :: proc(thor: ^Thor) {
    p := &thor.palette

    box := ui.scope(
        {
            key = "palette-box",
            transition = TK_ENTER,
            enter = {opacity = 0},
            focus_scope = true,
            flags = {.Clickable, .Focusable},
            props = {
                opacity = 1,
                w = ui.Px(tk(PALETTE_WIDTH)),
                max_w = ui.viewport().x - 2 * TK_MODAL_MARGIN,
                h = ui.FIT,
                dir = .Column,
                margin = {t = tk(PALETTE_TOP)},
                pad = tk_pad_all(.S),
                gap = tk_gap(.None, .XS),
                bg = thor.theme.second_background,
                radius = tk_rad(.Card),
                border = {width = ui.all(1), color = thor.theme.border},
                shadow = tk_shadow(thor, .Card),
            },
        },
    )

    if p.mode == .Confirm {
        if p.focus_pending {
            ui.set_focus(box.id)
            p.focus_pending = false
        }
        ui.label(p.prompt_label, {key = "msg", props = {pad = tk_pad(.M, .M), color = thor.theme.foreground}})
        ui.label("Enter to confirm, Escape to cancel", {key = "hint", props = {pad = tk_pad(.M, .XXS), color = thor.theme.muted_color}})
    } else {
        // A prefilled prompt hides its placeholder, so the title says what it asks.
        if (p.mode == .Prompt || p.mode == .Pick) && p.prompt_label != "" {
            ui.label(p.prompt_label, {key = "title", props = {pad = tk_pad(.M, .XXS), color = thor.theme.muted_color, text_wrap = .Ellipsis}})
        }
        row := ui.scope({key = "query-row", props = {w = ui.Grow(1), h = ui.FIT, dir = .Row, align = .Center, gap = tk_gap(.M, .None)}})
        it  := ui.input(&p.query, {
            key = "query",
            // No vertical pad: with it the line overflows the fixed height and sits low.
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk(PALETTE_INPUT_H) - 12),
                pad = {l = tk_sp(.M), r = tk_sp(.M)},
                align = .Center,
                bg = thor.theme.background,
                color = thor.theme.foreground,
            },
        }, palette_placeholder(thor, p))
        // How many rows match, since only PALETTE_MAX_ROWS of them show.
        if count := palette_count_label(p); count != "" {
            ui.label(count, {key = "count", props = {pad = tk_pad(.XS, .None), color = thor.theme.muted_color, text_wrap = .None}})
        }
        if p.extras != nil {
            p.extras(thor)
        }
        _ = row
        if p.focus_pending {
            ui.set_focus(it.id)
            ui.input_select_all(it.id)
            p.focus_pending = false
        }
        if it.changed {
            // Line mode takes digits only, and ui.input has no filter of its own.
            if p.mode == .Line {
                palette_keep_digits(&p.query)
            }
            palette_query_changed(thor)
        }
    }

    palette_list(thor)
}

// "selected/total" while the list holds more rows than it shows, else "".
@(private = "file")
palette_count_label :: proc(p: ^Palette) -> string {
    if p.mode == .Line || p.mode == .Prompt || len(p.matches) <= PALETTE_MAX_ROWS {
        return ""
    }
    return fmt.tprintf("%d/%d", p.selected + 1, len(p.matches))
}

@(private = "file")
palette_keep_digits :: proc(buf: ^[dynamic]u8) {
    keep := 0
    for i in 0 ..< len(buf) {
        if buf[i] >= '0' && buf[i] <= '9' {
            buf[keep] = buf[i]
            keep += 1
        }
    }
    resize(buf, keep)
}

// Opens the selected quick-open file to the side, or through the pane picker.
@(private = "file")
palette_open_file_in :: proc(thor: ^Thor, pick: bool) {
    p := &thor.palette
    if p.selected < 0 || p.selected >= len(p.matches) {
        return
    }
    // Copy: closing the palette may free the list.
    path := strings.clone(p.files[p.matches[p.selected].index], context.temp_allocator)
    thor_palette_close(thor)
    if pick {
        thor_pane_pick_begin(thor, path)
    } else {
        thor_open_file_in_pane(thor, path, thor_side_pane(thor))
    }
}

@(private = "file")
palette_keys :: proc(thor: ^Thor) {
    if ui.take_key(.Escape) {
        thor_palette_close(thor)
        return
    }
    if ui.take_key(.Enter) || ui.take_key(.Pad_Enter) {
        palette_activate(thor)
        return
    }
    // Quick open: ctrl+enter opens the file to the side, shift+enter asks for the pane.
    if thor.palette.mode == .Files {
        if ui.take_key(.Enter, {.Ctrl}) || ui.take_key(.Pad_Enter, {.Ctrl}) {
            palette_open_file_in(thor, false)
            return
        }
        if ui.take_key(.Enter, {.Shift}) || ui.take_key(.Pad_Enter, {.Shift}) {
            palette_open_file_in(thor, true)
            return
        }
    }
    if ui.take_key(.Up) {
        palette_move(thor, -1)
    }
    if ui.take_key(.Down) {
        palette_move(thor, 1)
    }
    if ui.take_key(.Page_Up) {
        palette_move(thor, -PALETTE_MAX_ROWS)
    }
    if ui.take_key(.Page_Down) {
        palette_move(thor, PALETTE_MAX_ROWS)
    }
}

@(private = "file")
palette_list :: proc(thor: ^Thor) {
    p := &thor.palette
    if p.mode == .Line || p.mode == .Prompt || p.mode == .Confirm {
        return
    }

    if len(p.matches) == 0 {
        if p.pick_rich && (p.pick_loading || p.pick_hint != "") {
            ui.label(p.pick_loading ? "Loading" : p.pick_hint, {key = "loading", props = {pad = tk_pad(.M, .S), color = thor.theme.muted_color}})
        }
        return
    }

    activate := false
    {
        list := ui.scope({key = "list", flags = {.Clickable, .Wheel}, props = {w = ui.Grow(1), h = ui.FIT, dir = .Column, position = .Relative}})
        if list.wheel.y != 0 {
            palette_move(thor, list.wheel.y > 0 ? 1 : -1)
        }

        total := len(p.matches)
        p.scroll = clamp(p.scroll, 0, max(total - PALETTE_MAX_ROWS, 0))
        last := min(p.scroll + PALETTE_MAX_ROWS, total)
        for i in p.scroll ..< last {
            ui.push_id_int(i64(i))
            if palette_row(thor, i) {
                p.selected = i
                activate = true
            }
            ui.pop_id()
        }

        // A thumb that says how much of the list is shown and where.
        if total > PALETTE_MAX_ROWS {
            list_h  := f32(PALETTE_MAX_ROWS) * tk_h(.Row_Picker)
            thumb_h := max(list_h * f32(PALETTE_MAX_ROWS) / f32(total), 16)
            thumb_y := (list_h - thumb_h) * f32(p.scroll) / f32(total - PALETTE_MAX_ROWS)
            ui.leaf(
                {
                    key = "thumb",
                    flags = {.Pass_Through},
                    props = {
                        position = .Absolute,
                        inset = {r = 1, t = thumb_y},
                        w = ui.Px(tk(PALETTE_THUMB_W)),
                        h = ui.Px(thumb_h),
                        radius = ui.rad(tk(PALETTE_THUMB_W) / 2),
                        bg = thor.theme.disabled,
                    },
                },
            )
        }
    }

    // The selected row's preview line, under the list.
    if p.mode == .Pick && p.pick_rich && p.selected < len(p.matches) {
        item := p.pick_items[p.matches[p.selected].index]
        if item.detail != "" {
            ui.label(item.detail, {key = "detail", props = {pad = tk_pad(.M, .XS), color = thor.theme.muted_color, text_wrap = .Ellipsis}})
        }
    }

    if activate {
        palette_activate(thor)
    }
}

// One list row. Reports whether it was clicked.
@(private = "file")
palette_row :: proc(thor: ^Thor, index: int) -> bool {
    p      := &thor.palette
    source := p.matches[index].index
    on     := index == p.selected

    it := ui.scope(
        {
            key = "row",
            flags = {.Clickable},
            props = {
                w = ui.Grow(1),
                h = ui.Px(tk_h(.Row_Picker)),
                dir = .Row,
                align = .Center,
                gap = tk_gap(.M, .None),
                pad = tk_pad(.M, .None),
                radius = tk_rad(.Control),
                bg = on ? thor.theme.selection_background : ui.Color{0, 0, 0, 0},
            },
            hover = {bg = thor.theme.buttons},
            transition = TK_ROW_FADE,
        },
    )

    // The query marks the characters it matched, so a weak match reads as one.
    // The selected row is already accent-tinted, so its marks take the selection
    // foreground instead.
    query := string(p.query[:])
    mark  := on ? thor.theme.selection_foreground : thor.theme.accent_color

    if p.mode == .Pick && p.pick_rich {
        item := p.pick_items[source]
        if item.header {
            thor_icon_label(thor, thor_file_icon(thor_file_base(item.text)), thor_file_icon_tint(thor_file_base(item.text), thor.theme.muted_color), 14)
            ui.label(
                item.text,
                {key = "text", props = {w = ui.Grow(1), color = on ? thor.theme.selection_foreground : thor.theme.foreground, text_wrap = .Ellipsis}},
            )
            if item.note != "" {
                ui.label(item.note, {key = "note", props = {color = thor.theme.muted_color, text_wrap = .None}})
            }
            return it.clicked
        }
        if item.indent {
            ui.leaf({key = "indent", props = {w = ui.Px(tk_sp(.XL))}})
        }
        spans := palette_split_spans(item.text, item.name_len, item.color, query, mark)
        ui.leaf({key = "text", text = item.text, spans = spans, props = {w = ui.Grow(1), color = thor.theme.muted_color, text_wrap = .Ellipsis}})
        if item.note != "" {
            ui.label(item.note, {key = "note", props = {color = thor.theme.muted_color, text_wrap = .None}})
        }
        return it.clicked
    }

    label    := palette_display(thor, source)
    base     := on ? thor.theme.foreground : thor.theme.muted_color
    name_len := 0
    dir_cut  := false
    cut_lo, cut_hi := 0, 0

    // A file reads name first, with its folder dim beside it, behind the icon of
    // its type. One text node, so the marks keep one byte space over both halves.
    if p.mode == .Files {
        name := thor_file_base(label)
        name_len = len(name)
        if dir := label[:len(label) - name_len]; dir != "" {
            label = strings.concatenate({name, "  ", dir}, context.temp_allocator)
            // A long folder is cut in the middle, so its last folders stay.
            if it.rect.w > 0 {
                lead            := name_len + len("  ")
                avail           := it.rect.w - palette_row_fixed_w() - palette_measure(label[:lead])
                head, tail, cut := thor_cut_middle(dir, avail, palette_measure)
                if cut {
                    dir_cut, cut_lo, cut_hi = true, lead + head, lead + tail
                }
            }
        }
        base = thor.theme.muted_color
        thor_icon_label(thor, thor_file_icon(name), thor_file_icon_tint(name, base), 14)
    }

    spans: []ui.Text_Span
    if name_len > 0 {
        spans = palette_split_spans(label, name_len, thor.theme.foreground, query, mark)
    } else {
        spans = palette_match_spans(query, label, mark)
    }
    if dir_cut {
        spans = palette_cut_spans(spans, cut_lo, cut_hi, len("…"))
        label = strings.concatenate({label[:cut_lo], "…", label[cut_hi:]}, context.temp_allocator)
    }

    ui.label(label, {key = "text", spans = spans, props = {w = ui.Grow(1), color = base, text_wrap = .Ellipsis}})
    if p.mode == .Commands {
        if shortcut := p.commands[source].shortcut; shortcut != "" {
            ui.label(shortcut, {key = "sc", props = {color = thor.theme.muted_color, text_wrap = .None}})
        }
    }
    return it.clicked
}

// Case-insensitive subsequence match, scoring consecutive runs and word starts.
// Empty query matches all (score 0); ok=false when a query char is missing.
fuzzy_score :: proc(query, text: string) -> (score: int, ok: bool) {
    score, _, ok = fuzzy_match(query, text, nil)
    return
}

// fuzzy_score, plus the byte offset of every matched character written into
// `out` in ascending order. `count` is what `out` took; a nil `out` scores only,
// which is what the filter over every source row wants. A substring match ranks
// above every scattered one; a scattered one takes its best start.
fuzzy_match :: proc(query, text: string, out: []int) -> (score: int, count: int, ok: bool) {
    if len(query) == 0 {
        return 0, 0, true
    }
    if len(query) > len(text) {
        return 0, 0, false
    }
    // Prefer tighter matches (less trailing text).
    penalty := (len(text) - len(query)) / 8

    if at, word := fuzzy_substring(query, text); at >= 0 {
        score = 100 + 16 * len(query)
        if word {
            score += 40
        }
        if at == 0 {
            score += 20
        }
        count = min(len(query), len(out))
        for i in 0 ..< count {
            out[i] = at + i
        }
        return score - penalty, count, true
    }

    best       := -1
    best_count := 0
    hits, best_hits: [PALETTE_MARK_MAX]int
    first := ascii_lower(query[0])
    for start in 0 ..= len(text) - len(query) {
        if ascii_lower(text[start]) != first {
            continue
        }
        run_score, run_count, matched := fuzzy_greedy(query, text, start, hits[:])
        if !matched {
            // A later start sees less of the text, so it cannot match either.
            break
        }
        if run_score > best {
            best = run_score
            best_hits = hits
            best_count = run_count
        }
    }
    if best < 0 {
        return 0, 0, false
    }
    count = min(best_count, len(out))
    copy(out[:count], best_hits[:count])
    return best - penalty, count, true
}

// The first case-insensitive occurrence of `query` in `text` that starts a word,
// else the first one; -1 when there is none.
@(private = "file")
fuzzy_substring :: proc(query, text: string) -> (at: int, word: bool) {
    at = -1
    for start in 0 ..= len(text) - len(query) {
        hit := true
        for i in 0 ..< len(query) {
            if ascii_lower(text[start + i]) != ascii_lower(query[i]) {
                hit = false
                break
            }
        }
        if !hit {
            continue
        }
        if start == 0 || is_separator(text[start - 1]) {
            return start, true
        }
        if at < 0 {
            at = start
        }
    }
    return at, false
}

// Greedy subsequence match of `query` from byte `start`, scoring consecutive runs
// and word starts. Writes the matched offsets into `out` as far as it holds.
@(private = "file")
fuzzy_greedy :: proc(query, text: string, start: int, out: []int) -> (score: int, count: int, ok: bool) {
    qi       := 0
    streak   := 0
    prev_sep := start == 0 || is_separator(text[start - 1])
    for i in start ..< len(text) {
        if qi >= len(query) {
            break
        }
        if ascii_lower(text[i]) == ascii_lower(query[qi]) {
            score += 1
            if streak > 0 {
                score += 5
            }
            if prev_sep {
                score += 10
            }
            if i == 0 {
                score += 5
            }
            if count < len(out) {
                out[count] = i
                count += 1
            }
            streak += 1
            qi += 1
        } else {
            streak = 0
        }
        prev_sep = is_separator(text[i])
    }
    return score, count, qi == len(query)
}

// Colour runs over the characters `query` matched in `text`, adjacent ones
// coalesced and every run snapped to rune boundaries (the match is byte-wise, so
// a run must never cut a rune). Empty when nothing matched. Temp-allocated.
palette_match_spans :: proc(query, text: string, color: ui.Color) -> []ui.Text_Span {
    if len(query) == 0 || len(text) == 0 {
        return nil
    }
    hits: [PALETTE_MARK_MAX]int
    _, count, ok := fuzzy_match(query, text, hits[:])
    if !ok || count == 0 {
        return nil
    }

    runs := make([dynamic]ui.Text_Span, 0, count, context.temp_allocator)
    for i := 0; i < count; i += 1 {
        first := hits[i]
        end   := hits[i] + 1
        for i + 1 < count && hits[i + 1] == end {
            i += 1
            end = hits[i] + 1
        }
        span := ui.Text_Span{start = palette_rune_start(text, first), end = palette_rune_end(text, end), color = color}
        if len(runs) > 0 && runs[len(runs) - 1].end >= span.start {
            runs[len(runs) - 1].end = max(runs[len(runs) - 1].end, span.end)
            continue
        }
        append(&runs, span)
    }
    return runs[:]
}

// Colour runs for a two-part row: the leading `name_len` bytes in `color` over
// the node's own dim colour, the matched characters marked over both halves.
// Sorted and non-overlapping, as ui.Text_Span asks. Temp-allocated.
@(private = "file")
palette_split_spans :: proc(text: string, name_len: int, color: ui.Color, query: string, mark: ui.Color) -> []ui.Text_Span {
    name_end := clamp(name_len, 0, len(text))
    marks    := palette_match_spans(query, text, mark)
    if len(marks) == 0 {
        if name_end <= 0 {
            return nil
        }
        runs := make([]ui.Text_Span, 1, context.temp_allocator)
        runs[0] = {start = 0, end = name_end, color = color}
        return runs
    }

    runs := make([dynamic]ui.Text_Span, 0, len(marks) * 2 + 1, context.temp_allocator)
    at   := 0
    for m in marks {
        if at < m.start && at < name_end {
            append(&runs, ui.Text_Span{start = at, end = min(m.start, name_end), color = color})
        }
        append(&runs, m)
        at = m.end
    }
    if at < name_end {
        append(&runs, ui.Text_Span{start = at, end = name_end, color = color})
    }
    return runs[:]
}

// Width of `text` in the row's font.
@(private = "file")
palette_measure :: proc(text: string) -> f32 {
    return ui.text_width(text)
}

// `spans` over a text whose bytes [lo, hi) were replaced by `ins` bytes. A span
// inside the cut is dropped; one that crosses it keeps its kept part.
palette_cut_spans :: proc(spans: []ui.Text_Span, lo, hi, ins: int) -> []ui.Text_Span {
    shift := ins - (hi - lo)
    out   := make([dynamic]ui.Text_Span, 0, len(spans), context.temp_allocator)
    for s in spans {
        start, end := s.start, s.end
        if start >= lo && end <= hi {
            continue
        }
        if start >= hi {
            start += shift
        } else if start > lo {
            start = lo + ins
        }
        if end >= hi {
            end += shift
        } else if end > lo {
            end = lo
        }
        if end > start {
            span := s
            span.start, span.end = start, end
            append(&out, span)
        }
    }
    return out[:]
}

// Start of the rune holding byte `at`.
@(private = "file")
palette_rune_start :: proc(text: string, at: int) -> int {
    i := clamp(at, 0, max(len(text) - 1, 0))
    for i > 0 && text[i] & 0xC0 == 0x80 {
        i -= 1
    }
    return i
}

// End of the rune that begins before byte `at`.
@(private = "file")
palette_rune_end :: proc(text: string, at: int) -> int {
    i := clamp(at, 0, len(text))
    for i < len(text) && text[i] & 0xC0 == 0x80 {
        i += 1
    }
    return i
}

@(private = "file")
ascii_lower :: proc(b: u8) -> u8 {
    return b >= 'A' && b <= 'Z' ? b + 32 : b
}

@(private = "file")
is_separator :: proc(b: u8) -> bool {
    switch b {
    case ' ', '\t', '/', '\\', '_', '-', '.', ':':
        return true
    }
    return false
}

// Row width the text does not get: the padding, the file icon and the gaps after it.
@(private = "file")
palette_row_fixed_w :: proc() -> f32 {
    return 2 * tk_sp(.M) + tk(14) + 2 * tk_sp(.M)
}
