package lexer

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:text/regex"

@(private = "file")
Seen :: struct {
    text:  string,
    scope: Scope,
}

@(private = "file")
must_compile :: proc(t: ^testing.T, def: Grammar_Def, loc := #caller_location) -> ^Grammar {
    g, err := compile(def)
    if e, bad := err.?; bad {
        testing.expectf(t, false, "compile: %s", e.message, loc = loc)
        compile_error_destroy(e)
        return nil
    }
    return g
}

@(private = "file")
lex_all :: proc(g: ^Grammar, src: string) -> []Seen {
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))
    out := make([dynamic]Seen, context.temp_allocator)
    for tok in doc_tokens(&doc, 0, len(src), context.temp_allocator) {
        append(&out, Seen{src[tok.start:tok.end], tok.scope})
    }
    return out[:]
}

@(private = "file")
scope_of :: proc(seen: []Seen, text: string) -> Scope {
    for s in seen {
        if s.text == text {
            return s.scope
        }
    }
    return .None
}

@(private = "file")
c_def :: proc() -> Grammar_Def {
    keywords := [?]string{"if", "else", "return", "struct", "fn"}
    types    := [?]string{"int", "char"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = tclone(keywords[:])}, {scope = .Type, words = tclone(types[:])}}
    strs     := [?]String_Def{{open = "\"", escape = "\\"}, {open = "'", escape = "\\", scope = .Character}}
    line     := [?]string{"//"}
    docs     := [?]string{"///"}
    ops      := [?]string{"->", "==", "=", "+", "-", "*", "/", ";", ","}
    brackets := [?][2]string{{"{", "}"}, {"(", ")"}}
    declares := [?]Declare_Def{{keyword = "struct", scope = .Type}, {keyword = "fn", scope = .Function}}
    patterns := [?]Pattern_Def{{match = `^#\s*\w+`, scope = .Preproc, hook = -1}}
    nums, _  := number_preset("c")
    return Grammar_Def{
        name = "c",
        main = {
            keywords = tclone(kw[:]),
            numbers = nums,
            strings = tclone(strs[:]),
            comments = {line = tclone(line[:]), doc = tclone(docs[:]), block = {"/*", "*/"}},
            operators = tclone(ops[:]),
            brackets = tclone(brackets[:]),
            calls = "(",
            declares = tclone(declares[:]),
            patterns = tclone(patterns[:]),
        },
    }
}

@(private = "file")
tclone :: proc(s: []$T) -> []T {
    return slice.clone(s, context.temp_allocator)
}

@(test)
test_primitives :: proc(t: ^testing.T) {
    g := must_compile(t, c_def())
    defer grammar_destroy(g)
    src  := "#include <x>\nstruct Point { int x; };\n/// doc\nint main() { return add(0x1F, 2.5e3) + 'c'; } // done\nfn helper\n\"a\\n\"\n"
    seen := lex_all(g, src)
    testing.expect_value(t, scope_of(seen, "#include"), Scope.Preproc)
    testing.expect_value(t, scope_of(seen, "struct"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "Point"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "int"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "/// doc"), Scope.Doc)
    testing.expect_value(t, scope_of(seen, "main"), Scope.Function)
    testing.expect_value(t, scope_of(seen, "add"), Scope.Function)
    testing.expect_value(t, scope_of(seen, "return"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "0x1F"), Scope.Number)
    testing.expect_value(t, scope_of(seen, "2.5e3"), Scope.Number)
    testing.expect_value(t, scope_of(seen, "'c'"), Scope.Character)
    testing.expect_value(t, scope_of(seen, "// done"), Scope.Comment)
    testing.expect_value(t, scope_of(seen, "helper"), Scope.Function)
    testing.expect_value(t, scope_of(seen, "\\n"), Scope.Escape)
    testing.expect_value(t, scope_of(seen, "+"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "{"), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, "x"), Scope.None)
}

@(test)
test_block_comment_and_folds :: proc(t: ^testing.T) {
    g := must_compile(t, c_def())
    defer grammar_destroy(g)
    src := "int a; /* one\ntwo\nthree */ int b;\nfn f() {\n  x;\n}\n"
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))
    seen := make([dynamic]Seen, context.temp_allocator)
    for tok in doc_tokens(&doc, 0, len(src), context.temp_allocator) {
        append(&seen, Seen{src[tok.start:tok.end], tok.scope})
    }
    testing.expect_value(t, scope_of(seen[:], "/* one"), Scope.Comment)
    testing.expect_value(t, scope_of(seen[:], "two"), Scope.Comment)
    testing.expect_value(t, scope_of(seen[:], "three */"), Scope.Comment)
    testing.expect_value(t, scope_of(seen[:], "b"), Scope.None)
    testing.expect_value(t, doc.states[1].ctx != 0, true)
    testing.expect_value(t, doc.states[3].ctx, u16(0))

    folds := doc_folds(&doc, src, context.temp_allocator)
    testing.expect_value(t, len(folds), 2)
    if len(folds) == 2 {
        testing.expect_value(t, folds[0], Fold{0, 2})
        testing.expect_value(t, folds[1], Fold{3, 5})
    }
}

