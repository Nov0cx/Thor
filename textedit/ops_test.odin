package textedit

import "core:math/rand"
import "core:testing"

@(private = "file")
ops_state :: proc(content: string, caret: int) -> State {
    state: State
    init(&state)
    set_text(&state, content)
    set_single_cursor(&state, caret)
    return state
}

@(test)
test_copy_payload :: proc(t: ^testing.T) {
    state := ops_state("one\ntwo\nthree", 5) // caret inside "two"
    defer destroy(&state)

    payload, had_selection := copy_payload(&state)
    testing.expect(t, !had_selection, "no selection expected")
    testing.expect_value(t, payload, "two\n")

    state.cursors[0].anchor = 4
    state.cursors[0].caret = 7
    payload, had_selection = copy_payload(&state)
    testing.expect(t, had_selection, "selection expected")
    testing.expect_value(t, payload, "two")
}

@(test)
test_copy_payload_multi_caret :: proc(t: ^testing.T) {
    state := ops_state("one\ntwo\nthree", 0)
    defer destroy(&state)
    set_cursors(&state, {Cursor{caret = 1, anchor = 1}, Cursor{caret = 9, anchor = 9}})

    payload, had_selection := copy_payload(&state)
    testing.expect(t, !had_selection, "no selection expected")
    testing.expect_value(t, payload, "one\nthree")

    // Two carets on one line yield it once.
    set_cursors(&state, {Cursor{caret = 4, anchor = 4}, Cursor{caret = 6, anchor = 6}})
    payload, _ = copy_payload(&state)
    testing.expect_value(t, payload, "two\n")
}

@(test)
test_select_word_and_next :: proc(t: ^testing.T) {
    state := ops_state("foo bar foo baz foo", 9) // inside first... second "foo"? caret 9 = inside "foo" at 8
    defer destroy(&state)

    select_word_or_next(&state, true)
    lo, hi := selection_range(primary_cursor(&state))
    testing.expect_value(t, text(&state)[lo:hi], "foo")

    select_word_or_next(&state, true)
    testing.expect_value(t, len(state.cursors), 2)
    select_word_or_next(&state, true) // wraps to the first occurrence
    testing.expect_value(t, len(state.cursors), 3)
    select_word_or_next(&state, true) // everything selected already: no growth
    testing.expect_value(t, len(state.cursors), 3)
}

@(test)
test_select_next_skips_substring :: proc(t: ^testing.T) {
    state := ops_state("foo food foo", 1)
    defer destroy(&state)

    select_word_or_next(&state, true)
    select_word_or_next(&state, true) // "food" is not a whole-word hit
    testing.expect_value(t, len(state.cursors), 2)
    lo, hi := selection_range(state.cursors[1])
    testing.expect_value(t, lo, 9)
    testing.expect_value(t, hi, 12)

    // Substring mode reaches the "foo" inside "food".
    sub := ops_state("foo food foo", 1)
    defer destroy(&sub)
    select_word_or_next(&sub, false)
    select_word_or_next(&sub, false)
    slo, shi := selection_range(sub.cursors[1])
    testing.expect_value(t, slo, 4)
    testing.expect_value(t, shi, 7)
}

@(test)
test_select_next_reaches_occurrence_before_primary :: proc(t: ^testing.T) {
    // Starting on the last "foo", the wrap must reach the middle one, not stop
    // at the document-first occurrence because it is already selected.
    state := ops_state("foo bar foo baz foo", 17)
    defer destroy(&state)

    select_word_or_next(&state, true) // selects the third "foo" at 16
    select_word_or_next(&state, true) // wraps to the first at 0
    testing.expect_value(t, len(state.cursors), 2)
    select_word_or_next(&state, true) // must find the middle one at 8
    testing.expect_value(t, len(state.cursors), 3)

    found := false
    for cursor in state.cursors {
        lo, hi := selection_range(cursor)
        if lo == 8 && hi == 11 {
            found = true
        }
    }
    testing.expect(t, found, "the occurrence between the first and the primary is reachable")
}

// An occurrence that overlaps a selection is not a free one: on "aaaa" the
// wrap must not add [1, 3), which would merge every selection into one.
@(test)
test_select_next_skips_an_overlapping_occurrence :: proc(t: ^testing.T) {
    state := ops_state("aaaa", 0)
    defer destroy(&state)
    select_range(&state, 0, 2)

    select_word_or_next(&state, false)
    testing.expect_value(t, len(state.cursors), 2)
    select_word_or_next(&state, false)
    testing.expect_value(t, len(state.cursors), 2)
    lo, hi := selection_range(state.cursors[0])
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 2)
    lo, hi = selection_range(state.cursors[1])
    testing.expect_value(t, lo, 2)
    testing.expect_value(t, hi, 4)
}

