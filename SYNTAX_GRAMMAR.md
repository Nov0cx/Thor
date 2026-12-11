# Native syntax grammars

This is the design of Thor's own grammar engine. It replaced tree-sitter, which
is removed.
A plugin declares a grammar as a Lua table. Thor compiles the table once and
runs it natively, so no plugin code runs per byte.

## Why

Tree-sitter splits languages into two tiers:

| | Tree-sitter grammar | Lua `highlight` function |
|---|---|---|
| Who adds a language | A source change: `GRAMMARS` row, `syntax/syntax.odin`, a C build, a release | Any plugin, also a workspace plugin |
| Incremental | Yes | No: the whole buffer, or each line with `line_based` |
| Cost per edit | Native | Lua, inside the two-second budget |
| Folds, injections, node API | Yes | No (folds only with a hand-written `fold`) |

The engine below gives every plugin the first tier, with no C toolchain and no
rebuild. It also removes the per-grammar C builds from `deps`.

## Decisions

- **Tree-sitter is replaced.** Both engines ran behind one seam while
  languages were ported. Tree-sitter, the `GRAMMARS` table, its C builds, the
  `ts-probe` and `grammar-add` skills and `thor.ts` are removed.
- **Odin uses `odinsyntax`.** Odin highlighting and folds come from the
  lossless, incremental parser in `lang/odin/syntax`, not from a lexer grammar.
- **`thor.syntax` replaces `thor.ts`.** It is a node API over the token tree
  with the same method names.
- **A Lua hook is allowed, opt-in.** A rule may call Lua for one token. It runs
  under the plugin budget, and its state must fit in the line checkpoint.
- **Scopes are a fixed set** with a default theme role each, so themes color
  every language the same way.
- **Function names come from lookahead.** `calls` (identifier then `(`) and
  `declares` (identifier after `fn`, `struct`, …); semantic tokens correct the
  rest.
- **A big parse goes off the frame.** `thor.syntax.parse` with a callback runs
  on a worker with its own 30-second budget.

## Layers

1. **Scanner.** It turns bytes into tokens. Most of the work uses primitives;
   patterns compile to a DFA; a Lua hook is the last resort.
2. **Line checkpoints.** One `u64` state for each line start. Re-lexing after
   an edit stops when the state converges.
3. **Token tree.** Declared bracket pairs and indentation blocks build a tree
   over the tokens. It gives folds, bracket matching, selection expand and
   `thor.syntax`.

## Declaration

```lua
local t = thor.theme

thor.register_language {
    name       = "C",
    extensions = { ".c", ".h" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_" },
        keywords  = {
            keyword = { "if", "else", "for", "while", "return", "struct", "typedef" },
            type    = { "int", "char", "void", "float", "double" },
        },
        numbers   = "c",
        strings   = { { '"', escape = "\\" }, { "'", escape = "\\", scope = "character" } },
        raw       = { { start = 'R"', fill = "^( \\", mid = "(", close_start = ")", close_end = '"' } },
        comments  = { line = "//", block = { "/*", "*/" } },
        operators = { "->", "++", "--", "<<=", ">>=", "==", "!=", "&&", "||", "+", "-", "*", "/" },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        patterns  = {
            { match = [=[^\s*\#\s*\w+]=], scope = "preproc" },
        },
    },
    colors = { preproc = t.attributes }, -- optional: overrides the default role of a scope
}
```

### Scopes

Scope names are a fixed set, so every language colors the same way under every
theme. Each scope has a default theme role. `colors` is optional and only
overrides a default for one language. A scope outside the set is a registration
error.

| Scope | Default role | Use |
|---|---|---|
| `comment` | `comments` | Line and block comments |
| `doc` | `comments` | Doc comments |
| `keyword` | `keywords` | Reserved words |
| `type` | `warning` | Built-in and declared type names |
| `function` | `functions` | A called or declared function |
| `string` | `strings` | Strings, raw strings, heredocs |
| `character` | `strings` | Character literals |
| `escape` | `conflict` | Escapes inside a string |
| `number` | `numbers` | Number literals |
| `constant` | `conflict` | `true`, `nil`, built-in constants |
| `operator` | `operators` | Operators |
| `punctuation` | `foreground` | Brackets, commas, separators |
| `variable` | `variables` | Identifiers with no other scope |
| `parameter` | `parameters` | Parameters |
| `property` | `variables` | Fields, keys |
| `attribute` | `attributes` | Attributes, annotations, decorators |
| `preproc` | `conflict` | Directives, macros |
| `namespace` | `accent_secondary` | Packages, modules |
| `tag` | `tags` | Markup tags |
| `heading` | `keywords` | Markup headings |
| `link` | `links` | Markup links, URLs |
| `invalid` | `error` | A token the grammar flags as an error |

