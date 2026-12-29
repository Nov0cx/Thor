// `thor.syntax`: the token tree of the native grammar engines for plugins.
package plugin

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:text/match"
import "core:thread"
import "core:time"

import lua "vendor:lua/5.4"

import "../syntax"
import "../syntax/lexer"

@(private)
SYNTAX_TREE_MT :: "thor.syntax.tree"
@(private)
SYNTAX_NODE_MT :: "thor.syntax.node"

// The largest source thor.syntax.parse lexes on the frame.
SYNTAX_FRAME_MAX    :: 4 << 20
// How long a parse with a callback may take.
SYNTAX_ASYNC_BUDGET :: 30 * time.Second
// The bytes lexed between two looks at the clock.
@(private)
SYNTAX_LEX_STEP :: 256 << 10
// The nodes tree:find visits between two looks at the call budget.
@(private)
SYNTAX_FIND_STEP :: 256

@(private)
Syntax_Tree_Ud :: struct {
    tree: syntax.Tree,
    live: bool,
}

@(private)
Syntax_Node_Ud :: struct {
    node: i32,
}

// A thor.syntax.parse with a callback: on a worker thread, or on the main
// thread in slices for a grammar with a Lua hook (worker == nil).
@(private)
Syntax_Job :: struct {
    id:      u64,
    lang:    string,         // owned
    source:  string,         // owned
    grammar: ^lexer.Grammar, // borrowed; nil for the Odin engine
    indent:  bool,
    doc:     lexer.Doc,
    tokens:  []lexer.Doc_Token, // owned
    err:     string,            // static text; empty on success
    started: time.Tick,
    cancel:  bool, // set by the main thread
    done:    bool, // set by the worker
    worker:  ^thread.Thread,
    alloc:   runtime.Allocator,
}

@(private)
syntax_init :: proc(m: ^Manager) {
    m.syntax_jobs = make([dynamic]^Syntax_Job)
    m.syntax_pending = make(map[u64]Callback)
    install_syntax_tree_metatable(m.state)
    install_syntax_node_metatable(m.state)
}

@(private)
syntax_destroy :: proc(m: ^Manager) {
    syntax_jobs_stop(m, nil)
    delete(m.syntax_jobs)
    for _, cb in m.syntax_pending {
        unref(m, cb.ref)
    }
    delete(m.syntax_pending)
}

// Stops and frees the jobs that lex with `g`, or every job when `g` is nil.
@(private)
syntax_jobs_stop :: proc(m: ^Manager, g: ^lexer.Grammar) {
    for i := len(m.syntax_jobs) - 1; i >= 0; i -= 1 {
        job := m.syntax_jobs[i]
        if g != nil && job.grammar != g {
            continue
        }
        sync.atomic_store(&job.cancel, true)
        if job.worker != nil {
            thread.join(job.worker)
            thread.destroy(job.worker)
        }
        syntax_job_free(job)
        ordered_remove(&m.syntax_jobs, i)
    }
}

@(private)
syntax_job_free :: proc(job: ^Syntax_Job) {
    context.allocator = job.alloc
    lexer.doc_destroy(&job.doc)
    delete(job.tokens)
    delete(job.lang)
    delete(job.source)
    free(job)
}

@(private)
push_syntax_table :: proc(m: ^Manager, index: int, perms: Permissions) {
    L := m.state
    lua.createtable(L, 0, .Read in perms ? 3 : 2)
    push_closure(L, m, index, api_syntax_parse)
    lua.setfield(L, -2, "parse")
    push_closure(L, m, index, api_syntax_supports)
    lua.setfield(L, -2, "supports")
    if .Read in perms {
        push_closure(L, m, index, api_syntax_parse_active)
        lua.setfield(L, -2, "parse_active")
    }
}

// The language thor.syntax knows by `name`: its language name or grammar key,
// case ignored. Nil when no native engine serves it.
@(private)
syntax_language :: proc(m: ^Manager, name: string) -> ^Language {
    for &lang in m.languages {
        if lang.engine != .Lexer && lang.engine != .Odin {
            continue
        }
        if strings.equal_fold(lang.name, name) || strings.equal_fold(lang.grammar, name) {
            return &lang
        }
    }
    return nil
}

