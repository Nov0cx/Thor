package lsp

import "core:testing"

@(test)
test_source_edit_spans :: proc(t: ^testing.T) {
    expect_edit :: proc(t: ^testing.T, label, old, new: string, start, old_end, new_end: int) {
        s, oe, ne := source_edit(old, new)
        testing.expectf(t, s == start && oe == old_end && ne == new_end, "%s: got %d..%d -> %d, want %d..%d -> %d", label, s, oe, ne, start, old_end, new_end)
    }
    expect_edit(t, "insert", "abcdef", "abcXYZdef", 3, 3, 6)
    expect_edit(t, "delete", "abcXYZdef", "abcdef", 3, 6, 3)
    expect_edit(t, "replace", "abcXYZdef", "abcQdef", 3, 6, 4)
    expect_edit(t, "append", "abc", "abcdef", 3, 3, 6)
    expect_edit(t, "prepend", "def", "abcdef", 0, 0, 3)
    expect_edit(t, "swap", "abc", "xyz", 0, 3, 3)
    // An edit of one byte of a multi-byte rune widens to the whole rune.
    expect_edit(t, "utf8", "aéb", "aèb", 1, 3, 3)
}
