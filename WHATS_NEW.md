# 2026.12.0

- **Keypad.** With NumLock off, the keypad gives Home, End, the arrow keys, Page Up, Page Down, Insert and Delete.
- **Completion fallback.** When the language backend does not take a completion request, the words of the buffer show instead of no list.
- **Safer saves.** A save whose file another program holds open fails and keeps the old file whole.
- **Safer edit sets.** An edit set that deletes or overwrites an open file with unsaved changes is refused, and so are its undo and redo.
- **Terminal.** Shrinking the panel while a full-screen program runs keeps the prompt row and moves the rows above it into the history.
- **Linux windows.** Dragging the window by its title bar or resizing it by an edge no longer jitters.
- **Language servers.** A server installed by npm starts on Windows, and a server turned off in Settings stops collecting messages and refuses the edits it sends.
- **Odin refactors.** Extract, inline, move declaration and change signature give code that compiles in many more cases.