// The language the editor colors `path` with, or nil.
@(private)
buffer_language :: proc(m: ^Manager, path: string) -> ^Language {
    slash   := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
    idx, ok := m.by_ext[key_for_name(m, path[slash + 1:])]
    if !ok {
        return nil
    }
    return &m.languages[idx]
}

// thor.syntax.supports(language)
@(private)
api_syntax_supports :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, _ := caller(L)
    lua.pushboolean(L, b32(m != nil && lua.type(L, 1) == .STRING && syntax_language(m, string(lua.tostring(L, 1))) != nil))
    return 1
}

@(private)
push_fail :: proc(L: ^lua.State, message: string) -> c.int {
    lua.pushnil(L)
    push_string(L, message)
    return 2
}

// thor.syntax.parse(source, language[, fn]): the token tree of `source`. With
// `fn` it returns at once and `fn(tree, err)` runs on a later frame.
@(private)
api_syntax_parse :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, index := caller(L)
    if m == nil || lua.type(L, 1) != .STRING || lua.type(L, 2) != .STRING {
        return push_fail(L, "syntax.parse expects (source, language[, fn])")
    }
    context.allocator = m.allocator
    context.logger = m.logger
    source := string(lua.tostring(L, 1))
    name   := string(lua.tostring(L, 2))
    lang   := syntax_language(m, name)
    if lang == nil {
        return push_fail(L, fmt.tprintf("unknown language: %s", name))
    }
    g := lang.engine == .Lexer ? syntax.lexer_grammar(&m.highlighter, lang.grammar) : nil
    if lang.engine == .Lexer && g == nil {
        return push_fail(L, fmt.tprintf("unknown language: %s", name))
    }

    if lua.isfunction(L, 3) {
        m.syntax_next_id += 1
        job := new(Syntax_Job)
        job^ = Syntax_Job{
            id = m.syntax_next_id,
            lang = strings.clone(lang.grammar),
            source = strings.clone(source),
            grammar = g,
            indent = g != nil && g.indent_blocks,
            started = time.tick_now(),
            alloc = m.allocator,
        }
        if g != nil && lexer.grammar_has_hook(g) {
            lexer.doc_init(&job.doc, g, job.source)
            job.doc.hook = run_lexer_hook
            job.doc.hook_data = m
        } else {
            job.worker = thread.create_and_start_with_poly_data(job, syntax_worker)
            if job.worker == nil {
                syntax_job_free(job)
                return push_fail(L, "cannot start a worker thread")
            }
        }
        append(&m.syntax_jobs, job)
        lua.pushvalue(L, 3)
        m.syntax_pending[job.id] = Callback{index, int(lua.L_ref(L, lua.REGISTRYINDEX))}
        return 0
    }

    if len(source) > SYNTAX_FRAME_MAX {
        return push_fail(L, "source too large, use the callback form")
    }
    tokens: []lexer.Doc_Token
    if g == nil {
        ok: bool
        tokens, ok = syntax.odin_source_tokens(source, m.allocator, context.temp_allocator)
        if !ok {
            return push_fail(L, "parse failed")
        }
    } else {
        ok: bool
        tokens, ok = syntax_lex_budgeted(m, g, source)
        if !ok {
            m.budget_spent = true
            lua.pushstring(L, "plugin exceeded its time budget")
            lua.error(L)
            return 0
        }
    }
    push_syntax_tree(L, m, strings.clone(source), lang.grammar, tokens, g != nil && g.indent_blocks)
    return 1
}

// Lexes all of `source` on the calling thread, inside the running call's budget.
@(private)
syntax_lex_budgeted :: proc(m: ^Manager, g: ^lexer.Grammar, source: string) -> (tokens: []lexer.Doc_Token, ok: bool) {
    doc: lexer.Doc
    lexer.doc_init(&doc, g, source)
    defer lexer.doc_destroy(&doc)
    doc.hook = run_lexer_hook
    doc.hook_data = m
    for !lexer.doc_lex_until(&doc, source, lexer.doc_line_count(&doc), SYNTAX_LEX_STEP) {
        if time.tick_since(m.active_start) >= CALL_BUDGET {
            return nil, false
        }
    }
    return lexer.doc_tokens(&doc, 0, len(source), context.temp_allocator), true
}

