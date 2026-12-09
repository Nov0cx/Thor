package lsp

// The one byte span that turns `old` into `new`, from the common prefix and suffix.
// Several changes collapse into one span. Both ends are on UTF-8 rune boundaries.
@(private)
source_edit :: proc(old, new: string) -> (start, old_end, new_end: int) {
    limit := min(len(old), len(new))
    for start < limit && old[start] == new[start] {
        start += 1
    }
    for start > 0 && start < len(new) && is_utf8_tail(new[start]) {
        start -= 1
    }
    // The suffix stops at the prefix in both strings, so the span is never negative.
    suffix := 0
    for suffix < limit - start && old[len(old) - 1 - suffix] == new[len(new) - 1 - suffix] {
        suffix += 1
    }
    old_end, new_end = len(old) - suffix, len(new) - suffix
    for old_end < len(old) && is_utf8_tail(old[old_end]) {
        old_end += 1
        new_end += 1
    }
    return
}

@(private)
is_utf8_tail :: proc(b: byte) -> bool {
    return b & 0xC0 == 0x80
}
