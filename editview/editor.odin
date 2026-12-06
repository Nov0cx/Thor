// The code editor's state and behaviour, with no UI layer: what the buffer
// shows, where the caret goes, which regions fold, what completion offers. The
// view that paints it lives in the application.
package editview

import "core:fmt"
import "core:strings"
import "core:time"
import "core:time/timezone"
import "core:unicode/utf8"

import "../font"
import "../snippet"
import "../textedit"
import ui "../vendor/loom/loom"
Editor_Save_Proc :: #type proc(data: rawptr)

// Go-to-definition request (Ctrl+Click) for the byte offset under the cursor.
Goto_Definition_Proc :: #type proc(data: rawptr, state: ^textedit.State, offset: int)

// Hover request after a Ctrl dwell. The owner answers with editor_show_hover on `editor`.
Hover_Proc :: #type proc(data: rawptr, editor: ^Editor, state: ^textedit.State, offset: int)

// Signature-help request as the caret moves inside a call. The owner answers with
// editor_show_signature, or editor_clear_signature outside a call.
Signature_Proc :: #type proc(data: rawptr, editor: ^Editor, state: ^textedit.State, offset: int)

// Completion request as an identifier is typed. The owner answers with
// editor_set_completions; true means it took over from the buffer-word list.
Completion_Proc :: #type proc(data: rawptr, editor: ^Editor, state: ^textedit.State, offset: int) -> bool

// Called after an accepted candidate's text lands. `at` is where it went and
// `delta` its net length change, to move an edit made against the old buffer.
Completion_Accept_Proc :: #type proc(data: rawptr, editor: ^Editor, state: ^textedit.State, owner_id, at, delta: int)

// On-type formatting request after `char` (UTF-8) is typed. The owner decides if it is a trigger.
On_Type_Proc :: #type proc(data: rawptr, editor: ^Editor, state: ^textedit.State, offset: int, char: string)

// Text the editor copied, cut or pasted. Borrowed for the call.
Clipboard_Proc :: #type proc(data: rawptr, text: string)

// A keymap action ran. `name` is its keybinds name (action_name).
Action_Proc :: #type proc(data: rawptr, name: string)

// One completion candidate. `insert` and `filter` fall back to `text` when empty.
// `owner_id` zero is the editor's own buffer word; the fields after it apply only to an owner row.
Completion_Item :: struct {
    text:     string,
    owner_id: int,
    insert:   string,
    filter:   string,
    start:    int,  // byte offset the insert replaces; negative replaces the typed word
    end:      int,  // one past it
    snippet:  bool, // `insert` is a snippet template (see snippet.odin)
    color:    ui.Color,
    note:     string, // muted text after the label; "" when none
}

// One on-screen row. A wrapped logical line spans several; `first` carries the
// line number. Rebuilt each layout.
Visual_Row :: struct {
    start:  int,  // byte offset of the row's first character
    end:    int,  // byte offset one past its last character (before any newline)
    line:   int,  // logical line index the row belongs to
    first:  bool, // true for the first visual row of the logical line
    spacer: bool, // an empty row of the zone below `line`, or a lens row above it
    lens:   bool, // a spacer above `line` that carries its lens; start == end == the line's start
}

// A colored byte range for syntax highlighting; ascending and non-overlapping.
// Owned by the file, borrowed by the editor for drawing.
Highlight_Span :: struct {
    start: int,
    end:   int,
    color: ui.Color,
}

// Diagnostic severity, worst first; drives the squiggle and gutter-marker color.
Diagnostic_Severity :: enum {
    Error,
    Warning,
    Information,
    Hint,
}

// A line's status against git HEAD, drives the gutter diff bar's color.
Diff_Line_Kind :: enum u8 {
    None,
    Added,
    Modified,
    Deleted,
}

// A compiler diagnostic mapped onto the buffer: the byte range to underline and
// its severity. `line` (0-based) locates it for the whole-line lookups (the status
// bar's caret message, the gutter marker); `message` is what a dwell over either
// indicator pops up. Owned by the file, borrowed by the editor.
Diagnostic :: struct {
    start:    int,
    end:      int,
    line:     int,
    severity: Diagnostic_Severity,
    message:  string,
    code:     string, // static; the diagnostic id; "" when none
    lint:     bool,   // a check the compiler does not make
    source:   int,    // the host's index of the producer; 0 when unnamed
}

// Right-click handler the application supplies, given the screen position the
// menu should open at.
Context_Menu_Proc :: #type proc(data: rawptr, position: ui.Vec2)

// A modifier means nothing on its own, so a chord waits for the key it holds.
key_is_modifier :: proc(k: ui.Key) -> bool {
    #partial switch k {
    case .Left_Shift, .Right_Shift, .Left_Ctrl, .Right_Ctrl:
        return true
    case .Left_Alt, .Right_Alt, .Left_Super, .Right_Super:
        return true
    }
    return false
}

Editor :: struct {
    // The content box and keyboard focus, written by the view once a frame.
    view:                   ui.Rect,
    focused:                bool,
    // Borrowed from the open file; nil when none is open.
    state:                  ^textedit.State,
    on_save:                Editor_Save_Proc,
    save_data:              rawptr,
    placeholder:            string,
    // Line and block comment markers of the language; empty when it has none. Borrowed.
    comment_prefix:         string,
    comment_block:          [2]string,
    font_size:              i32,
    gutter_width:           f32,
    scroll_y:               f32,
    // Byte offset the view scrolls to once laid out; see editor_set_top.
    top_offset:             int,
    top_pending:            bool,
    // Sideways scroll in pixels. Always 0 with wrap on.
    scroll_x:               f32,
    background_color:       ui.Color,
    gutter_color:           ui.Color,
    border_color:           ui.Color,
    focus_border_color:     ui.Color,
    text_color:             ui.Color,
    line_number_color:      ui.Color,
    caret_color:            ui.Color,
    selection_color:        ui.Color,
    // Soft-wrap: overflowing lines continue on the next visual row.
    wrap:                   bool,
    // Draw a dot per leading space and an arrow per leading tab.
    show_whitespace:        bool,
    // Draw a vertical guide at every indentation stop inside a line's indent.
    indent_guides:          bool,
    // Number the gutter by distance from the caret line instead of from 1.
    relative_lines:         bool,
    visual_rows:            [dynamic]Visual_Row,
    // The inputs visual_rows was built from; editor_ensure_visual_rows rebuilds when one moves.
    rows_revision:          u64,
    rows_wrap:              bool,
    rows_font_size:         i32,
    rows_width:             f32,
    rows_tab_width:         int,
    // Display columns of the longest line, for the sideways scroll range.
    rows_max_cols:          int,
    rows_max_line:          int, // the line rows_max_cols was measured on
    // Set by a change the stamps above cannot see (the fold set).
    rows_stale:             bool,
    // editor_cursor_signature after the last vertical move; while it matches, preferred_column holds.
    move_signature:         u64,
    // Syntax highlight spans for the current buffer; borrowed from the owner.
    highlights:             []Highlight_Span,
    // Inlay hints for the current buffer, ascending by offset. Borrowed.
    inlays:                 []Inlay,
    // The uses of the symbol at the caret, ascending by start. Borrowed.
    occurrences:            []Occurrence,
    // The zone: `zone_rows` empty rows below the line that holds `zone_offset` at
    // `zone_revision`. No zone when zone_rows is 0.
    zone_offset:            int,
    zone_rows:              int,
    zone_revision:          u64,
    // Lens rows: one row above each line that holds a lens offset. Ascending by offset. Borrowed.
    lenses:                 []Inlay,
    lens_offsets:           [dynamic]int, // owned; the offsets the rows were built from
    // Diagnostics for the current buffer, drawn as squiggles and gutter markers. Borrowed.
    diagnostics:            []Diagnostic,
    diagnostic_error_color: ui.Color,
    diagnostic_warn_color:  ui.Color,
    diagnostic_hint_color:  ui.Color,
    // Git status per line against HEAD, borrowed from the open file. Deleted marks
    // the line after the removal.
    diff_lines:             []Diff_Line_Kind,
    // Folds: `foldable` maps a start line to its end line; `folded` maps each
    // collapsed start line to its offset at `folds_revision`. A fold hides start+1..end.
    foldable:               map[int]int,
    folded:                 map[int]int,
    folds_revision:         u64,
    // Drag after a double-click: the selection grows by whole words from word_lo..word_hi.
    select_by_word:         bool,
    word_lo:                int,
    word_hi:                int,
    // The press did something other than place the caret, so its drag selects nothing.
    suppress_drag:          bool,
    // Right-click opens a context menu supplied by the owner.
    on_context_menu:        Context_Menu_Proc,
    context_menu_data:      rawptr,
    // Ctrl+Click resolves the symbol under the cursor via the owner.
    on_goto_definition:     Goto_Definition_Proc,
    goto_definition_data:   rawptr,
    // Hover: a mouse-dwell request to the owner and the popup its result fills.
    on_hover:               Hover_Proc,
    hover_data:             rawptr,
    // Signature help: requested on `(` and `,` and while the popup is up.
    on_signature:           Signature_Proc,
    signature_data:         rawptr,
    // Backend completion; when set it replaces the buffer-word list.
    on_completion:          Completion_Proc,
    completion_data:        rawptr,
    completion_semantic:    bool,
    // Called after an owner row is accepted.
    on_completion_accept:   Completion_Accept_Proc,
    completion_accept_data: rawptr,
    // On-type formatting: called on every typed character while enabled.
    on_type:                On_Type_Proc,
    on_type_data:           rawptr,
    on_type_enabled:        bool,
    on_clipboard:           Clipboard_Proc,
    clipboard_data:         rawptr,
    on_action:              Action_Proc,
    action_data:            rawptr,
    // Hover dwell: where and when the cursor settled, the offset last asked
    // about (-1 = none) and last frame's modifier state.
    hover_probe_pos:        ui.Vec2,
    hover_probe_time:       f64,
    hover_probe_offset:     int,
    hover_mod_down:         bool,
    hover_last_mouse:       ui.Vec2, // the pointer at the last hover tick
    // The hover popup, set by editor_show_hover. hover_text is owned; a zero
    // hover_accent keeps the default border.
    hover_active:           bool,
    hover_text:             string,
    hover_start:            int,
    hover_end:              int,
    hover_accent:           ui.Color,
    hover_revision:         u64,
    // The signature popup above the caret. Escape, a caret jump or a focus loss
    // closes it. signature_text is owned.
    signature_active:       bool,
    signature_text:         string,
    signature_anchor:       int,
    signature_revision:     u64,
    // Recenter cycle (center, top, bottom); it starts again when the caret moves.
    recenter_phase:         int,
    recenter_caret:         int,
    // Relative-line jump: the digits typed while alt is held, run on alt release.
    jump_active:            bool,
    jump_count:             int,
    jump_up:                bool,
    // The completion popup. Row strings are owned.
    completion_active:      bool,
    completion_rows:        [dynamic]Completion_Item,
    completion_selected:    int,
    completion_prefix:      int, // byte length of the already-typed prefix
    // What the list was built from, so one more typed character narrows it.
    // `full`: the list holds every match, not the first COMPLETION_MAX_ITEMS.
    completion_full:        bool,
    completion_word:        string, // owned, the prefix the list was built for
    completion_start:       int,    // byte offset of that word
    completion_rev:         u64,    // state revision it was built at
    completion_size:        int,    // document length at that revision
    completion_choice:      bool,   // the rows are the choices of the active snippet stop
    // Live snippet session. Stops are byte offsets moved by typing; any other edit
    // ends the session (editor_snippet_sync).
    snippet_active:         bool,
    snippet_stops:          [dynamic]snippet.Stop, // owned
    snippet_snip:           snippet.Snippet,       // owned; the transforms and choices of the session
    snippet_at:             int,                   // index of the active stop
    snippet_rev:            u64,                   // state revision the offsets are valid at
    snippet_lo:             int,                   // the snippet's own span, so a caret that leaves it ends the session
    snippet_hi:             int,
    snippet_vars:           snippet.Vars, // owned strings; what $TM_FILENAME and friends resolve to
}

editor_set_on_context_menu :: proc(editor: ^Editor, on_context_menu: Context_Menu_Proc, data: rawptr) {
    editor.on_context_menu = on_context_menu
    editor.context_menu_data = data
}

editor_set_on_goto_definition :: proc(editor: ^Editor, on_goto_definition: Goto_Definition_Proc, data: rawptr) {
    editor.on_goto_definition = on_goto_definition
    editor.goto_definition_data = data
}

editor_set_on_hover :: proc(editor: ^Editor, on_hover: Hover_Proc, data: rawptr) {
    editor.on_hover = on_hover
    editor.hover_data = data
}

editor_set_on_signature :: proc(editor: ^Editor, on_signature: Signature_Proc, data: rawptr) {
    editor.on_signature = on_signature
    editor.signature_data = data
}

editor_set_on_completion :: proc(editor: ^Editor, on_completion: Completion_Proc, data: rawptr) {
    editor.on_completion = on_completion
    editor.completion_data = data
}

editor_set_on_completion_accept :: proc(editor: ^Editor, on_accept: Completion_Accept_Proc, data: rawptr) {
    editor.on_completion_accept = on_accept
    editor.completion_accept_data = data
}

// What a snippet's $TM_FILEPATH, $TM_DIRECTORY and $WORKSPACE_FOLDER resolve to.
// Clones all three; unset leaves those variables empty, which a template's own
// default then fills.
editor_set_snippet_vars :: proc(editor: ^Editor, filename, directory: string, workspace := "") {
    delete(editor.snippet_vars.filename)
    delete(editor.snippet_vars.directory)
    delete(editor.snippet_vars.workspace)
    editor.snippet_vars.filename = strings.clone(filename)
    editor.snippet_vars.directory = strings.clone(directory)
    editor.snippet_vars.workspace = strings.clone(workspace)
}

// Marks whether the active buffer's language has a completion backend. When true
// the editor routes completion to the owner (semantic); when false it uses the
// built-in buffer-word completion. Set per file when a pane is bound.
editor_set_completion_semantic :: proc(editor: ^Editor, semantic: bool) {
    editor.completion_semantic = semantic
}

editor_set_on_clipboard :: proc(editor: ^Editor, on_clipboard: Clipboard_Proc, data: rawptr) {
    editor.on_clipboard = on_clipboard
    editor.clipboard_data = data
}

editor_set_on_action :: proc(editor: ^Editor, on_action: Action_Proc, data: rawptr) {
    editor.on_action = on_action
    editor.action_data = data
}

editor_set_on_type :: proc(editor: ^Editor, on_type: On_Type_Proc, data: rawptr) {
    editor.on_type = on_type
    editor.on_type_data = data
}

// Marks whether the active buffer's backend answers on-type formatting at all.
// Set per file when a pane is bound and checked before every keystroke's
// callback, so a language without one costs nothing per character.
editor_set_on_type_enabled :: proc(editor: ^Editor, enabled: bool) {
    editor.on_type_enabled = enabled
}

// Asks the owner to (re)resolve signature help at the caret. Fired on the
// characters that open or advance a call and, once a popup is up, on every edit
// or horizontal move so the active argument tracks the caret. A no-op without an
// owner or buffer.
editor_request_signature :: proc(editor: ^Editor) {
    if editor.on_signature == nil || editor.state == nil {
        return
    }
    off := textedit.primary_cursor(editor.state).caret
    editor.on_signature(editor.signature_data, editor, editor.state, off)
}

// The identifier run ending at `caret` and whether it is a selector: the word is
// preceded by a `.` (`pkg.<word>`, `value.<word>`, or a leading `.<word>` implicit
// enum selector), a `.(` type assertion or a `->` call. A selector completes with no
// minimum prefix, so typing the `.` immediately lists candidates; a plain word waits
// for COMPLETION_MIN_PREFIX bytes.
@(private = "file")
editor_completion_word :: proc(txt: string, caret: int) -> (start: int, member: bool) {
    start = caret
    for start > 0 && editor_is_word_byte(txt[start - 1]) {
        start -= 1
    }
    member = start > 0 && editor_is_selector_end(txt, start)
    return
}