@(private)
syntax_worker :: proc(job: ^Syntax_Job) {
    context.allocator = job.alloc
    defer sync.atomic_store(&job.done, true)
    if job.grammar == nil {
        tokens, ok := syntax.odin_source_tokens(job.source, job.alloc, job.alloc)
        if !ok {
            job.err = "parse failed"
            return
        }
        job.tokens = tokens
    } else {
        lexer.doc_init(&job.doc, job.grammar, job.source)
        for !lexer.doc_lex_until(&job.doc, job.source, lexer.doc_line_count(&job.doc), SYNTAX_LEX_STEP) {
            if sync.atomic_load(&job.cancel) {
                job.err = "parse cancelled"
                return
            }
            if time.tick_since(job.started) >= SYNTAX_ASYNC_BUDGET {
                job.err = "parse stopped after 30 s"
                return
            }
        }
        job.tokens = lexer.doc_tokens(&job.doc, 0, len(job.source), job.alloc)
    }
    if time.tick_since(job.started) >= SYNTAX_ASYNC_BUDGET {
        delete(job.tokens)
        job.tokens = nil
        job.err = "parse stopped after 30 s"
    }
}

// Lexes a hook grammar's job for one slice of the frame.
@(private)
syntax_step :: proc(job: ^Syntax_Job) {
    start := time.tick_now()
    for time.tick_since(start) < syntax.LEX_HOOK_SLICE {
        if lexer.doc_lex_until(&job.doc, job.source, lexer.doc_line_count(&job.doc), 64 << 10) {
            job.tokens = lexer.doc_tokens(&job.doc, 0, len(job.source), job.alloc)
            job.done = true
            return
        }
        if time.tick_since(job.started) >= SYNTAX_ASYNC_BUDGET {
            job.err = "parse stopped after 30 s"
            job.done = true
            return
        }
    }
}

// Advances the parses with a callback and runs the callbacks of the finished
// ones. Call once a frame, outside any plugin call.
manager_poll_syntax :: proc(m: ^Manager) {
    context.allocator = m.allocator
    for i := 0; i < len(m.syntax_jobs); {
        job := m.syntax_jobs[i]
        if job.worker == nil && !job.done {
            syntax_step(job)
        }
        if !sync.atomic_load(&job.done) {
            i += 1
            continue
        }
        ordered_remove(&m.syntax_jobs, i)
        if job.worker != nil {
            thread.join(job.worker)
            thread.destroy(job.worker)
        }
        syntax_deliver(m, job)
        syntax_job_free(job)
    }
}

// True while a parse with a callback runs.
manager_syntax_busy :: proc(m: ^Manager) -> bool {
    return len(m.syntax_jobs) > 0
}

@(private)
syntax_deliver :: proc(m: ^Manager, job: ^Syntax_Job) {
    cb, found := m.syntax_pending[job.id]
    if !found {
        return
    }
    delete_key(&m.syntax_pending, job.id)
    defer unref(m, cb.ref)
    L := m.state
    lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(cb.ref))
    if !lua.isfunction(L, -1) {
        lua.pop(L, 1)
        return
    }
    if job.err != "" {
        lua.pushnil(L)
        push_string(L, job.err)
    } else {
        push_syntax_tree(L, m, job.source, job.lang, job.tokens, job.indent)
        job.source = ""
        lua.pushnil(L)
    }
    call_guarded(m, L, cb.owner, 2, 0, "syntax callback")
}

// thor.syntax.parse_active(): the tree of the focused buffer, from the
// editor's own lexed state. Needs the read permission, and refuses a buffer
// thor.read refuses.
@(private)
api_syntax_parse_active :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, index := caller(L)
    if m == nil || m.active_path_proc == nil || m.read_proc == nil {
        return push_fail(L, "no active buffer")
    }
    context.allocator = m.allocator
    context.logger = m.logger
    path := m.active_path_proc(m.host)
    if path == "" {
        return push_fail(L, "no active buffer")
    }
    if _, inside := resolve_path(m, index, path); !inside {
        return push_fail(L, "the active buffer is outside the workspace")
    }
    lang := buffer_language(m, path)
    if lang == nil || (lang.engine != .Lexer && lang.engine != .Odin) {
        return push_fail(L, "the active buffer has no native grammar")
    }
    source, read := m.read_proc(m.host, path) // host-owned; taken over by the tree
    if !read {
        delete(source)
        return push_fail(L, "cannot read the active buffer")
    }
    tokens: []lexer.Doc_Token
    indent := false
    if lang.engine == .Odin {
        tokens = syntax.odin_buffer_tokens(&m.highlighter, path, source, context.temp_allocator)
    } else {
        tokens = syntax.lexer_buffer_tokens(&m.highlighter, path, source, lang.grammar, context.temp_allocator)
        if g := syntax.lexer_grammar(&m.highlighter, lang.grammar); g != nil {
            indent = g.indent_blocks
        }
    }
    push_syntax_tree(L, m, source, lang.grammar, tokens, indent)
    return 1
}

