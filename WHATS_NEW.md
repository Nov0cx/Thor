# 2026.12.5

- **Color emoji.** Emoji draw in color on Windows.
- **More accurate highlighting.** PHP, Ruby, shell, OCaml, Seam, JavaScript, TypeScript, Python, Pascal, Nim, Jai and Haskell color more names, strings and operators correctly. Blocks that open in both branches of `#if` / `#else` fold correctly.
- **Large workspaces.** Go to symbol in workspace, find references and rename tell you when a workspace has more than 4000 Odin files and only a part was searched.
- **Undo of a refactor.** Ctrl+Z takes back a refactor that creates, edits and renames the same file.
- **Terminal.** Closing a tab that is not the active one keeps the active tab. On macOS a terminal starts with the size of its panel, and on Linux and macOS two terminals can open at the same time.
- **Right Alt on Linux.** With `right_alt = "auto"`, Right Alt is a shortcut modifier on a layout that types no characters with it, such as US.
- **Plugin grammars.** `thor.lexer` takes more options for patterns, strings, interpolations, comments and states; `plugins/README.md` lists them. `print` and `thor.print` take any number of values.
- **Plugin file access.** `thor.syntax.parse_active` refuses a file outside the workspace.
