package textedit

import "core:testing"
import "core:unicode/utf8"

@(test)
test_insert_and_undo_redo :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "hello")
    insert_text(&state, " world")
    testing.expect_value(t, text(&state), "hello world")

    undo(&state)
    testing.expect_value(t, text(&state), "hello")
    testing.expect_value(t, primary_cursor(&state).caret, 5)

    undo(&state)
    testing.expect_value(t, text(&state), "")

    redo(&state)
    redo(&state)
    testing.expect_value(t, text(&state), "hello world")
    testing.expect_value(t, primary_cursor(&state).caret, 11)
}

@(test)
test_selection_replace :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "foo bar baz")
    set_single_cursor(&state, 4)
    move_word(&state, 1, true) // select "bar"
    testing.expect_value(t, primary_cursor(&state).caret, 7)

    insert_text(&state, "qux")
    testing.expect_value(t, text(&state), "foo qux baz")

    undo(&state)
    testing.expect_value(t, text(&state), "foo bar baz")
}

@(test)
test_word_jump :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "one two_three  four")
    set_single_cursor(&state, 0)

    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 3) // after "one"
    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 13) // after "two_three"
    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 19) // after "four"

    move_word(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 15) // start of "four"
}

// A non-ASCII letter is part of a word, a non-ASCII dash is not.
@(test)
test_word_jump_unicode :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // "foo" 0..3, the em dash 3..6, "bar" 6..9, " " 9, "größe" 10..17.
    insert_text(&state, "foo—bar größe")
    set_single_cursor(&state, 0)

    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 3)
    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 6)
    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 9)
    move_word(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 17)
    move_word(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 10)
    move_word(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 6)

    txt           := text(&state)
    lo, hi, found := word_range_at(txt, 1)
    testing.expect(t, found)
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 3)
    lo, hi, found = word_range_at(txt, 12)
    testing.expect(t, found)
    testing.expect_value(t, lo, 10)
    testing.expect_value(t, hi, 17)
    testing.expect(t, word_bounded(txt, 6, 9), "the dash bounds \"bar\"")
}

@(test)
test_bracket_match :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "call(a, (b), c)")
    set_single_cursor(&state, 4) // in front of '('

    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 14) // the outer ')'

    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 4) // back to '('

    move_to_matching_bracket(&state, true)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 4)
    testing.expect_value(t, hi, 15) // both brackets included
}

@(test)
test_bracket_match_enclosing :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "call(a, b, c)")
    set_single_cursor(&state, 8) // inside the parens, between "b," and " c"

    // Not adjacent to a bracket: jumps out to the enclosing '('.
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 4)

    set_single_cursor(&state, 8)
    move_to_matching_bracket(&state, true)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 4)
    testing.expect_value(t, hi, 13) // whole "(a, b, c)" pair
}

@(test)
test_insert_newline_auto_indent :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Caret at end of an indented line: the new line keeps the indent.
    insert_text(&state, "    foo")
    insert_newline(&state)
    testing.expect_value(t, text(&state), "    foo\n    ")

    // After an opening brace, add one more level (4 spaces).
    brace: State
    init(&brace)
    defer destroy(&brace)
    insert_text(&brace, "if x {")
    insert_newline(&brace)
    testing.expect_value(t, text(&brace), "if x {\n    ")
}

@(test)
test_auto_pairing :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Typing an opener inserts the pair with the caret between.
    insert_pair(&state, '(', ')')
    testing.expect_value(t, text(&state), "()")
    testing.expect_value(t, primary_cursor(&state).caret, 1)

    // Typing the closer over the auto-inserted one just steps past it.
    insert_or_step(&state, ')')
    testing.expect_value(t, text(&state), "()")
    testing.expect_value(t, primary_cursor(&state).caret, 2)

    // Backspace between an empty pair deletes both sides.
    set_single_cursor(&state, 1)
    delete_backward(&state)
    testing.expect_value(t, text(&state), "")

    // Quote wraps a selection.
    insert_text(&state, "abc")
    select_range(&state, 0, 3)
    insert_quote(&state, '"')
    testing.expect_value(t, text(&state), "\"abc\"")

    // Apostrophe after a word char inserts a single quote, not a pair.
    set_single_cursor(&state, 0)
    insert_text(&state, "don")
    insert_quote(&state, '\'')
    testing.expect_value(t, text(&state), "don'\"abc\"")
}

