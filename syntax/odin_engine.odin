package syntax

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import odinsyntax "../lang/odin/syntax"
import "../prof"
import "./lexer"

// Buffers whose Odin parse stays resident.
ODIN_SLOTS     :: 8
// The smallest buffer whose first parse runs on a worker thread.
ODIN_ASYNC_MIN :: 1 << 20

@(private)
Odin_Entry :: struct {
    path:  string,           // owned
    parse: odinsyntax.Parse, // owned; the tree holds its own copy of the text
    used:  u64,
}

@(private)
Odin_Job :: struct {
    path:   string, // owned
    source: string, // owned
    parse:  odinsyntax.Parse,
    ok:     bool,
    done:   bool, // set by the worker
    worker: ^thread.Thread,
    alloc:  runtime.Allocator,
}

// Resident odinsyntax parses, one per buffer.
Odin_Engine :: struct {
    entries: [dynamic]^Odin_Entry,
    jobs:    [dynamic]^Odin_Job,
    clock:   u64,
    alloc:   runtime.Allocator,
}

@(private)
odin_engine_init :: proc(e: ^Odin_Engine) {
    e.entries = make([dynamic]^Odin_Entry)
    e.jobs = make([dynamic]^Odin_Job)
    e.alloc = context.allocator
}

@(private)
odin_engine_destroy :: proc(e: ^Odin_Engine) {
    for job in e.jobs {
        thread.join(job.worker)
        thread.destroy(job.worker)
        odin_job_free(e, job)
    }
    delete(e.jobs)
    for entry in e.entries {
        odin_entry_free(e, entry)
    }
    delete(e.entries)
}

@(private)
odin_entry_free :: proc(e: ^Odin_Engine, entry: ^Odin_Entry) {
    odinsyntax.parse_destroy(&entry.parse, e.alloc)
    delete(entry.path)
    free(entry)
}

@(private)
odin_job_free :: proc(e: ^Odin_Engine, job: ^Odin_Job) {
    if job.ok {
        odinsyntax.parse_destroy(&job.parse, e.alloc)
    }
    delete(job.path)
    delete(job.source)
    free(job)
}

@(private)
odin_worker :: proc(job: ^Odin_Job) {
    prof.thread_scope("odin parse")
    parse, err := odinsyntax.parse(job.source, job.alloc)
    if err == nil {
        job.parse = parse
        job.ok = true
    }
    sync.atomic_store(&job.done, true)
}

@(private)
odin_poll :: proc(e: ^Odin_Engine) {
    for i := len(e.jobs) - 1; i >= 0; i -= 1 {
        job := e.jobs[i]
        if !sync.atomic_load(&job.done) {
            continue
        }
        unordered_remove(&e.jobs, i)
        thread.join(job.worker)
        thread.destroy(job.worker)
        if job.ok && odin_find(e, job.path) == nil {
            entry := odin_add(e, job.path)
            entry.parse = job.parse
            job.ok = false
        }
        odin_job_free(e, job)
    }
}

@(private)
odin_find :: proc(e: ^Odin_Engine, path: string) -> ^Odin_Entry {
    for entry in e.entries {
        if entry.path == path {
            return entry
        }
    }
    return nil
}

@(private)
odin_add :: proc(e: ^Odin_Engine, path: string) -> ^Odin_Entry {
    if len(e.entries) >= ODIN_SLOTS {
        oldest := 0
        for entry, i in e.entries {
            if entry.used < e.entries[oldest].used {
                oldest = i
            }
        }
        odin_entry_free(e, e.entries[oldest])
        ordered_remove(&e.entries, oldest)
    }
    e.clock += 1
    entry := new(Odin_Entry)
    entry.path = strings.clone(path)
    entry.used = e.clock
    append(&e.entries, entry)
    return entry
}

