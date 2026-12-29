package plugin

import "core:strings"
import "core:testing"
import lua "vendor:lua/5.4"

// Runs a Lua script and reads a global back: proves the VM links and executes.
@(test)
test_lua_runs :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    testing.expect(t, lua.L_dostring(m.state, "result = 2 + 3 * 7") == 0, "script runs")
    lua.getglobal(m.state, "result")
    testing.expect(t, lua.tointeger(m.state, -1) == 23, "read global back")
}

// Calls an Odin CFunction from Lua and reads its result: proves the boundary
// the plugin registration API relies on works in both directions.
@(test)
test_lua_calls_odin :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    add :: proc "c"(L: ^lua.State) -> i32 {
        sum := lua.L_checkinteger(L, 1) + lua.L_checkinteger(L, 2)
        lua.pushinteger(L, sum)
        return 1
    }
    lua.register(m.state, "add", add)

    testing.expect(t, lua.L_dostring(m.state, "result = add(20, 22)") == 0, "call odin fn")
    lua.getglobal(m.state, "result")
    testing.expect(t, lua.tointeger(m.state, -1) == 42, "odin fn result")
}

// A plugin registers a pure-Lua lexer and highlighting runs it, returning
// role-tagged spans. Exercises the registry, the thor.theme role handles, and
// the Lua-lexer boundary.
@(test)
test_register_and_run_lexer :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `thor.register_language {
        name = "ini", extensions = { ".ini" },
        highlight = function(src)
            return { { 0, 3, thor.theme.keywords }, { 4, 7, thor.theme.strings } }
        end,
    }`
    testing.expect(t, manager_load_source(&m, "ini", "plugins/ini", script, {}), "plugin script runs")
    testing.expect(t, supports(&m, ".ini"), "extension registered")

    spans := highlight(&m, "", "abc defgh", ".ini", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) == 2, "two spans")
    testing.expect(t, spans[0].role == "keywords", "first role")
    testing.expect(t, spans[1].role == "strings", "second role")
}

@(private)
role_covering :: proc(spans: []Span, source, needle: string) -> string {
    at := strings.index(source, needle)
    if at < 0 {
        return ""
    }
    for s in spans {
        if s.start <= at && at < s.end {
            return s.role
        }
    }
    return ""
}

// Every registered language answers with its own display name, which is what
// lets the status bar name a language no hardcoded table knows. An extensionless
// name resolves the same way, since a plugin registers it as an "extension".
@(test)
test_language_name_reads_the_registry :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    testing.expect_value(t, language_name(&m, ".odin"), "Odin")
    testing.expect_value(t, language_name(&m, "Dockerfile"), "Dockerfile")
    testing.expect_value(t, language_name(&m, ".nothing-claims-this"), "")
}

// Bare names route to a language by name, dotfile extension or first dot segment.
@(test)
test_key_for_name_routes_bare_names :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    Case :: struct {
        name: string,
        want: string,
    }
    cases := []Case{
        {"main.odin", ".odin"},
        {"Dockerfile", "Dockerfile"},
        {"Dockerfile.dev", "Dockerfile"},
        {".env.local", ".env"},
        {".profile", ".profile"},
        {".envrc", ".envrc"},
        {".gitmodules", ".gitmodules"},
        {".ignore", ".ignore"},
        {"x.nothing-claims-this", ".nothing-claims-this"},
    }
    for c in cases {
        testing.expectf(t, key_for_name(&m, c.name) == c.want, "%q: key %q, want %q", c.name, key_for_name(&m, c.name), c.want)
    }
}

// Loads the real plugins/odin/plugin.lua and highlights Odin through the odinsyntax engine
// (including the named-parameter-in-#type-proc case).
@(test)
test_odin_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".odin"), "odin language registered")

    src   := `package p

import "core:mem"

Handler :: #type proc(data: rawptr)

main :: proc() {
	s := "hi" // note
	context.allocator = mem.panic_allocator()
}
`
    spans := highlight(&m, "", src, ".odin", context.allocator)
    defer spans_free(spans)
    testing.expect(t, len(spans) > 0, "odin spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "main", "functions")
    expect(t, spans, src, "\"hi\"", "strings")
    expect(t, spans, src, "// note", "comments")
    expect(t, spans, src, "data", "parameters") // named param, not a type
    expect(t, spans, src, "context", "constants") // reserved, not a plain variable
    expect(t, spans, src, "mem.panic_allocator", "namespaces") // package qualifier
}

// Loads the real plugins/lua/plugin.lua and highlights Lua through its thor.lexer grammar.
@(test)
test_lua_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".lua"), "lua language registered")

    src   := "local function add(a, b)\n    return a + b  -- sum\nend\nprint(\"hi\")\n"
    spans := highlight(&m, "", src, ".lua", context.allocator)
    defer delete(spans)
    testing.expect(t, len(spans) > 0, "lua spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "local", "keywords")
    expect(t, spans, src, "add", "functions") // function declaration name
    expect(t, spans, src, "return", "keywords")
    expect(t, spans, src, "\"hi\"", "strings")
    expect(t, spans, src, "-- sum", "comments")
    expect(t, spans, src, "print", "functions") // builtin call
}

// Loads the real plugins/go/plugin.lua and highlights Go through its thor.lexer grammar.
@(test)
test_go_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".go"), "go language registered")

    src   := "package main\n\nfunc main() {\n\ts := \"hi\" // note\n}\n"
    spans := highlight(&m, "", src, ".go", context.allocator)
    defer delete(spans)
    testing.expect(t, len(spans) > 0, "go spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "func", "keywords")
    expect(t, spans, src, "\"hi\"", "strings")
    expect(t, spans, src, "// note", "comments")
}