// True when the text before `end` is `.`, `.(` or `->`.
@(private = "file")
editor_is_selector_end :: proc(txt: string, end: int) -> bool {
    if end < 1 {
        return false
    }
    switch txt[end - 1] {
    case '.':
        return true
    case '(':
        return end >= 2 && txt[end - 2] == '.'
    case '>':
        return end >= 2 && txt[end - 2] == '-'
    }
    return false
}

// Requests semantic completion for the word being typed, gated to a single
// collapsed caret at the end of a word of at least the minimum prefix (zero for
// a `.` member access) and dismissing the popup otherwise. Returns true when the
// owner took the request or the request was gated, so the caller skips the
// buffer-word fallback.
editor_request_completion :: proc(editor: ^Editor) -> bool {
    if editor.on_completion == nil || editor.state == nil {
        return false
    }
    if len(editor.state.cursors) != 1 || textedit.has_any_selection(editor.state) {
        editor_dismiss_completion(editor)
        return true
    }
    txt           := textedit.text(editor.state)
    caret         := textedit.primary_cursor(editor.state).caret
    start, member := editor_completion_word(txt, caret)
    min_prefix    := member ? 0 : COMPLETION_MIN_PREFIX
    // Only complete at the end of a word, once enough has been typed.
    if caret - start < min_prefix || (caret < len(txt) && editor_is_word_byte(txt[caret])) {
        editor_dismiss_completion(editor)
        return true
    }
    // A full list from the owner narrows here; a partial one narrows too, so the
    // rows on screen match the typed prefix until the new result lands, and asks again.
    if editor.completion_active && !editor.completion_choice {
        prefix := txt[start:caret]
        full   := editor.completion_full
        switch editor_narrow_completion(editor, txt, start, prefix) {
        case .Kept:
            editor_hold_completion(editor, txt, start, prefix, full)
            if full {
                return true
            }
        case .Empty:
            editor_dismiss_completion(editor)
            if full {
                return true
            }
        case .Rescan:
            editor_dismiss_completion(editor)
        }
    }
    return editor.on_completion(editor.completion_data, editor, editor.state, caret)
}

// Fills the completion popup with owner-supplied candidates (a semantic result).
// Recomputes the current word prefix so a candidate that no longer matches an
// edit made since the request is dropped. `complete` says the owner listed every
// match, which is what lets the next keystroke narrow the list here instead of
// asking for it again.
editor_set_completions :: proc(editor: ^Editor, items: []Completion_Item, complete := false) {
    editor_dismiss_completion(editor)
    if editor.state == nil || len(items) == 0 {
        return
    }
    if len(editor.state.cursors) != 1 || textedit.has_any_selection(editor.state) {
        return
    }
    txt           := textedit.text(editor.state)
    caret         := textedit.primary_cursor(editor.state).caret
    start, member := editor_completion_word(txt, caret)
    prefix        := txt[start:caret]
    min_prefix    := member ? 0 : COMPLETION_MIN_PREFIX
    if len(prefix) < min_prefix || (caret < len(txt) && editor_is_word_byte(txt[caret])) {
        return
    }

    capped := false
    for it, i in items {
        if !editor_completion_matches(it, prefix) {
            continue
        }
        append(&editor.completion_rows, editor_completion_clone(it))
        // The cap only makes the list partial when it stopped a real remainder.
        if len(editor.completion_rows) >= COMPLETION_MAX_ITEMS {
            capped = i < len(items) - 1
            break
        }
    }
    if len(editor.completion_rows) == 0 {
        return
    }
    editor_hold_completion(editor, txt, start, prefix, complete && !capped)
}

// True when a candidate still matches what has been typed. A candidate the owner
// supplied is matched on its filter text, which a backend sets when the row is
// not spelled the way the match is, and it is kept even when the word is already
// spelled out — its point may be the changes it carries elsewhere, not the
// letters at the caret.
@(private = "file")
editor_completion_matches :: proc(it: Completion_Item, prefix: string) -> bool {
    against := it.filter != "" ? it.filter : it.text
    if !strings.has_prefix(against, prefix) {
        return false
    }
    return len(it.text) > len(prefix) || it.owner_id != 0
}

@(private = "file")
editor_completion_clone :: proc(it: Completion_Item) -> Completion_Item {
    row := it
    row.text = strings.clone(it.text)
    row.insert = strings.clone(it.insert)
    row.filter = strings.clone(it.filter)
    row.note = strings.clone(it.note)
    return row
}

// The text a row puts in the buffer, and the range it replaces. A row that named
// neither falls back to the candidate's own text over the word being typed.
@(private = "file")
editor_completion_target :: proc(editor: ^Editor, row: Completion_Item, txt: string, caret: int) -> (text: string, start, end: int) {
    text = row.insert != "" ? row.insert : row.text
    if row.owner_id != 0 && row.start >= 0 && row.end >= row.start && row.end <= len(txt) {
        return text, row.start, row.end
    }
    return text, caret - editor.completion_prefix, caret
}

// Shows the hover popup with `text` describing bytes [start, end). Ignored when
// the cursor has since moved (no request is pending), so a late result can't pop
// up after the mouse left the symbol. Clones `text`. `accent` tints the border,
// zero leaving it the focus color. The text is broken to the popup's width here,
// the one place every hover passes through.
editor_show_hover :: proc(editor: ^Editor, text: string, start, end: int, accent := ui.Color{}) {
    if editor.hover_probe_offset < 0 || text == "" {
        return
    }
    delete(editor.hover_text)
    editor.hover_text = strings.clone(hover_wrapped(editor, text))
    editor.hover_start = start
    editor.hover_end = end
    editor.hover_accent = accent
    editor.hover_revision = editor.state != nil ? editor.state.revision : 0
    editor.hover_active = true
}

// Hides the popup and frees its text.
editor_clear_hover :: proc(editor: ^Editor) {
    if !editor.hover_active && editor.hover_text == "" {
        return
    }
    delete(editor.hover_text)
    editor.hover_text = ""
    editor.hover_active = false
}

// Shows the signature-help popup with `text` anchored above byte `anchor` (the
// caret). Unlike hover it is an explicit request, so no mouse-dwell gate applies.
// Clones `text`.
editor_show_signature :: proc(editor: ^Editor, text: string, anchor: int) {
    if text == "" {
        return
    }
    delete(editor.signature_text)
    editor.signature_text = strings.clone(text)
    editor.signature_anchor = anchor
    editor.signature_revision = editor.state != nil ? editor.state.revision : 0
    editor.signature_active = true
}

// Hides the signature popup and frees its text.
editor_clear_signature :: proc(editor: ^Editor) {
    if !editor.signature_active && editor.signature_text == "" {
        return
    }
    delete(editor.signature_text)
    editor.signature_text = ""
    editor.signature_active = false
}

// Frees what the editor owns. It borrows its textedit state, so the buffer is
// the caller's to free.
editor_destroy :: proc(editor: ^Editor) {
    editor_dismiss_completion(editor)
    editor_clear_hover(editor)
    editor_clear_signature(editor)
    delete(editor.lens_offsets)
    delete(editor.snippet_vars.filename)
    delete(editor.snippet_vars.directory)
    delete(editor.snippet_vars.workspace)
    snippet.destroy(&editor.snippet_snip)
    delete(editor.visual_rows)
    delete(editor.completion_rows)
    delete(editor.snippet_stops)
    delete(editor.foldable)
    delete(editor.folded)
}

editor_set_on_save :: proc(editor: ^Editor, on_save: Editor_Save_Proc, data: rawptr) {
    editor.on_save = on_save
    editor.save_data = data
}

editor_set_comment_style :: proc(editor: ^Editor, line, block_open, block_close: string) {
    editor.comment_prefix = line
    editor.comment_block = {block_open, block_close}
}

// Toggles a line comment on the covered lines. A language with no line comment
// gets its block comment.
editor_toggle_comment :: proc(editor: ^Editor) {
    if editor.comment_prefix != "" {
        textedit.toggle_comment(editor.state, editor.comment_prefix)
    } else {
        textedit.toggle_block_comment(editor.state, editor.comment_block[0], editor.comment_block[1])
    }
}

editor_set_state :: proc(editor: ^Editor, state: ^textedit.State) {
    editor.state = state
    editor.scroll_y = 0
    editor.scroll_x = 0
    editor.top_pending = false
    editor.highlights = nil
    // Borrowed from the previous buffer, whose owner can be freed right after
    // this rebind (a tab close). The owner pushes the new file's spans back.
    editor.diagnostics = nil
    editor.diff_lines = nil
    editor.occurrences = nil
    editor.recenter_caret = -1
    // Rows were built from the previous buffer; drop them so layout/draw rebuild
    // against the new one. A bare revision check can miss the swap when the two
    // buffers happen to share a revision number.
    clear(&editor.visual_rows)
    // Fold regions belong to the previous buffer; drop them (the owner pushes the
    // new file's regions via editor_set_folds right after) and its collapsed set.
    clear(&editor.foldable)
    clear(&editor.folded)
    editor.folds_revision = state != nil ? state.revision : 0
    editor.zone_rows = 0
    editor_dismiss_completion(editor)
    editor_clear_hover(editor)
    editor_clear_signature(editor)
    editor_cancel_jump(editor)
    editor.hover_probe_offset = -1
    editor_clamp_scroll(editor)
}

// Re-binds a buffer whose content was replaced under the editor (a reload from
// disk), keeping the scroll offset so the view does not jump to the top. The
// rows are gone, so the restored offset is clamped by the next rebuild.
editor_reload_state :: proc(editor: ^Editor, state: ^textedit.State) {
    scroll, scroll_x := editor.scroll_y, editor.scroll_x
    editor_set_state(editor, state)
    editor.scroll_y, editor.scroll_x = scroll, scroll_x
}

// Byte offset the topmost visible row starts at; 0 before any row is built.
// Reads the rows as they stand: a reload asks what the view showed over the text
// it is replacing, so this must not rebuild them against the new one.
editor_top_offset :: proc(editor: ^Editor) -> int {
    if editor.top_pending {
        return editor.top_offset
    }
    if len(editor.visual_rows) == 0 {
        return 0
    }
    line_height := cast(f32)font.line_height(editor.font_size)
    index       := clamp(cast(int)(editor.scroll_y / line_height), 0, len(editor.visual_rows) - 1)
    return editor.visual_rows[index].start
}

// Scrolls so the row holding byte `offset` is on top. Waits for the first
// layout, since the wrap width decides the rows.
editor_set_top :: proc(editor: ^Editor, offset: int) {
    if editor.state == nil || offset <= 0 {
        return
    }
    editor.top_offset = offset
    editor.top_pending = true
}

@(private = "file")
editor_apply_top :: proc(editor: ^Editor) {
    if !editor.top_pending || editor.view.w <= 0 || len(editor.visual_rows) == 0 {
        return
    }
    editor.top_pending = false
    index := editor_visual_row_index(editor, min(editor.top_offset, len(textedit.text(editor.state))))
    editor.scroll_y = cast(f32)index * cast(f32)font.line_height(editor.font_size)
    editor_clamp_scroll(editor)
}

// Scrolls by whole lines, for content that moved under the view (a reload from
// disk). Clamped against the rows on the next rebuild, which may not exist yet.
editor_scroll_lines :: proc(editor: ^Editor, lines: int) {
    if lines == 0 {
        return
    }
    editor.scroll_y = max(editor.scroll_y + cast(f32)lines * cast(f32)font.line_height(editor.font_size), 0)
}

// First and last visible row index, widened by `margin_rows` on each side and
// clamped to the built rows. ok is false before any row exists.
@(private = "file")
editor_visible_rows :: proc(editor: ^Editor, margin_rows: int) -> (first, last: int, ok: bool) {
    if len(editor.visual_rows) == 0 {
        return 0, 0, false
    }
    line_height := cast(f32)font.line_height(editor.font_size)
    if line_height <= 0 {
        return 0, 0, false
    }
    view_height := editor.view.h
    top         := cast(int)(editor.scroll_y / line_height) - margin_rows
    bottom      := cast(int)((editor.scroll_y + max(view_height, 0)) / line_height) + margin_rows
    high        := len(editor.visual_rows) - 1
    return clamp(top, 0, high), clamp(bottom, 0, high), true
}

// Byte range the pane shows, widened by `margin_rows` rows above and below. The
// window a viewport-scoped highlight covers; ok is false before the rows exist,
// where the caller has no view to scope to yet.
editor_visible_byte_range :: proc(editor: ^Editor, margin_rows := 0) -> (start, end: int, ok: bool) {
    first, last, found := editor_visible_rows(editor, margin_rows)
    if !found {
        return 0, 0, false
    }
    return editor.visual_rows[first].start, editor.visual_rows[last].end, true
}

// Rows on screen, for a caller sizing a margin against the view.
editor_visible_row_count :: proc(editor: ^Editor) -> int {
    first, last, ok := editor_visible_rows(editor, 0)
    if !ok {
        return 0
    }
    return last - first + 1
}

// Highlight spans for the current buffer (borrowed). They cover only the byte
// window the owner highlighted, not the whole buffer; bytes outside it draw in
// the plain text color.
editor_set_highlights :: proc(editor: ^Editor, highlights: []Highlight_Span) {
    editor.highlights = highlights
}

// Replaces the inlay hints drawn for the current buffer (borrowed, not copied).
editor_set_inlays :: proc(editor: ^Editor, inlays: []Inlay) {
    editor.inlays = inlays
}

// Replaces the lenses (borrowed, ascending by offset): each opens one row above the line that
// holds its offset, which the owner paints.
editor_set_lenses :: proc(editor: ^Editor, lenses: []Inlay) {
    same := len(lenses) == len(editor.lens_offsets)
    for lens, i in lenses {
        if !same || lens.offset != editor.lens_offsets[i] {
            same = false
            break
        }
    }
    editor.lenses = lenses
    if same {
        return
    }
    clear(&editor.lens_offsets)
    for lens in lenses {
        append(&editor.lens_offsets, lens.offset)
    }
    editor.rows_stale = true
}

