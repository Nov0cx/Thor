# 2026.12.1

- **Windows console.** `thor.com` comes with `thor.exe`: `thor fmt`, `thor --version` and `thor --wait` show their output and give their exit code in `cmd` and PowerShell, and `thor <folder>` returns at once.
- **Odin analyzer.** `asm` templates parse in more forms, and a call to one has its result types in hover, completion and type checks.
- **Formatting.** Ctrl+S on a second file while a format on save runs waits for it. Format Selection no longer formats the line after the selection.
- **Highlighting.** HTML `<script>` and `<style>` bodies, YAML block scalars, TOML arrays, escaped quotes and `#` inside values colour correctly.
- **Editing.** Escape after adding cursors keeps the cursor they were added to, and Delete line on the last line removes it whole.
- **Git.** Diff marks show with `diff.noprefix`, `diff.mnemonicPrefix` and `diff.external`, and the files in an untracked folder show as untracked.
- **Stability.** A file that gets shorter while it loads no longer crashes the editor on Linux and macOS, and a 3D model over 64 MiB no longer blocks it.
