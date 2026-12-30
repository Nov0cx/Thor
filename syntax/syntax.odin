// Syntax highlighting engines: the native grammar lexer and the Odin parser.
// Each yields spans tagged with a scope name and fold ranges. Mapping a scope
// to a color is the caller's job, so this package knows no theme.
package syntax

import "core:strings"

// A highlight span, tagged with its scope name ("keyword", "string").
Span :: struct {
    start:   int,
    end:     int,
    capture: string, // borrowed
}

// A foldable region, in 0-based logical line numbers. `start_line` stays visible;
// folding hides start_line+1 .. end_line.
Fold_Range :: struct {
    start_line: int,
    end_line:   int,
}

Highlighter :: struct {
    // Lexer grammars and their resident buffers.
    lex:  Lex_Engine,
    // Resident odinsyntax parses of the Odin engine.
    odin: Odin_Engine,
}

highlighter_create :: proc() -> Highlighter {
    h: Highlighter
    lex_engine_init(&h.lex)
    odin_engine_init(&h.odin)
    return h
}

highlighter_destroy :: proc(h: ^Highlighter) {
    lex_engine_destroy(&h.lex)
    odin_engine_destroy(&h.odin)
}

// Leading component of a capture name ("type.builtin" -> "type").
capture_head :: proc(name: string) -> string {
    if dot := strings.index_byte(name, '.'); dot >= 0 {
        return name[:dot]
    }
    return name
}
