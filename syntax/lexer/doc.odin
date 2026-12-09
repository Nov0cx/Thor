package lexer

import "core:slice"

// The lexed state of one buffer: a checkpoint per lexed line start and the
// tokens of each line, with starts relative to the line.
Doc :: struct {
    grammar:     ^Grammar,            // borrowed
    line_starts: [dynamic]int,        // every line of the source
    states:      [dynamic]Line_State, // checkpoint at the start of lines 0 ..= valid
    line_tok:    [dynamic]u32,        // first token of lines 0 ..= valid
    tokens:      [dynamic]Token,
    generation:  u64, // bumped by each edit
    hook:        Hook_Proc,
    hook_data:   rawptr,
}

doc_init :: proc(doc: ^Doc, g: ^Grammar, src: string) {
    doc.grammar = g
    doc.line_starts = make([dynamic]int)
    doc.states = make([dynamic]Line_State)
    doc.line_tok = make([dynamic]u32)
    doc.tokens = make([dynamic]Token)
    doc_reset(doc, src)
}

doc_destroy :: proc(doc: ^Doc) {
    delete(doc.line_starts)
    delete(doc.states)
    delete(doc.line_tok)
    delete(doc.tokens)
    doc^ = {}
}

// Forgets every lexed line and indexes the lines of `src`.
doc_reset :: proc(doc: ^Doc, src: string) {
    clear(&doc.line_starts)
    append(&doc.line_starts, 0)
    for i in 0 ..< len(src) {
        if src[i] == '\n' {
            append(&doc.line_starts, i + 1)
        }
    }
    clear(&doc.states)
    clear(&doc.line_tok)
    clear(&doc.tokens)
    append(&doc.states, Line_State{})
    append(&doc.line_tok, 0)
    doc.generation += 1
}

// The number of lines lexed from the start.
doc_valid :: #force_inline proc(doc: ^Doc) -> int {
    return len(doc.line_tok) - 1
}

doc_line_count :: #force_inline proc(doc: ^Doc) -> int {
    return len(doc.line_starts)
}

// The line [start, end) of line `i`, newline excluded.
doc_line_span :: proc(doc: ^Doc, src: string, i: int) -> (start, end: int) {
    start = doc.line_starts[i]
    end = i + 1 < len(doc.line_starts) ? doc.line_starts[i + 1] - 1 : len(src)
    return
}

// The line that holds byte `offset`.
doc_line_of :: proc(doc: ^Doc, offset: int) -> int {
    i, found := slice.binary_search(doc.line_starts[:], offset)
    if found {
        return i
    }
    return max(i - 1, 0)
}

@(private)
lex_one :: proc(doc: ^Doc, src: string, i: int, state: Line_State, out: ^[dynamic]Token) -> Line_State {
    ls, le := doc_line_span(doc, src, i)
    base   := len(out)
    lx     := Lex{src = src, tokens = out, hook = doc.hook, hook_data = doc.hook_data}
    next   := lex_line(doc.grammar, &lx, ls, le, state)
    for &t in out[base:] {
        t.start -= u32(ls)
    }
    return next
}

// Lexes forward until line `line` is lexed or `max_bytes` more bytes were
// lexed. True when line `line` is lexed.
doc_lex_until :: proc(doc: ^Doc, src: string, line: int, max_bytes := max(int)) -> bool {
    target := min(line, len(doc.line_starts) - 1)
    spent  := 0
    for doc_valid(doc) <= target {
        i      := doc_valid(doc)
        ls, le := doc_line_span(doc, src, i)
        if spent > 0 && spent + (le - ls) > max_bytes {
            return false
        }
        next := lex_one(doc, src, i, doc.states[i], &doc.tokens)
        append(&doc.states, next)
        append(&doc.line_tok, u32(len(doc.tokens)))
        spent += le - ls + 1
    }
    return true
}

// True when every line is lexed.
doc_done :: proc(doc: ^Doc) -> bool {
    return doc_valid(doc) >= len(doc.line_starts)
}

