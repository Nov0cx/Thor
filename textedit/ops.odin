// Higher-level editing operations built on the textedit core: clipboard
// payloads, word/line selection, line moving, indent and comment toggling.
// Every mutating operation lands as a single undo entry.
package textedit

import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

has_any_selection :: proc(state: ^State) -> bool {
    for cursor in state.cursors {
        if has_selection(cursor) {
            return true
        }
    }
    return false
}

// Drops secondary cursors and clears the primary selection (Escape).
clear_selections :: proc(state: ^State) {
    collapse_to_primary(state)
    cursor := &state.cursors[0]
    cursor.anchor = cursor.caret
}

// Text for the clipboard: all selections joined with newlines, or every
// cursor's whole line (including its newline) when nothing is selected. Two
// carets on one line yield it once. The bool reports whether a selection was
// used; the no-selection payload covers the same lines cut deletes, since
// select_line also runs over every cursor.
copy_payload :: proc(state: ^State, allocator := context.temp_allocator) -> (string, bool) {
    txt := text(state)

    if has_any_selection(state) {
        builder := strings.builder_make(allocator)
        first   := true
        for cursor in state.cursors {
            lo, hi := selection_range(cursor)
            if hi <= lo {
                continue
            }
            if !first {
                strings.write_byte(&builder, '\n')
            }
            strings.write_string(&builder, txt[lo:hi])
            first = false
        }
        return strings.to_string(builder), true
    }

    builder    := strings.builder_make(allocator)
    last_start := -1
    for cursor in state.cursors {
        start := line_start(txt, cursor.caret)
        if start == last_start {
            continue
        }
        last_start = start
        end := line_end(txt, cursor.caret)
        if end < len(txt) {
            end += 1 // include the newline so pasting reproduces the line
        }
        strings.write_string(&builder, txt[start:end])
    }
    return strings.to_string(builder), false
}

// Expands every selection to whole lines including the trailing newline;
// repeating extends by one line (Ctrl+L, and the cut-line path).
select_line :: proc(state: ^State) {
    txt := text(state)
    for &cursor in state.cursors {
        lo, hi := selection_range(cursor)
        start  := line_start(txt, lo)
        end    := line_end(txt, hi)
        if end < len(txt) {
            end += 1
        }
        cursor.anchor = start
        cursor.caret = end
        cursor.preferred_column = cursor_column(state, txt, end)
    }
    normalize_cursors(state)
}

// Returns the [start, end) byte range of the word-characters surrounding pos,
// and whether any were found. Used by double-click / word-drag selection.
word_range_at :: proc(txt: string, pos: int) -> (int, int, bool) {
    start := word_run_start(txt, pos)
    end   := word_run_end(txt, pos)
    return start, end, end > start
}

// True when a cursor touches [start, start + width): a selection that overlaps
// it, or a caret strictly inside it.
@(private = "file")
occurrence_taken :: proc(state: ^State, start, width: int) -> bool {
    end := start + width
    for cursor in state.cursors {
        clo, chi := selection_range(cursor)
        if clo == start && chi == end {
            return true
        }
        if clo < chi ? clo < end && chi > start : clo > start && clo < end {
            return true
        }
    }
    return false
}

// Ctrl+D: without a selection, selects the word under each cursor; with a
// primary selection, adds a cursor at its next free occurrence, wrapping past
// the end. `whole_word` skips an occurrence glued to a word character.
select_word_or_next :: proc(state: ^State, whole_word: bool) {
    txt     := text(state)
    primary := primary_cursor(state)

    if !has_selection(primary) {
        for &cursor in state.cursors {
            if has_selection(cursor) {
                continue
            }
            start, end, found := word_range_at(txt, cursor.caret)
            if found {
                cursor.anchor = start
                cursor.caret = end
                cursor.preferred_column = cursor_column(state, txt, end)
            }
        }
        normalize_cursors(state)
        return
    }

    lo, hi := selection_range(primary)
    needle := txt[lo:hi]

    // Every occurrence from the primary's end, wrapping once: taking only the
    // document-first one on wrap strands the occurrences before the primary.
    next    := -1
    scan    := hi
    wrapped := false
    for {
        idx := scan + len(needle) <= len(txt) ? strings.index(txt[scan:], needle) : -1
        if idx < 0 {
            if wrapped {
                break
            }
            wrapped, scan = true, 0
            continue
        }
        at := scan + idx
        if wrapped && at >= hi {
            break
        }
        scan = at + 1
        if whole_word && !word_bounded(txt, at, at + len(needle)) {
            continue
        }
        if occurrence_taken(state, at, len(needle)) {
            continue
        }
        next = at
        break
    }
    if next < 0 {
        return
    }

    append(&state.cursors, Cursor{anchor = next, caret = next + len(needle), preferred_column = cursor_column(state, txt, next + len(needle))})
    normalize_cursors(state)
}