@(test)
test_block_comment_pairing :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Typing `*` right after a `/` closes the block comment: `/*|*/`.
    insert_text(&state, "/")
    testing.expect(t, block_comment_applies(&state), "should apply after a slash")
    insert_block_comment(&state)
    testing.expect_value(t, text(&state), "/**/")
    testing.expect_value(t, primary_cursor(&state).caret, 2)

    // Undo removes the whole inserted `**/` in one step.
    undo(&state)
    testing.expect_value(t, text(&state), "/")

    // Not right after a slash: no auto-close.
    set_single_cursor(&state, 0)
    insert_text(&state, "x")
    testing.expect(t, !block_comment_applies(&state), "should not apply after a non-slash")

    // A selection suppresses it too.
    select_range(&state, 0, 1)
    testing.expect(t, !block_comment_applies(&state), "should not apply with a selection")
}

@(test)
test_select_between_brackets :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "call(a, b, c)")

    // From inside the parens: selects "a, b, c" (brackets excluded).
    set_single_cursor(&state, 8)
    select_between_brackets(&state)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 5) // just after '('
    testing.expect_value(t, hi, 12) // just before ')'

    // From directly next to the opening bracket: same span.
    set_single_cursor(&state, 4)
    select_between_brackets(&state)
    cursor = primary_cursor(&state)
    lo, hi = selection_range(cursor)
    testing.expect_value(t, lo, 5)
    testing.expect_value(t, hi, 12)
}

@(test)
test_multi_cursor_insert :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "aa\nbb\ncc")
    set_single_cursor(&state, 0)
    add_cursor_vertical(&state, 1)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 3)

    insert_text(&state, "> ")
    testing.expect_value(t, text(&state), "> aa\n> bb\n> cc")

    undo(&state)
    testing.expect_value(t, text(&state), "aa\nbb\ncc")
    testing.expect_value(t, len(state.cursors), 3)

    redo(&state)
    testing.expect_value(t, text(&state), "> aa\n> bb\n> cc")
}

@(test)
test_multi_cursor_backspace :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "xaa\nxbb")
    set_single_cursor(&state, 1)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 2)

    delete_backward(&state)
    testing.expect_value(t, text(&state), "aa\nbb")

    undo(&state)
    testing.expect_value(t, text(&state), "xaa\nxbb")
}

@(test)
test_backspace_adjacent_carets_after_pair :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "())")
    set_single_cursor(&state, 1)
    append(&state.cursors, Cursor{caret = 2, anchor = 2})

    // The first caret takes the pair, which is also what the second would delete.
    delete_backward(&state)
    testing.expect_value(t, text(&state), ")")
    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, primary_cursor(&state).caret, 0)

    undo(&state)
    testing.expect_value(t, text(&state), "())")
}

@(test)
test_utf8_columns :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "äöü\nabc")
    set_single_cursor(&state, 6) // after "äöü" (3 two-byte runes)
    testing.expect_value(t, primary_cursor(&state).preferred_column, 3)

    move_vertical(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 10) // after "abc"

    move_vertical(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 6)

    delete_backward(&state) // removes the two-byte 'ü'
    testing.expect_value(t, text(&state), "äö\nabc")
}

@(test)
test_document_moves_and_select_all :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "one\ntwo\nthree")
    move_document_start(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 0)
    move_document_end(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 13)

    select_all(&state)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 13)

    insert_text(&state, "replaced")
    testing.expect_value(t, text(&state), "replaced")
    undo(&state)
    testing.expect_value(t, text(&state), "one\ntwo\nthree")
}

