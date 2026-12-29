# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Thor is a code editor written in Odin on top of raylib. `README.md` is the short front page — what
Thor is, how to get it running and how to use it, and nothing more; every other user-facing page
belongs in `docs/`. This file covers what is needed to change the code.

## Commands

`build.odin` is the build driver — run it from the repository root:

```bash
odin run build.odin -file -- deps          # fetch submodules, build HarfBuzz (once per machine)
odin run build.odin -file                  # build into bin/debug
odin run build.odin -file -- run           # build and start
odin run build.odin -file -- run -release  # optimized, into bin/release
odin run build.odin -file -- run -profile  # release flags + spall zones, into bin/profile; -profile-all times every proc
odin run build.odin -file -- check         # type-check only (main reaches every package)
odin run build.odin -file -- check -vet    # the same with -vet, which CI gates on
odin run build.odin -file -- test          # every package with tests, into bin/test
odin run build.odin -file -- test -release # the same with the flags a release is built with
odin run build.odin -file -- clean
odin run build.odin -file -- gen_syntax    # kind.odin + views.odin of lang/odin/syntax from syntax.schema
odin run build.odin -file -- bench         # time parse, diagnostics, completion, the Seam grammar (release flags); -strict fails over budget
odin run build.odin -file -- -h -verbose   # flags; -verbose echoes each command
```

Per-package and single tests:

```bash
odin test lang/odin                                            # one package (package name is `odin`)
odin test thor -define:ODIN_TEST_NAMES=thor.test_overlay_exact_and_adjacent # one test: <package>.<proc>
odin check thor -no-entry-point                                # type-check one package, no linking
```

Tests run with the repository root as the working directory, so they find `assets/`, `plugins/` and
`settings/`. When a package gets its first `_test.odin`, add it to the `packages` list in
`run_tests` (`build.odin`) or CI will skip it. `run_tests` runs every package even after one fails,
then names the failed ones together.

Every push and pull request runs `.github/workflows/{windows,ubuntu,arch,macos}.yml`: each runs
`build.odin -- deps`, then `check -vet`, builds the editor and runs `build.odin -- test`, so a merge
is gated on `-vet` and the tests of all four platforms. No test opens a window, so the runners need
no display. `-vet` covers the packages `VET_PACKAGES` (`build.odin`) names — add a new package
there, since the flag alone also reaches the third-party bindings under `vendor/`.

`deps` is reproducible: the HarfBuzz archive is checked against `HARFBUZZ_SHA256`, and the built
library has a stamp that names the version and flags it was built from, so a change builds it again.
`ODIN_VERSION` (`build.odin`) is the Odin release tag every workflow
installs; move it with the toolchain a change needs.

A Windows `-release` build also writes `thor.com` beside `thor.exe`: the same `main` with
`-define:THOR_CONSOLE_SHIM=true` and the console subsystem. cmd runs `.com` first and waits for a
console program, so `thor fmt` and `--version` keep their output and exit code there; a launch is
handed on to `thor.exe` (`cli_forward`), which waits only under `--wait`. The update swap carries it
(`LOCKED_NAMES`), and adds it to an install that has none.

A push of a `v*` tag runs `.github/workflows/release.yml`: it runs the tests, then runs them again
with the release flags (`test -release`: no bounds checks, no asserts), builds `-release` on
all four CI platforms, packs `bin/release` (binary + `assets/`, `plugins/`, `settings/`, `docs/`) into a zip
or tarball, and publishes them. The publish job needs every build job, so one broken platform makes
no release. A manual run builds the same archives and stops before the publish.

Linking needs MSVC on PATH (Thor links `harfbuzz.lib`). `build.odin` locates
`VsDevCmd.bat` itself via `vswhere`, so a plain shell works for `odin run build.odin`; a bare
`odin build main` / `odin test <pkg>` requires a developer shell. `odin check` needs neither.

The GUI does start from an agent-spawned process — what read as a hang was `rl.InitWindow` taking
40 s, which `platform/dinput_windows.odin` now removes. Launch it detached and read `user/thor.log`
beside the binary, never through a pipe the tool waits on:

```powershell
$p = Start-Process bin\debug\thor.exe -PassThru -RedirectStandardOutput out.txt
# wait for "Startup took" in bin/debug/user/thor.log, then Stop-Process -Id $p.Id
```

`odin check` / `odin build` / the test suites stay the faster signal, and are the whole signal in CI.

## Hooks and skills

`.claude/` holds the agent tooling. Two PowerShell hooks in `.claude/hooks/`, wired in
`.claude/settings.json`, run on every `Edit` and `Write` of an `.odin` file:

- `check-platform-import.ps1` (PreToolUse) — blocks a `vendor:raylib` import outside `platform/`, and an OS-specific import in a file that is not the
  matching platform file. `core:sys/windows` needs a `_windows.odin` name, `core:sys/posix` a
  `_posix.odin` one, `core:sys/linux` and `core:sys/darwin` either `_posix.odin` or their own suffix.
  It reads the `Write` content and the `Edit` replacement text, and exits 2 with the split to make.
- `odin-check-package.ps1` (PostToolUse) — type-checks the package of the edited file: `odin check
  <dir> -no-entry-point`, `odin check main` for `main/`, `odin check <file> -file` for a root file
  like `build.odin`. It skips `vendor/` and `bin/`, and skips `_test.odin` files because `odin check`
  drops them. A failure exits 2 with the compiler output.

Four skills in `.claude/skills/`:

- `verify` — the verification sweep to run after an Odin change: per-package type-check, the Linux
  and macOS cross-checks with their expected noise named, then `build.odin -- test`. It also covers
  the two lists a change can silently miss: the `packages` list in `run_tests` and `lang/LANGUAGE_INTELLIGENCE.md`.
- `update-docs` — brings `README.md` and `docs/` back in step with the code (settings, keybinds,
  plugin permissions, build steps) after a user-facing change, and regenerates `docs/html/`. Detail
  lands in `docs/`; `README.md` gets a line only when the front page would otherwise be wrong.
- `changelog` — records a user-visible change in `CHANGELOG.md` as short bullets under the right
  `year.month.patch` heading. Owns that file alone, so it composes with `update-docs`.
