package plugin

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"

import lua "vendor:lua/5.4"

import "../syntax"
import "../syntax/lexer"

LEXER_MT :: "thor.lexer"

// A compiled grammar a plugin holds until `register_language` takes it.
@(private)
Lexer_Handle :: struct {
    grammar: ^lexer.Grammar, // owned until taken; nil after
    m:       ^Manager,       // borrowed
}

// A pattern hook: the Lua function and whether a failure turned it off.
@(private)
Lexer_Hook :: struct {
    cb:       Callback,
    disabled: bool,
}

@(private)
lexer_init :: proc(m: ^Manager) {
    m.lexer_hooks = make([dynamic]Lexer_Hook)
    syntax.set_lexer_hook(&m.highlighter, run_lexer_hook, m)
    L := m.state
    if lua.L_newmetatable(L, LEXER_MT) == 0 {
        lua.pop(L, 1)
        return
    }
    mt := lua.gettop(L)
    lua.pushcfunction(L, lexer_gc)
    lua.setfield(L, mt, "__gc")
    lua.pushstring(L, "locked")
    lua.setfield(L, mt, "__metatable")
    lua.pop(L, 1)
}

@(private)
lexer_destroy :: proc(m: ^Manager) {
    for &h in m.lexer_hooks {
        release(m, &h.cb)
    }
    delete(m.lexer_hooks)
}

@(private)
lexer_gc :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    ud := cast(^Lexer_Handle)lua.L_checkudata(L, 1, LEXER_MT)
    if ud == nil || ud.grammar == nil {
        return 0
    }
    context.allocator = ud.m.allocator
    lexer.grammar_destroy(ud.grammar)
    ud.grammar = nil
    return 0
}

// Takes the compiled grammar out of a `thor.lexer` handle at stack index `idx`.
@(private)
take_lexer :: proc(L: ^lua.State, idx: c.int) -> ^lexer.Grammar {
    ud := cast(^Lexer_Handle)lua.L_testudata(L, idx, LEXER_MT)
    if ud == nil {
        return nil
    }
    g := ud.grammar
    ud.grammar = nil
    return g
}

// The table reader of one `thor.lexer` call. The first error stops the read.
@(private)
Lexer_Reader :: struct {
    m:       ^Manager,
    index:   int,
    L:       ^lua.State,
    err:     string, // in err_buf
    err_buf: [256]u8,
}

@(private)
reader_fail :: proc(r: ^Lexer_Reader, format: string, args: ..any) {
    if r.err == "" {
        r.err = fmt.bprintf(r.err_buf[:], format, ..args)
    }
}

// Pushes t[key] with no metamethod.
@(private)
get :: proc(L: ^lua.State, t: c.int, key: cstring) {
    lua.pushstring(L, key)
    lua.rawget(L, t)
}

@(private)
get_string :: proc(L: ^lua.State, t: c.int, key: cstring) -> string {
    get(L, t, key)
    defer lua.pop(L, 1)
    if lua.type(L, -1) == .STRING {
        return strings.clone(string(lua.tostring(L, -1)), context.temp_allocator)
    }
    return ""
}

@(private)
get_bool :: proc(L: ^lua.State, t: c.int, key: cstring) -> bool {
    get(L, t, key)
    defer lua.pop(L, 1)
    return bool(lua.toboolean(L, -1))
}

@(private)
get_int :: proc(L: ^lua.State, t: c.int, key: cstring) -> int {
    get(L, t, key)
    defer lua.pop(L, 1)
    if lua.isinteger(L, -1) {
        return int(lua.tointeger(L, -1))
    }
    return 0
}

@(private)
read_scope :: proc(r: ^Lexer_Reader, name, what: string) -> lexer.Scope {
    if name == "" {
        return .None
    }
    s, ok := lexer.scope_from_name(name)
    if !ok {
        reader_fail(r, "%s: unknown scope %q", what, name)
    }
    return s
}

// A string or a list of strings at the top of the stack.
@(private)
read_strings :: proc(r: ^Lexer_Reader) -> []string {
    L   := r.L
    out := make([dynamic]string, context.temp_allocator)
    if lua.type(L, -1) == .STRING {
        append(&out, strings.clone(string(lua.tostring(L, -1)), context.temp_allocator))
        return out[:]
    }
    if !lua.istable(L, -1) {
        return nil
    }
    t := lua.gettop(L)
    for i in 1 ..= list_len(L, t) {
        lua.rawgeti(L, t, i)
        if lua.type(L, -1) == .STRING {
            append(&out, strings.clone(string(lua.tostring(L, -1)), context.temp_allocator))
        }
        lua.pop(L, 1)
    }
    return out[:]
}