// True when the Odin engine can answer for the buffer at `path` without a whole
// first parse on the calling thread. Else that parse starts on a worker thread.
odin_ready :: proc(h: ^Highlighter, path, source: string) -> bool {
    e := &h.odin
    odin_poll(e)
    if path == "" || len(source) < ODIN_ASYNC_MIN || odin_find(e, path) != nil {
        return true
    }
    for job in e.jobs {
        if job.path == path {
            return false
        }
    }
    job := new(Odin_Job)
    job.path = strings.clone(path)
    job.source = strings.clone(source)
    job.alloc = e.alloc
    job.worker = thread.create_and_start_with_poly_data(job, odin_worker)
    if job.worker == nil {
        odin_job_free(e, job)
        return true
    }
    append(&e.jobs, job)
    return false
}

// The parse of `source` for the buffer at `path`, updated incrementally from the last one.
@(private)
odin_parse :: proc(e: ^Odin_Engine, path, source: string) -> ^Odin_Entry {
    entry := odin_find(e, path)
    if entry == nil {
        entry = odin_add(e, path)
    }
    e.clock += 1
    entry.used = e.clock
    if entry.parse.tree != nil && entry.parse.tree.text == source {
        return entry
    }
    next, _, err := odinsyntax.reparse(&entry.parse, source, e.alloc)
    if err != nil {
        return nil
    }
    entry.parse = next
    return entry
}

// The import names of a file: an alias, or the last segment of the path.
@(private)
odin_packages :: proc(root: ^odinsyntax.Syntax_Node) -> map[string]bool {
    out    := make(map[string]bool, allocator = context.temp_allocator)
    offset := root.offset
    for child in odinsyntax.green_children(root.green) {
        defer offset += odinsyntax.element_len(child)
        n, is_node := odinsyntax.element_node(child)
        if !is_node || n.kind != .Import_Decl {
            continue
        }
        decl  := odinsyntax.Syntax_Node{n, offset, root, root.tree}
        alias := ""
        path  := ""
        inner := decl.offset
        for c in odinsyntax.green_children(n) {
            defer inner += odinsyntax.element_len(c)
            if cn, ok := odinsyntax.element_node(c); ok && cn.kind == .Ident {
                alias = odinsyntax.node_text(odinsyntax.Syntax_Node{cn, inner, &decl, root.tree})
            } else if tok, is_tok := odinsyntax.element_token(c); is_tok && tok.kind == .String {
                path = root.tree.text[inner:inner + tok.len]
            }
        }
        if alias == "" && len(path) >= 2 {
            p := path[1:len(path) - 1]
            if i := strings.last_index_any(p, ":/"); i >= 0 {
                p = p[i + 1:]
            }
            alias = p
        }
        if alias != "" && alias != "_" {
            out[alias] = true
        }
    }
    return out
}

@(private)
ODIN_BUILTIN_TYPES := []string{
    "int",
    "uint",
    "i8",
    "i16",
    "i32",
    "i64",
    "i128",
    "u8",
    "u16",
    "u32",
    "u64",
    "u128",
    "uintptr",
    "f16",
    "f32",
    "f64",
    "complex32",
    "complex64",
    "complex128",
    "quaternion64",
    "quaternion128",
    "quaternion256",
    "bool",
    "b8",
    "b16",
    "b32",
    "b64",
    "rune",
    "string",
    "cstring",
    "string16",
    "cstring16",
    "rawptr",
    "typeid",
    "any",
    "byte",
    "i16le",
    "i32le",
    "i64le",
    "i128le",
    "u16le",
    "u32le",
    "u64le",
    "u128le",
    "i16be",
    "i32be",
    "i64be",
    "i128be",
    "u16be",
    "u32be",
    "u64be",
    "u128be",
    "f16le",
    "f32le",
    "f64le",
    "f16be",
    "f32be",
    "f64be",
}

@(private)
Odin_Walk :: struct {
    lo, hi:   u32,
    text:     string,
    packages: map[string]bool,
    out:      ^[dynamic]Span,
}

@(private)
odin_emit :: proc(w: ^Odin_Walk, start, end: u32, scope: string) {
    if scope == "" || end <= start {
        return
    }
    append(w.out, Span{start = int(start), end = int(end), capture = scope})
}

