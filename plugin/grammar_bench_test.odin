package plugin

import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Set by `build.odin -- bench`; a plain test run skips the benchmark.
@(private = "file")
BENCH :: #config(THOR_BENCH, false)

@(private = "file")
STRICT :: #config(THOR_BENCH_STRICT, false)

@(private = "file")
SEAM_BENCH_BYTES :: 600 << 10

// Budgets for 600 KB on a desktop machine.
@(private = "file")
BUDGET_SEAM_WHOLE_MS :: 30.0

@(private = "file")
BUDGET_SEAM_WINDOW_MS :: 2.0

@(private = "file")
SEAM_BENCH_RUNS :: 5

// One block of Seam source in the shape of a compiler module: declarations, casts, calls, type names in use. Each `<N>` takes the index of the block.
@(private = "file")
SEAM_BENCH_BLOCK :: `// Checks one expression of kind <N> (see Checker).
checkExpr<N> :: (c: *Checker, n: *Ast.Node, expected: *Types.Type) -> Operand, bool {
    if n == null || c.Yielded  return invalidOp(), false;
    cached, hasCached := HM.get(c.ArgCache, n);
    if hasCached  return cached, true;
    x := checkExprInner(c, n, expected);
    if n.Kind == {
        case .Paren;    return checkExpr(c, (cast(*Ast.Paren) n).Expr, expected), true;
        case .Call;     return checkCall(c, cast(*Ast.Call) n, expected), true;
        case .Cast;     return checkCast(c, cast(*Ast.Cast) n), true;
        case;
            checkError(c, n.Span, "unsupported expression '%' at %\n", n.Kind, <N>);
    }
    items: [..] Item;
    slots: [4]Slot;
    table: HashMap(Key, $V);
    for item, i: items { y := Box.{ v = 0x<N>, w = 1.5e3 }; z := Cell.[]; }
    s := #string END
    raw text <N>
    END;
    @note
    return .{ Mode = .Const, Type = Types.tUntypedInt, Value = Types.constInt(<N>) }, true;
}

`

@(private = "file")
seam_bench_text :: proc(size: int) -> string {
    b := strings.builder_make()
    for i := 0; strings.builder_len(b) < size; i += 1 {
        block, _ := strings.replace_all(SEAM_BENCH_BLOCK, "<N>", fmt.tprint(i), context.temp_allocator)
        strings.write_string(&b, block)
    }
    return strings.to_string(b)
}

// The Seam grammar on a compiler-like buffer: the first lex with a cold pattern automaton, a whole lex
// with a warm one, and the window after a one-line edit in the middle.
@(test)
test_bench_seam_grammar :: proc(t: ^testing.T) {
    when !BENCH {
        return
    }
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    if !testing.expect(t, supports(&m, ".sm"), "the seam plugin is loaded") {
        return
    }
    base := seam_bench_text(SEAM_BENCH_BYTES)
    defer delete(base)
    mb := f64(len(base)) / 1e6

    start := time.tick_now()
    spans := highlight(&m, "cold.sm", base, ".sm", context.temp_allocator)
    cold  := time.duration_milliseconds(time.tick_since(start))
    log.infof("bench seam grammar: %d KB, first lex %.1f ms (%.1f MB/s), %d spans", len(base) >> 10, cold, mb / (cold / 1000), len(spans))
    free_all(context.temp_allocator)

    samples: [SEAM_BENCH_RUNS]time.Duration
    for i in 0 ..< SEAM_BENCH_RUNS {
        path := fmt.tprintf("warm%d.sm", i)
        tick := time.tick_now()
        _ = highlight(&m, path, base, ".sm", context.temp_allocator)
        samples[i] = time.tick_since(tick)
        free_all(context.temp_allocator)
    }
    slice.sort(samples[:])
    median := time.duration_milliseconds(samples[len(samples) / 2])
    log.infof("bench seam grammar: whole lex, warm automaton, median %.1f ms (%.1f MB/s, budget %.1f)", median, mb / (median / 1000), BUDGET_SEAM_WHOLE_MS)
    over_budget(t, median <= BUDGET_SEAM_WHOLE_MS, "seam whole lex %.1f ms is over %.1f", median, BUDGET_SEAM_WHOLE_MS)

    mid    := strings.index_byte(base[len(base) / 2:], '\n') + len(base) / 2 + 1
    edited := strings.concatenate({base[:mid], "    extra := cast(*Node) p;\n", base[mid:]})
    defer delete(edited)
    for i in 0 ..< SEAM_BENCH_RUNS {
        source := i % 2 == 0 ? edited : base
        tick   := time.tick_now()
        _, _, _ = highlight_range(&m, "warm0.sm", source, ".sm", mid, mid + 4096, context.temp_allocator)
        samples[i] = time.tick_since(tick)
        free_all(context.temp_allocator)
    }
    slice.sort(samples[:])
    window := time.duration_milliseconds(samples[len(samples) / 2])
    log.infof(
        "bench seam grammar: window after a one-line edit median %.2f ms, worst %.2f ms (budget %.1f)",
        window,
        time.duration_milliseconds(samples[len(samples) - 1]),
        BUDGET_SEAM_WINDOW_MS,
    )
    over_budget(t, window <= BUDGET_SEAM_WINDOW_MS, "seam window after an edit %.2f ms is over %.1f", window, BUDGET_SEAM_WINDOW_MS)
}

// Fails the test in strict mode, else logs a warning, when `within` is false.
@(private = "file")
over_budget :: proc(t: ^testing.T, within: bool, format: string, args: ..any, loc := #caller_location) {
    if within {
        return
    }
    when STRICT {
        testing.expectf(t, false, format, ..args, loc = loc)
    } else {
        log.warnf(format, ..args, location = loc)
    }
}