@(test)
test_raw_strings :: proc(t: ^testing.T) {
    raws := [?]Raw_Def{
        {start = "r", fill = "#", mid = "\"", close_start = "\""},
        {start = "[", fill = "=", mid = "[", close_start = "]", close_end = "]"},
        {start = "R\"", fill = "^( \\\\", mid = "(", close_start = ")", close_end = "\""},
    }
    g    := must_compile(t, {name = "raw", main = {raw = raws[:]}})
    defer grammar_destroy(g)
    src  := "r##\"a \"# b\"## x [==[ ]] ]=] ]==] y R\"tag(\n)\" still\n)tag\" z"
    seen := lex_all(g, src)
    testing.expect_value(t, scope_of(seen, "r##\"a \"# b\"##"), Scope.String)
    testing.expect_value(t, scope_of(seen, "[==[ ]] ]=] ]==]"), Scope.String)
    testing.expect_value(t, scope_of(seen, "R\"tag("), Scope.String)
    testing.expect_value(t, scope_of(seen, ")\" still"), Scope.String)
    testing.expect_value(t, scope_of(seen, ")tag\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "z"), Scope.None)
}

@(test)
test_heredoc :: proc(t: ^testing.T) {
    interps  := [?]Interpolate_Def{{open = "${", close = "}"}, {open = "$"}}
    heredocs := [?]Heredoc_Def{{start = "<<", strip = "-", quotes = "'\"", interpolate = interps[:]}}
    kws      := [?]string{"cat", "echo"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    g        := must_compile(t, {name = "sh", main = {heredoc = heredocs[:], keywords = kw[:]}})
    defer grammar_destroy(g)
    src  := "cat <<-EOF\nhello $name ${x}\n\tEOF\necho <<'END'\nraw $no\nEND\necho"
    seen := lex_all(g, src)
    testing.expect_value(t, scope_of(seen, "<<-"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "EOF"), Scope.Tag)
    testing.expect_value(t, scope_of(seen, "hello "), Scope.String)
    testing.expect_value(t, scope_of(seen, "$name"), Scope.Variable)
    testing.expect_value(t, scope_of(seen, "${"), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, "raw $no"), Scope.String)
    testing.expect_value(t, scope_of(seen, "END"), Scope.Tag)
    last := seen[len(seen) - 1]
    testing.expect_value(t, last.text, "echo")
    testing.expect_value(t, last.scope, Scope.Keyword)
}

@(test)
test_heredoc_strip_set_and_trailing :: proc(t: ^testing.T) {
    heredocs := [?]Heredoc_Def{{start = "<<", strip = "-~"}, {start = "#string", indent = true, trailing = true}}
    ops      := [?]string{";"}
    g        := must_compile(t, {name = "hd", main = {heredoc = heredocs[:], operators = ops[:]}})
    defer grammar_destroy(g)
    src  := "x <<~EOS\n  body\n  EOS\ny #string END\n    text\n    END;\nz"
    seen := lex_all(g, src)
    testing.expect_value(t, scope_of(seen, "<<~"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "  body"), Scope.String)
    testing.expect_value(t, scope_of(seen, "    text"), Scope.String)
    testing.expect_value(t, scope_of(seen, ";"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "END"), Scope.Tag)
    tags := 0
    for s in seen {
        if s.scope == .Tag {
            tags += 1
        }
    }
    testing.expect_value(t, tags, 4)
}

@(test)
test_opener_beats_equal_pattern :: proc(t: ^testing.T) {
    heredocs := [?]Heredoc_Def{{start = "#string", indent = true}}
    patterns := [?]Pattern_Def{{match = `#[a-z]+`, scope = .Preproc, hook = -1}}
    g        := must_compile(t, {name = "op", main = {heredoc = heredocs[:], patterns = patterns[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "#load x\n#string END\nbody\nEND\n#stringly")
    testing.expect_value(t, scope_of(seen, "#load"), Scope.Preproc)
    testing.expect_value(t, scope_of(seen, "#string"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "body"), Scope.String)
    testing.expect_value(t, scope_of(seen, "#stringly"), Scope.Preproc)
}

@(test)
test_keyword_beats_same_word_pattern :: proc(t: ^testing.T) {
    words    := [?]string{"NaN"}
    kw       := [?]Keyword_Def{{scope = .Constant, words = words[:]}}
    patterns := [?]Pattern_Def{{match = `[A-Z]\w*`, scope = .Type, hook = -1}}
    g        := must_compile(t, {name = "kw", main = {keywords = kw[:], patterns = patterns[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "NaN Number NaNs")
    testing.expect_value(t, scope_of(seen, "NaN"), Scope.Constant)
    testing.expect_value(t, scope_of(seen, "Number"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "NaNs"), Scope.Type)
}

@(test)
test_doubled_quote_escape :: proc(t: ^testing.T) {
    strs := [?]String_Def{{open = "'", escape = "''"}}
    g    := must_compile(t, {name = "pas", main = {strings = strs[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "x := 'it''s'; y := ''''")
    testing.expect_value(t, scope_of(seen, "'it"), Scope.String)
    testing.expect_value(t, scope_of(seen, "s'"), Scope.String)
    escapes := 0
    for s in seen {
        if s.scope == .Escape {
            testing.expect_value(t, s.text, "''")
            escapes += 1
        }
    }
    testing.expect_value(t, escapes, 2)
}

@(test)
test_pattern_lookahead :: proc(t: ^testing.T) {
    caps     := [?]Scope{.Function}
    patterns := [?]Pattern_Def{{match = `([A-Za-z_]\w*)\s*::\s*\(`, captures = caps[:], lookahead = true, hook = -1}}
    ops      := [?]string{"::"}
    brackets := [?][2]string{{"(", ")"}}
    g        := must_compile(t, {name = "la", main = {patterns = patterns[:], operators = ops[:], brackets = brackets[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "fib :: (n)")
    testing.expect_value(t, scope_of(seen, "fib"), Scope.Function)
    testing.expect_value(t, scope_of(seen, "::"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "("), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, ")"), Scope.Punctuation)

    bad       := [?]Pattern_Def{{match = `x`, lookahead = true, hook = -1}}
    _, err    := compile({name = "bad", main = {patterns = bad[:]}})
    e, failed := err.?
    testing.expect(t, failed, "lookahead without captures compiles")
    if failed {
        compile_error_destroy(e)
    }
}

@(test)
test_pattern_relex :: proc(t: ^testing.T) {
    caps     := [?]Scope{.Type, .Type}
    hash     := [?]Scope{.Type}
    patterns := [?]Pattern_Def{
        {match = `cast\s*\(\s*\*?(\w+)`, captures = caps[:1], relex = true, hook = -1},
        {match = `->\s*(\w+)(?:\s*,\s*(\w+))?`, captures = caps[:], relex = true, hook = -1},
        {match = `#\w+`, scope = .Preproc, hook = -1},
        {match = `@\s*#\w+\s+(\w+)`, captures = hash[:], relex = true, hook = -1},
        {match = `(\w+)?!`, captures = hash[:], relex = true, hook = -1},
    }
    kws      := [?]Keyword_Def{{scope = .Keyword, words = {"cast"}}}
    ops      := [?]string{"->", "*", ",", "!", "@"}
    brackets := [?][2]string{{"(", ")"}}
    g        := must_compile(t, {name = "rx", main = {keywords = kws[:], patterns = patterns[:], operators = ops[:], brackets = brackets[:]}})
    defer grammar_destroy(g)

    seen := lex_all(g, "cast(*Foo) -> A, B @ #type C !")
    testing.expect_value(t, scope_of(seen, "cast"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "("), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, "*"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "Foo"), Scope.Type)
    testing.expect_value(t, scope_of(seen, ")"), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, "->"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "A"), Scope.Type)
    testing.expect_value(t, scope_of(seen, ","), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "B"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "@"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "#type"), Scope.Preproc)
    testing.expect_value(t, scope_of(seen, "C"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "!"), Scope.Operator)

    src := "cast(Foo\n)\n"
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))
    folds := doc_folds(&doc, src, context.temp_allocator)
    testing.expect_value(t, len(folds), 1)

    bad       := [?]Pattern_Def{{match = `x`, relex = true, hook = -1}}
    _, err    := compile({name = "bad", main = {patterns = bad[:]}})
    e, failed := err.?
    testing.expect(t, failed, "relex without captures compiles")
    if failed {
        compile_error_destroy(e)
    }
}

@(test)
test_capture_after_unmatched_group :: proc(t: ^testing.T) {
    caps     := [?]Scope{.Keyword, .Type}
    patterns := [?]Pattern_Def{
        {match = `(let\s+)?(\w+)!`, captures = caps[:], hook = -1},
        {match = `<(pub\s+)?(\w+)>`, captures = caps[:], relex = true, hook = -1},
    }
    g        := must_compile(t, {name = "cap", main = {patterns = patterns[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "x! let y! <z> <pub w>")
    testing.expect_value(t, scope_of(seen, "x"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "y"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "z"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "w"), Scope.Type)
    // Twice, so the second pass reads the capture cache.
    again := lex_all(g, "x! <z>")
    testing.expect_value(t, scope_of(again, "x"), Scope.Type)
    testing.expect_value(t, scope_of(again, "z"), Scope.Type)
}

@(test)
test_nested_comments :: proc(t: ^testing.T) {
    g := must_compile(t, {name = "n", main = {comments = {block = {"/*", "*/"}, nested = true}}})
    defer grammar_destroy(g)
    seen := lex_all(g, "/* a /* b */ c */ d")
    testing.expect_value(t, scope_of(seen, "/* a /* b */ c */"), Scope.Comment)
    testing.expect_value(t, scope_of(seen, "d"), Scope.None)
}

@(test)
test_states_and_depth :: proc(t: ^testing.T) {
    main_pats := [?]Pattern_Def{{match = `\[`, scope = .Keyword, push = "section", hook = -1}}
    sec_pats  := [?]Pattern_Def{
        {match = `\]`, scope = .Keyword, pop = true, hook = -1},
        {match = `\[`, scope = .Keyword, push = "section", hook = -1},
        {match = `\w+`, scope = .Heading, hook = -1},
    }
    states    := [?]State_Def{{name = "section", patterns = sec_pats[:]}}
    g         := must_compile(t, {name = "ini", main = {patterns = main_pats[:]}, states = states[:]})
    defer grammar_destroy(g)
    seen := lex_all(g, "[core] key")
    testing.expect_value(t, scope_of(seen, "core"), Scope.Heading)
    testing.expect_value(t, scope_of(seen, "key"), Scope.None)

    // A push past the cap is ignored; the stack stays usable.
    deep := strings.repeat("[", MAX_DEPTH + 4, context.temp_allocator)
    seen = lex_all(g, fmt.tprintf("%s x", deep))
    testing.expect_value(t, scope_of(seen, "x"), Scope.Heading)

    bad       := [?]Pattern_Def{{match = `x`, push = "nowhere", hook = -1}}
    _, err    := compile({name = "bad", main = {patterns = bad[:]}})
    e, failed := err.?
    testing.expect(t, failed, "an unknown state is an error")
    if failed {
        compile_error_destroy(e)
    }
}

@(test)
test_case_insensitive :: proc(t: ^testing.T) {
    words := [?]string{"SELECT", "from"}
    kw    := [?]Keyword_Def{{scope = .Keyword, words = words[:]}}
    g     := must_compile(t, {name = "sql", main = {keywords = kw[:], case_insensitive = true}})
    defer grammar_destroy(g)
    seen := lex_all(g, "select x FROM y")
    testing.expect_value(t, scope_of(seen, "select"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "FROM"), Scope.Keyword)
}

@(test)
test_dfa_against_regex :: proc(t: ^testing.T) {
    Case :: struct {
        pattern: string,
        input:   string,
    }
    cases := [?]Case{
        {`ab+c`, "abbbc rest"},
        {`[a-c]+`, "abcabd"},
        {`x?y*z`, "yyyz"},
        {`(foo|foobar)baz`, "foobarbaz!"},
        {`\d{2,3}`, "12345"},
        {`[^"]*`, `abc"d`},
        {`a.c`, "abc"},
        {`\w+`, "héllo world"},
        {`(ab){2}`, "ababab"},
    }
    for c in cases {
        d: Dfa
        dfa_init(&d)
        defer dfa_destroy(&d)
        if e, bad := dfa_add(&d, c.pattern, 0).?; bad {
            testing.expectf(t, false, "%s: %s", c.pattern, e.message)
            delete(e.message)
            continue
        }
        end, _, ok := dfa_match(&d, c.input, 0, true)
        re, rerr   := regex.create(fmt.tprintf("^(?:%s)", c.pattern), {.Unicode})
        testing.expect(t, rerr == nil)
        defer regex.destroy_regex(re)
        cap, matched := regex.match(re, c.input, context.temp_allocator)
        testing.expectf(t, ok == matched, "%s on %q: dfa %v, regex %v", c.pattern, c.input, ok, matched)
        // The DFA takes the longest match; the VM may stop at an earlier one.
        if ok && matched {
            testing.expectf(t, end >= cap.pos[0][1], "%s on %q: dfa end %d, regex end %d", c.pattern, c.input, end, cap.pos[0][1])
        }
    }

    d: Dfa
    dfa_init(&d)
    defer dfa_destroy(&d)
    e, bad := dfa_add(&d, `ab(c`, 0).?
    testing.expect(t, bad, "an unclosed group is an error")
    if bad {
        testing.expect(t, e.offset > 0, "the error names an offset")
        delete(e.message)
    }
    e2, bad2 := dfa_add(&d, `a*?b`, 1).?
    testing.expect(t, bad2, "a non-greedy repeat is an error")
    if bad2 {
        delete(e2.message)
    }
}

@(test)
test_anchors :: proc(t: ^testing.T) {
    pats := [?]Pattern_Def{{match = `\bif\b`, scope = .Keyword, hook = -1}, {match = `;.*$`, scope = .Comment, hook = -1}}
    g    := must_compile(t, {name = "a", main = {patterns = pats[:]}})
    defer grammar_destroy(g)
    seen  := lex_all(g, "if iffy xif ; rest")
    count := 0
    for s in seen {
        if s.scope == .Keyword {
            count += 1
            testing.expect_value(t, s.text, "if")
        }
    }
    testing.expect_value(t, count, 1)
    testing.expect_value(t, scope_of(seen, "; rest"), Scope.Comment)
}

@(private = "file")
same_tokens :: proc(t: ^testing.T, doc: ^Doc, src: string, loc := #caller_location) {
    fresh: Doc
    doc_init(&fresh, doc.grammar, src)
    defer doc_destroy(&fresh)
    doc_lex_until(&fresh, src, doc_line_count(&fresh))
    doc_lex_until(doc, src, doc_line_count(doc))
    a := doc_tokens(doc, 0, len(src), context.temp_allocator)
    b := doc_tokens(&fresh, 0, len(src), context.temp_allocator)
    testing.expectf(t, len(a) == len(b), "token count %d, fresh %d", len(a), len(b), loc = loc)
    for i in 0 ..< min(len(a), len(b)) {
        if a[i] != b[i] {
            testing.expectf(t, false, "token %d: %v, fresh %v", i, a[i], b[i], loc = loc)
            break
        }
    }
    testing.expect_value(t, len(doc.states), len(fresh.states), loc = loc)
    for i in 0 ..< min(len(doc.states), len(fresh.states)) {
        if doc.states[i] != fresh.states[i] {
            testing.expectf(t, false, "state %d differs", i, loc = loc)
            break
        }
    }
}

// Replaces [start, end) of src with text and returns the new source.
@(private = "file")
splice :: proc(src: string, start, end: int, text: string) -> string {
    return strings.concatenate({src[:start], text, src[end:]}, context.temp_allocator)
}

@(test)
test_incremental :: proc(t: ^testing.T) {
    g := must_compile(t, c_def())
    defer grammar_destroy(g)
    b := strings.builder_make(context.temp_allocator)
    for i in 0 ..< 200 {
        fmt.sbprintf(&b, "int v%d = f(%d); // c\n", i, i)
    }
    src := strings.to_string(b)
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))

    // A typed character re-lexes one line and keeps the rest.
    at   := strings.index(src, "v100")
    next := splice(src, at, at, "x")
    doc_edit(&doc, next, at, at, at + 1)
    testing.expect(t, doc_done(&doc), "a one-line edit converges and keeps every line")
    same_tokens(t, &doc, next)
    src = next

    // A typed "/*" changes the state to the end: the lexed prefix stops at relex_to.
    at = strings.index(src, "int v10 ")
    next = splice(src, at, at, "/*")
    doc_edit(&doc, next, at, at, at + 2, relex_to = 20)
    testing.expect(t, doc_valid(&doc) <= 22, "the lex stops past relex_to")
    same_tokens(t, &doc, next)
    src = next

    // Closing it again, and a newline insert and a line join.
    at = strings.index(src, "v150")
    next = splice(src, at, at, "*/")
    doc_edit(&doc, next, at, at, at + 2)
    same_tokens(t, &doc, next)
    src = next

    at = strings.index(src, "v50")
    next = splice(src, at, at, "\n\n")
    doc_edit(&doc, next, at, at, at + 2)
    same_tokens(t, &doc, next)
    src = next

    at = strings.index(src, "v60") - 1
    nl := strings.last_index_byte(src[:at], '\n')
    next = splice(src, nl, nl + 1, "")
    doc_edit(&doc, next, nl, nl + 1, nl)
    same_tokens(t, &doc, next)
}

@(test)
test_interpolation :: proc(t: ^testing.T) {
    interps := [?]Interpolate_Def{{open = "$(", close = ")"}, {open = "$"}}
    strs    := [?]String_Def{{open = "\"", escape = "\\", multiline = true, interpolate = interps[:]}}
    kws     := [?]string{"echo"}
    kw      := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    g       := must_compile(t, {name = "sh", main = {strings = strs[:], keywords = kw[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "\"a $(echo \"in\") $v b\" echo")
    testing.expect_value(t, scope_of(seen, "\"a "), Scope.String)
    testing.expect_value(t, scope_of(seen, "$("), Scope.Punctuation)
    testing.expect_value(t, scope_of(seen, "\"in\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "$v"), Scope.Variable)
    testing.expect_value(t, scope_of(seen, " b\""), Scope.String)
    last := seen[len(seen) - 1]
    testing.expect_value(t, last.scope, Scope.Keyword)

    nested := lex_all(g, "\"$(f (x) (y)) z\"")
    testing.expect_value(t, scope_of(nested, "y"), Scope.None)
    testing.expect_value(t, scope_of(nested, " z\""), Scope.String)
}

@(test)
test_relex_guards :: proc(t: ^testing.T) {
    one      := [?]Scope{.Type}
    two      := [?]Scope{.None, .Type}
    patterns := [?]Pattern_Def{
        {match = `(\w+)\s+\w+\s*;`, captures = one[:], relex = true, hook = -1},
        {match = `(\w+)\s+(\w+)\s*=`, captures = two[:], relex = true, not_keyword = 1, hook = -1},
        {match = `(\w+)\s*:\s*(\w+)\s*\)`, captures = two[:], relex = true, lookahead = true, hook = -1},
        {match = `\)\s*:\s*(\w+)`, captures = one[:], relex = true, hook = -1},
    }
    interps  := [?]Interpolate_Def{{open = "${", close = "}"}}
    strs     := [?]String_Def{{open = "`", escape = "\\", interpolate = interps[:]}, {open = "\"", escape = "\\"}}
    kws      := [?]Keyword_Def{{scope = .Keyword, words = {"return", "var"}}}
    ops      := [?]string{"=", ";", ":", "(", ")"}
    g        := must_compile(t, {name = "rg", main = {keywords = kws[:], patterns = patterns[:], strings = strs[:], operators = ops[:]}})
    defer grammar_destroy(g)

    seen := lex_all(g, "Foo a; return b; x Bar = var Baz = 1; `${Qux c;}` \"\\x41\\101\\u{1F600}z\"")
    testing.expect_value(t, scope_of(seen, "Foo"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "return"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "Bar"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "Baz"), Scope.None)
    testing.expect_value(t, scope_of(seen, "Qux"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "\\x41"), Scope.Escape)
    testing.expect_value(t, scope_of(seen, "\\101"), Scope.Escape)
    testing.expect_value(t, scope_of(seen, "\\u{1F600}"), Scope.Escape)
    testing.expect_value(t, scope_of(seen, "z\""), Scope.String)

    // A skipped last capture still ends a lookahead token, so the next rule starts at `)`.
    seen = lex_all(g, "f(c: var): Ret")
    testing.expect_value(t, scope_of(seen, "var"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "Ret"), Scope.Type)
}

@(test)
test_indent_folds :: proc(t: ^testing.T) {
    g := must_compile(t, {name = "py", main = {indent_blocks = true}})
    defer grammar_destroy(g)
    src := "def f():\n    a\n\n    b\nc\n"
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))
    folds := doc_folds(&doc, src, context.temp_allocator)
    testing.expect_value(t, len(folds), 1)
    if len(folds) == 1 {
        testing.expect_value(t, folds[0], Fold{0, 3})
    }

    // A string line at column 0 does not end the block.
    strs := [?]String_Def{{open = `"""`, close = `"""`, multiline = true}}
    gs   := must_compile(t, {name = "py2", main = {indent_blocks = true, strings = strs[:]}})
    defer grammar_destroy(gs)
    src2 := "def f():\n    s = \"\"\"\nx\n\"\"\"\n    b\nc\n"
    doc2: Doc
    doc_init(&doc2, gs, src2)
    defer doc_destroy(&doc2)
    doc_lex_until(&doc2, src2, doc_line_count(&doc2))
    folds2 := doc_folds(&doc2, src2, context.temp_allocator)
    testing.expect(t, slice.contains(folds2, Fold{0, 4}))
}

@(private = "file")
test_hook :: proc(data: rawptr, hook: int, src: string, pos: int, state: u16) -> (end: int, scope: Scope, new_state: u16, ok: bool) {
    return pos + 3, .Attribute, state + 1, true
}

@(test)
test_hook_token :: proc(t: ^testing.T) {
    pats := [?]Pattern_Def{{match = `@`, hook = 7}}
    g    := must_compile(t, {name = "h", main = {patterns = pats[:]}})
    defer grammar_destroy(g)
    testing.expect(t, grammar_has_hook(g))
    src := "x @abc y"
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc.hook = test_hook
    doc_lex_until(&doc, src, 1)
    toks := doc_tokens(&doc, 0, len(src), context.temp_allocator)
    testing.expect_value(t, len(toks), 1)
    if len(toks) == 1 {
        testing.expect_value(t, src[toks[0].start:toks[0].end], "@ab")
        testing.expect_value(t, toks[0].scope, Scope.Attribute)
    }
    testing.expect_value(t, doc.states[1].delim, u16(1))
}

// Folds of a grammar over `src`, lexed whole.
@(private = "file")
folds_of :: proc(g: ^Grammar, src: string) -> []Fold {
    doc: Doc
    doc_init(&doc, g, src)
    defer doc_destroy(&doc)
    doc_lex_until(&doc, src, doc_line_count(&doc))
    return doc_folds(&doc, src, context.temp_allocator)
}

// A statement bracket word opens only where a statement starts; a word after `.` or before `:` is no bracket.
@(test)
test_statement_brackets :: proc(t: ^testing.T) {
    kws      := [?]string{"def", "if", "end", "return"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    ops      := [?]string{"=", "."}
    brackets := [?][2]string{{"def", "end"}, {"if", "end"}}
    stmt     := [?]string{"if"}
    g        := must_compile(t, {name = "rb", main = {keywords = kw[:], operators = ops[:], brackets = brackets[:], statement = stmt[:]}})
    defer grammar_destroy(g)
    src   := "def a\n  return if x\n  y = if z\n    1\n  end\n  r.end\n  f(end: 2)\n  if w\n    2\n  end\nend\n"
    folds := folds_of(g, src)
    testing.expect_value(t, len(folds), 3)
    if len(folds) == 3 {
        testing.expect_value(t, folds[0], Fold{0, 10})
        testing.expect_value(t, folds[1], Fold{2, 4})
        testing.expect_value(t, folds[2], Fold{7, 9})
    }

    bad := [?]string{"while"}
    if _, err := compile({name = "bad", main = {keywords = kw[:], brackets = brackets[:], statement = bad[:]}}); err != nil {
        compile_error_destroy(err.?)
    } else {
        testing.expect(t, false, "a statement word that opens no pair is an error")
    }
}

// A pattern with `open` or `close` flags its first token, so a pushed state can be a fold.
@(test)
test_pattern_open_close :: proc(t: ^testing.T) {
    kws      := [?]string{"case", "in"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    opens    := [?]Scope{.Keyword, .Keyword}
    patterns := [?]Pattern_Def{
        {match = `\b(case)\s[^\n]*\s(in)\b`, captures = opens[:], relex = true, open = true, hook = -1},
        {match = `\besac\b`, scope = .Keyword, close = true, hook = -1},
    }
    g        := must_compile(t, {name = "sh", main = {keywords = kw[:], patterns = patterns[:]}})
    defer grammar_destroy(g)
    folds := folds_of(g, "x\ncase $a in\n  b) y ;;\nesac\n")
    testing.expect_value(t, len(folds), 1)
    if len(folds) == 1 {
        testing.expect_value(t, folds[0], Fold{1, 3})
    }
}

// A string closed inside the interpolation of a heredoc keeps the heredoc's end tag.
@(test)
test_heredoc_string_in_interpolation :: proc(t: ^testing.T) {
    interps  := [?]Interpolate_Def{{open = "#{", close = "}"}}
    heredocs := [?]Heredoc_Def{{start = "<<", strip = "~", interpolate = interps[:]}}
    strs     := [?]String_Def{{open = "\"", escape = "\\"}}
    kws      := [?]string{"end"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    g        := must_compile(t, {name = "rb", main = {heredoc = heredocs[:], strings = strs[:], keywords = kw[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "x(<<~DATA)\n  #{k || \"l\"}: v\n  DATA\nend\n")
    testing.expect_value(t, scope_of(seen, "\"l\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "DATA"), Scope.Tag)
    last := seen[len(seen) - 1]
    testing.expect_value(t, last.text, "end")
    testing.expect_value(t, last.scope, Scope.Keyword)
}

// A statement closer closes only where a statement starts: shell `echo done` does not end the loop.
@(test)
test_statement_closer :: proc(t: ^testing.T) {
    kws      := [?]string{"for", "do", "done", "echo"}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = kws[:]}}
    ops      := [?]string{";"}
    brackets := [?][2]string{{"do", "done"}}
    stmt     := [?]string{"done"}
    g        := must_compile(t, {name = "sh", main = {keywords = kw[:], operators = ops[:], brackets = brackets[:], statement = stmt[:]}})
    defer grammar_destroy(g)
    folds := folds_of(g, "for x; do\n  echo done\n  y; done\nz\n")
    testing.expect_value(t, len(folds), 1)
    if len(folds) == 1 {
        testing.expect_value(t, folds[0], Fold{0, 2})
    }
}

// A `back` rule changes the state and the text is lexed again there; an `eol` state ends with its line.
@(test)
test_back_and_eol_state :: proc(t: ^testing.T) {
    main_pats := [?]Pattern_Def{{match = ":", scope = .Operator, push = "ty", hook = -1}}
    ty_pats   := [?]Pattern_Def{{match = `[;={]`, pop = true, back = true, hook = -1}, {match = `\w+`, scope = .Type, hook = -1}}
    ops       := [?]string{"=", ";"}
    states    := [?]State_Def{{name = "ty", eol = true, patterns = ty_pats[:]}}
    g         := must_compile(t, Grammar_Def{name = "back", main = {operators = ops[:], patterns = main_pats[:]}, states = states[:]})
    defer grammar_destroy(g)
    seen := lex_all(g, "a: map of x = b\nc: long list\nd")
    testing.expect_value(t, scope_of(seen, "map"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "x"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "="), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "b"), Scope.None)
    testing.expect_value(t, scope_of(seen, "list"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "d"), Scope.None)

    // Two states that send the text to each other end.
    loop_a := [?]Pattern_Def{{match = "x", set = "b", back = true, hook = -1}}
    loop_b := [?]Pattern_Def{{match = "x", set = "a", back = true, hook = -1}}
    start  := [?]Pattern_Def{{match = "x", push = "a", back = true, hook = -1}}
    loops  := [?]State_Def{{name = "a", patterns = loop_a[:]}, {name = "b", patterns = loop_b[:]}}
    l      := must_compile(t, Grammar_Def{name = "loop", main = {patterns = start[:]}, states = loops[:]})
    defer grammar_destroy(l)
    lex_all(l, "xx x\nx")

    bad       := [?]Pattern_Def{{match = "x", back = true, hook = -1}}
    _, err    := compile(Grammar_Def{name = "bad", main = {patterns = bad[:]}})
    e, failed := err.?
    testing.expect(t, failed, "`back` with no state change is refused")
    compile_error_destroy(e)
}

// A pattern may hold more than nine groups; one past the limit is an error with its offset.
@(test)
test_many_captures :: proc(t: ^testing.T) {
    caps: [12]Scope
    for &c in caps {
        c = .Type
    }
    pats := [?]Pattern_Def{{match = `(a)?(b|bb)(c)(d)(e)(f)(g)(h)(i)(j)(k)([(#])`, captures = caps[:], hook = -1}}
    g    := must_compile(t, Grammar_Def{name = "many", main = {patterns = pats[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "bbcdefghijk#")
    testing.expect_value(t, len(seen), 11)
    testing.expect_value(t, scope_of(seen, "bb"), Scope.Type)
    testing.expect_value(t, scope_of(seen, "#"), Scope.Type)

    long      := strings.repeat("(a)", MAX_CAPTURES + 1, context.temp_allocator)
    bad       := [?]Pattern_Def{{match = long, captures = caps[:], hook = -1}}
    _, err    := compile(Grammar_Def{name = "bad", main = {patterns = bad[:]}})
    e, failed := err.?
    testing.expect(t, failed && strings.contains(e.message, "capture groups"), "too many groups are refused")
    compile_error_destroy(e)

    // The offset counts bytes of the pattern as written.
    typo := [?]Pattern_Def{{match = `(a)(b)c(`, captures = caps[:], hook = -1}}
    _, err = compile(Grammar_Def{name = "typo", main = {patterns = typo[:]}})
    e, failed = err.?
    testing.expect(t, failed && e.offset > 0 && e.offset <= 8, "the offset lies in the pattern")
    compile_error_destroy(e)
}

// A `force` rule keeps its scope over a keyword, and an empty capture leaves the keyword plain.
@(test)
test_force_over_keyword :: proc(t: ^testing.T) {
    kw   := [?]Keyword_Def{{scope = .Keyword, words = {"do", "type", "as"}}}
    caps := [?]Scope{.None}
    pats := [?]Pattern_Def{
        {match = `(type|as)\s*:`, captures = caps[:], relex = true, force = true, hook = -1},
        {match = `do\b`, scope = .Constant, force = true, hook = -1},
    }
    ops  := [?]string{":"}
    g    := must_compile(t, Grammar_Def{name = "force", main = {keywords = kw[:], operators = ops[:], patterns = pats[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "type: do as")
    testing.expect_value(t, scope_of(seen, "type"), Scope.None)
    testing.expect_value(t, scope_of(seen, ":"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "do"), Scope.Constant)
    testing.expect_value(t, scope_of(seen, "as"), Scope.Keyword)
}

// A bracket both branches of a conditional block open or close counts once.
@(test)
test_conditional_branches :: proc(t: ^testing.T) {
    def  := c_def()
    pats := [?]Pattern_Def{
        {match = `^#\s*if.*`, scope = .Preproc, branch = .If, hook = -1},
        {match = `^#\s*(?:else|elif).*`, scope = .Preproc, branch = .Else, hook = -1},
        {match = `^#\s*endif`, scope = .Preproc, branch = .End, hook = -1},
    }
    def.main.patterns = pats[:]
    g := must_compile(t, def)
    defer grammar_destroy(g)
    check :: proc(t: ^testing.T, g: ^Grammar, src: string, want: []Fold, loc := #caller_location) {
        doc: Doc
        doc_init(&doc, g, src)
        defer doc_destroy(&doc)
        doc_lex_until(&doc, src, doc_line_count(&doc))
        folds := doc_folds(&doc, src, context.temp_allocator)
        testing.expectf(t, slice.equal(folds, want), "%q: folds %v, want %v", src, folds, want, loc = loc)
        for tok in doc.tokens {
            testing.expect(t, .Error not_in tok.flags, "no stray close", loc = loc)
        }
    }
    check(t, g, "f {\n#if A\nif {\n#elif B\nif {\n#else\nif {\n#endif\nx\n}\n}\ng {\n}\n", {{0, 10}, {2, 9}, {11, 12}})
    check(t, g, "f {\ng {\n#if A\n}\n#else\n}\n#endif\n}\n", {{0, 7}, {1, 3}})
    // A first branch with no bracket leaves the tree to the next one.
    check(t, g, "f {\n#if A\nx\n#else\n}\n#endif\ng {\n}\n", {{0, 4}, {6, 7}})
    check(t, g, "#if A\nf {\n#endif\nx\n#if A\n}\n#endif\n", {{1, 5}})
    check(t, g, "f {\n#if A\nif {\n#else\nif {\n#if B\n{\n}\n}\n#endif\ny {\n}\n#endif\n}\n}\n", {{0, 14}, {2, 13}, {4, 8}, {6, 7}, {10, 11}})
}

// A doubled interpolation opener is text, a line that ends with the escape continues the string, and
// a quote before a triple-quote close belongs to the string.
@(test)
test_string_edges :: proc(t: ^testing.T) {
    interp := [?]Interpolate_Def{{open = "{", close = "}", double = true}}
    strs   := [?]String_Def{{open = `"`, escape = `\`, continues = true, interpolate = interp[:]}, {open = `"""`, multiline = true}}
    kw     := [?]Keyword_Def{{scope = .Keyword, words = {"if"}}}
    g      := must_compile(t, Grammar_Def{name = "edge", main = {strings = strs[:], keywords = kw[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "\"{{if}} {if}\" if")
    testing.expect_value(t, scope_of(seen, "{{"), Scope.Escape)
    testing.expect_value(t, scope_of(seen, "if}} "), Scope.String)
    testing.expect_value(t, scope_of(seen, "if"), Scope.Keyword)
    for src in ([?]string{"\"a\\\nif b\" if\nif", "\"a\\\r\nif b\" if\nif"}) {
        seen = lex_all(g, src)
        testing.expect_value(t, scope_of(seen, "if b\""), Scope.String)
        testing.expect_value(t, scope_of(seen, "if"), Scope.Keyword)
    }
    seen = lex_all(g, "\"open\nif")
    testing.expect_value(t, scope_of(seen, "if"), Scope.Keyword)
    seen = lex_all(g, "\"\"\"a \"b\"\"\"\" if")
    testing.expect_value(t, scope_of(seen, "\"\"\"a \"b\"\"\"\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "if"), Scope.Keyword)
}

// A here-document tag does not start with a digit: `1 <<12` is a shift.
@(test)
test_heredoc_tag_digit :: proc(t: ^testing.T) {
    docs := [?]Heredoc_Def{{start = "<<", quotes = "'"}}
    ops  := [?]string{"<<"}
    g    := must_compile(t, Grammar_Def{name = "digit", main = {heredoc = docs[:], operators = ops[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "1 <<12\nb\n12\n")
    testing.expect_value(t, scope_of(seen, "<<"), Scope.Operator)
    testing.expect_value(t, scope_of(seen, "b"), Scope.None)
}

// A bracket inside a nesting string does not close it, on the next line neither; a format spec holds nested fields.
@(test)
test_nested_string_and_format :: proc(t: ^testing.T) {
    interp := [?]Interpolate_Def{{open = "{", close = "}", format = ":"}}
    strs   := [?]String_Def{{open = "%r{", close = "}", escape = `\`, multiline = true, nested = true}, {open = `f"`, close = `"`, interpolate = interp[:]}}
    line   := [?]string{"#"}
    kw     := [?]Keyword_Def{{scope = .Keyword, words = {"end"}}}
    g      := must_compile(t, Grammar_Def{name = "nest", main = {strings = strs[:], keywords = kw[:], comments = {line = line[:], word = true}}})
    defer grammar_destroy(g)
    seen := lex_all(g, "%r{a{2}} end")
    testing.expect_value(t, scope_of(seen, "%r{a{2}}"), Scope.String)
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
    seen = lex_all(g, "%r{a{\nend}\n} end")
    testing.expect_value(t, scope_of(seen, "end}"), Scope.String)
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
    seen = lex_all(g, "f\"{x:{w}.2}a\" end")
    testing.expect_value(t, scope_of(seen, ":{w}.2"), Scope.String)
    testing.expect_value(t, scope_of(seen, "a\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
    seen = lex_all(g, "a#b end #c")
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "#c"), Scope.Comment)
}

// An interpolation of a single-line string goes on over the lines while a bracket is open in it.
@(test)
test_interpolation_over_lines :: proc(t: ^testing.T) {
    interp := [?]Interpolate_Def{{open = "${", close = "}"}}
    strs   := [?]String_Def{{open = `"`, escape = `\`, interpolate = interp[:]}}
    pairs  := [?][2]string{{"(", ")"}, {"{", "}"}}
    kw     := [?]Keyword_Def{{scope = .Keyword, words = {"end"}}}
    g      := must_compile(t, Grammar_Def{name = "lines", main = {strings = strs[:], keywords = kw[:], brackets = pairs[:]}})
    defer grammar_destroy(g)
    seen := lex_all(g, "\"a${f(\nend\n)}b\" end")
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
    testing.expect_value(t, scope_of(seen, "b\""), Scope.String)
    seen = lex_all(g, "\"a${f\nend")
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
}

// An interpolation lexes with the state of its string; `before` limits an opener, and openers may start with different bytes.
@(test)
test_interpolation_state_and_before :: proc(t: ^testing.T) {
    interp := [?]Interpolate_Def{{open = "{", close = "}", before = "$"}, {open = "$", before = "ab"}}
    strs   := [?]String_Def{{open = `"`, escape = `\`, interpolate = interp[:]}}
    kw     := [?]Keyword_Def{{scope = .Keyword, words = {"end"}}}
    vars   := [?]Pattern_Def{{match = `\$\w+`, scope = .Variable}}
    main   := [?]Pattern_Def{{match = `<\?`, scope = .Preproc, push = "code"}}
    states := [?]State_Def{{name = "code", strings = strs[:], keywords = kw[:], patterns = vars[:]}}
    g      := must_compile(t, Grammar_Def{name = "host", main = {patterns = main[:]}, states = states[:]})
    defer grammar_destroy(g)
    seen := lex_all(g, "end <? \"x $a {$c \"{$b}\"} {n} $5\" end")
    testing.expect_value(t, scope_of(seen, "$a"), Scope.Variable)
    testing.expect_value(t, scope_of(seen, "$c"), Scope.Variable)
    testing.expect_value(t, scope_of(seen, "$b"), Scope.Variable)
    testing.expect_value(t, scope_of(seen, " {n} $5\""), Scope.String)
    testing.expect_value(t, scope_of(seen, "end"), Scope.Keyword)
}

// The last byte of a string is no operator before a statement word: Ruby `return /x/ unless y`.
@(test)
test_statement_after_string :: proc(t: ^testing.T) {
    strs     := [?]String_Def{{open = "/"}}
    kw       := [?]Keyword_Def{{scope = .Keyword, words = {"do", "end"}}}
    brackets := [?][2]string{{"do", "end"}}
    stmt     := [?]string{"do"}
    g        := must_compile(t, {name = "after", main = {strings = strs[:], keywords = kw[:], brackets = brackets[:], statement = stmt[:]}})
    defer grammar_destroy(g)
    opens :: proc(g: ^Grammar, src: string) -> (n: int) {
        doc: Doc
        doc_init(&doc, g, src)
        defer doc_destroy(&doc)
        doc_lex_until(&doc, src, doc_line_count(&doc))
        for tok in doc_tokens(&doc, 0, len(src), context.temp_allocator) {
            n += int(.Open in tok.flags)
        }
        return
    }
    testing.expect_value(t, opens(g, "a /x/ do"), 0)
    testing.expect_value(t, opens(g, "a = do"), 1)
}
