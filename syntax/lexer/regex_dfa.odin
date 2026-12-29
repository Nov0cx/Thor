package lexer

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import rx "core:text/regex/parser"
import "core:unicode/utf8"

@(private)
NFA_MAX :: 1 << 16
@(private)
REPEAT_MAX :: 256
// Cached DFA states of one automaton; past the cap the cache is cleared.
DFA_MAX_STATES :: 2048
// The most (node, position) cells a capture search marks; past it a match has no captures.
@(private)
CAPTURE_CELLS_MAX :: 1 << 24
// Private-use runes that stand for the capture bounds in a rewritten pattern: slot `i` is GROUP_MARK + i.
@(private)
GROUP_MARK :: rune(0xF0000)

@(private)
Nfa_Op :: enum u8 {
    Range,
    Split,
    Match,
    Save, // capture slot `lo`; only in a capture automaton
    Set,  // a byte in class_sets[rule], or with `lo` = 1 any non-ASCII character; only in a capture automaton
}

@(private)
End_Assert :: enum u8 {
    None,
    Line_End,
    Word_End,
}

@(private)
Start_Flag :: enum u8 {
    Line_Start,
    Word_Start,
}

@(private)
Nfa_Node :: struct {
    op:   Nfa_Op,
    lo:   u8,
    hi:   u8,
    end:  End_Assert,
    out:  i32,
    out2: i32,
    rule: i32,
}

@(private)
Dfa_State :: struct {
    nodes:       []i32, // owned
    accept:      i32,
    accept_eol:  i32,
    accept_word: i32,
}

// The patterns of one state merged into one automaton, built lazily.
Dfa :: struct {
    nodes:       [dynamic]Nfa_Node,
    starts:      [dynamic]i32,
    start_flags: [dynamic]bit_set[Start_Flag; u8],
    first:       [256]bool, // bytes that can begin a match
    mutex:       sync.Mutex,
    sets:        map[string]i32, // keys borrowed from the state node lists
    states:      [dynamic]Dfa_State,
    trans:       [dynamic]i32, // 256 per state; -1 unknown, -2 dead
    start_cache: [4]i32,
    generation:  u32,  // bumped when the cache is cleared
    saves:       bool, // a capture automaton: groups compile to Save nodes, classes to Set nodes
    class_sets:  [dynamic][4]u64,
    stamp:       [dynamic]u32, // per node: the closure that last reached it
    stamp_gen:   u32,
}

Pattern_Error :: struct {
    message: string, // owned
    offset:  int,
}

@(private)
dfa_init :: proc(d: ^Dfa) {
    d.nodes = make([dynamic]Nfa_Node)
    d.starts = make([dynamic]i32)
    d.start_flags = make([dynamic]bit_set[Start_Flag; u8])
    d.sets = make(map[string]i32)
    d.states = make([dynamic]Dfa_State)
    d.trans = make([dynamic]i32)
    d.start_cache = {-1, -1, -1, -1}
}

dfa_destroy :: proc(d: ^Dfa) {
    dfa_clear_cache(d)
    delete(d.nodes)
    delete(d.starts)
    delete(d.start_flags)
    delete(d.sets)
    delete(d.states)
    delete(d.trans)
    delete(d.stamp)
}

@(private)
dfa_clear_cache :: proc(d: ^Dfa) {
    clear(&d.sets)
    for s in d.states {
        delete(s.nodes)
    }
    clear(&d.states)
    clear(&d.trans)
    d.start_cache = {-1, -1, -1, -1}
    d.generation += 1
}