// select_word_or_next over `ranges` (ascending [start, end) pairs) instead of a text search: with no
// selection the primary selects the range it is in, else a cursor selects the next range not taken.
// False when the primary is not in a range or its selection is not one.
select_range_or_next :: proc(state: ^State, ranges: [][2]int) -> bool {
    txt     := text(state)
    primary := primary_cursor(state)
    lo, hi  := selection_range(primary)
    at      := -1
    for r, i in ranges {
        if has_selection(primary) ? lo == r[0] && hi == r[1] : lo >= r[0] && lo <= r[1] {
            at = i
            break
        }
    }
    if at < 0 {
        return false
    }
    if !has_selection(primary) {
        cursor := &state.cursors[len(state.cursors) - 1]
        cursor.anchor = ranges[at][0]
        cursor.caret = ranges[at][1]
        cursor.preferred_column = cursor_column(state, txt, cursor.caret)
        normalize_cursors(state)
        return true
    }
    for step in 1 ..< len(ranges) {
        r := ranges[(at + step) % len(ranges)]
        if r[1] > len(txt) || r[0] >= r[1] || occurrence_taken(state, r[0], r[1] - r[0]) {
            continue
        }
        append(&state.cursors, Cursor{anchor = r[0], caret = r[1], preferred_column = cursor_column(state, txt, r[1])})
        normalize_cursors(state)
        break
    }
    return true
}

delete_word_backward :: proc(state: ^State) {
    txt := text(state)
    for &cursor in state.cursors {
        if !has_selection(cursor) {
            cursor.anchor = word_boundary_left(txt, cursor.caret)
        }
    }
    // Two carets in one word grow onto the same boundary, and delete_backward
    // shifts by a running offset that holds only for disjoint ascending ranges.
    normalize_cursors(state)
    delete_backward(state)
}

delete_word_forward :: proc(state: ^State) {
    txt := text(state)
    for &cursor in state.cursors {
        if !has_selection(cursor) {
            cursor.anchor = word_boundary_right(txt, cursor.caret)
        }
    }
    normalize_cursors(state)
    delete_forward(state)
}

// Deletes from each caret to the end of its line. At the line end it joins the next line.
delete_to_line_end :: proc(state: ^State) {
    txt := text(state)
    for &cursor in state.cursors {
        if !has_selection(cursor) {
            cursor.anchor = line_end(txt, cursor.caret)
        }
    }
    normalize_cursors(state)
    delete_forward(state)
}

// Deletes from the start of each caret's line to the caret. At the line start it
// joins the previous line.
delete_to_line_start :: proc(state: ^State) {
    txt := text(state)
    for &cursor in state.cursors {
        if !has_selection(cursor) {
            cursor.anchor = line_start(txt, cursor.caret)
        }
    }
    normalize_cursors(state)
    delete_backward(state)
}

// Deletes the whole line(s) covered by each cursor (Ctrl+Shift+K).
delete_lines :: proc(state: ^State) {
    select_line(state)
    // The last line has no newline of its own, so the block that ends there takes the one before it.
    txt    := text(state)
    n      := len(state.cursors)
    lo, hi := selection_range(state.cursors[n - 1])
    if hi == len(txt) && hi > lo && txt[hi - 1] != '\n' {
        for i := n - 2; i >= 0; i -= 1 {
            plo, phi := selection_range(state.cursors[i])
            if phi != lo {
                break
            }
            lo = plo
        }
        if lo > 0 {
            state.cursors[n - 1].anchor = lo - 1
            state.cursors[n - 1].caret = hi
            normalize_cursors(state)
        }
    }
    delete_backward(state)
}

// Removes trailing spaces and tabs from every line as one undo entry.
trim_trailing_whitespace :: proc(state: ^State) {
    txt   := text(state)
    edits := make([dynamic]Line_Edit, context.temp_allocator)
    pos   := 0
    for pos <= len(txt) {
        end  := line_end(txt, pos)
        trim := end
        for trim > pos && (txt[trim - 1] == ' ' || txt[trim - 1] == '\t') {
            trim -= 1
        }
        if trim < end {
            append(&edits, Line_Edit{pos = trim, remove = end - trim})
        }
        if end >= len(txt) {
            break
        }
        pos = end + 1
    }
    apply_line_edits(state, txt, edits[:])
}

// Opens a line under each cursor with the indentation insert_newline gives.
insert_line_below :: proc(state: ^State) {
    move_line_end(state, false)
    insert_newline(state)
}

// Opens a line over each cursor with the indentation of the cursor's line.
insert_line_above :: proc(state: ^State) {
    move_line_start(state, false)
    txt   := text(state)
    entry := Undo_Entry{cursors_before = clone_cursors(state)}

    offset := 0
    for &cursor in state.cursors {
        ls := cursor.caret
        ws := ls
        for ws < len(txt) && (txt[ws] == ' ' || txt[ws] == '\t') {
            ws += 1
        }
        indent     := txt[ls:ws]
        insert_str := strings.concatenate({indent, "\n"}, context.temp_allocator)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = ls + offset, text = strings.clone(insert_str)})
        table_insert(state, ls + offset, insert_str)
        cursor.caret = ls + offset + len(indent)
        cursor.anchor = cursor.caret
        offset += len(insert_str)
    }
    finish_edit(state, &entry)
}

// A run of whole lines, in offsets of the text before the edit.
@(private = "file")
Line_Block :: struct {
    start: int, // first byte of the first line
    end:   int, // the newline that ends the last line, or len(txt)
}

// The line runs the cursors cover, ascending. Runs that touch are one run. A
// selection that ends at a line start does not include that line.
@(private = "file")
covered_line_blocks :: proc(txt: string, state: ^State) -> [dynamic]Line_Block {
    blocks := make([dynamic]Line_Block, context.temp_allocator)
    for cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi > lo && txt[hi - 1] == '\n' {
            hi -= 1
        }
        block := Line_Block{line_start(txt, lo), line_end(txt, hi)}
        if n := len(blocks); n > 0 && block.start <= blocks[n - 1].end + 1 {
            blocks[n - 1].end = max(blocks[n - 1].end, block.end)
            continue
        }
        append(&blocks, block)
    }
    return blocks
}

