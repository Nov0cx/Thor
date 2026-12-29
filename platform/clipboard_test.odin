package platform

import "core:testing"

@(test)
test_clipboard_text_keeps_what_follows_a_nul :: proc(t: ^testing.T) {
    for c in ([][2]string{{"", ""}, {"plain", "plain"}, {"a\x00b", "ab"}, {"\x00\x00", ""}, {"end\x00", "end"}}) {
        got, err := clipboard_cstring(c[0])
        testing.expect_value(t, err, nil)
        testing.expect_value(t, string(got), c[1])
    }
}