- `release` — cuts a release: `VERSION` in `thor/cli.odin`, the changelog heading, the `v*` tag, and
  the `gh` watch of `release.yml` until the archives are published. Marked
  `disable-model-invocation: true`, so it runs only when the user types `/release`; the agent never
  tags or publishes on its own.

Three subagents in `.claude/agents/`: `layering-reviewer` and `ownership-reviewer` (read-only
reviews of a diff) and `changelog-writer` (runs the `changelog` skill).

## Layout and dependency direction

Packages only ever depend downward in this list; keeping that direction is what lets the lower layers
be tested headlessly.

- `atomicfile` — `atomicfile.write` replaces a file through a temp file beside it and a rename, so a
  crash mid-write leaves the old file whole. Every write that overwrites user or session data goes
  through it. A leaf: imports only `core:`.
- `prof` — the spall profiler of a profile build (`-profile` sets `THOR_PROFILE`, `-profile-all`
  also `THOR_PROFILE_ALL`, which declares the `@(instrumentation_enter/exit)` hooks;
  `-profile-min:<µs>` sets `THOR_PROFILE_MIN_US`, which drops short leaf calls). Every call
  is a no-op in other builds. `prof.scope(name, args)` / `prof.proc_scope()` time the enclosing scope,
  `zone_begin`/`zone_end` a span that is not one scope; a worker records only after
  `prof.thread_scope(name)` at its top, which is also a zone for the whole job. The trace is
  `user/thor.spall`; `tools/profreport` summarises it. A leaf: imports only
  `core:` and `base:`; any package may import it except `lang/odin/sema` and `lang/lsp`.
- `lockfree` — the lock-free hand-offs between threads: `Stack` (intrusive multi-producer stack, the
  consumer takes every node at once, oldest first; `T` holds `queue_next: ^T`), `Byte_Ring`
  (single-producer byte ring, a full producer waits on `ring_wait_space`) and `Mpmc` (bounded
  Vyukov ring). A leaf: imports only `core:` and `base:`.
- `luaconf` — config files are Lua. `eval_file` runs one in a fresh sandboxed Lua state (string,
  table, math, utf8, a trimmed base library, a read-only `thor` table with `os`/`arch`/`env`; a
  time and a memory budget) and returns the table as a `core:encoding/json` Value tree, so a loader
  walks it as it walked JSON. `patch`/`append_entry` edit one `key = value` in the source and keep
  comments; a key set by code is `.Computed`, and the caller asks the user to edit by hand.
  `convert_json` writes a `.json` as `.lua` and keeps the old file as `.json.bak`. A leaf: imports
  only `core:`, `base:runtime`, `vendor:lua/5.4` and `atomicfile`.
- `piecetable` — the buffer representation. Pure data structure. Keeps the contents materialized as
  one snapshot with free space at both ends, patched by `piecetable_view` on the first read after
  an edit from the one span the edits cover, moving the shorter side.
- `textedit` — UI-independent editing core: cursors, selection, movement, edits, undo/redo with
  coalescing. Bumps `State.revision` on every content change; everything downstream compares against
  a stored revision to decide what is stale. `textedit.text` **borrows** that snapshot — reading it
  costs nothing between edits, but it dies at the first read after one, so a caller that keeps the
  text across an edit (or hands it to a thread) needs `text_clone`.
- `vendor/loom/loom` — Loom, the UI library: a submodule (`Nov0cx/Loom`) imported everywhere as
  `ui "../vendor/loom/loom"`. A leaf that imports only `core:`/`base:`. There is no `ui/` or
  `widgets/` package: the tree is declared once a frame from plain state. A missing capability is
  added upstream in Loom and the submodule pointer bumped, not worked around here.
- `input` — the spelling of keys and modifiers in a chord. Loom owns the set: `setting.Keybind` is
  `{ui.Key, input.Modifiers}` plus an optional `lead` press for a two-step bind (`"ctrl+m c"`,
  `"prefix c"` follows the `chord_prefix` bind). `thor_global_key` holds the pending lead in
  `thor.chord_pending` and matches the second press against `thor.chord_lead`.
- `platform` — the only package that imports `vendor:raylib`: the window and frame (`window_open`,
  `frame_begin/end`), time, clipboard, dropped files, raw input (`next_key_press` with the layout
  remap, `modifiers_down`, mouse), 2D drawing (`list_begin/end`, `triangles_begin`/`vertex`,
  `draw_texture`, scissor), textures and images (`image_decode` is safe on a worker thread), the
  built-in font, and 3D models, shaders and render targets. It speaks its own handle types
  (`Texture`, `Image`, `Model`, `Shader`, `Render_Target`) and Loom's vocabulary (`Rect`, `Color`,
  `Vec2` are aliases of the `ui` types, so `font` names them without importing Loom). It imports
  `core:`, `base:`, raylib and Loom. `build.odin -- check` fails on a raylib import anywhere else,
  and the PreToolUse hook blocks one.
- `font` — HarfBuzz shaping, the per-size atlas and the shaped-line cache (`font.measure`,
  `font.draw`, `font.line_height`). Owns its baked `Glyph_Set`s (atlas texture + glyph metrics; the
  backend's built-in font is one too, `builtin_set`) and imports no Loom. A character the
  atlas lacks is rasterized on demand from the family's own file, then a system face
  (`font/fallback.odin`), onto per-size pages that grow.
- `theme` — the named roles, `role_color` (public plugin API, do not rename), the contrast helpers
  and the generator. Colours are `ui.Color`. A theme file is Lua keyed by role id (`COLORS[i].role`);
  `load_json` reads the old shape for the converter only.
- `snippet`, `search`, `markdown` — leaves: the LSP snippet grammar, the find engine (case folding,
  whole word, regex), and the markdown parse and layout. The host answers four callbacks: text width, line height, image size and code highlight.
- `editview` — the editor's state and behaviour with no drawing: folding, soft-wrap visual rows,
  the completion lifecycle, live snippet sessions, key handling. An `Editor` *borrows* a
  `textedit.State` and never owns document data. The view drives it through intents
  (`editor_press`, `editor_drag`, `editor_release`, `editor_hover`, `editor_leave`, `editor_wheel`,
  `editor_text`, `editor_key`), and each syncs the live snippet session first. It talks to the app
  through `#type proc` callbacks (`Goto_Definition_Proc`, `Hover_Proc`, `Completion_Proc`, …),
  never by importing `thor`. Inlay hints (`editor_set_inlays`, borrowed) open a gap before their
  byte that the caret x, the hit-test and the scroll count. A zone (`editor_set_zone`) adds spacer
  `Visual_Row`s below a line for the host's nodes; no offset maps to a spacer, and the host
  painters skip them. `editor_set_on_action` reports each keymap action that ran, by its
  keybinds name.
- `render` — the Loom backend: answers Loom's measure callbacks from `font`, replays the draw list
  through `platform`, and `poll_input` turns `platform` input into Loom's event stream (AltGr
  suppression, repeat and release synthesis).
