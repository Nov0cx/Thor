# 2026.12.3

- **Seam.** Thor now highlights and folds [Seam](https://github.com/Nov0cx/Seam) (`.sm`, `.smi`) and shows its file icons in the explorer, the tabs and quick open. Seam type names are colored where they are used.
- **Better highlighting.** C, C++, C#, Go, Java, Pascal, Rust, Python, Ruby, JavaScript, TypeScript, PHP, shell, Kotlin, Nix, Nim and Haskell color more kinds of token correctly. Grammar highlighting is also faster on large files.
- **More theme colors.** The theme has a Syntax color for `types`, `constants`, `escapes`, `preprocessor`, `namespaces`, `properties` and `punctuation`. A theme that does not set them keeps its old colors.
- **Block folds.** Lua, Ruby, shell and Pascal fold by their block keywords (`function … end`, `if … fi`) instead of by indentation.
- **Plugin grammars.** `colors` takes a kind with a detail (`type.builtin`), and `thor.lexer` marks block keywords for folds with `statement`, `open` and `close`.