// Pushes a tree userdata built from `tokens`. Takes `source`, which must come from m.allocator.
@(private)
push_syntax_tree :: proc(L: ^lua.State, m: ^Manager, source, lang: string, tokens: []lexer.Doc_Token, indent: bool) {
    ud := cast(^Syntax_Tree_Ud)lua.newuserdatauv(L, size_of(Syntax_Tree_Ud), 0)
    ud^ = {}
    ud.tree = syntax.Tree{source = source, lang = strings.clone(lang, m.allocator), allocator = m.allocator}
    syntax.tree_build(&ud.tree, tokens, indent)
    ud.live = true
    lua.L_setmetatable(L, SYNTAX_TREE_MT)
}

@(private)
install_syntax_tree_metatable :: proc(L: ^lua.State) {
    if lua.L_newmetatable(L, SYNTAX_TREE_MT) == 0 {
        lua.pop(L, 1)
        return
    }
    mt := lua.gettop(L)
    lua.createtable(L, 0, 5)
    set_method(L, "root", syntax_tree_root)
    set_method(L, "language", syntax_tree_language)
    set_method(L, "source", syntax_tree_source)
    set_method(L, "tokens", syntax_tree_tokens)
    set_method(L, "find", syntax_tree_find)
    lua.setfield(L, mt, "__index")
    lua.pushcfunction(L, syntax_tree_gc)
    lua.setfield(L, mt, "__gc")
    lua.pushstring(L, "locked")
    lua.setfield(L, mt, "__metatable")
    lua.pop(L, 1)
}

// Adds a method to the table on top of the stack.
@(private)
set_method :: proc(L: ^lua.State, name: cstring, fn: lua.CFunction) {
    lua.pushcfunction(L, fn)
    lua.setfield(L, -2, name)
}

@(private)
syntax_tree_gc :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := cast(^Syntax_Tree_Ud)lua.L_checkudata(L, 1, SYNTAX_TREE_MT)
    if ud == nil || !ud.live {
        return 0
    }
    syntax.tree_destroy(&ud.tree)
    ud.live = false
    return 0
}

@(private)
tree_arg :: proc(L: ^lua.State) -> ^Syntax_Tree_Ud {
    ud := cast(^Syntax_Tree_Ud)lua.L_testudata(L, 1, SYNTAX_TREE_MT)
    if ud == nil || !ud.live {
        return nil
    }
    return ud
}

// tree:root()
@(private)
syntax_tree_root :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    if tree_arg(L) == nil {
        lua.pushnil(L)
        return 1
    }
    push_syntax_node(L, 1, 0)
    return 1
}

// tree:language()
@(private)
syntax_tree_language :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := tree_arg(L)
    if ud == nil {
        lua.pushnil(L)
        return 1
    }
    push_string(L, ud.tree.lang)
    return 1
}

// tree:source()
@(private)
syntax_tree_source :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := tree_arg(L)
    if ud == nil {
        lua.pushnil(L)
        return 1
    }
    push_string(L, ud.tree.source)
    return 1
}

// tree:tokens([first, last]): the token nodes that start on rows first ..= last (0-based).
@(private)
syntax_tree_tokens :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := tree_arg(L)
    lua.createtable(L, 0, 0)
    if ud == nil {
        return 1
    }
    t     := &ud.tree
    first := lua.isinteger(L, 2) ? int(lua.tointeger(L, 2)) : 0
    last  := lua.isinteger(L, 3) ? int(lua.tointeger(L, 3)) : max(int)
    array := lua.gettop(L)
    count := lua.Integer(0)
    for n, i in t.nodes {
        if n.kind != .Token {
            continue
        }
        row, _ := syntax.tree_point(t, n.start)
        if row < first {
            continue
        }
        if row > last {
            break
        }
        push_syntax_node(L, 1, i32(i))
        count += 1
        lua.rawseti(L, array, count)
    }
    return 1
}