// A capture automaton for one pattern: its groups save their bounds.
@(private)
capture_nfa :: proc(pattern: string) -> (d: Dfa, start: i32, err: Maybe(Pattern_Error)) {
    arena: virtual.Arena
    if aerr := virtual.arena_init_growing(&arena); aerr != nil {
        return {}, -1, Pattern_Error{fmt.aprintf("out of memory: %v", aerr), 0}
    }
    defer virtual.arena_destroy(&arena)
    outer := context.allocator
    body: rx.Node
    {
        context.allocator = virtual.arena_allocator(&arena)
        text, offsets, groups := rewrite_groups(pattern, true, context.allocator)
        if groups > MAX_CAPTURES {
            context.allocator = outer
            return {}, -1, Pattern_Error{fmt.aprintf("pattern %q: more than %d capture groups", pattern, MAX_CAPTURES), 0}
        }
        tree, perr := rx.parse(text, {})
        if perr != nil {
            context.allocator = outer
            return {}, -1, Pattern_Error{fmt.aprintf("pattern %q: %v", pattern, perr), source_offset(offsets, parse_error_offset(perr))}
        }
        body, _, _ = strip_asserts(tree)
    }
    context.allocator = outer
    d.saves = true
    d.nodes = make([dynamic]Nfa_Node)
    match := nfa_add(&d, Nfa_Node{op = .Match})
    start, err = nfa_compile(&d, body, match, pattern)
    if err != nil {
        delete(d.nodes)
        delete(d.class_sets)
        return {}, -1, err
    }
    return d, start, nil
}

@(private)
Backtrack :: struct {
    node:    i32,
    pos:     i32,
    restore: i32, // slot to restore, -1 for a branch to try
}

// The captures of the preferred path that matches all of text, or matched = false: a repeat takes
// as much as it can and an alternation its first branch.
// A visited bit per (node, position) keeps it linear in nodes times text length.
@(private)
nfa_captures :: proc(d: ^Dfa, start: i32, text: string) -> (e: Capture_Entry) {
    for &p in e.pos {
        p = {-1, -1}
    }
    n     := len(d.nodes)
    cells := n * (len(text) + 1)
    if start < 0 || cells > CAPTURE_CELLS_MAX {
        return
    }
    vbuf: [64]u64
    visited := vbuf[:]
    if (cells + 63) / 64 > len(vbuf) {
        visited = make([]u64, (cells + 63) / 64, context.temp_allocator)
    } else {
        visited = vbuf[:(cells + 63) / 64]
    }
    stack := make([dynamic]Backtrack, 0, 64, context.temp_allocator)
    slots: [2 * MAX_CAPTURES]i32
    for &s in slots {
        s = -1
    }
    append(&stack, Backtrack{start, 0, -1})
    for len(stack) > 0 {
        b := pop(&stack)
        if b.restore >= 0 {
            slots[b.restore] = b.pos
            continue
        }
        node, pos := b.node, b.pos
        for node >= 0 {
            bit := int(node) * (len(text) + 1) + int(pos)
            if visited[bit / 64] & (1 << uint(bit % 64)) != 0 {
                break
            }
            visited[bit / 64] |= 1 << uint(bit % 64)
            nd := &d.nodes[node]
            switch nd.op {
            case .Range:
                if int(pos) < len(text) && text[pos] >= nd.lo && text[pos] <= nd.hi {
                    node, pos = nd.out, pos + 1
                } else {
                    node = -1
                }
            case .Set:
                if int(pos) >= len(text) {
                    node = -1
                } else if c := text[pos]; c < 0x80 {
                    if d.class_sets[nd.rule][c / 64] & (1 << uint(c % 64)) != 0 {
                        node, pos = nd.out, pos + 1
                    } else {
                        node = -1
                    }
                } else if nd.lo == 1 {
                    _, size := utf8.decode_rune(text[pos:])
                    node, pos = nd.out, pos + i32(max(size, 1))
                } else {
                    node = -1
                }
            case .Split:
                append(&stack, Backtrack{nd.out2, pos, -1})
                node = nd.out
            case .Save:
                append(&stack, Backtrack{-1, slots[nd.lo], i32(nd.lo)})
                slots[nd.lo] = pos
                node = nd.out
            case .Match:
                if int(pos) == len(text) {
                    e.matched = true
                    for i in 0 ..< MAX_CAPTURES {
                        a, z := slots[2 * i], slots[2 * i + 1]
                        if a >= 0 && z >= a {
                            e.pos[i] = {a, z}
                        }
                    }
                    return
                }
                node = -1
            }
        }
    }
    return
}