@(private)
field_strings :: proc(r: ^Lexer_Reader, t: c.int, key: cstring) -> []string {
    get(r.L, t, key)
    defer lua.pop(r.L, 1)
    return read_strings(r)
}

@(private)
read_interps :: proc(r: ^Lexer_Reader, t: c.int) -> []lexer.Interpolate_Def {
    L := r.L
    get(L, t, "interpolate")
    defer lua.pop(L, 1)
    if !lua.istable(L, -1) {
        return nil
    }
    it  := lua.gettop(L)
    out := make([dynamic]lexer.Interpolate_Def, context.temp_allocator)
    one :: proc(r: ^Lexer_Reader, t: c.int) -> lexer.Interpolate_Def {
        return {
            open = get_string(r.L, t, "open"),
            close = get_string(r.L, t, "close"),
            language = get_string(r.L, t, "language"),
            format = get_string(r.L, t, "format"),
            double = get_bool(r.L, t, "double"),
            before = get_string(r.L, t, "before"),
        }
    }
    // A single { open, close } or a list of them.
    get(L, it, "open")
    single := lua.type(L, -1) == .STRING
    lua.pop(L, 1)
    if single {
        append(&out, one(r, it))
        return out[:]
    }
    for i in 1 ..= list_len(L, it) {
        lua.rawgeti(L, it, i)
        if lua.istable(L, -1) {
            append(&out, one(r, lua.gettop(L)))
        }
        lua.pop(L, 1)
    }
    return out[:]
}

// Calls `each` for every table in the list t[key].
@(private)
each_entry :: proc(r: ^Lexer_Reader, t: c.int, key: cstring, each: proc(r: ^Lexer_Reader, e: c.int, out: rawptr), out: rawptr) {
    L := r.L
    get(L, t, key)
    defer lua.pop(L, 1)
    if !lua.istable(L, -1) {
        return
    }
    list := lua.gettop(L)
    for i in 1 ..= list_len(L, list) {
        lua.rawgeti(L, list, i)
        if lua.istable(L, -1) {
            each(r, lua.gettop(L), out)
        }
        lua.pop(L, 1)
    }
}

@(private)
read_pattern :: proc(r: ^Lexer_Reader, e: c.int, out: rawptr) {
    L    := r.L
    list := cast(^[dynamic]lexer.Pattern_Def)out
    p    := lexer.Pattern_Def{
        match = get_string(L, e, "match"),
        push = get_string(L, e, "push"),
        set = get_string(L, e, "set"),
        pop = get_bool(L, e, "pop"),
        lookahead = get_bool(L, e, "lookahead"),
        open = get_bool(L, e, "open"),
        close = get_bool(L, e, "close"),
        back = get_bool(L, e, "back"),
        force = get_bool(L, e, "force"),
        relex = get_bool(L, e, "relex"),
        not_keyword = get_int(L, e, "not_keyword"),
        hook = -1,
    }
    p.scope = read_scope(r, get_string(L, e, "scope"), "pattern")
    switch branch := get_string(L, e, "branch"); branch {
    case "":
    case "if":
        p.branch = .If
    case "else":
        p.branch = .Else
    case "end":
        p.branch = .End
    case:
        reader_fail(r, "pattern %q: branch is \"if\", \"else\" or \"end\", not %q", p.match, branch)
    }
    get(L, e, "captures")
    if lua.istable(L, -1) {
        ct   := lua.gettop(L)
        caps := make([dynamic]lexer.Scope, context.temp_allocator)
        for i in 1 ..= list_len(L, ct) {
            lua.rawgeti(L, ct, i)
            name := lua.type(L, -1) == .STRING ? string(lua.tostring(L, -1)) : ""
            append(&caps, read_scope(r, name, "capture"))
            lua.pop(L, 1)
        }
        p.captures = caps[:]
    }
    lua.pop(L, 1)
    get(L, e, "hook")
    if lua.isfunction(L, -1) {
        append(&r.m.lexer_hooks, Lexer_Hook{cb = Callback{r.index, int(lua.L_ref(L, lua.REGISTRYINDEX))}})
        p.hook = len(r.m.lexer_hooks) - 1
    } else {
        lua.pop(L, 1)
    }
    append(list, p)
}