// A tree:find filter. `inside` tests the ancestors.
@(private)
Syntax_Filter :: struct {
    type:     string,
    text:     string,
    has_line: bool,
    first:    int,
    last:     int,
    inside:   ^Syntax_Filter,
}

// Reads the filter table at `idx`. False with a message when it is malformed.
@(private)
read_syntax_filter :: proc(L: ^lua.State, idx: c.int, depth: int) -> (f: ^Syntax_Filter, err: string) {
    if !lua.istable(L, idx) {
        return nil, "a filter is a table"
    }
    if depth > 8 {
        return nil, "filter nests too deep"
    }
    abs := lua.absindex(L, idx)
    f = new(Syntax_Filter, context.temp_allocator)
    if lua.Type(lua.getfield(L, abs, "type")) == .STRING {
        f.type = strings.clone(string(lua.tostring(L, -1)), context.temp_allocator)
    }
    lua.pop(L, 1)
    if lua.Type(lua.getfield(L, abs, "text")) == .STRING {
        f.text = strings.clone(string(lua.tostring(L, -1)), context.temp_allocator)
        matcher := match.matcher_init("", f.text)
        _, _, _ = match.matcher_find(&matcher)
        if matcher.err != .OK && matcher.err != .Match_Invalid {
            lua.pop(L, 1)
            return nil, fmt.tprintf("malformed text pattern %q", f.text)
        }
    }
    lua.pop(L, 1)
    #partial switch lua.Type(lua.getfield(L, abs, "line")) {
    case .NUMBER:
        f.has_line = true
        f.first = int(lua.tointeger(L, -1))
        f.last = f.first
    case .TABLE:
        f.has_line = true
        lua.rawgeti(L, -1, 1)
        f.first = int(lua.tointeger(L, -1))
        lua.rawgeti(L, -2, 2)
        f.last = lua.isinteger(L, -1) ? int(lua.tointeger(L, -1)) : f.first
        lua.pop(L, 2)
    case .NIL:
    case:
        lua.pop(L, 1)
        return nil, "line is a row or {first, last}"
    }
    lua.pop(L, 1)
    if lua.Type(lua.getfield(L, abs, "inside")) != .NIL {
        inner, e := read_syntax_filter(L, -1, depth + 1)
        if e != "" {
            lua.pop(L, 1)
            return nil, e
        }
        f.inside = inner
    }
    lua.pop(L, 1)
    return f, ""
}

@(private)
syntax_filter_match :: proc(t: ^syntax.Tree, n: i32, f: ^Syntax_Filter) -> bool {
    node := t.nodes[n]
    if f.type != "" && syntax.tree_node_type(node) != f.type {
        return false
    }
    if f.has_line {
        sr, _ := syntax.tree_point(t, node.start)
        er, _ := syntax.tree_point(t, max(node.end - 1, node.start))
        if sr > f.last || er < f.first {
            return false
        }
    }
    if f.text != "" {
        matcher     := match.matcher_init(t.source[node.start:node.end], f.text)
        _, _, found := match.matcher_find(&matcher)
        if !found {
            return false
        }
    }
    if f.inside != nil {
        p := node.parent
        for p >= 0 && !syntax_filter_match(t, p, f.inside) {
            p = t.nodes[p].parent
        }
        if p < 0 {
            return false
        }
    }
    return true
}

// tree:find(filter): every node that matches, in source order. Filter keys:
// type, inside, text (a Lua pattern), line (a row or {first, last}, 0-based).
@(private)
syntax_tree_find :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := tree_arg(L)
    if ud == nil {
        return push_fail(L, "tree:find expects a tree")
    }
    m      := cast(^Manager)(^rawptr)(lua.getextraspace(L))^
    f, err := read_syntax_filter(L, 2, 0)
    if err != "" {
        return push_fail(L, err)
    }
    t := &ud.tree
    lua.createtable(L, 0, 0)
    array := lua.gettop(L)
    count := lua.Integer(0)
    for i in 0 ..< len(t.nodes) {
        if i % SYNTAX_FIND_STEP == SYNTAX_FIND_STEP - 1 && m != nil && time.tick_since(m.active_start) >= CALL_BUDGET {
            m.budget_spent = true
            lua.pushstring(L, "plugin exceeded its time budget")
            lua.error(L)
            return 0
        }
        if !syntax_filter_match(t, i32(i), f) {
            continue
        }
        push_syntax_node(L, 1, i32(i))
        count += 1
        lua.rawseti(L, array, count)
    }
    return 1
}