- `syntax` — the highlighting engines. It yields spans tagged with a scope
  name and fold ranges, and knows nothing about themes or colors. Two engines: `Lexer`
  (`lex_engine.odin`, per-buffer `lexer.Doc`s) and `Odin` (`odin_engine.odin`, its own incremental
  `odinsyntax` parse per buffer). `tree.odin` builds the token tree `thor.syntax` hands out. `syntax/lexer` (package `lexer`) is the native grammar engine: the
  compiled `Grammar_Def`, a lazy byte DFA for patterns, the line scanner, line-state checkpoints
  (`Doc`, `doc_edit` stops when a line's state converges) and the token tree for folds. It imports
  only `core:`.
- `plugin` — the Lua 5.4 VM, the language registry plugins fill at load, and the mapping from
  scopes to theme *roles*.
- `lang` + `lang/odin` + `lang/lsp` — language intelligence (see below). `lang/lsp` may import only
  `core:*`, `base:runtime`, `lang`, `lockfree`, `luaconf` and `shell` — never `setting`, which
  imports `lang`.
  `lang/odin/syntax` (package `odinsyntax`, not `syntax`, which is taken) is the next engine's
  front end (`lang/LANGUAGE_INTELLIGENCE.md`): the lexer, the error-resilient parser (`parse`) and the
  lossless green tree. It imports only `core:`. A token is inline in an 8-byte child slot and holds
  no text — read it through the red layer (`syntax_token_text`, `node_text`) — and a node is known
  by its position, not its green pointer. `reparse` consumes the old `Parse`: the new tree owns it
  as its `base` and shares its nodes, so free only the newest. `debug_dump` prints its tree, trivia optional;
  `testdata/*.dump` are its snapshots (`-define:SYNTAX_BLESS=true` rewrites them). Node kinds and
  the typed views (`as_value_decl`, `value_decl_names(&v)`, …) are generated from `syntax.schema`
  by `build.odin -- gen_syntax` (`lang/odin/syntax/gen`, package `syntaxgen`); edit the schema, never
  `kind.odin`/`views.odin`, and regenerate — a test fails when they are stale, and the corpus test
  checks each view against the parser.
  `lang/odin/sema` (package `odinsema`) is the next engine's analysis layer: `item_tree` (the
  top-level declarations of one file; owns its strings), `file_in_build` (suffix rules and
  `#+build` for a `Target`), `when` evaluation (`guard_state`; conditions are compiled into the
  item tree, so it stays target-independent), `package_scope`, `file_imports` (alias → package
  directory), `scope_map`/`resolve_at` (what each identifier in a body names lexically) and the
  query DB (`db*.odin`). A request reads through a `Snapshot` (`snapshot_begin`/`snapshot_end`):
  `db_file`, `db_parse`, `db_package`, `db_workspace` give refcounted values pinned until
  `snapshot_end` (`db_parse_release` drops one parse early). Lock order: workspace slot, package
  slot, file slot, then `Db.lock`, `Db.lru_mutex`, `Db.type_mutex` or `Db.cache.mutex`. It imports only
  `odinsyntax` and `core:`.
  The type layer: `types.odin` (the `Type_Table`; a type built from element types is interned, a struct,
  union, enum, bit_field, proc or tuple literal is not, and a named type is unique by its `Symbol`), `check.odin` (`Checker`, `decl_type`, `type_expr`, `lookup_name`),
  `const.odin`, `expr.odin` + `call.odin` + `builtins_check.odin` (`expr_type`, calls, groups,
  generics) and `query.odin` (`expected_type_at`, `type_members`, `selector_symbol`,
  `symbol_range`, `expr_under`). A `Checker` owns its arena, borrows a `Snapshot` and must be
  destroyed before `snapshot_end`. `checker_destroy` freezes what it typed into a Db-held
  `Type_State` (`type_cache.odin`) and `checker_init` copies the state of its key (configuration,
  home package, buffer) when the files and packages it read are unchanged; an entry that reads the
  request's buffer, directly or through another entry, is never frozen. A frozen state is
  immutable after publish.
  The formatter (`lang/odin/format`, package `odinfmt`) prints from the `odinsyntax` tree too;
  `core:odin/parser` is a test oracle only.
- `setting`, `watch`, `shell` — JSON settings/keybinds, the async recursive file-system watcher,
  process execution and the pseudo-terminal a shell runs on.
- `vt` — the terminal emulator: the escape parser, the cell grid, the scrollback and the key, paste
  and mouse encoders. A leaf: no UI, no OS calls, no threads, so all of it is tested headlessly.
- `msvc` — where VsDevCmd.bat is, found with vswhere. A leaf both `shell` (the developer-prompt
  profile) and `build.odin` import, so the lookup exists once.
- `update` — the self-updater: release check, download, checksum and the file swap. Imports `shell`.
- `thor` — the application: owns `Thor` (all state), declares the whole tree once a frame
  (`thor_frame`, `thor/view.odin`), and hosts everything else. It reaches the window, the GPU and
  the clipboard through `platform` alone. `main` answers the CLI (`thor fmt`, `--version`), starts
  the log and the profiler, sets up the debug tracking allocator and calls `thor.init/run/shutdown`.