@(private)
read_string_def :: proc(r: ^Lexer_Reader, e: c.int, out: rawptr) {
    L    := r.L
    list := cast(^[dynamic]lexer.String_Def)out
    s    := lexer.String_Def{
        open = get_string(L, e, "open"),
        close = get_string(L, e, "close"),
        escape = get_string(L, e, "escape"),
        skip = get_string(L, e, "skip"),
        escapes = field_strings(r, e, "escapes"),
        multiline = get_bool(L, e, "multiline"),
        nested = get_bool(L, e, "nested"),
        continues = get_bool(L, e, "continues"),
    }
    if s.open == "" {
        lua.rawgeti(L, e, 1)
        if lua.type(L, -1) == .STRING {
            s.open = strings.clone(string(lua.tostring(L, -1)), context.temp_allocator)
        }
        lua.pop(L, 1)
    }
    s.scope = read_scope(r, get_string(L, e, "scope"), "string")
    s.interpolate = read_interps(r, e)
    append(list, s)
}

@(private)
read_raw :: proc(r: ^Lexer_Reader, e: c.int, out: rawptr) {
    L    := r.L
    list := cast(^[dynamic]lexer.Raw_Def)out
    d    := lexer.Raw_Def{
        start = get_string(L, e, "start"),
        fill = get_string(L, e, "fill"),
        mid = get_string(L, e, "mid"),
        close_start = get_string(L, e, "close_start"),
        close_end = get_string(L, e, "close_end"),
    }
    d.scope = read_scope(r, get_string(L, e, "scope"), "raw")
    append(list, d)
}

@(private)
read_heredoc :: proc(r: ^Lexer_Reader, e: c.int, out: rawptr) {
    L    := r.L
    list := cast(^[dynamic]lexer.Heredoc_Def)out
    d    := lexer.Heredoc_Def{
        start = get_string(L, e, "start"),
        strip = get_string(L, e, "strip"),
        quotes = get_string(L, e, "quotes"),
        indent = get_bool(L, e, "indent"),
        trailing = get_bool(L, e, "trailing"),
        tight = get_bool(L, e, "tight"),
    }
    d.scope = read_scope(r, get_string(L, e, "scope"), "heredoc")
    d.interpolate = read_interps(r, e)
    append(list, d)
}