// Adds one pattern as rule `rule`. A feature the DFA cannot run is an error with its offset.
dfa_add :: proc(d: ^Dfa, pattern: string, rule: int) -> (err: Maybe(Pattern_Error)) {
    arena: virtual.Arena
    if aerr := virtual.arena_init_growing(&arena); aerr != nil {
        return Pattern_Error{fmt.aprintf("out of memory: %v", aerr), 0}
    }
    defer virtual.arena_destroy(&arena)
    outer := context.allocator
    body: rx.Node
    flags: bit_set[Start_Flag; u8]
    end: End_Assert
    {
        context.allocator = virtual.arena_allocator(&arena)
        text, offsets, _ := rewrite_groups(pattern, false, context.allocator)
        tree, perr       := rx.parse(text, {})
        if perr != nil {
            context.allocator = outer
            return Pattern_Error{fmt.aprintf("pattern %q: %v", pattern, perr), source_offset(offsets, parse_error_offset(perr))}
        }
        body, flags, end = strip_asserts(tree)
    }

    match := i32(len(d.nodes))
    append(&d.nodes, Nfa_Node{op = .Match, rule = i32(rule), end = end})
    start, cerr := nfa_compile(d, body, match, pattern)
    if cerr != nil {
        return cerr
    }
    for len(d.starts) <= rule {
        append(&d.starts, -1)
        append(&d.start_flags, bit_set[Start_Flag; u8]{})
    }
    d.starts[rule] = start
    d.start_flags[rule] = flags
    nfa_first_bytes(d, start, &d.first)
    dfa_clear_cache(d)
    return nil
}

// Splits the leading ^ / \b and the trailing $ / \b from a pattern tree.
@(private)
strip_asserts :: proc(tree: rx.Node) -> (body: rx.Node, flags: bit_set[Start_Flag; u8], end: End_Assert) {
    body = tree
    #partial switch n in tree {
    case ^rx.Node_Anchor:
        if n.start {
            return nil, {.Line_Start}, .None
        }
        return nil, {}, .Line_End
    case ^rx.Node_Concatenation:
        nodes := n.nodes[:]
        for len(nodes) > 0 {
            if a, is := nodes[0].(^rx.Node_Anchor); is && a.start {
                flags += {.Line_Start}
            } else if w, is_w := nodes[0].(^rx.Node_Word_Boundary); is_w && !w.non_word {
                flags += {.Word_Start}
            } else {
                break
            }
            nodes = nodes[1:]
        }
        if len(nodes) > 0 {
            last := nodes[len(nodes) - 1]
            if a, is := last.(^rx.Node_Anchor); is && !a.start {
                end = .Line_End
                nodes = nodes[:len(nodes) - 1]
            } else if w, is_w := last.(^rx.Node_Word_Boundary); is_w && !w.non_word {
                end = .Word_End
                nodes = nodes[:len(nodes) - 1]
            }
        }
        cat := new(rx.Node_Concatenation)
        cat.nodes = make([dynamic]rx.Node, 0, len(nodes))
        append(&cat.nodes, ..nodes)
        body = cat
    }
    return
}

@(private)
parse_error_offset :: proc(err: rx.Error) -> int {
    switch e in err {
    case rx.Expected_Token:
        return e.pos
    case rx.Invalid_Repetition:
        return e.pos
    case rx.Invalid_Token:
        return e.pos
    case rx.Invalid_Unicode:
        return e.pos
    case rx.Too_Many_Capture_Groups:
        return e.pos
    case rx.Unexpected_EOF:
        return e.pos
    }
    return 0
}

@(private)
nfa_add :: proc(d: ^Dfa, n: Nfa_Node) -> i32 {
    append(&d.nodes, n)
    return i32(len(d.nodes) - 1)
}

@(private)
nfa_range :: proc(d: ^Dfa, lo, hi: u8, next: i32) -> i32 {
    return nfa_add(d, Nfa_Node{op = .Range, lo = lo, hi = hi, out = next})
}

@(private)
nfa_split :: proc(d: ^Dfa, a, b: i32) -> i32 {
    return nfa_add(d, Nfa_Node{op = .Split, out = a, out2 = b})
}