`Thor.run` is a plain per-frame loop: poll (dropped files, watcher, settings, IO) → reap async
results → plugin ticks (`plugin.manager_dispatch_tick`, throttled to `TICK_INTERVAL`) →
`render.poll_input` → `for ui.frame(input) { thor_frame }` → `ui.draw_list` → `thor_render_models` →
`render.draw` → `free_all(context.temp_allocator)`. Anything allocated for one frame goes in the
temp allocator.

`ui.frame` runs the build up to three times a frame while a pass changes what the last one laid out
(an input edge, a `changed` widget, a new node, `set_focus`, a new hovered node). Input edges and
`dt` reach only the first pass, so code that reacts to input runs once; work that advances with time
on its own (`platform.frame_time`) must check `thor.frame_pass == 0`. Input is polled once, before the
loop, since `poll_input` drains the backend's queues.

## UI (Loom)

Each view is state on `Thor` plus a `thor_*_view` procedure that declares its nodes every frame.
`GOOD_UI.md` defines good UI for Thor (tokens, component rules, a review checklist); check a UI
change against it.

- Sizes, radii, shadows, scrims, type sizes and durations come from `thor/tokens.odin` (`tk_sp`,
  `tk_h`, `tk_w`, `tk_rad`, `tk_shadow`, `tk_scrim`, `tk_font`, `TK_FADE`, `TK_ROW_FADE`, `TK_ENTER`). Each
  pixel token is scaled by `font_size / 18`; `tk(n)` scales a width one view uses once. A list row
  takes `TK_ROW_FADE` and a transparent base fill (`nil` cannot fade). A button or control goes through
  `thor_control` (`thor/controls.odin`): focusable, a ring on keyboard focus, a fade on hover out.
  A modal root sets `focus_scope = true`.
- `Thor` holds no node or widget pointers. `editors: [MAX_PANES]editview.Editor` are values; the
  `layout` preset (`thor/panes.odin`) shows the first `thor_pane_count` of them, numbered down each
  column, then across. A layout change goes through `thor_set_layout`, a file into a given pane
  through `thor_show_file_in_pane` / `thor_open_file_in_pane`, which grow the layout first.
- Focus is a node id, so a command cannot assign it. `thor.focus_request` names the pane the next
  frame focuses; `thor.focus_owner` is the pane the view saw last frame. Pane keys are `"pane0"` …
  `"pane5"` (`thor_pane_key`), `"explorer"`, `"console"`.
- Modal state is a bool on `Thor` (`settings_open`, `git_open`, `find_open`, `palette_open`, …).
- The tutorial (`thor/tutorial*.odin`) is native: chapters of steps in `tutorial_chapters.odin`,
  each done by a `Check_Action`, `Check_Proc`, `Check_Next` or `Check_Lab`. Every route that runs
  an action calls `thor_note_action` — the palette, the menus, `thor_dispatch_app_bind`, the
  global chords through `thor_app_key_hit` and the editor through `editor_set_on_action` — so a
  new route to an action needs that call too. The spotlight reads `thor.region_rects`, filled
  where each region's scope is declared and reset each frame. Progress is
  `sessions/tutorial.json`, written only after it was read.
- The theme is pushed once: `thor_push_theme` maps Thor's roles onto Loom's slots and calls
  `ui.set_theme`. Do not add per-node colour setters.
- A tooltip is declared at its node (`ui.tooltip`); `thor/tooltips.odin` holds the helpers
  (`thor_tip`, `thor_menu_tip`).
- Loom has no key routing: call order is priority, so the global keymap runs before the tree is
  built.
- `ui.begin_frame`/`ui.end_frame` run one pass and stay one frame behind on interaction geometry: a
  new node has a zero rect and no hover until frame two, so a test that drives them pumps 2–3
  frames before it asserts.
- A duplicate node id in one frame panics under `ODIN_DEBUG`. A loop body needs `ui.push_id_int(i)`
  or an explicit `key`.
- `render.draw` ends with `platform.list_end`, which drains the batch (`rlgl.DrawRenderBatchActive`)
  before it restores the GL state. rlgl uploads the batch late, so the pending tail of the frame
  otherwise draws under the restored state. The model 3D pass runs before `render.draw` for the same
  reason.
- Loom's wheel is positive for scroll down. `Cmd_Text.pos.y` is the baseline, `font.draw` takes the
  top, and `font_metrics` must return a negative descent.
- `render` ignores `Cmd_Push_Clip.radius`: a `platform.scissor_begin` clip is axis-aligned.
- `ui.dockspace` opens and closes its own node; `ui.panel` / `ui.end_panel` are a pair; `ui.scope`
  closes at the end of the enclosing Odin scope.
- `text_width` bypasses Loom's text cache on purpose; positional queries go to `render`'s backend
  callbacks, where `font`'s shaped-line cache is.

## Platform split

Windows, Linux and macOS all build (one workflow each). No shared file may import
`core:sys/windows`: OS calls live in a `<name>_windows.odin` / `<name>_posix.odin` pair tagged
`#+build windows` / `#+build !windows`, with the platform-free part in `<name>.odin`. Odin has no
forward declarations, so the shared file states the contract — the types and procedures both
platform files must supply — as a comment. The pairs are `shell/shell_*`, `shell/child_*` (the
piped child process a language server runs in), `watch/watch_*`,
`thor/windows_*` (multi-window records), `thor/wm_linux.odin` / `thor/wm_other.odin` (the desktop cursor
and the X11 `_NET_WM_MOVERESIZE` hand-off of a titlebar or edge drag), `thor/dialogs_*` (file pickers), `thor/filemap_*` (the
load worker's whole-file read: a mapping on Windows, `read` on POSIX, where a truncated mapping is SIGBUS), `thor/reveal_*` (file-manager reveal and the browser open
behind Help > Documentation) and `platform/dinput_*` (the DirectInput block around window creation:
raylib's game-controller scan reads every HID device, and one that does not answer costs seconds —
the Windows half refuses `dinput8.dll` through its own import table for the length of `InitWindow`). `watch/` is the one three-way split —
`watch_windows.odin` blocks on ReadDirectoryChangesW, `watch_linux.odin` on inotify, and
`watch_posix.odin` (`#+build darwin, freebsd, openbsd, netbsd`) on kqueue, one descriptor per path,
listing a directory again when it changes. `watch/scan.odin` and `watch/poll.odin` are deliberately
platform-free, so the polling watcher's diff is testable on Windows, and Linux and the kqueue worker
fall back to it when their interface does not start or runs out of watches or descriptors — the
latter mid-session, since the cap is only met part-way through the tree.