// Loads the real plugins/typescript/plugin.lua and highlights TypeScript through its thor.lexer grammar.
@(test)
test_typescript_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".ts"), "typescript language registered")

    src   := "const n: number = 1 // note\n"
    spans := highlight(&m, "", src, ".ts", context.allocator)
    defer delete(spans)
    testing.expect(t, len(spans) > 0, "typescript spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "const", "keywords")
    expect(t, spans, src, "number", "types") // type, from the typescript layer
    expect(t, spans, src, "// note", "comments") // from the javascript base
}

// Loads the Starlark, HCL, Nix, Pascal, Nim and Common Lisp plugins and checks the roles of their key constructs.
@(test)
test_new_grammar_plugins_highlight :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    Pair :: struct {
        needle: string,
        role:   string,
    }
    Case :: struct {
        key:    string,
        src:    string,
        checks: []Pair,
    }
    cases := []Case{
        {
            ".star",
            "# c\ndef pick(a):\n    return a\nx = 1\n",
            {{"# c", "comments"}, {"def", "keywords"}, {"return", "keywords"}, {"pick", "functions"}, {"1", "numbers"}},
        },
        {
            ".tf",
            "// c\nresource \"aws_instance\" \"web\" {\n  ami = \"abc\"\n  count = 1\n}\n",
            {{"// c", "comments"}, {"resource", "keywords"}, {"ami", "properties"}, {"\"abc\"", "strings"}, {"count", "properties"}, {"1", "numbers"}},
        },
        {".nix", "# c\nlet x = 1; in x + 1\n", {{"# c", "comments"}, {"let", "keywords"}, {"in", "keywords"}}},
        {
            ".pas",
            "// c\nprogram Foo;\nbegin\n  writeln('hi');\nend.\n",
            {{"// c", "comments"}, {"program", "keywords"}, {"begin", "keywords"}, {"'hi'", "strings"}},
        },
        {".nim", "# c\nproc add(a, b: int): int =\n  return a + b\n", {{"# c", "comments"}, {"proc", "keywords"}, {"return", "keywords"}, {"add", "functions"}}},
        {
            ".lisp",
            "; c\n(defun add (a b)\n  (+ a b))\n:key 42\n\"hi\"\n",
            {{"; c", "comments"}, {"42", "numbers"}, {"\"hi\"", "strings"}, {":key", "constants"}},
        },
    }

    for c in cases {
        testing.expectf(t, supports(&m, c.key), "%s registered", c.key)
        spans := highlight(&m, "", c.src, c.key, context.allocator)
        defer delete(spans)
        testing.expectf(t, len(spans) > 0, "%s spans produced", c.key)
        for chk in c.checks {
            got := role_covering(spans, c.src, chk.needle)
            testing.expectf(t, got == chk.role, "%s %q: role %q, want %q", c.key, chk.needle, got, chk.role)
        }
    }
}

// Loads the real plugins/markdown/plugin.lua and highlights Markdown through
// its pure-Lua line lexer, confirming block and inline constructs resolve to the
// expected color roles and that the returned spans stay ascending and
// non-overlapping (the editor renders them with a single forward cursor).
@(test)
test_markdown_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".md"), "markdown language registered")

    src   := "# Title\n\nSome **bold** and *slant* and `code`.\n\n- item one\n> quote\n\n```\nfenced\n```\n"
    spans := highlight(&m, "", src, ".md", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) > 0, "markdown spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "# Title", "keywords")
    expect(t, spans, src, "**bold**", "conflict")
    expect(t, spans, src, "*slant*", "attributes")
    expect(t, spans, src, "`code`", "strings")
    expect(t, spans, src, "- ", "operators")
    expect(t, spans, src, "> quote", "comments")
    expect(t, spans, src, "fenced", "strings")

    // Spans must be ordered and non-overlapping for the editor's row renderer.
    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// Loads the real plugins/latex/plugin.lua: commands, environments, math,
// comments, keys and verbatim bodies take their roles, in ascending order.
@(test)
test_latex_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".tex"), "latex language registered")
    testing.expect(t, supports(&m, ".bib"), "bibtex language registered")

    src   := `\documentclass{article}
% a comment with $ in it
\begin{document}
See \ref{fig:one} and $a^2 + \alpha$ inline.
\begin{equation*}
  E = mc^2 \label{eq}
\end{equation*}
\newcommand{\twice}[1]{#1#1}
\begin{verbatim}
\notacommand $x$
\end{verbatim}
\[ x \] 50\% done
\verb|a % b $c| and \verb*+x+
\end{document}
`
    spans := highlight(&m, "", src, ".tex", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, `\documentclass`, "keywords")
    expect(t, spans, src, "article", "attributes")
    expect(t, spans, src, "% a comment with $ in it", "comments")
    expect(t, spans, src, "fig:one", "attributes")
    expect(t, spans, src, `\alpha`, "functions")
    expect(t, spans, src, " + ", "numbers")
    expect(t, spans, src, "equation*", "tags")
    expect(t, spans, src, "|a % b $c|", "strings")
    expect(t, spans, src, "+x+", "strings")
    expect(t, spans, src, " = mc", "numbers")
    expect(t, spans, src, "#1", "parameters")
    expect(t, spans, src, `\notacommand $x$`, "strings")
    expect(t, spans, src, `\%`, "operators")
    expect(t, spans, src, " done", "")

    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }

    bib   := "% refs\n@article{knuth84,\n  title = {Literate {P}rogramming},\n  year = 1984,\n}\n"
    bspan := highlight(&m, "", bib, ".bib", context.allocator)
    defer {
        for s in bspan {
            delete(s.role)
        }
        delete(bspan)
    }
    expect(t, bspan, bib, "% refs", "comments")
    expect(t, bspan, bib, "@article", "keywords")
    expect(t, bspan, bib, "knuth84", "attributes")
    expect(t, bspan, bib, "title", "variables")
    expect(t, bspan, bib, "{Literate {P}rogramming}", "strings")
    expect(t, bspan, bib, "1984", "numbers")
    for i in 1 ..< len(bspan) {
        testing.expect(t, bspan[i - 1].end <= bspan[i].start, "bib spans overlap or unordered")
    }
}