// Applies an edit: bytes [start, old_end) of the old source became [start,
// new_end) of `src`. Re-lexes from the edited line until a line start state
// equals the stored one, or past line `relex_to`, where the lexed prefix ends.
doc_edit :: proc(doc: ^Doc, src: string, start, old_end, new_end: int, relex_to := 0) {
    doc.generation += 1
    delta := new_end - old_end
    L     := doc_line_of(doc, start)
    E     := doc_line_of(doc, old_end)

    mid := make([dynamic]int, context.temp_allocator)
    for i in doc.line_starts[L] ..< min(new_end, len(src)) {
        if src[i] == '\n' {
            append(&mid, i + 1)
        }
    }
    E_new     := L + len(mid)
    old_lines := len(doc.line_starts)
    {
        tail := doc.line_starts[E + 1:]
        for &s in tail {
            s += delta
        }
        remove_range(&doc.line_starts, L + 1, E + 1)
        inject_at(&doc.line_starts, L + 1, ..mid[:])
    }
    _ = old_lines

    old_valid := doc_valid(doc)
    if L >= old_valid {
        return
    }

    scratch   := make([dynamic]Token, context.temp_allocator)
    starts    := make([dynamic]u32, context.temp_allocator)        // token count before each new line after L
    states    := make([dynamic]Line_State, context.temp_allocator) // start state of new lines L+1 ..
    state     := doc.states[L]
    lines     := len(doc.line_starts)
    shift     := E_new - E
    j         := L
    converged := -1
    for j < lines {
        if j > E_new {
            oj := j - shift
            if oj > old_valid {
                break
            }
            if oj < len(doc.states) && state == doc.states[oj] {
                converged = oj
                break
            }
            if j > max(E_new, relex_to) {
                break
            }
        }
        state = lex_one(doc, src, j, state, &scratch)
        j += 1
        append(&starts, u32(len(scratch)))
        append(&states, state)
    }

    first_tok := doc.line_tok[L]
    if converged >= 0 {
        end_tok   := doc.line_tok[converged]
        old_count := int(end_tok - first_tok)
        tok_delta := len(scratch) - old_count
        remove_range(&doc.tokens, int(first_tok), int(end_tok))
        inject_at(&doc.tokens, int(first_tok), ..scratch[:])
        // Lines L+1 .. converged of the old index become L+1 .. j of the new one.
        for &t in doc.line_tok[converged + 1:] {
            t = u32(int(t) + tok_delta)
        }
        remove_range(&doc.line_tok, L + 1, converged + 1)
        new_tok := make([dynamic]u32, 0, len(starts), context.temp_allocator)
        for s in starts {
            append(&new_tok, first_tok + s)
        }
        inject_at(&doc.line_tok, L + 1, ..new_tok[:])
        remove_range(&doc.states, L + 1, converged + 1)
        inject_at(&doc.states, L + 1, ..states[:])
        return
    }
    // No convergence: the lexed prefix ends at line j.
    resize(&doc.tokens, int(first_tok))
    append(&doc.tokens, ..scratch[:])
    resize(&doc.line_tok, L + 1)
    resize(&doc.states, L + 1)
    for s in starts {
        append(&doc.line_tok, first_tok + s)
    }
    append(&doc.states, ..states[:])
}

// Appends lines lexed elsewhere from line `from` on: their start states after
// line `from`, and their tokens with each line's first token index.
doc_append :: proc(doc: ^Doc, from: int, states: []Line_State, line_tok: []u32, tokens: []Token) {
    if from != doc_valid(doc) {
        return
    }
    base := u32(len(doc.tokens))
    append(&doc.tokens, ..tokens)
    for t in line_tok {
        append(&doc.line_tok, base + t)
    }
    append(&doc.states, ..states)
}

// A token with its absolute start.
Doc_Token :: struct {
    start: int,
    end:   int,
    scope: Scope,
    flags: Token_Flags,
    line:  int,
}

// The tokens of lexed lines that intersect [lo, hi), in order.
doc_tokens :: proc(doc: ^Doc, lo, hi: int, allocator := context.allocator) -> []Doc_Token {
    out := make([dynamic]Doc_Token, allocator)
    if doc_valid(doc) == 0 || hi <= lo {
        return out[:]
    }
    first := doc_line_of(doc, lo)
    last  := min(doc_line_of(doc, max(hi - 1, lo)), doc_valid(doc) - 1)
    for i in first ..= last {
        base := doc.line_starts[i]
        for t in doc.tokens[doc.line_tok[i]:doc.line_tok[i + 1]] {
            s := base + int(t.start)
            e := s + int(t.len)
            if e <= lo || s >= hi {
                continue
            }
            append(&out, Doc_Token{start = s, end = e, scope = t.scope, flags = t.flags, line = i})
        }
    }
    return out[:]
}