Only Windows can be run here, so a POSIX change is verified by cross type-check:
`odin check main -target:linux_amd64` and `-target:darwin_arm64`. Both need libraries the Windows
Odin distribution does not ship — Linux misses `vendor/stb/lib/*.a` (the CI workflows build them),
and macOS misses a Darwin branch in the vendored HarfBuzz binding (`macos.yml` injects one) — so
the panics those two raise are expected noise; any other error is real.

## Multi-window

raylib owns one window per process (the GL context, the input state and `font`'s atlas are all
process-global), so **a second window is a second process**, launched with the workspace as its path
argument — exactly what a shell launch passes. `thor/windows.odin` holds the whole mechanism:
`shell.spawn` starts the process, and each window records the folder it owns in
`sessions/windows/<path-key>.json` (pid + HWND) so a folder already open somewhere is raised instead
of opened twice — two processes on one folder would fight over its session file. A record is trusted
only while `IsWindow` holds and the window still belongs to the recorded pid; a crashed window leaves
a record the next reader prunes. user32 cannot be linked (its `CloseWindow`/`ShowCursor` collide with
raylib's), so those calls are resolved from `user32.dll` at runtime. POSIX has no portable way to
raise another process's window, so `windows_posix.odin` proves the pid with `kill(pid, 0)` and
`thor_focus_window` shells out to whatever helper the machine has — `xdotool` or `wmctrl` on a
desktop, `osascript` on macOS. It returns whether the raise went, and `thor_flash_open_elsewhere`
says which happened; a false there is ordinary (Wayland, a missing helper, no Accessibility grant),
so the folder still reads as taken, it is only not brought forward.

Folder opens the user drives go through `thor_open_folder_request`, which settles the no-choice cases
and then obeys the `open_folder_in` setting (`ask` / `same` / `new`). `thor_open_folder` itself still
replaces the workspace outright — call it only when the window is already decided.

## Terminals

The console panel holds one terminal per tab, each a real terminal emulator over a shell on its own
pseudo-terminal. `shell/profile_*.odin` detects the shells installed on the machine (pwsh, Windows
PowerShell, cmd, the MSVC developer prompt, Git Bash, MSYS2, Cygwin, WSL, nu — bash/zsh/fish and
friends on POSIX) as `Profile` records: the executable, its arguments and the `init` commands typed
once at start (the developer prompt loads the MSVC environment with one). The shell starts **once**
and stays alive, which is what makes `cd`, environment variables and that environment persist.

`shell/pty_*.odin` is the process pair. Windows uses ConPTY: two pipes, `CreatePseudoConsole`, then
a `STARTUPINFOEXW` whose proc-thread attribute list names the pseudo-console.
**`PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` takes the HPCON itself as the attribute value, not a pointer
to it, and the client must not start suspended** — either mistake costs the child a
`STATUS_DLL_INIT_FAILED` (0xC0000142) before it runs a line. POSIX opens `/dev/ptmx`
(`posix_openpt`/`grantpt`/`unlockpt`), and the forked child calls `setsid` and `TIOCSCTTY` so the
slave is its controlling terminal — which is what makes ctrl + c a signal instead of a byte. Both
sides set `TERM=xterm-256color`, both resize with the panel (`ResizePseudoConsole`, `TIOCSWINSZ`),
and there is no interrupt call: ctrl + c is a byte the terminal writes.

Killing a shell has to take its children with it: Windows puts the process in a Job Object with
`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, POSIX kills the process group `setsid` made. Teardown is
two-phase: `pty_terminate` is safe to call while the reader blocks in `read` (it kills, then closes
the pseudo-console, which is what wakes that reader), then the thread is joined, then `pty_destroy`
frees.

`vt` is the emulator itself and knows nothing about UI, OS or threads: the DEC ANSI parser
(`parser.odin`) byte by byte with UTF-8 in the ground state, the grid and scrollback (`term.odin`,
`screen.odin`), what every sequence means (`dispatch.odin`), the key, paste and mouse encoders
(`keys.odin`) and text extraction for a selection (`text.odin`). It covers the VT220/xterm set a
shell and a full-screen program use — SGR with 256 and direct colour, the scrolling region, the
alternate screen, origin and insert modes, DEC line drawing, mouse tracking in every encoding,
bracketed paste, OSC titles, palette, hyperlinks, clipboard and the shell-integration marks, and the
device reports a program asks for. Sixel and DCS payloads are read and dropped. A resize keeps the
content and does not reflow a wrapped line.

Byte offsets in, bytes out: `term_feed` takes what the reader read, `term_take_reply` gives back what
the emulator owes the shell (a cursor report, a colour answer), the host writes it and calls
`term_clear_reply`. A bell, an OSC 52 clipboard and an OSC 133 command end are read and cleared
through a `term_take_*` call; the cursor (`cur`), `title` and `cwd` are `Term` fields
the host reads.

`thor/terminal.odin` is the editor side: a `Terminal` owns its `Console`, its pty and its reader
thread, and `thor_active_console` is **nil until the first terminal opens and again when the last one
is closed**, so every user of it needs a nil guard. `thor/console_view.odin` draws the grid — one
node per run of cells that share a style, so a full screen costs a few hundred nodes — and turns keys
and mouse events into the bytes the modes the shell set ask for. A focused terminal claims almost
every chord (`thor_terminal_owns_key`): only the palette, quick open and the panel-focus binds still
reach the editor. Detection is a job like any other (`Shell_Detect_Job`): it runs vswhere and walks
the registry, too slow for the first frame, so the console panel is empty for the first frames and
plugin output printed before it lands is held in `Thor.console_backlog`. `thor_terminals_shutdown`
nils the lists it frees, since draining the I/O queue after it still pumps terminals — a detection
that lands then finds no terminal list and only frees its profiles.

Most shells say nothing about a command ending, so the git status is refreshed when the output goes
quiet (`SETTLE_DELAY`), and at once when a shell does send the OSC 133 mark.

A language server run from `lang/lsp` is a separate child abstraction (`shell/child_*.odin`), not a
pty: a server's stderr log lines landing inside the `Content-Length` frame stream would desynchronise
the JSON-RPC parser permanently, and a server has no use for a terminal.

## Async work

There is one pattern for all off-thread work and it is worth matching exactly: a worker thread does
its job, then pushes the job struct onto a `lockfree.Stack(X_Job)` on `Thor` (`finished_*`; the job
holds `queue_next`); the main thread takes each stack once per frame and applies the result. No lock
is on that path. File loads/saves (`thor/files.odin`), git status, the watcher and the whole `lang`
seam use it; terminal output goes through a `lockfree.Byte_Ring` per terminal. Workers never touch
UI state and never allocate from the main allocator without care.

`Backend.poll` is the one exception: an LSP server can volunteer a result (pushed diagnostics)
between requests, so a backend owns its own push queue and `manager_dispatch` pulls from it once a
frame instead of the backend appending to a Thor-level queue directly.

Debug builds run under `mem.Tracking_Allocator`, so leaks and bad frees are reported at exit. Struct
fields are commented `// owned` vs borrowed; respect that — `shutdown` frees exactly the owned ones.

## Language intelligence (`lang`)

Thor's LSP alternative: LSP-shaped features served **in-client** by native analyzers, with a
subprocess LSP client as an optional second backend behind the same seam.

- `lang/lang.odin` is the seam: a `Backend` vtable (`handles`/`resolve`/`destroy`), a `Manager` that
  routes a `Request` by *routing key* onto a worker pool and reaps `Result`s on the main thread. The
  key is `thor_lang_key`: a file's bare name when a backend claims that name (`lang.manager_claims`,
  outside the `enabled` gate so the key never moves), else its extension — the shape and the
  precedence `thor_highlight_key` already uses.
  **Byte offsets are the position currency** everywhere (the piece table works in bytes), counted
  over source with CRLF collapsed to LF — read files with `source_read`, not `os.read_entire_file`,
  or offsets into a CRLF file miss by one byte per line; an LSP
  backend would convert UTF-16 at its own edge. A backend that wants the buffer changed answers with
  `Text_Edit`s — it never writes files itself.