// Emphasis holds over a soft line break, keeps the code spans inside it their
// own color, and `_` inside an identifier opens none of it. A line lexer left
// the bold text uncolored, read the orphan ** as italics, and italicized from
// one snake_case word to the next.
@(test)
test_markdown_emphasis_spans_soft_breaks :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    src   := "- **`one.odin:1` frees `path` while a job\n  borrows it.** Both pending_jobs and use_after count.\n"
    spans := highlight(&m, "", src, ".md", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "**`one", "conflict")
    expect(t, spans, src, " frees ", "conflict")
    expect(t, spans, src, "borrows it.**", "conflict")
    expect(t, spans, src, "`path`", "strings")
    expect(t, spans, src, "pending_jobs and use_after", "")

    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// Loads the real plugins/batch/plugin.lua and highlights a Windows batch script
// through its pure-Lua lexer, confirming comments, keywords, variables, labels
// and operators resolve to the expected roles and that spans stay ordered and
// non-overlapping.
@(test)
test_batch_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".bat"), "batch language registered")

    src   := "@echo off\nREM build script\nset NAME=thor\necho Building %NAME%\nif not exist bin goto :end\n:end\nexit /b 0\n"
    spans := highlight(&m, "", src, ".bat", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) > 0, "batch spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "@", "operators")
    expect(t, spans, src, "echo", "keywords")
    expect(t, spans, src, "REM build script", "comments")
    expect(t, spans, src, "set", "keywords")
    expect(t, spans, src, "%NAME%", "variables")
    expect(t, spans, src, "goto", "keywords")
    expect(t, spans, src, ":end", "functions")
    expect(t, spans, src, "exit", "keywords")

    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// Role of the span at `skip` bytes into the first `needle` of `source`.
role_inside :: proc(spans: []Span, source, needle: string, skip: int) -> string {
    at := strings.index(source, needle)
    if at < 0 {
        return ""
    }
    at += skip
    for s in spans {
        if s.start <= at && at < s.end {
            return s.role
        }
    }
    return ""
}

// Highlights `src` as `ext` with the real plugins/asm and checks each
// {needle, skip, role} row and the span order.
expect_asm_roles :: proc(t: ^testing.T, ext, src: string, rows: []struct {
    needle: string,
    skip:   int,
    role:   string,
}) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expectf(t, supports(&m, ext), "%s registered", ext)

    spans := highlight(&m, "", src, ext, context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) > 0, "assembly spans produced")
    for row in rows {
        got := role_inside(spans, src, row.needle, row.skip)
        testing.expectf(t, got == row.role, "%q+%d: role %q, want %q", row.needle, row.skip, got, row.role)
    }
    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

@(test)
test_asm_plugin_highlights_nasm :: proc(t: ^testing.T) {
    src := "section .text\nglobal _start\n_start:\n    mov rax, 60 ; exit\nmsg db \"hi\", 0x0A\nlen equ $ - msg\n%define N 4\n"
    expect_asm_roles(
        t,
        ".asm",
        src,
        {
            {"section", 0, "attributes"},
            {"global", 0, "attributes"},
            {"_start:", 0, "functions"},
            {"mov", 0, "keywords"},
            {"rax", 0, "variables"},
            {"60", 0, "numbers"},
            {"; exit", 0, "comments"},
            {"msg db", 0, "variables"},
            {"db", 0, "attributes"},
            {"\"hi\"", 0, "strings"},
            {"0x0A", 0, "numbers"},
            {"len", 0, "variables"},
            {"%define", 0, "attributes"},
        },
    )
}

@(test)
test_asm_plugin_highlights_gas :: proc(t: ^testing.T) {
    src := ".globl main\nmain:\n    movq $1, %rax # c1\n/* block\n   still */ ret\n    ldr r0, [sp, #4] @ c2\n    addi a0, zero, 1\n1:  jmp 1b\n#include <x.h>\n"
    expect_asm_roles(
        t,
        ".S",
        src,
        {
            {".globl", 0, "attributes"},
            {"main:", 0, "functions"},
            {"movq", 0, "keywords"},
            {"$1", 0, "numbers"},
            {"%rax", 0, "variables"},
            {"# c1", 0, "comments"},
            {"/* block", 0, "comments"},
            {"still */", 0, "comments"},
            {"ret", 0, "keywords"},
            {"ldr", 0, "keywords"},
            {"r0", 0, "variables"},
            {"sp,", 0, "variables"},
            {"#4", 0, "operators"},
            {"#4", 1, "numbers"},
            {"@ c2", 0, "comments"},
            {"a0", 0, "variables"},
            {"zero", 0, "variables"},
            {"1:", 0, "functions"},
            {"1b", 0, "numbers"},
            {"#include", 0, "keywords"},
        },
    )
}

@(test)
test_asm_plugin_highlights_fasm1 :: proc(t: ^testing.T) {
    src := "format PE64 GUI\nmacro pushall [reg]\n{\n    forward\n    push reg\n}\nstart:\n@@: pushall rax, rbx\n    jmp @b\nmsg db 'it''s', 0\nmacro cat a, b { a#b }\nx dq ?\n"
    expect_asm_roles(
        t,
        ".asm",
        src,
        {
            {"format", 0, "attributes"},
            {"PE64", 0, "attributes"},
            {"macro pushall", 0, "keywords"},
            {"pushall [", 0, "functions"},
            {"[reg]", 1, "parameters"},
            {"forward", 0, "keywords"},
            {"push reg", 0, "keywords"},
            {"push reg", 5, "parameters"},
            {"start:", 0, "functions"},
            {"@@:", 0, "functions"},
            {"pushall rax", 0, "functions"},
            {"@b", 0, "functions"},
            {"'it''s'", 0, "strings"},
            {"'it''s'", 6, "strings"},
            {"{ a#b", 2, "parameters"},
            {"{ a#b", 3, "operators"},
            {"{ a#b", 4, "parameters"},
            {"x dq", 0, "variables"},
            {"?", 0, "variables"},
        },
    )
}

