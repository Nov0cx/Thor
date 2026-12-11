package syntax

import "core:strings"
import "core:testing"

@(private = "file")
scope_at :: proc(spans: []Span, src, needle: string, nth := 0) -> string {
    at   := -1
    from := 0
    for _ in 0 ..= nth {
        i := strings.index(src[from:], needle)
        if i < 0 {
            return "<missing>"
        }
        at = from + i
        from = at + 1
    }
    for s in spans {
        if s.start <= at && at < s.end {
            return s.capture
        }
    }
    return ""
}

// The Odin engine scopes tokens by their kind and identifiers by the node they sit in.
@(test)
test_odin_engine_scopes :: proc(t: ^testing.T) {
    h := highlighter_create()
    defer highlighter_destroy(&h)

    src   := `package p

import "core:fmt"
import str "core:strings"

// doc
@(private)
Point :: struct { x: int, y: f32 }
Kind :: enum { A, B }
C :: 3

add :: proc(a: int, b: $T) -> int {
	v := fmt.tprintf("%d\n", a)
	p: Point
	p.x = 1
	#partial switch k { case .A: }
	context.allocator = nil
	return add(a, 0) + len(v)
}
`
    spans := odin_highlight_range(&h, "a.odin", src, 0, len(src), context.temp_allocator)
    Case :: struct {
        needle: string,
        nth:    int,
        want:   string,
    }
    cases := []Case{
        {"package", 0, "keyword"},
        {"fmt", 1, "namespace"},
        {"str ", 0, "namespace"},
        {"// doc", 0, "comment"},
        {"private", 0, "attribute"},
        {"Point", 0, "type"},
        {"x:", 0, "property"},
        {"int,", 0, "type.builtin"},
        {"A,", 0, "constant"},
        {"C ::", 0, "constant"},
        {"add", 0, "function"},
        {"a:", 0, "parameter"},
        {"T)", 0, "type"},
        {"fmt.", 0, "namespace"},
        {"tprintf", 0, "function"},
        {"\\n", 0, "escape"},
        {"\"%d", 0, "string"},
        {"Point", 1, "type"},
        {".x", 0, "punctuation"},
        {"x = 1", 0, "property"},
        {"#partial", 0, "preproc"},
        {"switch", 0, "keyword"},
        {".A", 0, "punctuation"},
        {"A:", 0, "constant"},
        {"context", 0, "constant.builtin"},
        {"nil", 0, "constant.builtin"},
        {"add(", 0, "function"},
        {"0)", 0, "number"},
        {"len", 0, "function"},
        {"+", 0, "operator"},
    }
    for c in cases {
        got := scope_at(spans, src, c.needle, c.nth)
        testing.expectf(t, got == c.want, "%q #%d: scope %q, want %q", c.needle, c.nth, got, c.want)
    }
    for i in 1 ..< len(spans) {
        if spans[i].start < spans[i - 1].end {
            testing.expectf(t, false, "spans overlap at %d", spans[i].start)
            break
        }
    }
}

// A window gives only the spans inside it, and an edit gives what a fresh parse gives.
@(test)
test_odin_engine_window_and_edit :: proc(t: ^testing.T) {
    h := highlighter_create()
    defer highlighter_destroy(&h)

    src   := "package p\n\na :: proc() {\n\tx := 1\n}\n\nb :: proc() {\n\ty := 2\n}\n"
    lo    := strings.index(src, "b ::")
    spans := odin_highlight_range(&h, "a.odin", src, lo, len(src), context.temp_allocator)
    testing.expect(t, len(spans) > 0, "the window has spans")
    for s in spans {
        testing.expectf(t, s.end > lo, "span %d..%d before the window", s.start, s.end)
    }

    edited := "package p\n\na :: proc() {\n\tx := \"s\"\n}\n\nb :: proc() {\n\ty := 2\n}\n"
    after  := odin_highlight_range(&h, "a.odin", edited, 0, len(edited), context.temp_allocator)

    fresh := highlighter_create()
    defer highlighter_destroy(&fresh)
    want := odin_highlight_range(&fresh, "b.odin", edited, 0, len(edited), context.temp_allocator)
    testing.expect_value(t, len(after), len(want))
    for i in 0 ..< min(len(after), len(want)) {
        if after[i].start != want[i].start || after[i].end != want[i].end || after[i].capture != want[i].capture {
            testing.expectf(t, false, "span %d: %v, want %v", i, after[i], want[i])
            break
        }
    }
}

// Folds cover each node over more than one line, the widest per start line.
@(test)
test_odin_engine_folds :: proc(t: ^testing.T) {
    h := highlighter_create()
    defer highlighter_destroy(&h)

    src   := "package p\n\n/*\nnote\n*/\nmain :: proc() {\n\tif true {\n\t\tx := 1\n\t}\n}\n"
    folds := odin_fold_ranges(&h, "a.odin", src, context.temp_allocator)
    want  := []Fold_Range{{2, 4}, {5, 9}, {6, 8}}
    testing.expect_value(t, len(folds), len(want))
    for f, i in folds {
        if i < len(want) {
            testing.expect_value(t, f, want[i])
        }
    }
}