@(private)
nfa_alts :: proc(d: ^Dfa, starts: []i32) -> i32 {
    if len(starts) == 0 {
        return -1
    }
    s := starts[len(starts) - 1]
    for i := len(starts) - 2; i >= 0; i -= 1 {
        s = nfa_split(d, starts[i], s)
    }
    return s
}

// Any one non-ASCII UTF-8 character.
@(private)
nfa_any_utf8 :: proc(d: ^Dfa, next: i32) -> i32 {
    c1    := nfa_range(d, 0x80, 0xBF, next)
    c2    := nfa_range(d, 0x80, 0xBF, c1)
    c3    := nfa_range(d, 0x80, 0xBF, c2)
    two   := nfa_range(d, 0xC2, 0xDF, c1)
    three := nfa_range(d, 0xE0, 0xEF, c2)
    four  := nfa_range(d, 0xF0, 0xF4, c3)
    alts  := [3]i32{two, three, four}
    return nfa_alts(d, alts[:])
}

@(private)
nfa_rune :: proc(d: ^Dfa, r: rune, next: i32) -> i32 {
    if d.saves && r >= GROUP_MARK && r < GROUP_MARK + 2 * MAX_CAPTURES {
        return nfa_add(d, Nfa_Node{op = .Save, lo = u8(r - GROUP_MARK), out = next})
    }
    if r < 0x80 {
        return nfa_range(d, u8(r), u8(r), next)
    }
    bytes, n := utf8.encode_rune(r)
    s        := next
    for i := n - 1; i >= 0; i -= 1 {
        s = nfa_range(d, bytes[i], bytes[i], s)
    }
    return s
}

@(private)
nfa_class :: proc(d: ^Dfa, ascii: ^[128]bool, non_ascii_any: bool, exact: []rune, next: i32) -> i32 {
    if d.saves && len(exact) == 0 {
        set: [4]u64
        for b in 0 ..< 128 {
            if ascii[b] {
                set[b / 64] |= 1 << uint(b % 64)
            }
        }
        append(&d.class_sets, set)
        return nfa_add(d, Nfa_Node{op = .Set, lo = non_ascii_any ? 1 : 0, out = next, rule = i32(len(d.class_sets) - 1)})
    }
    alts := make([dynamic]i32, context.temp_allocator)
    i    := 0
    for i < 128 {
        if !ascii[i] {
            i += 1
            continue
        }
        j := i
        for j + 1 < 128 && ascii[j + 1] {
            j += 1
        }
        append(&alts, nfa_range(d, u8(i), u8(j), next))
        i = j + 1
    }
    if non_ascii_any {
        append(&alts, nfa_any_utf8(d, next))
    } else {
        for r in exact {
            append(&alts, nfa_rune(d, r, next))
        }
    }
    if len(alts) == 0 {
        // An empty class matches nothing: a range no byte satisfies.
        return nfa_range(d, 1, 0, next)
    }
    return nfa_alts(d, alts[:])
}