@(test)
test_asm_plugin_highlights_fasm2 :: proc(t: ^testing.T) {
    src := "macro mov? dest*, src:0\n    emit 1: dest\nend macro\ncalminstruction ld? a\n    compute a, a + 1\n    jyes done\ndone:\nend calminstruction\niterate r, rax, rbx\n    push r\nend iterate\n    push r\n"
    expect_asm_roles(
        t,
        ".fasm",
        src,
        {
            {"macro", 0, "keywords"},
            {"mov?", 0, "functions"},
            {"dest*", 0, "parameters"},
            {"src:0", 0, "parameters"},
            {"1: dest", 3, "parameters"},
            {"end macro", 0, "keywords"},
            {"ld?", 0, "functions"},
            {"compute", 0, "keywords"},
            {"compute a", 8, "parameters"},
            {"jyes", 0, "keywords"},
            {"done:", 0, "functions"},
            {"end calminstruction", 0, "keywords"},
            {"iterate r", 8, "parameters"},
            {"push r\nend", 5, "parameters"},
            {"end iterate\n    push r", 21, ""},
        },
    )
}

// Loads the real plugins/shell/plugin.lua and highlights a shell script through
// its pure-Lua lexer, confirming comments, keywords, variables and function
// definitions resolve to the expected roles.
@(test)
test_shell_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".sh"), "shell language registered")

    src   := "#!/bin/bash\n# build\nNAME=thor\ncd $NAME\ngreet() {\n    echo hello\n}\nif [ -f bin ]; then\n    greet\nfi\n"
    spans := highlight(&m, "", src, ".sh", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) > 0, "shell spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "#!/bin/bash", "comments")
    expect(t, spans, src, "# build", "comments")
    expect(t, spans, src, "cd", "keywords")
    expect(t, spans, src, "$NAME", "variables")
    expect(t, spans, src, "greet", "functions")
    expect(t, spans, src, "echo", "keywords")

    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// Loads plugins/shell/plugin.lua and checks here-document bodies and delimiters.
@(test)
test_shell_plugin_heredoc :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    src   := "cat <<'EOF'\n# not comment $x\nEOF\necho $y\ncat <<-END\n\t$z\n\tEND\n"
    spans := highlight(&m, "", src, ".sh", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }

    testing.expect(t, role_covering(spans, src, "# not comment") == "strings", "quoted body is a string")
    testing.expect(t, role_covering(spans, src, "$x") == "strings", "quoted body keeps $x plain")
    testing.expect(t, role_covering(spans, src, "$y") == "variables", "code after the heredoc")
    testing.expect(t, role_covering(spans, src, "$z") == "variables", "unquoted body expands $z")
    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// The pure-Lua lexers of HTML, YAML, TOML, INI, dotenv and Dockerfile on the
// cases they read wrong before: a script body, a block scalar, a nested array,
// an escaped quote and a `#` inside a value.
@(test)
test_line_lexer_edge_cases :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    Case :: struct {
        needle: string,
        want:   string,
    }
    check :: proc(t: ^testing.T, m: ^Manager, ext, src: string, cases: []Case) {
        spans := highlight(m, "", src, ext, context.allocator)
        defer {
            for s in spans {
                delete(s.role)
            }
            delete(spans)
        }
        for c in cases {
            got := role_covering(spans, src, c.needle)
            testing.expectf(t, got == c.want, "%s %q: role %q, want %q", ext, c.needle, got, c.want)
        }
        for i in 1 ..< len(spans) {
            testing.expectf(t, spans[i - 1].end <= spans[i].start, "%s: spans overlap or unordered", ext)
        }
    }

    check(
        t,
        &m,
        ".html",
        "<script>for(i=0;i<n;i++){}</script>\n<p class=\"x\">a</p>\n<STYLE>a[href=\"'\"]{}</STYLE><b id=\"y\">",
        {{"<n;", ""}, {"</script>", "operators"}, {"class", "attributes"}, {`"x"`, "strings"}, {`"y"`, "strings"}},
    )
    check(
        t,
        &m,
        ".yaml",
        "run: |\n  # note\n\n  echo x\nname: thor\nmsg: \"He said \\\"hi\\\" now\"\nlist:\n  - >-\n    folded # text\n  - plain\n",
        {{"# note", "strings"}, {"echo x", "strings"}, {"name", "attributes"}, {`now"`, "strings"}, {"folded", "strings"}, {"plain", ""}},
    )
    check(
        t,
        &m,
        ".toml",
        "a = [\n  [1, 2],\n  [3, 4],\n]\n[server]\nmsg = \"He said \\\"hi\\\" now\"\n",
        {{"[1, 2]", ""}, {"[server]", "keywords"}, {`now"`, "strings"}},
    )
    check(t, &m, ".ini", "URL=http://x/#frag ; real\nmsg=\"a \\\"b\\\" c\"\n", {{"#frag", ""}, {"; real", "comments"}, {`c"`, "strings"}})
    check(t, &m, ".env", "URL=http://x/#frag # real\nMSG=\"He said \\\"hi\\\" now\"\n", {{"#frag", ""}, {"# real", "comments"}, {`now"`, "strings"}})
    check(
        t,
        &m,
        ".dockerfile",
        "RUN sed -i s#a#b# f\nENV MSG=\"He said \\\"hi\\\" now\"\n# comment\n",
        {{"#a#b#", ""}, {`now"`, "strings"}, {"# comment", "comments"}},
    )
}

