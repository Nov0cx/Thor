package syntax

import "core:strings"
import "core:testing"

import "./lexer"

@(private = "file")
tree_of :: proc(t: ^testing.T, def: lexer.Grammar_Def, src: string) -> Tree {
    g, err := lexer.compile(def)
    testing.expect(t, err == nil)
    defer lexer.grammar_destroy(g)
    doc: lexer.Doc
    lexer.doc_init(&doc, g, src)
    defer lexer.doc_destroy(&doc)
    lexer.doc_lex_until(&doc, src, lexer.doc_line_count(&doc))
    toks := lexer.doc_tokens(&doc, 0, len(src), context.temp_allocator)
    tree := Tree{source = strings.clone(src), lang = strings.clone("test"), allocator = context.allocator}
    tree_build(&tree, toks, g.indent_blocks)
    return tree
}

@(private = "file")
c_def :: proc() -> lexer.Grammar_Def {
    @(static)
    brackets := [][2]string{{"{", "}"}, {"(", ")"}}
    @(static)
    kw_words := []string{"if", "return"}
    @(static)
    keywords := []lexer.Keyword_Def{{scope = .Keyword, words = nil}}
    @(static)
    strs := []lexer.String_Def{{open = "\"", escape = "\\"}}
    @(static)
    line := []string{"//"}
    @(static)
    ops := []string{"=", ";"}
    keywords[0].words = kw_words
    return lexer.Grammar_Def{
        name = "c",
        main = {
            ident = {first = "a-zA-Z_", rest = "a-zA-Z0-9_"},
            keywords = keywords,
            strings = strs,
            comments = {line = line, block = {"/*", "*/"}},
            operators = ops,
            brackets = brackets,
        },
    }
}

@(test)
test_tree_blocks_nest :: proc(t: ^testing.T) {
    src  := "f(a) {\n    if (b) { return; }\n}\n"
    tree := tree_of(t, c_def(), src)
    defer tree_destroy(&tree)
    root := tree.nodes[0]
    testing.expect_value(t, tree_node_type(root), "source")
    testing.expect(t, !root.has_error)
    // (a), {…}; an identifier with no scope is no token
    testing.expect_value(t, root.kid_count, 2)
    body := tree_child(&tree, 0, 1)
    testing.expect_value(t, tree_node_type(tree.nodes[body]), "block")
    testing.expect_value(t, tree.source[tree.nodes[body].start:tree.nodes[body].end], "{\n    if (b) { return; }\n}")
    // {, if, (b), {…}, }
    testing.expect_value(t, tree.nodes[body].kid_count, 5)
    inner := tree_child(&tree, body, 3)
    testing.expect_value(t, tree.source[tree.nodes[inner].start:tree.nodes[inner].end], "{ return; }")
    row, col := tree_point(&tree, tree.nodes[inner].start)
    testing.expect_value(t, row, 1)
    testing.expect_value(t, col, 11)
    open := tree_child(&tree, body, 0)
    testing.expect(t, !tree.nodes[open].named)
    testing.expect_value(t, tree_sibling(&tree, open, 1, false), tree_child(&tree, body, 1))
    testing.expect_value(t, tree_sibling(&tree, tree_child(&tree, body, 1), -1, true), -1)
    at := tree_descendant_at(&tree, 0, strings.index(src, "return") + 1)
    testing.expect_value(t, tree_node_type(tree.nodes[at]), "keyword")
}

@(test)
test_tree_unmatched_close :: proc(t: ^testing.T) {
    tree := tree_of(t, c_def(), "a ) b")
    defer tree_destroy(&tree)
    testing.expect_value(t, tree.nodes[0].kid_count, 1)
    bad := tree_child(&tree, 0, 0)
    testing.expect(t, tree.nodes[bad].has_error)
    testing.expect_value(t, tree_node_type(tree.nodes[bad]), "punctuation")
    testing.expect(t, tree.nodes[0].has_error)

    open := tree_of(t, c_def(), "{ a")
    defer tree_destroy(&open)
    testing.expect(t, open.nodes[tree_child(&open, 0, 0)].has_error)
}