The semantic tokens of the analyzers and of LSP servers use the same set
(`unresolved`, `inactive` and `deprecated` stay analyzer-only and map to
`muted`).

### Primitives

| Key | Meaning |
|---|---|
| `ident` | Byte classes of the first and the next bytes of an identifier. Non-ASCII bytes are identifier bytes when `unicode = true`. |
| `keywords` | Scope → word list. An identifier in a list gets that scope. `case_insensitive = true` folds ASCII case. |
| `numbers` | A preset (`c`, `rust`, `python`, `go`, `odin`, `lua`, `json`) or a table: `hex`, `bin`, `oct`, `float`, `exponent`, `separator`, `suffixes`. |
| `strings` | Delimited spans: `open` (or entry `[1]`), `close` (default: same as `open`), `escape`, `multiline`, `scope` (default `string`), `interpolate` (see injections). A one-byte `escape` also takes the next character, and `\` takes the digits of `\x41`, `\u00e9`, `\U0001F600` and `\101` and the braces of `\u{…}` and `\N{…}`; a longer one stands alone, so `escape = "''"` reads Pascal `'it''s'` and C# `@"a""b"`. `skip = "\\"` keeps the next character in the string with no escape token (a Python raw string `r'\''`). `escapes` is a list of sequences that are escapes as they stand, checked before `close` and sharing their first byte: Nix `{ "'''", "''$", "''\\" }`. |
| `raw` | Tagged delimiters: `start`, a run of `fill` bytes (the tag; a byte-class body, `"^("` is any byte but `(`), then `mid`. The span ends at `close_start`, the same tag, then `close_end`. Rust `r#"…"#` is `{ start = "r", fill = "#", mid = '"', close_start = '"' }`; Lua `[==[…]==]` is `{ start = "[", fill = "=", mid = "[", close_start = "]", close_end = "]" }`. The tag is stored in the checkpoint. |
| `heredoc` | `{ start = "<<", strip = "-", quotes = [['"]] }`: the word after `start` (after an optional `strip` byte and quotes) ends the span on a later line. `strip` is a set of bytes (`"-~"`), and one of them allows an indented end tag. `indent = true` always allows it. `tight = true` takes no space before the tag, so Ruby `1 << 40` is an operator. `trailing = true` lets code follow the end tag on its line (Jai and Seam `#string END;`). A quoted tag turns off `interpolate`. The tag is stored in the checkpoint. |
| `comments` | `line` (one or a list), `doc` (line openers with the `doc` scope, `"///"`), `block` (`{ open, close }`, `nested = true`). A second block form is a `strings` entry with `scope = "comment"`. |
| `operators` | Matched longest first. Scope `operator`. |
| `calls` | `true` gives an identifier the `function` scope when the next byte after white space is `(`. A table sets the trigger: `{ next = "(" }`, or `{ next = "!" }` for a Rust macro. A keyword is never a call. |
| `embed`, `until_` | A state whose body is another lexer language (`embed = "css"`) up to the pattern `until_`. The embedded grammar keeps only its state stack across lines. |
| `declares` | Keyword → scope of the next identifier: `{ fn = "function", struct = "type", proc = "function" }`. |
| `brackets` | Pairs that open and close a tree node. Words are allowed (`{ "begin", "end" }`). |
| `indent_blocks` | `true` for a language whose blocks are indentation (Python, YAML). |
| `line_start` | Rules that apply only at a line start, after optional white space (directives, Markdown headings). |

### Patterns

A `patterns` entry handles a token that the primitives do not describe:
`{ match = "...", scope = "..." }` or `captures = { "scope1", "scope2" }`.
With `lookahead = true` (captures only) the token ends after the last capture,
and the rest of the match is lexed again: `([A-Za-z_]\w*)\s*::\s*\(` marks a
procedure name and leaves `::` and `(` to the operators and brackets.
With `relex = true` (captures only) every byte of the match outside the
captures is lexed by the primitives of the state, so a bracket there still
opens or closes a node: `cast\s*\(\s*\*?([A-Za-z_]\w*)` marks a type and
leaves `cast`, `(` and `*` to the keywords, brackets and operators. Patterns run
in that text too, except at the match start, where the rule itself matches a
prefix again. A string that opens and closes in that text is a string; other
openers do not open there. A capture with the scope `""`
is lexed the same way, and so is a capture whose text is a keyword of the state, so
`([A-Za-z_]\w*)\s+[A-Za-z_]\w*\s*;` marks the type of `Foo x;` and leaves `return x;` alone.
With `relex` and `lookahead` together, the text after the last capture is lexed
again with openers, so a trailing `` ` `` in the match still opens a string.
`not_keyword = n` turns the rule off where capture `n` is a keyword: Go
`(ID)\s+(ID)` marks the type of `x int` but not of `return err`. A capture keeps its group number when an optional group
before it does not match. A pattern holds at most nine groups.
The syntax is the `core:text/regex` syntax without backreferences,
lookaround and non-greedy repeats, so every pattern compiles to a DFA (see
below). The longest match wins, and the earliest rule wins a tie. `^`, `$` and
`\b` are allowed only at the start or the end of a pattern. That syntax reads
`#` as the start of a comment, so Thor escapes a bare `#`. A pattern with no
`scope` consumes its match as plain text. A pattern that uses an unsupported
feature is a registration error, with its offset. A Lua long string
(`[=[ … ]=]`) keeps the backslashes readable.

### States

A grammar that needs contexts declares `states`. Each state is a primitive
table like the top level, and rules can `push`, `pop` or `set` a state:

```lua
grammar = thor.lexer {
    main = { ... , patterns = { { match = "^\\[", scope = "keyword", push = "section" } } },
    states = {
        section = { patterns = { { match = "\\]", scope = "keyword", pop = true } } },
    },
}
```

A state with `inherit = true` starts from a copy of the main state's
primitives. The state stack is at most 15 deep. A deeper push is ignored and
logged once.

### Lua hook

```lua
patterns = {
    { match = [=[%%\{]=], hook = function(line, pos, state)
        -- line: the text of the line; pos: the 1-based token start in it
        -- returns: the 1-based end after the token, a scope, the new state (below 2^16)
    end },
}
```

A hook runs only when its `match` matches, under the plugin budget. A hook that
fails, goes over the budget or names an unknown scope is turned off for the
rest of the session, and its tokens get no scope. A grammar that uses a hook is lexed on the main thread, because
the Lua state is not thread-safe.

## Compilation

`thor.lexer` checks the table and returns a handle. Registration compiles it to
a `Grammar` that `syntax` owns:

- **Byte-class table:** 256 entries for each state. The first byte of a token
  selects its kind: identifier, digit, string opener, comment opener, operator
  start, white space, other.
- **Keyword set:** a perfect hash over the words of the state, built once.
  Fallback: a sorted table keyed by length and first byte.
- **Operator trie:** for the longest match.
- **Opener table:** for each first byte, the strings, comments and raw openers
  that start with it, longest first.
- **Pattern DFA:** the patterns of one state merged into one automaton, in rule
  order. It is built lazily (states cached on demand), with a memory cap for
  each grammar. Past the cap the cache is cleared and built again.
- **Capture cache:** the group positions of a pattern with captures, keyed by
  the rule and the matched text (up to 248 bytes), since the same text repeats
  through a file. Past 4096 entries it is cleared.

The compiled grammar holds no Lua references except the hook ids. A plugin
reload compiles it again.

## Scanner

For each position, in this order:

1. Pattern DFA of the state, when the state has patterns and the class table
   marks the byte as a pattern start. An opener at least as long as the match
   wins over it (`#string` over `#\w+`), and so does a keyword when the match
   is exactly that word (`NaN` over `[A-Z]\w*`).
2. Opener table: strings, comments, raw, heredoc.
3. Identifier → keyword lookup.
4. Number preset.
5. Operator trie.
6. One byte with no scope.

An identifier with no keyword scope then checks `declares` (the token before
it) and `calls` (the next non-blank byte, a lookahead inside the line only). A
call written across lines gets no `function` scope; semantic tokens fix it
where a server or an analyzer runs.

Inside a string or a comment, the scanner skips with `core:simd`: it compares
16 or 32 bytes at a time against the close, escape and newline bytes. Most of
the bytes of a typical file are in these spans.

White space emits no token. A token is:

```odin
Token :: struct {
    start: u32,
    len:   u16, // a longer span is split
    scope: u8,  // index into the grammar's scope table
    flags: u8,  // open, close, error
}
```

## Incremental lexing

Each line start has a checkpoint:

```odin
Line_State :: bit_field u64 {
    ctx:   u16 | 16, // state stack id (hash-consed)
    depth: u16 | 16, // nested comment depth
    delim: u16 | 16, // raw count or interned heredoc tag
    embed: u16 | 16, // injected grammar id, 0 for none
}
```

After an edit that starts at line L:

1. Re-lex from the checkpoint of line L.
2. After each line past the edited range, compare its end state with the
   stored checkpoint of the next line. When they are equal, stop.
3. Shift the checkpoints and the tokens after the edit by the byte delta.

A typed character usually re-lexes one line. A typed `/*` or `"` can change the
state to the end of the buffer. Then the visible lines are lexed on the frame
and the rest goes to a worker as a job (the `lockfree.Stack` pattern of
`CLAUDE.md`, Async work). The job holds a revision. The main thread drops a
result whose revision is old.

When a file opens, the visible lines are lexed first and the rest is lexed on a
worker.

## Token tree

The tree is built from the token stream after each lex:

- A `brackets` open token opens a node and its close token closes it. A close
  with no matching open is flagged `error` and opens no node.
- With `indent_blocks`, a line indented deeper than the line before it opens a
  node, and a line indented less closes nodes. A line that starts inside a
  string, comment or heredoc keeps the block open whatever its indentation.
- A string, comment, raw or heredoc span is one leaf node.

The tree is rebuilt from the first changed token. The nodes before it are kept.

It supplies:

- **Folds:** each node that covers more than one line. A plugin `fold` function
  still overrides it.
- **Bracket matching and rainbow brackets.**
- **Selection expand:** the token, then each parent node.
- **`thor.syntax`** (below).

## Injections

A rule may embed another registered language:

```lua
states = {
    script = { embed = "javascript", until_ = "</script>" },
}
strings = { { "`", interpolate = { { open = "${", close = "}", language = "self" } } } }
```

`interpolate` is a list. An entry with no `close` (`{ open = "$" }`) takes one
identifier after `open` as a `variable`, as `$name` in a shell string. A
bracket opened inside an interpolation nests, so its close does not end it.
`format = ":"` makes each of its bytes, outside brackets, start a format spec
that runs to `close` as a string (Python `f'{x:#x}'`, shell `"${x#y}"`). The
embedded grammar lexes the range, and its id goes in `Line_State.embed`. Every registered grammar can be embedded, not only the
compiled-in ones. Injections are one level deep, as now.

## Plugin API: `thor.syntax`

```lua
local tree = thor.syntax.parse(source, "c")       -- or nil, message
local tree = thor.syntax.parse_active()           -- permission `read`
local root = tree:root()
for _, n in ipairs(tree:find { type = "comment" }) do thor.print(n:text()) end

thor.syntax.parse(source, "c", function(tree, err)  -- off the frame
    if tree then index(tree) end
end)
```

- `thor.syntax.supports(language)`.
- A `language` is a language name or its grammar key, case ignored.
- `thor.syntax.parse(source, language)` lexes on the frame, inside the call's
  budget. Past 4 MiB of source it returns `nil, "source too large, use the
  callback form"`.
- `thor.syntax.parse(source, language, fn)` returns at once. A worker lexes the
  copy of `source` and builds the tree, and `fn(tree, err)` runs on a later
  frame. The worker has its own budget of 30 seconds and no size limit; past
  the budget `fn` gets `nil, "parse stopped after 30 s"`. A grammar with a Lua
  hook lexes on the main thread in slices of 4 ms per frame, under the same 30
  seconds. A callback still pending when the plugins reload is dropped, as for
  `thor.exec`.
- `thor.syntax.parse_active()` returns the tree the editor already holds for the
  focused buffer. It costs no lexing, so it has no size limit.
- `tree:root()`, `tree:language()`, `tree:source()`, `tree:tokens(first, last)`
  (the tokens that start on rows `first ..= last`, 0-based).
- `tree:find(filter)`: every node that matches a filter, in source order. Filter
  keys: `type` (a scope, `"block"` or `"source"`), `inside` (a filter for an
  ancestor), `text` (a Lua pattern on the node text), `line` (a row or
  `{ first, last }`, 0-based; a node matches when it overlaps them).
- Node types: `"source"` for the root, `"block"` for a bracket pair or an
  indented run of lines, else the scope of the token. An identifier with no
  scope is no token.
- Node fields: `start_byte`, `end_byte`, `start_row`, `start_column`, `end_row`,
  `end_column`, `named`, `has_error`.
- Node methods, the same names as `thor.ts`: `type()`, `text()`, `child(i)`,
  `child_count()`, `children()`, `parent()`, `next([named])`, `prev([named])`,
  `descendant_at(byte)`. `named_child`, `named_child_count` and
  `named_children` skip punctuation and operator tokens.

`thor.ts` queries and `field` have no direct match. A plugin that used them
moves to `find`.

## The seam

`syntax` keeps one entry point for each buffer. A language names an engine:

```odin
Engine :: enum {
    None,  // a Lua `highlight` function, or no highlighting
    Lexer,
    Odin,  // odinsyntax
}
```

All engines return the same `Span{start, end, role}` and the same fold ranges,
so `thor/highlight.odin`, `thor_merge_semantic` and `editview` do not change.
A plugin selects the engine. `grammar = thor.lexer { … }` is `Lexer`, and
`engine = "odin"` is `Odin` (`plugin.Language.engine`). A `grammar = "<name>"`
string, `highlights` or `injections` is a registration error.

The `Odin` engine (`syntax/odin_engine.odin`) keeps its own incremental
`odinsyntax` parse for each buffer (8 slots) and maps its tokens and node kinds
to scopes. It does not read the sema DB. The DB sits above `plugin`, but
`odinsyntax` is a `core:`-only leaf that `syntax` can import. The first parse
of a buffer of 1 MiB or more runs on a worker thread. Past
`LARGE_SOURCE_BYTES` the engine parses only the visible window.

The `Lexer` engine (`syntax/lex_engine.odin`) keeps a `lexer.Doc` for each
buffer (8 slots) and lexes only up to the window. A first lex of more than
1 MiB runs on a worker thread, unless the grammar has a hook. Folds come from
the token tree, which is built again for each fold request. Bracket matching
and selection expand stay on `textedit` and the `lang` seam. `thor.syntax`
builds its tree from the same tokens (`syntax/tree.odin`).

## Migration

Every step is done: `syntax/lexer`, the engine seam, Odin on `odinsyntax`,
every other grammar language on `thor.lexer` (`plugin/lexer_plugins_test.odin`
checks each one), `thor.syntax`, and the removal of tree-sitter. Seam (`.sm`)
is the first language added on the lexer alone.

Benchmark from before the removal (`build.odin -- bench`, release flags, the
250 000-line input of `syntax/bigfile_bench_test.odin`):

| Measure | Tree-sitter | Native |
|---|---|---|
| Odin, first highlight (14 MB, whole parse) | 4932 ms | 517 ms |
| Odin, highlight after a one-line edit | 1650 ms | 554 ms (a top-level edit parses the file again) |
| Odin, 32 KB window parsed alone (past 8 MiB) | 21.8 ms | 1.4 ms |
| C-like lexer, whole lex (13 MB, 3 M tokens) | — | 161 ms |
| C-like lexer, `/*` typed at the top, relex to the end | — | 21 ms |
| C-like lexer, `/*` removed, relex to the end | — | 147 ms |
| C-like lexer, window after a `/*` toggle | — | 19 ms |

1. The engine: primitives, checkpoints and the token tree, with tests in
   `syntax/`. No language uses it yet.
2. Port INI (simple) and shell (heredocs, `$( )` nesting) to test the model.
3. Benchmark on the input of `syntax/bigfile_bench_test.odin`: tree-sitter
   compared with the lexer, for a cold lex and for an edit that changes the
   state to the end of the file.
4. Odin through `odinsyntax`.
5. Port the remaining grammar languages, one plugin at a time. A converter from
   `.sublime-syntax` to `thor.lexer` can supply a first draft. Check the license
   of each source grammar.
6. Add `thor.syntax`.
7. Remove tree-sitter: `GRAMMARS`, the C builds, `syntax/syntax.odin`
   registrations, `treecache` (move `source_edit` to `lang/lsp` or
   `textedit`), `plugin/api_ts.odin`, the `ts-probe` and `grammar-add`
   skills. Update `CLAUDE.md`, `plugins/README.md` and `docs/`.

## Accuracy

A lexer does not parse. Tree-sitter can tell a type from a call in C, and a
declaration from an assignment. A lexer can only approximate. The semantic
tokens of the Odin analyzer and of LSP servers are layered over the spans now
and close most of this gap. A language with no server gets flatter
highlighting than before. `calls` and `declares` recover the most visible part
of it, function and type names.