// Loads the real plugins/json/plugin.lua and highlights JSON through its
// pure-Lua lexer, confirming object keys, string values, numbers and literals
// resolve to distinct roles.
@(test)
test_json_plugin_highlights :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".json"), "json language registered")

    src   := "{\n  \"name\": \"thor\",\n  \"version\": 2,\n  \"debug\": true,\n  \"nested\": null\n}\n"
    spans := highlight(&m, "", src, ".json", context.allocator)
    defer {
        for s in spans {
            delete(s.role)
        }
        delete(spans)
    }
    testing.expect(t, len(spans) > 0, "json spans produced")

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "\"name\"", "tags") // object key
    expect(t, spans, src, "\"thor\"", "strings") // string value
    expect(t, spans, src, "2", "numbers")
    expect(t, spans, src, "true", "keywords")
    expect(t, spans, src, "null", "keywords")

    for i in 1 ..< len(spans) {
        testing.expect(t, spans[i - 1].end <= spans[i].start, "spans overlap or unordered")
    }
}

// Loads each grammar plugin and checks the roles of a keyword, a string and a comment.
@(test)
test_added_grammar_plugins_highlight :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }

    Case :: struct {
        ext:     string,
        src:     string,
        keyword: string,
        str:     string,
        comment: string,
    }
    cases := []Case{
        {".rs", "fn main() {\n    let s = \"hi\"; // note\n}\n", "fn", "\"hi\"", "// note"},
        {".py", "def main():\n    s = \"hi\"  # note\n", "def", "\"hi\"", "# note"},
        {".rb", "def main\n  s = \"hi\" # note\nend\n", "def", "\"hi\"", "# note"},
        {".java", "class A {\n  String s = \"hi\"; // note\n}\n", "class", "\"hi\"", "// note"},
        {".kt", "fun main() {\n  val s = \"hi\" // note\n}\n", "fun", "\"hi\"", "// note"},
        {".zig", "pub fn main() void {\n    const s = \"hi\"; // note\n}\n", "fn", "\"hi\"", "// note"},
        {".cs", "class A {\n  string s = \"hi\"; // note\n}\n", "class", "\"hi\"", "// note"},
        {".php", "<?php\nfunction f() {\n  $s = \"hi\"; // note\n}\n", "function", "\"hi\"", "// note"},
        {".hs", "main :: IO ()\nmain = putStrLn \"hi\" -- note\n", "", "\"hi\"", "-- note"},
        {".ml", "let s = \"hi\" (* note *)\n", "let", "\"hi\"", "(* note *)"},
    }

    for c in cases {
        testing.expectf(t, supports(&m, c.ext), "%s registered", c.ext)
        spans := highlight(&m, "", c.src, c.ext, context.allocator)
        defer delete(spans)
        testing.expectf(t, len(spans) > 0, "%s spans produced", c.ext)
        if c.keyword != "" {
            expect(t, spans, c.src, c.keyword, "keywords")
        }
        expect(t, spans, c.src, c.str, "strings")
        expect(t, spans, c.src, c.comment, "comments")

        for i in 1 ..< len(spans) {
            testing.expectf(t, spans[i - 1].end <= spans[i].start, "%s spans overlap or unordered", c.ext)
        }
    }
}