// The lens of the lens row `row`; false when the row is not one.
editor_row_lens :: proc(editor: ^Editor, row: Visual_Row) -> (Inlay, bool) {
    if !row.lens {
        return {}, false
    }
    lo, hi := 0, len(editor.lenses)
    for lo < hi {
        mid := (lo + hi) / 2
        if editor.lenses[mid].offset < row.start {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    if lo < len(editor.lenses) && editor.state != nil && textedit.state_line_index(editor.state, editor.lenses[lo].offset) == row.line {
        return editor.lenses[lo], true
    }
    return {}, false
}

// Replaces the marked uses of the symbol at the caret (borrowed, not copied).
editor_set_occurrences :: proc(editor: ^Editor, occurrences: []Occurrence) {
    editor.occurrences = occurrences
}

// Selects the use of the symbol at the caret, or adds a cursor on the next one. False when the
// caret or the selection is not on a marked use.
editor_select_occurrence :: proc(editor: ^Editor) -> bool {
    if editor.state == nil || len(editor.occurrences) == 0 {
        return false
    }
    ranges := make([][2]int, len(editor.occurrences), context.temp_allocator)
    for occ, i in editor.occurrences {
        ranges[i] = {occ.start, occ.end}
    }
    return textedit.select_range_or_next(editor.state, ranges)
}

// Replaces the diagnostics drawn for the current buffer (borrowed, not copied).
// The owner clears them by passing nil once the buffer is edited past the
// revision they were computed from, so squiggles never linger at stale offsets.
editor_set_diagnostics :: proc(editor: ^Editor, diagnostics: []Diagnostic) {
    editor.diagnostics = diagnostics
}

// Replaces the git diff lines drawn for the current buffer (borrowed, not
// copied). Pass nil to clear (e.g. a clean file or none open).
editor_set_diff_lines :: proc(editor: ^Editor, diff_lines: []Diff_Line_Kind) {
    editor.diff_lines = diff_lines
}

// A foldable line range, in 0-based logical lines: `start_line` stays visible,
// start_line+1 .. end_line hide when collapsed. Matches plugin.Fold_Range so the
// host can hand these over without the editor depending on the syntax layer.
Fold_Range :: struct {
    start_line: int,
    end_line:   int,
}

// Replaces the set of regions that *can* be folded (recomputed by the owner on
// every edit). The user's collapsed set survives: a still-present region keeps
// its folded state, one that vanished simply stops folding until it returns.
editor_set_folds :: proc(editor: ^Editor, folds: []Fold_Range) {
    // A region only shapes the rows while it is collapsed, so with nothing
    // collapsed new ranges cannot move a row and the rows stand.
    editor_remap_folds(editor)
    if len(editor.folded) > 0 {
        editor.rows_stale = true
    }
    clear(&editor.foldable)
    for f in folds {
        if f.end_line <= f.start_line {
            continue
        }
        // Nodes can share a start line (a decl and its block); keep the widest.
        if end, has := editor.foldable[f.start_line]; !has || f.end_line > end {
            editor.foldable[f.start_line] = f.end_line
        }
    }
}

// Moves every collapsed fold through the changes since `folds_revision`. A fold
// whose start line was deleted is dropped; when the log no longer reaches back,
// every fold opens.
@(private = "file")
editor_remap_folds :: proc(editor: ^Editor) {
    state := editor.state
    if state == nil || editor.folds_revision == state.revision {
        return
    }
    if len(editor.folded) == 0 {
        editor.folds_revision = state.revision
        return
    }
    offsets := make([dynamic]int, 0, len(editor.folded), context.temp_allocator)
    for _, offset in editor.folded {
        append(&offsets, offset)
    }
    for revision := editor.folds_revision + 1; revision <= state.revision; revision += 1 {
        change, ok := textedit.change_at(state, revision)
        if !ok {
            clear(&editor.folded)
            editor.folds_revision = state.revision
            editor.rows_stale = true
            return
        }
        delta := change.new_hi - change.old_hi
        for i := len(offsets) - 1; i >= 0; i -= 1 {
            switch offset := offsets[i];  {
            case offset > change.lo && offset < change.old_hi:
                unordered_remove(&offsets, i)
            case (offset >= change.old_hi && offset > change.lo) || (change.lo == change.old_hi && offset == change.lo):
                offsets[i] = offset + delta
            }
        }
    }
    before := len(editor.folded)
    clear(&editor.folded)
    for offset in offsets {
        line := textedit.state_line_index(state, offset)
        editor.folded[line] = textedit.state_line_start(state, line)
    }
    editor.folds_revision = state.revision
    // The rows stand while every fold survived: the row patch moves them, and
    // sends an edit that touches a fold to a rebuild.
    if len(editor.folded) != before {
        editor.rows_stale = true
    }
}

// Collapses the fold that starts on `line`.
@(private = "file")
editor_fold_line :: proc(editor: ^Editor, line: int) {
    editor.folded[line] = textedit.state_line_start(editor.state, line)
}

// End line of the fold starting at `line` when it is currently collapsed, or -1.
@(private = "file")
editor_folded_end :: proc(editor: ^Editor, line: int) -> int {
    if line not_in editor.folded {
        return -1
    }
    if end, ok := editor.foldable[line]; ok {
        return end
    }
    return -1
}

// The visible line a caret on `line` should snap to: `line` itself when shown,
// otherwise the start of the outermost collapsed region hiding it (that start is
// always visible — a smaller-starting fold would cover it too and win here).
@(private = "file")
editor_visible_line :: proc(editor: ^Editor, line: int) -> int {
    best    := line
    covered := false
    for start in editor.folded {
        if end, ok := editor.foldable[start]; ok && line > start && line <= end {
            if !covered || start < best {
                best = start
                covered = true
            }
        }
    }
    return best
}

// Pulls every caret out of a line hidden by a collapse onto the fold's visible
// start line, so a fold never strands the caret out of view.
@(private = "file")
editor_carets_out_of_folds :: proc(editor: ^Editor) {
    moved := false
    for &cursor in editor.state.cursors {
        line := textedit.state_line_index(editor.state, cursor.caret)
        vis  := editor_visible_line(editor, line)
        if vis != line {
            cursor.caret = textedit.state_line_start(editor.state, vis)
            cursor.anchor = cursor.caret
            moved = true
        }
    }
    if moved {
        textedit.normalize(editor.state)
    }
}

// Toggles the innermost foldable region containing the primary caret. On the
// start line of a region this folds/unfolds it; inside one, folds the enclosing.
editor_toggle_fold :: proc(editor: ^Editor) {
    if editor.state == nil {
        return
    }
    editor_remap_folds(editor)
    caret_line := textedit.state_line_index(editor.state, textedit.primary_cursor(editor.state).caret)
    best       := -1
    for start, end in editor.foldable {
        if start <= caret_line && caret_line <= end && start > best {
            best = start
        }
    }
    if best < 0 {
        return
    }
    if best in editor.folded {
        delete_key(&editor.folded, best)
    } else {
        editor_fold_line(editor, best)
        editor_carets_out_of_folds(editor)
    }
    editor_rebuild_visual_rows(editor)
    editor_scroll_to_caret(editor)
}

// Collapses every foldable region.
editor_fold_all :: proc(editor: ^Editor) {
    if editor.state == nil {
        return
    }
    editor_remap_folds(editor)
    for start in editor.foldable {
        editor_fold_line(editor, start)
    }
    editor_carets_out_of_folds(editor)
    editor_rebuild_visual_rows(editor)
    editor_scroll_to_caret(editor)
}

// Expands every collapsed region.
editor_unfold_all :: proc(editor: ^Editor) {
    if editor.state == nil || len(editor.folded) == 0 {
        return
    }
    clear(&editor.folded)
    editor_rebuild_visual_rows(editor)
    editor_scroll_to_caret(editor)
}

// Toggles the fold whose start is the logical line at `line`, if any (a gutter
// chevron click). Unlike editor_toggle_fold it acts only on that exact line.
@(private = "file")
editor_toggle_fold_line :: proc(editor: ^Editor, line: int) {
    if _, ok := editor.foldable[line]; !ok {
        return
    }
    editor_remap_folds(editor)
    if line in editor.folded {
        delete_key(&editor.folded, line)
    } else {
        editor_fold_line(editor, line)
        editor_carets_out_of_folds(editor)
    }
    editor_rebuild_visual_rows(editor)
    editor_clamp_scroll(editor)
}

// Space between the pane border and the line numbers, and between the numbers
// and the text column. Kept apart so the numbers clear the border on the left.
GUTTER_PAD_LEFT  :: 24
GUTTER_PAD_RIGHT :: 12

// Space between the gutter and the first character of a line. Outside the
// gutter, thus it carries the editor background, not the gutter one.
TEXT_PAD_LEFT :: 6

// Width of the diff bar and the diagnostic dot on the gutter's outer edge.
GUTTER_MARK_WIDTH :: 9

// The fold-chevron column inside the left pad, after the marks, as an x from
// the gutter's left edge and a width. Zero width when the buffer has no
// foldable regions.
editor_fold_col :: proc(editor: ^Editor) -> (x, w: f32) {
    if len(editor.foldable) == 0 {
        return GUTTER_MARK_WIDTH, 0
    }
    return GUTTER_MARK_WIDTH, GUTTER_PAD_LEFT - GUTTER_MARK_WIDTH
}

// Line-number digits the gutter always has room for. A longer count widens it.
GUTTER_MIN_DIGITS :: 3

// Sizes the gutter to fit the widest line number.
@(private = "file")
editor_update_gutter :: proc(editor: ^Editor) {
    if editor.state == nil {
        return
    }
    line_count := textedit.state_line_count(editor.state)
    digits     := 1
    for n := line_count; n >= 10; n /= 10 {
        digits += 1
    }
    char_width := cast(f32)font.measure("0", editor.font_size)
    editor.gutter_width = GUTTER_PAD_LEFT + char_width * cast(f32)max(digits, GUTTER_MIN_DIGITS) + GUTTER_PAD_RIGHT
}

// How far a blank line looks for the block it sits in. A longer gap of empty
// lines gets no guides, which bounds the scan on a file of them.
INDENT_GUIDE_LOOKAROUND :: 64

// Leading-whitespace width of the logical line at `line`, in display columns.
// `has_text` is false for a line that holds nothing else.
editor_line_indent :: proc(editor: ^Editor, text: string, line: int) -> (col: int, has_text: bool) {
    if editor.state == nil {
        return 0, false
    }
    start := textedit.state_line_start(editor.state, line)
    end   := textedit.line_end(text, start)
    at    := start
    for at < end && (text[at] == ' ' || text[at] == '	') {
        at += 1
    }
    return textedit.display_width(text[start:at], textedit.tab_width(editor.state)), at < end
}

// Indent guides the logical line at `line` draws: one per whole tab stop inside
// its own indent. A blank line takes the smaller indent of its nearest non-blank
// neighbours, so a guide ends with the block it belongs to.
editor_indent_stops :: proc(editor: ^Editor, text: string, line: int) -> int {
    if editor.state == nil {
        return 0
    }
    col, has_text := editor_line_indent(editor, text, line)
    if !has_text {
        count := textedit.state_line_count(editor.state)
        above, below := 0, 0
        for at := line - 1; at >= 0 && at > line - INDENT_GUIDE_LOOKAROUND; at -= 1 {
            if c, ok := editor_line_indent(editor, text, at); ok {
                above = c
                break
            }
        }
        for at := line + 1; at < count && at < line + INDENT_GUIDE_LOOKAROUND; at += 1 {
            if c, ok := editor_line_indent(editor, text, at); ok {
                below = c
                break
            }
        }
        col = min(above, below)
    }
    return col / max(textedit.tab_width(editor.state), 1)
}

// Width available for text (inside the gutter, padding and scrollbar).
@(private = "file")
editor_text_width :: proc(editor: ^Editor) -> f32 {
    return editor.view.w - editor.gutter_width - TEXT_PAD_LEFT - 10
}

// Screen x of the first column of a row.
@(private = "file")
editor_text_x :: proc(editor: ^Editor) -> f32 {
    return editor.view.x + editor.gutter_width + TEXT_PAD_LEFT - editor.scroll_x
}

// Pixel width of the longest line, from its column count. 0 with wrap on.
editor_content_width :: proc(editor: ^Editor) -> f32 {
    if editor.wrap {
        return 0
    }
    return cast(f32)editor.rows_max_cols * cast(f32)font.measure("0", editor.font_size)
}

// Largest scroll_x that still shows text; 0 when every line fits the pane.
editor_max_scroll_x :: proc(editor: ^Editor) -> f32 {
    if editor.wrap || editor.view.w <= 0 {
        return 0
    }
    // Room for the caret past the end of the longest line.
    slack := cast(f32)font.measure("0", editor.font_size) * 4
    return max(editor_content_width(editor) + slack - editor_text_width(editor), 0)
}

// Rows a page key moves: the rows in view less one, so one row carries over.
editor_page_rows :: proc(editor: ^Editor) -> int {
    line_height := cast(f32)font.line_height(editor.font_size)
    if line_height <= 0 {
        return 1
    }
    return max(cast(int)(editor.view.h / line_height) - 1, 1)
}

// Moves the cursors and the view by one page; `direction` is -1 or 1.
@(private)
editor_page :: proc(editor: ^Editor, direction: int, extend: bool) {
    rows := editor_page_rows(editor) * direction
    editor_move_visual(editor, rows, extend)
    editor.scroll_y += cast(f32)rows * cast(f32)font.line_height(editor.font_size)
    editor_clamp_scroll(editor)
    editor_scroll_to_caret(editor)
}

// Column the wrap breaks at, or max(int) with wrapping off.
@(private = "file")
editor_wrap_cols :: proc(editor: ^Editor) -> int {
    if !editor.wrap {
        return max(int)
    }
    char_width := font.measure("0", editor.font_size)
    if char_width <= 0 {
        return max(int)
    }
    return max(1, cast(int)(editor_text_width(editor) / cast(f32)char_width))
}

// Rebuilds the rows only when the buffer, the wrap width or the fold set moved
// since the last build, and reports whether it did. Layout, draw, scrolling and
// vertical movement all reach the rows through this, so a still buffer costs one
// comparison per call.
editor_ensure_visual_rows :: proc(editor: ^Editor) -> bool {
    if editor.state == nil {
        return false
    }
    editor_remap_folds(editor)
    editor_remap_zone(editor)
    if editor_rows_fresh(editor) {
        editor_apply_top(editor)
        return false
    }
    // A hidden line owns no row, so a caret left on one has no row to draw or
    // move by. Every mover other than the fold procs (a jump, undo, an edit that
    // shifts lines) reaches the rows through here, so the fixup belongs here too.
    if len(editor.folded) > 0 {
        editor_carets_out_of_folds(editor)
    }
    if !editor_patch_visual_rows(editor) {
        editor_rebuild_visual_rows(editor)
    }
    editor_apply_top(editor)
    return true
}

// Whether the built rows still describe the buffer. The wrap inputs only shape
// the rows while wrapping is on, so a resize with it off keeps them.
@(private = "file")
editor_rows_fresh :: proc(editor: ^Editor) -> bool {
    if editor.rows_stale || len(editor.visual_rows) == 0 {
        return false
    }
    if editor.rows_revision != editor.state.revision || editor.rows_wrap != editor.wrap {
        return false
    }
    if editor.wrap &&
        (editor.rows_font_size != editor.font_size ||
            editor.rows_width != editor_text_width(editor) ||
            editor.rows_tab_width != textedit.tab_width(editor.state)) {
        return false
    }
    return true
}

// Rebuilds the visual-row list from the buffer. Wrapping uses the monospace
// advance, so this stays a cheap rune walk (no per-line shaping).
editor_rebuild_visual_rows :: proc(editor: ^Editor) {
    clear(&editor.visual_rows)
    if editor.state == nil {
        return
    }
    // Before the wrap width is read: it is what is left of the pane once the
    // gutter has its column.
    editor_update_gutter(editor)
    editor.rows_revision = editor.state.revision
    editor.rows_wrap = editor.wrap
    editor.rows_font_size = editor.font_size
    editor.rows_width = editor_text_width(editor)
    editor.rows_tab_width = textedit.tab_width(editor.state)
    editor.rows_stale = false

    text      := textedit.text(editor.state)
    cols      := editor_wrap_cols(editor)
    tab_width := editor.rows_tab_width
    editor.rows_max_cols = 0
    editor.rows_max_line = 0

    line_start   := 0
    line_index   := 0
    hidden_until := -1 // lines <= this are collapsed under a fold above; skip them
    zone_line    := editor.zone_rows > 0 ? textedit.state_line_index(editor.state, editor.zone_offset) : -1
    lens_at      := 0
    for {
        line_end := textedit.line_end(text, line_start)
        has_lens := false
        for lens_at < len(editor.lenses) && editor.lenses[lens_at].offset <= line_end {
            has_lens ||= editor.lenses[lens_at].offset >= line_start
            lens_at += 1
        }
        if !editor.wrap {
            editor_measure_line(editor, text, line_start, line_end, line_index, tab_width)
        }
        if line_index > hidden_until {
            if has_lens {
                append(&editor.visual_rows, Visual_Row{start = line_start, end = line_start, line = line_index, spacer = true, lens = true})
            }
            editor_wrap_line(&editor.visual_rows, text, line_start, line_end, cols, line_index, tab_width)
            if editor.zone_rows > 0 && line_index == zone_line && editor_folded_end(editor, line_index) < 0 {
                for _ in 0 ..< editor.zone_rows {
                    append(&editor.visual_rows, Visual_Row{start = line_end, end = line_end, line = line_index, spacer = true})
                }
            }
            // A collapsed fold starting here hides everything down to its end.
            if end := editor_folded_end(editor, line_index); end > hidden_until {
                hidden_until = end
            }
        }
        line_index += 1
        if line_end >= len(text) {
            break
        }
        line_start = line_end + 1
    }
}

// Moves the rows through the changes since `rows_revision`: re-wraps only the
// lines the changes touched and shifts the rows after them. False when the rows
// need a full rebuild (folds, a moved wrap input, or a change log that no longer
// reaches back).
@(private)
editor_patch_visual_rows :: proc(editor: ^Editor) -> bool {
    state := editor.state
    if editor.rows_stale || editor.zone_rows > 0 || len(editor.lenses) > 0 || len(editor.visual_rows) == 0 || editor.rows_wrap != editor.wrap {
        return false
    }
    if editor.rows_tab_width != textedit.tab_width(state) {
        return false
    }
    change, ok := textedit.changes_since(state, editor.rows_revision)
    if !ok {
        return false
    }
    editor_update_gutter(editor)
    if editor.wrap && (editor.rows_font_size != editor.font_size || editor.rows_width != editor_text_width(editor)) {
        return false
    }

    rows       := &editor.visual_rows
    text       := textedit.text(state)
    tab_width  := editor.rows_tab_width
    first_line := textedit.state_line_index(state, change.lo)
    new_last   := textedit.state_line_index(state, change.new_hi)

    // The rows of the old lines first_line .. old_last, in old offsets.
    first_row := editor_first_row_of_line(rows[:], first_line)
    // A hidden first line owns no row, and a fold that starts in the changed
    // lines may change what it hides: both are rebuilt.
    if len(editor.folded) > 0 {
        if first_row >= len(rows) || rows[first_row].line != first_line {
            return false
        }
        for line in first_line ..= new_last {
            if line in editor.folded {
                return false
            }
        }
    }
    old_last := rows[editor_last_row_from(rows[:], change.old_hi)].line
    end_row  := editor_first_row_of_line(rows[:], old_last + 1)

    fresh      := make([dynamic]Visual_Row, 0, 8, context.temp_allocator)
    cols       := editor_wrap_cols(editor)
    remeasure  := !editor.wrap && editor.rows_max_line >= first_line && editor.rows_max_line <= old_last
    line_start := textedit.state_line_start(state, first_line)
    for line in first_line ..= new_last {
        line_end := textedit.line_end(text, line_start)
        editor_wrap_line(&fresh, text, line_start, line_end, cols, line, tab_width)
        line_start = line_end + 1
    }

    delta      := change.new_hi - change.old_hi
    line_delta := new_last - old_last
    for &row in rows[end_row:] {
        row.start += delta
        row.end += delta
        row.line += line_delta
    }
    remove_range(rows, first_row, end_row)
    inject_at(rows, first_row, ..fresh[:])

    if !editor.wrap {
        if remeasure {
            // The longest line sat in the changed range. When a changed line is
            // still at least as wide, it is the longest; only a shrink needs a
            // scan of every line.
            before := editor.rows_max_cols
            editor.rows_max_cols = 0
            editor.rows_max_line = -1
            line_start = textedit.state_line_start(state, first_line)
            for line in first_line ..= new_last {
                line_end := textedit.line_end(text, line_start)
                editor_measure_line(editor, text, line_start, line_end, line, tab_width)
                line_start = line_end + 1
            }
            if editor.rows_max_line < 0 || editor.rows_max_cols < before {
                editor_remeasure_lines(editor, text)
            }
        } else {
            if editor.rows_max_line > old_last {
                editor.rows_max_line += line_delta
            }
            line_start = textedit.state_line_start(state, first_line)
            for line in first_line ..= new_last {
                line_end := textedit.line_end(text, line_start)
                editor_measure_line(editor, text, line_start, line_end, line, tab_width)
                line_start = line_end + 1
            }
        }
    }
    editor.rows_revision = state.revision
    return true
}

// Index of the first row of `line`, or len(rows) past the last line.
@(private = "file")
editor_first_row_of_line :: proc(rows: []Visual_Row, line: int) -> int {
    lo, hi := 0, len(rows)
    for lo < hi {
        mid := lo + (hi - lo) / 2
        if rows[mid].line < line {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return lo
}

// Index of the last row that starts at or before `pos`.
@(private = "file")
editor_last_row_from :: proc(rows: []Visual_Row, pos: int) -> int {
    lo, hi := 0, len(rows)
    for lo < hi {
        mid := lo + (hi - lo) / 2
        if rows[mid].start <= pos {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    index := max(lo - 1, 0)
    for index > 0 && rows[index].spacer {
        index -= 1
    }
    return index
}

// Takes the line into rows_max_cols when it is the longest so far. A line is
// measured only when its bytes could beat the longest.
@(private = "file")
editor_measure_line :: proc(editor: ^Editor, text: string, line_start, line_end, line, tab_width: int) {
    if (line_end - line_start) * tab_width <= editor.rows_max_cols {
        return
    }
    if cols := editor_line_cols(text[line_start:line_end], tab_width); cols > editor.rows_max_cols {
        editor.rows_max_cols = cols
        editor.rows_max_line = line
    }
}

// Measures every line again for rows_max_cols.
@(private = "file")
editor_remeasure_lines :: proc(editor: ^Editor, text: string) {
    editor.rows_max_cols = 0
    editor.rows_max_line = 0
    line_start := 0
    for line := 0; ; line += 1 {
        line_end := textedit.line_end(text, line_start)
        editor_measure_line(editor, text, line_start, line_end, line, editor.rows_tab_width)
        if line_end >= len(text) {
            break
        }
        line_start = line_end + 1
    }
}

// Display cells of one line: a tab goes to the next stop, a wide rune takes two.
@(private = "file")
editor_line_cols :: proc(line: string, tab_width: int) -> int {
    col := 0
    for i := 0; i < len(line); {
        cells, next := editor_cluster_cells(line, i, col, tab_width)
        col += cells
        i = next
    }
    return col
}

// Cells of the grapheme cluster at `i`, at column `col`, and the offset after it.
@(private = "file")
editor_cluster_cells :: proc(text: string, i, col, tab_width: int) -> (cells, next: int) {
    b := text[i]
    if b == '\t' {
        return tab_width - (col % tab_width), i + 1
    }
    if b < 0x80 && (i + 1 >= len(text) || text[i + 1] < 0x80) {
        return 1, i + 1
    }
    r, _ := utf8.decode_rune_in_string(text[i:])
    return textedit.rune_cells(r), textedit.grapheme_next(text, i)
}

// Appends the visual rows for one logical line, breaking at the last fitting
// space (falling back to a break between two clusters). A row never holds more
// than `cols` cells, so a wide rune that does not fit starts the next row.
@(private)
editor_wrap_line :: proc(rows: ^[dynamic]Visual_Row, text: string, line_start, line_end, cols, line_index, tab_width: int) {
    // With wrapping off cols is max(int), so the walk below can never break the
    // line — skip it rather than decoding every rune in the buffer per rebuild.
    if line_start == line_end || cols == max(int) {
        append(rows, Visual_Row{line_start, line_end, line_index, true, false, false})
        return
    }

    seg_start  := line_start
    col        := 0
    last_break := -1 // byte offset just after the most recent space in this segment
    first      := true
    i          := line_start
    for i < line_end {
        cells, next := editor_cluster_cells(text[:line_end], i, col, tab_width)
        // One cluster always fits an empty row, or a 1-column pane would loop.
        if col + cells > cols && i > seg_start {
            brk := last_break > seg_start ? last_break : i
            append(rows, Visual_Row{seg_start, brk, line_index, first, false, false})
            first = false
            seg_start = brk
            col = 0
            last_break = -1
            i = brk
            continue
        }
        col += cells
        if text[i] == ' ' {
            last_break = next
        }
        i = next
    }
    append(rows, Visual_Row{seg_start, line_end, line_index, first, false, false})
}

// Index of the earliest visual row that owns byte offset `pos`; the last row
// when no row owns it (a collapsed fold hides it) and 0 when empty. Row extents
// ascend, so this is a binary search for the first row ending at or after `pos`.
@(private)
editor_visual_row_index :: proc(editor: ^Editor, pos: int) -> int {
    rows := editor.visual_rows[:]
    low, high := 0, len(rows)
    for low < high {
        mid := low + (high - low) / 2
        if rows[mid].end < pos {
            low = mid + 1
        } else {
            high = mid
        }
    }
    if low < len(rows) && rows[low].start <= pos {
        if rows[low].lens && low + 1 < len(rows) {
            return low + 1
        }
        // A wrap point belongs to the row it starts, not the one it ends.
        if rows[low].end == pos && editor_row_continues(editor, low) {
            return low + 1
        }
        return low
    }
    return max(0, len(rows) - 1)
}

// Whether the row after `index` continues the same line past a soft wrap.
editor_row_continues :: proc(editor: ^Editor, index: int) -> bool {
    return index + 1 < len(editor.visual_rows) && !editor.visual_rows[index + 1].first && !editor.visual_rows[index + 1].spacer
}

// `pos` in row `index`, moved off the row's end when that end is a wrap point
// and so shows on the next row.
@(private = "file")
editor_clamp_to_row :: proc(editor: ^Editor, text: string, index, pos: int) -> int {
    row := editor.visual_rows[index]
    if pos < row.end || row.end <= row.start || !editor_row_continues(editor, index) {
        return pos
    }
    return max(row.start, textedit.grapheme_prev(text, row.end))
}

// Byte offset at display column `col` within [start, end]. Columns are counted
// from the row start, so a wrapped continuation row restarts its tab stops —
// which is what the renderer draws, since the row begins at x 0 of the text area.
@(private = "file")
editor_byte_at_col :: proc(text: string, start, end, col, tab_width: int) -> int {
    return start + textedit.display_offset(text[start:end], col, tab_width)
}

// Asks the owner whether the character just inserted should trigger on-type
// formatting. Only for a single collapsed cursor, and only while no completion
// popup is up, since a formatting edit would move the prefix out from under it.
editor_request_on_type :: proc(editor: ^Editor, char: string) {
    if !editor.on_type_enabled || editor.on_type == nil || editor.completion_active || editor.state == nil {
        return
    }
    if len(editor.state.cursors) != 1 {
        return
    }
    cursor := textedit.primary_cursor(editor.state)
    if cursor.caret != cursor.anchor {
        return
    }
    editor.on_type(editor.on_type_data, editor, editor.state, cursor.caret, char)
}

// Inserts a typed character, auto-pairing brackets and quotes.
editor_type_rune :: proc(editor: ^Editor, r: rune) {
    state := editor.state
    // `{` at the end of a line opens a three-line block; elsewhere a plain pair.
    if r == '{' && textedit.brace_block_applies(state) {
        textedit.insert_brace_block(state)
    } else if r == '*' && textedit.block_comment_applies(state) {
        textedit.insert_block_comment(state)
    } else if close, ok := textedit.auto_close_for(r); ok {
        textedit.insert_pair(state, r, close)
    } else if textedit.is_close_bracket(r) {
        textedit.insert_or_step(state, r)
    } else if textedit.is_quote(r) {
        textedit.insert_quote(state, r)
    } else {
        buffer, width := utf8.encode_rune(r)
        textedit.insert_text(state, string(buffer[:width]))
    }
}

// Whether Escape has something to close in the editor: a popup, a snippet session or extra cursors.
editor_has_popup :: proc(editor: ^Editor) -> bool {
    if editor.completion_active || editor.signature_active || editor.hover_active || editor.snippet_active {
        return true
    }
    return editor.state != nil && len(editor.state.cursors) > 1
}

editor_handle_key :: proc(editor: ^Editor, event: ui.Key_Event) -> bool {
    state    := editor.state
    alt_only := (.Alt in event.mods) && !(.Ctrl in event.mods)

    // A caret jump or Escape dismisses the signature popup; typing arguments
    // (Text_Input, not Key_Press) and Left/Right between them leave it up.
    if editor.signature_active {
        #partial switch event.key {
        case .Escape, .Enter, .Up, .Down, .Page_Up, .Page_Down:
            editor_clear_signature(editor)
        }
    }

    // A live snippet session owns Tab and Escape, but only while no popup is up:
    // the popup keeps them, and accepting from it starts a new session anyway.
    if editor.snippet_active && !editor.completion_active && !(.Ctrl in event.mods) && !(.Alt in event.mods) {
        #partial switch event.key {
        case .Tab:
            editor_snippet_advance(editor, .Shift in event.mods ? -1 : 1)
            editor_scroll_to_caret(editor)
            return true
        case .Escape:
            editor_end_snippet(editor)
            return true
        case .Enter:
            editor_end_snippet(editor) // then handled below, so the newline lands
        }
    }

    // While the popup is up it owns the plain navigation and accept keys. A
    // modifier chord closes it and runs normally; Backspace/Delete refresh it.
    if editor.completion_active {
        if (.Ctrl in event.mods) || (.Alt in event.mods) {
            editor_dismiss_completion(editor)
        } else {
            #partial switch event.key {
            case .Up:
                n := len(editor.completion_rows)
                editor.completion_selected = (editor.completion_selected - 1 + n) % n
                return true
            case .Down:
                n := len(editor.completion_rows)
                editor.completion_selected = (editor.completion_selected + 1) % n
                return true
            case .Tab:
                editor_accept_completion(editor)
                return true
            case .Enter:
                // Shift+Enter accepts the suggestion; a plain Enter dismisses the
                // popup and inserts a newline as usual (handled below).
                if (.Shift in event.mods) || editor.completion_choice {
                    editor_accept_completion(editor)
                    return true
                }
                editor_dismiss_completion(editor)
            case .Escape:
                editor_dismiss_completion(editor)
                return true
            case .Left, .Right, .Home, .End, .Page_Up, .Page_Down:
                editor_dismiss_completion(editor) // then handled below
            case .Backspace, .Delete:
            // refreshed after the edit in the cases below
            case:
            }
        }
    }

    // alt+number: relative line down, alt+shift+number: relative line up. The
    // digits make one count, applied when alt is released (see .Key_Release), so
    // a distance of ten or more is reachable.
    if alt_only {
        if digit, is_digit := editor_key_digit(event.key); is_digit {
            // A held digit must not repeat itself into the count.
            if !(event.action == .Repeat) {
                editor_push_jump_digit(editor, digit, .Shift in event.mods)
            }
            return true
        }
    }
    // Any other key ends the sequence, so an abandoned count never applies later.
    // A modifier press is not one: shift is taken part-way through a count.
    if !key_is_modifier(event.key) {
        editor_cancel_jump(editor)
    }

    // The chords keybinds.json can move come first; the keys below are fixed.
    if action, extend := keymap_lookup(event.key, event.mods); action != .None {
        if editor_run_action(editor, action, extend) {
            if editor.on_action != nil {
                editor.on_action(editor.action_data, action_name(action))
            }
            return true
        }
    }

    extend := .Shift in event.mods
    #partial switch event.key {
    case .Backspace:
        textedit.delete_backward(state)
        if !(editor.completion_semantic && editor_request_completion(editor)) {
            editor_update_completion(editor)
        }
    case .Delete:
        textedit.delete_forward(state)
        if !(editor.completion_semantic && editor_request_completion(editor)) {
            editor_update_completion(editor)
        }
    case .Enter:
        textedit.insert_newline(state)
        editor_request_on_type(editor, "\n")
    case .Left:
        textedit.move_horizontal(state, -1, extend)
    case .Right:
        textedit.move_horizontal(state, 1, extend)
    case .Up:
        editor_move_visual(editor, -1, extend)
    case .Down:
        editor_move_visual(editor, 1, extend)
    case:
        return false
    }
    editor_refresh_signature(editor)
    editor_scroll_to_caret(editor)
    return true
}

editor_zoom :: proc(editor: ^Editor, delta: i32) {
    editor_set_font_size(editor, editor.font_size + delta)
}

editor_set_font_size :: proc(editor: ^Editor, size: i32) {
    editor.font_size = clamp(size, 10, 32)
    editor_clamp_scroll(editor)
}

editor_toggle_whitespace :: proc(editor: ^Editor) {
    editor.show_whitespace = !editor.show_whitespace
}

editor_toggle_wrap :: proc(editor: ^Editor) {
    editor.wrap = !editor.wrap
    editor_ensure_visual_rows(editor)
    editor_clamp_scroll(editor)
}

// A no-op without a buffer: the menu route has no key-handler guard in front of it.
editor_copy :: proc(editor: ^Editor) {
    if editor == nil || editor.state == nil {
        return
    }
    payload, _ := textedit.copy_payload(editor.state, context.temp_allocator)
    if payload != "" {
        ui.set_clipboard_text(payload)
        editor_note_clipboard(editor, payload)
    }
}

@(private = "file")
editor_note_clipboard :: proc(editor: ^Editor, text: string) {
    if editor.on_clipboard != nil {
        editor.on_clipboard(editor.clipboard_data, text)
    }
}

editor_cut :: proc(editor: ^Editor) {
    if editor == nil || editor.state == nil {
        return
    }
    payload, had_selection := textedit.copy_payload(editor.state, context.temp_allocator)
    if payload == "" {
        return
    }
    ui.set_clipboard_text(payload)
    editor_note_clipboard(editor, payload)
    if !had_selection {
        textedit.select_line(editor.state)
    }
    textedit.delete_backward(editor.state)
}

editor_paste :: proc(editor: ^Editor) {
    if editor == nil || editor.state == nil {
        return
    }
    clip := ui.clipboard_text()
    if clip == "" {
        return
    }
    // The buffer stores \n only; Windows clipboard text arrives as \r\n.
    normalized, _ := strings.replace_all(clip, "\r\n", "\n", context.temp_allocator)
    normalized, _ = strings.replace_all(normalized, "\r", "\n", context.temp_allocator)
    if normalized != "" {
        editor_note_clipboard(editor, normalized)
        textedit.insert_text(editor.state, normalized)
    }
}

// Row height, view height and the top of the caret row in content space.
// Needs the visual row map to be current.
@(private = "file")
editor_caret_metrics :: proc(editor: ^Editor, caret: int) -> (line_height, view_height, caret_top: f32) {
    line_height = cast(f32)font.line_height(editor.font_size)
    view_height = editor.view.h
    caret_top = cast(f32)editor_visual_row_index(editor, caret) * line_height
    return
}

// Scrolls the caret line to center; repeated calls without the caret moving
// cycle center -> top -> bottom.
editor_recenter :: proc(editor: ^Editor) {
    if editor.state == nil {
        return
    }
    editor_ensure_visual_rows(editor)
    caret := textedit.primary_cursor(editor.state).caret
    if caret != editor.recenter_caret {
        editor.recenter_phase = 0
        editor.recenter_caret = caret
    } else {
        editor.recenter_phase = (editor.recenter_phase + 1) % 3
    }

    line_height, view_height, caret_top := editor_caret_metrics(editor, caret)
    switch editor.recenter_phase {
    case 0:
        editor.scroll_y = caret_top - (view_height - line_height) * 0.5
    case 1:
        editor.scroll_y = caret_top
    case 2:
        editor.scroll_y = caret_top - (view_height - line_height)
    }
    editor_clamp_scroll(editor)
}

// Scrolls the caret line to the middle of the view, for a jump to a new place.
// Sets the recenter cycle to its center phase.
editor_center_on_caret :: proc(editor: ^Editor) {
    if editor.state == nil {
        return
    }
    editor_ensure_visual_rows(editor)
    caret                               := textedit.primary_cursor(editor.state).caret
    line_height, view_height, caret_top := editor_caret_metrics(editor, caret)
    editor.scroll_y = caret_top - (view_height - line_height) * 0.5
    editor.recenter_phase = 0
    editor.recenter_caret = caret
    editor_clamp_scroll(editor)
}

COMPLETION_MIN_PREFIX :: 1
COMPLETION_MAX_ITEMS  :: 50
COMPLETION_MAX_ROWS   :: 8

@(private = "file")
editor_is_word_byte :: proc(b: u8) -> bool {
    return b == '_' || (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b >= 0x80
}

@(private = "file")
editor_is_word_rune :: proc(r: rune) -> bool {
    return r == '_' || (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r >= 0x80
}

@(private)
editor_dismiss_completion :: proc(editor: ^Editor) {
    if !editor.completion_active && len(editor.completion_rows) == 0 {
        return
    }
    editor.completion_active = false
    for row in editor.completion_rows {
        editor_completion_free(row)
    }
    clear(&editor.completion_rows)
    editor.completion_selected = 0
    editor.completion_prefix = 0
    editor.completion_full = false
    editor.completion_choice = false
    delete(editor.completion_word)
    editor.completion_word = ""
}

@(private = "file")
editor_completion_free :: proc(row: Completion_Item) {
    delete(row.text)
    delete(row.insert)
    delete(row.filter)
    delete(row.note)
}

// Rebuilds the candidate list: distinct words elsewhere in the buffer sharing
// the typed prefix. Single collapsed cursor only; empty results dismiss the popup.
@(private = "file")
editor_update_completion :: proc(editor: ^Editor) {
    if len(editor.state.cursors) != 1 || textedit.has_any_selection(editor.state) {
        editor_dismiss_completion(editor)
        return
    }

    txt   := textedit.text(editor.state)
    caret := textedit.primary_cursor(editor.state).caret
    start := caret
    for start > 0 && editor_is_word_byte(txt[start - 1]) {
        start -= 1
    }
    prefix := txt[start:caret]
    // Only complete at the end of a word and once enough has been typed.
    if len(prefix) < COMPLETION_MIN_PREFIX || (caret < len(txt) && editor_is_word_byte(txt[caret])) {
        editor_dismiss_completion(editor)
        return
    }

    if editor.completion_full {
        switch editor_narrow_completion(editor, txt, start, prefix) {
        case .Kept:
            editor_hold_completion(editor, txt, start, prefix, true)
            return
        case .Empty:
            editor_dismiss_completion(editor)
            return
        case .Rescan:
        }
    }

    for row in editor.completion_rows {
        editor_completion_free(row)
    }
    clear(&editor.completion_rows)

    seen   := make(map[string]bool, 0, context.temp_allocator) // keys borrow txt
    capped := false
    i      := 0
    for i < len(txt) {
        if !editor_is_word_byte(txt[i]) {
            i += 1
            continue
        }
        word_start := i
        for i < len(txt) && editor_is_word_byte(txt[i]) {
            i += 1
        }
        if word_start == start {
            continue // the word currently being typed
        }
        word := txt[word_start:i]
        if len(word) <= len(prefix) || !strings.has_prefix(word, prefix) {
            continue
        }
        if seen[word] {
            continue
        }
        seen[word] = true
        append(&editor.completion_rows, Completion_Item{text = strings.clone(word)})
        if len(editor.completion_rows) >= COMPLETION_MAX_ITEMS {
            capped = true
            break
        }
    }

    if len(editor.completion_rows) == 0 {
        editor_dismiss_completion(editor)
        return
    }
    editor_hold_completion(editor, txt, start, prefix, !capped)
}

// Records what the list was built from and shows it. `full` says every match is
// in it, which is what editor_narrow_completion needs to narrow instead of
// asking again.
@(private = "file")
editor_hold_completion :: proc(editor: ^Editor, txt: string, start: int, prefix: string, full: bool) {
    delete(editor.completion_word)
    editor.completion_word = strings.clone(prefix)
    editor.completion_start = start
    editor.completion_rev = editor.state.revision
    editor.completion_size = len(txt)
    editor.completion_full = full
    editor.completion_choice = false
    editor.completion_active = true
    editor.completion_prefix = len(prefix)
    editor.completion_selected = 0
}

@(private = "file")
Narrow_Result :: enum {
    Rescan, // the list can't be reused; scan the buffer
    Kept,   // narrowed to the candidates that still match
    Empty,  // narrowed to nothing, and a scan would find nothing either
}

// Drops the candidates that no longer match the longer prefix, and moves each
// named range by the typed characters. `.Empty` is final only for a full list.
@(private = "file")
editor_narrow_completion :: proc(editor: ^Editor, txt: string, start: int, prefix: string) -> Narrow_Result {
    grown := len(prefix) - len(editor.completion_word)
    if !editor.completion_active || grown <= 0 {
        return .Rescan
    }
    if editor.completion_start != start || editor.completion_rev + 1 != editor.state.revision {
        return .Rescan
    }
    if editor.completion_size + grown != len(txt) || !strings.has_prefix(prefix, editor.completion_word) {
        return .Rescan
    }
    typed_at := editor.completion_start + len(editor.completion_word)

    kept := 0
    for row in editor.completion_rows {
        if editor_completion_matches(row, prefix) {
            row := row
            if row.owner_id != 0 && row.start >= 0 {
                if row.start > typed_at {
                    row.start += grown
                }
                if row.end >= typed_at {
                    row.end += grown
                }
            }
            editor.completion_rows[kept] = row
            kept += 1
            continue
        }
        editor_completion_free(row)
    }
    resize(&editor.completion_rows, kept)
    return kept == 0 ? .Empty : .Kept
}

// Inserts the selected candidate over its range, or past the typed prefix. A
// snippet opens a session. Then calls on_completion_accept.
@(private = "file")
editor_accept_completion :: proc(editor: ^Editor) {
    if !editor.completion_active || len(editor.completion_rows) == 0 {
        return
    }
    if editor.completion_choice {
        editor_accept_choice(editor)
        return
    }
    row              := editor.completion_rows[editor.completion_selected]
    txt              := textedit.text(editor.state)
    caret            := textedit.primary_cursor(editor.state).caret
    text, start, end := editor_completion_target(editor, row, txt, caret)
    // The row is freed with the list below, so its strings must not outlive it.
    text = strings.clone(text, context.temp_allocator)
    owner_id := row.owner_id
    snippet  := row.snippet
    editor_dismiss_completion(editor)

    delta := 0
    if snippet {
        delta = editor_insert_snippet(editor, text, start, end)
    } else if start != end || text != "" {
        if textedit.replace_range(editor.state, start, end - start, text) == .None {
            delta = len(text) - (end - start)
        }
        // A live session takes the word into its stop, or ends when it left the snippet.
        editor_snippet_sync(editor)
    }
    if owner_id != 0 && editor.on_completion_accept != nil {
        editor.on_completion_accept(editor.completion_accept_data, editor, editor.state, owner_id, start, delta)
    }
    editor_scroll_to_caret(editor)
}

// Replaces [start, end) with the parsed template and opens a session on its
// stops, the caret landing on the first. Inside the active stop of a live
// session it nests in that session. Returns the byte length change.
@(private = "file")
editor_insert_snippet :: proc(editor: ^Editor, template: string, start, end: int) -> int {
    editor_snippet_sync(editor)
    nest_at := -1 // offset of `start` in the active stop; -1 opens a new session
    if editor.snippet_active && len(editor.snippet_stops) > 0 {
        if active := editor.snippet_stops[editor.snippet_at]; start >= active.start && end <= active.end {
            nest_at = start - active.start
        }
    }
    if nest_at < 0 {
        editor_end_snippet(editor)
    }
    txt  := textedit.text(editor.state)
    vars := editor.snippet_vars
    vars.line = 1
    line_start := 0
    for i in 0 ..< clamp(start, 0, len(txt)) {
        if txt[i] == '\n' {
            vars.line += 1
            line_start = i + 1
        }
    }
    line_end := line_start
    for line_end < len(txt) && txt[line_end] != '\n' {
        line_end += 1
    }
    vars.line_text = txt[line_start:line_end]
    if lo, hi := textedit.selection_range(textedit.primary_cursor(editor.state)); hi > lo && hi <= len(txt) {
        vars.selection = txt[lo:hi]
    }
    if strings.contains(template, "CLIPBOARD") {
        clip, _ := strings.replace_all(ui.clipboard_text(), "\r\n", "\n", context.temp_allocator)
        vars.clipboard = clip
    }
    if strings.contains(template, "CURRENT_") {
        editor_snippet_clock(&vars)
    }
    if strings.contains(template, "TM_CURRENT_WORD") {
        if lo, hi, ok := textedit.word_range_at(txt, clamp(start, 0, len(txt))); ok {
            vars.word = txt[lo:hi]
        }
    }
    vars.line_comment = editor.comment_prefix
    vars.block_open = editor.comment_block[0]
    vars.block_close = editor.comment_block[1]
    lead := line_start
    for lead < line_end && lead < start && (txt[lead] == ' ' || txt[lead] == '\t') {
        lead += 1
    }

    // Parsed before the edit: the variables above borrow the text it replaces.
    snip := snippet.parse(template, vars)
    snippet.indent(&snip, txt[line_start:lead], textedit.indent_unit(editor.state))
    if textedit.replace_range(editor.state, start, end - start, snip.text) != .None {
        snippet.destroy(&snip)
        return 0
    }
    delta := len(snip.text) - (end - start)
    if nest_at >= 0 {
        // Moves the outer stops over the edit and writes its mirrors.
        editor_snippet_sync(editor)
        if editor.snippet_active {
            editor_snippet_nest(editor, &snip, nest_at)
            return delta
        }
    }
    if len(snip.stops) == 0 {
        textedit.set_single_cursor(editor.state, start + len(snip.text))
        snippet.destroy(&snip)
        return delta
    }

    for stop in snip.stops {
        moved := stop
        moved.start += start
        moved.end += start
        append(&editor.snippet_stops, moved)
    }
    editor.snippet_snip = snip
    editor.snippet_active = true
    editor.snippet_lo = start
    editor.snippet_hi = start + len(snip.text)
    editor_snippet_goto(editor, 0)
    return delta
}

// Adds the stops of `inner`, inserted `at` bytes into the active stop, to the
// live session after the active stop. Takes `inner`. Its `$0` is dropped: the
// outer session goes on past it.
@(private = "file")
editor_snippet_nest :: proc(editor: ^Editor, inner: ^snippet.Snippet, at: int) {
    outer  := &editor.snippet_snip
    active := editor.snippet_stops[editor.snippet_at]
    base   := active.start + at
    top    := 0
    for stop in editor.snippet_stops {
        top = max(top, stop.index)
    }
    exit   := base + len(inner.text)
    exited := false
    nested := make([dynamic]snippet.Stop, 0, len(inner.stops), context.temp_allocator)
    for stop in inner.stops {
        moved := stop
        moved.start += base
        moved.end += base
        if stop.index == 0 {
            if !exited {
                exit, exited = moved.start, true
            }
            continue
        }
        // Indices above the outer ones, so no mirror crosses the two snippets.
        moved.index += top
        if moved.transform > 0 {
            moved.transform += len(outer.transforms)
        }
        moved.choice_first += len(outer.choices)
        moved.depth += active.depth + 1
        append(&nested, moved)
    }
    append(&outer.transforms, ..inner.transforms[:])
    append(&outer.choices, ..inner.choices[:])
    delete(inner.transforms)
    delete(inner.choices)
    delete(inner.stops)
    delete(inner.text)
    inner^ = {}

    if len(nested) == 0 {
        textedit.set_single_cursor(editor.state, exit)
        return
    }
    after := editor.snippet_at + 1
    for after < len(editor.snippet_stops) && editor.snippet_stops[after].index == active.index {
        after += 1
    }
    inject_at(&editor.snippet_stops, after, ..nested[:])
    editor_snippet_goto(editor, after)
}

// Fills the CURRENT_* variables from the local clock, UTC when the zone of the
// machine cannot be read.
@(private = "file")
editor_snippet_clock :: proc(vars: ^snippet.Vars) {
    now    := time.now()
    unix   := time.time_to_unix(now)
    offset := i64(0)
    if region, ok := timezone.region_load("local", context.temp_allocator); ok && region != nil {
        // The zone-local reading, taken as UTC, is the clock moved by the offset.
        if utc, valid := time.time_to_datetime(now); valid {
            if moved, converted := timezone.datetime_to_tz(utc, region); converted {
                moved.tz = nil
                if as_time, made := time.datetime_to_time(moved); made {
                    offset = time.time_to_unix(as_time) - unix
                }
            }
        }
    }
    local                := time.unix(unix + offset, 0)
    year, month, day     := time.date(local)
    hour, minute, second := time.clock(local)
    vars.has_time = true
    vars.year = year
    vars.month = int(month)
    vars.day = day
    vars.weekday = int(time.weekday(local))
    vars.hour = hour
    vars.minute = minute
    vars.second = second
    vars.unix = unix
    vars.utc_offset = int(offset / 60)
}

// Selects one stop and takes the offsets' revision stamp from the buffer as it
// is now. A zero-width stop is a caret, not a selection. A choice stop opens
// its list.
@(private = "file")
editor_snippet_goto :: proc(editor: ^Editor, at: int) {
    stop := editor.snippet_stops[at]
    editor.snippet_at = at
    editor_snippet_select(editor, stop)
    if stop.choice_count > 0 {
        editor_show_choices(editor, stop)
    } else if editor.completion_choice {
        editor_dismiss_completion(editor)
    }
}

@(private = "file")
editor_snippet_select :: proc(editor: ^Editor, stop: snippet.Stop) {
    if stop.end > stop.start {
        textedit.select_range(editor.state, stop.start, stop.end)
    } else {
        textedit.set_single_cursor(editor.state, stop.start)
    }
    editor.snippet_rev = editor.state.revision
}

// Puts the alternatives of a choice stop in the completion popup.
@(private = "file")
editor_show_choices :: proc(editor: ^Editor, stop: snippet.Stop) {
    editor_dismiss_completion(editor)
    choices := editor.snippet_snip.choices[:]
    last    := stop.choice_first + stop.choice_count
    if stop.choice_first < 0 || last > len(choices) {
        return
    }
    for choice in choices[stop.choice_first:last] {
        append(&editor.completion_rows, Completion_Item{text = strings.clone(choice), start = -1, end = -1})
    }
    editor.completion_active = true
    editor.completion_choice = true
}

// Puts the selected alternative over the active stop and selects it again.
@(private = "file")
editor_accept_choice :: proc(editor: ^Editor) {
    text := strings.clone(editor.completion_rows[editor.completion_selected].text, context.temp_allocator)
    editor_dismiss_completion(editor)
    if !editor.snippet_active || len(editor.snippet_stops) == 0 {
        return
    }
    stop := editor.snippet_stops[editor.snippet_at]
    if textedit.replace_range(editor.state, stop.start, stop.end - stop.start, text) != .None {
        editor_end_snippet(editor)
        return
    }
    editor_snippet_sync(editor)
    if editor.snippet_active {
        editor_snippet_select(editor, editor.snippet_stops[editor.snippet_at])
    }
    editor_scroll_to_caret(editor)
}

@(private)
editor_end_snippet :: proc(editor: ^Editor) {
    if !editor.snippet_active && len(editor.snippet_stops) == 0 {
        return
    }
    if editor.completion_choice {
        editor_dismiss_completion(editor)
    }
    editor.snippet_active = false
    clear(&editor.snippet_stops)
    snippet.destroy(&editor.snippet_snip)
    editor.snippet_at = 0
    editor.snippet_lo = 0
    editor.snippet_hi = 0
}

// Moves to the next tabstop number, landing on its first stop — the others of
// that number are its mirrors. Reaching the exit stop places the caret there
// and ends the session, as does stepping past the last stop.
@(private = "file")
editor_snippet_advance :: proc(editor: ^Editor, step: int) {
    if !editor.snippet_active || len(editor.snippet_stops) == 0 {
        return
    }
    stops := editor.snippet_stops[:]
    index := stops[editor.snippet_at].index
    next  := editor.snippet_at + step
    for next >= 0 && next < len(stops) && stops[next].index == index {
        next += step
    }
    if next < 0 {
        return // already on the first stop
    }
    if next >= len(stops) {
        editor_end_snippet(editor)
        return
    }
    for next > 0 && stops[next - 1].index == stops[next].index {
        next -= 1
    }
    exit := stops[next].index == 0
    editor_snippet_goto(editor, next)
    if exit {
        editor_end_snippet(editor)
    }
}

// Moves the stop offsets through every change since the last sync and writes
// what was typed in the active stop into its mirrors. A second cursor, a change
// that left the log, or a caret that left the snippet ends the session.
@(private = "file")
editor_snippet_sync :: proc(editor: ^Editor) {
    if !editor.snippet_active {
        return
    }
    state := editor.state
    if state == nil || len(state.cursors) != 1 {
        editor_end_snippet(editor)
        return
    }
    typed := false
    for editor.snippet_rev < state.revision {
        change, ok := textedit.change_at(state, editor.snippet_rev + 1)
        if !ok {
            editor_end_snippet(editor)
            return
        }
        active := editor.snippet_stops[editor.snippet_at]
        typed ||= change.lo >= active.start && change.old_hi <= active.end
        for &stop, i in editor.snippet_stops {
            // The active stop and the placeholders around it take what is typed at their edges.
            holds    := i == editor.snippet_at || (stop.depth < active.depth && stop.start <= active.start && active.end <= stop.end)
            replaced := change.old_hi > change.lo && stop.start >= change.lo && stop.end <= change.old_hi && stop.end > change.lo && stop.start < change.old_hi
            if !holds && replaced {
                stop.start, stop.end = change.new_hi, change.new_hi
                continue
            }
            stop.start = editor_snippet_map(change, stop.start, false, holds)
            stop.end = editor_snippet_map(change, stop.end, true, holds)
        }
        editor.snippet_lo = editor_snippet_map(change, editor.snippet_lo, false, true)
        editor.snippet_hi = editor_snippet_map(change, editor.snippet_hi, true, true)
        editor.snippet_rev += 1
    }
    if typed && !editor_snippet_mirror(editor) {
        editor_end_snippet(editor)
        return
    }
    if caret := textedit.primary_cursor(state).caret; caret < editor.snippet_lo || caret > editor.snippet_hi {
        editor_end_snippet(editor)
    }
}

// Where `pos` lands after `change`. At a pure insertion on `pos`, a stop that
// grows keeps its start and moves its end; any other stop does the reverse.
@(private = "file")
editor_snippet_map :: proc(change: textedit.Change, pos: int, is_end, grows: bool) -> int {
    switch {
    case pos < change.lo:
        return pos
    case pos > change.old_hi:
        return pos + change.new_hi - change.old_hi
    case change.lo == change.old_hi:
        return is_end == grows ? change.new_hi : pos
    case pos == change.lo:
        return pos
    }
    return change.new_hi
}

// Writes the active stop's text into the other stops of its number, each
// through its own transform, as part of the undo step that changed the text.
// False when the buffer no longer holds the stops where the session has them.
@(private = "file")
editor_snippet_mirror :: proc(editor: ^Editor) -> bool {
    state  := editor.state
    stops  := editor.snippet_stops[:]
    active := stops[editor.snippet_at]
    txt    := textedit.text(state)
    if active.start < 0 || active.end > len(txt) {
        return false
    }
    // The edit below ends the life of `txt`.
    source := strings.clone(txt[active.start:active.end], context.temp_allocator)

    Mirror :: struct {
        stop: int,
        edit: textedit.Replace,
    }
    mirrors := make([dynamic]Mirror, context.temp_allocator)
    edits   := make([dynamic]textedit.Replace, context.temp_allocator)
    for stop, i in stops {
        if i == editor.snippet_at || stop.index != active.index {
            continue
        }
        overlaps := stop.start < active.end && stop.end > active.start
        if overlaps || stop.start < 0 || stop.end > len(txt) || stop.end < stop.start {
            return false
        }
        want := source
        if stop.transform > 0 && stop.transform <= len(editor.snippet_snip.transforms) {
            want = snippet.transform_apply(source, editor.snippet_snip.transforms[stop.transform - 1])
        }
        if txt[stop.start:stop.end] == want {
            continue
        }
        edit := textedit.Replace{start = stop.start, end = stop.end, text = want}
        append(&mirrors, Mirror{stop = i, edit = edit})
        append(&edits, edit)
    }
    if len(edits) == 0 {
        return true
    }

    cursor := textedit.primary_cursor(state)
    if textedit.replace_ranges(state, edits[:], all_or_nothing = true) != len(edits) {
        return false
    }
    textedit.join_last_undo(state)

    // Bytes the edits put before `pos`. An insert at `pos` itself is before a
    // range that starts there and after one that ends there.
    shift :: proc(mirrors: []Mirror, pos: int, is_end: bool) -> int {
        total := 0
        for m in mirrors {
            before := m.edit.end < pos || (m.edit.end == pos && (!is_end || m.edit.start < pos))
            if before {
                total += len(m.edit.text) - (m.edit.end - m.edit.start)
            }
        }
        return total
    }
    for &stop, i in stops {
        mirrored := false
        for m in mirrors {
            if m.stop == i {
                // Its own edit is not before it.
                stop.start += shift(mirrors[:], m.edit.start, true)
                stop.end = stop.start + len(m.edit.text)
                mirrored = true
                break
            }
        }
        if !mirrored {
            stop.start += shift(mirrors[:], stop.start, false)
            stop.end += shift(mirrors[:], stop.end, true)
        }
    }
    for m in mirrors {
        editor.snippet_hi += len(m.edit.text) - (m.edit.end - m.edit.start)
    }
    // A mirror before the active stop moves the caret inside it.
    cursor.caret += shift(mirrors[:], cursor.caret, true)
    cursor.anchor += shift(mirrors[:], cursor.anchor, true)
    cursors := [1]textedit.Cursor{cursor}
    textedit.set_cursors(state, cursors[:])
    editor.snippet_rev = state.revision
    return true
}

editor_key_digit :: proc(key: ui.Key) -> (int, bool) {
    #partial switch key {
    case .Num_0, .Pad_0:
        return 0, true
    case .Num_1, .Pad_1:
        return 1, true
    case .Num_2, .Pad_2:
        return 2, true
    case .Num_3, .Pad_3:
        return 3, true
    case .Num_4, .Pad_4:
        return 4, true
    case .Num_5, .Pad_5:
        return 5, true
    case .Num_6, .Pad_6:
        return 6, true
    case .Num_7, .Pad_7:
        return 7, true
    case .Num_8, .Pad_8:
        return 8, true
    case .Num_9, .Pad_9:
        return 9, true
    }
    return 0, false
}

// Largest count the digits can build. A leaned-on key stops here instead of
// making a number no buffer can answer.
@(private = "file")
JUMP_COUNT_MAX :: 999_999

// Appends a digit to the relative-line jump being typed. The direction comes
// from the last digit, so shift can be taken or dropped mid-count.
@(private = "file")
editor_push_jump_digit :: proc(editor: ^Editor, digit: int, up: bool) {
    if editor.jump_count <= JUMP_COUNT_MAX / 10 {
        editor.jump_count = editor.jump_count * 10 + digit
    }
    editor.jump_up = up
    editor.jump_active = true
}

// Runs the jump the digits made and clears the count. Returns whether one ran.
editor_flush_jump :: proc(editor: ^Editor) -> bool {
    if !editor.jump_active {
        return false
    }
    editor.jump_active = false
    count := editor.jump_count
    up    := editor.jump_up
    editor.jump_count = 0
    editor.jump_up = false
    if count == 0 || editor.state == nil {
        return false
    }
    textedit.move_vertical(editor.state, up ? -count : count, false)
    editor_scroll_to_caret(editor)
    return true
}

// Drops the count without moving.
editor_cancel_jump :: proc(editor: ^Editor) {
    editor.jump_active = false
    editor.jump_count = 0
    editor.jump_up = false
}

// The jump count being typed, for the status bar.
editor_pending_jump :: proc(editor: ^Editor) -> (count: int, up: bool, active: bool) {
    return editor.jump_count, editor.jump_up, editor.jump_active
}

// Seconds the cursor must rest before a hover request fires, and the pixel
// drift that counts as "moved" and cancels the dwell.
HOVER_DWELL_SECS :: 0.45
HOVER_MOVE_TOL   :: 3

// Per-frame hover tick: tracks dwell and resolves one hover once the cursor has
// been still long enough. Movement, or toggling the modifier, resets the dwell
// and hides any popup.
@(private = "file")
editor_handle_hover :: proc(
    // `mod` is ctrl: held, the owner resolves the symbol under the cursor;
    // released, a diagnostic under it explains itself.
    editor: ^Editor,
    mouse: ui.Vec2,
    mod: bool,
    now: f64,
) {
    pointer_moved := mouse != editor.hover_last_mouse
    editor.hover_last_mouse = mouse
    // Runs before the dwell bookkeeping — over the popup there is no text to
    // describe, and moving inside it must not restart the dwell. A resting pointer
    // selects nothing, so the keys keep the selection.
    if row := editor_completion_row_at(editor, mouse); row >= 0 {
        if pointer_moved {
            editor.completion_selected = row
        }
        return
    }
    toggled := mod != editor.hover_mod_down
    editor.hover_mod_down = mod
    moved := abs(mouse.x - editor.hover_probe_pos.x) > HOVER_MOVE_TOL || abs(mouse.y - editor.hover_probe_pos.y) > HOVER_MOVE_TOL
    // Moving the modifier over an already-resting cursor starts a fresh dwell, so
    // neither popup appears the instant the key does, and the one already up goes
    // away rather than standing for the wrong gesture.
    if moved || toggled {
        editor.hover_probe_pos = mouse
        editor.hover_probe_time = now
        editor.hover_probe_offset = -1
        editor_clear_hover(editor)
        return
    }
    if editor.completion_active || (mod && editor.on_hover == nil) {
        return
    }
    // A shown popup or an in-flight request both wait: fire exactly once per
    // dwell, until the cursor moves again.
    if editor.hover_active || editor.hover_probe_offset >= 0 {
        return
    }
    if now - editor.hover_probe_time < HOVER_DWELL_SECS {
        return
    }
    // The gutter carries the diagnostic marker but no symbol, so a dwell there is
    // a diagnostic hover or nothing. editor_pos_at clamps an x left of the text to
    // the row's first byte, which is the line the marker stands for.
    in_gutter := mouse.x < editor.view.x + editor.gutter_width
    if in_gutter && mod {
        return
    }
    pos, ok := editor_pos_at(editor, mouse)
    if !ok {
        return
    }
    editor.hover_probe_offset = pos
    if mod {
        editor.on_hover(editor.hover_data, editor, editor.state, pos)
        return
    }
    if d, has := editor_hover_diagnostic(editor, pos, whole_line = in_gutter); has {
        color := editor_severity_color(editor, d.severity)
        text  := d.message
        if d.code != "" {
            text = strings.concatenate({d.message, " [", d.code, "]"}, context.temp_allocator)
        }
        editor_show_hover(editor, text, d.start, d.end, color)
    }
}

// The diagnostic a plain dwell explains: the one covering `offset`, or, over the
// gutter marker (which stands for the whole line), the worst one on that line.
// A worse severity outranks either way.
@(private)
editor_hover_diagnostic :: proc(editor: ^Editor, offset: int, whole_line: bool) -> (Diagnostic, bool) {
    line := -1
    if whole_line && editor.state != nil {
        line = textedit.state_line_index(editor.state, offset)
    }
    best: Diagnostic
    found := false
    for d in editor.diagnostics {
        if d.message == "" {
            continue
        }
        hit := whole_line ? d.line == line : offset >= d.start && offset < d.end
        if !hit {
            continue
        }
        if !found || d.severity < best.severity {
            best = d
            found = true
        }
    }
    return best, found
}

// Widest a hover popup may grow before its text wraps. The pane bounds the box;
// the constant keeps a long message off a wide screen's full width, where a line
// that far across is no longer readable.
@(private = "file")
HOVER_WRAP_MAX :: 640

// `text` broken on spaces so no line outgrows the popup's width budget. Temporary
// — editor_show_hover clones what it keeps. A compiler message is one long line as
// it arrives, which a narrow pane would otherwise push off the edge.
@(private = "file")
hover_wrapped :: proc(editor: ^Editor, text: string) -> string {
    budget := min(editor.view.w - 32, HOVER_WRAP_MAX)
    if budget < 120 || cast(f32)font.measure(text, editor.font_size) <= budget {
        return text
    }
    b    := strings.builder_make(context.temp_allocator)
    line := "" // the current line, held back until the next word decides it is full
    rest := text
    for word in strings.split_iterator(&rest, " ") {
        if line == "" {
            line = word
            continue
        }
        joined := fmt.tprintf("%s %s", line, word)
        // A word wider than the budget on its own keeps its line rather than being
        // split, so a long path or type name survives as one token.
        if cast(f32)font.measure(joined, editor.font_size) > budget {
            strings.write_string(&b, line)
            strings.write_byte(&b, '\n')
            line = word
            continue
        }
        line = joined
    }
    strings.write_string(&b, line)
    return strings.to_string(b)
}

// Screen x, top y, and line height of byte `offset` (clamped to its visual row).
// ok=false when there is nothing to anchor to.
editor_screen_at :: proc(editor: ^Editor, offset: int) -> (x, y, line_height: f32, ok: bool) {
    if editor.state == nil || len(editor.visual_rows) == 0 {
        return 0, 0, 0, false
    }
    text      := textedit.text(editor.state)
    row_index := editor_visual_row_index(editor, offset)
    row       := editor.visual_rows[row_index]
    lh        := cast(f32)font.line_height(editor.font_size)
    inner_top := editor.view.y
    text_x    := editor_text_x(editor)
    yy        := inner_top - editor.scroll_y + cast(f32)row_index * lh
    col       := clamp(offset, row.start, row.end)
    xx        := text_x +
        cast(f32)font.measure(text[row.start:col], editor.font_size) +
        editor_swatch_offset(editor, text[row.start:row.end], col - row.start) +
        editor_inlay_lead(editor, text, row.start, row.end, col)
    return xx, yy, lh, true
}

// Screen x, top y, and line height of the primary caret. ok=false when there
// is nothing to anchor to.
@(private = "file")
editor_caret_screen :: proc(editor: ^Editor) -> (x, y, line_height: f32, ok: bool) {
    if editor.state == nil {
        return 0, 0, 0, false
    }
    return editor_screen_at(editor, textedit.primary_cursor(editor.state).caret)
}

// Box of the completion popup, its row height, and the index of the first drawn
// row. The popup sits under the caret, flips above when there is no room below
// and is nudged left to stay inside the editor bounds. Shared by the draw and
// the hit-test so the two cannot drift. `ok` is false when no popup is up.
editor_completion_rects :: proc(editor: ^Editor) -> (box: ui.Rect, row_height: f32, top: int, ok: bool) {
    if !editor.completion_active || len(editor.completion_rows) == 0 {
        return
    }
    caret_x, caret_y, lh, caret_ok := editor_caret_screen(editor)
    if !caret_ok {
        return
    }

    visible := min(len(editor.completion_rows), COMPLETION_MAX_ROWS)
    width: f32 = 140
    for row in editor.completion_rows {
        w := cast(f32)font.measure(row.text, editor.font_size) + 24
        if row.note != "" {
            w += cast(f32)font.measure(row.note, editor.font_size) + 12
        }
        if w > width {
            width = w
        }
    }
    width = min(width, 420)

    box_x := caret_x
    box_y := caret_y + lh + 2
    box_h := cast(f32)visible * lh + 4
    if box_x + width > editor.view.x + editor.view.w {
        box_x = editor.view.x + editor.view.w - width - 4
    }
    if box_x < editor.view.x {
        box_x = editor.view.x
    }
    if box_y + box_h > editor.view.y + editor.view.h {
        box_y = caret_y - box_h - 2 // flip above the caret
    }

    // Keep the selected item in view when the list is longer than the popup.
    top = max(editor.completion_selected - visible + 1, 0)
    return ui.Rect{box_x, box_y, width, box_h}, lh, top, true
}

// Index of the candidate under `point`, or -1 when the point is off the rows.
@(private)
editor_completion_row_at :: proc(editor: ^Editor, point: ui.Vec2) -> int {
    box, lh, top, ok := editor_completion_rects(editor)
    if !ok || lh <= 0 || !ui.rect_contains(box, point) {
        return -1
    }
    row := top + cast(int)((point.y - (box.y + 2)) / lh)
    if row < top || row >= top + COMPLETION_MAX_ROWS || row >= len(editor.completion_rows) {
        return -1
    }
    return row
}

@(private = "file")
editor_hex_value :: proc(b: u8) -> (u8, bool) {
    switch b {
    case '0' ..= '9':
        return b - '0', true
    case 'a' ..= 'f':
        return b - 'a' + 10, true
    case 'A' ..= 'F':
        return b - 'A' + 10, true
    }
    return 0, false
}

@(private = "file")
editor_is_hex_digit :: proc(b: u8) -> bool {
    _, ok := editor_hex_value(b)
    return ok
}

// Parses the hex digits of a color literal (no leading `#`). Accepts the CSS
// lengths: 3 (RGB), 4 (RGBA), 6 (RRGGBB), 8 (RRGGBBAA); short forms expand each
// nibble to a byte (f -> ff).
@(private = "file")
editor_parse_hex_color :: proc(digits: string) -> (ui.Color, bool) {
    v: [8]u8
    for i in 0 ..< len(digits) {
        d, ok := editor_hex_value(digits[i])
        if !ok {
            return {}, false
        }
        v[i] = d
    }
    switch len(digits) {
    case 3:
        return ui.Color{v[0] * 17, v[1] * 17, v[2] * 17, 255}, true
    case 4:
        return ui.Color{v[0] * 17, v[1] * 17, v[2] * 17, v[3] * 17}, true
    case 6:
        return ui.Color{v[0] * 16 + v[1], v[2] * 16 + v[3], v[4] * 16 + v[5], 255}, true
    case 8:
        return ui.Color{v[0] * 16 + v[1], v[2] * 16 + v[3], v[4] * 16 + v[5], v[6] * 16 + v[7]}, true
    }
    return {}, false
}

// Padding kept on each side of a swatch inside its reserved gap.
SWATCH_PAD :: 3

// Fraction of the character height a swatch fills; the rest is top/bottom
// padding so the square sits centered with air around it, like a code editor's.
SWATCH_SCALE :: 0.7

// Upper bound on swatches tracked per visual row; extras beyond it are ignored.
MAX_ROW_SWATCHES :: 64

// One hex color found in a row, in row-relative bytes. `anchor` is where the
// reserved gap opens (before the literal and any opening quote).
Row_Swatch :: struct {
    anchor: int,
    color:  ui.Color,
}

// Width reserved for one swatch: the square plus padding on both sides.
editor_swatch_span :: proc(editor: ^Editor) -> f32 {
    return cast(f32)editor.font_size * SWATCH_SCALE + 2 * SWATCH_PAD
}

// Finds every hex color literal in `s` (a row's text), recording its color and
// the byte at which its reserved gap opens. Returns how many were written.
editor_scan_swatches :: proc(s: string, out: []Row_Swatch) -> int {
    count := 0
    i     := 0
    for i < len(s) && count < len(out) {
        if s[i] != '#' {
            i += 1
            continue
        }
        j := i + 1
        for j < len(s) && editor_is_hex_digit(s[j]) {
            j += 1
        }
        n           := j - i - 1
        // `#define` starts with the hex run "def"; a literal ends at a word end.
        at_word_end := j >= len(s) || !editor_is_word_byte(s[j])
        if at_word_end && (n == 3 || n == 4 || n == 6 || n == 8) {
            if color, ok := editor_parse_hex_color(s[i + 1:j]); ok {
                anchor := i
                if anchor > 0 && s[anchor - 1] == '"' {
                    anchor -= 1
                }
                out[count] = Row_Swatch{anchor = anchor, color = color}
                count += 1
            }
        }
        i = max(j, i + 1)
    }
    return count
}

// Horizontal space reserved by swatches at or before row-relative byte `rel`,
// so callers can shift text/caret/selection x-positions to match the gaps
// opened by editor_draw_row_text.
@(private = "file")
editor_swatch_offset :: proc(editor: ^Editor, row_text: string, rel: int) -> f32 {
    swatches: [MAX_ROW_SWATCHES]Row_Swatch
    count := editor_scan_swatches(row_text, swatches[:])
    return editor_swatch_offset_scanned(swatches[:count], editor_swatch_span(editor), rel)
}

// Same as editor_swatch_offset, against a swatch list the caller already
// scanned — for a caller querying many offsets on one row, so the row is not
// re-scanned per query.
@(private = "file")
editor_swatch_offset_scanned :: proc(swatches: []Row_Swatch, span: f32, rel: int) -> f32 {
    total: f32 = 0
    for swatch in swatches {
        if swatch.anchor <= rel {
            total += span
        }
    }
    return total
}

// Opens `rows` empty rows below `line` for the owner's nodes. One zone at a time.
editor_set_zone :: proc(editor: ^Editor, line, rows: int) {
    if editor.state == nil || rows <= 0 {
        editor_clear_zone(editor)
        return
    }
    editor.zone_offset = textedit.state_line_start(editor.state, line)
    editor.zone_rows = rows
    editor.zone_revision = editor.state.revision
    editor.rows_stale = true
}

editor_clear_zone :: proc(editor: ^Editor) {
    if editor.zone_rows > 0 {
        editor.rows_stale = true
    }
    editor.zone_rows = 0
}

// The line the zone follows; false when there is none, or an edit removed its line.
editor_zone_line :: proc(editor: ^Editor) -> (int, bool) {
    editor_remap_zone(editor)
    if editor.zone_rows <= 0 || editor.state == nil {
        return 0, false
    }
    return textedit.state_line_index(editor.state, editor.zone_offset), true
}

// The screen rect of the zone's rows; false when there is none or a fold hides it.
editor_zone_rect :: proc(editor: ^Editor) -> (ui.Rect, bool) {
    editor_ensure_visual_rows(editor)
    for row, i in editor.visual_rows {
        if row.spacer && !row.lens {
            lh := cast(f32)font.line_height(editor.font_size)
            return ui.Rect{editor.view.x, editor.view.y - editor.scroll_y + cast(f32)i * lh, editor.view.w, cast(f32)editor.zone_rows * lh}, true
        }
    }
    return {}, false
}

// Moves the zone through the changes since `zone_revision`; a deleted line drops it.
@(private = "file")
editor_remap_zone :: proc(editor: ^Editor) {
    state := editor.state
    if state == nil || editor.zone_rows <= 0 || editor.zone_revision == state.revision {
        return
    }
    offset := editor.zone_offset
    for revision := editor.zone_revision + 1; revision <= state.revision; revision += 1 {
        change, ok := textedit.change_at(state, revision)
        if !ok || offset > change.lo && offset < change.old_hi {
            editor_clear_zone(editor)
            return
        }
        if offset >= change.old_hi && offset > change.lo {
            offset += change.new_hi - change.old_hi
        }
    }
    line := textedit.state_line_index(state, min(offset, len(textedit.text(state))))
    editor.zone_offset = textedit.state_line_start(state, line)
    editor.zone_revision = state.revision
    editor.rows_stale = true
}

// The nearest row at or past `index` that is not a spacer, looking the way `delta` moves.
@(private = "file")
editor_content_row :: proc(editor: ^Editor, index, delta: int) -> int {
    rows := editor.visual_rows[:]
    step := delta < 0 ? -1 : 1
    i    := index
    for i >= 0 && i < len(rows) && rows[i].spacer {
        i += step
    }
    if i < 0 || i >= len(rows) {
        i = index
        for i >= 0 && i < len(rows) && rows[i].spacer {
            i -= step
        }
    }
    return clamp(i, 0, len(rows) - 1)
}

// One use of the symbol at the caret, over [start, end).
Occurrence :: struct {
    start: int,
    end:   int,
    write: bool, // a declaration or a store
}

// Virtual text drawn before the byte at `offset`.
Inlay :: struct {
    offset:    int,
    label:     string, // borrowed
    parameter: bool,   // a parameter name; else a type
    pad_left:  bool,
    pad_right: bool,
}

// Padding inside an inlay pill, and the space a padded side keeps to the text.
INLAY_PAD    :: 3
INLAY_MARGIN :: 4

// The font size inlay labels are drawn at.
editor_inlay_font_size :: proc(editor: ^Editor) -> i32 {
    return max(editor.font_size - 2, 8)
}

// The gap an inlay opens: its label, padding and margins.
editor_inlay_width :: proc(editor: ^Editor, inlay: Inlay) -> f32 {
    w := cast(f32)font.measure(inlay.label, editor_inlay_font_size(editor)) + 2 * INLAY_PAD
    if inlay.pad_left {
        w += INLAY_MARGIN
    }
    if inlay.pad_right {
        w += INLAY_MARGIN
    }
    return w
}

// The inlays drawn on the visual row [row_start, row_end) of `text`. One at row_end belongs to the
// row only when the row ends its line.
editor_row_inlays :: proc(editor: ^Editor, text: string, row_start, row_end: int) -> []Inlay {
    inlays := editor.inlays
    lo, hi := 0, len(inlays)
    for lo < hi {
        mid := (lo + hi) / 2
        if inlays[mid].offset < row_start {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    ends_line := row_end >= len(text) || text[row_end] == '\n'
    end       := lo
    for end < len(inlays) && (inlays[end].offset < row_end || inlays[end].offset == row_end && ends_line) {
        end += 1
    }
    return inlays[lo:end]
}

// The width the inlays of a row open at or before byte `at`.
editor_inlay_lead :: proc(editor: ^Editor, text: string, row_start, row_end, at: int) -> f32 {
    total: f32
    for inlay in editor_row_inlays(editor, text, row_start, row_end) {
        if inlay.offset > at {
            break
        }
        total += editor_inlay_width(editor, inlay)
    }
    return total
}

// Highest-severity diagnostic on logical line `line`, if any, for the gutter dot. A line with
// only information or hints has none.
editor_line_diagnostic :: proc(editor: ^Editor, line: int) -> (Diagnostic_Severity, bool) {
    found := false
    worst := Diagnostic_Severity.Warning
    for d in editor.diagnostics {
        if d.line != line || d.severity >= .Information {
            continue
        }
        found = true
        if d.severity == .Error {
            return .Error, true
        }
    }
    return worst, found
}

// The squiggle and hover color of `severity`.
editor_severity_color :: proc(editor: ^Editor, severity: Diagnostic_Severity) -> ui.Color {
    switch severity {
    case .Error:
        return editor.diagnostic_error_color
    case .Warning:
        return editor.diagnostic_warn_color
    case .Information, .Hint:
        return editor.diagnostic_hint_color
    }
    return editor.diagnostic_error_color
}

// Visual x-position of rune boundary `pos` (a byte offset at or past row.start):
// measured text width plus any swatch gaps opened before it.
@(private = "file")
editor_row_width_at :: proc(editor: ^Editor, text: string, row: Visual_Row, swatches: []Row_Swatch, span: f32, pos: int) -> f32 {
    return cast(f32)font.measure(text[row.start:pos], editor.font_size) +
        editor_swatch_offset_scanned(swatches, span, pos - row.start) +
        editor_inlay_lead(editor, text, row.start, row.end, pos)
}

editor_pos_at :: proc(editor: ^Editor, position: ui.Vec2) -> (int, bool) {
    editor_ensure_visual_rows(editor)
    if len(editor.visual_rows) == 0 {
        return 0, false
    }
    text        := textedit.text(editor.state)
    line_height := cast(f32)font.line_height(editor.font_size)
    inner_top   := editor.view.y
    text_x      := editor_text_x(editor)

    target := cast(int)((position.y - (inner_top - editor.scroll_y)) / line_height)
    target = clamp(target, 0, len(editor.visual_rows) - 1)
    if editor.visual_rows[target].lens {
        return editor.visual_rows[target].start, true
    }
    if editor.visual_rows[target].spacer {
        target = editor_content_row(editor, target, -1)
        return editor.visual_rows[target].end, true
    }
    row      := editor.visual_rows[target]
    target_x := position.x - text_x

    row_text := text[row.start:row.end]
    swatches: [MAX_ROW_SWATCHES]Row_Swatch
    swatch_count := editor_scan_swatches(row_text, swatches[:])
    span         := editor_swatch_span(editor)

    // Grapheme-cluster byte offsets in the row, so the hit test below can binary
    // search instead of re-measuring the growing prefix at every byte —
    // O(row length * log row length) instead of O(row length squared). Clusters,
    // not runes, so a click never lands inside one.
    boundaries := make([dynamic]int, 0, len(row_text) + 1, context.temp_allocator)
    append(&boundaries, row.start)
    for p := row.start; p < row.end; {
        p = min(textedit.grapheme_next(text, p), row.end)
        append(&boundaries, p)
    }
    cluster_count := len(boundaries) - 1

    lo, hi := 0, cluster_count
    for lo < hi {
        mid          := (lo + hi) / 2
        width_before := editor_row_width_at(editor, text, row, swatches[:swatch_count], span, boundaries[mid])
        width_after  := editor_row_width_at(editor, text, row, swatches[:swatch_count], span, boundaries[mid + 1])
        if target_x < (width_before + width_after) / 2 {
            hi = mid
        } else {
            lo = mid + 1
        }
    }
    return editor_clamp_to_row(editor, text, target, boundaries[lo]), true
}

// Byte range of the word under `mouse` while ctrl is held: the go-to-definition
// affordance the view underlines. Recomputed every frame, not gated on the hover
// dwell or on an async result. ok=false when ctrl is up or there is no word.
editor_link_range :: proc(editor: ^Editor, mouse: ui.Vec2, mods: ui.Mod_Set) -> (start, end: int, ok: bool) {
    if editor == nil || editor.state == nil || !(.Ctrl in mods) {
        return 0, 0, false
    }
    pos, hit := editor_pos_at(editor, mouse)
    if !hit {
        return 0, 0, false
    }
    return textedit.word_range_at(textedit.text(editor.state), pos)
}

// Click: places a single caret at the position.
editor_place_caret_at :: proc(editor: ^Editor, position: ui.Vec2) {
    if pos, ok := editor_pos_at(editor, position); ok {
        textedit.set_single_cursor(editor.state, pos)
    }
}

// Reports whether byte offset `at` is inside a non-empty selection.
editor_in_selection :: proc(editor: ^Editor, at: int) -> bool {
    for cursor in editor.state.cursors {
        lo, hi := textedit.selection_range(cursor)
        if lo < hi && at >= lo && at <= hi {
            return true
        }
    }
    return false
}

// Drag / shift-click: extends the selection to the position, keeping the anchor.
editor_select_to :: proc(editor: ^Editor, position: ui.Vec2) {
    if pos, ok := editor_pos_at(editor, position); ok {
        anchor := textedit.primary_cursor(editor.state).anchor
        textedit.select_range(editor.state, anchor, pos)
        editor_scroll_to_caret(editor)
    }
}

// Word-drag after a double-click: extends by whole words, always covering the
// double-clicked word (word_lo..word_hi).
editor_word_select_to :: proc(editor: ^Editor, position: ui.Vec2) {
    pos, ok := editor_pos_at(editor, position)
    if !ok {
        return
    }
    txt           := textedit.text(editor.state)
    lo, hi, found := textedit.word_range_at(txt, pos)
    if !found {
        lo, hi = pos, pos
    }
    if pos <= editor.word_lo {
        // Dragging left of the anchor word: caret leads, anchor stays right.
        textedit.select_range(editor.state, editor.word_hi, min(lo, editor.word_lo))
    } else {
        textedit.select_range(editor.state, editor.word_lo, max(hi, editor.word_hi))
    }
    editor_scroll_to_caret(editor)
}

editor_scroll_to_caret :: proc(editor: ^Editor) {
    // The buffer may have changed since layout, so refresh the row map first.
    editor_ensure_visual_rows(editor)
    row_index   := editor_visual_row_index(editor, textedit.primary_cursor(editor.state).caret)
    line_height := cast(f32)font.line_height(editor.font_size)
    view_height := editor.view.h
    caret_top   := cast(f32)row_index * line_height

    // The view is a frame behind, so a pane declared this frame has no height
    // yet. Scrolling against it would put every row above the caret off screen.
    if view_height <= 0 {
        return
    }

    if caret_top < editor.scroll_y {
        editor.scroll_y = caret_top
    }
    if caret_top + line_height > editor.scroll_y + view_height {
        editor.scroll_y = caret_top + line_height - view_height
    }

    // With wrap off the caret can be past the pane edge. Two columns stay in
    // view on the side the caret moves to.
    if text_width := editor_text_width(editor); !editor.wrap && text_width > 0 {
        caret   := textedit.primary_cursor(editor.state).caret
        row     := editor.visual_rows[row_index]
        text    := textedit.text(editor.state)
        col     := clamp(caret, row.start, row.end)
        caret_x := cast(f32)font.measure(text[row.start:col], editor.font_size) +
            editor_swatch_offset(editor, text[row.start:row.end], col - row.start) +
            editor_inlay_lead(editor, text, row.start, row.end, col)
        margin  := min(cast(f32)font.measure("0", editor.font_size) * 2, text_width * 0.25)
        if caret_x - margin < editor.scroll_x {
            editor.scroll_x = caret_x - margin
        }
        if caret_x + margin > editor.scroll_x + text_width {
            editor.scroll_x = caret_x + margin - text_width
        }
    }
    editor_clamp_scroll(editor)
}

// Moves every cursor by `delta` visual rows, keeping its column, so vertical
// motion follows wrapped rows (plain Up/Down and Page).
editor_move_visual :: proc(editor: ^Editor, delta: int, extend: bool) {
    editor_ensure_visual_rows(editor)
    if len(editor.visual_rows) == 0 {
        return
    }
    text      := textedit.text(editor.state)
    tab_width := textedit.tab_width(editor.state)
    // A run of vertical moves keeps the column it started at, through short rows.
    keep_goal := editor.move_signature != 0 && editor.move_signature == editor_cursor_signature(editor)
    for &cursor in editor.state.cursors {
        row_index := editor_visual_row_index(editor, cursor.caret)
        row       := editor.visual_rows[row_index]
        col       := textedit.display_width(text[row.start:clamp(cursor.caret, row.start, row.end)], tab_width)
        if keep_goal {
            col = cursor.preferred_column
        }

        target := editor_content_row(editor, clamp(row_index + delta, 0, len(editor.visual_rows) - 1), delta)
        trow   := editor.visual_rows[target]
        cursor.caret = editor_clamp_to_row(editor, text, target, editor_byte_at_col(text, trow.start, trow.end, col, tab_width))
        cursor.preferred_column = col
        if !extend {
            cursor.anchor = cursor.caret
        }
    }
    textedit.normalize(editor.state)
    editor.move_signature = editor_cursor_signature(editor)
}

// A hash of the revision, the wrap mode and every cursor.
@(private = "file")
editor_cursor_signature :: proc(editor: ^Editor) -> u64 {
    hash := editor_hash_mix(14695981039346656037, editor.state.revision)
    hash = editor_hash_mix(hash, u64(editor.wrap))
    for cursor in editor.state.cursors {
        hash = editor_hash_mix(hash, u64(cursor.caret))
        hash = editor_hash_mix(hash, u64(cursor.anchor))
    }
    return hash
}

@(private = "file")
editor_hash_mix :: proc(hash, value: u64) -> u64 {
    return (hash ~ value) * 1099511628211
}

// Largest scroll_y that still shows content; 0 when the document fits the view.
editor_max_scroll :: proc(editor: ^Editor) -> f32 {
    content_height := cast(f32)len(editor.visual_rows) * cast(f32)font.line_height(editor.font_size)
    view_height    := editor.view.h
    return max(content_height - view_height, 0)
}

editor_clamp_scroll :: proc(editor: ^Editor) {
    if editor.state == nil {
        editor.scroll_y = 0
        editor.scroll_x = 0
        return
    }
    editor.scroll_x = clamp(editor.scroll_x, 0, editor_max_scroll_x(editor))
    max_scroll := editor_max_scroll(editor)

    if editor.scroll_y < 0 {
        editor.scroll_y = 0
    }
    if editor.scroll_y > max_scroll {
        editor.scroll_y = max_scroll
    }
}

//
// The view owns hit testing, scrolling and painting; these are the intents it
// turns a pointer or a key into. Each reports whether the editor took it.

// Brings a live snippet session up to date with whatever the last frame did to
// the buffer, or ends it when that cannot be followed. Every intent below syncs
// first, so a view cannot forget it.
editor_sync :: proc(editor: ^Editor) {
    if editor != nil && editor.state != nil {
        editor_snippet_sync(editor)
    }
}

// Drops a card the frame can no longer stand behind. An edit moves the bytes a
// hover or a signature was anchored to, and for a diagnostic it invalidates the
// message as well; the completion list and the signature card belong to the pane
// that holds the keyboard. Called once a frame by the view, after it writes
// `focused`. The hover card survives a focus change, since a dwell peeks without
// focusing; `editor_leave` drops that one.
editor_overlay_tick :: proc(editor: ^Editor) {
    if editor == nil {
        return
    }
    revision := editor.state != nil ? editor.state.revision : 0
    if editor.hover_active && revision != editor.hover_revision {
        editor_clear_hover(editor)
    }
    if editor.signature_active && revision != editor.signature_revision {
        editor_clear_signature(editor)
    }
    if editor.focused {
        return
    }
    editor_dismiss_completion(editor)
    editor_clear_signature(editor)
}

editor_press :: proc(editor: ^Editor, pos: ui.Vec2, button: ui.Mouse_Button, mods: ui.Mod_Set, click_count: int) -> bool {
    if editor == nil || editor.state == nil {
        return false
    }
    editor_sync(editor)
    editor_cancel_jump(editor)

    if button == .Right {
        // A click outside every selection moves the caret, so the menu acts on the clicked word.
        if at, ok := editor_pos_at(editor, pos); ok && !editor_in_selection(editor, at) {
            textedit.set_single_cursor(editor.state, at)
        }
        if editor.on_context_menu != nil {
            editor.on_context_menu(editor.context_menu_data, pos)
        }
        return true
    }
    if button != .Left {
        return false
    }

    // The completion popup draws over everything else in the pane, so it claims
    // the press before them: a click on a row accepts that candidate.
    if row := editor_completion_row_at(editor, pos); row >= 0 {
        editor.completion_selected = row
        editor_accept_completion(editor)
        editor.suppress_drag = true
        return true
    }
    // The list belongs to the caret it opened at, so a click anywhere else closes it.
    editor_dismiss_completion(editor)

    // A click in the fold column toggles that line's fold instead of moving the
    // caret.
    if fold_x, fold_w := editor_fold_col(editor); fold_w > 0 && pos.x >= editor.view.x + fold_x && pos.x < editor.view.x + fold_x + fold_w {
        if at, ok := editor_pos_at(editor, pos); ok {
            editor_toggle_fold_line(editor, textedit.state_line_index(editor.state, at))
        }
        return true
    }

    // Double-click selects the word and arms word-drag.
    if click_count == 2 {
        editor.suppress_drag = false
        if at, ok := editor_pos_at(editor, pos); ok {
            lo, hi, found := textedit.word_range_at(textedit.text(editor.state), at)
            if found {
                textedit.select_range(editor.state, lo, hi)
                editor.select_by_word = true
                editor.word_lo = lo
                editor.word_hi = hi
                return true
            }
        }
        // No word under the click: fall through to a plain caret placement, and
        // drop any word-drag armed earlier so the drag cannot reuse stale bounds.
        editor.select_by_word = false
        editor_place_caret_at(editor, pos)
        return true
    }

    editor.select_by_word = false
    editor.suppress_drag = false

    // Ctrl+click goes to the definition. The caret moves first, so the owner
    // reads the right offset and a miss still leaves the cursor placed.
    if (.Ctrl in mods) && editor.on_goto_definition != nil {
        if at, ok := editor_pos_at(editor, pos); ok {
            editor_place_caret_at(editor, pos)
            editor.suppress_drag = true
            editor.on_goto_definition(editor.goto_definition_data, editor.state, at)
            return true
        }
    }

    if .Shift in mods {
        editor_select_to(editor, pos)
    } else {
        editor_place_caret_at(editor, pos)
    }
    return true
}

// The pointer moved with the button held. A Ctrl+click go-to is not a drag, so
// it leaves the caret alone.
editor_drag :: proc(editor: ^Editor, pos: ui.Vec2) -> bool {
    if editor == nil || editor.state == nil || editor.suppress_drag {
        return editor != nil
    }
    editor_sync(editor)
    if editor.select_by_word {
        editor_word_select_to(editor, pos)
    } else {
        editor_select_to(editor, pos)
    }
    return true
}

editor_release :: proc(editor: ^Editor) {
    if editor != nil {
        editor_sync(editor)
        editor.suppress_drag = false
    }
}

editor_hover :: proc(editor: ^Editor, pos: ui.Vec2, mods: ui.Mod_Set, now: f64) {
    if editor != nil && editor.state != nil {
        editor_sync(editor)
        editor_handle_hover(editor, pos, .Ctrl in mods, now)
    }
}

// The pointer left the pane, so a popup here points at text it is no longer
// near.
editor_leave :: proc(editor: ^Editor) {
    if editor == nil {
        return
    }
    editor_sync(editor)
    editor_clear_hover(editor)
    editor.hover_probe_offset = -1
}

editor_wheel :: proc(editor: ^Editor, pos: ui.Vec2, delta: f32, mods: ui.Mod_Set, now: f64) -> bool {
    if editor == nil || editor.state == nil || delta == 0 {
        return false
    }
    editor_sync(editor)

    // Over the completion popup the wheel walks the candidates; the text must
    // stay put under it, or the popup moves away from the caret.
    if box, _, _, ok := editor_completion_rects(editor); ok && ui.rect_contains(box, pos) {
        count := len(editor.completion_rows)
        if count > 0 {
            step := delta > 0 ? -1 : 1
            editor.completion_selected = (editor.completion_selected + step + count) % count
        }
        return true
    }

    // The text moves under a still cursor, so a shown popup no longer describes
    // what it points at and the dwell starts over.
    editor_clear_hover(editor)
    editor.hover_probe_offset = -1
    editor.hover_probe_time = now

    if .Ctrl in mods {
        editor_zoom(editor, delta > 0 ? 1 : -1)
        return true
    }
    editor.scroll_y -= delta * cast(f32)font.line_height(editor.font_size) * 2
    editor_clamp_scroll(editor)
    return true
}

// A sideways wheel step: shift + wheel, or the second axis of a touchpad.
editor_wheel_x :: proc(editor: ^Editor, delta: f32) -> bool {
    if editor == nil || editor.state == nil || delta == 0 || editor.wrap {
        return false
    }
    editor_sync(editor)
    editor_clear_hover(editor)
    editor.hover_probe_offset = -1
    editor.scroll_x -= delta * cast(f32)font.measure("0", editor.font_size) * 6
    editor_clamp_scroll(editor)
    return true
}

// A typed character. Ctrl chords are not text (AltGr is normalised to no
// modifiers upstream).
editor_text :: proc(editor: ^Editor, codepoint: rune, mods: ui.Mod_Set) -> bool {
    if editor == nil || editor.state == nil {
        return false
    }
    editor_sync(editor)
    if (.Ctrl in mods) && !(.Alt in mods) {
        return false
    }
    if codepoint < 32 || codepoint == 127 {
        return false
    }

    editor_type_rune(editor, codepoint)
    editor_sync(editor) // the mirrors take the character now, not at the next event

    // Refresh the popup while typing a word; any other character dismisses it.
    // Backend-backed buffers get semantic completion, the rest buffer words.
    if editor_is_word_rune(codepoint) {
        if !(editor.completion_semantic && editor_request_completion(editor)) {
            editor_update_completion(editor)
        }
    } else if editor.completion_semantic &&
        (codepoint == '.' || codepoint == '(' || codepoint == '>') &&
        editor_is_selector_end(textedit.text(editor.state), textedit.primary_cursor(editor.state).caret) {
        // Member access: `pkg.`, `x.(` and `x->` list their candidates right away.
        editor_request_completion(editor)
    } else {
        editor_dismiss_completion(editor)
    }

    // Open signature help on `(`/`,`, or refresh the active argument of a popup
    // already up as its text is typed.
    if codepoint == '(' || codepoint == ',' || editor.signature_active {
        editor_request_signature(editor)
    }

    buffer, width := utf8.encode_rune(codepoint)
    editor_request_on_type(editor, string(buffer[:width]))
    editor_scroll_to_caret(editor)
    return true
}

// The second press of a two-step chord whose first press was `lead_key` +
// `lead_mods`. Runs the editor action bound to the pair; false when none is.
editor_key_after_lead :: proc(editor: ^Editor, lead_key: ui.Key, lead_mods: ui.Mod_Set, event: ui.Key_Event) -> bool {
    if editor == nil || editor.state == nil || event.action == .Release {
        return false
    }
    action, extend := keymap_lookup(event.key, event.mods, lead_key, lead_mods)
    if action == .None {
        return false
    }
    editor_sync(editor)
    editor_cancel_jump(editor)
    handled := editor_run_action(editor, action, extend)
    if handled && editor.on_action != nil {
        editor.on_action(editor.action_data, action_name(action))
    }
    editor_sync(editor)
    return handled
}

// A key event. The alt release ends a relative-line jump.
editor_key :: proc(editor: ^Editor, event: ui.Key_Event) -> bool {
    if editor == nil || editor.state == nil {
        return false
    }
    editor_sync(editor)
    if event.action == .Release {
        if !(.Alt in event.mods) {
            return editor_flush_jump(editor)
        }
        return false
    }
    handled := editor_handle_key(editor, event)
    editor_sync(editor)
    return handled
}
