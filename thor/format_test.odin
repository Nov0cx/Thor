package thor

import "core:testing"

// A selection widens to whole lines, and one that ends at a line start leaves that line out.
@(test)
test_format_line_range :: proc(t: ^testing.T) {
    source := "one\ntwo\nthree\n"
    lo, hi := thor_format_line_range(source, 1, 5)
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 7)

    lo, hi = thor_format_line_range(source, 0, 8) // "one\ntwo\n", ends at the start of "three"
    testing.expect_value(t, lo, 0)
    testing.expect_value(t, hi, 7)

    lo, hi = thor_format_line_range(source, 4, 4)
    testing.expect_value(t, lo, 4)
    testing.expect_value(t, hi, 7)
}
