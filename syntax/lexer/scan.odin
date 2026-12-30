package lexer

import "base:intrinsics"
import "core:log"
import "core:simd"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// Runs a Lua hook for one token: the token end, its scope and the new hook state.
Hook_Proc :: #type proc(data: rawptr, hook: int, src: string, pos: int, state: u16) -> (end: int, scope: Scope, new_state: u16, ok: bool)

// The input of one lex call. Tokens are appended to `tokens`.
Lex :: struct {
    src:       string,
    tokens:    ^[dynamic]Token,
    hook:      Hook_Proc,
    hook_data: rawptr,
}

@(private)
Scan :: struct {
    g:          ^Grammar,
    lx:         ^Lex,
    ls, le:     int, // the line, newline excluded
    seg_end:    int,
    pos:        int,
    piece:      int, // start of the open span's piece on this line
    stack:      Stack,
    depth:      u16,
    delim:      u16,
    embed:      u16,
    line_start: bool, // only white space before pos on the line
    prev_word:  string,
    open_tok:   int,  // the token that opened a span on this line, -1 for none
    from_prev:  bool, // the open span began on an earlier line
    pending:    int,  // a heredoc that begins on the next line, -1 for none
    pend_delim: u16,
    pend_tok:   int,
    gap:        bool, // lexing the part of a `relex` match outside its captures: no openers
    no_pattern: int,  // the position where patterns are skipped, -1 for none
    back_pos:   int,  // the position of the last `back` rule
    back_count: int,  // the `back` rules applied at back_pos
    continued:  bool, // the line ends with the escape of a string that continues
}

// Lexes the line [start, end) of `lx.src`, `end` before its newline, from the
// checkpoint `in_state`. Returns the checkpoint of the next line.
lex_line :: proc(g: ^Grammar, lx: ^Lex, start, end: int, in_state: Line_State) -> Line_State {
    return lex_range(g, lx, start, end, start, end, in_state)
}

@(private)
lex_range :: proc(g: ^Grammar, lx: ^Lex, ls, le, seg_start, seg_end: int, in_state: Line_State) -> Line_State {
    sc := Scan{
        g = g,
        lx = lx,
        ls = ls,
        le = le,
        seg_end = seg_end,
        pos = seg_start,
        piece = seg_start,
        stack = stack_of(g, in_state.ctx),
        depth = in_state.depth,
        delim = in_state.delim,
        embed = in_state.embed,
        open_tok = -1,
        pending = -1,
        pend_tok = -1,
        no_pattern = -1,
        back_pos = -1,
    }
    if sc.stack.n == 0 {
        sc.stack.n = 1
    }
    sc.line_start = true
    for i in ls ..< seg_start {
        b := lx.src[i]
        if b != ' ' && b != '\t' {
            sc.line_start = false
            break
        }
    }
    sc.from_prev = top_frame(&sc) >= FRAME_SPAN && top_frame(&sc) < FRAME_INTERP && seg_start == ls

    for sc.pos < sc.seg_end {
        top := top_frame(&sc)
        if sc.embed != 0 {
            scan_embedded(&sc)
            continue
        }
        if top >= FRAME_INTERP {
            scan_interp(&sc, int(top - FRAME_INTERP))
            continue
        }
        if top >= FRAME_SPAN {
            scan_span(&sc, int(top - FRAME_SPAN))
            continue
        }
        st := &g.states[top]
        if st.embed != "" {
            if _, id := registry_find(g.registry, st.embed); id != 0 {
                sc.embed = id
                sc.delim = 0
                continue
            }
        }
        scan_token(&sc, st)
    }

    // A span opened at the end of the range has a piece the loop never reached.
    if top := top_frame(&sc); top >= FRAME_SPAN && top < FRAME_INTERP && sc.piece < sc.seg_end && sc.embed == 0 {
        emit(&sc, sc.piece, sc.seg_end, sc.g.spans[int(top - FRAME_SPAN)].scope)
    }
    if seg_end == le {
        end_line(&sc)
    }
    return Line_State{ctx = stack_id(g, sc.stack), depth = sc.depth, delim = sc.delim, embed = sc.embed}
}

@(private)
top_frame :: #force_inline proc(sc: ^Scan) -> u8 {
    return sc.stack.f[sc.stack.n - 1]
}

// The state that lexes code at the top frame, nil in a span.
@(private)
frame_state :: proc(sc: ^Scan) -> ^State {
    top := top_frame(sc)
    if top >= FRAME_INTERP {
        return &sc.g.states[sc.g.interps[int(top - FRAME_INTERP)].state]
    }
    if top >= FRAME_SPAN {
        return nil
    }
    return &sc.g.states[top]
}

@(private)
push_frame :: proc(sc: ^Scan, frame: u8) -> bool {
    if int(sc.stack.n) >= MAX_DEPTH {
        if !sc.g.depth_warned {
            sc.g.depth_warned = true
            log.warnf("grammar %q: the state stack is deeper than %d, a push is ignored", sc.g.name, MAX_DEPTH)
        }
        return false
    }
    sc.stack.f[sc.stack.n] = frame
    sc.stack.n += 1
    return true
}

@(private)
pop_frame :: proc(sc: ^Scan) {
    if sc.stack.n > 1 {
        sc.stack.n -= 1
        sc.stack.f[sc.stack.n] = 0
    }
}