// Index of the block that holds the line of `pos`.
@(private = "file")
block_index :: proc(blocks: []Line_Block, pos: int) -> int {
    index := 0
    for block, i in blocks {
        if block.start > pos {
            break
        }
        index = i
    }
    return index
}

// Swaps the lines each cursor covers with the adjacent line. Nothing moves when
// one block is at the edge of the buffer.
move_lines :: proc(state: ^State, delta: int) {
    txt    := text(state)
    blocks := covered_line_blocks(txt, state)
    for block in blocks {
        if (delta < 0 && block.start == 0) || (delta >= 0 && block.end >= len(txt)) {
            return
        }
    }

    entry  := Undo_Entry{cursors_before = clone_cursors(state)}
    shifts := make([]int, len(blocks), context.temp_allocator)
    for block, i in blocks {
        lines := txt[block.start:block.end]
        start, end: int
        replacement: string
        if delta < 0 {
            start = line_start(txt, block.start - 1)
            end = block.end
            prev := txt[start:block.start - 1]
            replacement = strings.concatenate({lines, "\n", prev}, context.temp_allocator)
            shifts[i] = -(len(prev) + 1)
        } else {
            start = block.start
            end = line_end(txt, block.end + 1)
            next := txt[block.end + 1:end]
            replacement = strings.concatenate({next, "\n", lines}, context.temp_allocator)
            shifts[i] = len(next) + 1
        }
        // The replacement has the length of the text it replaces, so offsets hold.
        append(&entry.ops, Edit_Op{kind = .Delete, pos = start, text = strings.clone(txt[start:end])})
        table_delete(state, start, end - start)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = start, text = strings.clone(replacement)})
        table_insert(state, start, replacement)
    }

    for &cursor in state.cursors {
        lo, _ := selection_range(cursor)
        shift := shifts[block_index(blocks[:], lo)]
        cursor.caret += shift
        cursor.anchor += shift
    }
    finish_edit(state, &entry)
}

// Duplicates the lines each cursor covers. delta < 0 keeps the cursors on the
// upper copy, delta > 0 moves them to the lower copy.
duplicate_lines :: proc(state: ^State, delta: int) {
    txt    := text(state)
    blocks := covered_line_blocks(txt, state)

    entry  := Undo_Entry{cursors_before = clone_cursors(state)}
    shifts := make([]int, len(blocks), context.temp_allocator)
    offset := 0
    for block, i in blocks {
        inserted := strings.concatenate({txt[block.start:block.end], "\n"}, context.temp_allocator)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = block.start + offset, text = strings.clone(inserted)})
        table_insert(state, block.start + offset, inserted)
        shifts[i] = offset + (delta > 0 ? len(inserted) : 0)
        offset += len(inserted)
    }

    for &cursor in state.cursors {
        lo, _ := selection_range(cursor)
        shift := shifts[block_index(blocks[:], lo)]
        cursor.caret += shift
        cursor.anchor += shift
    }
    finish_edit(state, &entry)
}

Case_Transform :: enum {
    Upper,
    Lower,
    Title, // capitalize the first letter of each word, lower-case the rest
}

// One range a case transform rewrites, in offsets of the text before the edit.
@(private = "file")
Case_Range :: struct {
    lo, hi: int,
    text:   string, // the transformed text; temp allocator
}

// Upper/lower/title-cases each selection, or the word under the caret when it
// has none. Unicode-aware, so a transform can change the byte length (ß becomes
// ẞ) and every cursor is mapped through the rewritten ranges. One undo entry.
transform_case :: proc(state: ^State, mode: Case_Transform) {
    txt := text(state)

    // Cursors are in ascending order, so the ranges are too. Two carets in one
    // word name the same range, which is taken once.
    ranges := make([dynamic]Case_Range, context.temp_allocator)
    done   := 0
    for cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi == lo {
            start, end, found := word_range_at(txt, cursor.caret)
            if !found {
                continue
            }
            lo, hi = start, end
        }
        if lo < done {
            continue
        }
        done = hi

        original    := txt[lo:hi]
        transformed := transform_case_string(original, mode)
        if transformed != original {
            append(&ranges, Case_Range{lo = lo, hi = hi, text = transformed})
        }
    }
    if len(ranges) == 0 {
        return
    }

    entry  := Undo_Entry{cursors_before = clone_cursors(state)}
    offset := 0
    for r in ranges {
        append(&entry.ops, Edit_Op{kind = .Delete, pos = r.lo + offset, text = strings.clone(txt[r.lo:r.hi])})
        table_delete(state, r.lo + offset, r.hi - r.lo)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = r.lo + offset, text = strings.clone(r.text)})
        table_insert(state, r.lo + offset, r.text)
        offset += len(r.text) - (r.hi - r.lo)
    }

    for &cursor in state.cursors {
        cursor.anchor = case_map_offset(ranges[:], cursor.anchor)
        cursor.caret = case_map_offset(ranges[:], cursor.caret)
    }
    finish_edit(state, &entry)
}