// Pushes node `n` of the tree userdata at `tree_index`, which the node keeps alive.
@(private)
push_syntax_node :: proc(L: ^lua.State, tree_index: c.int, n: i32) {
    if n < 0 {
        lua.pushnil(L)
        return
    }
    absolute := lua.absindex(L, tree_index)
    ud       := cast(^Syntax_Node_Ud)lua.newuserdatauv(L, size_of(Syntax_Node_Ud), 1)
    ud.node = n
    lua.L_setmetatable(L, SYNTAX_NODE_MT)
    lua.pushvalue(L, absolute)
    lua.setiuservalue(L, -2, 1)
}

// The node at `idx` and its tree. False when `idx` holds no node.
@(private)
syntax_node_at :: proc(L: ^lua.State, idx: c.int) -> (n: i32, t: ^syntax.Tree, ok: bool) {
    node := cast(^Syntax_Node_Ud)lua.L_testudata(L, idx, SYNTAX_NODE_MT)
    if node == nil {
        return -1, nil, false
    }
    lua.getiuservalue(L, idx, 1)
    tree := cast(^Syntax_Tree_Ud)lua.L_testudata(L, -1, SYNTAX_TREE_MT)
    lua.pop(L, 1)
    if tree == nil || !tree.live || int(node.node) >= len(tree.tree.nodes) {
        return -1, nil, false
    }
    return node.node, &tree.tree, true
}

// Pushes node `n` of the tree behind the node at stack index 1.
@(private)
push_related_syntax :: proc(L: ^lua.State, n: i32) -> c.int {
    lua.getiuservalue(L, 1, 1)
    tree_index := lua.gettop(L)
    push_syntax_node(L, tree_index, n)
    lua.remove(L, tree_index)
    return 1
}

@(private)
install_syntax_node_metatable :: proc(L: ^lua.State) {
    if lua.L_newmetatable(L, SYNTAX_NODE_MT) == 0 {
        lua.pop(L, 1)
        return
    }
    mt := lua.gettop(L)
    lua.createtable(L, 0, 12)
    set_method(L, "type", syntax_node_type)
    set_method(L, "text", syntax_node_text)
    set_method(L, "child", syntax_node_child)
    set_method(L, "child_count", syntax_node_child_count)
    set_method(L, "named_child", syntax_node_named_child)
    set_method(L, "named_child_count", syntax_node_named_child_count)
    set_method(L, "children", syntax_node_children)
    set_method(L, "named_children", syntax_node_named_children)
    set_method(L, "parent", syntax_node_parent)
    set_method(L, "next", syntax_node_next)
    set_method(L, "prev", syntax_node_prev)
    set_method(L, "descendant_at", syntax_node_descendant_at)
    lua.pushcclosure(L, syntax_node_index, 1)
    lua.setfield(L, mt, "__index")
    lua.pushcfunction(L, syntax_node_tostring)
    lua.setfield(L, mt, "__tostring")
    lua.pushcfunction(L, syntax_node_eq)
    lua.setfield(L, mt, "__eq")
    lua.pushstring(L, "locked")
    lua.setfield(L, mt, "__metatable")
    lua.pop(L, 1)
}

// Node `__index`: the offsets read as fields, the rest from the method table in upvalue 1.
@(private)
syntax_node_index :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    if lua.L_testudata(L, 1, SYNTAX_NODE_MT) == nil || lua.type(L, 2) != .STRING {
        lua.pushnil(L)
        return 1
    }
    key := string(lua.tostring(L, 2))
    switch key {
    case "start_byte", "end_byte", "start_row", "start_column", "end_row", "end_column", "named", "has_error":
    case:
        lua.pushvalue(L, 2)
        lua.rawget(L, upvalueindex(1))
        return 1
    }
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    node := t.nodes[n]
    switch key {
    case "start_byte":
        lua.pushinteger(L, lua.Integer(node.start))
    case "end_byte":
        lua.pushinteger(L, lua.Integer(node.end))
    case "start_row", "start_column":
        row, col := syntax.tree_point(t, node.start)
        lua.pushinteger(L, lua.Integer(key == "start_row" ? row : col))
    case "end_row", "end_column":
        row, col := syntax.tree_point(t, node.end)
        lua.pushinteger(L, lua.Integer(key == "end_row" ? row : col))
    case "named":
        lua.pushboolean(L, b32(node.named))
    case "has_error":
        lua.pushboolean(L, b32(node.has_error))
    }
    return 1
}

