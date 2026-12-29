package lexer

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

// The deepest state stack; a deeper push is ignored.
MAX_DEPTH           :: 15
// The capture groups of a pattern.
MAX_CAPTURES        :: 16
// The capture cache of one grammar is cleared when it holds this many entries.
MAX_CACHED_CAPTURES :: 4096
// States and spans of one grammar; a frame byte holds either index.
MAX_STATES          :: 64
MAX_SPANS           :: 64

@(private)
FRAME_SPAN :: 64
@(private)
FRAME_INTERP :: 128

Token_Flag :: enum u8 {
    Open,       // opens a bracket node
    Close,      // closes a bracket node
    Error,      // a close with no open
    Span_Open,  // a span that goes on past this line
    Span_Close, // ends a span that began on an earlier line
    Branch_If,  // starts a conditional block: `#if`
    Branch_Else,
    Branch_End,
}
Token_Flags :: bit_set[Token_Flag; u8]

Token :: struct {
    start: u32,
    len:   u16, // a longer span is split
    scope: Scope,
    flags: Token_Flags,
}

// The checkpoint at a line start.
Line_State :: bit_field u64 {
    ctx:   u16 | 16, // state stack id
    depth: u16 | 16, // nested comment depth
    delim: u16 | 16, // raw fill, heredoc tag, hook state, or the embedded grammar's stack id
    embed: u16 | 16, // registry id of the embedded grammar, 0 for none
}

@(private)
Class :: enum u8 {
    Ident_First,
    Ident_Rest,
    Digit,
    Opener,
    Operator,
    Pattern,
    Space,
}
@(private)
Class_Set :: bit_set[Class; u8]

@(private)
Span_Kind :: enum u8 {
    String,
    Block_Comment,
    Raw,
    Heredoc,
}

@(private)
Span_Rule :: struct {
    kind:      Span_Kind,
    open:      string,   // owned; the raw start or the heredoc start
    close:     string,   // owned
    escape:    string,   // owned
    escapes:   []string, // owned
    skip:      u8,       // 0 for none
    multiline: bool,
    continues: bool,
    nested:    bool,
    scope:     Scope,
    interps:   [dynamic]int, // indexes into Grammar.interps
    fill:      [256]bool,
    mid:       string, // owned
    close_end: string, // owned
    strip:     string, // owned
    indent:    bool,
    trailing:  bool,
    tight:     bool,
    quotes:    string, // owned
}

@(private)
Interp_Rule :: struct {
    open:   string, // owned
    close:  string, // owned; "" takes one word
    lang:   string, // owned; "" for the grammar itself
    span:   int,
    format: string, // owned
    double: bool,
    before: string, // owned
    state:  int,    // the state that lexes the code
}

@(private)
Opener :: struct {
    text:  string, // borrowed from a span rule or the state
    span:  int,    // -1 for a line comment
    scope: Scope,
    word:  bool,
}

@(private)
Op_Kind :: enum u8 {
    Operator,
    Open,
    Close,
    Open_Statement,  // a bracket word that opens only at the start of a statement
    Close_Statement, // a bracket word that closes only at the start of a statement
}

@(private)
Op :: struct {
    text: string, // owned
    kind: Op_Kind,
}

@(private)
Pattern_Rule :: struct {
    scope:       Scope,
    captures:    []Scope, // owned
    push:        int,     // state index, -1 for none
    set:         int,
    pop:         bool,
    hook:        int,
    cap_nfa:     Dfa, // the capture automaton; nodes only
    cap_start:   i32, // -1 for a pattern with no captures
    lookahead:   bool,
    relex:       bool,
    not_keyword: int,
    open:        bool,
    close:       bool,
    back:        bool,
    force:       bool,
    branch:      Branch,
}

@(private)
State :: struct {
    name:             string, // owned
    class:            [256]Class_Set,
    unicode:          bool,
    keywords:         map[string]Scope, // keys owned
    case_insensitive: bool,
    numbers:          Number_Def,
    has_numbers:      bool,
    openers:          [256][dynamic]Opener, // longest first
    ops:              [256][dynamic]Op,     // longest first
    bracket_words:    map[string]Op_Kind,   // keys owned
    calls:            bool,
    call_next:        string,           // owned
    declares:         map[string]Scope, // keys owned
    indent_blocks:    bool,
    patterns:         Dfa,
    pattern_rules:    [dynamic]Pattern_Rule,
    line_dfa:         Dfa,
    line_rules:       [dynamic]Pattern_Rule,
    embed:            string, // owned
    until:            string, // owned
    eol:              bool,
    owned:            [dynamic]string, // opener texts of line comments
}

