# 2026.11.9

- **Nested snippets.** A snippet accepted inside a snippet placeholder nests: tab walks its stops, then the rest of the outer snippet.
- **Completion.** The list narrows while you type instead of asking the language server again, and tab before a new list lands still inserts the right word.
- **Completion and the mouse.** A pointer that rests over the completion list no longer takes the selection from the arrow keys.
- **Explorer.** The explorer and quick open no longer show the temporary file a save or an autosave writes.
- **Language servers.** Deprecated and read-only tokens carry their modifiers, `didSave` sends the text when the server asks, and UNC paths (`\\host\share`) work.