@(private)
emit :: proc(sc: ^Scan, start, end: int, scope: Scope, flags: Token_Flags = {}) {
    if end <= start {
        return
    }
    s := start
    for end - s > 0xFFFF {
        append(sc.lx.tokens, Token{start = u32(s), len = 0xFFFF, scope = scope, flags = flags - {.Span_Close}})
        s += 0xFFFF
    }
    append(sc.lx.tokens, Token{start = u32(s), len = u16(end - s), scope = scope, flags = flags})
}

@(private)
pop_eol :: proc(sc: ^Scan) {
    for sc.stack.n > 1 {
        top := top_frame(sc)
        if top >= FRAME_SPAN || !sc.g.states[top].eol {
            return
        }
        pop_frame(sc)
    }
}

@(private)
end_line :: proc(sc: ^Scan) {
    pop_eol(sc)
    top := top_frame(sc)
    if top >= FRAME_INTERP {
        rule := &sc.g.spans[sc.g.interps[int(top - FRAME_INTERP)].span]
        // An open bracket holds the interpolation of a single-line string open: Kotlin `"${f(`.
        if !rule.multiline && !interp_nested(sc) {
            pop_frame(sc)
            pop_frame(sc)
            pop_eol(sc)
        }
    } else if top >= FRAME_SPAN {
        rule := &sc.g.spans[int(top - FRAME_SPAN)]
        if !rule.multiline && !sc.continued {
            pop_frame(sc)
            pop_eol(sc)
        } else if sc.open_tok >= 0 && sc.open_tok < len(sc.lx.tokens) {
            sc.lx.tokens[sc.open_tok].flags += {.Span_Open}
        }
    }
    if sc.pending >= 0 && push_frame(sc, u8(FRAME_SPAN + sc.pending)) {
        sc.delim = sc.pend_delim
        if sc.pend_tok >= 0 && sc.pend_tok < len(sc.lx.tokens) {
            sc.lx.tokens[sc.pend_tok].flags += {.Span_Open}
        }
    }
}

// True when a frame of the same interpolation is below the top one: a bracket opened inside it.
@(private)
interp_nested :: proc(sc: ^Scan) -> bool {
    return sc.stack.n > 1 && sc.stack.f[sc.stack.n - 2] == sc.stack.f[sc.stack.n - 1]
}

// Lexes inside an embedded grammar up to the text that ends it.
@(private)
scan_embedded :: proc(sc: ^Scan) {
    g         := sc.g
    top       := top_frame(sc)
    until     := ""
    is_interp := top >= FRAME_INTERP
    if is_interp {
        until = g.interps[int(top - FRAME_INTERP)].close
    } else if top < FRAME_SPAN {
        until = g.states[top].until
    }
    src := sc.lx.src
    idx := until != "" ? strings.index(src[sc.pos:sc.seg_end], until) : -1
    seg := idx < 0 ? sc.seg_end : sc.pos + idx
    if inner := registry_get(g.registry, sc.embed); inner != nil && inner != g && seg > sc.pos {
        out := lex_range(inner, sc.lx, sc.ls, sc.le, sc.pos, seg, Line_State{ctx = sc.delim})
        sc.delim = out.ctx
    }
    sc.pos = seg
    if idx < 0 {
        return
    }
    sc.embed = 0
    sc.delim = 0
    sc.line_start = false
    if is_interp {
        emit(sc, sc.pos, sc.pos + len(until), .Punctuation)
        sc.pos += len(until)
        pop_frame(sc)
        sc.piece = sc.pos
    } else if sc.stack.n > 1 {
        pop_frame(sc)
    } else {
        sc.pos += len(until)
    }
}

// The offset of the close that ends a format spec; an inner opener of the same kind nests: `{x:{w}}`.
// A double-quoted run is text: shell `${x#"{"}`.
@(private)
format_end :: proc(s: string, rule: ^Interp_Rule) -> int {
    if rule.close == "" {
        return -1
    }
    open  := rule.open[len(rule.open) - 1]
    depth := 0
    for i := 0; i < len(s); i += 1 {
        switch {
        case s[i] == '\\':
            i += 1
        case s[i] == '"':
            if n := strings.index_byte(s[i + 1:], '"'); n >= 0 {
                i += n + 1
            }
        case strings.has_prefix(s[i:], rule.close):
            if depth == 0 {
                return i
            }
            depth -= 1
        case s[i] == open:
            depth += 1
        }
    }
    return -1
}

@(private)
scan_interp :: proc(sc: ^Scan, i: int) {
    rule := &sc.g.interps[i]
    src  := sc.lx.src
    if rule.lang != "" {
        if _, id := registry_find(sc.g.registry, rule.lang); id != 0 {
            sc.embed = id
            sc.delim = 0
            return
        }
    }
    for sc.pos < sc.seg_end && (src[sc.pos] == ' ' || src[sc.pos] == '\t') {
        sc.pos += 1
    }
    if sc.pos >= sc.seg_end {
        return
    }
    top    := top_frame(sc)
    nested := interp_nested(sc)
    if !nested && rule.format != "" && strings.index_byte(rule.format, src[sc.pos]) >= 0 {
        end := sc.seg_end
        if k := format_end(src[sc.pos:sc.seg_end], rule); k >= 0 {
            end = sc.pos + k
        }
        emit(sc, sc.pos, end, .String)
        sc.pos = end
        return
    }
    if strings.has_prefix(src[sc.pos:sc.seg_end], rule.close) {
        if nested {
            emit(sc, sc.pos, sc.pos + len(rule.close), .Punctuation, {.Close})
            sc.pos += len(rule.close)
            pop_frame(sc)
            return
        }
        emit(sc, sc.pos, sc.pos + len(rule.close), .Punctuation)
        sc.pos += len(rule.close)
        pop_frame(sc)
        sc.piece = sc.pos
        return
    }
    start := sc.pos
    scan_token(sc, &sc.g.states[rule.state])
    if sc.pos != start + 1 {
        return
    }
    switch src[start] {
    case '(', '[', '{':
        push_frame(sc, top)
    case ')', ']', '}':
        if nested {
            pop_frame(sc)
        }
    }
}