// Where an offset of the old text lies after the ranges are rewritten. An offset
// inside a range keeps its distance from the range start, on a rune boundary.
@(private = "file")
case_map_offset :: proc(ranges: []Case_Range, pos: int) -> int {
    shift := 0
    for r in ranges {
        if pos <= r.lo {
            break
        }
        if pos >= r.hi {
            shift += len(r.text) - (r.hi - r.lo)
            continue
        }
        rel := min(pos - r.lo, len(r.text))
        for rel < len(r.text) && r.text[rel] & 0xC0 == 0x80 {
            rel += 1
        }
        return r.lo + shift + rel
    }
    return pos + shift
}

// Upper case of one rune. ß has no simple upper case in Unicode, so it maps to ẞ here.
@(private = "file")
upper_rune :: proc(r: rune) -> rune {
    if r == 'ß' {
        return 'ẞ'
    }
    return unicode.to_upper(r)
}

@(private = "file")
transform_case_string :: proc(s: string, mode: Case_Transform, allocator := context.temp_allocator) -> string {
    builder       := strings.builder_make(0, len(s), allocator)
    at_word_start := true
    for r in s {
        word := is_word_rune(r)
        switch mode {
        case .Upper:
            strings.write_rune(&builder, upper_rune(r))
        case .Lower:
            strings.write_rune(&builder, unicode.to_lower(r))
        case .Title:
            // Not unicode.to_title: it searches one table and indexes another,
            // and differs from to_upper only for a few digraphs.
            switch {
            case word && at_word_start:
                strings.write_rune(&builder, upper_rune(r))
            case word:
                strings.write_rune(&builder, unicode.to_lower(r))
            case:
                strings.write_rune(&builder, r)
            }
        }
        at_word_start = !word
    }
    return strings.to_string(builder)
}

// One run of lines join_lines makes into one line.
@(private = "file")
Join_Region :: struct {
    start, end: int,    // offsets of the text before the edit
    text:       string, // the joined line; temp allocator
    head:       int,    // length of the first line in `text`, where the caret lands
}

// The lines of `region` as one line. The indentation of each line after the
// first becomes one space; `head` is the length of the trimmed first line.
@(private = "file")
joined_text :: proc(region: string) -> (joined: string, head: int) {
    builder  := strings.builder_make(context.temp_allocator)
    segments := strings.split(region, "\n", context.temp_allocator)
    for seg, i in segments {
        if i == 0 {
            first := strings.trim_right(seg, " \t\r")
            strings.write_string(&builder, first)
            head = len(first)
            continue
        }
        piece := strings.trim_space(seg)
        if piece == "" {
            continue
        }
        current := strings.to_string(builder)
        if len(current) > 0 && current[len(current) - 1] != ' ' {
            strings.write_byte(&builder, ' ')
        }
        strings.write_string(&builder, piece)
    }
    return strings.to_string(builder), head
}

// Joins the lines each selection covers into one line. A cursor with no
// selection joins its line with the line below. Regions that share a line are
// one region. One undo entry.
join_lines :: proc(state: ^State) {
    txt     := text(state)
    regions := make([dynamic]Join_Region, context.temp_allocator)
    for cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi > lo && txt[hi - 1] == '\n' {
            hi -= 1
        }
        first := line_start(txt, lo)
        last  := line_start(txt, hi)
        if last == first {
            le := line_end(txt, first)
            if le >= len(txt) {
                continue // no line below
            }
            last = le + 1
        }
        end := line_end(txt, last)
        if n := len(regions); n > 0 && first <= regions[n - 1].end {
            regions[n - 1].end = max(regions[n - 1].end, end)
            continue
        }
        append(&regions, Join_Region{start = first, end = end})
    }
    if len(regions) == 0 {
        return
    }

    entry  := Undo_Entry{cursors_before = clone_cursors(state)}
    offset := 0
    for &region in regions {
        region.text, region.head = joined_text(txt[region.start:region.end])
        pos := region.start + offset
        append(&entry.ops, Edit_Op{kind = .Delete, pos = pos, text = strings.clone(txt[region.start:region.end])})
        table_delete(state, pos, region.end - region.start)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = pos, text = strings.clone(region.text)})
        table_insert(state, pos, region.text)
        offset += len(region.text) - (region.end - region.start)
    }

    for &cursor in state.cursors {
        lo, _  := selection_range(cursor)
        shift  := 0
        joined := false
        for region in regions {
            if region.start > lo {
                break
            }
            if lo <= region.end {
                cursor.caret = region.start + shift + region.head
                cursor.anchor = cursor.caret
                joined = true
                break
            }
            shift += len(region.text) - (region.end - region.start)
        }
        if !joined {
            cursor.caret += shift
            cursor.anchor += shift
        }
    }
    finish_edit(state, &entry)
}

// A byte range to be replaced by `text`, for replace_ranges.
Replace :: struct {
    start: int,
    end:   int,
    text:  string,
}

