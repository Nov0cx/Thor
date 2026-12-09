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
`thor.refresh_git`, `thor.permissions`, `thor.theme` and `thor.ts`. Each one waits to be called, so a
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

`grammar = "<name>"` still selects a tree-sitter grammar compiled into Thor, with
`colors` mapping its capture names (or their head, so `type.builtin` falls back
to `type`) to roles, and optional `highlights` and `injections` queries (below).
No bundled plugin uses it, and it is removed in a later release.

### Native grammars: `thor.lexer`

`thor.lexer` compiles a table into a grammar. It returns the grammar, or `nil`
and a message (also printed on the console) for an unknown scope, a pattern the
engine cannot run, or an unknown preset. Lines are lexed incrementally from
per-line checkpoints, so a large file stays responsive and an edit lexes again
only until the state of a line matches what it was. `SYNTAX_GRAMMAR.md` in the
repository is the full reference.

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
| `strings` | `{ '"', escape = "\\", multiline = true, scope = "string", interpolate = { … } }`; a one-byte `escape` also takes the next character, a longer one (`"''"`) stands alone |
| `raw` | `{ start, fill, mid, close_start, close_end }`: Lua `[==[…]==]` is `{ start = "[", fill = "=", mid = "[", close_start = "]", close_end = "]" }` |
| `heredoc` | `{ start = "<<", strip = "-~", quotes = [['"]], interpolate = { … } }`; a `strip` byte allows an indented end tag, `indent = true` always allows it, `trailing = true` lets code follow it (`END;`) |
| `comments` | `{ line = "//" or a list, doc = { "///" }, block = { "/*", "*/" }, nested = true }` |
| `operators`, `brackets` | matched longest first |
| `calls`, `declares` | an identifier before `(` (or `{ next = "!" }`), the identifier after a keyword |
| `indent_blocks` | `true` folds by indentation (Python, YAML) |
| `line_start`, `patterns` | `{ match = "…", scope = "…" }` or `captures = { … }`, plus `push`, `pop`, `set` for states; `lookahead = true` ends the token after the last capture |
| `states` | name → a table of the same keys; `inherit = true` takes the main rules too |

A pattern is a `core:text/regex` expression with no backreferences, lookaround
or non-greedy repeats, and `^`, `$` and `\b` only at its start or end. The
longest match wins. A string, comment or heredoc opener at least as long as the
match wins over it, and so does a keyword when the match is exactly that word.
A pattern with no `scope` consumes its match as plain text. With `lookahead =
true`, `([A-Za-z_]\w*)\s*::\s*\(` colors the name and leaves `::` and `(` to
the operators and brackets. Write patterns as `[=[ … ]=]` long strings,
since a bracket class ends a plain `[[ … ]]` early.

`interpolate` is a list of `{ open, close, language }`. An entry with no `close`
(`{ open = "$" }`) takes one identifier as a variable. `language = "self"` (the
default) lexes the inside with the same grammar.

A pattern may carry `hook = function(line, pos, state)` for a token the table
cannot describe. `pos` is the 1-based start in `line`, and the hook returns the
1-based end after the token, a scope name and the new state. A hook that errors,
runs over the budget or names an unknown scope is turned off, and a grammar
with a hook is always lexed on the main thread.

Scopes and their default roles:

| Scope | Role | Scope | Role |
| --- | --- | --- | --- |
| `comment`, `doc` | `comments` | `operator` | `operators` |
| `keyword`, `heading` | `keywords` | `punctuation` | `foreground` |
| `type` | `warning` | `variable`, `property` | `variables` |
| `function` | `functions` | `parameter` | `parameters` |
| `string`, `character` | `strings` | `attribute` | `attributes` |
| `escape`, `constant`, `preproc` | `conflict` | `namespace` | `accent_secondary` |
| `number` | `numbers` | `tag` | `tags` |
| `link` | `links` | `invalid` | `error` |

`thor.scope` holds the same names (`thor.scope.keyword == "keyword"`).
`colors` on a native language takes these scopes, plus `unresolved`,
`inactive` and `deprecated` for the analyzer's semantic tokens.