@(test)
test_transform_case :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // No selection: acts on the word under the caret.
    insert_text(&state, "foo bar baz")
    set_single_cursor(&state, 5) // inside "bar"
    transform_case(&state, .Upper)
    testing.expect_value(t, text(&state), "foo BAR baz")

    undo(&state)
    testing.expect_value(t, text(&state), "foo bar baz")

    // Selection: title-cases every word in the range, keeps the selection.
    select_range(&state, 0, 11)
    transform_case(&state, .Title)
    testing.expect_value(t, text(&state), "Foo Bar Baz")
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 11)

    transform_case(&state, .Lower)
    testing.expect_value(t, text(&state), "foo bar baz")
}

@(test)
test_transform_case_two_carets_one_word :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "ßß ab")
    set_single_cursor(&state, 0)
    append(&state.cursors, Cursor{caret = 2, anchor = 2})
    append(&state.cursors, Cursor{caret = 6, anchor = 6})

    // The word is rewritten once, and each caret lands on a rune boundary.
    transform_case(&state, .Upper)
    testing.expect_value(t, text(&state), "ẞẞ AB")
    testing.expect_value(t, len(state.cursors), 3)
    testing.expect_value(t, state.cursors[0].caret, 0)
    testing.expect_value(t, state.cursors[1].caret, 3)
    testing.expect_value(t, state.cursors[2].caret, 8)

    undo(&state)
    testing.expect_value(t, text(&state), "ßß ab")
}

@(test)
test_transform_case_unicode :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // ß uppercases to the capital sharp s, which is one byte wider, so the
    // cursor has to be remapped rather than kept at the pre-edit offset.
    set_text(&state, "straße")
    select_range(&state, 0, len("straße"))
    transform_case(&state, .Upper)
    testing.expect_value(t, text(&state), "STRAẞE")
    lo, hi := selection_range(primary_cursor(&state))
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, len("STRAẞE"))

    transform_case(&state, .Lower)
    testing.expect_value(t, text(&state), "straße")

    set_text(&state, "ΑΒΓ δεζ Привет")
    select_range(&state, 0, len("ΑΒΓ δεζ Привет"))
    transform_case(&state, .Lower)
    testing.expect_value(t, text(&state), "αβγ δεζ привет")
    transform_case(&state, .Title)
    testing.expect_value(t, text(&state), "Αβγ Δεζ Привет")
}

@(test)
test_transform_case_multi_cursor_length_change :: proc(t: ^testing.T) {
    // Two words that both grow a byte: the second cursor's edit must land at
    // the offset the first one shifted it to.
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "straße gasse straße")
    // "straße" is 7 bytes, so the second word runs [14, 21).
    set_cursors(&state, {Cursor{anchor = 0, caret = 7}, Cursor{anchor = 14, caret = 21}})
    transform_case(&state, .Upper)
    testing.expect_value(t, text(&state), "STRAẞE gasse STRAẞE")

    undo(&state)
    testing.expect_value(t, text(&state), "straße gasse straße")
}

@(test)
test_grapheme_stepping :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // "e" + combining acute, a ZWJ emoji sequence, and a regional-indicator flag.
    content := "éx\U0001F469‍\U0001F4BB\U0001F1E9\U0001F1EA"
    set_text(&state, content)
    set_single_cursor(&state, 0)

    move_horizontal(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 3) // whole cluster
    move_horizontal(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 4) // "x"
    move_horizontal(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 15) // ZWJ sequence
    move_horizontal(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 23) // flag

    // Stepping back retraces the same boundaries.
    for expected in ([4]int{15, 4, 3, 0}) {
        move_horizontal(&state, -1, false)
        testing.expect_value(t, primary_cursor(&state).caret, expected)
    }

    // Backspace removes a whole cluster, never half of one.
    set_single_cursor(&state, len(content))
    delete_backward(&state)
    testing.expect_value(t, text(&state), "éx\U0001F469‍\U0001F4BB")
    delete_backward(&state)
    testing.expect_value(t, text(&state), "éx")

    // Delete forward is the same rule from the other side.
    set_single_cursor(&state, 0)
    delete_forward(&state)
    testing.expect_value(t, text(&state), "x")
}