// Replaces a set of byte ranges as one undo entry, remapping cursors — the
// vehicle for an external multi-site edit (a rename's occurrences in this
// buffer), so a single undo takes the whole thing back. Ranges are sorted here
// by start, then end, and ranges that tie keep their order, so two inserts at one
// offset land as given. An overlapping or out-of-bounds range is skipped and its
// index into `ranges` appended to `skipped`; with `all_or_nothing` a skip applies
// nothing. Returns how many were applied.
replace_ranges :: proc(state: ^State, ranges: []Replace, skipped: ^[dynamic]int = nil, all_or_nothing := false) -> int {
    if len(ranges) == 0 {
        return 0
    }
    txt := text(state)

    Indexed :: struct {
        r:     Replace,
        index: int,
    }
    order := make([]Indexed, len(ranges), context.temp_allocator)
    for r, i in ranges {
        order[i] = {r, i}
    }
    slice.stable_sort_by(order, proc(a, b: Indexed) -> bool {
        return a.r.start != b.r.start ? a.r.start < b.r.start : a.r.end < b.r.end
    })

    edits  := make([dynamic]Line_Edit, context.temp_allocator)
    last   := 0
    missed := false
    for entry in order {
        r, index := entry.r, entry.index
        if r.start < last || r.end < r.start || r.start < 0 || r.end > len(txt) {
            missed = true
            if skipped != nil {
                append(skipped, index)
            }
            continue
        }
        append(&edits, Line_Edit{pos = r.start, remove = r.end - r.start, insert = r.text})
        last = r.end
    }
    if missed && all_or_nothing {
        return 0
    }
    apply_line_edits(state, txt, edits[:])
    return len(edits)
}

// Inserts `s` at byte offset `pos` as one undo entry, remapping cursors. The
// checked counterpart of the cursor-driven inserts, for an offset that comes
// from outside the buffer's own state (an analyzer edit, a plugin). An
// out-of-range offset changes nothing.
@(require_results)
insert_at :: proc(state: ^State, pos: int, s: string) -> Error {
    if !valid_offset(state, pos) {
        return .Out_Of_Range
    }
    if len(s) == 0 {
        return .None
    }
    edits := [1]Line_Edit{{pos = pos, insert = s}}
    apply_line_edits(state, text(state), edits[:])
    return .None
}

// Deletes `count` bytes at byte offset `pos` as one undo entry, remapping
// cursors. A range that leaves the buffer, or a negative one, changes nothing.
@(require_results)
delete_range :: proc(state: ^State, pos, count: int) -> Error {
    if !valid_range(state, pos, count) {
        return .Out_Of_Range
    }
    if count == 0 {
        return .None
    }
    edits := [1]Line_Edit{{pos = pos, remove = count}}
    apply_line_edits(state, text(state), edits[:])
    return .None
}

// Replaces `count` bytes at `pos` with `s` as one undo entry. Same checks as
// delete_range; the single-range form of replace_ranges.
@(require_results)
replace_range :: proc(state: ^State, pos, count: int, s: string) -> Error {
    if !valid_range(state, pos, count) {
        return .Out_Of_Range
    }
    if count == 0 && len(s) == 0 {
        return .None
    }
    edits := [1]Line_Edit{{pos = pos, remove = count, insert = s}}
    apply_line_edits(state, text(state), edits[:])
    return .None
}

@(private = "file")
Line_Edit :: struct {
    pos:    int,    // position in the original text
    remove: int,    // bytes to delete at pos
    insert: string, // text to insert at pos (after the removal)
}

// Line starts covered by any cursor, ascending and unique. A selection
// ending exactly at a line start does not include that line.
@(private = "file")
covered_line_starts :: proc(txt: string, state: ^State) -> [dynamic]int {
    starts := make([dynamic]int, context.temp_allocator)
    for cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi > lo && txt[hi - 1] == '\n' {
            hi -= 1
        }
        pos := line_start(txt, lo)
        for {
            append(&starts, pos)
            end := line_end(txt, pos)
            if end >= hi || end >= len(txt) {
                break
            }
            pos = end + 1
        }
    }

    slice.sort(starts[:])
    unique := 0
    for start, index in starts {
        if index == 0 || start != starts[unique - 1] {
            starts[unique] = start
            unique += 1
        }
    }
    resize(&starts, unique)
    return starts
}

@(private = "file")
remap_pos :: proc(pos: int, edits: []Line_Edit) -> int {
    result := pos
    for edit in edits {
        if edit.pos > pos {
            break
        }
        removed := edit.remove
        if pos < edit.pos + removed {
            removed = pos - edit.pos
        }
        result += len(edit.insert) - removed
    }
    return result
}

// Applies position-ascending edits as one undo entry and remaps cursors.
@(private = "file")
apply_line_edits :: proc(state: ^State, txt: string, edits: []Line_Edit) {
    if len(edits) == 0 {
        return
    }
    entry := write_line_edits(state, txt, edits)
    for &cursor in state.cursors {
        cursor.caret = remap_pos(cursor.caret, edits)
        cursor.anchor = remap_pos(cursor.anchor, edits)
    }
    finish_edit(state, &entry)
}

// Writes position-ascending edits to the buffer and gives the undo entry. The
// caller moves the cursors and calls finish_edit.
@(private = "file")
write_line_edits :: proc(state: ^State, txt: string, edits: []Line_Edit) -> Undo_Entry {
    entry  := Undo_Entry{cursors_before = clone_cursors(state)}
    offset := 0
    for edit in edits {
        pos := edit.pos + offset
        if edit.remove > 0 {
            append(&entry.ops, Edit_Op{kind = .Delete, pos = pos, text = strings.clone(txt[edit.pos:edit.pos + edit.remove])})
            table_delete(state, pos, edit.remove)
        }
        if len(edit.insert) > 0 {
            append(&entry.ops, Edit_Op{kind = .Insert, pos = pos, text = strings.clone(edit.insert)})
            table_insert(state, pos, edit.insert)
        }
        offset += len(edit.insert) - edit.remove
    }
    return entry
}