// The kind of the first node child of `n`, .None when it has none.
@(private)
first_node_kind :: proc(n: ^odinsyntax.Green_Node) -> odinsyntax.Syntax_Kind {
    for c in odinsyntax.green_children(n) {
        if cn, ok := odinsyntax.element_node(c); ok {
            return cn.kind
        }
    }
    return .None
}

// True when the child at `index` of `n` comes after a Colon token.
@(private)
after_colon :: proc(n: ^odinsyntax.Green_Node, index: int) -> bool {
    kids := odinsyntax.green_children(n)
    for i := index - 1; i >= 0; i -= 1 {
        if tok, ok := odinsyntax.element_token(kids[i]); ok && tok.kind == .Colon {
            return true
        }
    }
    return false
}

@(private)
TYPE_PARENTS :: odinsyntax.Kind_Set{
    .Distinct_Type,
    .Array_Type,
    .Dynamic_Array_Type,
    .Pointer_Type,
    .Multi_Pointer_Type,
    .Map_Type,
    .Matrix_Type,
    .Bit_Set_Type,
    .Poly_Type,
    .Typeid_Type,
    .Type_Assertion,
    .Ellipsis_Type,
    .Result_List,
    .Union_Type,
}

@(private)
TYPE_VALUES :: odinsyntax.Kind_Set{
    .Struct_Type,
    .Union_Type,
    .Enum_Type,
    .Bit_Set_Type,
    .Bit_Field_Type,
    .Distinct_Type,
    .Map_Type,
    .Matrix_Type,
    .Array_Type,
    .Dynamic_Array_Type,
    .Pointer_Type,
    .Multi_Pointer_Type,
    .Proc_Type,
    .Typeid_Type,
}

// The scope of the identifier node at `index` among the children of `parent`.
@(private)
odin_ident_scope :: proc(w: ^Odin_Walk, parent: ^odinsyntax.Syntax_Node, index: int, text: string) -> string {
    scope := odin_ident_scope_in(w, parent, index, text)
    if scope == "type" && slice.contains(ODIN_BUILTIN_TYPES, text) {
        return "type.builtin"
    }
    return scope
}

@(private)
odin_ident_scope_in :: proc(w: ^Odin_Walk, parent: ^odinsyntax.Syntax_Node, index: int, text: string) -> string {
    switch text {
    case "nil", "true", "false":
        return "constant.builtin"
    }
    p := parent.green
    #partial switch p.kind {
    case .Package_Decl, .Import_Decl, .Foreign_Import_Decl:
        return "namespace"
    case .Attribute:
        return "attribute"
    case .Enum_Type, .Implicit_Selector:
        return "constant"
    case .Call_Expr:
        if index == 0 {
            return "function"
        }
    case .Comp_Lit, .Cast_Expr:
        if first_node_kind(p) == .Ident && index <= 2 {
            return "type"
        }
    case .Selector_Expr, .Selector_Call_Expr:
        if index == 0 {
            if text in w.packages {
                return "namespace"
            }
        } else {
            gp := parent.parent
            if gp != nil && gp.green.kind == .Call_Expr && gp.offset == parent.offset {
                return "function"
            }
            if gp != nil && (gp.green.kind in TYPE_PARENTS || gp.green.kind == .Field && after_colon_of(gp, parent)) {
                return "type"
            }
            return "property"
        }
    case .Value_Decl:
        if after_colon(p, index) {
            return "type"
        }
    case .Field, .Bit_Field_Field:
        if after_colon(p, index) {
            return "type"
        }
        if gp := parent.parent; gp != nil && gp.green.kind == .Result_List {
            return "type"
        }
    case .Field_Value:
        if gp := parent.parent; gp != nil && gp.green.kind == .Enum_Type && index == 0 {
            return "constant"
        }
        if gp := parent.parent; gp != nil && gp.green.kind == .Attribute {
            return "attribute"
        }
    case .Name_List:
        gp := parent.parent
        if gp == nil {
            break
        }
        #partial switch gp.green.kind {
        case .Value_Decl:
            return odin_decl_scope(gp.green)
        case .Field:
            if ggp := gp.parent; ggp != nil && ggp.green.kind == .Param_List {
                return "parameter"
            }
            return "property"
        case .Bit_Field_Field:
            return "property"
        }
    case:
        if p.kind in TYPE_PARENTS {
            return "type"
        }
    }
    if slice.contains(ODIN_BUILTIN_TYPES, text) {
        return "type.builtin"
    }
    return ""
}