@(test)
test_tab_display_columns :: proc(t: ^testing.T) {
    // A tab advances to the next stop; one already on a stop advances a span.
    testing.expect_value(t, column("\tab", 3, 4), 6)
    testing.expect_value(t, column("a\tb", 2, 4), 4)
    testing.expect_value(t, column("abc\t", 4, 4), 4)
    testing.expect_value(t, column("abcd\t", 5, 4), 8)
    testing.expect_value(t, column("\tab", 3, 8), 10)

    // A grapheme cluster is one column, however many runes it holds.
    testing.expect_value(t, column("éx", 4, 4), 2)

    // Never overshoot: a column inside a tab's span lands before the tab.
    testing.expect_value(t, offset_for_column("\tab", 0, 2, 4), 0)
    testing.expect_value(t, offset_for_column("\tab", 0, 4, 4), 1)
    testing.expect_value(t, offset_for_column("\tab", 0, 5, 4), 2)

    // Round trip: every reachable column maps back to the offset it came from.
    line := "\ta\tbc\td"
    for p := 0; p <= len(line); p += 1 {
        if p < len(line) && line[p] & 0xC0 == 0x80 {
            continue
        }
        testing.expect_value(t, offset_for_column(line, 0, column(line, p, 4), 4), p)
    }
}

@(test)
test_vertical_movement_across_tabs :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Line 2's caret sits at display column 8; going down onto a tab-indented
    // line and back up must restore it.
    set_text(&state, "\t\tdeep\n12345678end")
    set_single_cursor(&state, 15) // line 2 starts at 7, so this is after "12345678"
    testing.expect_value(t, primary_cursor(&state).preferred_column, 8)

    move_vertical(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 2) // two tabs reach column 8

    move_vertical(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 15)
}

@(test)
test_join_lines :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // No selection: joins the current line with the one below, dropping the
    // next line's indentation down to a single space.
    insert_text(&state, "foo\n    bar\nbaz")
    set_single_cursor(&state, 1) // on the first line
    join_lines(&state)
    testing.expect_value(t, text(&state), "foo bar\nbaz")
    testing.expect_value(t, primary_cursor(&state).caret, 3) // at the join

    undo(&state)
    testing.expect_value(t, text(&state), "foo\n    bar\nbaz")

    // Selection spanning all three lines joins them into one.
    select_range(&state, 0, 13)
    join_lines(&state)
    testing.expect_value(t, text(&state), "foo bar baz")
}

@(test)
test_join_lines_selection_ends_at_line_start :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Selection ends exactly on a line-start boundary (two full lines picked
    // with select_line): only those two lines join, not the one after.
    insert_text(&state, "aaa\nbbb\nccc\nddd")
    set_single_cursor(&state, 5) // on "bbb"
    select_line(&state)
    select_line(&state)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 4)
    testing.expect_value(t, hi, 12)

    join_lines(&state)
    testing.expect_value(t, text(&state), "aaa\nbbb ccc\nddd")
}

@(test)
test_quote_delimiters :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // "select between" works inside a quoted string, excluding the quotes.
    insert_text(&state, "x = \"hello\" + y")
    set_single_cursor(&state, 7) // inside "hello"
    select_between_brackets(&state)
    cursor := primary_cursor(&state)
    lo, hi := selection_range(cursor)
    testing.expect_value(t, lo, 5) // just after the opening quote
    testing.expect_value(t, hi, 10) // just before the closing quote

    // Jumping from just after the opening quote lands on the closing quote.
    set_single_cursor(&state, 5)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 10)
}

// Typing a quote over the closing one only moves the caret: no undo step, and
// the redo step stays.
@(test)
test_quote_step_over_is_no_edit :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_quote(&state, '"')
    testing.expect_value(t, text(&state), "\"\"")
    insert_text(&state, "x")
    undo(&state)
    depth    := undo_depth(&state)
    revision := state.revision

    insert_quote(&state, '"')
    testing.expect_value(t, text(&state), "\"\"")
    testing.expect_value(t, primary_cursor(&state).caret, 2)
    testing.expect_value(t, undo_depth(&state), depth)
    testing.expect(t, can_redo(&state))
    testing.expect_value(t, state.revision, revision)
}

