package platform

import "base:runtime"
import "core:log"
import "core:strings"
import rl "vendor:raylib"

// The clipboard text, cloned with `allocator`. "" when it holds no text.
clipboard_get :: proc(allocator := context.temp_allocator) -> string {
    text := rl.GetClipboardText()
    if text == nil {
        return ""
    }
    return strings.clone(string(text), allocator)
}

// Puts `text` on the clipboard without its NUL bytes.
clipboard_set :: proc(text: string) {
    ctext, err := clipboard_cstring(text)
    if err != nil {
        log.errorf("No memory to copy %d bytes to the clipboard", len(text))
        return
    }
    rl.SetClipboardText(ctext)
}

// `text` as a temporary C string. A NUL byte would end the string early, so each is dropped.
@(private)
clipboard_cstring :: proc(text: string) -> (ctext: cstring, err: runtime.Allocator_Error) {
    if strings.index_byte(text, 0) < 0 {
        return strings.clone_to_cstring(text, context.temp_allocator)
    }
    out := make([]u8, len(text) + 1, context.temp_allocator) or_return
    n   := 0
    for i in 0 ..< len(text) {
        if text[i] != 0 {
            out[n] = text[i]
            n += 1
        }
    }
    return cstring(raw_data(out)), nil
}
