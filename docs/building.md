# Building from Source

## Get the code

Thor vendors HarfBuzz and tree-sitter bindings as git submodules, so clone with
them:

```bash
git clone --recurse-submodules https://github.com/Nov0cx/Thor
```

(Already cloned without them? `git submodule update --init --recursive`.)

## Dependencies

Thor depends on:

- [HarfBuzz](https://harfbuzz.github.io/) (via the
  [odin-harfbuzz](https://codeberg.org/mgavioli/odin-harfbuzz) bindings) for
  ligature shaping.
- [tree-sitter](https://tree-sitter.github.io/tree-sitter/) (via
  [odin-tree-sitter](https://github.com/laytan/odin-tree-sitter)) for syntax
  highlighting.
- Lua 5.4 (Odin's bundled `vendor:lua`) for the plugin system.

HarfBuzz and the tree-sitter runtime/grammars are local build artifacts, built
once per machine. The one-time setup:

```bash
odin run build.odin -file -- deps
```

This locates the MSVC tools itself on Windows (via `vswhere`), so no developer
shell is needed just to run it. It builds HarfBuzz and every tree-sitter
grammar `build.odin`'s `GRAMMARS` list names. The build is reproducible: each
grammar is pinned to a commit, and the HarfBuzz archive is checked against a
SHA-256. Run `deps` again after a pull that moves a pin or the HarfBuzz
version; it rebuilds only the libraries that changed. For the manual recipes
behind each step (useful if `deps` fails), see
[`vendor/README.md`](../vendor/README.md).

### Windows

Lua links against `lua54.dll`; the build program copies it next to the
executable from Odin's `vendor` directory the first time it is missing.

The executable carries an icon and a version block. The build program writes
`bin/thor.rc` from `assets/branding/thor.ico` and the `VERSION` constant of
`thor/cli.odin`, and the compiler builds it with `rc.exe` from the Windows SDK,
which the MSVC tools already put on PATH. A checkout without the icon file
builds too, and gets the default icon of the linker.

Builds are unsigned. Setting `THOR_SIGN_PFX` (and `THOR_SIGN_PASS` for a
protected key) makes the build sign the executable with `signtool` after it
links; with the variable unset nothing runs.

### Linux

The system HarfBuzz library is used; install it through your package manager
(e.g. `libharfbuzz-dev`). Lua links statically from the vendor package, so no
shared library needs copying.

The released Linux archive is built on Ubuntu 20.04, so it runs on any
distribution with glibc 2.31 or newer. CI fails a build that needs a newer
glibc. A binary you build yourself needs the glibc of the machine that built it.

### macOS

HarfBuzz and Lua 5.4 come from Homebrew (`brew install harfbuzz lua@5.4`); see
[`vendor/README.md`](../vendor/README.md) if the link step complains about a
Lua ABI mismatch — the unversioned `lua` formula is not 5.4.

## Building

`build.odin` drives everything; run it from the repository root. The editor
lands in `bin/debug` (or `bin/release`), together with a fresh copy of
`assets/`, `plugins/` and `settings/` — Thor moves its working directory to
the executable at startup, so it loads those from beside the binary. The
folder it opens still comes from the directory it was started in. A Windows
release build also writes `thor.com`, the console program a shell runs for
`thor fmt` and `thor --version`.

```bash
odin run build.odin -file -- deps           # get and build HarfBuzz + tree-sitter, once
odin run build.odin -file                   # build, debug
odin run build.odin -file -- run            # build and start
odin run build.odin -file -- run -release   # build and start an optimized one
odin run build.odin -file -- run -profile   # optimized, with profiler zones, into bin/profile
odin run build.odin -file -- check          # type-check, no binary
odin run build.odin -file -- check -vet     # the same with -vet, as CI runs it
odin run build.odin -file -- bench          # time parse, diagnostics and completion
odin run build.odin -file -- bench -strict  # the same; fail when a measure is over its budget
odin run build.odin -file -- clean
odin run build.odin -file -- -h             # list the flags
```

`run.bat` and `run.sh` are one-line wrappers for `-- run`.

Linking needs MSVC on PATH (Thor links `harfbuzz.lib` and `libtree-sitter.lib`).
`odin run build.odin` finds `VsDevCmd.bat` itself via `vswhere`, so a plain
shell works for it; a bare `odin build main` needs a developer shell.
`odin check` needs neither.

## Profiling

A profile build records a [spall](https://gravitymoth.com/spall/) trace. It
uses the release flags, keeps the console for the log, and lands in
`bin/profile`.

```bash
odin run build.odin -file -- run -profile               # named zones
odin run build.odin -file -- run -profile -profile-all  # every procedure too
odin run build.odin -file -- run -profile-min:5         # every procedure, less short leaf calls
```

The trace is `user/thor.spall` beside the binary, written over at each start
and complete once the editor closes normally. Open it at
<https://gravitymoth.com/spall/spall-web.html>.

`-profile` records the frame phases (poll, language dispatch, plugins, build,
present), the startup and shutdown steps, highlighting, tree-sitter parses and
one zone per language request, file load and save, git status and font bake
on their own threads. Each worker thread has one zone for its whole job, and a
language request shows its wait in the queue, its revision and its file.
`-profile-all` records each procedure call as well: it is several times slower,
and a few seconds make a trace of hundreds of MB. `-profile-min:<µs>` is
`-profile-all` less the calls shorter than that which call no recorded
procedure; at 5 µs the trace is about 20 times smaller. Other builds contain no
profiler code.

`tools/profreport` prints a summary of a trace: count, total, self, mean and
maximum time of each zone on each thread, or each instance of one zone.

```bash
odin run tools/profreport -- bin/profile/user/thor.spall -min:2   # zones with a max of 2 ms or more
odin run tools/profreport -- bin/profile/user/thor.spall -list:frame -min:17
```

## Testing

```bash
odin run build.odin -file -- test           # every tested package, into bin/test
odin run build.odin -file -- test -release  # the same with the release flags
```

A release is built without bounds checks and asserts, so the release workflow
runs the tests both ways.

Or one package at a time from a developer shell:

```bash
odin test font     # font/icon atlas pipeline + ligature shaping
odin test theme    # theme loading and the generator
odin test thor     # async file load/save round-trip
odin test syntax   # tree-sitter highlighting
odin test plugin   # Lua plugin host
odin test textedit # buffer, cursors, undo/redo
odin test lang/odin # Odin language intelligence
odin test watch    # file-system watcher
odin test shell    # shell profiles and process execution
odin test vt       # terminal emulator: escapes, grid, scrollback
```

Tests run with the repository root as the working directory, so they find
`assets/`, `plugins/` and `settings/`.
