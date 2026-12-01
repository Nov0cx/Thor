#+build windows
package platform

// Windows half of the NumLock state. user32 cannot be linked beside raylib, so GetKeyState comes from user32.dll at run time.

import win32 "core:sys/windows"

@(private = "file")
Get_Key_State :: #type proc "system"(key: i32) -> i16

@(private = "file")
VK_NUMLOCK :: 0x90

@(private = "file")
numlock: struct {
    resolved:      bool,
    get_key_state: Get_Key_State,
}

// True when NumLock is on, or when the state cannot be read.
num_lock_on :: proc() -> bool {
    if !numlock.resolved {
        numlock.resolved = true
        if lib := win32.LoadLibraryW(win32.L("user32.dll")); lib != nil {
            numlock.get_key_state = cast(Get_Key_State)win32.GetProcAddress(lib, "GetKeyState")
        }
    }
    if numlock.get_key_state == nil {
        return true
    }
    return numlock.get_key_state(VK_NUMLOCK) & 1 != 0
}