// The width a State with no own width uses.
@(private)
g_default_tab_width := 4

// The indent style a State with no own style uses: true for a literal tab.
@(private)
g_default_hard_tabs := false

// Backing storage for indent_unit(); slicing gives 1..MAX_TAB_WIDTH spaces.
@(private)
MAX_TAB_WIDTH :: 16
@(private)
INDENT_SPACES :: "                " // MAX_TAB_WIDTH spaces

default_tab_width :: proc() -> int {
    return g_default_tab_width
}

// Sets the width for every State that has no own width. States with one keep it.
set_default_tab_width :: proc(width: int) {
    g_default_tab_width = clamp(width, 1, MAX_TAB_WIDTH)
}

tab_width :: proc(state: ^State) -> int {
    return state.tab_width > 0 ? state.tab_width : g_default_tab_width
}

// Sets this document's width only. A width of 0 returns it to the default.
set_tab_width :: proc(state: ^State, width: int) {
    state.tab_width = width == 0 ? 0 : clamp(width, 1, MAX_TAB_WIDTH)
}

// Sets the indent style for every State that has no own style.
set_default_hard_tabs :: proc(hard: bool) {
    g_default_hard_tabs = hard
}

// True when one indent level of this document is a literal tab.
uses_tabs :: proc(state: ^State) -> bool {
    switch state.indent_style {
    case .Tabs:
        return true
    case .Spaces:
        return false
    case .Unknown:
    }
    return g_default_hard_tabs
}

// Sets this document's indent style only. Unknown returns it to the default.
set_indent_style :: proc(state: ^State, style: Indent_Style) {
    state.indent_style = style
}

// What the leading whitespace of a document uses.
Indent_Style :: enum {
    Unknown,
    Spaces,
    Tabs,
}

Indent_Info :: struct {
    style:       Indent_Style,
    // Spaces per level, from the most common step between indented lines.
    // 0 for Tabs and Unknown.
    width:       int,
    space_lines: int,
    tab_lines:   int,
}

// The most of a document detect_indent reads.
INDENT_SAMPLE_BYTES :: 1 << 20

// Reads how the document indents: the style the most lines use, and for spaces
// the step between levels. Blank lines and continuation alignment are ignored;
// a line that starts with a tab counts as a tab line, whatever follows.
detect_indent :: proc(state: ^State) -> Indent_Info {
    txt := text(state)
    if len(txt) > INDENT_SAMPLE_BYTES {
        // The head tells the style; a scan of a 50 MB file every second would not add to it.
        txt = txt[:INDENT_SAMPLE_BYTES]
        if cut := strings.last_index_byte(txt, '\n'); cut >= 0 {
            txt = txt[:cut + 1]
        }
    }
    info: Indent_Info
    steps: [MAX_TAB_WIDTH + 1]int
    smallest := 0
    previous := 0

    for pos := 0; pos < len(txt); pos = line_end(txt, pos) + 1 {
        end := line_end(txt, pos)
        i   := pos
        for i < end && txt[i] == ' ' {
            i += 1
        }
        if i == end {
            continue // blank line
        }
        if txt[i] == '\t' {
            info.tab_lines += 1
            continue
        }
        spaces := i - pos
        if spaces == 0 {
            previous = 0
            continue
        }

        info.space_lines += 1
        if smallest == 0 || spaces < smallest {
            smallest = spaces
        }
        if step := spaces - previous; step > 0 && step <= MAX_TAB_WIDTH {
            steps[step] += 1
        }
        previous = spaces
    }

    if info.space_lines == 0 && info.tab_lines == 0 {
        return info
    }
    if info.tab_lines > info.space_lines {
        info.style = .Tabs
        return info
    }

    info.style = .Spaces
    info.width = smallest
    best := 0
    for count, step in steps {
        if count > best {
            best = count
            info.width = step
        }
    }
    return info
}

// One indent level: a tab, or tab_width spaces.
indent_unit :: proc(state: ^State) -> string {
    if uses_tabs(state) {
        return "\t"
    }
    spaces := INDENT_SPACES
    return spaces[:tab_width(state)]
}

// Tab without a selection: a literal tab in a document that indents with tabs,
// else spaces up to the next tab stop.
insert_tab :: proc(state: ^State) {
    txt   := text(state)
    entry := Undo_Entry{cursors_before = clone_cursors(state)}

    // Cursors are kept sorted; apply low to high, shifting later positions.
    offset := 0
    for &cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi > lo {
            append(&entry.ops, Edit_Op{kind = .Delete, pos = lo + offset, text = strings.clone(txt[lo:hi])})
            table_delete(state, lo + offset, hi - lo)
        }
        width      := tab_width(state)
        count      := width - (cursor_column(state, txt, lo) % width)
        all_spaces := INDENT_SPACES
        spaces     := all_spaces[:count]
        if uses_tabs(state) {
            spaces, count = "\t", 1
        }
        append(&entry.ops, Edit_Op{kind = .Insert, pos = lo + offset, text = strings.clone(spaces)})
        table_insert(state, lo + offset, spaces)
        cursor.caret = lo + offset + count
        cursor.anchor = cursor.caret
        offset += count - (hi - lo)
    }

    finish_edit(state, &entry)
}