// Loads each newly added pure-Lua lexer plugin (markup/config/build formats with
// no grammar) and confirms its spans resolve to the expected roles and stay
// ordered. The Makefile/Dockerfile cases use their bare-filename keys, which the
// host maps to via its basename fallback for extensionless files.
@(test)
test_added_lexer_plugins_highlight :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    Pair :: struct {
        needle: string,
        role:   string,
    }
    Case :: struct {
        key:    string,
        src:    string,
        checks: []Pair,
    }
    cases := []Case{
        {".xml", "<root attr=\"v\">\n  <!-- c -->\n</root>\n", {{"root", "tags"}, {"attr", "attributes"}, {"\"v\"", "strings"}, {"<!-- c -->", "comments"}}},
        {".html", "<div class=\"a\">hi</div>\n", {{"div", "tags"}, {"class", "attributes"}, {"\"a\"", "strings"}}},
        {".css", "/* c */\n.foo { color: red; }\n", {{"/* c */", "comments"}, {".foo", "tags"}, {"color", "attributes"}}},
        {".ini", "[main]\nkey = \"v\"\n; c\n", {{"[main]", "keywords"}, {"key", "attributes"}, {"\"v\"", "strings"}, {"; c", "comments"}}},
        {
            ".toml",
            "[tbl]\nname = \"x\"\nn = 5\n# c\n",
            {{"[tbl]", "keywords"}, {"name", "attributes"}, {"\"x\"", "strings"}, {"5", "numbers"}, {"# c", "comments"}},
        },
        {".yaml", "# c\nkey: val\nnum: 5\n", {{"# c", "comments"}, {"key", "attributes"}, {"5", "numbers"}}},
        {".env", "# c\nKEY=\"v\"\n", {{"# c", "comments"}, {"KEY", "attributes"}, {"\"v\"", "strings"}}},
        {"Makefile", "# c\nall: build\n\tgcc\n", {{"# c", "comments"}, {"all", "functions"}}},
        {"Dockerfile", "# c\nFROM alpine AS base\n", {{"# c", "comments"}, {"FROM", "keywords"}, {"AS", "keywords"}}},
        {
            ".slang",
            "// c\n[shader(\"vertex\")]\nfloat4 vs_main(float3 p : POSITION) : SV_Position {\n    let s = 1.0f;\n    return float4(p * s, 1.0);\n}\n",
            {
                {"// c", "comments"},
                {"shader", "attributes"},
                {"\"vertex\"", "strings"},
                {"float4", "types"},
                {"vs_main", "functions"},
                {"POSITION", "attributes"},
                {"SV_Position", "attributes"},
                {"let", "keywords"},
                {"1.0f", "numbers"},
            },
        },
        {
            "CMakeLists.txt",
            "# c\ncmake_minimum_required(VERSION 3.20)\nif(WIN32)\n  target_link_libraries(thor PUBLIC \"x\")\nendif()\n",
            {
                {"# c", "comments"},
                {"cmake_minimum_required", "functions"},
                {"VERSION", "attributes"},
                {"3.20", "numbers"},
                {"if", "keywords"},
                {"PUBLIC", "attributes"},
                {"\"x\"", "strings"},
                {"endif", "keywords"},
            },
        },
        {
            ".gitignore",
            "# c\n*.log\n!keep.log\n*.sh text eol=lf\n",
            {
                {"# c", "comments"},
                {"keep.log", "strings"},
                {"!", "operators"},
                {".sh", "strings"},
                {"text", "attributes"},
                {"eol", "attributes"},
                {"=", "operators"},
                {"lf", "strings"},
            },
        },
        {
            ".ps1",
            "<# c #>\n# c2\nfunction Get-Thing {\n    $x = \"v\"\n    if ($x -eq $true) { return }\n}\n",
            {
                {"<# c #>", "comments"},
                {"# c2", "comments"},
                {"function", "keywords"},
                {"Get-Thing", "functions"},
                {"$x", "variables"},
                {"\"v\"", "strings"},
                {"if", "keywords"},
                {"-eq", "operators"},
                {"$true", "constants"},
            },
        },
        {
            ".groovy",
            "// c\n@Grab('x')\nclass Foo {\n    def bar() {\n        String s = \"v\"\n        return true\n    }\n}\n",
            {
                {"// c", "comments"},
                {"@Grab", "attributes"},
                {"class", "keywords"},
                {"def", "keywords"},
                {"bar", "functions"},
                {"String", "types"},
                {"\"v\"", "strings"},
                {"return", "keywords"},
                {"true", "constants"},
            },
        },
        {
            ".sml",
            "(* c *)\nfun add (a, b) =\n  let val x = 1 in x + a + b end\n",
            {{"(* c *)", "comments"}, {"fun", "keywords"}, {"add", "functions"}, {"let", "keywords"}, {"val", "keywords"}, {"1", "numbers"}, {"in", "keywords"}},
        },
    }

    for c in cases {
        testing.expectf(t, supports(&m, c.key), "%s registered", c.key)
        spans := highlight(&m, "", c.src, c.key, context.allocator)
        defer {
            for s in spans {
                delete(s.role)
            }
            delete(spans)
        }
        testing.expectf(t, len(spans) > 0, "%s spans produced", c.key)
        for chk in c.checks {
            got := role_covering(spans, c.src, chk.needle)
            testing.expectf(t, got == chk.role, "%s %q: role %q, want %q", c.key, chk.needle, got, chk.role)
        }
        for i in 1 ..< len(spans) {
            testing.expectf(t, spans[i - 1].end <= spans[i].start, "%s spans overlap or unordered", c.key)
        }
    }
}

// thor.on_tick runs a plugin from the frame loop, at most once per interval, and
// each plugin holds its own handler.
@(test)
test_on_tick_runs_throttled_per_plugin :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `ticks = 0
    thor.on_tick(function() ticks = ticks + 1 end)`
    testing.expect(t, manager_load_source(&m, "ticker", "plugins/ticker", script, {.Tick}), "plugin script runs")

    reads :: proc(m: ^Manager) -> lua.Integer {
        lua.rawgeti(m.state, lua.REGISTRYINDEX, lua.Integer(m.plugins[0].env_ref))
        lua.getfield(m.state, -1, "ticks")
        n := lua.tointeger(m.state, -1)
        lua.pop(m.state, 2)
        return n
    }

    manager_dispatch_tick(&m)
    testing.expect(t, reads(&m) == 0, "a tick inside the interval is skipped")

    m.tick_at._nsec -= i64(TICK_INTERVAL)
    manager_dispatch_tick(&m)
    testing.expect(t, reads(&m) == 1, "the tick ran once the interval passed")

    manager_dispatch_tick(&m)
    testing.expect(t, reads(&m) == 1, "the interval starts again after a run")
}

// thor.on_key_up is registered apart from thor.on_key, so a release never
// reaches a handler that asked for presses.
@(test)
test_on_key_up_is_separate_from_on_key :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `downs = 0
    ups = 0
    thor.on_key(function(ev) downs = downs + 1 end)
    thor.on_key_up(function(ev)
        ups = ups + 1
        return ev.chord == "ctrl+z" and ev.ctrl
    end)`
    testing.expect(t, manager_load_source(&m, "keys", "plugins/keys", script, {.Keys}), "plugin script runs")

    reads :: proc(m: ^Manager, name: cstring) -> lua.Integer {
        lua.rawgeti(m.state, lua.REGISTRYINDEX, lua.Integer(m.plugins[0].env_ref))
        lua.getfield(m.state, -1, name)
        n := lua.tointeger(m.state, -1)
        lua.pop(m.state, 2)
        return n
    }

    testing.expect(t, !manager_dispatch_key(&m, "ctrl+z", {.Ctrl}), "the press handler consumed the key")
    testing.expect(t, reads(&m, "downs") == 1, "the press never reached on_key")
    testing.expect(t, reads(&m, "ups") == 0, "a press reached on_key_up")

    testing.expect(t, manager_dispatch_key_up(&m, "ctrl+z", {.Ctrl}), "on_key_up could not consume the release")
    testing.expect(t, reads(&m, "ups") == 1, "the release never reached on_key_up")
    testing.expect(t, reads(&m, "downs") == 1, "a release reached on_key")
}