// Finds the first of three bytes; 0 matches nothing for `b` and `c`.
@(private)
find3 :: proc(s: string, a, b, c: u8) -> int {
    i := 0
    when ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64 {
        va := (#simd [16]u8)(a)
        vb := (#simd [16]u8)(b != 0 ? b : a)
        vc := (#simd [16]u8)(c != 0 ? c : a)
        for ; i + 16 <= len(s); i += 16 {
            v := intrinsics.unaligned_load(cast(^#simd [16]u8)raw_data(s[i:]))
            m := simd.lanes_eq(v, va) | simd.lanes_eq(v, vb) | simd.lanes_eq(v, vc)
            if simd.reduce_or(m) != 0 {
                break
            }
        }
    }
    for ; i < len(s); i += 1 {
        x := s[i]
        if x == a || (b != 0 && x == b) || (c != 0 && x == c) {
            return i
        }
    }
    return -1
}

@(private)
span_flags :: proc(sc: ^Scan) -> Token_Flags {
    return sc.from_prev && sc.open_tok < 0 ? {.Span_Close} : {}
}

@(private)
close_span :: proc(sc: ^Scan, end: int, scope: Scope) {
    emit(sc, sc.piece, end, scope, span_flags(sc))
    // A string closed inside the interpolation of a heredoc keeps the heredoc's tag.
    if top := top_frame(sc); top >= FRAME_SPAN && top < FRAME_INTERP && sc.g.spans[int(top - FRAME_SPAN)].kind != .String {
        sc.delim = 0
    }
    pop_frame(sc)
    sc.pos = end
    sc.piece = end
    sc.depth = 0
    sc.open_tok = -1
    sc.from_prev = false
    sc.line_start = false
}

// The quotes after a triple-quote close that still belong to the string: Kotlin `"""a "b""""`.
@(private)
quote_run :: proc(close, rest: string) -> int {
    if len(close) < 3 {
        return 0
    }
    for i in 1 ..< len(close) {
        if close[i] != close[0] {
            return 0
        }
    }
    n := 0
    for len(close) + n < len(rest) && rest[len(close) + n] == close[0] {
        n += 1
    }
    return n
}

// The offset in `s` of an interpolation opener that starts with another byte than the first one: PHP `{$` and `$`.
@(private)
other_interp :: proc(sc: ^Scan, rule: ^Span_Rule, s: string) -> int {
    s    := s
    best := -1
    for i in rule.interps[min(1, len(rule.interps)):] {
        b := sc.g.interps[i].open[0]
        if b == sc.g.interps[rule.interps[0]].open[0] {
            continue
        }
        if k := strings.index_byte(s, b); k >= 0 {
            best = k
            s = s[:k]
        }
    }
    return best
}

@(private)
interp_at :: proc(sc: ^Scan, rule: ^Span_Rule, j: int) -> (index: int, ok: bool) {
    src := sc.lx.src[j:sc.seg_end]
    for i in rule.interps {
        ir := &sc.g.interps[i]
        n  := len(ir.open)
        if strings.has_prefix(src, ir.open) && (ir.before == "" || (n < len(src) && strings.index_byte(ir.before, src[n]) >= 0)) {
            return i, true
        }
    }
    return -1, false
}

// Emits the string piece before `j` and starts the interpolation `i` at `j`.
@(private)
start_interp :: proc(sc: ^Scan, rule: ^Span_Rule, i, j: int) {
    ir  := &sc.g.interps[i]
    src := sc.lx.src
    emit(sc, sc.piece, j, rule.scope)
    end := j + len(ir.open)
    if ir.close == "" {
        for end < sc.seg_end && is_word_byte(src[end]) {
            end += 1
        }
        emit(sc, j, end, .Variable)
        sc.pos = end
        sc.piece = end
        return
    }
    emit(sc, j, end, .Punctuation)
    sc.pos = end
    sc.piece = end
    if !push_frame(sc, u8(FRAME_INTERP + i)) {
        return
    }
}

// The end of a backslash escape: the digits of `\x41` or `\101`, or the braces of `\u{...}`.
@(private)
escape_tail :: proc(src: string, e: int) -> int {
    e      := e
    letter := src[e - 1]
    if (letter == 'u' || letter == 'N') && e < len(src) && src[e] == '{' {
        close := strings.index_byte(src[e:], '}')
        nl    := strings.index_byte(src[e:], '\n')
        if close > 0 && (nl < 0 || close < nl) {
            return e + close + 1
        }
        return e
    }
    want := 0
    switch letter {
    case 'x':
        want = 2
    case 'u':
        want = 4
    case 'U':
        want = 8
    case '0' ..= '7':
        for n := 0; n < 2 && e < len(src) && src[e] >= '0' && src[e] <= '7'; n += 1 {
            e += 1
        }
        return e
    }
    for n := 0; n < want && e < len(src) && is_hex_byte(src[e]); n += 1 {
        e += 1
    }
    return e
}

@(private)
is_hex_byte :: proc(b: u8) -> bool {
    return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
}

@(private)
scan_span :: proc(sc: ^Scan, k: int) {
    g    := sc.g
    rule := &g.spans[k]
    src  := sc.lx.src
    switch rule.kind {
    case .String:
        interp_first: u8 = 0
        if len(rule.interps) > 0 {
            interp_first = g.interps[rule.interps[0]].open[0]
        }
        esc_first: u8 = rule.skip
        if rule.escape != "" {
            esc_first = rule.escape[0]
        } else if len(rule.escapes) > 0 && rule.escapes[0] != "" {
            esc_first = rule.escapes[0][0]
        }
        i := sc.pos
        for i < sc.seg_end {
            nest: u8 = rule.nested ? rule.open[len(rule.open) - 1] : 0
            off := find3(src[i:sc.seg_end], rule.close[0], esc_first, interp_first)
            if at := other_interp(sc, rule, src[i:off < 0 ? sc.seg_end : i + off]); at >= 0 {
                off = at
            }
            if nest != 0 {
                if at := strings.index_byte(src[i:off < 0 ? sc.seg_end : i + off], nest); at >= 0 {
                    sc.depth += 1
                    i += at + 1
                    continue
                }
            }
            if off < 0 {
                break
            }
            j    := i + off
            rest := src[j:sc.seg_end]
            if rule.skip != 0 && rule.escape == "" && src[j] == rule.skip {
                i = j + 1
                if i < sc.seg_end {
                    _, size := utf8.decode_rune(src[i:sc.seg_end])
                    i += max(size, 1)
                }
                continue
            }
            if n := fixed_escape(rule, rest); n > 0 {
                emit(sc, sc.piece, j, rule.scope)
                emit(sc, j, j + n, .Escape)
                sc.piece = j + n
                i = j + n
                continue
            }
            if rule.escape != "" && strings.has_prefix(rest, rule.escape) {
                emit(sc, sc.piece, j, rule.scope)
                e := j + len(rule.escape)
                if rule.continues && sc.seg_end == sc.le && (e == sc.le || (e == sc.le - 1 && src[e] == '\r')) {
                    sc.continued = true
                }
                if len(rule.escape) == 1 && e < sc.seg_end {
                    _, size := utf8.decode_rune(src[e:sc.seg_end])
                    e += max(size, 1)
                    if rule.escape == "\\" {
                        e = escape_tail(src[:sc.seg_end], e)
                    }
                }
                emit(sc, j, e, .Escape)
                sc.piece = e
                i = e
                continue
            }
            if strings.has_prefix(rest, rule.close) {
                if nest != 0 && sc.depth > 0 {
                    sc.depth -= 1
                    i = j + len(rule.close)
                    continue
                }
                close_span(sc, j + len(rule.close) + quote_run(rule.close, rest), rule.scope)
                return
            }
            if len(rule.interps) > 0 {
                if ii, ok := interp_at(sc, rule, j); ok {
                    if open := g.interps[ii].open; g.interps[ii].double && strings.has_prefix(rest[len(open):], open) {
                        emit(sc, sc.piece, j, rule.scope)
                        emit(sc, j, j + 2 * len(open), .Escape)
                        sc.piece = j + 2 * len(open)
                        i = sc.piece
                        continue
                    }
                    start_interp(sc, rule, ii, j)
                    return
                }
            }
            i = j + 1
        }
        emit(sc, sc.piece, sc.seg_end, rule.scope)
        sc.pos = sc.seg_end
        sc.piece = sc.seg_end
    case .Block_Comment:
        i := sc.pos
        nested_first: u8 = rule.nested ? rule.open[0] : 0
        for i < sc.seg_end {
            off := find3(src[i:sc.seg_end], rule.close[0], nested_first, 0)
            if off < 0 {
                break
            }
            j    := i + off
            rest := src[j:sc.seg_end]
            if strings.has_prefix(rest, rule.close) {
                if sc.depth > 1 {
                    sc.depth -= 1
                    i = j + len(rule.close)
                    continue
                }
                close_span(sc, j + len(rule.close), rule.scope)
                return
            }
            if rule.nested && strings.has_prefix(rest, rule.open) {
                sc.depth += 1
                i = j + len(rule.open)
                continue
            }
            i = j + 1
        }
        emit(sc, sc.piece, sc.seg_end, rule.scope)
        sc.pos = sc.seg_end
        sc.piece = sc.seg_end
    case .Raw:
        fill  := delim_text(g, sc.delim)
        close := strings.concatenate({rule.close, fill, rule.close_end}, context.temp_allocator)
        if close != "" {
            if idx := strings.index(src[sc.pos:sc.seg_end], close); idx >= 0 {
                close_span(sc, sc.pos + idx + len(close), rule.scope)
                return
            }
        }
        emit(sc, sc.piece, sc.seg_end, rule.scope)
        sc.pos = sc.seg_end
        sc.piece = sc.seg_end
    case .Heredoc:
        full   := delim_text(g, sc.delim)
        strip  := len(full) > 0 && full[0] == 's'
        quoted := len(full) > 1 && full[1] == 'q'
        tag    := len(full) > 2 ? full[2:] : ""
        if sc.pos == sc.ls {
            line := src[sc.ls:sc.le]
            off  := 0
            if strip {
                for off < len(line) && (line[off] == '\t' || line[off] == ' ') {
                    off += 1
                }
            }
            rest := strings.trim_right(line[off:], "\r")
            if rest == tag {
                sc.piece = sc.ls + off
                close_span(sc, sc.ls + off + len(tag), .Tag)
                sc.pos = sc.seg_end
                return
            }
            if rule.trailing && len(rest) > len(tag) && strings.has_prefix(rest, tag) && !is_word_byte(rest[len(tag)]) {
                sc.piece = sc.ls + off
                close_span(sc, sc.ls + off + len(tag), .Tag)
                return
            }
        }
        if !quoted && len(rule.interps) > 0 {
            first := g.interps[rule.interps[0]].open[0]
            i     := sc.pos
            for i < sc.seg_end {
                off := strings.index_byte(src[i:sc.seg_end], first)
                if at := other_interp(sc, rule, src[i:off < 0 ? sc.seg_end : i + off]); at >= 0 {
                    off = at
                }
                if off < 0 {
                    break
                }
                j := i + off
                if ii, ok := interp_at(sc, rule, j); ok {
                    start_interp(sc, rule, ii, j)
                    return
                }
                i = j + 1
            }
        }
        emit(sc, sc.piece, sc.seg_end, rule.scope)
        sc.pos = sc.seg_end
        sc.piece = sc.seg_end
    }
}

// Starts a span or a line comment at sc.pos. False when the opener does not apply.
@(private)
scan_open :: proc(sc: ^Scan, o: Opener) -> bool {
    src := sc.lx.src
    if o.span < 0 {
        if o.word && sc.pos > sc.ls && !comment_word_start(sc, len(o.text)) {
            return false
        }
        emit(sc, sc.pos, sc.seg_end, o.scope)
        sc.pos = sc.seg_end
        return true
    }
    k    := o.span
    rule := &sc.g.spans[k]
    switch rule.kind {
    case .String, .Block_Comment:
        sc.open_tok = len(sc.lx.tokens)
        sc.piece = sc.pos
        if !push_frame(sc, u8(FRAME_SPAN + k)) {
            return false
        }
        sc.from_prev = false
        sc.depth = rule.kind == .Block_Comment ? 1 : 0
        sc.pos += len(rule.open)
        return true
    case .Raw:
        j := sc.pos + len(rule.open)
        for j < sc.seg_end && rule.fill[src[j]] {
            j += 1
        }
        if !strings.has_prefix(src[j:sc.seg_end], rule.mid) {
            return false
        }
        fill := src[sc.pos + len(rule.open):j]
        if !push_frame(sc, u8(FRAME_SPAN + k)) {
            return false
        }
        sc.open_tok = len(sc.lx.tokens)
        sc.piece = sc.pos
        sc.from_prev = false
        sc.delim = delim_id(sc.g, fill)
        sc.pos = j + len(rule.mid)
        return true
    case .Heredoc:
        j     := sc.pos + len(rule.open)
        strip := rule.indent
        if rule.strip != "" && j < sc.seg_end && strings.index_byte(rule.strip, src[j]) >= 0 {
            strip = true
            j += 1
        }
        op_end := j
        for !rule.tight && j < sc.seg_end && (src[j] == ' ' || src[j] == '\t') {
            j += 1
        }
        quote: u8 = 0
        if j < sc.seg_end && rule.quotes != "" && strings.index_byte(rule.quotes, src[j]) >= 0 {
            quote = src[j]
            j += 1
        }
        tag_start := j
        for j < sc.seg_end && is_word_byte(src[j]) {
            j += 1
        }
        if j == tag_start || (quote == 0 && src[tag_start] >= '0' && src[tag_start] <= '9') {
            return false
        }
        tag := src[tag_start:j]
        // A backslash quotes the tag with no closer: shell `<<\END`.
        if quote != 0 && quote != '\\' {
            if j >= sc.seg_end || src[j] != quote {
                return false
            }
            j += 1
        }
        emit(sc, sc.pos, op_end, .Operator)
        sc.pend_tok = len(sc.lx.tokens)
        emit(sc, quote != 0 ? tag_start - 1 : tag_start, j, .Tag)
        key := strings.concatenate({strip ? "s" : "-", quote != 0 ? "q" : "-", tag}, context.temp_allocator)
        sc.pending = k
        sc.pend_delim = delim_id(sc.g, key)
        sc.pos = j
        sc.prev_word = ""
        return true
    }
    return false
}

@(private)
apply_rule :: proc(sc: ^Scan, rule: ^Pattern_Rule, start, end: int) {
    src   := sc.lx.src
    e     := end
    first := len(sc.lx.tokens)
    if rule.hook >= 0 && sc.lx.hook != nil {
        he, scope, ns, ok := sc.lx.hook(sc.lx.hook_data, rule.hook, src, start, sc.delim)
        if ok && he > start {
            e = min(he, sc.seg_end)
            emit(sc, start, e, scope)
            sc.delim = ns
        }
    } else if rule.cap_start >= 0 && rule.relex {
        if cap := rule_captures(sc.g, rule, src[start:end]); cap.matched {
            cur  := start
            last := start
            st   := frame_state(sc)
            for i in 0 ..< min(len(rule.captures), MAX_CAPTURES) {
                if cap.pos[i][0] < 0 {
                    continue
                }
                cs, ce := start + int(cap.pos[i][0]), start + int(cap.pos[i][1])
                last = max(last, ce)
                if ce <= cs || cs < cur || (!rule.force && (rule.captures[i] == .None || (st != nil && is_keyword_text(st, src[cs:ce])))) {
                    continue
                }
                relex_gap(sc, cur, cs, start)
                emit(sc, cs, ce, rule.captures[i])
                sc.prev_word = ""
                cur = ce
            }
            if rule.lookahead && last > start {
                relex_gap(sc, cur, last, start)
                e = last
            } else {
                relex_gap(sc, cur, end, start)
            }
        } else {
            relex_gap(sc, start, end, start)
        }
    } else if rule.cap_start >= 0 {
        if cap := rule_captures(sc.g, rule, src[start:end]); cap.matched {
            last := 0
            for i in 0 ..< min(len(rule.captures), MAX_CAPTURES) {
                p := cap.pos[i]
                if p[1] > p[0] {
                    emit(sc, start + int(p[0]), start + int(p[1]), rule.captures[i])
                    last = max(last, int(p[1]))
                }
            }
            if rule.lookahead && last > 0 {
                e = start + last
            }
        } else {
            emit(sc, start, end, rule.scope)
        }
    } else {
        emit(sc, start, end, rule.scope)
    }
    if (rule.open || rule.close) && len(sc.lx.tokens) > first {
        sc.lx.tokens[first].flags += rule.open ? {.Open} : {.Close}
    }
    if rule.branch != .None && len(sc.lx.tokens) > first {
        flags := [Branch]Token_Flags{.None = {}, .If = {.Branch_If}, .Else = {.Branch_Else}, .End = {.Branch_End}}
        sc.lx.tokens[first].flags += flags[rule.branch]
    }
    sc.pos = e
    sc.prev_word = ""
    change_state(sc, rule)
}

@(private)
change_state :: proc(sc: ^Scan, rule: ^Pattern_Rule) {
    if rule.pop {
        pop_frame(sc)
    }
    if rule.set >= 0 {
        sc.stack.f[sc.stack.n - 1] = u8(rule.set)
    }
    if rule.push >= 0 {
        push_frame(sc, u8(rule.push))
    }
}

// The capture positions of `rule` over `text`, relative to its start. A text of
// at most 248 bytes is cached in the grammar, since most matches repeat.
@(private)
rule_captures :: proc(g: ^Grammar, rule: ^Pattern_Rule, text: string) -> (e: Capture_Entry) {
    buf: [256]u8
    key := ""
    if len(text) + size_of(uintptr) <= len(buf) {
        addr := uintptr(rule)
        intrinsics.mem_copy_non_overlapping(&buf[0], &addr, size_of(addr))
        copy(buf[size_of(addr):], text)
        key = string(buf[:size_of(addr) + len(text)])
        sync.mutex_lock(&g.cap_mutex)
        hit, ok := g.cap_cache[key]
        sync.mutex_unlock(&g.cap_mutex)
        if ok {
            return hit
        }
    }
    e = nfa_captures(&rule.cap_nfa, rule.cap_start, text)
    if key == "" {
        return
    }
    sync.mutex_lock(&g.cap_mutex)
    defer sync.mutex_unlock(&g.cap_mutex)
    if len(g.cap_cache) >= MAX_CACHED_CAPTURES {
        for k in g.cap_cache {
            delete(k, g.allocator)
        }
        clear(&g.cap_cache)
    }
    if key not_in g.cap_cache {
        g.cap_cache[strings.clone(key, g.allocator)] = e
    }
    return
}

// Lexes [from, to) of a `relex` match by the primitives of the state. Patterns are skipped
// at the match start, where the same rule matches a prefix again.
@(private)
relex_gap :: proc(sc: ^Scan, from, to, match_start: int) {
    if to <= from {
        return
    }
    saved_end, saved_gap, saved_skip := sc.seg_end, sc.gap, sc.no_pattern
    sc.seg_end = to
    sc.gap = true
    sc.no_pattern = from == match_start ? from : -1
    sc.pos = from
    for sc.pos < to {
        st := frame_state(sc)
        if st == nil {
            break
        }
        scan_token(sc, st)
    }
    sc.seg_end, sc.gap, sc.no_pattern = saved_end, saved_gap, saved_skip
    sc.pos = to
}

@(private)
scan_token :: proc(sc: ^Scan, st: ^State) {
    src := sc.lx.src
    b   := src[sc.pos]
    if .Space in st.class[b] {
        sc.pos += 1
        return
    }
    at_ls := sc.line_start
    sc.line_start = false
    line := src[sc.ls:sc.seg_end]
    rel  := sc.pos - sc.ls

    if at_ls && len(st.line_rules) > 0 && !sc.gap && sc.pos != sc.no_pattern {
        if end, rule, ok := dfa_match(&st.line_dfa, line, rel, true); ok && !keyword_guard(sc, st, &st.line_rules[rule], sc.ls + end) {
            if st.line_rules[rule].back {
                apply_back(sc, &st.line_rules[rule], at_ls)
                return
            }
            apply_rule(sc, &st.line_rules[rule], sc.pos, sc.ls + end)
            return
        }
    }
    if .Pattern in st.class[b] && sc.pos != sc.no_pattern {
        if end, rule, ok := dfa_match(&st.patterns, line, rel, at_ls); ok && !keyword_guard(sc, st, &st.pattern_rules[rule], sc.ls + end) {
            if st.pattern_rules[rule].back {
                apply_back(sc, &st.pattern_rules[rule], at_ls)
                return
            }
            if .Opener in st.class[b] && !sc.gap && try_open(sc, st, b, sc.ls + end - sc.pos) {
                return
            }
            if .Ident_First in st.class[b] && !st.pattern_rules[rule].force && is_keyword_word(sc, st, sc.ls + end) {
                scan_ident(sc, st)
                return
            }
            apply_rule(sc, &st.pattern_rules[rule], sc.pos, sc.ls + end)
            return
        }
    }
    if .Opener in st.class[b] && (sc.gap ? gap_string(sc, st, b) : try_open(sc, st, b, 0)) {
        return
    }
    if .Ident_First in st.class[b] {
        scan_ident(sc, st)
        return
    }
    if st.has_numbers && ((.Digit in st.class[b]) || (b == '.' && st.numbers.float && sc.pos + 1 < sc.seg_end && (.Digit in st.class[src[sc.pos + 1]]))) {
        end := scan_number(src[:sc.seg_end], sc.pos, st.numbers, st)
        emit(sc, sc.pos, end, .Number)
        sc.pos = end
        sc.prev_word = ""
        return
    }
    if .Operator in st.class[b] {
        rest := src[sc.pos:sc.seg_end]
        for op in st.ops[b] {
            if strings.has_prefix(rest, op.text) {
                switch op.kind {
                case .Operator:
                    emit(sc, sc.pos, sc.pos + len(op.text), .Operator)
                case .Open, .Open_Statement:
                    emit(sc, sc.pos, sc.pos + len(op.text), .Punctuation, {.Open})
                case .Close, .Close_Statement:
                    emit(sc, sc.pos, sc.pos + len(op.text), .Punctuation, {.Close})
                }
                sc.pos += len(op.text)
                sc.prev_word = ""
                return
            }
        }
    }
    if b >= 0x80 {
        _, size := utf8.decode_rune(src[sc.pos:sc.seg_end])
        sc.pos += max(size, 1)
    } else {
        sc.pos += 1
    }
    sc.prev_word = ""
}

// Applies a `back` rule: sc.pos stays. After many at one position the patterns are skipped
// there, so states that send the text to each other end.
@(private)
apply_back :: proc(sc: ^Scan, rule: ^Pattern_Rule, at_ls: bool) {
    sc.line_start = at_ls
    if sc.back_pos != sc.pos {
        sc.back_pos = sc.pos
        sc.back_count = 0
    }
    sc.back_count += 1
    if sc.back_count > 2 * MAX_DEPTH {
        sc.no_pattern = sc.pos
        return
    }
    change_state(sc, rule)
}

// Starts the first opener at sc.pos that is at least `min_len` bytes long and applies.
@(private)
try_open :: proc(sc: ^Scan, st: ^State, b: u8, min_len: int) -> bool {
    rest := sc.lx.src[sc.pos:sc.seg_end]
    for o in st.openers[b] {
        if len(o.text) >= min_len && strings.has_prefix(rest, o.text) && scan_open(sc, o) {
            sc.prev_word = ""
            return true
        }
    }
    return false
}

// The length of the `escapes` sequence at the start of rest, 0 for none.
@(private)
fixed_escape :: proc(rule: ^Span_Rule, rest: string) -> int {
    for e in rule.escapes {
        if e != "" && strings.has_prefix(rest, e) {
            return len(e)
        }
    }
    return 0
}

// Emits a string that opens and closes inside a relex gap as one token.
@(private)
gap_string :: proc(sc: ^Scan, st: ^State, b: u8) -> bool {
    src := sc.lx.src
    for o in st.openers[b] {
        if o.span < 0 || !strings.has_prefix(src[sc.pos:sc.seg_end], o.text) {
            continue
        }
        rule := &sc.g.spans[o.span]
        if rule.kind != .String || rule.close == "" {
            continue
        }
        i := sc.pos + len(rule.open)
        for i < sc.seg_end {
            rest := src[i:sc.seg_end]
            if n := fixed_escape(rule, rest); n > 0 {
                i += n
                continue
            }
            if rule.escape != "" && strings.has_prefix(rest, rule.escape) {
                i += len(rule.escape) + (len(rule.escape) == 1 ? 1 : 0)
                continue
            }
            if rule.skip != 0 && src[i] == rule.skip {
                i += 2
                continue
            }
            if strings.has_prefix(rest, rule.close) {
                end := i + len(rule.close)
                emit(sc, sc.pos, end, rule.scope)
                sc.pos = end
                sc.prev_word = ""
                return true
            }
            i += 1
        }
        return false
    }
    return false
}

// True when a comment opener of `size` bytes at the position starts a word. After `)` a blank
// must follow it, since shell `$(x)#y` and zsh `(x)##` are one word.
@(private)
comment_word_start :: proc(sc: ^Scan, size: int) -> bool {
    src := sc.lx.src
    if src[sc.pos - 1] == ')' {
        next := sc.pos + size
        return next >= sc.seg_end || src[next] == ' ' || src[next] == '\t'
    }
    return strings.index_byte(" \t;&|(", src[sc.pos - 1]) >= 0
}

// True when the word at [start, end) is a member or a key, not a bracket: after `.` (`range.end`), or
// before a `:` that is not `::` or `:=` (Ruby `end: 2`).
@(private)
member_word :: proc(sc: ^Scan, start, end: int) -> bool {
    src := sc.lx.src
    if start > sc.ls && src[start - 1] == '.' && (start - 1 == sc.ls || src[start - 2] != '.') {
        return true
    }
    if end < sc.seg_end && src[end] == ':' {
        return end + 1 >= sc.seg_end || (src[end + 1] != ':' && src[end + 1] != '=')
    }
    return false
}

// True when the word at `start` starts a statement: the first on its line, or after an operator byte
// other than `.`, `?` and `!`, an open bracket, `;` or `,`. Ruby `return if x` and `save! if x` are no statement.
@(private)
at_statement :: proc(sc: ^Scan, start: int) -> bool {
    src    := sc.lx.src
    tokens := sc.lx.tokens
    for i := start - 1; i >= sc.ls; i -= 1 {
        switch src[i] {
        case ' ', '\t':
            continue
        case '=', '(', '[', '{', ';', ',', '|', '&', '<', '>', '+', '-', '*', '/', '%', '^', '~':
            // The last byte of a string is no operator: Ruby `/x/ unless y`.
            last := len(tokens) > 0 ? tokens[len(tokens) - 1] : Token{}
            return last.scope != .String || int(last.start) + int(last.len) != i + 1
        }
        return false
    }
    return true
}

// True when the identifier at sc.pos ends at `end` and is a keyword or a bracket word.
@(private)
is_keyword_word :: proc(sc: ^Scan, st: ^State, end: int) -> bool {
    src := sc.lx.src
    e   := sc.pos + 1
    for e < sc.seg_end && (.Ident_Rest in st.class[src[e]]) {
        e += 1
    }
    if e != end {
        return false
    }
    return is_keyword_text(st, src[sc.pos:e])
}

// True when the `not_keyword` capture of `rule` over [sc.pos, end) is a keyword, so the rule does not apply.
@(private)
keyword_guard :: proc(sc: ^Scan, st: ^State, rule: ^Pattern_Rule, end: int) -> bool {
    if rule.not_keyword == 0 || rule.cap_start < 0 {
        return false
    }
    cap := rule_captures(sc.g, rule, sc.lx.src[sc.pos:end])
    p   := cap.pos[rule.not_keyword - 1]
    return cap.matched && p[0] >= 0 && is_keyword_text(st, sc.lx.src[sc.pos + int(p[0]):sc.pos + int(p[1])])
}

// True when `key` is a keyword or a bracket word of the state.
@(private)
is_keyword_text :: proc(st: ^State, key: string) -> bool {
    key := key
    buf: [64]u8
    if st.case_insensitive && len(key) <= len(buf) {
        for i in 0 ..< len(key) {
            c := key[i]
            buf[i] = c >= 'A' && c <= 'Z' ? c + 32 : c
        }
        key = string(buf[:len(key)])
    }
    _, is_kw := st.keywords[key]
    _, is_br := st.bracket_words[key]
    return is_kw || is_br
}

@(private)
scan_ident :: proc(sc: ^Scan, st: ^State) {
    src   := sc.lx.src
    start := sc.pos
    end   := start + 1
    for end < sc.seg_end && (.Ident_Rest in st.class[src[end]]) {
        end += 1
    }
    word := src[start:end]
    key  := word
    buf: [64]u8
    if st.case_insensitive && len(word) <= len(buf) {
        for i in 0 ..< len(word) {
            c := word[i]
            buf[i] = c >= 'A' && c <= 'Z' ? c + 32 : c
        }
        key = string(buf[:len(word)])
    }
    sc.pos = end
    if kind, ok := st.bracket_words[key]; ok && !member_word(sc, start, end) {
        flags: Token_Flags
        switch kind {
        case .Open:
            flags = {.Open}
        case .Close:
            flags = {.Close}
        case .Open_Statement:
            if at_statement(sc, start) {
                flags = {.Open}
            }
        case .Close_Statement:
            if at_statement(sc, start) {
                flags = {.Close}
            }
        case .Operator:
        }
        emit(sc, start, end, .Keyword, flags)
        sc.prev_word = word
        return
    }
    if scope, ok := st.keywords[key]; ok {
        emit(sc, start, end, scope)
        sc.prev_word = word
        return
    }
    prev := sc.prev_word
    sc.prev_word = word
    if prev != "" && len(st.declares) > 0 {
        pkey := prev
        pbuf: [64]u8
        if st.case_insensitive && len(prev) <= len(pbuf) {
            for i in 0 ..< len(prev) {
                c := prev[i]
                pbuf[i] = c >= 'A' && c <= 'Z' ? c + 32 : c
            }
            pkey = string(pbuf[:len(prev)])
        }
        if scope, ok := st.declares[pkey]; ok {
            emit(sc, start, end, scope)
            return
        }
    }
    if st.calls {
        j := end
        for j < sc.seg_end && (src[j] == ' ' || src[j] == '\t') {
            j += 1
        }
        if strings.has_prefix(src[j:sc.seg_end], st.call_next) {
            emit(sc, start, end, .Function)
        }
    }
}
