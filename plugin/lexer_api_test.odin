package plugin

import "base:runtime"
import "core:log"
import "core:testing"

// thor.lexer gives nil and a message for an unknown scope and for a pattern the engine cannot run.
@(test)
test_lexer_rejects_bad_definitions :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `
        local g, err = thor.lexer { keywords = { nonsense = { "a" } } }
        if g ~= nil or type(err) ~= "string" then error("bad scope accepted") end
        g, err = thor.lexer { patterns = { { match = "a(?=b)", scope = "keyword" } } }
        if g ~= nil or type(err) ~= "string" then error("bad pattern accepted") end
        g, err = thor.lexer { patterns = { { match = "a+?", scope = "keyword" } } }
        if g ~= nil or type(err) ~= "string" then error("non-greedy pattern accepted") end
        g, err = thor.lexer { keywords = { keyword = { "a" } } }
        if g == nil then error("good lexer refused: " .. tostring(err)) end
    `
    testing.expect(t, manager_load_source(&m, "bad", "plugins/bad", script, {}), "the checks in the script pass")
}

// A lexer language highlights through its scopes and folds over its brackets.
@(test)
test_lexer_language_highlights_and_folds :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `thor.register_language {
        name = "Toy", extensions = { ".toy" },
        grammar = thor.lexer {
            keywords = { keyword = { "fn" } },
            comments = { line = "//" },
            strings  = { { '"', escape = "\\" } },
            brackets = { { "{", "}" } },
        },
    }`
    testing.expect(t, manager_load_source(&m, "toy", "plugins/toy", script, {}), "plugin script runs")
    testing.expect(t, supports(&m, ".toy"), "extension registered")

    src   := "fn a {\n    \"s\" // c\n}\n"
    spans := highlight(&m, "a.toy", src, ".toy", context.temp_allocator)
    expect :: proc(t: ^testing.T, spans: []Span, src, needle, want: string) {
        got := role_covering(spans, src, needle)
        testing.expectf(t, got == want, "%q: role %q, want %q", needle, got, want)
    }
    expect(t, spans, src, "fn", "keywords")
    expect(t, spans, src, "\"s\"", "strings")
    expect(t, spans, src, "// c", "comments")

    folds := fold_ranges(&m, "a.toy", src, ".toy", context.temp_allocator)
    testing.expect_value(t, len(folds), 1)
    if len(folds) == 1 {
        testing.expect_value(t, folds[0].start_line, 0)
        testing.expect_value(t, folds[0].end_line, 2)
    }
}

// A hook scopes the token it claims; a hook that fails is turned off and the text stays unscoped.
@(test)
test_lexer_hook :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `
        thor.register_language {
            name = "Hooked", extensions = { ".hk" },
            grammar = thor.lexer {
                patterns = { { match = "@", hook = function(line, pos, state) return pos + 3, "keyword", state end } },
            },
        }
        thor.register_language {
            name = "Broken", extensions = { ".br" },
            grammar = thor.lexer {
                patterns = { { match = "@", hook = function(line, pos, state) error("boom") end } },
            },
        }`
    testing.expect(t, manager_load_source(&m, "hk", "plugins/hk", script, {}), "plugin script runs")

    src   := "x @abc y\n"
    spans := highlight(&m, "a.hk", src, ".hk", context.temp_allocator)
    testing.expect_value(t, role_covering(spans, src, "@abc"), "keywords")

    for _ in 0 ..< 2 {
        broken := highlight(&m, "a.br", src, ".br", context.temp_allocator)
        testing.expect_value(t, role_covering(broken, src, "@abc"), "")
    }
}

// The pattern, string, comment and state options of a grammar table reach the engine.
@(test)
test_lexer_reads_the_context_options :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)

    script := `
        local g, err = thor.lexer { patterns = { { match = "a", branch = "when" } } }
        if g ~= nil or type(err) ~= "string" then error("bad branch accepted") end
        thor.register_language {
            name = "Ctx", extensions = { ".ctx" },
            grammar = thor.lexer {
                main = {
                    keywords = { keyword = { "end", "is" } },
                    comments = { line = "#", word = true },
                    strings  = {
                        { '"', escape = "\\", continues = true, interpolate = { { open = "{", close = "}", before = "$", double = true } } },
                        { "%(", close = ")", multiline = true, nested = true },
                    },
                    brackets = { { "{", "}" } },
                    patterns = {
                        { match = "->", scope = "operator", push = "ret" },
                        { match = [=[\bkey\s+(is)]=], captures = { "type" }, force = true },
                        { match = "@if", scope = "preproc", branch = "if" },
                        { match = "@else", scope = "preproc", branch = "else" },
                        { match = "@end", scope = "preproc", branch = "end" },
                    },
                },
                states = {
                    ret = {
                        inherit = true, eol = true,
                        patterns = { { match = "[{]", back = true, pop = true }, { match = [=[[A-Z]\w*]=], scope = "type" } },
                    },
                },
            },
        }`
    testing.expect(t, manager_load_source(&m, "ctx", "plugins/ctx", script, {}), "the script runs")

    src    := "f -> Foo { Bar }\nBaz a#end #c\nkey is \"x\\\nend\" %(a(b)end)\n@if\n{\n@else\n{\n@end\n}\n"
    spans  := highlight(&m, "", src, ".ctx", context.temp_allocator)
    checks := [][2]string{
        {"Foo", "types"},
        {"Bar", ""},
        {"Baz", ""},
        {"end #", "keywords"},
        {"#c", "comments"},
        {"is", "types"},
        {"end\"", "strings"},
        {"end)", "strings"},
    }
    for c in checks {
        got := role_covering(spans, src, c[0])
        testing.expectf(t, got == c[1], "%q: role %q, want %q", c[0], got, c[1])
    }
    found := false
    for f in fold_ranges(&m, "", src, ".ctx", context.temp_allocator) {
        found ||= f.start_line == 5 && f.end_line == 9
    }
    testing.expect(t, found, "the first branch folds to the close after `@end`")
}

@(private = "file")
count_logs :: proc(data: rawptr, level: runtime.Logger_Level, text: string, options: runtime.Logger_Options, location := #caller_location) {
    (^int)(data)^ += 1
}

// A message of a Lua callback goes to the logger the manager was made with.
@(test)
test_callback_messages_reach_the_logger :: proc(t: ^testing.T) {
    count := 0
    m: Manager
    {
        context.logger = log.Logger{count_logs, &count, .Debug, nil}
        manager_init(&m)
    }
    defer manager_destroy(&m)
    testing.expect(t, manager_load_source(&m, "bad", "plugins/bad", `thor.lexer { patterns = { { match = "(" , scope = "keyword" } } }`, {}), "the script runs")
    testing.expect(t, count > 0, "the grammar error was logged")
}