@(test)
test_relative_line_jump :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "l0\nl1\nl2\nl3\nl4")
    set_single_cursor(&state, 0)

    move_vertical(&state, 3, false) // alt+3
    testing.expect_value(t, line_index(text(&state), primary_cursor(&state).caret), 3)

    move_vertical(&state, -2, false) // alt+shift+2
    testing.expect_value(t, line_index(text(&state), primary_cursor(&state).caret), 1)
}

// The line table must answer exactly what the scanning procs answer, at every
// offset, and must follow an edit and a set_text.
@(test)
test_line_table_matches_scan :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "l0\nl1\n\nl3\n")
    txt := text(&state)
    testing.expect_value(t, state_line_count(&state), line_count(txt))
    for pos in 0 ..= len(txt) {
        testing.expect_value(t, state_line_index(&state, pos), line_index(txt, pos))
    }
    for line in -1 ..= state_line_count(&state) + 1 {
        testing.expect_value(t, state_line_start(&state, line), line_start_of_index(txt, line))
    }

    // An edit moves every following line start, so the table must be rebuilt.
    set_single_cursor(&state, 0)
    insert_text(&state, "x\n")
    txt = text(&state)
    testing.expect_value(t, state_line_count(&state), line_count(txt))
    testing.expect_value(t, state_line_start(&state, 1), line_start_of_index(txt, 1))

    // set_text replaces the whole buffer, so the table must be rebuilt.
    set_text(&state, "a\nb")
    testing.expect_value(t, state_line_count(&state), 2)
    testing.expect_value(t, state_line_start(&state, 1), 2)
}

// set_text is a content change: the revision must move, and never back, or a
// reload of an unedited buffer reads as no change.
@(test)
test_set_text_bumps_revision :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "one")
    first := state.revision
    testing.expect(t, first != 0, "set_text must change the revision of a new buffer")

    set_text(&state, "two")
    testing.expect(t, state.revision > first, "a second set_text must raise the revision")

    insert_text(&state, "x")
    edited := state.revision
    set_text(&state, "three")
    testing.expect(t, state.revision > edited, "set_text must not lower the revision")
}

// Types `s` one character at a time, the way the editor feeds keystrokes in.
@(private = "file")
type_runes :: proc(state: ^State, s: string) {
    for r in s {
        buffer, width := utf8.encode_rune(r)
        insert_text(state, string(buffer[:width]))
    }
}

@(test)
test_typing_coalesces_into_one_entry :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    type_runes(&state, "hello")
    testing.expect_value(t, text(&state), "hello")
    testing.expect_value(t, undo_depth(&state), 1)

    undo(&state)
    testing.expect_value(t, text(&state), "")

    redo(&state)
    testing.expect_value(t, text(&state), "hello")
    testing.expect_value(t, primary_cursor(&state).caret, 5)
}

// A run breaks where the character class changes, so a word, the space after
// it and a following word each undo separately.
@(test)
test_typing_run_breaks_on_class_change :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    type_runes(&state, "two words")
    testing.expect_value(t, undo_depth(&state), 3)

    undo(&state)
    testing.expect_value(t, text(&state), "two ")
    undo(&state)
    testing.expect_value(t, text(&state), "two")
    undo(&state)
    testing.expect_value(t, text(&state), "")
}

// A paste is one keystroke's worth of nothing: it must not join a typing run,
// and typing after it must not fold into the paste.
@(test)
test_paste_is_its_own_entry :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    type_runes(&state, "ab")
    insert_text(&state, "cd")
    type_runes(&state, "ef")
    testing.expect_value(t, text(&state), "abcdef")
    testing.expect_value(t, undo_depth(&state), 3)

    undo(&state)
    testing.expect_value(t, text(&state), "abcd")
    undo(&state)
    testing.expect_value(t, text(&state), "ab")
}