@(private)
Stack :: struct {
    n: u8,
    f: [MAX_DEPTH]u8,
}

// A compiled grammar. It holds no reference to the definition.
Grammar :: struct {
    name:          string, // owned
    states:        [dynamic]State,
    spans:         [dynamic]Span_Rule,
    interps:       [dynamic]Interp_Rule, // at most MAX_SPANS with a close
    has_hook:      bool,
    indent_blocks: bool,
    registry:      ^Registry, // borrowed; set by `registry_add`
    mutex:         sync.Mutex,
    stacks:        [dynamic]Stack,
    stack_ids:     map[Stack]u16,
    delims:        [dynamic]string, // owned
    delim_ids:     map[string]u16,
    depth_warned:  bool,
    allocator:     runtime.Allocator,
    cap_mutex:     sync.Mutex,
    cap_cache:     map[string]Capture_Entry, // keys owned: rule address, then the matched text
}

// The capture positions of a pattern rule over one matched text, by group; -1 when a group is unmatched.
Capture_Entry :: struct {
    pos:     [MAX_CAPTURES][2]i32,
    matched: bool,
}

Compile_Error :: struct {
    message: string, // owned
    offset:  int,    // byte offset in the pattern, 0 when not a pattern error
}

compile_error_destroy :: proc(e: Compile_Error) {
    delete(e.message)
}

// Compiles a definition. The grammar owns copies of every string it keeps.
compile :: proc(def: Grammar_Def) -> (g: ^Grammar, err: Maybe(Compile_Error)) {
    g = new(Grammar)
    g.name = strings.clone(def.name)
    g.states = make([dynamic]State)
    g.spans = make([dynamic]Span_Rule)
    g.interps = make([dynamic]Interp_Rule)
    g.stacks = make([dynamic]Stack)
    g.stack_ids = make(map[Stack]u16)
    g.delims = make([dynamic]string)
    g.delim_ids = make(map[string]u16)
    g.allocator = context.allocator
    g.cap_cache = make(map[string]Capture_Entry)
    // Stack id 0 is the main state alone, so a zero checkpoint is the file start.
    main_stack := Stack{n = 1}
    append(&g.stacks, main_stack)
    g.stack_ids[main_stack] = 0
    // Delimiter id 0 is the empty one.
    append(&g.delims, strings.clone(""))
    g.delim_ids[g.delims[0]] = 0

    defs := make([dynamic]State_Def, context.temp_allocator)
    main := def.main
    if main.name == "" {
        main.name = "main"
    }
    append(&defs, main)
    for s in def.states {
        if s.name == "" || s.name == "main" {
            grammar_destroy(g)
            return nil, Compile_Error{fmt.aprintf("a state needs a name other than %q", "main"), 0}
        }
        append(&defs, s)
    }
    if len(defs) > MAX_STATES {
        grammar_destroy(g)
        return nil, Compile_Error{fmt.aprintf("more than %d states", MAX_STATES), 0}
    }
    for d in defs {
        append(&g.states, State{name = strings.clone(d.name)})
    }
    for d, i in defs {
        src := d
        shared: bit_set[Span_Kind]
        if d.inherit && i > 0 {
            src = inherit_state(main, d)
            shared = shared_spans(d)
        }
        if e := compile_state(g, i, src, shared); e != nil {
            grammar_destroy(g)
            return nil, e
        }
    }
    g.indent_blocks = g.states[0].indent_blocks
    return g, nil
}