// node:type(): "source", "block", a scope name, or "text".
@(private)
syntax_node_type :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    push_string(L, syntax.tree_node_type(t.nodes[n]))
    return 1
}

@(private)
syntax_node_text :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushstring(L, "")
        return 1
    }
    push_string(L, t.source[t.nodes[n].start:t.nodes[n].end])
    return 1
}

// The child `i` (0-based) of node `n`, counting only named children when `named`.
@(private)
syntax_nth_child :: proc(t: ^syntax.Tree, n: i32, i: int, named: bool) -> i32 {
    if !named {
        return syntax.tree_child(t, n, i)
    }
    seen := 0
    for k in 0 ..< int(t.nodes[n].kid_count) {
        c := syntax.tree_child(t, n, k)
        if t.nodes[c].named {
            if seen == i {
                return c
            }
            seen += 1
        }
    }
    return -1
}

@(private)
syntax_child_count :: proc(t: ^syntax.Tree, n: i32, named: bool) -> int {
    if !named {
        return int(t.nodes[n].kid_count)
    }
    count := 0
    for k in 0 ..< int(t.nodes[n].kid_count) {
        if t.nodes[syntax.tree_child(t, n, k)].named {
            count += 1
        }
    }
    return count
}

@(private)
syntax_node_child :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, syntax_nth_child(t, n, int(lua.tointeger(L, 2)), false))
}

@(private)
syntax_node_named_child :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, syntax_nth_child(t, n, int(lua.tointeger(L, 2)), true))
}

@(private)
syntax_node_child_count :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    lua.pushinteger(L, ok ? lua.Integer(syntax_child_count(t, n, false)) : 0)
    return 1
}

@(private)
syntax_node_named_child_count :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    lua.pushinteger(L, ok ? lua.Integer(syntax_child_count(t, n, true)) : 0)
    return 1
}

@(private)
syntax_node_children :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    return push_syntax_children(L, false)
}

@(private)
syntax_node_named_children :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    return push_syntax_children(L, true)
}

@(private)
push_syntax_children :: proc(L: ^lua.State, named: bool) -> c.int {
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.createtable(L, 0, 0)
        return 1
    }
    lua.createtable(L, t.nodes[n].kid_count, 0)
    array := lua.gettop(L)
    lua.getiuservalue(L, 1, 1)
    tree_index := lua.gettop(L)
    count      := lua.Integer(0)
    for k in 0 ..< int(t.nodes[n].kid_count) {
        child := syntax.tree_child(t, n, k)
        if named && !t.nodes[child].named {
            continue
        }
        push_syntax_node(L, c.int(tree_index), child)
        count += 1
        lua.rawseti(L, array, count)
    }
    lua.pop(L, 1)
    return 1
}

@(private)
syntax_node_parent :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, t.nodes[n].parent)
}

// node:next([named]) / node:prev([named]): the sibling beside this node.
@(private)
syntax_node_next :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, syntax.tree_sibling(t, n, 1, bool(lua.toboolean(L, 2))))
}

@(private)
syntax_node_prev :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, syntax.tree_sibling(t, n, -1, bool(lua.toboolean(L, 2))))
}

// node:descendant_at(byte): the smallest named node under this one that covers `byte`.
@(private)
syntax_node_descendant_at :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushnil(L)
        return 1
    }
    return push_related_syntax(L, syntax.tree_descendant_at(t, n, int(lua.tointeger(L, 2))))
}

@(private)
syntax_node_tostring :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    n, t, ok := syntax_node_at(L, 1)
    if !ok {
        lua.pushstring(L, "<node>")
        return 1
    }
    node := t.nodes[n]
    push_string(L, fmt.tprintf("<%s %d..%d>", syntax.tree_node_type(node), node.start, node.end))
    return 1
}

@(private)
syntax_node_eq :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    a, ta, a_ok := syntax_node_at(L, 1)
    b, tb, b_ok := syntax_node_at(L, 2)
    lua.pushboolean(L, b32(a_ok && b_ok && ta == tb && a == b))
    return 1
}