// Replacing a selection is a step of its own, and the typing after it starts a
// fresh run rather than extending the replacement.
@(test)
test_selection_replace_is_not_coalesced :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "keep drop")
    select_range(&state, 5, 9)
    type_runes(&state, "xy")

    testing.expect_value(t, text(&state), "keep xy")
    undo(&state)
    testing.expect_value(t, text(&state), "keep x")
    undo(&state)
    testing.expect_value(t, text(&state), "keep drop")
}

@(test)
test_backspace_run_coalesces :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "hello")
    for i := 0; i < 5; i += 1 {
        delete_backward(&state)
    }
    testing.expect_value(t, text(&state), "")

    undo(&state)
    testing.expect_value(t, text(&state), "hello")
    testing.expect_value(t, primary_cursor(&state).caret, 5)

    redo(&state)
    testing.expect_value(t, text(&state), "")
}

@(test)
test_delete_forward_run_coalesces :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "hello")
    set_single_cursor(&state, 0)
    for i := 0; i < 5; i += 1 {
        delete_forward(&state)
    }
    testing.expect_value(t, text(&state), "")

    undo(&state)
    testing.expect_value(t, text(&state), "hello")

    redo(&state)
    testing.expect_value(t, text(&state), "")
}

// Typing after an undo must start a new entry rather than being absorbed by the
// older one it happens to sit next to.
@(test)
test_typing_after_undo_starts_new_entry :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    type_runes(&state, "ab")
    insert_text(&state, "!") // breaks the run: punctuation
    undo(&state)
    testing.expect_value(t, text(&state), "ab")

    type_runes(&state, "c")
    testing.expect_value(t, text(&state), "abc")

    undo(&state)
    testing.expect_value(t, text(&state), "ab")
    undo(&state)
    testing.expect_value(t, text(&state), "")
}

@(test)
test_multi_cursor_typing_coalesces :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "aa\nbb\ncc")
    set_single_cursor(&state, 0)
    add_cursor_vertical(&state, 1)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 3)

    type_runes(&state, "xy")
    testing.expect_value(t, text(&state), "xyaa\nxybb\nxycc")

    undo(&state)
    testing.expect_value(t, text(&state), "aa\nbb\ncc")

    redo(&state)
    testing.expect_value(t, text(&state), "xyaa\nxybb\nxycc")
}

@(test)
test_multi_cursor_backspace_coalesces :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    insert_text(&state, "xyaa\nxybb")
    set_single_cursor(&state, 2)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 2)

    delete_backward(&state)
    delete_backward(&state)
    testing.expect_value(t, text(&state), "aa\nbb")

    undo(&state)
    testing.expect_value(t, text(&state), "xyaa\nxybb")

    redo(&state)
    testing.expect_value(t, text(&state), "aa\nbb")
}

// The history is capped, so the oldest entries fall off instead of the stack
// growing for the whole session.
@(test)
test_undo_history_is_capped :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    // Two runes per insert, so none of these coalesce.
    for i := 0; i < MAX_UNDO_ENTRIES + 50; i += 1 {
        insert_text(&state, "ab")
    }
    testing.expect_value(t, undo_depth(&state), MAX_UNDO_ENTRIES)

    for i := 0; i < MAX_UNDO_ENTRIES + 50; i += 1 {
        undo(&state)
    }
    testing.expect_value(t, undo_depth(&state), 0)
    testing.expect_value(t, state.history.count, MAX_UNDO_ENTRIES)
    // The 50 dropped entries can no longer be undone.
    testing.expect_value(t, length(&state), 100)
}

// text() is a borrow of the piece table's snapshot: every edit path must be
// visible through it, and a multi-cursor edit must still read the pre-edit text
// it takes its undo ops from.
@(test)
test_text_view_follows_edits :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "one\ntwo\nthree")
    testing.expect_value(t, text(&state), "one\ntwo\nthree")

    set_single_cursor(&state, 3)
    add_cursor_vertical(&state, 1)
    insert_text(&state, "!")
    testing.expect_value(t, text(&state), "one!\ntwo!\nthree")

    delete_backward(&state)
    testing.expect_value(t, text(&state), "one\ntwo\nthree")

    undo(&state)
    testing.expect_value(t, text(&state), "one!\ntwo!\nthree")
}