// A state that starts from the main state's primitives; its own lists replace them.
@(private)
inherit_state :: proc(main, d: State_Def) -> State_Def {
    out := main
    out.name = d.name
    out.embed = d.embed
    out.until = d.until
    out.eol = d.eol
    if d.ident.first != "" {
        out.ident = d.ident
    }
    if len(d.keywords) > 0 {
        out.keywords = d.keywords
    }
    if d.numbers != nil {
        out.numbers = d.numbers
    }
    if len(d.strings) > 0 {
        out.strings = d.strings
    }
    if len(d.raw) > 0 {
        out.raw = d.raw
    }
    if len(d.heredoc) > 0 {
        out.heredoc = d.heredoc
    }
    if len(d.comments.line) > 0 || len(d.comments.doc) > 0 || d.comments.block[0] != "" {
        out.comments = d.comments
    }
    if len(d.operators) > 0 {
        out.operators = d.operators
    }
    if d.calls != nil {
        out.calls = d.calls
    }
    if len(d.declares) > 0 {
        out.declares = d.declares
    }
    if len(d.brackets) > 0 {
        out.brackets = d.brackets
        out.statement = d.statement
    }
    if len(d.line_start) > 0 {
        out.line_start = d.line_start
    }
    // Patterns come first, so a state's own rules win over the inherited ones.
    pats := make([dynamic]Pattern_Def, context.temp_allocator)
    append(&pats, ..d.patterns)
    append(&pats, ..main.patterns)
    out.patterns = pats[:]
    return out
}

// The span kinds an inheriting state takes from the main state as they are.
@(private)
shared_spans :: proc(d: State_Def) -> (kinds: bit_set[Span_Kind]) {
    if len(d.strings) == 0 {
        kinds += {.String}
    }
    if len(d.raw) == 0 {
        kinds += {.Raw}
    }
    if len(d.heredoc) == 0 {
        kinds += {.Heredoc}
    }
    if len(d.comments.line) == 0 && len(d.comments.doc) == 0 && d.comments.block[0] == "" {
        kinds += {.Block_Comment}
    }
    return
}

@(private)
state_index :: proc(g: ^Grammar, name: string) -> int {
    if name == "" {
        return -1
    }
    for s, i in g.states {
        if s.name == name {
            return i
        }
    }
    return -1
}

// Parses class content ("a-zA-Z_", "^(") into a byte set.
@(private)
parse_class :: proc(s: string) -> (set: [256]bool) {
    body   := s
    negate := false
    if len(body) > 0 && body[0] == '^' {
        negate = true
        body = body[1:]
    }
    i := 0
    for i < len(body) {
        c := body[i]
        if c == '\\' && i + 1 < len(body) {
            i += 1
            c = body[i]
        }
        if i + 2 < len(body) && body[i + 1] == '-' {
            hi := body[i + 2]
            for b := int(c); b <= int(hi); b += 1 {
                set[b] = true
            }
            i += 3
            continue
        }
        set[c] = true
        i += 1
    }
    if negate {
        for &b in set {
            b = !b
        }
        set['\n'] = false
    }
    return
}