@(test)
test_tree_span_is_one_leaf :: proc(t: ^testing.T) {
    src  := "a /* one\ntwo\nthree */ b"
    tree := tree_of(t, c_def(), src)
    defer tree_destroy(&tree)
    testing.expect_value(t, tree.nodes[0].kid_count, 1)
    c := tree.nodes[tree_child(&tree, 0, 0)]
    testing.expect_value(t, tree_node_type(c), "comment")
    testing.expect_value(t, src[c.start:c.end], "/* one\ntwo\nthree */")
}

@(test)
test_tree_indent_blocks :: proc(t: ^testing.T) {
    @(static)
    line := []string{"#"}
    @(static)
    words := []string{"def", "f", "a", "if", "b", "c", "d", "e"}
    @(static)
    keywords := []lexer.Keyword_Def{{scope = .Keyword, words = nil}}
    keywords[0].words = words
    def  := lexer.Grammar_Def{
        name = "py",
        main = {ident = {first = "a-zA-Z_", rest = "a-zA-Z0-9_"}, keywords = keywords, comments = {line = line}, indent_blocks = true},
    }
    src  := "def f\n    a\n    if b\n        c\n    d\ne\n"
    tree := tree_of(t, def, src)
    defer tree_destroy(&tree)
    // def, f, block, e
    testing.expect_value(t, tree.nodes[0].kid_count, 4)
    outer := tree_child(&tree, 0, 2)
    testing.expect_value(t, tree_node_type(tree.nodes[outer]), "block")
    testing.expect_value(t, src[tree.nodes[outer].start:tree.nodes[outer].end], "a\n    if b\n        c\n    d")
    // a, if, b, block, d
    testing.expect_value(t, tree.nodes[outer].kid_count, 5)
    inner := tree_child(&tree, outer, 3)
    testing.expect_value(t, src[tree.nodes[inner].start:tree.nodes[inner].end], "c")
}

@(test)
test_tree_odin_tokens :: proc(t: ^testing.T) {
    src      := "package p\n\nmain :: proc() {\n\tx := \"a\\n\" // c\n}\n"
    toks, ok := odin_source_tokens(src, context.allocator, context.temp_allocator)
    testing.expect(t, ok)
    tree := Tree{source = strings.clone(src), lang = strings.clone("odin"), allocator = context.allocator}
    defer tree_destroy(&tree)
    tree_build(&tree, toks, false)
    testing.expect(t, !tree.nodes[0].has_error)
    seen: [lexer.Scope]bool
    blocks := 0
    for n in tree.nodes {
        if n.kind == .Block {
            blocks += 1
        } else if n.kind == .Token {
            seen[n.scope] = true
        }
    }
    testing.expect_value(t, blocks, 2)
    testing.expect(t, seen[.Keyword])
    testing.expect(t, seen[.String])
    testing.expect(t, seen[.Escape])
    testing.expect(t, seen[.Comment])
}

// Both branches of a conditional block close the same block once.
@(test)
test_tree_conditional_branches :: proc(t: ^testing.T) {
    def  := c_def()
    pats := [?]lexer.Pattern_Def{
        {match = `#if.*`, scope = .Preproc, branch = .If, hook = -1},
        {match = `#else`, scope = .Preproc, branch = .Else, hook = -1},
        {match = `#endif`, scope = .Preproc, branch = .End, hook = -1},
    }
    def.main.patterns = pats[:]
    tree := tree_of(t, def, "{\n#if A\nx }\n#else\ny }\n#endif\nz { }\n")
    defer tree_destroy(&tree)
    testing.expect(t, !tree.nodes[0].has_error)
    for n in tree.nodes[1:] {
        p := tree.nodes[n.parent]
        testing.expect(t, p.start <= n.start && n.end <= p.end, "a child lies in its parent")
    }
}