// Inserts a newline that keeps the current line's leading whitespace, and adds
// one extra indent level when the caret follows an opening bracket. A closer
// that follows the caret goes to its own line. Replaces any selection.
insert_newline :: proc(state: ^State) {
    txt   := text(state)
    entry := Undo_Entry{cursors_before = clone_cursors(state)}

    offset := 0
    for &cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if hi > lo {
            append(&entry.ops, Edit_Op{kind = .Delete, pos = lo + offset, text = strings.clone(txt[lo:hi])})
            table_delete(state, lo + offset, hi - lo)
        }

        ls     := line_start(txt, lo)
        ws_end := ls
        for ws_end < len(txt) && (txt[ws_end] == ' ' || txt[ws_end] == '\t') {
            ws_end += 1
        }
        indent := txt[ls:min(ws_end, lo)]

        // One extra level if the last non-blank character before the caret on
        // this line opens a bracket.
        j := lo - 1
        for j >= ls && (txt[j] == ' ' || txt[j] == '\t') {
            j -= 1
        }
        extra := ""
        tail  := ""
        if j >= ls && (txt[j] == '{' || txt[j] == '[' || txt[j] == '(') {
            extra = indent_unit(state)
            // The closer of the pair goes to its own line.
            k := hi
            for k < len(txt) && (txt[k] == ' ' || txt[k] == '\t') {
                k += 1
            }
            if k < len(txt) && is_auto_pair_bytes(txt[j], txt[k]) {
                tail = strings.concatenate({"\n", indent}, context.temp_allocator)
            }
        }

        head       := strings.concatenate({"\n", indent, extra}, context.temp_allocator)
        insert_str := strings.concatenate({head, tail}, context.temp_allocator)
        append(&entry.ops, Edit_Op{kind = .Insert, pos = lo + offset, text = strings.clone(insert_str)})
        table_insert(state, lo + offset, insert_str)
        cursor.caret = lo + offset + len(head)
        cursor.anchor = cursor.caret
        offset += len(insert_str) - (hi - lo)
    }

    finish_edit(state, &entry)
}

// True when typing `{` should expand into a three-line block rather than a
// plain `{}` pair: a single cursor with no selection sitting at the end of its
// line (only whitespace, if any, follows the caret on that line).
brace_block_applies :: proc(state: ^State) -> bool {
    if len(state.cursors) != 1 {
        return false
    }
    cursor := state.cursors[0]
    if has_selection(cursor) {
        return false
    }
    txt := text(state)
    for i := cursor.caret; i < len(txt) && txt[i] != '\n'; i += 1 {
        if txt[i] != ' ' && txt[i] != '\t' {
            return false
        }
    }
    return true
}

// Inserts a `{ }` block spread over three lines with the caret on the indented
// middle line. Assumes brace_block_applies(state) held (single collapsed cursor).
insert_brace_block :: proc(state: ^State) {
    txt   := text(state)
    entry := Undo_Entry{cursors_before = clone_cursors(state)}

    cursor := &state.cursors[0]
    lo     := cursor.caret
    ls     := line_start(txt, lo)
    ws_end := ls
    for ws_end < len(txt) && (txt[ws_end] == ' ' || txt[ws_end] == '\t') {
        ws_end += 1
    }
    indent := txt[ls:min(ws_end, lo)]

    head := strings.concatenate({"{\n", indent, indent_unit(state)}, context.temp_allocator)
    full := strings.concatenate({head, "\n", indent, "}"}, context.temp_allocator)

    table_insert(state, lo, full)
    append(&entry.ops, Edit_Op{kind = .Insert, pos = lo, text = strings.clone(full)})
    cursor.caret = lo + len(head)
    cursor.anchor = cursor.caret

    finish_edit(state, &entry)
}

// True when the line starting at `start` holds only spaces and tabs.
@(private = "file")
line_is_blank :: proc(txt: string, start: int) -> bool {
    end := line_end(txt, start)
    for i := start; i < end; i += 1 {
        if txt[i] != ' ' && txt[i] != '\t' {
            return false
        }
    }
    return true
}

// Indents the covered lines. Blank lines are skipped, which would only gain
// trailing whitespace.
indent_lines :: proc(state: ^State) {
    txt    := text(state)
    starts := covered_line_starts(txt, state)
    edits  := make([dynamic]Line_Edit, context.temp_allocator)
    for start in starts {
        if line_is_blank(txt, start) {
            continue
        }
        append(&edits, Line_Edit{pos = start, insert = indent_unit(state)})
    }
    apply_line_edits(state, txt, edits[:])
}

outdent_lines :: proc(state: ^State) {
    txt    := text(state)
    starts := covered_line_starts(txt, state)
    edits  := make([dynamic]Line_Edit, context.temp_allocator)
    width  := tab_width(state)
    for start in starts {
        if start < len(txt) && txt[start] == '\t' {
            append(&edits, Line_Edit{pos = start, remove = 1})
            continue
        }
        spaces := 0
        for start + spaces < len(txt) && spaces < width && txt[start + spaces] == ' ' {
            spaces += 1
        }
        if spaces > 0 {
            append(&edits, Line_Edit{pos = start, remove = spaces})
        }
    }
    apply_line_edits(state, txt, edits[:])
}

