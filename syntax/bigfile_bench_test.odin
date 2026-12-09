package syntax

import "core:log"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "./lexer"

// Set by `build.odin -- bench`; a plain test run skips the benchmark.
BENCH :: #config(THOR_BENCH, false)

BIG_FILE_LINES  :: 250_000
BIG_FILE_EDITS  :: 4
BIG_FILE_WINDOW :: 4096

@(private = "file")
big_file_text :: proc(lines: int, edit_at: int, edited: bool) -> string {
    b := strings.builder_make()
    for i in 0 ..< lines {
        strings.write_string(&b, "    value_")
        strings.write_int(&b, i)
        strings.write_string(&b, " :: proc(x: int) -> int { return x + ")
        strings.write_int(&b, i)
        strings.write_string(&b, " }\n")
        if edited && i == edit_at {
            strings.write_string(&b, "    extra :: 1\n")
        }
    }
    return strings.to_string(b)
}

// The first parse and the window highlight after a one-line edit in a 50 MB
// Odin buffer: the diff, the clone and the re-parse the main thread pays.
@(test)
test_bench_big_file_highlight :: proc(t: ^testing.T) {
    when !BENCH {
        return
    }
    base := big_file_text(BIG_FILE_LINES, 0, false)
    defer delete(base)
    edited := big_file_text(BIG_FILE_LINES, BIG_FILE_LINES / 2, true)
    defer delete(edited)
    h := highlighter_create()
    defer highlighter_destroy(&h)

    start := time.tick_now()
    _ = highlight_range(&h, "big.odin", base, "odin", 0, BIG_FILE_WINDOW, context.temp_allocator)
    log.infof("bench big file: %d MB, first highlight %.1f ms", len(base) >> 20, time.duration_milliseconds(time.tick_since(start)))

    samples: [BIG_FILE_EDITS]time.Duration
    for i in 0 ..< BIG_FILE_EDITS {
        source := i % 2 == 0 ? edited : base
        tick   := time.tick_now()
        _ = highlight_range(&h, "big.odin", source, "odin", 0, BIG_FILE_WINDOW, context.temp_allocator)
        samples[i] = time.tick_since(tick)
    }
    slice.sort(samples[:])
    log.infof(
        "bench big file: highlight after edit median %.1f ms, worst %.1f ms",
        time.duration_milliseconds(samples[len(samples) / 2]),
        time.duration_milliseconds(samples[len(samples) - 1]),
    )

    // What a large buffer pays instead: its window parsed alone and uncached.
    fragment := base[len(base) / 2:][:32 << 10]
    start = time.tick_now()
    _ = highlight_range(&h, "", fragment, "odin", 0, max(int), context.temp_allocator)
    log.infof("bench big file: 32 KB window parsed alone %.1f ms", time.duration_milliseconds(time.tick_since(start)))
}

// The Odin engine on the same buffer: the first highlight and the window after a one-line edit.
@(test)
test_bench_odin_engine :: proc(t: ^testing.T) {
    when !BENCH {
        return
    }
    base := big_file_text(BIG_FILE_LINES, 0, false)
    defer delete(base)
    edited := big_file_text(BIG_FILE_LINES, BIG_FILE_LINES / 2, true)
    defer delete(edited)
    h := highlighter_create()
    defer highlighter_destroy(&h)

    start := time.tick_now()
    _ = odin_highlight_range(&h, "big.odin", base, 0, BIG_FILE_WINDOW, context.temp_allocator)
    log.infof("bench odin engine: first highlight %.1f ms", time.duration_milliseconds(time.tick_since(start)))

    samples: [BIG_FILE_EDITS]time.Duration
    for i in 0 ..< BIG_FILE_EDITS {
        source := i % 2 == 0 ? edited : base
        tick   := time.tick_now()
        _ = odin_highlight_range(&h, "big.odin", source, 0, BIG_FILE_WINDOW, context.temp_allocator)
        samples[i] = time.tick_since(tick)
    }
    slice.sort(samples[:])
    log.infof(
        "bench odin engine: highlight after edit median %.1f ms, worst %.1f ms",
        time.duration_milliseconds(samples[len(samples) / 2]),
        time.duration_milliseconds(samples[len(samples) - 1]),
    )
    fragment := base[len(base) / 2:][:32 << 10]
    start = time.tick_now()
    _ = odin_highlight_range(&h, "", fragment, 0, len(fragment), context.temp_allocator)
    log.infof("bench odin engine: 32 KB window parsed alone %.1f ms", time.duration_milliseconds(time.tick_since(start)))
}