// Compiles the state `index`. The openers of the `shared` kinds are those of the main state,
// `.Block_Comment` standing for every comment, so the spans exist once.
@(private)
compile_state :: proc(g: ^Grammar, index: int, d: State_Def, shared: bit_set[Span_Kind]) -> Maybe(Compile_Error) {
    st := &g.states[index]
    d  := d
    if shared != {} {
        for list, b in g.states[0].openers {
            for o in list {
                if (o.span < 0 ? Span_Kind.Block_Comment : g.spans[o.span].kind) in shared {
                    append(&st.openers[b], o)
                }
            }
        }
        if .String in shared {
            d.strings = nil
        }
        if .Raw in shared {
            d.raw = nil
        }
        if .Heredoc in shared {
            d.heredoc = nil
        }
        if .Block_Comment in shared {
            d.comments = {}
        }
    }
    st.keywords = make(map[string]Scope)
    st.bracket_words = make(map[string]Op_Kind)
    st.declares = make(map[string]Scope)
    st.owned = make([dynamic]string)
    st.pattern_rules = make([dynamic]Pattern_Rule)
    st.line_rules = make([dynamic]Pattern_Rule)
    st.case_insensitive = d.case_insensitive
    st.indent_blocks = d.indent_blocks
    st.embed = strings.clone(d.embed)
    st.until = strings.clone(d.until)
    st.eol = d.eol && index > 0
    dfa_init(&st.patterns)
    dfa_init(&st.line_dfa)

    for b in 0 ..< 256 {
        switch u8(b) {
        case ' ', '\t', '\r', '\f', '\v':
            st.class[b] += {.Space}
        case '0' ..= '9':
            st.class[b] += {.Digit}
        }
    }
    first := d.ident.first != "" ? d.ident.first : "a-zA-Z_"
    rest  := d.ident.rest != "" ? d.ident.rest : "a-zA-Z0-9_"
    fs    := parse_class(first)
    rs    := parse_class(rest)
    for b in 0 ..< 256 {
        if fs[b] {
            st.class[b] += {.Ident_First}
        }
        if rs[b] {
            st.class[b] += {.Ident_Rest}
        }
    }
    st.unicode = d.ident.unicode
    if st.unicode {
        for b in 0x80 ..< 256 {
            st.class[b] += {.Ident_First, .Ident_Rest}
        }
    }

    for kw in d.keywords {
        if kw.scope == .None {
            return Compile_Error{fmt.aprintf("state %q: a keyword list needs a scope", d.name), 0}
        }
        for w in kw.words {
            word := d.case_insensitive ? strings.to_lower(w) : strings.clone(w)
            if word in st.keywords {
                delete(word)
                continue
            }
            st.keywords[word] = kw.scope
        }
    }

    if nd, ok := d.numbers.?; ok {
        st.numbers = nd
        st.has_numbers = true
    }

    for s in d.strings {
        if s.open == "" {
            return Compile_Error{fmt.aprintf("state %q: a string needs an opener", d.name), 0}
        }
        rule := Span_Rule{
            kind = .String,
            open = strings.clone(s.open),
            close = strings.clone(s.close != "" ? s.close : s.open),
            escape = strings.clone(s.escape),
            escapes = clone_strings(s.escapes),
            skip = len(s.skip) == 1 ? s.skip[0] : 0,
            multiline = s.multiline,
            nested = s.nested,
            continues = s.continues && len(s.escape) == 1,
            scope = s.scope != .None ? s.scope : .String,
        }
        k    := add_span(g, rule) or_return
        add_interps(g, k, s.interpolate, index) or_return
        add_opener(st, Opener{text = g.spans[k].open, span = k})
    }
    for r in d.raw {
        if r.start == "" || r.mid == "" && r.fill == "" {
            return Compile_Error{fmt.aprintf("state %q: a raw string needs start and mid", d.name), 0}
        }
        rule := Span_Rule{
            kind = .Raw,
            open = strings.clone(r.start),
            mid = strings.clone(r.mid),
            close = strings.clone(r.close_start),
            close_end = strings.clone(r.close_end),
            scope = r.scope != .None ? r.scope : .String,
            multiline = true,
        }
        if r.fill != "" {
            rule.fill = parse_class(r.fill)
        }
        k := add_span(g, rule) or_return
        add_opener(st, Opener{text = g.spans[k].open, span = k})
    }
    for h in d.heredoc {
        if h.start == "" {
            return Compile_Error{fmt.aprintf("state %q: a heredoc needs a start", d.name), 0}
        }
        rule := Span_Rule{
            kind = .Heredoc,
            open = strings.clone(h.start),
            quotes = strings.clone(h.quotes),
            strip = strings.clone(h.strip),
            indent = h.indent,
            trailing = h.trailing,
            tight = h.tight,
            scope = h.scope != .None ? h.scope : .String,
            multiline = true,
        }
        k    := add_span(g, rule) or_return
        add_interps(g, k, h.interpolate, index) or_return
        add_opener(st, Opener{text = g.spans[k].open, span = k})
    }
    for l in d.comments.line {
        if l == "" {
            continue
        }
        text := strings.clone(l)
        append(&st.owned, text)
        add_opener(st, Opener{text = text, span = -1, scope = .Comment, word = d.comments.word})
    }
    for l in d.comments.doc {
        if l == "" {
            continue
        }
        text := strings.clone(l)
        append(&st.owned, text)
        add_opener(st, Opener{text = text, span = -1, scope = .Doc, word = d.comments.word})
    }
    if d.comments.block[0] != "" {
        if d.comments.block[1] == "" {
            return Compile_Error{fmt.aprintf("state %q: a block comment needs a close", d.name), 0}
        }
        rule := Span_Rule{
            kind = .Block_Comment,
            open = strings.clone(d.comments.block[0]),
            close = strings.clone(d.comments.block[1]),
            nested = d.comments.nested,
            multiline = true,
            scope = .Comment,
        }
        k    := add_span(g, rule) or_return
        add_opener(st, Opener{text = g.spans[k].open, span = k})
    }

    for o in d.operators {
        if o != "" {
            add_op(st, o, .Operator)
        }
    }
    for pair in d.brackets {
        if pair[0] == "" || pair[1] == "" {
            return Compile_Error{fmt.aprintf("state %q: a bracket pair needs two texts", d.name), 0}
        }
        for text, side in pair {
            kind := side == 0 ? Op_Kind.Open : Op_Kind.Close
            if slice.contains(d.statement, text) {
                if !is_word_byte(text[0]) {
                    return Compile_Error{fmt.aprintf("state %q: statement bracket %q is not a word", d.name, text), 0}
                }
                kind = side == 0 ? .Open_Statement : .Close_Statement
            }
            if is_word_byte(text[0]) {
                key := d.case_insensitive ? strings.to_lower(text) : strings.clone(text)
                if key in st.bracket_words {
                    delete(key)
                } else {
                    st.bracket_words[key] = kind
                }
            } else {
                add_op(st, text, kind)
            }
        }
    }
    for word in d.statement {
        found := false
        for pair in d.brackets {
            found ||= pair[0] == word || pair[1] == word
        }
        if !found {
            return Compile_Error{fmt.aprintf("state %q: statement word %q is in no bracket pair", d.name, word), 0}
        }
    }

    if call, ok := d.calls.?; ok {
        st.calls = true
        st.call_next = strings.clone(call != "" ? call : "(")
    }
    for decl in d.declares {
        if decl.keyword == "" || decl.scope == .None {
            return Compile_Error{fmt.aprintf("state %q: a declares entry needs a keyword and a scope", d.name), 0}
        }
        key := d.case_insensitive ? strings.to_lower(decl.keyword) : strings.clone(decl.keyword)
        if key in st.declares {
            delete(key)
            continue
        }
        st.declares[key] = decl.scope
    }

    for p, i in d.patterns {
        rule := pattern_rule(g, d.name, p) or_return
        append(&st.pattern_rules, rule)
        if e := dfa_add(&st.patterns, p.match, i); e != nil {
            pe := e.?
            defer delete(pe.message)
            return Compile_Error{fmt.aprintf("state %q: %s", d.name, pe.message), pe.offset}
        }
    }
    for p, i in d.line_start {
        rule := pattern_rule(g, d.name, p) or_return
        append(&st.line_rules, rule)
        if e := dfa_add(&st.line_dfa, p.match, i); e != nil {
            pe := e.?
            defer delete(pe.message)
            return Compile_Error{fmt.aprintf("state %q: %s", d.name, pe.message), pe.offset}
        }
    }
    for b in 0 ..< 256 {
        if st.patterns.first[b] {
            st.class[b] += {.Pattern}
        }
    }
    for b in 0 ..< 256 {
        if len(st.openers[b]) > 0 {
            st.class[b] += {.Opener}
        }
        if len(st.ops[b]) > 0 {
            st.class[b] += {.Operator}
        }
        slice.sort_by(st.openers[b][:], proc(a, c: Opener) -> bool {
            return len(a.text) > len(c.text)
        })
        slice.sort_by(st.ops[b][:], proc(a, c: Op) -> bool {
            return len(a.text) > len(c.text)
        })
    }
    return nil
}