@(private = "file")
expect_change :: proc(t: ^testing.T, state: ^State, lo, old_hi, new_hi: int, loc := #caller_location) {
    change, ok := change_at(state, state.revision)
    testing.expect(t, ok, "the last change is in the log", loc = loc)
    testing.expect_value(t, change.lo, lo, loc = loc)
    testing.expect_value(t, change.old_hi, old_hi, loc = loc)
    testing.expect_value(t, change.new_hi, new_hi, loc = loc)
}

// Each revision logs the span it changed, in offsets of the text before and
// after it.
@(test)
test_change_log_records_each_span :: proc(t: ^testing.T) {
    state := ops_state("hello world", 0)
    defer destroy(&state)
    expect_change(t, &state, 0, 0, 11)

    testing.expect_value(t, insert_at(&state, 5, ","), Error.None)
    expect_change(t, &state, 5, 5, 6)
    testing.expect_value(t, delete_range(&state, 0, 2), Error.None)
    expect_change(t, &state, 0, 2, 0)
    testing.expect_value(t, replace_range(&state, 1, 3, "XY"), Error.None)
    expect_change(t, &state, 1, 4, 3)

    // "lXY world": two edits far apart are one bounding span.
    testing.expect_value(t, replace_ranges(&state, {{start = 0, end = 1, text = "L"}, {start = 4, end = 9, text = "w"}}), 2)
    testing.expect_value(t, text(&state), "LXY w")
    expect_change(t, &state, 0, 9, 5)

    undo(&state)
    expect_change(t, &state, 0, 5, 9)
    redo(&state)
    expect_change(t, &state, 0, 9, 5)

    // A reader more than CHANGE_LOG revisions behind gets nothing.
    behind := state.revision
    for _ in 0 ..< CHANGE_LOG {
        testing.expect_value(t, insert_at(&state, 0, "x"), Error.None)
    }
    _, ok := change_at(&state, behind)
    testing.expect(t, !ok, "an overwritten change is gone")
    _, ok = change_at(&state, behind + 1)
    testing.expect(t, ok, "the oldest kept change is there")
}

// The joined span of several revisions turns the old text into the new one.
@(test)
test_changes_since_joins_revisions :: proc(t: ^testing.T) {
    state := ops_state("0123456789", 0)
    defer destroy(&state)
    base := state.revision

    testing.expect_value(t, insert_at(&state, 8, "ab"), Error.None)
    testing.expect_value(t, delete_range(&state, 1, 2), Error.None)
    change, ok := changes_since(&state, base)
    testing.expect(t, ok, "the revisions are in the log")
    testing.expect_value(t, change.lo, 1)
    testing.expect_value(t, change.old_hi, 8)
    testing.expect_value(t, change.new_hi, 8)
    testing.expect_value(t, text(&state), "034567ab89")

    undo(&state)
    undo(&state)
    change, ok = changes_since(&state, base)
    testing.expect(t, ok, "undo is in the log")
    testing.expect(t, change.lo <= change.old_hi && change.new_hi - change.old_hi == 0, "undo of both returns the length")

    _, ok = changes_since(&state, state.revision)
    testing.expect(t, !ok, "no changes since the current revision")
    for _ in 0 ..= CHANGE_LOG {
        testing.expect_value(t, insert_at(&state, 0, "x"), Error.None)
    }
    _, ok = changes_since(&state, base)
    testing.expect(t, !ok, "a reader behind the log gets nothing")
}

// The patched line table equals a fresh one after random edits, undo and redo.
@(test)
test_line_table_patch_matches_rebuild :: proc(t: ^testing.T) {
    state := ops_state("a\nbb\n\nccc\n", 0)
    defer destroy(&state)
    gen := rand.create_u64(11)
    context.random_generator = rand.default_random_generator(&gen)
    pieces := [?]string{"x", "\n", "y\nz", "\n\n", "q"}

    for round in 0 ..< 500 {
        n   := length(&state)
        pos := rand.int_max(n + 1)
        switch rand.int_max(6) {
        case 0, 1:
            _ = insert_at(&state, pos, pieces[rand.int_max(len(pieces))])
        case 2:
            _ = delete_range(&state, pos, min(rand.int_max(4), n - pos))
        case 3:
            if n > 2 {
                set_cursors(&state, {{caret = 0, anchor = 0}, {caret = n, anchor = n}})
                insert_text(&state, "\n")
            }
        case 4:
            undo(&state)
        case 5:
            redo(&state)
        }
        // Read only every other round, so a patch can span several revisions.
        if round % 2 == 1 {
            continue
        }
        patched := resolved_lines(line_table(&state), context.temp_allocator)
        state.lines_valid = false
        fresh := resolved_lines(line_table(&state), context.temp_allocator)
        if !slices_equal(patched, fresh) {
            testing.expectf(t, false, "round %d: patched %v, fresh %v", round, patched, fresh)
            return
        }
    }
}