@(private)
read_state :: proc(r: ^Lexer_Reader, t: c.int, name: string) -> lexer.State_Def {
    L := r.L
    d := lexer.State_Def{
        name = name,
        inherit = get_bool(L, t, "inherit"),
        case_insensitive = get_bool(L, t, "case_insensitive"),
        indent_blocks = get_bool(L, t, "indent_blocks"),
        embed = get_string(L, t, "embed"),
        until = get_string(L, t, "until_"),
        eol = get_bool(L, t, "eol"),
    }

    get(L, t, "ident")
    if lua.istable(L, -1) {
        it := lua.gettop(L)
        d.ident = {first = get_string(L, it, "first"), rest = get_string(L, it, "rest"), unicode = get_bool(L, it, "unicode")}
    }
    lua.pop(L, 1)

    get(L, t, "keywords")
    if lua.istable(L, -1) {
        kt  := lua.gettop(L)
        kws := make([dynamic]lexer.Keyword_Def, context.temp_allocator)
        lua.pushnil(L)
        for lua.next(L, kt) != 0 {
            if lua.type(L, -2) == .STRING {
                scope := read_scope(r, string(lua.tostring(L, -2)), "keywords")
                append(&kws, lexer.Keyword_Def{scope = scope, words = read_strings(r)})
            }
            lua.pop(L, 1)
        }
        d.keywords = kws[:]
    }
    lua.pop(L, 1)

    get(L, t, "numbers")
    if lua.type(L, -1) == .STRING {
        preset_name := string(lua.tostring(L, -1))
        if preset, ok := lexer.number_preset(preset_name); ok {
            d.numbers = preset
        } else {
            reader_fail(r, "numbers: unknown preset %q", preset_name)
        }
    } else if lua.istable(L, -1) {
        nt := lua.gettop(L)
        nd := lexer.Number_Def{
            hex = get_bool(L, nt, "hex"),
            bin = get_bool(L, nt, "bin"),
            oct = get_bool(L, nt, "oct"),
            float = get_bool(L, nt, "float"),
            exponent = get_bool(L, nt, "exponent"),
            suffixes = get_bool(L, nt, "suffixes"),
        }
        if sep := get_string(L, nt, "separator"); sep != "" {
            nd.separator = sep[0]
        }
        d.numbers = nd
    }
    lua.pop(L, 1)

    strs := make([dynamic]lexer.String_Def, context.temp_allocator)
    each_entry(r, t, "strings", read_string_def, &strs)
    d.strings = strs[:]
    raws := make([dynamic]lexer.Raw_Def, context.temp_allocator)
    each_entry(r, t, "raw", read_raw, &raws)
    d.raw = raws[:]
    docs := make([dynamic]lexer.Heredoc_Def, context.temp_allocator)
    each_entry(r, t, "heredoc", read_heredoc, &docs)
    d.heredoc = docs[:]

    get(L, t, "comments")
    if lua.istable(L, -1) {
        ct := lua.gettop(L)
        d.comments.line = field_strings(r, ct, "line")
        d.comments.doc = field_strings(r, ct, "doc")
        d.comments.nested = get_bool(L, ct, "nested")
        d.comments.word = get_bool(L, ct, "word")
        block := field_strings(r, ct, "block")
        if len(block) == 2 {
            d.comments.block = {block[0], block[1]}
        } else if len(block) != 0 {
            reader_fail(r, "%s", "comments.block needs { open, close }")
        }
    }
    lua.pop(L, 1)

    d.operators = field_strings(r, t, "operators")

    get(L, t, "calls")
    if lua.type(L, -1) == .BOOLEAN && lua.toboolean(L, -1) {
        d.calls = "("
    } else if lua.istable(L, -1) {
        next := get_string(L, lua.gettop(L), "next")
        d.calls = next != "" ? next : "("
    }
    lua.pop(L, 1)

    get(L, t, "declares")
    if lua.istable(L, -1) {
        dt    := lua.gettop(L)
        decls := make([dynamic]lexer.Declare_Def, context.temp_allocator)
        lua.pushnil(L)
        for lua.next(L, dt) != 0 {
            if lua.type(L, -2) == .STRING && lua.type(L, -1) == .STRING {
                kw := strings.clone(string(lua.tostring(L, -2)), context.temp_allocator)
                append(&decls, lexer.Declare_Def{keyword = kw, scope = read_scope(r, string(lua.tostring(L, -1)), "declares")})
            }
            lua.pop(L, 1)
        }
        d.declares = decls[:]
    }
    lua.pop(L, 1)

    get(L, t, "brackets")
    if lua.istable(L, -1) {
        bt    := lua.gettop(L)
        pairs := make([dynamic][2]string, context.temp_allocator)
        stmt  := make([dynamic]string, context.temp_allocator)
        for i in 1 ..= list_len(L, bt) {
            lua.rawgeti(L, bt, i)
            pair := read_strings(r)
            if len(pair) == 2 {
                append(&pairs, [2]string{pair[0], pair[1]})
                if lua.istable(L, -1) {
                    get(L, lua.gettop(L), "statement")
                    switch {
                    case lua.type(L, -1) == .BOOLEAN:
                        if lua.toboolean(L, -1) {
                            append(&stmt, pair[0], pair[1])
                        }
                    case lua.type(L, -1) == .STRING && string(lua.tostring(L, -1)) == "open":
                        append(&stmt, pair[0])
                    case lua.type(L, -1) == .STRING && string(lua.tostring(L, -1)) == "close":
                        append(&stmt, pair[1])
                    case !lua.isnil(L, -1):
                        reader_fail(r, "%s", "brackets: statement is true, \"open\" or \"close\"")
                    }
                    lua.pop(L, 1)
                }
            } else {
                reader_fail(r, "%s", "brackets: each entry needs { open, close }")
            }
            lua.pop(L, 1)
        }
        d.brackets = pairs[:]
        d.statement = stmt[:]
    }
    lua.pop(L, 1)

    pats := make([dynamic]lexer.Pattern_Def, context.temp_allocator)
    each_entry(r, t, "patterns", read_pattern, &pats)
    d.patterns = pats[:]
    starts := make([dynamic]lexer.Pattern_Def, context.temp_allocator)
    each_entry(r, t, "line_start", read_pattern, &starts)
    d.line_start = starts[:]
    return d
}