`thor.theme` holds one entry per color of the theme, and a span, a panel node or
a canvas call takes any of them. A role the theme does not know draws in
`foreground`.

| Group | Roles |
| --- | --- |
| Surfaces | `background`, `second_background`, `contrast`, `buttons`, `active`, `highlight`, `border`, `notifications`, `tree`, `selection_background`, `accent`, `accent_secondary` |
| Text | `text`, `primary_text`, `foreground`, `muted`, `disabled`, `selection_foreground`, `excluded_files`, `links` |
| Status | `success`, `warning`, `info`, `danger`, `error`, `conflict`, `submodule` |
| Syntax | `comments`, `keywords`, `functions`, `strings`, `numbers`, `operators`, `variables`, `parameters`, `attributes`, `tags` |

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

For a tree-sitter grammar, `highlights` replaces its compiled-in highlights query.
 A name ending
in `.scm` is read from the plugin's folder; anything else is the query itself. A
query that does not compile is reported on the console with its byte offset and
reason, and the language keeps the built-in query.

A query may filter a pattern with `#eq?`, `#any-of?`, `#match?` (a regular
expression), `#lua-match?` (a Lua pattern), `#contains?`, `#has-parent?`,
`#has-ancestor?` and the `#not-` form of each. `#is? local` never holds and
`#is-not? local` always holds, since Thor tracks no local scopes. `#set! key
value` states a property of the match: `priority` (default 100; a higher one
wins an overlap), and the injection keys below; `#is? key [value]` tests one.
Other directives are ignored. A predicate Thor does not evaluate, or one
with too few operands, never holds, which retires its whole pattern; the console
names it once.

`injections` replaces the grammar's compiled-in injections query, read the same
way. A match names the range with `@injection.content` and its language with
`@injection.language` or `#set! injection.language "name"`; the range is
parsed with that grammar and colored by the first language registered on it.
Only compiled-in grammars can be injected (a name such as `js` or `py` maps to
its grammar), one level deep, at most 128 ranges per highlight. Without
`#set! injection.include-children` the child nodes of the range are left out.
Each range parses on its own; `injection.combined` is read but not joined.
The bundled languages are on `thor.lexer`, so the compiled-in injections
queries no longer apply to them.

Grammars stay compiled into the editor. Adding one is a source change (see
`CLAUDE.md`); queries over an existing grammar are data.

## Tree-sitter

```lua
local tree, err = thor.ts.parse(source, "odin")
local root = tree:root()

for _, match in ipairs(tree:query "(comment) @c") do
    thor.print(match.c:text())
end
```

- `thor.ts.supports(grammar)` — whether the grammar is in this build.
- `thor.ts.parse(source, grammar)` — a tree, or `nil, message`. Parsing the same
  buffer again as it is edited costs the edit, not the file: the last tree the
  plugin parsed under that grammar seeds the next parse.
- `thor.ts.parse_active(grammar)` (permission `read`) — the same, for the buffer
  in the focused pane, sharing the tree the editor already colors it with.
- `tree:root()`, `tree:language()`, `tree:source()`.
- `tree:query(source)` — the query inline or as a `.scm` file in the plugin's
  folder. Returns an array of matches, each `{ pattern = n, [capture] = node }`,
  or `nil, message` when the query does not compile. `[capture]` is the first
  node a capture bound; `nodes[capture]` lists every node, for a quantified
  capture such as `(comment)+ @c`.
- Node fields: `start_byte`, `end_byte`, `start_row`, `start_column`, `end_row`,
  `end_column`, `named`, `missing`, `has_error`.
- Node methods: `type()`, `text()`, `child(i)`, `child_count()`,
  `named_child(i)`, `named_child_count()`, `children()`, `named_children()`,
  `field(name)`, `parent()`, `next()`, `prev()`, `descendant_at(byte)`.

Child indexes are 0-based, as in tree-sitter itself. A tree stays alive as long
as any node off it does.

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
`ctx:measure(text)` returning width and height.