- Dispatch discipline: each request kind has exactly one consumer slot (`*_request_id`) on `Thor`, so
  every dispatch goes through `manager_request_latest` (immediate, cancels the older same-kind
  request) or `manager_request_debounced` (for triggers that fire while typing). A cancelled result
  is freed without reaching the handler, so `ok == false` always means "found nothing".
- `lang/odin` is the in-client Odin analyzer. This branch is rebuilding it
  (`lang/LANGUAGE_INTELLIGENCE.md`): only `engine.odin` (lifetime +
  seam), `check.odin` (`odin check` diagnostics), `formatter.odin` + `format/` (the printer),
  `syntax_check.odin` (live syntax errors), `symbols.odin` (document and workspace symbols),
  `target.odin` + `definition.odin` + `references.odin` (the caret target, definition, references,
  rename and document highlight), `type_definition.odin`, `hover.odin`, `completion.odin`, `signature.odin`, `semantic.odin`, `actions.odin` (quick fixes),
  `builtins.odin` (the universe scope), `package_doc.odin` and `config.odin`
  remain, with `package_live.odin` (live diagnostics of the whole package), `telemetry.odin`
  (where `odin check` and the live check disagree), `selection.odin`, `hierarchy.odin` and `lens.odin`
  (selection range, call/type hierarchy, code lens). `sema/nil_deref.odin`, `sema/vet_cast.odin` and
  `sema/vet_syntax.odin` hold the nil, cast and syntax-level vet checks. Every file and package read goes through the sema query DB;
  `parse_cache.odin` and `package_cache.odin` are gone. A request that needs types takes the
  lazy checker of its `Request_Context` (`request_checker`), which `request_close` ends before the
  snapshot. `supports` declines every kind outside `IMPLEMENTED` (`engine.odin`).
- The `language_intelligence` setting gates the whole seam: `manager_set_enabled` /
  `manager_set_features` make `manager_request` refuse a kind (and cancel its in-flight work), so no
  dispatch path can forget the check. `manager_allows(ext, kind)` is the per-kind question a caller
  with a fallback asks; `thor_apply_language_settings` pushes the setting onto the manager.
- `lang/lsp` is the subprocess LSP backend, one `Server` per entry of the merged server table
  (`settings/lsp.lua` overlaid by `user/lsp.lua` overlaid by `<workspace>/.thor/lsp.lua`). An
  entry's `enabled`/`features` **seed** that server's `admin_enabled`/`admin_features` at
  `server_create` and state nothing after — `language_backends` owns the keys it names, so a server
  turned off in `lsp.lua` still lists in Settings and can be turned back on, and it stops claiming
  its extensions so a later entry can take the language over. An entry claims routing keys through
  `extensions` (each force-given its leading dot) and `filenames` (whole names, kept verbatim and
  matched first). `lang/LANGUAGE_INTELLIGENCE.md` (section 7) is its design.
  The workspace layer is repo-supplied and names programs, so `client_create` takes
  `trust_workspace` and skips it when false. `thor/lsp_trust.odin` decides: the grant in
  `sessions/lsp-grants.json` keys on (workspace path, SHA-256 of the file), so any edit — a
  plugin's `thor.write` included — asks again through the permission dialog.
  A server is started by the first document event for a key it claims, never at init. One
  pump thread per server does everything that can block on a pipe — spawn, handshake, outbox drain,
  restart — so `notify` on the main thread only queues. `state` is atomic and `caps` is written once
  before the first `.Ready`, which is what lets `supports` read them with no lock. A worker in
  `resolve` (`requests.odin` for the method and the params, `decode.odin` for the reply) shares the
  connection with the pump under two locks — `conn_lock` held shared for a whole round trip, then
  `docs_mutex`, always in that order — and publishes its own buffer to the server before it names a
  position in it, since the pump drains document events on its own schedule. `position.odin`
  converts between the seam's byte offsets and the protocol's UTF-16 `(line, character)`.
  Registration order is the precedence: `thor.init` puts the Odin engine first unless an entry sets
  `"override": true` for `.odin`. `config.odin` reports what a config file got wrong
  (`Config_Problem`) instead of dropping it silently, and resolves `install` per platform plus
  `${workspace}`/`${userHome}`/`${env:NAME}`; `client_server_status` is the snapshot the settings
  panel reads, behind `status_mutex` — a leaf lock over `root`/`restarts`/`last_error`, since a
  status read must never take `conn_lock`, which is held shared for a whole round trip. All three
  `lsp.lua` layers are watched (`thor/settings_watch.odin`) and rebuild the client through
  `thor.lang_reload_pending` at the head of the run loop, never inside an event. One server alone is
  restarted with `server_restart` (`client_restart_server` by id) — the one place the `stopping`
  latch is released; it keeps the documents (`server_launch` re-opens them) and `caps` (read with no
  lock), and clears the crash count a give-up reached. It is deferred through `thor.lang_restart_id`
  at the same point and for the same reason, since it needs `thor_drain_lang_manager` first.