@(private)
nfa_compile :: proc(d: ^Dfa, node: rx.Node, next: i32, pattern: string) -> (start: i32, err: Maybe(Pattern_Error)) {
    if len(d.nodes) > NFA_MAX {
        return -1, Pattern_Error{fmt.aprintf("pattern %q is too large", pattern), 0}
    }
    switch n in node {
    case nil:
        return next, nil
    case ^rx.Node_Rune:
        return nfa_rune(d, n.data, next), nil
    case ^rx.Node_Rune_Class:
        ascii: [128]bool
        non_ascii := false
        exact     := make([dynamic]rune, context.temp_allocator)
        for r in n.runes {
            if r < 0x80 {
                ascii[r] = true
            } else {
                append(&exact, r)
            }
        }
        for rg in n.ranges {
            for r := max(rg.lower, 0); r <= min(rg.upper, 0x7F); r += 1 {
                ascii[r] = true
            }
            if rg.upper >= 0x80 {
                non_ascii = true
            }
        }
        if n.negating {
            for &b in ascii {
                b = !b
            }
            non_ascii = true
        }
        return nfa_class(d, &ascii, non_ascii, exact[:], next), nil
    case ^rx.Node_Wildcard:
        ascii: [128]bool
        for &b in ascii {
            b = true
        }
        ascii['\n'] = false
        return nfa_class(d, &ascii, true, nil, next), nil
    case ^rx.Node_Concatenation:
        s := next
        for i := len(n.nodes) - 1; i >= 0; i -= 1 {
            s = nfa_compile(d, n.nodes[i], s, pattern) or_return
        }
        return s, nil
    case ^rx.Node_Alternation:
        a := nfa_compile(d, n.left, next, pattern) or_return
        b := nfa_compile(d, n.right, next, pattern) or_return
        return nfa_split(d, a, b), nil
    case ^rx.Node_Repeat_Zero:
        s     := nfa_split(d, -1, next)
        inner := nfa_compile(d, n.inner, s, pattern) or_return
        d.nodes[s].out = inner
        return s, nil
    case ^rx.Node_Repeat_One:
        s     := nfa_split(d, -1, next)
        inner := nfa_compile(d, n.inner, s, pattern) or_return
        d.nodes[s].out = inner
        return inner, nil
    case ^rx.Node_Optional:
        inner := nfa_compile(d, n.inner, next, pattern) or_return
        return nfa_split(d, inner, next), nil
    case ^rx.Node_Repeat_N:
        lower := max(n.lower, 0)
        if lower > REPEAT_MAX || n.upper > REPEAT_MAX {
            return -1, Pattern_Error{fmt.aprintf("pattern %q: a repeat count over %d", pattern, REPEAT_MAX), 0}
        }
        tail := next
        if n.upper < 0 {
            s     := nfa_split(d, -1, next)
            inner := nfa_compile(d, n.inner, s, pattern) or_return
            d.nodes[s].out = inner
            tail = s
        } else {
            for _ in 0 ..< n.upper - lower {
                inner := nfa_compile(d, n.inner, tail, pattern) or_return
                tail = nfa_split(d, inner, tail)
            }
        }
        for _ in 0 ..< lower {
            tail = nfa_compile(d, n.inner, tail, pattern) or_return
        }
        return tail, nil
    case ^rx.Node_Group:
        return nfa_compile(d, n.inner, next, pattern)
    case ^rx.Node_Anchor:
        return -1, Pattern_Error{fmt.aprintf("pattern %q: an anchor is allowed only at the start or the end", pattern), 0}
    case ^rx.Node_Word_Boundary:
        return -1, Pattern_Error{fmt.aprintf("pattern %q: \\b is allowed only at the start or the end", pattern), 0}
    case ^rx.Node_Repeat_Zero_Non_Greedy, ^rx.Node_Repeat_One_Non_Greedy, ^rx.Node_Optional_Non_Greedy:
        return -1, Pattern_Error{fmt.aprintf("pattern %q: a non-greedy repeat is not supported, the longest match wins", pattern), 0}
    case ^rx.Node_Match_All_And_Escape:
        return -1, Pattern_Error{fmt.aprintf("pattern %q: unsupported", pattern), 0}
    }
    return next, nil
}

@(private)
nfa_first_bytes :: proc(d: ^Dfa, start: i32, first: ^[256]bool) {
    seen  := make(map[i32]bool, context.temp_allocator)
    stack := make([dynamic]i32, context.temp_allocator)
    append(&stack, start)
    for len(stack) > 0 {
        i := pop(&stack)
        if i < 0 || i in seen {
            continue
        }
        seen[i] = true
        n := d.nodes[i]
        switch n.op {
        case .Range:
            for b := int(n.lo); b <= int(n.hi); b += 1 {
                first[b] = true
            }
        case .Split:
            append(&stack, n.out, n.out2)
        case .Save:
            append(&stack, n.out)
        case .Set:
            for b in 0 ..< 256 {
                if (b >= 0x80 && n.lo == 1) || (b < 0x80 && d.class_sets[n.rule][b / 64] & (1 << uint(b % 64)) != 0) {
                    first[b] = true
                }
            }
        case .Match:
        }
    }
}

