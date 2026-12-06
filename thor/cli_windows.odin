#+build windows
package thor

import "core:fmt"
import "core:os"
import "core:path/filepath"
import win32 "core:sys/windows"

import "../shell"

// The AttachConsole process id that names the parent process.
@(private = "file")
ATTACH_PARENT_PROCESS :: ~win32.DWORD(0)

// The editor binary the console twin hands a launch on to.
@(private = "file")
GUI_EXE :: "thor.exe"

// Attaches the console of the invoking shell and rebinds os.stdout to it: a
// release binary links the windows subsystem, so it starts with no console and
// a null stdout handle. A redirection passes a handle without a console, so a
// handle that is already there is kept. Quiet when there is no parent console —
// Explorer started the process and nobody reads the output.
cli_attach_console :: proc() {
    if win32.GetStdHandle(win32.STD_OUTPUT_HANDLE) == nil {
        if !win32.AttachConsole(ATTACH_PARENT_PROCESS) {
            return
        }
    }
    handle := win32.GetStdHandle(win32.STD_OUTPUT_HANDLE)
    if handle == nil || handle == win32.INVALID_HANDLE_VALUE {
        return
    }
    os.stdout = os.new_file(uintptr(handle), "<stdout>")
    // The same attach gives stderr and stdin their handles; a redirection keeps its own.
    if errh := win32.GetStdHandle(win32.STD_ERROR_HANDLE); errh != nil && errh != win32.INVALID_HANDLE_VALUE {
        os.stderr = os.new_file(uintptr(errh), "<stderr>")
    }
    if inh := win32.GetStdHandle(win32.STD_INPUT_HANDLE); inh != nil && inh != win32.INVALID_HANDLE_VALUE {
        os.stdin = os.new_file(uintptr(inh), "<stdin>")
    }
}

// Starts thor.exe beside this binary with the same arguments. With --wait it
// waits and returns the exit code of thor.exe, else it returns 0 at once.
cli_forward :: proc(args: []string) -> int {
    self, self_err := os.get_executable_path(context.temp_allocator)
    if self_err != nil {
        fmt.eprintfln("thor: cannot find the running binary: %v", self_err)
        return 1
    }
    gui, join_err := filepath.join({os.dir(self), GUI_EXE}, context.temp_allocator)
    if join_err != nil || !os.is_file(gui) {
        fmt.eprintfln("thor: %s is missing beside %s", GUI_EXE, self)
        return 1
    }

    // CreateProcessW writes into the command line buffer, so it must be writable.
    cmdline := win32.utf8_to_wstring(shell.command_line_join(gui, args[1:] if len(args) > 1 else nil), context.temp_allocator)
    si      := win32.STARTUPINFOW{cb = size_of(win32.STARTUPINFOW)}
    pi: win32.PROCESS_INFORMATION
    if !win32.CreateProcessW(nil, cmdline, nil, nil, false, win32.CREATE_NEW_PROCESS_GROUP, nil, nil, &si, &pi) {
        fmt.eprintfln("thor: cannot start %s (error %d)", gui, win32.GetLastError())
        return 1
    }
    defer win32.CloseHandle(pi.hProcess)
    win32.CloseHandle(pi.hThread)

    if !thor_cli_wait(args) {
        return 0
    }
    if win32.WaitForSingleObject(pi.hProcess, win32.INFINITE) != win32.WAIT_OBJECT_0 {
        fmt.eprintfln("thor: cannot wait for %s (error %d)", gui, win32.GetLastError())
        return 1
    }
    code: win32.DWORD
    if !win32.GetExitCodeProcess(pi.hProcess, &code) {
        fmt.eprintfln("thor: cannot read the exit code of %s (error %d)", gui, win32.GetLastError())
        return 1
    }
    return int(code)
}
