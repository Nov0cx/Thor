#+build linux
package platform

// Linux half of the Right Alt question: what X11 maps the key to, on GLFW's own connection.

import "vendor:x11/xlib"

// The X keycode of Right Alt: evdev KEY_RIGHTALT plus the offset of 8.
@(private = "file")
RIGHT_ALT_KEYCODE :: 108

// The keysyms of a Right Alt that is a plain modifier.
@(private = "file")
ALT_KEYSYMS :: [?]u32{0xFFE7, 0xFFE8, 0xFFE9, 0xFFEA} // Meta_L, Meta_R, Alt_L, Alt_R

// Whether Right Alt types characters in the active layout. True when the state cannot be read.
right_alt_types :: proc() -> bool {
    handle := numlock_glfw_context()
    if handle == nil {
        return true
    }
    display := numlock_glfw_display()
    if display == nil {
        return true
    }
    window := numlock_glfw_window(handle)
    if window == 0 {
        return true
    }
    root, child: xlib.Window
    root_x, root_y, win_x, win_y: i32
    mask: xlib.InputMask
    if !xlib.QueryPointer(display, window, &root, &child, &root_x, &root_y, &win_x, &win_y, &mask) {
        return true
    }
    // XKB puts the active layout in bits 13 and 14 of the state. The core map holds the first two
    // layouts, two levels each; a layout past them, or an empty entry, reads as the first one.
    group  := (transmute(u32)mask >> 13) & 3
    keysym := u32(xlib.KeycodeToKeysym(display, RIGHT_ALT_KEYCODE, group == 1 ? 2 : 0))
    if keysym == 0 {
        keysym = u32(xlib.KeycodeToKeysym(display, RIGHT_ALT_KEYCODE, 0))
    }
    for alt in ALT_KEYSYMS {
        if keysym == alt {
            return false
        }
    }
    return true
}