@(private)
pattern_rule :: proc(g: ^Grammar, state: string, p: Pattern_Def) -> (rule: Pattern_Rule, err: Maybe(Compile_Error)) {
    if p.match == "" {
        return {}, Compile_Error{fmt.aprintf("state %q: a pattern needs `match`", state), 0}
    }
    rule = Pattern_Rule{scope = p.scope, cap_start = -1, push = state_index(g, p.push), set = state_index(g, p.set), pop = p.pop, hook = p.hook}
    if p.push != "" && rule.push < 0 {
        return {}, Compile_Error{fmt.aprintf("state %q: unknown state %q in push", state, p.push), 0}
    }
    if p.set != "" && rule.set < 0 {
        return {}, Compile_Error{fmt.aprintf("state %q: unknown state %q in set", state, p.set), 0}
    }
    if p.hook >= 0 {
        g.has_hook = true
    }
    if p.lookahead && len(p.captures) == 0 {
        return {}, Compile_Error{fmt.aprintf("state %q: pattern %q: `lookahead` needs `captures`", state, p.match), 0}
    }
    if p.relex && len(p.captures) == 0 {
        return {}, Compile_Error{fmt.aprintf("state %q: pattern %q: `relex` needs `captures`", state, p.match), 0}
    }
    if p.not_keyword < 0 || p.not_keyword > len(p.captures) {
        return {}, Compile_Error{fmt.aprintf("state %q: pattern %q: `not_keyword` names no capture", state, p.match), 0}
    }
    if p.open && p.close {
        return {}, Compile_Error{fmt.aprintf("state %q: pattern %q: `open` and `close` together", state, p.match), 0}
    }
    if p.back && p.push == "" && p.set == "" && !p.pop {
        return {}, Compile_Error{fmt.aprintf("state %q: pattern %q: `back` needs `push`, `pop` or `set`", state, p.match), 0}
    }
    rule.back = p.back
    rule.force = p.force
    rule.branch = p.branch
    rule.lookahead = p.lookahead
    rule.open = p.open
    rule.close = p.close
    rule.relex = p.relex
    rule.not_keyword = p.not_keyword
    if len(p.captures) > 0 {
        nfa, start, cerr := capture_nfa(p.match)
        if e, failed := cerr.?; failed {
            defer delete(e.message)
            return {}, Compile_Error{fmt.aprintf("state %q: %s", state, e.message), e.offset}
        }
        rule.cap_nfa = nfa
        rule.cap_start = start
        rule.captures = slice.clone(p.captures)
    }
    return rule, nil
}