// True when node `child` sits after a Colon among the children of `parent`.
@(private)
after_colon_of :: proc(parent: ^odinsyntax.Syntax_Node, child: ^odinsyntax.Syntax_Node) -> bool {
    offset := parent.offset
    seen   := false
    for c in odinsyntax.green_children(parent.green) {
        if tok, ok := odinsyntax.element_token(c); ok && tok.kind == .Colon {
            seen = true
        }
        if offset == child.offset {
            if _, is_node := odinsyntax.element_node(c); is_node {
                return seen
            }
        }
        offset += odinsyntax.element_len(c)
    }
    return false
}

// The scope of a declared name: a procedure, a type, a constant or nothing.
@(private)
odin_decl_scope :: proc(decl: ^odinsyntax.Green_Node) -> string {
    colons := 0
    for c in odinsyntax.green_children(decl) {
        if tok, ok := odinsyntax.element_token(c); ok && tok.kind == .Colon {
            colons += 1
        }
        n, is_node := odinsyntax.element_node(c)
        if !is_node || n.kind != .Expr_List {
            continue
        }
        value := first_node_kind(n)
        #partial switch value {
        case .Proc_Lit, .Proc_Group:
            return "function"
        case .Literal:
            return colons >= 2 ? "constant" : ""
        }
        if value in TYPE_VALUES {
            return "type"
        }
        if colons >= 2 && value == .Tag_Expr {
            return ""
        }
    }
    return ""
}

@(private)
odin_token_scope :: proc(kind: odinsyntax.Token_Kind) -> string {
    #partial switch kind {
    case .Line_Comment, .Block_Comment:
        return "comment"
    case .Integer, .Float, .Imag:
        return "number"
    case .Rune:
        return "character"
    case .String:
        return "string"
    case .File_Tag:
        return "preproc"
    case .Context:
        return "constant.builtin"
    case .Error:
        return "invalid"
    case .Open_Paren, .Close_Paren, .Open_Bracket, .Close_Bracket, .Open_Brace, .Close_Brace, .Colon, .Semicolon, .Period, .Comma:
        return "punctuation"
    case .Whitespace, .Newline, .Line_Continuation, .Bom, .EOF, .Ident:
        return ""
    }
    if kind >= odinsyntax.FIRST_KEYWORD && kind <= odinsyntax.LAST_KEYWORD {
        return "keyword"
    }
    return "operator"
}

// Emits a string token with its escapes split out.
@(private)
odin_string :: proc(w: ^Odin_Walk, start, end: u32, scope: string) {
    text := w.text[start:end]
    if len(text) == 0 || text[0] == '`' {
        odin_emit(w, start, end, scope)
        return
    }
    piece := start
    i     := u32(0)
    for i < u32(len(text)) {
        if text[i] != '\\' || i + 1 >= u32(len(text)) {
            i += 1
            continue
        }
        at := start + i
        odin_emit(w, piece, at, scope)
        n := u32(2)
        switch text[i + 1] {
        case 'x':
            n = 4
        case 'u':
            n = 6
        case 'U':
            n = 10
        case '0' ..= '7':
            n = 4
        }
        n = min(n, u32(len(text)) - i)
        odin_emit(w, at, at + n, "escape")
        i += n
        piece = start + i
    }
    odin_emit(w, piece, end, scope)
}