@(private = "file")
resolved_lines :: proc(table: Line_Table, allocator := context.allocator) -> []int {
    out := make([]int, len(table.starts), allocator)
    for i in 0 ..< len(out) {
        out[i] = line_start_at(table, i)
    }
    return out
}

@(private = "file")
slices_equal :: proc(a, b: []int) -> bool {
    if len(a) != len(b) {
        return false
    }
    for v, i in a {
        if b[i] != v {
            return false
        }
    }
    return true
}

// A selection that ends at a line start does not take that line.
@(test)
test_line_ops_skip_a_line_the_selection_only_touches :: proc(t: ^testing.T) {
    state := ops_state("aaa\nbbb\nccc", 0)
    defer destroy(&state)

    select_range(&state, 0, 4) // "aaa\n"
    move_lines(&state, 1)
    testing.expect_value(t, text(&state), "bbb\naaa\nccc")

    select_range(&state, 4, 8) // "aaa\n"
    duplicate_lines(&state, 1)
    testing.expect_value(t, text(&state), "bbb\naaa\naaa\nccc")
}

@(test)
test_move_and_duplicate_lines :: proc(t: ^testing.T) {
    state := ops_state("aaa\nbbb\nccc", 4) // caret on "bbb"
    defer destroy(&state)

    move_lines(&state, -1)
    testing.expect_value(t, text(&state), "bbb\naaa\nccc")
    testing.expect_value(t, primary_cursor(&state).caret, 0)

    move_lines(&state, 1)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc")

    undo(&state)
    undo(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc")

    set_single_cursor(&state, 4)
    duplicate_lines(&state, 1)
    testing.expect_value(t, text(&state), "aaa\nbbb\nbbb\nccc")
    testing.expect_value(t, primary_cursor(&state).caret, 8)
}

@(test)
test_trim_trailing_whitespace :: proc(t: ^testing.T) {
    state := ops_state("aaa  \nbbb\t\n\tccc \n", 0)
    defer destroy(&state)

    trim_trailing_whitespace(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb\n\tccc\n")

    // Leading indentation is preserved; a clean buffer is left unchanged.
    undo(&state)
    testing.expect_value(t, text(&state), "aaa  \nbbb\t\n\tccc \n")
}

@(test)
test_align_at_char :: proc(t: ^testing.T) {
    // Select the whole block and align the `=` into one column. Whitespace
    // before the target is normalized, so both under- and over-spaced lines snap.
    content := "a = 1\nbb = 2\nccc     = 3"
    state   := ops_state(content, 0)
    defer destroy(&state)
    state.cursors[0].anchor = 0
    state.cursors[0].caret = len(content)

    align_at_char(&state, '=')
    testing.expect_value(t, text(&state), "a   = 1\nbb  = 2\nccc = 3")

    // A block already aligned is not edited.
    revision := state.revision
    align_at_char(&state, '=')
    testing.expect_value(t, state.revision, revision)

    // One undo entry restores the original block.
    undo(&state)
    testing.expect_value(t, text(&state), content)

    // A line whose target is its first non-blank character keeps its indentation,
    // and lines without the target are left alone.
    state2 := ops_state("x = 1\n= 2\nnope", 0)
    defer destroy(&state2)
    state2.cursors[0].anchor = 0
    state2.cursors[0].caret = len(text(&state2))
    align_at_char(&state2, '=')
    testing.expect_value(t, text(&state2), "x = 1\n= 2\nnope")

    // A tab-indented line contributes its display width, so the space padding
    // lands the target on the same column the tab-indented one reaches.
    tabbed_src := "\tb = 2\nlonger = 3"
    tabbed     := ops_state(tabbed_src, 0)
    defer destroy(&tabbed)
    tabbed.cursors[0].anchor = 0
    tabbed.cursors[0].caret = len(tabbed_src)
    align_at_char(&tabbed, '=')
    // "\tb" ends at column 5 and "longer" at 6, so both '=' land on column 7.
    // Counting the tab as one column would pad "\tb" out to column 10.
    testing.expect_value(t, text(&tabbed), "\tb  = 2\nlonger = 3")
}

@(test)
test_brace_block :: proc(t: ^testing.T) {
    // At the end of a line, `{` opens a three-line block with the caret parked
    // on the indented middle line.
    state := ops_state("foo", 3)
    defer destroy(&state)
    testing.expect(t, brace_block_applies(&state), "should apply at line end")
    insert_brace_block(&state)
    testing.expect_value(t, text(&state), "foo{\n    \n}")
    testing.expect_value(t, primary_cursor(&state).caret, 9)
    undo(&state)
    testing.expect_value(t, text(&state), "foo")

    // The opening line's indentation is carried onto the closing brace.
    state2 := ops_state("\tbar", 4)
    defer destroy(&state2)
    insert_brace_block(&state2)
    testing.expect_value(t, text(&state2), "\tbar{\n\t    \n\t}")

    // Mid-line, with a selection, or multi-cursor: the block form does not apply.
    state3 := ops_state("foobar", 3)
    defer destroy(&state3)
    testing.expect(t, !brace_block_applies(&state3), "should not apply mid-line")

    state4 := ops_state("foo", 3)
    defer destroy(&state4)
    state4.cursors[0].anchor = 0 // selection covering "foo"
    testing.expect(t, !brace_block_applies(&state4), "should not apply with a selection")
}

@(test)
test_indent_outdent :: proc(t: ^testing.T) {
    state := ops_state("aaa\nbbb\nccc", 0)
    defer destroy(&state)
    state.cursors[0].anchor = 0
    state.cursors[0].caret = 5 // covers lines 1 and 2

    indent_lines(&state)
    testing.expect_value(t, text(&state), "    aaa\n    bbb\nccc")

    outdent_lines(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc")

    outdent_lines(&state) // nothing left to remove: no-op
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc")
}

// Indenting a blank line would only add trailing whitespace, so it is skipped.
@(test)
test_indent_skips_blank_lines :: proc(t: ^testing.T) {
    state := ops_state("aaa\n\n  \nbbb", 0)
    defer destroy(&state)
    state.cursors[0].anchor = 0
    state.cursors[0].caret = 11 // covers all four lines

    indent_lines(&state)
    testing.expect_value(t, text(&state), "    aaa\n\n  \n    bbb")
}

@(test)
test_insert_tab :: proc(t: ^testing.T) {
    state := ops_state("ab", 0)
    defer destroy(&state)

    // From column 0, a soft tab fills a whole TAB_WIDTH stop.
    set_single_cursor(&state, 0)
    insert_tab(&state)
    testing.expect_value(t, text(&state), "    ab")
    testing.expect_value(t, primary_cursor(&state).caret, 4)

    // From column 6, it only pads to the next stop (column 8): 2 spaces.
    set_single_cursor(&state, 6)
    insert_tab(&state)
    testing.expect_value(t, text(&state), "    ab  ")
    testing.expect_value(t, primary_cursor(&state).caret, 8)

    // A literal tab counts as a whole stop, so the caret after "\tab" is at
    // column 6 and pads 2 to reach column 8 — counting the tab as one column
    // would pad 1.
    tabbed := ops_state("\tab", 3)
    defer destroy(&tabbed)
    insert_tab(&tabbed)
    testing.expect_value(t, text(&tabbed), "\tab  ")
}

@(test)
test_tab_width_is_per_state :: proc(t: ^testing.T) {
    wide := ops_state("aaa", 0)
    defer destroy(&wide)
    narrow := ops_state("aaa", 0)
    defer destroy(&narrow)

    set_tab_width(&wide, 8)
    testing.expect_value(t, tab_width(&wide), 8)
    testing.expect_value(t, tab_width(&narrow), default_tab_width())

    indent_lines(&wide)
    indent_lines(&narrow)
    testing.expect_value(t, text(&wide), "        aaa")
    testing.expect_value(t, text(&narrow), "    aaa")

    // Back to 0: the state follows the default again.
    set_tab_width(&wide, 0)
    testing.expect_value(t, tab_width(&wide), default_tab_width())
}

@(test)
test_detect_indent :: proc(t: ^testing.T) {
    spaces := ops_state("a\n  b\n    c\n\n  d", 0)
    defer destroy(&spaces)
    info := detect_indent(&spaces)
    testing.expect_value(t, info.style, Indent_Style.Spaces)
    testing.expect_value(t, info.width, 2)
    testing.expect_value(t, info.space_lines, 3)
    testing.expect_value(t, info.tab_lines, 0)

    tabs := ops_state("a\n\tb\n\t\tc\n    d", 0)
    defer destroy(&tabs)
    info = detect_indent(&tabs)
    testing.expect_value(t, info.style, Indent_Style.Tabs)
    testing.expect_value(t, info.width, 0)
    testing.expect_value(t, info.tab_lines, 2)
    testing.expect_value(t, info.space_lines, 1)

    flat := ops_state("a\nb\n", 0)
    defer destroy(&flat)
    info = detect_indent(&flat)
    testing.expect_value(t, info.style, Indent_Style.Unknown)
    testing.expect_value(t, info.width, 0)
}

@(test)
test_toggle_comment :: proc(t: ^testing.T) {
    state := ops_state("aaa\n\n\tbbb", 0)
    defer destroy(&state)
    select_all(&state)

    toggle_comment(&state, "//")
    testing.expect_value(t, text(&state), "// aaa\n\n\t// bbb")

    toggle_comment(&state, "//")
    testing.expect_value(t, text(&state), "aaa\n\n\tbbb")
}

@(test)
test_delete_word_and_lines :: proc(t: ^testing.T) {
    state := ops_state("hello world", 11)
    defer destroy(&state)

    delete_word_backward(&state)
    testing.expect_value(t, text(&state), "hello ")

    set_text(&state, "aaa\nbbb\nccc")
    set_single_cursor(&state, 5)
    delete_lines(&state)
    testing.expect_value(t, text(&state), "aaa\nccc")
    testing.expect_value(t, primary_cursor(&state).caret, 4)
}

@(test)
test_delete_to_line_end :: proc(t: ^testing.T) {
    state := ops_state("hello world\nnext", 5)
    defer destroy(&state)

    delete_to_line_end(&state)
    testing.expect_value(t, text(&state), "hello\nnext")
    testing.expect_value(t, primary_cursor(&state).caret, 5)

    delete_to_line_end(&state)
    testing.expect_value(t, text(&state), "hellonext")

    undo(&state)
    undo(&state)
    testing.expect_value(t, text(&state), "hello world\nnext")

    set_cursors(&state, []Cursor{{caret = 2, anchor = 2}, {caret = 14, anchor = 14}})
    delete_to_line_end(&state)
    testing.expect_value(t, text(&state), "he\nne")
}

@(test)
test_delete_to_line_start :: proc(t: ^testing.T) {
    state := ops_state("first\nhello world", 11)
    defer destroy(&state)

    delete_to_line_start(&state)
    testing.expect_value(t, text(&state), "first\n world")
    testing.expect_value(t, primary_cursor(&state).caret, 6)

    delete_to_line_start(&state)
    testing.expect_value(t, text(&state), "first world")

    undo(&state)
    undo(&state)
    testing.expect_value(t, text(&state), "first\nhello world")

    set_cursors(&state, []Cursor{{caret = 3, anchor = 3}, {caret = 11, anchor = 11}})
    delete_to_line_start(&state)
    testing.expect_value(t, text(&state), "st\n world")
}

// Two carets in one word grow onto the same boundary. Before they were merged,
// the second range started behind the first delete and the running offset made a
// negative edit position: wrong bytes removed, a corrupt undo entry, then a panic.
@(test)
test_delete_word_merges_carets_in_one_word :: proc(t: ^testing.T) {
    state := ops_state("hello world", 3)
    defer destroy(&state)

    set_cursors(&state, []Cursor{{caret = 3, anchor = 3}, {caret = 5, anchor = 5}})
    testing.expect_value(t, len(state.cursors), 2)

    delete_word_backward(&state)
    testing.expect_value(t, text(&state), " world")
    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, primary_cursor(&state).caret, 0)

    undo(&state)
    testing.expect_value(t, text(&state), "hello world")

    set_cursors(&state, []Cursor{{caret = 6, anchor = 6}, {caret = 8, anchor = 8}})
    delete_word_forward(&state)
    testing.expect_value(t, text(&state), "hello ")
    testing.expect_value(t, len(state.cursors), 1)
}

@(test)
test_replace_ranges :: proc(t: ^testing.T) {
    // A rename's occurrences: three spans of "foo" replaced in one undo entry,
    // handed in unsorted so the ordering is the operation's job, not the caller's.
    state := ops_state("foo bar foo baz foo", 4)
    defer destroy(&state)

    n := replace_ranges(&state, []Replace{{start = 16, end = 19, text = "quux"}, {start = 0, end = 3, text = "quux"}, {start = 8, end = 11, text = "quux"}})
    testing.expect_value(t, n, 3)
    testing.expect_value(t, text(&state), "quux bar quux baz quux")
    // The caret sat after the first replacement, so it shifts by that one edit.
    testing.expect_value(t, primary_cursor(&state).caret, 5)

    // One undo entry for the whole set.
    undo(&state)
    testing.expect_value(t, text(&state), "foo bar foo baz foo")

    // Overlapping and out-of-bounds ranges are skipped rather than corrupting.
    set_text(&state, "abcdef")
    set_single_cursor(&state, 0)
    m := replace_ranges(&state, []Replace{{start = 0, end = 3, text = "X"}, {start = 2, end = 4, text = "Y"}, {start = 5, end = 99, text = "Z"}})
    testing.expect_value(t, m, 1)
    testing.expect_value(t, text(&state), "Xdef")
}

@(test)
test_insert_at_and_delete_range :: proc(t: ^testing.T) {
    state := ops_state("hello world", 0)
    defer destroy(&state)

    testing.expect_value(t, insert_at(&state, 5, ","), Error.None)
    testing.expect_value(t, text(&state), "hello, world")

    testing.expect_value(t, delete_range(&state, 0, 7), Error.None)
    testing.expect_value(t, text(&state), "world")

    testing.expect_value(t, replace_range(&state, 0, 5, "earth"), Error.None)
    testing.expect_value(t, text(&state), "earth")

    // Each landed as its own undo entry.
    undo(&state)
    testing.expect_value(t, text(&state), "world")
    undo(&state)
    testing.expect_value(t, text(&state), "hello, world")
    undo(&state)
    testing.expect_value(t, text(&state), "hello world")
}

// An offset outside the buffer is refused, not clamped, and changes neither the
// text nor the undo history.
@(test)
test_checked_edits_reject_out_of_range :: proc(t: ^testing.T) {
    state := ops_state("abc", 0)
    defer destroy(&state)
    revision := state.revision

    testing.expect_value(t, insert_at(&state, 4, "x"), Error.Out_Of_Range)
    testing.expect_value(t, insert_at(&state, -1, "x"), Error.Out_Of_Range)
    testing.expect_value(t, delete_range(&state, 2, 5), Error.Out_Of_Range)
    testing.expect_value(t, delete_range(&state, 0, -1), Error.Out_Of_Range)
    testing.expect_value(t, replace_range(&state, 3, 1, "x"), Error.Out_Of_Range)
    testing.expect_value(t, text(&state), "abc")
    testing.expect_value(t, state.revision, revision)
    testing.expect_value(t, undo_depth(&state), 0)

    testing.expect(t, valid_offset(&state, 3), "the end is a valid insert offset")
    testing.expect(t, !valid_offset(&state, 4), "past the end is not")
    testing.expect(t, valid_range(&state, 3, 0), "an empty range at the end is valid")
    testing.expect(t, !valid_range(&state, 3, 1), "a byte past the end is not")
}

// The cursors move with the edit, like every other one-undo-entry operation.
@(test)
test_insert_at_remaps_cursors :: proc(t: ^testing.T) {
    state := ops_state("abcdef", 4)
    defer destroy(&state)

    testing.expect_value(t, insert_at(&state, 1, "XY"), Error.None)
    testing.expect_value(t, text(&state), "aXYbcdef")
    testing.expect_value(t, primary_cursor(&state).caret, 6)

    testing.expect_value(t, delete_range(&state, 0, 3), Error.None)
    testing.expect_value(t, text(&state), "bcdef")
    testing.expect_value(t, primary_cursor(&state).caret, 3)
}

@(test)
test_line_ops_keep_every_cursor :: proc(t: ^testing.T) {
    state := ops_state("aaa\nbbb\nccc\nddd\neee", 0)
    defer destroy(&state)

    // Carets on "bbb" and "ddd".
    set_cursors(&state, {Cursor{caret = 4, anchor = 4}, Cursor{caret = 12, anchor = 12}})
    move_lines(&state, -1)
    testing.expect_value(t, text(&state), "bbb\naaa\nddd\nccc\neee")
    testing.expect_value(t, len(state.cursors), 2)
    testing.expect_value(t, state.cursors[0].caret, 0)
    testing.expect_value(t, state.cursors[1].caret, 8)

    // The first block is at the top, so nothing moves.
    move_lines(&state, -1)
    testing.expect_value(t, text(&state), "bbb\naaa\nddd\nccc\neee")
    testing.expect_value(t, len(state.cursors), 2)

    move_lines(&state, 1)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc\nddd\neee")

    duplicate_lines(&state, 1)
    testing.expect_value(t, text(&state), "aaa\nbbb\nbbb\nccc\nddd\nddd\neee")
    testing.expect_value(t, state.cursors[0].caret, 8)
    testing.expect_value(t, state.cursors[1].caret, 20)
    undo(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc\nddd\neee")

    set_cursors(&state, {Cursor{caret = 0, anchor = 0}, Cursor{caret = 12, anchor = 12}})
    join_lines(&state)
    testing.expect_value(t, text(&state), "aaa bbb\nccc\nddd eee")
    testing.expect_value(t, len(state.cursors), 2)
    testing.expect_value(t, state.cursors[0].caret, 3)
    testing.expect_value(t, state.cursors[1].caret, 15)
    undo(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb\nccc\nddd\neee")
}

@(test)
test_insert_line_keeps_indent :: proc(t: ^testing.T) {
    state := ops_state("    foo\n    bar", 5)
    defer destroy(&state)

    insert_line_below(&state)
    testing.expect_value(t, text(&state), "    foo\n    \n    bar")
    testing.expect_value(t, primary_cursor(&state).caret, 12)

    insert_line_above(&state)
    testing.expect_value(t, text(&state), "    foo\n    \n    \n    bar")
    testing.expect_value(t, primary_cursor(&state).caret, 12)
}

@(test)
test_newline_splits_a_bracket_pair :: proc(t: ^testing.T) {
    state := ops_state("  f({})", 5)
    defer destroy(&state)

    insert_newline(&state)
    testing.expect_value(t, text(&state), "  f({\n      \n  })")
    testing.expect_value(t, primary_cursor(&state).caret, 12)
}

@(test)
test_hard_tab_indent :: proc(t: ^testing.T) {
    state := ops_state("all:\n\techo", 4)
    defer destroy(&state)
    set_indent_style(&state, .Tabs)

    insert_newline(&state)
    insert_tab(&state)
    insert_text(&state, "x")
    testing.expect_value(t, text(&state), "all:\n\tx\n\techo")

    select_all(&state)
    indent_lines(&state)
    testing.expect_value(t, text(&state), "\tall:\n\t\tx\n\t\techo")
    outdent_lines(&state)
    testing.expect_value(t, text(&state), "all:\n\tx\n\techo")

    set_indent_style(&state, .Spaces)
    set_single_cursor(&state, 4)
    insert_tab(&state)
    testing.expect_value(t, text(&state), "all:    \n\tx\n\techo")
}

@(test)
test_toggle_block_comment :: proc(t: ^testing.T) {
    state := ops_state("a = b + c", 0)
    defer destroy(&state)

    select_range(&state, 4, 9)
    toggle_block_comment(&state, "/*", "*/")
    testing.expect_value(t, text(&state), "a = /* b + c */")
    lo, hi := selection_range(primary_cursor(&state))
    testing.expect_value(t, lo, 4)
    testing.expect_value(t, hi, 15)

    toggle_block_comment(&state, "/*", "*/")
    testing.expect_value(t, text(&state), "a = b + c")

    // No selection: the text of the line, without its indent.
    line := ops_state("    x := 1", 6)
    defer destroy(&line)
    toggle_block_comment(&line, "<!--", "-->")
    testing.expect_value(t, text(&line), "    <!-- x := 1 -->")
    toggle_block_comment(&line, "<!--", "-->")
    testing.expect_value(t, text(&line), "    x := 1")
}

// Two edits joined are one undo step, and a redo puts both back.
@(test)
test_join_last_undo :: proc(t: ^testing.T) {
    state := ops_state("a = a", 1)
    defer destroy(&state)

    insert_text(&state, "b")
    testing.expect(t, insert_at(&state, 6, "b") == .None)
    join_last_undo(&state)
    testing.expect_value(t, text(&state), "ab = ab")

    undo(&state)
    testing.expect_value(t, text(&state), "a = a")
    testing.expect_value(t, primary_cursor(&state).caret, 1)

    redo(&state)
    testing.expect_value(t, text(&state), "ab = ab")
}

// The ranges, not the text, pick the next selection: the "x" at 6 is not one of them.
@(test)
test_select_range_or_next :: proc(t: ^testing.T) {
    state := ops_state("x = 1; x; y = x", 1)
    defer destroy(&state)
    ranges := [][2]int{{0, 1}, {14, 15}}

    testing.expect(t, select_range_or_next(&state, ranges))
    lo, hi := selection_range(primary_cursor(&state))
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 1)

    testing.expect(t, select_range_or_next(&state, ranges))
    testing.expect_value(t, len(state.cursors), 2)
    lo, hi = selection_range(state.cursors[1])
    testing.expect_value(t, lo, 14)
    testing.expect_value(t, hi, 15)

    testing.expect(t, select_range_or_next(&state, ranges)) // every range taken: no growth
    testing.expect_value(t, len(state.cursors), 2)

    other := ops_state("x = 1; x; y = x", 7)
    defer destroy(&other)
    testing.expect(t, !select_range_or_next(&other, ranges)) // the caret is on no range
}

// Wide characters before the target count two columns each.
@(test)
test_align_at_char_wide :: proc(t: ^testing.T) {
    content := "中文 = 1\nab = 2"
    state   := ops_state(content, 0)
    defer destroy(&state)
    state.cursors[0].anchor = 0
    state.cursors[0].caret = len(content)

    align_at_char(&state, '=')
    testing.expect_value(t, text(&state), "中文 = 1\nab   = 2")
}

// Inserts at one offset keep their order, an insert lands before a replace that
// starts there, and the skipped ranges are named by their index.
@(test)
test_replace_ranges_order_and_skips :: proc(t: ^testing.T) {
    state := ops_state("0123456789", 0)
    defer destroy(&state)

    n := replace_ranges(&state, []Replace{{start = 5, end = 7, text = "X"}, {start = 5, end = 5, text = "A"}, {start = 5, end = 5, text = "B"}})
    testing.expect_value(t, n, 3)
    testing.expect_value(t, text(&state), "01234ABX789")

    set_text(&state, "abcdef")
    skipped: [dynamic]int
    defer delete(skipped)
    m := replace_ranges(&state, []Replace{{start = 2, end = 4, text = "Y"}, {start = 0, end = 3, text = "X"}, {start = 5, end = 99, text = "Z"}}, &skipped)
    testing.expect_value(t, m, 1)
    testing.expect_value(t, text(&state), "Xdef")
    testing.expect_value(t, len(skipped), 2)
    if len(skipped) == 2 {
        testing.expect_value(t, skipped[0], 0)
        testing.expect_value(t, skipped[1], 2)
    }

    // All or nothing: one bad range applies none.
    set_text(&state, "abcdef")
    revision := state.revision
    k        := replace_ranges(&state, []Replace{{start = 0, end = 1, text = "X"}, {start = 3, end = 99, text = "Z"}}, all_or_nothing = true)
    testing.expect_value(t, k, 0)
    testing.expect_value(t, text(&state), "abcdef")
    testing.expect_value(t, state.revision, revision)
}

// Escape keeps the cursor that was there before the extra ones were added.
@(test)
test_clear_selections_keeps_the_origin_cursor :: proc(t: ^testing.T) {
    state := ops_state("aaa\nbbb\nccc", 1)
    defer destroy(&state)
    add_cursor_vertical(&state, 1)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 3)
    clear_selections(&state)
    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, state.cursors[0].caret, 1)

    set_single_cursor(&state, 9)
    add_cursor_vertical(&state, -1)
    clear_selections(&state)
    testing.expect_value(t, state.cursors[0].caret, 9)

    set_single_cursor(&state, 0)
    select_word_or_next(&state, false)
    select_word_or_next(&state, false)
    testing.expect_value(t, len(state.cursors), 1) // "aaa" occurs once
    set_text(&state, "x y x y x")
    set_single_cursor(&state, 4)
    select_word_or_next(&state, false)
    select_word_or_next(&state, false)
    select_word_or_next(&state, false)
    testing.expect_value(t, len(state.cursors), 3)
    clear_selections(&state)
    testing.expect_value(t, state.cursors[0].caret, 5)
}

// Delete line on the last line takes the newline before it, so no empty line stays.
@(test)
test_delete_lines_on_the_last_line :: proc(t: ^testing.T) {
    state := ops_state("a\nb", 2)
    defer destroy(&state)
    delete_lines(&state)
    testing.expect_value(t, text(&state), "a")

    set_text(&state, "only")
    set_single_cursor(&state, 2)
    delete_lines(&state)
    testing.expect_value(t, text(&state), "")

    set_text(&state, "a\nb\nc")
    set_cursors(&state, {Cursor{caret = 2, anchor = 2}, Cursor{caret = 4, anchor = 4}})
    delete_lines(&state)
    testing.expect_value(t, text(&state), "a")

    set_text(&state, "a\nb\n")
    set_single_cursor(&state, 2)
    delete_lines(&state)
    testing.expect_value(t, text(&state), "a\n")
}
