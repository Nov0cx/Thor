#+build linux
package platform

// Linux half of the NumLock state: the Mod2 bit of the X11 pointer state, on GLFW's own connection.

import "vendor:x11/xlib"

@(default_calling_convention = "c")
foreign _ {
    @(link_name = "glfwGetCurrentContext")
    numlock_glfw_context :: proc() -> rawptr ---
    @(link_name = "glfwGetX11Display")
    numlock_glfw_display :: proc() -> ^xlib.Display ---
    @(link_name = "glfwGetX11Window")
    numlock_glfw_window :: proc(window: rawptr) -> xlib.Window ---
}

// True when NumLock is on, or when the state cannot be read.
num_lock_on :: proc() -> bool {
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
    mask: xlib.KeyMask
    if !xlib.QueryPointer(display, window, &root, &child, &root_x, &root_y, &win_x, &win_y, &mask) {
        return true
    }
    // The binding types the mask as one bit number, but X returns the bits.
    return u32(mask) & (1 << u32(xlib.KeyMask.Mod2Mask)) != 0
}