// Every multi-cursor edit walks the cursors low to high with one running
// offset, so overlapping ranges must be gone before the edit starts.
@(test)
test_overlapping_selections_merge :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "abcdefghij")
    set_cursors(&state, []Cursor{{anchor = 0, caret = 6}, {anchor = 4, caret = 10}})

    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, state.cursors[0].anchor, 0)
    testing.expect_value(t, state.cursors[0].caret, 10)

    insert_text(&state, "X")
    testing.expect_value(t, text(&state), "X")
}

// The merged cursor faces the way the second one faced.
@(test)
test_overlapping_selections_keep_direction :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "abcdefghij")
    set_cursors(&state, []Cursor{{anchor = 6, caret = 0}, {anchor = 10, caret = 4}})

    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, state.cursors[0].anchor, 10)
    testing.expect_value(t, state.cursors[0].caret, 0)
}

// A bare caret on the edge of a selection is one position, so it merges; two
// selections that only meet there are separate matches and stay apart.
@(test)
test_caret_merges_but_adjacent_selections_do_not :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "abcd")
    set_cursors(&state, []Cursor{{anchor = 0, caret = 2}, {anchor = 2, caret = 2}})
    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, state.cursors[0].anchor, 0)
    testing.expect_value(t, state.cursors[0].caret, 2)

    set_text(&state, "abab")
    set_cursors(&state, []Cursor{{anchor = 0, caret = 2}, {anchor = 2, caret = 4}})
    testing.expect_value(t, len(state.cursors), 2)

    insert_text(&state, "X")
    testing.expect_value(t, text(&state), "XX")
}

// Selections that grow into each other (Shift+Down on stacked cursors) merge
// instead of double-applying the offset math.
@(test)
test_extending_selections_merge :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "aa\nbb\ncc\ndd")
    set_single_cursor(&state, 0)
    add_cursor_vertical(&state, 1)
    testing.expect_value(t, len(state.cursors), 2)

    move_vertical(&state, 1, true)
    move_vertical(&state, 1, true)
    testing.expect_value(t, len(state.cursors), 1)
    testing.expect_value(t, state.cursors[0].anchor, 0)
    testing.expect_value(t, state.cursors[0].caret, 9)

    insert_text(&state, "X")
    testing.expect_value(t, text(&state), "Xdd")
}

// A clone outlives the buffer it came from; the borrow does not.
@(test)
test_text_clone_survives_set_text :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)

    set_text(&state, "before")
    before := text_clone(&state, context.temp_allocator)
    set_text(&state, "after")

    testing.expect_value(t, before, "before")
    testing.expect_value(t, text(&state), "after")
}

@(test)
test_bracket_match_skips_strings_and_comments :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)
    set_lexical(&state, {line_comment = "//", block_open = "/*", block_close = "*/"})

    src := "f(\")\", ')', /* ) */ x) // )"
    set_text(&state, src)
    set_single_cursor(&state, 1)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 21)

    // An escaped quote does not end the string.
    set_text(&state, "g(\"a\\\")\" + b)")
    set_single_cursor(&state, 1)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 12)

    // A bracket inside a string matches inside the string.
    set_text(&state, "s := \"(a)\" )")
    set_single_cursor(&state, 6)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 8)

    // A quote goes to the other end of its string.
    set_text(&state, "x = \"a \\\" b\" y")
    set_single_cursor(&state, 4)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 11)
}