@(private)
add_span :: proc(g: ^Grammar, rule: Span_Rule) -> (int, Maybe(Compile_Error)) {
    if len(g.spans) >= MAX_SPANS {
        r := rule
        span_rule_destroy(&r)
        return -1, Compile_Error{fmt.aprintf("more than %d strings, comments, raw strings and heredocs", MAX_SPANS), 0}
    }
    append(&g.spans, rule)
    return len(g.spans) - 1, nil
}

@(private)
add_interps :: proc(g: ^Grammar, span: int, defs: []Interpolate_Def, state: int) -> Maybe(Compile_Error) {
    for d in defs {
        if d.open == "" {
            return Compile_Error{fmt.aprintf("an interpolation needs `open`"), 0}
        }
        if len(g.interps) >= MAX_SPANS {
            return Compile_Error{fmt.aprintf("more than %d interpolations", MAX_SPANS), 0}
        }
        lang := d.language == "self" ? "" : d.language
        append(
            &g.interps,
            Interp_Rule{
                open = strings.clone(d.open),
                close = strings.clone(d.close),
                lang = strings.clone(lang),
                span = span,
                format = strings.clone(d.format),
                double = d.double,
                before = strings.clone(d.before),
                state = state,
            },
        )
        // Longest opener first, so "${" wins over "$".
        list := &g.spans[span].interps
        append(list, len(g.interps) - 1)
        for i := len(list) - 1; i > 0 && len(g.interps[list[i]].open) > len(g.interps[list[i - 1]].open); i -= 1 {
            list[i], list[i - 1] = list[i - 1], list[i]
        }
    }
    return nil
}

@(private)
add_opener :: proc(st: ^State, o: Opener) {
    append(&st.openers[o.text[0]], o)
}

@(private)
add_op :: proc(st: ^State, text: string, kind: Op_Kind) {
    for &op in st.ops[text[0]] {
        if op.text == text {
            if kind != .Operator {
                op.kind = kind
            }
            return
        }
    }
    append(&st.ops[text[0]], Op{text = strings.clone(text), kind = kind})
}

@(private)
span_rule_destroy :: proc(r: ^Span_Rule) {
    delete(r.open)
    delete(r.close)
    delete(r.escape)
    for e in r.escapes {
        delete(e)
    }
    delete(r.escapes)
    delete(r.interps)
    delete(r.mid)
    delete(r.close_end)
    delete(r.quotes)
    delete(r.strip)
}

grammar_destroy :: proc(g: ^Grammar) {
    if g == nil {
        return
    }
    for &st in g.states {
        delete(st.name)
        for k in st.keywords {
            delete(k)
        }
        delete(st.keywords)
        for k in st.bracket_words {
            delete(k)
        }
        delete(st.bracket_words)
        for k in st.declares {
            delete(k)
        }
        delete(st.declares)
        delete(st.call_next)
        delete(st.embed)
        delete(st.until)
        for b in 0 ..< 256 {
            delete(st.openers[b])
            for op in st.ops[b] {
                delete(op.text)
            }
            delete(st.ops[b])
        }
        for s in st.owned {
            delete(s)
        }
        delete(st.owned)
        for &r in st.pattern_rules {
            pattern_rule_destroy(&r)
        }
        delete(st.pattern_rules)
        for &r in st.line_rules {
            pattern_rule_destroy(&r)
        }
        delete(st.line_rules)
        dfa_destroy(&st.patterns)
        dfa_destroy(&st.line_dfa)
    }
    delete(g.states)
    for &r in g.spans {
        span_rule_destroy(&r)
    }
    delete(g.spans)
    for r in g.interps {
        delete(r.open)
        delete(r.close)
        delete(r.lang)
        delete(r.format)
        delete(r.before)
    }
    delete(g.interps)
    delete(g.stacks)
    delete(g.stack_ids)
    for s in g.delims {
        delete(s)
    }
    delete(g.delims)
    delete(g.delim_ids)
    for k in g.cap_cache {
        delete(k, g.allocator)
    }
    delete(g.cap_cache)
    delete(g.name)
    free(g)
}