- `thor/lang_host.odin` is the editor side: dispatches requests, routes results back to the pane that
  asked, drops superseded ones. `thor_lang_notify` / `thor_sync_lang_documents` mirror the open
  buffers onto a backend that tracks documents — one `.Changed` per file per frame, driven by
  `Open_File.lang_revision`. `thor_apply_edits` is the all-or-nothing applier every backend edit set
  goes through; a `WorkspaceEdit`'s resource ops (create/rename/delete) join its cross-file Ctrl+Z
  record as `Edit_Undo_File` kinds, and a target no string can restore (a directory) drops the record
  rather than leaving it half reversible.
  Peek definition (`thor/peek.odin`) is the one second consumer of `.Definition`: it dispatches with
  `manager_request` (not `_latest`, which would cancel a go-to) and `thor_on_lang_result` hands it
  the result whose id is `thor.peek.request_id` before the go-to path sees it.
- **`lang/LANGUAGE_INTELLIGENCE.md` is the living source of truth** for how the seam, the Odin
  analyzer and the LSP client work, what is missing and what is broken, and how to add a language
  (analyzer and formatter). Read it
  before adding a feature here, and update it after.

## Syntax highlighting and plugins

Every language is a Lua plugin at `plugins/<id>/plugin.lua`, backed by a native `thor.lexer { … }`
grammar (`plugin/api_lexer.odin`; every grammar language but Odin), `engine = "odin"` (Odin), or a
pure-Lua `highlight` function returning `{start, end, role}` spans. `plugin.Language.engine` picks the
engine; a native engine's scopes take their role from `colors`, else `DEFAULT_SCOPE_ROLES`
(`plugin/highlight.odin`). `plugin/lexer_plugins_test.odin` holds one case per lexer plugin: a new or
changed grammar adds its checks there. Tree-sitter is removed: `register_language` refuses a
`grammar = "<name>"` string and the `highlights`/`injections` queries with a console message.
Extensionless names (`Makefile`, `Dockerfile`) work
because `thor_highlight_key` falls back from extension to basename.

Each scope has its own Syntax role in the theme (`types`, `constants`, `escapes`, `preprocessor`,
`namespaces`, `properties`, `punctuation` beside the older ten); `theme.LEGACY_ROLES` gives a theme
file that does not name one the color of the role that painted it before. A `colors` key may carry a
detail after a dot (`type.builtin`), which falls back to its scope; the Odin engine emits
`type.builtin` and `constant.builtin`, and `plugins/odin/plugin.lua` names every key it colors.

A grammar folds by its token tree. Word brackets (`{ "do", "end" }`) are block keywords; a word after
`.` or before a single `:` is none (`lexer.member_word`), a word in `statement` counts only at a
statement start (`lexer.at_statement`: line start, or after an operator byte, an open bracket, `;`
or `,`), and a pattern with `open`/`close` flags its first token, for a block a multi-word pattern
opens (shell `case … in`). Lua, Ruby, shell and Pascal fold this way; a `branch` pattern (`#if`, `{$IFDEF}`) lets a block that opens in two
branches close once; `indent_blocks` is for
languages without a closer (Python, Nim). Context goes into a state: `eol` ends it with its
line, `back` leaves it without taking the text, and `force` keeps a pattern's scopes over a keyword. In the gaps of a
`relex` match the state's own patterns run again, so a `push` on a bracket there can run twice. Check a grammar change
against a real corpus: every file's
Open and Close tokens should balance (`syntax.lexer_buffer_tokens`), and the spans of untouched
languages should not move.

Colors resolve grammar scope → theme role (plugin) → `ui.Color` (`theme.role_color`); the
analyzer's semantic tokens are layered over the grammar spans in `thor/highlight.odin`
(`thor_merge_semantic` must emit ascending, non-overlapping spans — the editor walks them with one
forward-only cursor).

`thor.syntax` (`plugin/api_syntax.odin`) gives plugins the token tree of a native grammar:
`parse` on the frame (4 MiB at most), `parse` with a callback on a worker thread (a grammar with a
Lua hook lexes on the main thread in 4 ms slices) and `parse_active` from the editor's own lexed
state. `manager_poll_syntax` runs the callbacks once a frame; `manager_destroy` joins the workers and
drops the callbacks.

Each plugin runs sandboxed (`plugin/sandbox.odin`): its own `_ENV`, a trimmed standard library (no
io/package/debug/`load`), path-confined file access, a two-second wall-clock budget per call, and a
`thor` table holding only what `plugins/<id>/manifest.lua` grants
(`exec`/`read`/`write`/`ui`/`keys`/`tick`/`lint`).
A plugin that wants a permission stays unloaded until the user allows it: `thor_load_plugins`
(`thor/plugin_trust.odin`) scans first, runs the permission-free plugins at once, and holds the rest
for one batched prompt whose answer lands in `sessions/plugin-grants.json`. Settings shows the same
state in its "Plugins" category (`thor/settings_ui.odin`): allowing there loads the plugin on
the spot, blocking a running one waits for a restart.