@(private = "file")
bench_c_text :: proc(lines: int) -> string {
    b := strings.builder_make()
    for i in 0 ..< lines {
        strings.write_string(&b, "int value_")
        strings.write_int(&b, i)
        strings.write_string(&b, "(int x) { return x + ")
        strings.write_int(&b, i)
        strings.write_string(&b, "; } // \"note\"\n")
    }
    return strings.to_string(b)
}

@(private = "file")
bench_c_def :: proc() -> lexer.Grammar_Def {
    kw := make([]lexer.Keyword_Def, 2, context.temp_allocator)
    kw[0] = {scope = .Keyword, words = slice.clone([]string{"if", "else", "return", "struct", "for", "while"}, context.temp_allocator)}
    kw[1] = {scope = .Type, words = slice.clone([]string{"int", "char", "void"}, context.temp_allocator)}
    nums, _ := lexer.number_preset("c")
    return lexer.Grammar_Def{
        name = "cbench",
        main = {
            keywords = kw,
            numbers = nums,
            strings = slice.clone([]lexer.String_Def{{open = "\"", escape = "\\"}}, context.temp_allocator),
            comments = {line = slice.clone([]string{"//"}, context.temp_allocator), block = {"/*", "*/"}},
            operators = slice.clone([]string{"==", "=", "+", "-", ";", ","}, context.temp_allocator),
            brackets = slice.clone([][2]string{{"{", "}"}, {"(", ")"}}, context.temp_allocator),
            calls = "(",
        },
    }
}

// The lexer engine on a C-like buffer of the same size: a whole lex, the first window, and a `/*`
// typed at the top, which changes the state of every line after it.
@(test)
test_bench_lexer_engine :: proc(t: ^testing.T) {
    when !BENCH {
        return
    }
    base := bench_c_text(BIG_FILE_LINES)
    defer delete(base)
    g, err := lexer.compile(bench_c_def())
    if e, failed := err.?; failed {
        testing.expectf(t, false, "compile: %s", e.message)
        lexer.compile_error_destroy(e)
        return
    }

    doc: lexer.Doc
    lexer.doc_init(&doc, g, base)
    start := time.tick_now()
    lexer.doc_lex_until(&doc, base, max(int))
    log.infof("bench lexer engine: %d MB, whole lex %.1f ms, %d tokens", len(base) >> 20, time.duration_milliseconds(time.tick_since(start)), len(doc.tokens))

    commented := strings.concatenate({"/*", base})
    defer delete(commented)
    start = time.tick_now()
    lexer.doc_edit(&doc, commented, 0, 0, 2, max(int))
    log.infof("bench lexer engine: `/*` at the top, relex to the end %.1f ms", time.duration_milliseconds(time.tick_since(start)))
    start = time.tick_now()
    lexer.doc_edit(&doc, base, 0, 2, 0, max(int))
    log.infof("bench lexer engine: `/*` removed, relex to the end %.1f ms", time.duration_milliseconds(time.tick_since(start)))
    lexer.doc_destroy(&doc)

    h := highlighter_create()
    defer highlighter_destroy(&h)
    register_lexer(&h, "cbench", g)
    start = time.tick_now()
    _ = lexer_highlight_range(&h, "big.c", base, "cbench", 0, BIG_FILE_WINDOW, context.temp_allocator)
    log.infof("bench lexer engine: first window %.2f ms", time.duration_milliseconds(time.tick_since(start)))
    samples: [BIG_FILE_EDITS]time.Duration
    for i in 0 ..< BIG_FILE_EDITS {
        source := i % 2 == 0 ? commented : base
        tick   := time.tick_now()
        _ = lexer_highlight_range(&h, "big.c", source, "cbench", 0, BIG_FILE_WINDOW, context.temp_allocator)
        samples[i] = time.tick_since(tick)
    }
    slice.sort(samples[:])
    log.infof(
        "bench lexer engine: window after a `/*` toggle median %.2f ms, worst %.2f ms",
        time.duration_milliseconds(samples[len(samples) / 2]),
        time.duration_milliseconds(samples[len(samples) - 1]),
    )
}