// Comments the covered lines with `prefix`, or uncomments when every
// non-blank covered line already starts with it. Blank lines are skipped.
toggle_comment :: proc(state: ^State, prefix: string) {
    if prefix == "" {
        return
    }
    txt    := text(state)
    starts := covered_line_starts(txt, state)

    all_commented := true
    any_content   := false
    for start in starts {
        end := line_end(txt, start)
        i   := start
        for i < end && (txt[i] == ' ' || txt[i] == '\t') {
            i += 1
        }
        if i == end {
            continue // blank line
        }
        any_content = true
        if !strings.has_prefix(txt[i:end], prefix) {
            all_commented = false
        }
    }
    if !any_content {
        return
    }

    edits  := make([dynamic]Line_Edit, context.temp_allocator)
    marker := strings.concatenate({prefix, " "}, context.temp_allocator)
    for start in starts {
        end := line_end(txt, start)
        i   := start
        for i < end && (txt[i] == ' ' || txt[i] == '\t') {
            i += 1
        }
        if i == end {
            continue
        }

        if all_commented {
            remove := len(prefix)
            if i + remove < end && txt[i + remove] == ' ' {
                remove += 1
            }
            append(&edits, Line_Edit{pos = i, remove = remove})
        } else if !strings.has_prefix(txt[i:end], prefix) {
            append(&edits, Line_Edit{pos = i, insert = marker})
        }
    }
    apply_line_edits(state, txt, edits[:])
}

// Puts each selection between `open` and `close`, or takes them away from a
// selection that has them. A cursor with no selection takes the text of its
// line. A wrapped selection grows to hold the markers, so a second call undoes
// the first. One undo entry.
toggle_block_comment :: proc(state: ^State, open, close: string) {
    if open == "" || close == "" {
        return
    }
    txt   := text(state)
    edits := make([dynamic]Line_Edit, context.temp_allocator)
    // Bytes the opener adds in front of each cursor's range; 0 for the others.
    leads := make([]int, len(state.cursors), context.temp_allocator)
    head  := strings.concatenate({open, " "}, context.temp_allocator)
    tail  := strings.concatenate({" ", close}, context.temp_allocator)

    done := 0
    for cursor, index in state.cursors {
        lo, hi   := selection_range(cursor)
        selected := hi > lo
        if !selected {
            lo = line_start(txt, lo)
            hi = line_end(txt, lo)
            for lo < hi && (txt[lo] == ' ' || txt[lo] == '\t') {
                lo += 1
            }
            for hi > lo && (txt[hi - 1] == ' ' || txt[hi - 1] == '\t') {
                hi -= 1
            }
        }
        if hi <= lo || lo < done {
            continue
        }
        done = hi

        inner := txt[lo:hi]
        if len(inner) >= len(open) + len(close) && strings.has_prefix(inner, open) && strings.has_suffix(inner, close) {
            front := len(open)
            if lo + front < hi - len(close) && txt[lo + front] == ' ' {
                front += 1
            }
            back := hi - len(close)
            if back - 1 >= lo + front && txt[back - 1] == ' ' {
                back -= 1
            }
            append(&edits, Line_Edit{pos = lo, remove = front})
            append(&edits, Line_Edit{pos = back, remove = hi - back})
            continue
        }
        append(&edits, Line_Edit{pos = lo, insert = head})
        append(&edits, Line_Edit{pos = hi, insert = tail})
        if selected {
            leads[index] = len(head)
        }
    }
    if len(edits) == 0 {
        return
    }

    entry := write_line_edits(state, txt, edits[:])
    for &cursor, index in state.cursors {
        cursor.caret = remap_pos(cursor.caret, edits[:])
        cursor.anchor = remap_pos(cursor.anchor, edits[:])
        if cursor.caret < cursor.anchor {
            cursor.caret -= leads[index]
        } else {
            cursor.anchor -= leads[index]
        }
    }
    finish_edit(state, &entry)
}

// Aligns the covered lines so the first `target` on each lands in one column,
// normalizing the whitespace before it to the needed padding (min one space).
// Lines without the target, or where it is the first non-blank character, are
// left untouched. One undo entry.
align_at_char :: proc(state: ^State, target: rune) {
    txt    := text(state)
    starts := covered_line_starts(txt, state)

    // First pass: locate the target on each line and the column just after the
    // token preceding it; the alignment column is one past the widest of those.
    Line_Target :: struct {
        ws_start, char_pos, content_col: int,
    }
    targets   := make([dynamic]Line_Target, context.temp_allocator)
    align_col := 0
    for start in starts {
        end      := line_end(txt, start)
        char_pos := -1
        for i := start; i < end; {
            r, w := utf8.decode_rune_in_string(txt[i:])
            if r == target {
                char_pos = i
                break
            }
            i += w
        }
        if char_pos < 0 {
            continue
        }
        ws := char_pos
        for ws > start && (txt[ws - 1] == ' ' || txt[ws - 1] == '\t') {
            ws -= 1
        }
        if ws == start {
            continue // target is the first non-blank; leave indentation alone
        }
        content_col := cursor_column(state, txt, ws)
        append(&targets, Line_Target{ws_start = ws, char_pos = char_pos, content_col = content_col})
        align_col = max(align_col, content_col + 1)
    }

    edits := make([dynamic]Line_Edit, context.temp_allocator)
    for t in targets {
        spaces := strings.repeat(" ", align_col - t.content_col, context.temp_allocator)
        if txt[t.ws_start:t.char_pos] == spaces {
            continue
        }
        append(&edits, Line_Edit{pos = t.ws_start, remove = t.char_pos - t.ws_start, insert = spaces})
    }
    apply_line_edits(state, txt, edits[:])
}