Plugins come from two places, a `Plugin_Source` apart: the bundled `plugins/` beside the binary, and
`<workspace>/.thor/plugins`. A workspace plugin is repo-supplied code, so the permission-free fast
path does **not** apply to it — it is prompted for even when it asks for nothing, in its own prompt
after the bundled group. Its grant keys on (workspace path, id, permissions), in a second
`workspaces` array of the same grant file, so one folder's answer never speaks for another; grants
for folders that are not open are preserved on write. Content is deliberately not hashed — a
re-prompt on every edit would train reflexive "allow" — so an allowed folder is a trusted folder.
An allowed workspace plugin shadows a bundled one of the same id, and shadows it even if its Lua
then errors, so an override never leaves two plugins under one id.

The VM has no per-plugin unload (registrations spread over `m.languages`/`m.commands`/`m.key`/…, and
`Callback.owner` indexes `m.plugins`), so any change to the set rebuilds it: `thor_reload_plugins`
destroys the manager, re-inits, re-wires the host (`thor_set_plugin_host`) and rescans. It must never
run inside an event callback — it destroys the state the frame's view is reading — so the settings and
prompt paths set `thor.plugin_reload_pending` and `thor_poll_plugin_reload` acts on it at the head of
the run loop. `thor_open_folder` calls it directly, before `thor_restore_session`, since the
languages the new set registers decide how the restored files color.

Two rules keep the layering: a Lua C callback runs under `runtime.default_context()`, so anything
allocating host-owned data must first set `context.allocator = m.allocator`; and the `plugin` package
never touches UI — `thor.panel` describes a view as `View_Node` data (`plugin/view.odin`) that
`thor/plugin_panel.odin` declares as Loom nodes, and `thor.syntax` (`plugin/api_syntax.odin`) hands out
tree and node userdata over the same seam. `plugins/README.md` is the plugin-author-facing reference.

## Runtime resources and configuration

Thor moves its working directory to the executable at startup, so `assets/`, `plugins/`,
`settings/` and `docs/` are loaded *beside the binary*; the build stages fresh copies there on every
build, and the updater swaps all four. The folder Thor opens still comes from the directory it was
launched in.

Configuration is layered: the shipped `settings/*.lua` (settings, keybinds, comment
prefixes, tips, and `lsp.lua`, the language-server table), overlaid by `user/*.lua`, overlaid by a
workspace's `.thor/` directory, overlaid by `user/workspaces/<path-key>.lua` (personal settings of one
folder). `.thor/` is checked in, so it applies only the project keys of `settings.lua`
(`setting.WORKSPACE_KEYS`: indentation, formatting, language) and no `keybinds.lua`; a personal key there
lands in `Settings.ignored_keys` and is reported once. A GUI write picks its file with
`thor_active_settings_path(thor, key)`: the Settings scope tab (General / This folder / Project), else
`.thor/` for a project key and `user/` for the rest. `settings/` is **read-only to the running editor** — a build and an
update replace it wholesale, so anything Thor writes goes to `user/` (`setting.USER_DIR`,
`thor_active_settings_path`) or to `.thor/`, never there; `user/` is gitignored, never staged and
never swapped. `update_swap.odin` carries a pre-split install's `settings/*.json` into `user/` once,
on its first update, and `thor/migrate_lua.odin` converts the JSON it finds in `user/` and `.thor/`
to Lua before the config loads (the card about it shows only in `LUA_CONFIG_NOTICE_VERSION`).
`assets/fonts/fonts.json`, `user/fonts.json`, `assets/icons/icons.json` and `sessions/*.json`
stay JSON. `.thor/` also
holds `tasks.lua` (named shell commands surfaced in the titlebar), `odin-analyzer.lua`
(per-workspace analyzer collections and feature toggles — deliberately Thor's own file, not
`ols.json`), `odin-formatter.lua`, `lsp.lua` (server entries merged onto the shipped ones by `id`;
`enabled = false` switches one off) and `plugins/` (the workspace's own Lua plugins). This repo has its own `.thor/`, so
those files serve as working examples.

## User documentation

`README.md` holds only the most important information about the editor: what it is, how to install
and build it, how to open a project, the few keys and commands a first session needs, and links into
`docs/`. Keep it short. Everything else — full keybinding tables, every setting, plugin authoring,
detailed build and platform notes, troubleshooting — goes in `docs/` and is linked from the README,
never copied into it. A new user-facing topic is a `docs/` page, not a new README section.

The user manual is `docs/` (Markdown, one page per topic — getting started, building, configuration,
keybindings, plugins). `docs/generate_html.py` renders it to static HTML in `docs/html/` (gitignored,
not committed); `docs/requirements.txt` names the one dependency. Release archives ship the `docs/`
Markdown sources alongside the binary (see `.github/workflows/release.yml`). The `update-docs` skill
keeps both in step with the code.

## Code style

Comments are terse Odin-standard-library style: a short `//` line above the declaration stating
*what* something is, not a paragraph justifying why. Keep it short. Keep genuinely load-bearing gotchas, compressed
to one line. Field comments stay short (`// owned`, `// NOREF when unset`). Use ASD-STE100 Simplified Technical English (STE).
Dont do segment comments. Dont write comments like a story, only describe feature. Dont write comments for trivial procs.

Indentation is four spaces, not tabs — which is why `-strict-style` is deliberately absent from the
build flags (`-vet` is available via `build.odin -- -vet`).

Always format Odin code with Thor's own formatter before a commit: `bin/debug/thor.exe fmt -w <file>...`
(build first). It reads `.thor/odin-formatter.lua` (160 columns, aligned declarations, sorted
imports). `--check` names the files that differ. Do not format `vendor/`, `testdata/` inputs or the
files `gen_syntax` writes (`lang/odin/syntax/kind.odin`, `views.odin`, `views_table_test.odin`; a test
compares them to the generator). When
the output is wrong, fix the formatter (`lang/odin/format`) and add a test, never hand-format around it.

Always handle errors.

Do if (cheap && expensive) and if (likelytofail && unlikelytofail).

Always handle windows and posix paths.

## Other missing features

look at .todo.txt

## Full Analysis

the analysis skill

## Changelog

The changelog is in CHANGELOG.md. Version numbering is year.month.patch. Changelog should be written in short bulletpoints.

## Git

NEVER add urself as a co author. You are just a tool.