@(private)
closure :: proc(d: ^Dfa, seeds: []i32, out: ^[dynamic]i32) {
    stack := make([dynamic]i32, 0, len(seeds) + 16, context.temp_allocator)
    if len(d.stamp) < len(d.nodes) {
        resize(&d.stamp, len(d.nodes))
    }
    d.stamp_gen += 1
    if d.stamp_gen == 0 {
        slice.zero(d.stamp[:])
        d.stamp_gen = 1
    }
    gen := d.stamp_gen
    for i := len(seeds) - 1; i >= 0; i -= 1 {
        append(&stack, seeds[i])
    }
    for len(stack) > 0 {
        i := pop(&stack)
        if i < 0 || d.stamp[i] == gen {
            continue
        }
        d.stamp[i] = gen
        n := d.nodes[i]
        if n.op == .Split {
            append(&stack, n.out2, n.out)
        } else {
            append(out, i)
        }
    }
    slice.sort(out[:])
}

// The cached state for a node set, made when new. -2 for the empty set.
@(private)
dfa_state_for :: proc(d: ^Dfa, set: []i32) -> i32 {
    if len(set) == 0 {
        return -2
    }
    key := transmute(string)slice.to_bytes(set)
    if s, ok := d.sets[key]; ok {
        return s
    }
    if len(d.states) >= DFA_MAX_STATES {
        dfa_clear_cache(d)
    }
    st := Dfa_State{nodes = slice.clone(set), accept = -1, accept_eol = -1, accept_word = -1}
    for i in set {
        n := d.nodes[i]
        if n.op != .Match {
            continue
        }
        switch n.end {
        case .None:
            if st.accept < 0 || n.rule < st.accept {
                st.accept = n.rule
            }
        case .Line_End:
            if st.accept_eol < 0 || n.rule < st.accept_eol {
                st.accept_eol = n.rule
            }
        case .Word_End:
            if st.accept_word < 0 || n.rule < st.accept_word {
                st.accept_word = n.rule
            }
        }
    }
    id := i32(len(d.states))
    append(&d.states, st)
    resize(&d.trans, len(d.trans) + 256)
    for k in 0 ..< 256 {
        d.trans[int(id) * 256 + k] = -1
    }
    d.sets[transmute(string)slice.to_bytes(st.nodes)] = id
    return id
}

@(private)
dfa_start :: proc(d: ^Dfa, line_start, prev_word: bool) -> i32 {
    slot := (line_start ? 1 : 0) | (prev_word ? 2 : 0)
    if d.start_cache[slot] != -1 {
        return d.start_cache[slot]
    }
    seeds := make([dynamic]i32, context.temp_allocator)
    for s, rule in d.starts {
        if s < 0 {
            continue
        }
        f := d.start_flags[rule]
        if .Line_Start in f && !line_start {
            continue
        }
        if .Word_Start in f && prev_word {
            continue
        }
        append(&seeds, s)
    }
    set := make([dynamic]i32, context.temp_allocator)
    closure(d, seeds[:], &set)
    id := dfa_state_for(d, set[:])
    d.start_cache[slot] = id
    return id
}

@(private)
dfa_step :: proc(d: ^Dfa, s: i32, b: u8) -> i32 {
    t := d.trans[int(s) * 256 + int(b)]
    if t != -1 {
        return t
    }
    seeds := make([dynamic]i32, context.temp_allocator)
    for i in d.states[s].nodes {
        n := d.nodes[i]
        if n.op == .Range && n.lo <= b && b <= n.hi {
            append(&seeds, n.out)
        }
    }
    set := make([dynamic]i32, context.temp_allocator)
    closure(d, seeds[:], &set)
    generation := d.generation
    t = dfa_state_for(d, set[:])
    // A cleared cache drops the source state, so the transition is not stored then.
    if d.generation == generation {
        d.trans[int(s) * 256 + int(b)] = t
    }
    return t
}

@(private)
is_word_byte :: #force_inline proc "contextless"(b: u8) -> bool {
    return b == '_' || (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b >= 0x80
}