// Without the `keys` permission neither handler exists to register.
@(test)
test_on_key_up_needs_permission :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `if thor.on_key_up then thor.on_key_up(function() end) end`
    testing.expect(t, manager_load_source(&m, "quiet", "plugins/quiet", script, {}), "plugin script runs")
    testing.expect(t, len(m.key_up) == 0, "a permission-free plugin registered a release handler")
    testing.expect(t, !manager_dispatch_key_up(&m, "ctrl+z", {.Ctrl}), "a release was consumed with no handler")
}

// Without the `tick` permission a plugin has no handler to register, so nothing
// it loaded runs again until the user calls it.
@(test)
test_on_tick_needs_permission :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `if thor.on_tick then thor.on_tick(function() end) end`
    testing.expect(t, manager_load_source(&m, "quiet", "plugins/quiet", script, {}), "plugin script runs")
    testing.expect(t, m.plugins[0].tick_ref == NOREF, "a permission-free plugin registered a tick handler")

    m.tick_at._nsec -= i64(TICK_INTERVAL)
    manager_dispatch_tick(&m)
}

// Two plugins each keep their own key handler, and the first to consume a key ends the dispatch.
@(test)
test_on_key_is_per_plugin :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    first  := `seen = 0
    thor.on_key(function(ev) seen = seen + 1 return ev.chord == "f5" end)`
    second := `seen = 0
    thor.on_key(function(ev) seen = seen + 1 return false end)`
    testing.expect(t, manager_load_source(&m, "one", "plugins/one", first, {.Keys}), "first plugin runs")
    testing.expect(t, manager_load_source(&m, "two", "plugins/two", second, {.Keys}), "second plugin runs")

    reads :: proc(m: ^Manager, plugin: int) -> lua.Integer {
        lua.rawgeti(m.state, lua.REGISTRYINDEX, lua.Integer(m.plugins[plugin].env_ref))
        lua.getfield(m.state, -1, "seen")
        n := lua.tointeger(m.state, -1)
        lua.pop(m.state, 2)
        return n
    }

    testing.expect(t, !manager_dispatch_key(&m, "f6", {}), "no handler consumes f6")
    testing.expect_value(t, reads(&m, 0), 1)
    testing.expect_value(t, reads(&m, 1), 1)
    testing.expect(t, manager_dispatch_key(&m, "f5", {}), "the first plugin consumes f5")
    testing.expect_value(t, reads(&m, 0), 2)
    testing.expect_value(t, reads(&m, 1), 1)
}

// A command name stays with the plugin that registered it first.
@(test)
test_command_name_is_not_taken_over :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    testing.expect(t, manager_load_source(&m, "one", "plugins/one", `ran = 0 thor.on_command("go", function() ran = 1 end)`, {}))
    testing.expect(t, manager_load_source(&m, "two", "plugins/two", `ran = 0 thor.on_command("go", function() ran = 2 end)`, {}))
    testing.expect(t, manager_run_command(&m, "go"))

    lua.rawgeti(m.state, lua.REGISTRYINDEX, lua.Integer(m.plugins[0].env_ref))
    lua.getfield(m.state, -1, "ran")
    testing.expect_value(t, lua.tointeger(m.state, -1), 1)
    lua.pop(m.state, 2)
}

// The command list is sorted by name and names the plugin of each command.
@(test)
test_manager_commands_lists_owners :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    testing.expect(t, manager_load_source(&m, "one", "plugins/one", `thor.on_command("zeta", function() end)`, {}))
    testing.expect(t, manager_load_source(&m, "two", "plugins/two", `thor.on_command("alpha", function() end)`, {}))
    list := manager_commands(&m)
    testing.expect_value(t, len(list), 2)
    testing.expect_value(t, manager_command_count(&m), 2)
    testing.expect(t, list[0].name == "alpha" && list[0].plugin_id == "two", "alpha is first and belongs to two")
    testing.expect(t, list[1].name == "zeta" && list[1].plugin_id == "one", "zeta belongs to one")
}

// A language name resolves to an extension that routes back to it, case
// ignored; an extension passes through; an unknown name gives "".
@(test)
test_language_key_by_name :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    key := language_key(&m, "fasm")
    testing.expect(t, key != "", "FASM has a key")
    testing.expect_value(t, language_name(&m, key), "FASM")
    testing.expect_value(t, language_name(&m, language_key(&m, "Assembly")), "Assembly")
    testing.expect_value(t, language_key(&m, ".odin"), ".odin")
    testing.expect_value(t, language_key(&m, ".nothing"), "")
    testing.expect_value(t, language_key(&m, "No Such Language"), "")

    names    := language_names(&m, context.temp_allocator)
    has_fasm := false
    for name, i in names {
        has_fasm ||= name == "FASM"
        if i > 0 {
            testing.expect(
                t,
                strings.to_lower(names[i - 1], context.temp_allocator) < strings.to_lower(name, context.temp_allocator),
                "names sorted and unique",
            )
        }
    }
    testing.expect(t, has_fasm, "FASM listed")
}

