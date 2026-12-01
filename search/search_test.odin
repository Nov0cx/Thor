package search

import "core:testing"

@(test)
test_literal_finds_every_occurrence :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("abcabc", "bc", {}, &out))
    testing.expect_value(t, len(out), 2)
    testing.expect_value(t, out[0].start, 1)
    testing.expect_value(t, out[1].start, 4)
}

@(test)
test_case_sensitive_skips_the_other_case :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("Abc abc", "abc", {case_sensitive = true}, &out))
    testing.expect_value(t, len(out), 1)
    testing.expect_value(t, out[0].start, 4)
}

@(test)
test_whole_word_rejects_a_glued_match :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("cat category", "cat", {whole_word = true}, &out))
    testing.expect_value(t, len(out), 1)
    testing.expect_value(t, out[0].start, 0)
}

// A folded non-ASCII query cannot be measured as len(query) bytes.
@(test)
test_folded_match_keeps_its_own_width :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("straße", "STRASSE", {}, &out))
    testing.expect_value(t, len(out), 0)

    clear(&out)
    testing.expect(t, scan("STRAẞE", "straße", {}, &out))
    testing.expect_value(t, len(out), 1)
    testing.expect_value(t, out[0].end - out[0].start, len("STRAẞE"))
}

@(test)
test_regex_matches_spans_of_its_own_size :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("a1 bb22", "[0-9]+", {use_regex = true}, &out))
    testing.expect_value(t, len(out), 2)
    testing.expect_value(t, out[0].end - out[0].start, 1)
    testing.expect_value(t, out[1].end - out[1].start, 2)
}

@(test)
test_bad_pattern_reports_instead_of_matching :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, !scan("abc", "(", {use_regex = true}, &out))
    testing.expect_value(t, len(out), 0)
}

@(test)
test_empty_query_matches_nothing :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("abc", "", {}, &out))
    testing.expect_value(t, len(out), 0)
}

@(test)
test_zero_width_pattern_matches_each_line :: proc(t: ^testing.T) {
    out := make([dynamic]Match, context.temp_allocator)
    testing.expect(t, scan("ab\ncd\nef", "^", {use_regex = true}, &out))
    testing.expect_value(t, len(out), 3)
    testing.expect_value(t, out[1].start, 3)
    testing.expect_value(t, out[1].end, 3)

    clear(&out)
    testing.expect(t, scan("ab\ncd", "$", {use_regex = true}, &out))
    testing.expect_value(t, len(out), 2)
    testing.expect_value(t, out[0].start, 2)
    testing.expect_value(t, out[1].start, 5)

    // An empty match does not hide the matches after it.
    clear(&out)
    testing.expect(t, scan("baaa", "a*", {use_regex = true}, &out))
    testing.expect_value(t, len(out), 2)
    testing.expect_value(t, out[1].start, 1)
    testing.expect_value(t, out[1].end, 4)
}

@(test)
test_expand_capture_groups :: proc(t: ^testing.T) {
    out      := make([dynamic]Match, context.temp_allocator)
    captures := make([dynamic][2]int, context.temp_allocator)
    text     := "key = value"
    testing.expect(t, scan(text, "(\\w+) = (\\w+)", {use_regex = true}, &out, &captures))
    testing.expect_value(t, len(out), 1)
    testing.expect_value(t, expand(text, out[0], captures[:], "$2: $1"), "value: key")
    testing.expect_value(t, expand(text, out[0], captures[:], "[$0] $$ $& $9 \\n"), "[key = value] $ key = value  \n")
}

// A group that takes no part keeps the number of each later group.
@(test)
test_expand_skipped_group :: proc(t: ^testing.T) {
    out      := make([dynamic]Match, context.temp_allocator)
    captures := make([dynamic][2]int, context.temp_allocator)
    text     := "b ab"
    testing.expect(t, scan(text, "(a)?(b)", {use_regex = true}, &out, &captures))
    if !testing.expect_value(t, len(out), 2) {
        return
    }
    testing.expect_value(t, expand(text, out[0], captures[:], "<$2>"), "<b>")
    testing.expect_value(t, expand(text, out[0], captures[:], "<$1>"), "<>")
    testing.expect_value(t, expand(text, out[1], captures[:], "<$1$2>"), "<ab>")
}