// The longest match that starts at `pos` of `line`; ties go to the lowest rule.
// `line_start` is true when only white space comes before `pos` on the line.
dfa_match :: proc(d: ^Dfa, line: string, pos: int, line_start: bool) -> (end: int, rule: int, ok: bool) {
    if pos >= len(line) || !d.first[line[pos]] {
        return
    }
    sync.mutex_lock(&d.mutex)
    defer sync.mutex_unlock(&d.mutex)
    prev_word := pos > 0 && is_word_byte(line[pos - 1])
    s         := dfa_start(d, line_start, prev_word)
    end, rule = -1, -1
    for i := pos; i < len(line) && s >= 0; i += 1 {
        s = dfa_step(d, s, line[i])
        if s < 0 {
            break
        }
        st   := d.states[s]
        at   := i + 1
        best := st.accept
        if st.accept_eol >= 0 && at == len(line) && (best < 0 || st.accept_eol < best) {
            best = st.accept_eol
        }
        if st.accept_word >= 0 && (at == len(line) || !is_word_byte(line[at])) && (best < 0 || st.accept_word < best) {
            best = st.accept_word
        }
        if best >= 0 {
            end, rule = at, int(best)
        }
    }
    return end, rule, end > pos
}

// The pattern as the regex parser takes it: each '#' escaped, since the tokenizer reads one as a
// comment start, and each capture group a plain group, since the parser allows only nine. With
// `marks`, a rune before and after the body of a group stands for its capture slots. `offsets`
// holds the source offset of each output byte.
@(private)
rewrite_groups :: proc(pattern: string, marks: bool, allocator := context.allocator) -> (text: string, offsets: []int, groups: int) {
    out  := strings.builder_make(0, len(pattern) + 16, allocator)
    at   := make([dynamic]int, 0, len(pattern) + 16, allocator)
    open := make([dynamic]int, allocator) // the capture index of each open group, -1 for a plain one
    put  :: proc(out: ^strings.Builder, at: ^[dynamic]int, s: string, from: int) {
        strings.write_string(out, s)
        for _ in 0 ..< len(s) {
            append(at, from)
        }
    }
    mark :: proc(out: ^strings.Builder, at: ^[dynamic]int, slot, from: int) {
        n, _ := strings.write_rune(out, GROUP_MARK + rune(slot))
        for _ in 0 ..< n {
            append(at, from)
        }
    }
    in_class := false
    for i := 0; i < len(pattern); i += 1 {
        c := pattern[i]
        switch {
        case c == '\\' && i + 1 < len(pattern):
            put(&out, &at, pattern[i:i + 2], i)
            i += 1
        case c == '#':
            put(&out, &at, "\\#", i)
        case in_class:
            in_class = c != ']'
            put(&out, &at, pattern[i:i + 1], i)
        case c == '[':
            in_class = true
            put(&out, &at, "[", i)
            if i + 1 < len(pattern) && pattern[i + 1] == '^' {
                i += 1
                put(&out, &at, "^", i)
            }
        case c == '(' && i + 1 < len(pattern) && pattern[i + 1] == '?':
            append(&open, -1)
            put(&out, &at, "(", i)
        case c == '(':
            append(&open, groups)
            put(&out, &at, "(?:", i)
            if marks && groups < MAX_CAPTURES {
                mark(&out, &at, 2 * groups, i)
                put(&out, &at, "(?:", i)
            }
            groups += 1
        case c == ')' && len(open) > 0:
            if g := pop(&open); marks && g >= 0 && g < MAX_CAPTURES {
                put(&out, &at, ")", i)
                mark(&out, &at, 2 * g + 1, i)
            }
            put(&out, &at, ")", i)
        case:
            put(&out, &at, pattern[i:i + 1], i)
        }
    }
    return strings.to_string(out), at[:], groups
}

@(private)
source_offset :: proc(offsets: []int, offset: int) -> int {
    if len(offsets) == 0 {
        return 0
    }
    return offsets[clamp(offset, 0, len(offsets) - 1)]
}