// A source past LARGE_SOURCE_BYTES is parsed one window at a time: the spans
// stay inside the window, with offsets in the whole source, and a lexer that
// reads the whole source is skipped.
@(test)
test_large_source_highlights_one_window :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)
    testing.expect(t, supports(&m, ".odin"), "odin language registered")

    b := strings.builder_make()
    defer strings.builder_destroy(&b)
    for strings.builder_len(b) < LARGE_SOURCE_BYTES + 1024 {
        strings.write_string(&b, "value :: proc(x: int) -> int { return x }\n")
    }
    source := strings.to_string(b)

    mid           := len(source) / 2
    spans, lo, hi := highlight_range(&m, "big.odin", source, ".odin", mid, mid + 2000, context.allocator)
    defer spans_free(spans)
    testing.expect(t, len(spans) > 0, "the window has spans")
    testing.expect(t, lo <= mid && hi >= mid + 2000 && hi - lo <= LARGE_WINDOW_BYTES + 100, "covered range holds the window")
    for s in spans {
        if s.start < lo || s.end > hi {
            testing.expectf(t, false, "span %d..%d outside %d..%d", s.start, s.end, lo, hi)
            break
        }
    }

    script := `thor.register_language {
        name = "whole", extensions = { ".whole" },
        highlight = function(src) return { { 0, 3, thor.theme.keywords } } end,
    }`
    testing.expect(t, manager_load_source(&m, "whole", "plugins/whole", script, {}), "plugin script runs")
    none, _, _ := highlight_range(&m, "", source, ".whole", 0, 100, context.allocator)
    defer delete(none)
    testing.expect_value(t, len(none), 0)
}

// A one-line minified file does not widen to the whole buffer: the grammar parses
// a bounded window and a line_based lexer is not run.
@(test)
test_one_long_line_stays_windowed :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    b := strings.builder_make()
    defer strings.builder_destroy(&b)
    for strings.builder_len(b) < LARGE_SOURCE_BYTES + 1024 {
        strings.write_string(&b, "value :: 1; ")
    }
    source := strings.to_string(b)

    mid           := len(source) / 2
    spans, lo, hi := highlight_range(&m, "big.odin", source, ".odin", mid, mid + 2000, context.allocator)
    defer spans_free(spans)
    testing.expectf(t, lo <= mid && hi >= mid + 2000 && hi - lo <= LARGE_WINDOW_BYTES, "window %d..%d", lo, hi)

    script := `thor.register_language {
        name = "lines", extensions = { ".lines" }, line_based = true,
        highlight = function(src) return { { 0, 3, thor.theme.keywords } } end,
    }`
    testing.expect(t, manager_load_source(&m, "lines", "plugins/lines", script, {}), "plugin script runs")
    none, none_lo, none_hi := highlight_range(&m, "", source, ".lines", mid, mid + 2000, context.temp_allocator)
    testing.expect_value(t, len(none), 0)
    testing.expect_value(t, none_hi - none_lo, 0)

    short                  := "a\nbcdef\ng"
    some, some_lo, some_hi := highlight_range(&m, "", short, ".lines", 3, 4, context.temp_allocator)
    testing.expect_value(t, len(some), 1)
    testing.expect_value(t, some_lo, 2)
    testing.expect_value(t, some_hi, 8)
}

// A linter returns its items; one without the `lint` permission has no thor.lint to register with.
@(test)
test_lint_register_and_run :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `thor.lint.register("odin", function(path, text)
	local out = {}
	local line = 1
	for l in (text .. "\n"):gmatch("(.-)\n") do
		local at = l:find("TODO", 1, true)
		if at then
			out[#out + 1] = { line = line, col = at, end_col = at + 4, message = "todo in " .. path, severity = "hint" }
		end
		line = line + 1
	end
	out[#out + 1] = { line = 0, message = "dropped" }
	return out
end)`
    testing.expect(t, manager_load_source(&m, "todo", "plugins/todo", script, {.Lint}), "plugin script runs")
    testing.expect(t, manager_has_linters(&m, ".odin"))
    testing.expect(t, !manager_has_linters(&m, ".c"))

    items := manager_run_linters(&m, ".odin", "a.odin", "x := 1\n// TODO fix\n", context.temp_allocator)
    if testing.expect_value(t, len(items), 1) {
        testing.expect_value(t, items[0].line, 2)
        testing.expect_value(t, items[0].col, 4)
        testing.expect_value(t, items[0].end_col, 8)
        testing.expect_value(t, items[0].message, "todo in a.odin")
        testing.expect_value(t, items[0].severity, Lint_Severity.Hint)
        testing.expect_value(t, manager_plugin_id(&m, items[0].owner), "todo")
    }

    quiet := `if thor.lint then thor.lint.register("*", function() return {} end) end`
    testing.expect(t, manager_load_source(&m, "quiet", "plugins/quiet", quiet, {}), "plugin script runs")
    testing.expect(t, !manager_has_linters(&m, ".c"), "a permission-free plugin registered a linter")
}

// Frees spans and the roles a native engine allocates with them.
spans_free :: proc(spans: []Span) {
    for s in spans {
        delete(s.role)
    }
    delete(spans)
}

// The opener of a block comment does not close it: `/*/` runs on.
@(test)
test_comment_opener_is_no_closer :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    manager_load(&m)

    Case :: struct {
        key: string,
        src: string,
    }
    cases := []Case{
        {".css", "/*/ open\nstill */\n"},
        {".slang", "/*/ open\nstill */\n"},
        {".groovy", "/*/ open\nstill */\n"},
        {".ps1", "<#> open\nstill #>\n"},
        {".css", "/**/ .foo { }\n/* a\nstill */\n"},
    }
    for c in cases {
        spans := highlight(&m, "", c.src, c.key, context.allocator)
        defer {
            for s in spans {
                delete(s.role)
            }
            delete(spans)
        }
        testing.expectf(t, role_covering(spans, c.src, "still") == "comments", "%s %q: the comment ended early", c.key, c.src)
        if at := strings.index(c.src, "open"); at >= 0 {
            testing.expectf(t, role_covering(spans, c.src, "open") == "comments", "%s %q: the comment ended at its opener", c.key, c.src)
        }
    }
}