@(private)
pattern_rule_destroy :: proc(r: ^Pattern_Rule) {
    delete(r.captures)
    delete(r.cap_nfa.nodes)
    delete(r.cap_nfa.class_sets)
}

@(private)
clone_strings :: proc(list: []string) -> []string {
    if len(list) == 0 {
        return nil
    }
    out := make([]string, len(list))
    for s, i in list {
        out[i] = strings.clone(s)
    }
    return out
}

// The id of a state stack, made when new.
@(private)
stack_id :: proc(g: ^Grammar, s: Stack) -> u16 {
    sync.mutex_lock(&g.mutex)
    defer sync.mutex_unlock(&g.mutex)
    if id, ok := g.stack_ids[s]; ok {
        return id
    }
    if len(g.stacks) >= 0xFFFF {
        return 0
    }
    id := u16(len(g.stacks))
    append(&g.stacks, s)
    g.stack_ids[s] = id
    return id
}

@(private)
stack_of :: proc(g: ^Grammar, id: u16) -> Stack {
    sync.mutex_lock(&g.mutex)
    defer sync.mutex_unlock(&g.mutex)
    if int(id) < len(g.stacks) {
        return g.stacks[id]
    }
    return g.stacks[0]
}

// The id of a delimiter text, made when new.
@(private)
delim_id :: proc(g: ^Grammar, text: string) -> u16 {
    sync.mutex_lock(&g.mutex)
    defer sync.mutex_unlock(&g.mutex)
    if id, ok := g.delim_ids[text]; ok {
        return id
    }
    if len(g.delims) >= 0xFFFF {
        return 0
    }
    owned := strings.clone(text)
    id    := u16(len(g.delims))
    append(&g.delims, owned)
    g.delim_ids[owned] = id
    return id
}

@(private)
delim_text :: proc(g: ^Grammar, id: u16) -> string {
    sync.mutex_lock(&g.mutex)
    defer sync.mutex_unlock(&g.mutex)
    if int(id) < len(g.delims) {
        return g.delims[id]
    }
    return ""
}

// Grammars by name, for embedding. Ids start at 1.
Registry :: struct {
    grammars: [dynamic]^Grammar, // borrowed
    by_name:  map[string]u16,    // keys owned
}

registry_init :: proc(r: ^Registry) {
    r.grammars = make([dynamic]^Grammar)
    r.by_name = make(map[string]u16)
}

registry_destroy :: proc(r: ^Registry) {
    for k in r.by_name {
        delete(k)
    }
    delete(r.grammars)
    delete(r.by_name)
}

// Adds a grammar under `name`. A later grammar of the same name takes the id of the earlier one.
registry_add :: proc(r: ^Registry, name: string, g: ^Grammar) {
    g.registry = r
    if id, has := r.by_name[name]; has {
        r.grammars[id - 1] = g
        return
    }
    append(&r.grammars, g)
    r.by_name[strings.clone(name)] = u16(len(r.grammars))
}

registry_find :: proc(r: ^Registry, name: string) -> (^Grammar, u16) {
    if r == nil {
        return nil, 0
    }
    id, ok := r.by_name[name]
    if !ok {
        return nil, 0
    }
    return r.grammars[id - 1], id
}

@(private)
registry_get :: proc(r: ^Registry, id: u16) -> ^Grammar {
    if r == nil || id == 0 || int(id) > len(r.grammars) {
        return nil
    }
    return r.grammars[id - 1]
}

// True when a pattern of the grammar calls Lua, so it lexes on the main thread only.
grammar_has_hook :: proc(g: ^Grammar) -> bool {
    return g.has_hook
}