@(private)
odin_walk :: proc(w: ^Odin_Walk, node: ^odinsyntax.Syntax_Node) {
    offset := node.offset
    for child, index in odinsyntax.green_children(node.green) {
        start := offset
        end   := offset + odinsyntax.element_len(child)
        offset = end
        if end <= w.lo || start >= w.hi {
            if start >= w.hi {
                return
            }
            continue
        }
        if n, is_node := odinsyntax.element_node(child); is_node {
            sub := odinsyntax.Syntax_Node{n, start, node, node.tree}
            if n.kind == .Ident {
                text  := w.text[start:end]
                scope := odin_ident_scope(w, node, index, text)
                if scope == "" && slice.contains(ODIN_BUILTIN_TYPES, text) {
                    scope = "type.builtin"
                }
                odin_emit(w, start, end, scope)
                continue
            }
            if n.kind == .Directive {
                odin_emit(w, start, end, "preproc")
                continue
            }
            odin_walk(w, &sub)
            continue
        }
        tok, _ := odinsyntax.element_token(child)
        scope  := odin_token_scope(tok.kind)
        if node.green.kind == .Attribute && tok.kind == .At {
            scope = "attribute"
        } else if tok.kind == .Ident && node.green.kind == .Directive {
            scope = "preproc"
        }
        if tok.kind == .String || tok.kind == .Rune {
            odin_string(w, start, end, scope)
        } else {
            odin_emit(w, start, end, scope)
        }
    }
}

// Spans of the Odin tokens that intersect [lo, hi), tagged with scope names.
// An empty `path` parses `source` alone and keeps nothing.
odin_highlight_range :: proc(h: ^Highlighter, path, source: string, lo, hi: int, allocator := context.allocator) -> []Span {
    parse: ^odinsyntax.Parse
    alone: odinsyntax.Parse
    if path == "" {
        err: runtime.Allocator_Error
        alone, err = odinsyntax.parse(source, h.odin.alloc)
        if err != nil {
            return nil
        }
        parse = &alone
    } else {
        entry := odin_parse(&h.odin, path, source)
        if entry == nil {
            return nil
        }
        parse = &entry.parse
    }
    defer if path == "" {
        odinsyntax.parse_destroy(&alone, h.odin.alloc)
    }
    out  := make([dynamic]Span, allocator)
    root := odinsyntax.node_root(parse.tree)
    w    := Odin_Walk{
        lo = u32(clamp(lo, 0, len(source))),
        hi = u32(clamp(hi, 0, len(source))),
        text = parse.tree.text,
        packages = odin_packages(&root),
        out = &out,
    }
    odin_walk(&w, &root)
    return out[:]
}

// Foldable line ranges: each node or block comment over more than one line, the widest per start line.
odin_fold_ranges :: proc(h: ^Highlighter, path, source: string, allocator := context.allocator) -> []Fold_Range {
    entry := odin_parse(&h.odin, path, source)
    if entry == nil {
        return nil
    }
    text   := entry.parse.tree.text
    starts := make([dynamic]u32, 0, 1024, context.temp_allocator)
    append(&starts, 0)
    for i in 0 ..< len(text) {
        if text[i] == '\n' {
            append(&starts, u32(i + 1))
        }
    }
    line_of :: proc(starts: []u32, offset: u32) -> int {
        i, found := slice.binary_search(starts, offset)
        return found ? i : max(i - 1, 0)
    }
    ends := make(map[int]int, allocator = context.temp_allocator)
    Item :: struct {
        node:   ^odinsyntax.Green_Node,
        offset: u32,
        root:   bool,
    }
    stack := make([dynamic]Item, 0, 64, context.temp_allocator)
    append(&stack, Item{entry.parse.tree.root, 0, true})
    for len(stack) > 0 {
        it     := pop(&stack)
        offset := it.offset
        for c in odinsyntax.green_children(it.node) {
            start := offset
            end   := offset + odinsyntax.element_len(c)
            offset = end
            if end <= start {
                continue
            }
            sl := line_of(starts[:], start)
            el := line_of(starts[:], end - 1)
            if el <= sl {
                continue
            }
            if n, is_node := odinsyntax.element_node(c); is_node {
                append(&stack, Item{n, start, false})
            } else if tok, _ := odinsyntax.element_token(c); tok.kind != .Block_Comment {
                continue
            }
            if cur, has := ends[sl]; !has || el > cur {
                ends[sl] = el
            }
        }
    }
    out := make([dynamic]Fold_Range, 0, len(ends), allocator)
    for s, e in ends {
        append(&out, Fold_Range{s, e})
    }
    slice.sort_by(out[:], proc(a, b: Fold_Range) -> bool {
        return a.start_line < b.start_line
    })
    return out[:]
}