// thor.lexer{...}: compiles a grammar table and returns a handle for
// `register_language`, or nil and a message.
@(private)
api_lexer :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, index := caller(L)
    if m == nil || !lua.istable(L, 1) {
        lua.pushnil(L)
        lua.pushstring(L, "thor.lexer takes a table")
        return 2
    }
    context.allocator = m.allocator
    context.logger = m.logger

    r   := Lexer_Reader{m = m, index = index, L = L}
    def := lexer.Grammar_Def{name = plugin_id(m, index)}
    get(L, 1, "main")
    if lua.istable(L, -1) {
        def.main = read_state(&r, lua.gettop(L), "main")
    } else {
        def.main = read_state(&r, 1, "main")
    }
    lua.pop(L, 1)

    get(L, 1, "states")
    if lua.istable(L, -1) {
        st     := lua.gettop(L)
        states := make([dynamic]lexer.State_Def, context.temp_allocator)
        lua.pushnil(L)
        for lua.next(L, st) != 0 {
            if lua.type(L, -2) == .STRING && lua.istable(L, -1) {
                name := strings.clone(string(lua.tostring(L, -2)), context.temp_allocator)
                append(&states, read_state(&r, lua.gettop(L), name))
            }
            lua.pop(L, 1)
        }
        def.states = states[:]
    }
    lua.pop(L, 1)

    message := r.err
    g: ^lexer.Grammar
    if message == "" {
        compiled, err := lexer.compile(def)
        if e, failed := err.?; failed {
            message = e.offset > 0 ? fmt.tprintf("%s (at byte %d)", e.message, e.offset) : strings.clone(e.message, context.temp_allocator)
            lexer.compile_error_destroy(e)
        } else {
            g = compiled
        }
    }
    if g == nil {
        report_lexer_error(m, index, message)
        lua.pushnil(L)
        lua.pushstring(L, strings.clone_to_cstring(message, context.temp_allocator))
        return 2
    }
    ud := cast(^Lexer_Handle)lua.newuserdatauv(L, size_of(Lexer_Handle), 0)
    ud^ = Lexer_Handle{grammar = g, m = m}
    lua.L_setmetatable(L, LEXER_MT)
    return 1
}

@(private)
report_lexer_error :: proc(m: ^Manager, index: int, message: string) {
    text := fmt.tprintf("\n[%s] thor.lexer: %s\n", plugin_id(m, index), message)
    log.warn(text)
    if m.print_proc != nil {
        m.print_proc(m.host, text)
    }
}

// Runs a pattern hook: hook(line, pos, state) with `pos` the 1-based token
// start in the line, returning the 1-based end after the token, a scope name
// and the new state.
@(private)
run_lexer_hook :: proc(data: rawptr, hook: int, src: string, pos: int, state: u16) -> (end: int, scope: lexer.Scope, new_state: u16, ok: bool) {
    m := cast(^Manager)data
    if hook < 0 || hook >= len(m.lexer_hooks) || m.lexer_hooks[hook].disabled {
        return
    }
    h  := &m.lexer_hooks[hook]
    ls := pos
    for ls > 0 && src[ls - 1] != '\n' {
        ls -= 1
    }
    le := strings.index_byte(src[pos:], '\n')
    le = le < 0 ? len(src) : pos + le
    line := src[ls:le]
    L    := m.state
    lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(h.cb.ref))
    lua.pushlstring(L, cstring(raw_data(line)), c.size_t(len(line)))
    lua.pushinteger(L, lua.Integer(pos - ls + 1))
    lua.pushinteger(L, lua.Integer(state))
    if !call_guarded(m, L, h.cb.owner, 3, 3, "lexer hook") {
        h.disabled = true
        return
    }
    defer lua.pop(L, 3)
    e        := int(lua.tointeger(L, -3))
    name     := lua.type(L, -2) == .STRING ? string(lua.tostring(L, -2)) : ""
    s, known := lexer.scope_from_name(name)
    if !known && name != "" {
        h.disabled = true
        return
    }
    end = ls + e - 1
    if end <= pos || end > le {
        return
    }
    return end, s, u16(clamp(lua.tointeger(L, -1), 0, 0xFFFF)), true
}
