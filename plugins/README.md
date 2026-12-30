# Plugins

Editor plugins written in Lua live here, one folder per plugin
(`plugins/<name>/plugin.lua`). The host that loads and runs them is the Odin
`plugin` package (`../plugin`).

An opened folder can carry plugins of its own in `<workspace>/.thor/plugins/`,
with the same layout. See [Workspace plugins](#workspace-plugins).

## The sandbox

Every plugin runs in its own environment inside one shared Lua state:

- Globals are per plugin. Two plugins never see each other's variables, and `_G`
  inside a plugin is that plugin's own environment.
- The standard library is trimmed to `table`, `string`, `math`, `utf8`,
  `coroutine` and the clock half of `os` (`clock`, `date`, `difftime`, `time`).
  `io`, `package` and `debug` are never loaded; `load`, `dofile`, `loadfile` and
  `collectgarbage` are removed. The string metatable is locked.
- A plugin is Lua source. Precompiled bytecode is refused, because Lua does not
  verify it and a binary chunk would reach past everything above.
- `require "name"` loads `name.lua` from the plugin's own folder into the same
  environment. Plain names only — nothing outside the folder resolves.
- One call into a plugin may hold the frame for two seconds. Past that the call
  fails with `plugin exceeded its time budget` and the editor keeps running. The
  budget covers a coroutine too, and it is the call's budget: time a coroutine
  spends resumed counts against the call that resumed it. The budget error
  cannot be caught: `pcall`, `xpcall` and `coroutine.resume` raise it again, so
  it ends the whole call. Every other error they catch as usual.
- All plugins share one Lua state, and it may hold 256 MiB. One plugin may grow
  it by 64 MiB at most, counted while its own code runs. An allocation past
  either limit fails with `not enough memory`, which `pcall` catches like any
  other error.
- `setmetatable` refuses a metatable with a `__gc` entry. A finaliser would run
  outside the budget.
- A list the host reads back — lexer spans, menu entries, picker items, panel
  nodes — is measured raw: `__len` on it is not called, and reading stops at
  the first `nil`.
- `thor.exec` blocks the frame while the command runs, and the budget above
  cannot stop it — it counts Lua instructions, and there are none to count while
  a command runs. So `thor.exec` stops the command itself once the call's budget
  is spent, and appends `[shell] command stopped after ...` to what it returns.
  It returns two values, `output, code`: `code` is the exit code, and -1 when the
  command did not run to its end (a start failure or the budget).
  A long command goes to `thor.exec(command, fn)` instead: it returns at once,
  runs the command off the frame and calls `fn(output, code)` on a later frame.
  It stops the command after two minutes. A callback still pending when the
  plugins reload is dropped.
- File paths a plugin passes to `thor.read`, `thor.exists`, `thor.list`, `thor.write` and `thor.doc` resolve
  against the open workspace and must stay inside it, inside the plugin's own
  folder, or inside the plugin's data folder (see `thor.data_path`). A path
  that goes through a symbolic link or a junction below one of those folders is
  refused, also when the link points back inside.

This contains buggy and rogue plugins. It is not a boundary against native code.

## Permissions

A plugin declares what it needs in `manifest.lua` beside `plugin.lua`:

```lua
return {
    name = "compile_commands.json",
    permissions = { "exec", "read", "write", "ui" },
}
```

The manifest runs in the config sandbox (see `docs/configuration.md`), apart
from the plugin, so its permissions are known before any plugin code runs. A
`plugin.json` from an older version is converted to `manifest.lua` at start.

Two optional keys let Thor check the plugin for updates (see `docs/plugins.md`):
`version = "1.2.0"` and `source = "owner/repo"`, the GitHub repository whose
latest release tag holds the newer version. Its source archive must have
`plugin.lua` at its root. A plugin folder that is a git clone needs neither key,
because Thor checks it against its upstream branch.

| Permission | Grants |
| ---------- | ------ |
| `exec`     | `thor.exec` |
| `read`     | `thor.read`, `thor.exists`, `thor.list` |
| `write`    | `thor.write`, `thor.doc` |
| `ui`       | `thor.button`, `thor.menu`, `thor.panel`, `thor.prompt`, `thor.pick`, `thor.confirm` |
| `keys`     | `thor.on_key`, `thor.on_key_up` |
| `tick`     | `thor.on_tick` |
| `lint`     | `thor.lint.register`, `thor.lint.symbols`, `thor.lint.type_at` |

No manifest grants nothing, which is all a syntax-only plugin needs. A denied
entry point is absent rather than present-and-refusing, so calling it raises
`attempt to call a nil value`. `thor.permissions()` returns what was granted, so
a plugin can degrade instead of erroring.

A plugin that asks for a permission does not run until the user allows it. Thor
asks once, for every waiting plugin in one prompt, and remembers the answer in
`<exe>/sessions/plugin-grants.json`; a plugin that later asks for more is asked
again. Plugins asking for nothing — every language plugin — load without a
prompt. Dismissing the prompt leaves those plugins unloaded for the session.

Settings has a **Plugin Permissions** section listing every installed plugin
that wants something, with what it wants and whether it is Allowed or Blocked.
Allowing one there runs it immediately; blocking one that is already running
takes effect on the next start, since a plugin cannot be taken back out of the
running VM.

## Workspace plugins

A folder Thor opens can hold its own plugins in `<workspace>/.thor/plugins/`,
one folder per plugin, exactly like this directory. They are for a plugin that
belongs to one project: a lexer for a format the repo invents, a panel over its
build output, a command that only makes sense there.

They differ from the bundled ones in three ways:

- **Consent is never skipped.** A bundled plugin that wants no permission loads
  silently; a workspace plugin never does. It is code the opened folder carries,
  so Thor asks before running it even when it asks for nothing. The two groups
  are asked separately, bundled first.
- **The answer is per folder.** A grant records the workspace path, the plugin
  id and the permissions allowed, so allowing `build-panel` in one repository
  says nothing about a plugin of that name in another. Grants live beside the
  bundled ones in `<exe>/sessions/plugin-grants.json`.
- **They override by id.** An allowed workspace plugin whose id matches a
  bundled one replaces it — the bundled plugin is not loaded. The override holds
  even if the workspace plugin then fails, so a broken override reports itself
  instead of quietly falling back.

Opening another folder reloads the whole plugin set: the outgoing workspace's
plugins stop, the new one's are scanned and asked for. Settings lists every
workspace plugin, marked `.thor/plugins`, whatever it asks for; changing an
answer there reloads on the next frame.

Grants key on the folder, the id and the permissions — not on the file
contents. Editing an allowed plugin's Lua does not ask again, which is what
makes a plugin editable in place, and what makes an allowed folder a folder you
trust. Thor asks again when the plugin widens what it wants.

Always available: `thor.register_language`, `thor.print`, `thor.keybind`,
`thor.on_command`, `thor.workspace`, `thor.data_path`, `thor.active_path`,
`thor.refresh_git`, `thor.permissions`, `thor.theme` and `thor.syntax` (less `parse_active`, which needs `read`). Each one waits to be called, so a
plugin that asks for no permission runs only when the user does something.

`thor.data_path(name)` gives the absolute path of `name` in the plugin's own
data folder, `user/plugins/<id>` beside the binary. Use it for state that must
outlive a workspace switch and must never land in the user's repository; a file
the workspace owns stays a workspace-relative path. Reading and writing there
still needs `read` and `write`.

```lua
local NOTES = thor.data_path "notes.md"
thor.doc(NOTES, render(), true)
```

## Following the editor

`thor.on_tick(fn)` (permission `tick`) runs `fn` from the frame loop, ten times a
second — for a plugin that must notice what the user did rather than wait to be
called. One handler per plugin, and it holds the frame while it runs, so keep it
short and do nothing when nothing changed:

```lua
local last = nil

thor.on_tick(function()
    local src = thor.read "notes.md" or ""
    if src ~= last then
        last = src
        panel:render(outline_of(src))
    end
end)
```

`thor.on_key(fn)` (permission `keys`) sees every key press before the editor
does, so the buffer it reads is the one from *before* that key. A plugin that
watches what the user typed wants `on_tick`; one that watches which chord was
pressed wants `on_key`. `fn` gets one table: `chord` in the display form
`thor.keybind` returns, and the booleans `ctrl`, `shift`, `alt` and `cmd` — `cmd`
is the Command key on macOS and the Windows key elsewhere. Return `true` to
consume the press. A key held down repeats for the editor but not for `on_key`,
which fires once per press.

`thor.on_key_up(fn)` (same permission) is the release half, with the same table.

## Linting

`thor.lint.register(key, fn)` (permission `lint`) checks every file of the language
`key` — `"odin"` or `".odin"`, a whole file name such as `"Makefile"`, or `"*"` for
every file. Thor calls `fn(path, text)` once the buffer has been still for 300 ms
after an edit, on the main thread and under the call budget, and shows what it
returns beside the language server's diagnostics:

```lua
thor.lint.register("odin", function(path, text)
    local out, line = {}, 1
    for l in (text .. "
"):gmatch("(.-)
") do
        local at = l:find("TODO", 1, true)
        if at then
            out[#out + 1] = { line = line, col = at, end_col = at + 4, message = "A TODO is left", severity = "hint" }
        end
        line = line + 1
    end
    return out
end)
```

An item needs `line` (1-based) and `message`; `col` (1-based byte, default 1),
`end_col` (default: the end of the word at `col`) and `severity` (`"error"`,
`"warning"` — the default —, `"info"` or `"hint"`) are optional.

`thor.lint.symbols(path)` lists the declarations of a file as `{name, kind, line}`
tables, and `thor.lint.type_at(path, offset)` gives what the language support says
of the name at a 0-based byte offset (the hover text), or `nil`. Both answer from
the open buffer when the file is open, from the built-in language support only
(a language server is not waited on), and are confined like `thor.read`.
It is registered apart from `on_key`, so a plugin that wants presses only keeps
getting presses only.

Each plugin holds one `on_key` and one `on_key_up` handler; a second call
replaces its own. The handlers of all plugins run in load order until one
returns `true`.

`thor.on_command(name, fn)` names a command. A name another plugin registered
first stays with that plugin, and the second registration is logged and ignored.
Each command is also in the command palette as "Plugin: <name> (<plugin id>)",
and the user can bind it in `keybinds.lua` as `["plugin.<name>"] = "ctrl+..."`,
or as a two-step bind such as `"prefix g"`. `on_key` does not see the chord
prefix or the key that follows it.
A name a built-in command already has (`tutorial`) is not listed twice.

## Files

`thor.read(path)` (permission `read`) returns the text of the file: the open
buffer when the file is open, else the file on disk. A file that is missing,
cannot be read or is outside the allowed folders returns `nil` and a message,
the way Lua's `io` calls fail; an empty file returns `""`.

`thor.exists(path)` returns whether a file or a folder is there.

`thor.list(dir)` returns the entries of a folder sorted by name, as
`{ name = "main.odin", dir = false }` rows, or `nil` and a message.

```lua
local text, err = thor.read "build.json"
if not text then
    thor.print("no build.json: " .. err .. "\n")
end
for _, entry in ipairs(thor.list "src" or {}) do
    if not entry.dir then thor.print(entry.name .. "\n") end
end
```

## Languages

```lua
thor.register_language {
    name       = "Toy",
    extensions = { ".toy" },
    grammar    = thor.lexer { … },              -- the native engine, below
    colors     = { preproc = thor.theme.attributes }, -- optional: a scope's role for this language
}
```

`grammar = thor.lexer { … }` is the native engine (see below), and every bundled
grammar language uses it. `engine = "odin"` highlights and folds Odin with
Thor's own Odin parser. Both name *scopes*, and each scope has a default role,
so `colors` is optional and only overrides a scope for that language. Without
`grammar`, supply a `highlight` function returning `{ start, end, role }` byte
spans instead.

Tree-sitter is removed. A `grammar = "<name>"` string, `highlights` or
`injections` is refused with a console message; a language with nothing else
to highlight it does not register.

### Native grammars: `thor.lexer`

`thor.lexer` compiles a table into a grammar. It returns the grammar, or `nil`
and a message (also printed on the console) for an unknown scope, a pattern the
engine cannot run, or an unknown preset. Lines are lexed incrementally from
per-line checkpoints, so a large file stays responsive and an edit lexes again
only until the state of a line matches what it was.

```lua
thor.register_language {
    name       = "Toy",
    extensions = { ".toy" },
    grammar    = thor.lexer {
        keywords  = { keyword = { "fn", "if", "return" }, type = { "int" } },
        numbers   = "c",
        strings   = { { '"', escape = "\\" } },
        comments  = { line = "//", block = { "/*", "*/" } },
        operators = { "==", "=", "+", "-" },
        brackets  = { { "{", "}" }, { "(", ")" } },   -- tree nodes, folded when they span lines
        calls     = true,                             -- `name(` is a function
        declares  = { fn = "function" },              -- the name after `fn` is a function
        patterns  = { { match = [=[@[a-z]+]=], scope = "attribute" } },
    },
}
```

| Key | Meaning |
| --- | --- |
| `ident` | `{ first = "a-zA-Z_", rest = "a-zA-Z0-9_", unicode = true }`: byte classes of an identifier |
| `keywords` | scope → word list; `case_insensitive = true` folds ASCII case |
| `numbers` | a preset (`c`, `rust`, `python`, `go`, `odin`, `lua`, `json`) or `{ hex, bin, oct, float, exponent, separator, suffixes }` |
| `strings` | `{ '"', escape = "\\", multiline = true, scope = "string", interpolate = { … } }`; a one-byte `escape` also takes the next character (`\` also the digits of `\x41`, `\u00e9`, `\101`, `\u{…}`), a longer one (`"''"`) stands alone; `skip = "\\"` keeps the next character with no escape token (a raw string); `escapes = { "''$" }` lists fixed escape sequences checked before `close`; an `interpolate` entry takes `format = ":"`: each byte starts a format spec up to `close`; `continues = true` lets a string with a line end after its escape go on to the next line; `nested = true` counts the last byte of the opener inside the string (Ruby `%r{a{2}}`) |
| `raw` | `{ start, fill, mid, close_start, close_end }`: Lua `[==[…]==]` is `{ start = "[", fill = "=", mid = "[", close_start = "]", close_end = "]" }` |
| `heredoc` | `{ start = "<<", strip = "-~", quotes = [['"]], interpolate = { … } }`; a `strip` byte allows an indented end tag, `indent = true` always allows it, a backslash in `quotes` quotes the tag with no closer (shell `<<\END`), `tight = true` takes no space before the tag (Ruby), `trailing = true` lets code follow it (`END;`) |
| `comments` | `{ line = "//" or a list, doc = { "///" }, block = { "/*", "*/" }, nested = true, word = true }`; with `word` a line comment starts only at the start of a word (shell `a#b` holds none) |
| `operators`, `brackets` | matched longest first; a word pair (`{ "do", "end" }`) is a block keyword, see Folds |
| `calls`, `declares` | an identifier before `(` (or `{ next = "!" }`), the identifier after a keyword |
| `indent_blocks` | `true` also folds by indentation (Python, Nim) |
| `line_start`, `patterns` | `{ match = "…", scope = "…" }` or `captures = { … }`, plus `push`, `pop`, `set` for states; `lookahead = true` ends the token after the last capture; `relex = true` lexes the match outside the captures, and a capture that is a keyword, as usual; `not_keyword = n` turns the rule off where capture `n` is a keyword; `open = true` or `close = true` makes the first token of the match open or close a block; `back`, `force` and `branch` are below |
| `states` | name → a table of the same keys; `inherit = true` takes the main rules too, `eol = true` ends the state at the end of its line |

A pattern is a `core:text/regex` expression with no backreferences, lookaround
or non-greedy repeats, and `^`, `$` and `\b` only at its start or end. The
longest match wins. A string, comment or heredoc opener at least as long as the
match wins over it, and so does a keyword when the match is exactly that word:
then its `push` and `pop` do not run, so a word that pops a state (`esac`) stays out of `keywords`.
A pattern with no `scope` consumes its match as plain text. With `lookahead =
true`, `([A-Za-z_]\w*)\s*::\s*\(` colors the name and leaves `::` and `(` to
the operators and brackets. With `relex = true`, `cast\s*\(\s*([A-Za-z_]\w*)`
colors the type and leaves `cast` and `(` to the keywords and brackets, so the
bracket still pairs; patterns other than the rule itself run there too. A
pattern holds at most 16 capture groups. Write patterns as `[=[ … ]=]` long strings,
since a bracket class ends a plain `[[ … ]]` early.

- `force = true` keeps the scopes of the match where its text is a keyword; an
  empty capture scope (`captures = { "" }`) makes the text plain: `type` in `{ type: 1 }`.
- `back = true` only changes the state (it needs `push`, `pop` or `set`); the
  match is lexed again in the new state. A state for types ends this way at `{`,
  and the `{` still opens its block.
- `branch = "if"`, `"else"` or `"end"` marks the first token of the match as a
  conditional compilation line (`#if`, `{$IFDEF}`). A block that opens in more
  than one branch closes once.

#### Folds

A grammar folds by its token tree: each bracket pair and each multi-line
string or comment that spans lines folds, from its first line to the line of
its closer. A word pair in `brackets` folds a keyword block the same way, so
Lua folds `function … end` and shell `if … fi`:

```lua
brackets = {
    { "{", "}" }, { "function", "end" }, { "if", "end" }, { "repeat", "until" },
    -- Ruby: `x if y` is no block, so `if` opens only where a statement starts.
    { "if", "end", statement = "open" },
    -- Shell: `echo done` does not close a loop.
    { "do", "done", statement = "close" },
}
```

A word right after `.` (`range.end`) or before a single `:` (`end: 2`) is not a
block keyword. `statement` is `"open"`, `"close"` or `true` (both words): that
word counts only at the start of its line, or after `;`, `,`, an open bracket or
an operator other than `.`. A closer shared by several pairs counts as its first
pair says. When a block starts with more than one word, a pattern opens it:
`{ match = [=[\b(case)\s[^\n]*\s(in)\b]=], captures = { "keyword", "keyword" }, relex = true, open = true }`,
and `close = true` on the pattern of `esac` closes it. `indent_blocks = true`
adds folds by indentation, for a language whose blocks have no closer (Python,
Nim).

`interpolate` is a list of `{ open, close, language, format, double, before }`. An entry with no `close`
(`{ open = "$" }`) takes one identifier as a variable. `language = "self"` (the
default) lexes the inside with the same grammar, in the state that holds the string.
`double = true` makes a doubled opener text (Python `{{`), and `before = "$"`
starts the interpolation only where one of these bytes follows the opener (PHP
`{$x}`). An open bracket inside the interpolation of a single-line string
carries it over the end of the line.

A pattern may carry `hook = function(line, pos, state)` for a token the table
cannot describe. `pos` is the 1-based start in `line`, and the hook returns the
1-based end after the token, a scope name and the new state. A hook that errors,
runs over the budget or names an unknown scope is turned off, and a grammar
with a hook is always lexed on the main thread.

Scopes and their default roles. Each role is a color of the theme, so a user
changes how a scope looks in the theme window (or the theme file), and a
plugin moves a scope to another role with `colors`:

| Scope | Role | Scope | Role |
| --- | --- | --- | --- |
| `comment`, `doc` | `comments` | `operator` | `operators` |
| `keyword`, `heading` | `keywords` | `punctuation` | `punctuation` |
| `type` | `types` | `variable` | `variables` |
| `function` | `functions` | `property` | `properties` |
| `string`, `character` | `strings` | `parameter` | `parameters` |
| `escape` | `escapes` | `attribute` | `attributes` |
| `constant` | `constants` | `namespace` | `namespaces` |
| `preproc` | `preprocessor` | `tag` | `tags` |
| `number` | `numbers` | `link` | `links` |
| `invalid` | `error` | | |

`thor.scope` holds the same names (`thor.scope.keyword == "keyword"`).
`colors` on a native language takes these scopes, a scope with a detail after a
dot (`["type.builtin"]`; without its own entry it takes the scope's role), and
`unresolved`, `inactive`, `deprecated` and `field` for the analyzer's semantic
tokens. The Odin engine gives `type.builtin` (`int`, `string`, …) and
`constant.builtin` (`nil`, `true`, `false`, `context`), and the analyzer
`type.distinct` and `variable.mutable`; `plugins/odin/plugin.lua` lists every
key it colors.

`thor.theme` holds one entry per color of the theme, and a span, a panel node or
a canvas call takes any of them. A role the theme does not know draws in
`foreground`.

| Group | Roles |
| --- | --- |
| Surfaces | `background`, `second_background`, `contrast`, `buttons`, `active`, `highlight`, `border`, `notifications`, `tree`, `selection_background`, `accent`, `accent_secondary` |
| Text | `text`, `primary_text`, `foreground`, `muted`, `disabled`, `selection_foreground`, `excluded_files`, `links` |
| Status | `success`, `warning`, `info`, `danger`, `error`, `conflict`, `submodule` |
| Syntax | `comments`, `keywords`, `functions`, `strings`, `numbers`, `operators`, `variables`, `parameters`, `attributes`, `tags`, `types`, `constants`, `escapes`, `preprocessor`, `namespaces`, `properties`, `punctuation` |

A `highlight` function is given the whole buffer. Add `line_based = true` when it
reads each line on its own, and it is given only the lines the pane shows, which
is what keeps a large file responsive:

```lua
thor.register_language {
    name       = "Records",
    extensions = { ".rec" },
    highlight  = lex,
    line_based = true,   -- no state carried from one line to the next
}
```

The spans are then relative to the lines passed in, so a lexer must not assume
it starts at byte 0 of the file. Leave the flag off for a lexer that carries
state across lines — a block comment, a fenced block, a multi-line string.

A language without a grammar folds by indentation. Add a `fold` function to
fold it some other way: it is given the whole buffer and returns
`{ first, last }` line pairs, 1-based and inclusive. `first` stays visible and
the lines after it up to `last` fold. A pair out of the buffer, or with `last`
not after `first`, is dropped.

```lua
thor.register_language {
    name       = "Notes",
    extensions = { ".notes" },
    highlight  = lex,
    fold       = function(src) return { { 1, 4 }, { 6, 9 } } end,
}
```

## Syntax trees

`thor.syntax` hands out the token tree of a language on `thor.lexer` or the
Odin engine.

```lua
local tree, err = thor.syntax.parse(source, "c")
for _, n in ipairs(tree:find { type = "comment" }) do thor.print(n:text()) end

thor.syntax.parse(big_source, "c", function(tree, err)
    if tree then thor.print(#tree:find { type = "block" }) end
end)
```

- `thor.syntax.supports(language)` — a language name or grammar key, case
  ignored.
- `thor.syntax.parse(source, language)` — a tree, or `nil, message`. It lexes
  on the frame inside the call's budget; past 4 MiB it returns
  `nil, "source too large, use the callback form"`.
- `thor.syntax.parse(source, language, fn)` — returns at once; `fn(tree, err)`
  runs on a later frame. A worker lexes a copy of the source, with no size
  limit and a budget of 30 seconds (`nil, "parse stopped after 30 s"` past it).
  A grammar with a Lua hook lexes on the main thread in 4 ms slices per frame.
  A callback still pending when the plugins reload is dropped.
- `thor.syntax.parse_active()` (permission `read`) — the tree of the buffer in
  the focused pane, from the tokens the editor already holds. `nil, message`
  for a buffer outside the folders `thor.read` can reach.
- `tree:root()`, `tree:language()`, `tree:source()`, `tree:tokens(first, last)`
  (the tokens that start on rows `first` to `last`, 0-based).
- `tree:find(filter)` — every node that matches, in source order, or
  `nil, message` for a bad filter. Keys: `type`, `inside` (a filter that an
  ancestor must match), `text` (a Lua pattern on the node text) and `line` (a
  row or `{ first, last }`, 0-based; a node matches when it overlaps them).
- Node types: `"source"` (the root), `"block"` (a bracket pair, or an indented
  run of lines for an `indent_blocks` grammar) and the scope of a token. A
  multi-line string or comment is one token. An identifier with no scope is no
  token.
- Node fields: `start_byte`, `end_byte`, `start_row`, `start_column`, `end_row`,
  `end_column`, `named`, `has_error`. A punctuation or operator token is not
  named; `has_error` marks an unmatched bracket and every node around it.
- Node methods: `type()`, `text()`, `child(i)`, `child_count()`,
  `named_child(i)`, `named_child_count()`, `children()`, `named_children()`,
  `parent()`, `next([named])`, `prev([named])`, `descendant_at(byte)`.

Child indexes are 0-based. A tree stays alive as long as any node off it does.

## Panels

`thor.panel` creates a dockable panel; `:render` replaces its contents with a
list of nodes, `:show` reveals it and `:close` hides it. Re-render as often as
you like — the previous contents and their callbacks are released each time.
A plugin may create 16 panels; a new id past that raises an error, and calling
`thor.panel` again with an id it already has returns that panel.

```lua
local p = thor.panel { id = "status", title = "Status", dock = "right" }

p:render {
    { kind = "label", text = "3 files changed", role = thor.theme.comments },
    { kind = "row", gap = 6, children = {
        { kind = "button", text = "Stage", on_click = function() stage() end },
        { kind = "button", text = "Commit", on_click = function() commit() end },
    }},
    { kind = "separator" },
    { kind = "list", items = paths, on_select = function(row, item) open(item) end },
    { kind = "canvas", height = 120, draw = function(ctx)
        ctx:rect(0, 0, ctx.w, ctx.h, thor.theme.background)
        ctx:text(4, 4, "hello", thor.theme.foreground)
    end },
}
p:show()
```

Node kinds: `label`, `button`, `row`, `column`, `list`, `separator`, `spacer`,
`canvas`. `role` is a theme role, `gap` the spacing inside a row or column, and
`height` fixes a canvas's or spacer's height. `dock` is `"right"` or `"bottom"`.
For text entry use `thor.prompt`. A tree holds at most 32 levels and 4096 nodes;
the rest is dropped and the log says so.

A canvas draws in canvas coordinates, clipped to itself. Inside `draw`:
`ctx.w`, `ctx.h`, `ctx:rect(x, y, w, h, role)`, `ctx:outline(x, y, w, h, role)`,
`ctx:text(x, y, text, role)`, `ctx:line(x0, y0, x1, y1, role, thickness)` and
`ctx:measure(text)` returning width and height. The drawing calls do nothing
after `draw` returns, so a kept `ctx` is of no use.
