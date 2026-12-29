package syntax

import "base:runtime"
import "core:slice"

import "./lexer"

// What a tree node stands for.
Tree_Kind :: enum u8 {
    Token,
    Block,
    Root,
}

// A node of a syntax tree: the root, a block (a bracket pair or an indented
// run of lines) or one token. A multi-line string or comment is one token.
Tree_Node :: struct {
    start:     int, // byte offsets
    end:       int,
    parent:    i32, // -1 for the root
    index:     i32, // position among the parent's children
    kids:      i32, // first child in Tree.kids
    kid_count: i32,
    kind:      Tree_Kind,
    scope:     lexer.Scope,
    named:     bool,
    has_error: bool,
}

// The token tree of one source, for `thor.syntax`. Node 0 is the root.
Tree :: struct {
    source:      string, // owned
    lang:        string, // owned
    nodes:       [dynamic]Tree_Node,
    kids:        [dynamic]i32, // the children of each node, contiguous per node
    line_starts: [dynamic]int,
    allocator:   runtime.Allocator,
}

tree_destroy :: proc(t: ^Tree) {
    delete(t.source, t.allocator)
    delete(t.lang, t.allocator)
    delete(t.nodes)
    delete(t.kids)
    delete(t.line_starts)
    t^ = {}
}

// The type name of a node: "source", "block", a scope name, or "text".
tree_node_type :: proc(n: Tree_Node) -> string {
    switch n.kind {
    case .Root:
        return "source"
    case .Block:
        return "block"
    case .Token:
        return n.scope == .None ? "text" : lexer.SCOPE_NAMES[n.scope]
    }
    return "text"
}

// The 0-based row and byte column of an offset.
tree_point :: proc(t: ^Tree, offset: int) -> (row, col: int) {
    i, found := slice.binary_search(t.line_starts[:], offset)
    row = found ? i : max(i - 1, 0)
    return row, offset - t.line_starts[row]
}

// The child `i` of node `n`, or -1.
tree_child :: proc(t: ^Tree, n: i32, i: int) -> i32 {
    node := t.nodes[n]
    if i < 0 || i >= int(node.kid_count) {
        return -1
    }
    return t.kids[int(node.kids) + i]
}

// The sibling `step` places after node `n` (before it when negative), or -1.
// With `named`, unnamed siblings are skipped.
tree_sibling :: proc(t: ^Tree, n: i32, step: int, named: bool) -> i32 {
    node := t.nodes[n]
    if node.parent < 0 {
        return -1
    }
    i := int(node.index) + step
    for {
        c := tree_child(t, node.parent, i)
        if c < 0 || !named || t.nodes[c].named {
            return c
        }
        i += step
    }
}

// The smallest named node under `n` that covers `offset`, else `n`.
tree_descendant_at :: proc(t: ^Tree, n: i32, offset: int) -> i32 {
    cur := n
    outer: for {
        node := t.nodes[cur]
        for k in 0 ..< int(node.kid_count) {
            c  := t.kids[int(node.kids) + k]
            cn := t.nodes[c]
            if cn.named && cn.start <= offset && offset < cn.end {
                cur = c
                continue outer
            }
        }
        return cur
    }
}

@(private)
Tree_Open :: struct {
    node:   i32,
    indent: int, // -1 for a bracket
}

