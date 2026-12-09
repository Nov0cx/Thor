# 2026.12.2

- **Native highlighting.** Every bundled language highlights and folds with Thor's own grammar engine, and Odin with Thor's own Odin parser, which is faster on large files.
- **Fewer colors in places.** A language with no language server colors less detail than before, and code inside a string no longer gets the colors of its own language. Python, Starlark, Ruby, Lua and Nim fold by indentation.
- **Tree-sitter is removed.** Plugins that use `thor.ts`, the `highlights` or `injections` queries or `grammar = "<name>"` in `register_language` must move to `thor.lexer { … }` and `thor.syntax`; the console names each one.
- **Plugin grammars.** `thor.lexer { … }` compiles a native grammar for `register_language`, `engine = "odin"` selects the Odin parser, and each scope has a default color.
- **`thor.syntax`.** Plugins get the token tree of a native grammar with `parse`, `parse` with a callback on a worker thread, and `parse_active` (permission `read`).
- **Open recent.** File > Open recent lists the recent folders and has a "Clear recently opened" row.
- **Seam.** Highlighting and folds for `.sm` and `.smi` files.
