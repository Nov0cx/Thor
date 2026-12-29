package shell

import "core:os"
import "core:strings"
import "core:testing"

// Run from the repository root: odin test shell

@(private = "file")
put_program :: proc(t: ^testing.T, path: string) {
    testing.expect_value(t, os.write_entire_file(path, transmute([]byte)string("#!/bin/sh\n")), nil)
    when ODIN_OS != .Windows {
        testing.expect_value(t, os.chmod(path, {.Read_User, .Write_User, .Execute_User}), nil)
    }
}

// The first directory that holds a program wins; an empty entry, a missing
// directory, a directory of that name and a file that cannot start are passed over.
@(test)
test_which_in_takes_the_first_program :: proc(t: ^testing.T) {
    ROOT :: "bin/test/shell_which"
    EXT  :: ".exe" when ODIN_OS == .Windows else ""
    _ = os.remove_all(ROOT)
    defer os.remove_all(ROOT)
    for dir in ([]string{"/plain", "/folder/tool" + EXT, "/one", "/two"}) {
        testing.expect_value(t, os.make_directory_all(strings.concatenate({ROOT, dir}, context.temp_allocator)), nil)
    }
    testing.expect_value(t, os.write_entire_file(ROOT + "/plain/tool", transmute([]byte)string("text\n")), nil)
    put_program(t, ROOT + "/one/tool" + EXT)
    put_program(t, ROOT + "/two/tool" + EXT)

    list     := strings.join(
        {"", ROOT + "/missing", ROOT + "/plain", ROOT + "/folder", " " + ROOT + "/one ", ROOT + "/two"},
        PATH_SEPARATOR,
        context.temp_allocator,
    )
    path, ok := which_in(list, "tool")
    defer delete(path)
    testing.expect(t, ok, "the program was not found")
    testing.expect_value(t, path, ROOT + "/one/tool" + EXT)

    _, absent := which_in(list, "thor-no-such-program")
    testing.expect(t, !absent)
    _, empty := which_in("", "tool")
    testing.expect(t, !empty)

    when ODIN_OS == .Windows {
        // A name with a suffix is taken as spelled, and .exe goes before .cmd.
        put_program(t, ROOT + "/one/tool.cmd")
        script, script_ok := which_in(list, "tool.CMD")
        defer delete(script)
        testing.expect(t, script_ok && strings.equal_fold(script, ROOT + "/one/tool.cmd"), script)
        bare, bare_ok := which_in(list, "tool")
        defer delete(bare)
        testing.expect(t, bare_ok)
        testing.expect_value(t, bare, ROOT + "/one/tool.exe")
    }
}

// Every machine has a shell, and each detected one is a file under its own id.
@(test)
test_profiles_detect_finds_shells :: proc(t: ^testing.T) {
    profiles := profiles_detect()
    defer profiles_destroy(profiles)
    testing.expect(t, len(profiles) > 0, "no shell was detected")
    for profile, i in profiles {
        testing.expect(t, profile.id != "" && profile.name != "", "a profile has no id or no name")
        testing.expectf(t, os.is_file(profile.exe), "%s: %q is no file", profile.id, profile.exe)
        for other in profiles[:i] {
            testing.expectf(t, other.id != profile.id, "%s is listed twice", profile.id)
        }
    }
    id        := ODIN_OS == .Windows ? "cmd" : "sh"
    found, ok := profile_find(profiles, id)
    testing.expectf(t, ok && found.id == id, "%s was not detected", id)
    _, absent := profile_find(profiles, "thor-no-such-shell")
    testing.expect(t, !absent)
}