// Builds the tree of `t.source` from its tokens, in source order. With
// `indent_blocks`, a line indented deeper than the line before opens a block.
tree_build :: proc(t: ^Tree, tokens: []lexer.Doc_Token, indent_blocks: bool) {
    context.allocator = t.allocator
    src := t.source
    t.nodes = make([dynamic]Tree_Node, 0, len(tokens) + 1)
    t.line_starts = make([dynamic]int, 0, 64)
    append(&t.line_starts, 0)
    for i in 0 ..< len(src) {
        if src[i] == '\n' {
            append(&t.line_starts, i + 1)
        }
    }
    append(&t.nodes, Tree_Node{start = 0, end = len(src), parent = -1, kind = .Root, named = true})

    open := make([dynamic]Tree_Open, context.temp_allocator)
    top :: proc(open: [dynamic]Tree_Open) -> i32 {
        return len(open) > 0 ? open[len(open) - 1].node : 0
    }
    add :: proc(t: ^Tree, parent: i32, n: Tree_Node) -> i32 {
        node := n
        node.parent = parent
        append(&t.nodes, node)
        return i32(len(t.nodes) - 1)
    }
    branches    := lexer.Branches{open = make([dynamic]lexer.Branch_Block, context.temp_allocator)}
    span        := i32(-1)
    line        := 0
    line_seen   := -1
    last_indent := 0
    last_end    := 0
    for tok in tokens {
        for line + 1 < len(t.line_starts) && t.line_starts[line + 1] <= tok.start {
            line += 1
        }
        if span >= 0 {
            t.nodes[span].end = tok.end
            if .Span_Close in tok.flags {
                span = -1
            }
            last_end = tok.end
            continue
        }
        if indent_blocks && line != line_seen {
            line_seen = line
            if tok.scope != .Comment && tok.scope != .Doc && (len(open) == 0 || open[len(open) - 1].indent >= 0) {
                indent := tree_line_indent(src, t.line_starts[line], tok.start)
                for len(open) > 0 && open[len(open) - 1].indent >= 0 && indent <= open[len(open) - 1].indent {
                    o := pop(&open)
                    t.nodes[o.node].end = last_end
                }
                if indent > last_indent && len(t.nodes) > 1 {
                    b := add(t, top(open), Tree_Node{start = tok.start, end = tok.end, kind = .Block, named = true})
                    append(&open, Tree_Open{b, last_indent})
                }
                last_indent = indent
            }
        }
        for keep := lexer.branches_mark(&branches, tok.flags, len(open)); len(open) > keep; {
            o := pop(&open)
            t.nodes[o.node].end = last_end
        }
        leaf := Tree_Node{start = tok.start, end = tok.end, kind = .Token, scope = tok.scope}
        leaf.named = tok.scope != .Punctuation && tok.scope != .Operator
        switch {
        case .Open in tok.flags:
            b := add(t, top(open), Tree_Node{start = tok.start, end = tok.end, kind = .Block, named = true})
            append(&open, Tree_Open{b, -1})
            add(t, b, leaf)
        case .Close in tok.flags && !lexer.branches_close(&branches, len(open)):
            add(t, top(open), leaf)
        case .Close in tok.flags:
            bracket := -1
            for i := len(open) - 1; i >= 0; i -= 1 {
                if open[i].indent < 0 {
                    bracket = i
                    break
                }
            }
            if bracket < 0 {
                leaf.has_error = true
                add(t, top(open), leaf)
                break
            }
            for len(open) > bracket + 1 {
                o := pop(&open)
                t.nodes[o.node].end = last_end
            }
            b := pop(&open).node
            add(t, b, leaf)
            t.nodes[b].end = tok.end
        case:
            n := add(t, top(open), leaf)
            if .Span_Open in tok.flags {
                span = n
            }
        }
        last_end = tok.end
    }
    for len(open) > 0 {
        o := pop(&open)
        t.nodes[o.node].end = last_end
        if o.indent < 0 {
            t.nodes[o.node].has_error = true
        }
    }

    // A node holds an error when any node under it does. Children follow their parent.
    for i := len(t.nodes) - 1; i > 0; i -= 1 {
        if t.nodes[i].has_error {
            t.nodes[t.nodes[i].parent].has_error = true
        }
    }
    counts := make([]i32, len(t.nodes), context.temp_allocator)
    for i in 1 ..< len(t.nodes) {
        counts[t.nodes[i].parent] += 1
    }
    at := i32(0)
    for &n, i in t.nodes {
        n.kids = at
        at += counts[i]
    }
    t.kids = make([dynamic]i32, at)
    for i in 1 ..< len(t.nodes) {
        p := &t.nodes[t.nodes[i].parent]
        t.nodes[i].index = p.kid_count
        t.kids[p.kids + p.kid_count] = i32(i)
        p.kid_count += 1
    }
}

@(private)
tree_line_indent :: proc(src: string, ls, first: int) -> int {
    indent := 0
    for i in ls ..< first {
        indent += src[i] == '\t' ? 4 : 1
    }
    return indent
}
