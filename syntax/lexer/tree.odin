package lexer

import "core:slice"

// A node of the token tree: a bracket pair or a span over several lines.
Node :: struct {
    start:      int, // byte offsets
    end:        int,
    start_line: int,
    end_line:   int,
    parent:     int, // -1 for a top-level node
    span:       bool,
}

// The conditional blocks open at one point of a token walk. The bracket tree follows the first
// branch that opens or closes a bracket of the code around the block; the closes of the other
// branches are ignored there and their opens end with the branch.
Branches :: struct {
    open: [dynamic]Branch_Block,
}

Branch_Block :: struct {
    depth:  int,  // open brackets at `#if`
    low:    int,  // the fewest since
    floor:  int,  // open brackets after the branch the tree follows
    locked: bool, // past that branch
}

// Takes a token's branch flags with `depth` brackets open. Returns the depth to cut the open brackets to.
branches_mark :: proc(b: ^Branches, flags: Token_Flags, depth: int) -> int {
    if .Branch_If in flags {
        append(&b.open, Branch_Block{depth = depth, low = depth})
        return depth
    }
    if len(b.open) == 0 || flags & {.Branch_Else, .Branch_End} == {} {
        return depth
    }
    block := &b.open[len(b.open) - 1]
    keep  := depth
    if block.locked {
        keep = min(depth, block.floor)
    } else if depth != block.depth || block.low < block.depth {
        block.locked = true
        block.floor = depth
    }
    if .Branch_End in flags {
        pop(&b.open)
    }
    return keep
}

// True when a close with `depth` brackets open closes the innermost one; false in a branch the tree does not follow.
branches_close :: proc(b: ^Branches, depth: int) -> bool {
    for block in b.open {
        if block.locked && depth <= block.floor {
            return false
        }
    }
    for &block in b.open {
        block.low = min(block.low, depth - 1)
    }
    return true
}

// The token tree of the lexed lines: bracket pairs and multi-line spans, in
// the order they open. A close with no open is flagged an error in the tokens.
doc_tree :: proc(doc: ^Doc, allocator := context.allocator) -> []Node {
    nodes    := make([dynamic]Node, allocator)
    open     := make([dynamic]int, context.temp_allocator)
    branches := Branches{open = make([dynamic]Branch_Block, context.temp_allocator)}
    span     := -1
    for i in 0 ..< doc_valid(doc) {
        base := doc.line_starts[i]
        for &t in doc.tokens[doc.line_tok[i]:doc.line_tok[i + 1]] {
            s := base + int(t.start)
            e := s + int(t.len)
            if .Span_Close in t.flags && span >= 0 {
                nodes[span].end = e
                nodes[span].end_line = i
                span = -1
            }
            if .Span_Open in t.flags {
                parent := len(open) > 0 ? open[len(open) - 1] : -1
                append(&nodes, Node{start = s, end = e, start_line = i, end_line = i, parent = parent, span = true})
                span = len(nodes) - 1
            }
            if t.flags & BRANCH_FLAGS != {} {
                keep := branches_mark(&branches, t.flags, len(open))
                for len(open) > keep {
                    n := pop(&open)
                    nodes[n].end = s
                    nodes[n].end_line = max(i - 1, nodes[n].start_line)
                }
            }
            if .Open in t.flags {
                parent := len(open) > 0 ? open[len(open) - 1] : -1
                append(&nodes, Node{start = s, end = e, start_line = i, end_line = i, parent = parent})
                append(&open, len(nodes) - 1)
            } else if .Close in t.flags {
                if !branches_close(&branches, len(open)) {
                    continue
                }
                if len(open) == 0 {
                    t.flags += {.Error}
                    continue
                }
                n := pop(&open)
                nodes[n].end = e
                nodes[n].end_line = i
            }
        }
    }
    // An unclosed node runs to the end of the lexed lines.
    last := max(doc_valid(doc) - 1, 0)
    for n in open {
        nodes[n].end_line = last
    }
    return nodes[:]
}

@(private)
BRANCH_FLAGS :: Token_Flags{.Branch_If, .Branch_Else, .Branch_End}

Fold :: struct {
    start_line: int,
    end_line:   int,
}

// Foldable ranges: each node over more than one line, the widest per start
// line, ascending. With indentation blocks, each deeper-indented run of lines.
doc_folds :: proc(doc: ^Doc, src: string, allocator := context.allocator) -> []Fold {
    ends  := make(map[int]int, allocator = context.temp_allocator)
    nodes := doc_tree(doc, context.temp_allocator)
    for n in nodes {
        if n.end_line > n.start_line {
            if cur, has := ends[n.start_line]; !has || n.end_line > cur {
                ends[n.start_line] = n.end_line
            }
        }
    }
    if doc.grammar.indent_blocks {
        indent_folds(doc, src, &ends)
    }
    out := make([dynamic]Fold, 0, len(ends), allocator)
    for s, e in ends {
        append(&out, Fold{s, e})
    }
    slice.sort_by(out[:], proc(a, b: Fold) -> bool {
        return a.start_line < b.start_line
    })
    return out[:]
}

@(private)
line_indent :: proc(src: string, ls, le: int) -> (indent: int, blank: bool) {
    i := ls
    for i < le && (src[i] == ' ' || src[i] == '\t') {
        indent += src[i] == '\t' ? 4 : 1
        i += 1
    }
    return indent, i >= le || src[i] == '\r'
}

// True when line i starts inside a string, comment or heredoc, whose indentation is text.
@(private)
starts_in_span :: proc(doc: ^Doc, i: int) -> bool {
    if i >= len(doc.states) || i > doc_valid(doc) {
        return false
    }
    s := stack_of(doc.grammar, doc.states[i].ctx)
    if s.n == 0 {
        return false
    }
    top := s.f[s.n - 1]
    return top >= FRAME_SPAN && top < FRAME_INTERP
}

@(private)
indent_folds :: proc(doc: ^Doc, src: string, ends: ^map[int]int) {
    Open :: struct {
        line:   int,
        indent: int,
    }
    stack       := make([dynamic]Open, context.temp_allocator)
    last_text   := -1
    last_indent := 0
    for i in 0 ..< len(doc.line_starts) {
        ls, le        := doc_line_span(doc, src, i)
        indent, blank := line_indent(src, ls, le)
        if blank {
            continue
        }
        if starts_in_span(doc, i) {
            last_text = i
            continue
        }
        for len(stack) > 0 && indent <= stack[len(stack) - 1].indent {
            o := pop(&stack)
            if last_text > o.line {
                if cur, has := ends[o.line]; !has || last_text > cur {
                    ends[o.line] = last_text
                }
            }
        }
        if last_text >= 0 && indent > last_indent {
            append(&stack, Open{last_text, last_indent})
        }
        last_text = i
        last_indent = indent
    }
    for len(stack) > 0 {
        o := pop(&stack)
        if last_text > o.line {
            if cur, has := ends[o.line]; !has || last_text > cur {
                ends[o.line] = last_text
            }
        }
    }
}