@(test)
test_undo_comes_back_to_saved_content :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)
    set_text(&state, "abc")

    saved := checkpoint(&state)
    set_single_cursor(&state, 3)
    type_runes(&state, "de")
    testing.expect(t, content_id(&state) != saved, "an edit changes the content")
    undo(&state)
    testing.expect_value(t, content_id(&state), saved)
    redo(&state)
    testing.expect(t, content_id(&state) != saved, "a redo leaves the saved content")

    // A save in a typing run splits the run, so undo stops at the save.
    saved = checkpoint(&state)
    type_runes(&state, "f")
    undo(&state)
    testing.expect_value(t, text(&state), "abcde")
    testing.expect_value(t, content_id(&state), saved)
}

@(test)
test_replace_text_can_be_undone :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)
    set_text(&state, "one\ntwo\nthree")
    set_single_cursor(&state, 13)

    testing.expect(t, !replace_text(&state, "one\ntwo\nthree"), "the same text is no edit")
    testing.expect(t, replace_text(&state, "one\n2\nthree"), "a new text is an edit")
    testing.expect_value(t, text(&state), "one\n2\nthree")
    testing.expect_value(t, undo_depth(&state), 1)
    testing.expect_value(t, primary_cursor(&state).caret, 11)

    undo(&state)
    testing.expect_value(t, text(&state), "one\ntwo\nthree")
    testing.expect_value(t, primary_cursor(&state).caret, 13)
}

// A nested block comment ends at its own close, not the first close inside it.
@(test)
test_bracket_match_skips_nested_block_comments :: proc(t: ^testing.T) {
    state: State
    init(&state)
    defer destroy(&state)
    src := "f( /* a /* b */ ) */ x)"
    set_text(&state, src)

    set_lexical(&state, {line_comment = "//", block_open = "/*", block_close = "*/", nested_block = true})
    set_single_cursor(&state, 1)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 22)

    set_lexical(&state, {line_comment = "//", block_open = "/*", block_close = "*/"})
    set_single_cursor(&state, 1)
    move_to_matching_bracket(&state, false)
    testing.expect_value(t, primary_cursor(&state).caret, 16)
}

// A wide character takes two columns, as the editor draws it, and a column
// inside one lands before it.
@(test)
test_wide_display_columns :: proc(t: ^testing.T) {
    testing.expect_value(t, column("中文x", 6, 4), 4)
    testing.expect_value(t, offset_for_column("中文x", 0, 4, 4), 6)
    testing.expect_value(t, offset_for_column("中文x", 0, 3, 4), 3)
    testing.expect_value(t, char_column("中文x", 6, 4), 2)
    testing.expect_value(t, char_column("\t中", 4, 4), 5)

    state: State
    init(&state)
    defer destroy(&state)
    set_text(&state, "中文x\nabcdef")
    set_single_cursor(&state, 6)
    move_vertical(&state, 1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 8 + 4)
    move_vertical(&state, -1, false)
    testing.expect_value(t, primary_cursor(&state).caret, 6)
}

// A cluster longer than GRAPHEME_BACKSCAN moves one rune at a time in both directions, never by a partial rune.
@(test)
test_grapheme_overlong_cluster :: proc(t: ^testing.T) {
    b: [dynamic]u8
    defer delete(b)
    append(&b, "ab")
    for _ in 0 ..< 40 {
        append(&b, "\u0301") // combining acute, two bytes
    }
    append(&b, "c")
    txt := string(b[:])

    testing.expect_value(t, grapheme_next(txt, 0), 1)
    testing.expect_value(t, grapheme_next(txt, 1), 2) // one rune of the long cluster
    testing.expect_value(t, grapheme_prev(txt, len(txt)), len(txt) - 1)
    testing.expect_value(t, grapheme_prev(txt, len(txt) - 1), len(txt) - 3) // one mark back

    for pos := 0; pos < len(txt); {
        next := grapheme_next(txt, pos)
        testing.expectf(t, next > pos && (next == len(txt) || utf8.rune_start(txt[next])), "forward step %d -> %d", pos, next)
        pos = next
    }
    for pos := len(txt); pos > 0; {
        prev := grapheme_prev(txt, pos)
        testing.expectf(t, prev < pos && utf8.rune_start(txt[prev]), "backward step %d -> %d", pos, prev)
        pos = prev
    }
}