// The tokens of the buffer at `path` with their scopes, the brackets flagged Open and Close.
odin_buffer_tokens :: proc(h: ^Highlighter, path, source: string, allocator := context.allocator) -> []lexer.Doc_Token {
    entry := odin_parse(&h.odin, path, source)
    if entry == nil {
        return nil
    }
    return odin_parse_tokens(&entry.parse, allocator)
}

// The tokens of `source`, parsed alone with `alloc`. Safe on a worker thread.
odin_source_tokens :: proc(source: string, alloc: runtime.Allocator, allocator := context.allocator) -> (tokens: []lexer.Doc_Token, ok: bool) {
    parse, err := odinsyntax.parse(source, alloc)
    if err != nil {
        return nil, false
    }
    defer odinsyntax.parse_destroy(&parse, alloc)
    return odin_parse_tokens(&parse, allocator), true
}

@(private)
odin_parse_tokens :: proc(parse: ^odinsyntax.Parse, allocator: runtime.Allocator) -> []lexer.Doc_Token {
    text  := parse.tree.text
    spans := make([dynamic]Span, context.temp_allocator)
    root  := odinsyntax.node_root(parse.tree)
    w     := Odin_Walk{lo = 0, hi = u32(len(text)), text = text, packages = odin_packages(&root), out = &spans}
    odin_walk(&w, &root)
    out := make([dynamic]lexer.Doc_Token, 0, len(spans) + len(spans) / 2, allocator)
    si  := 0
    odin_leaves(parse.tree.root, 0, spans[:], &si, &out)
    return out[:]
}

@(private)
odin_leaves :: proc(n: ^odinsyntax.Green_Node, offset: u32, spans: []Span, si: ^int, out: ^[dynamic]lexer.Doc_Token) {
    off := offset
    for c in odinsyntax.green_children(n) {
        start := int(off)
        end   := int(off + odinsyntax.element_len(c))
        off += odinsyntax.element_len(c)
        if sub, is_node := odinsyntax.element_node(c); is_node {
            odin_leaves(sub, u32(start), spans, si, out)
            continue
        }
        tok, _ := odinsyntax.element_token(c)
        flags: lexer.Token_Flags
        #partial switch tok.kind {
        case .Whitespace, .Newline, .Line_Continuation, .Bom, .EOF:
            continue
        case .Open_Paren, .Open_Bracket, .Open_Brace:
            flags = {.Open}
        case .Close_Paren, .Close_Bracket, .Close_Brace:
            flags = {.Close}
        }
        if end <= start {
            continue
        }
        for si^ < len(spans) && spans[si^].end <= start {
            si^ += 1
        }
        pos := start
        for si^ < len(spans) && spans[si^].start < end {
            sp       := spans[si^]
            scope, _ := lexer.scope_from_name(capture_head(sp.capture))
            pos = min(sp.end, end)
            append(out, lexer.Doc_Token{start = max(sp.start, start), end = pos, scope = scope, flags = flags})
            if sp.end > end {
                break
            }
            si^ += 1
        }
        if pos < end && flags != {} {
            append(out, lexer.Doc_Token{start = pos, end = end, scope = .Punctuation, flags = flags})
        }
    }
}
