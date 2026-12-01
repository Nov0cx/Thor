package atomicfile

// Run from the repository root: odin test atomicfile

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// A relative directory of its own for one test.
@(private = "file")
scratch :: proc(t: ^testing.T, name: string) -> (dir: string, ok: bool) {
    dir = fmt.tprintf("atomicfile_%s_%d", name, time.now()._nsec)
    if err := os.make_directory_all(dir); err != nil {
        testing.expectf(t, false, "could not make %q: %v", dir, err)
        return "", false
    }
    return dir, true
}

@(private = "file")
at :: proc(dir, name: string) -> string {
    joined, _ := os.join_path({dir, name}, context.temp_allocator)
    return joined
}

@(private = "file")
holds :: proc(path, want: string) -> bool {
    data, err := os.read_entire_file(path, context.temp_allocator)
    return err == nil && string(data) == want
}

// Fails when `dir` holds a temp file.
@(private = "file")
no_temp_left :: proc(t: ^testing.T, dir: string) {
    entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
    testing.expectf(t, err == nil, "could not list %q: %v", dir, err)
    for entry in entries {
        testing.expectf(t, !strings.has_suffix(entry.name, ".tmp"), "a temp file was left: %q", entry.name)
    }
}

@(test)
test_temp_name :: proc(t: ^testing.T) {
    dir, ok := scratch(t, "temp_name")
    if !ok {
        return
    }
    defer os.remove_all(dir)

    f, err := os.create_temp_file(dir, ".main.odin.*" + TEMP_SUFFIX)
    if !testing.expectf(t, err == nil, "could not make a temp file: %v", err) {
        return
    }
    _, made := os.split_path(os.name(f))
    made = strings.clone(made, context.temp_allocator)
    if cerr := os.close(f); cerr != nil {
        testing.expectf(t, false, "could not close %q: %v", made, cerr)
    }
    testing.expectf(t, is_temp_name(made), "%q is the name write makes", made)

    testing.expect(t, is_temp_name(".a.0.tmp"))
    for name in ([]string{".env.tmp", "a.1.tmp", ".x.12a.tmp", "foo.odin", "..1.tmp", ".x..tmp", ".tmp", ".1.tmp"}) {
        testing.expectf(t, !is_temp_name(name), "%q is not a temp name", name)
    }
}

@(test)
test_write_replaces_and_creates :: proc(t: ^testing.T) {
    dir, ok := scratch(t, "replace")
    if !ok {
        return
    }
    defer os.remove_all(dir)

    path := at(dir, "file.txt")
    testing.expect_value(t, write(path, transmute([]byte)string("first")), nil)
    testing.expect(t, holds(path, "first"), "a missing file must be created")
    testing.expect_value(t, write(path, transmute([]byte)string("second\x00tail")), nil)
    testing.expect(t, holds(path, "second\x00tail"), "the file must hold the new data")
    testing.expect_value(t, write(path, nil), nil)
    testing.expect(t, holds(path, ""), "an empty write must empty the file")
    testing.expect_value(t, write(path, transmute([]byte)string("fast"), durable = false), nil)
    testing.expect(t, holds(path, "fast"), "a write with no flush must replace the file too")
    no_temp_left(t, dir)
}

@(test)
test_write_follows_a_symlink :: proc(t: ^testing.T) {
    // A symlink needs a privilege Windows may not grant; the test then stops.
    dir, ok := scratch(t, "symlink")
    if !ok {
        return
    }
    defer os.remove_all(dir)

    real := at(dir, "real.txt")
    link := at(dir, "link.txt")
    testing.expect_value(t, write(real, transmute([]byte)string("old")), nil)
    if err := os.symlink("real.txt", link); err != nil {
        return
    }
    testing.expect_value(t, write(link, transmute([]byte)string("new")), nil)
    testing.expect(t, holds(real, "new"), "the link target must get the data")
    info, err := os.lstat(link, context.temp_allocator)
    testing.expect(t, err == nil && info.type == .Symlink, "the link must stay a link")
}

@(test)
test_write_keeps_the_mode :: proc(t: ^testing.T) {
    when ODIN_OS != .Windows {
        dir, ok := scratch(t, "mode")
        if !ok {
            return
        }
        defer os.remove_all(dir)

        path := at(dir, "run.sh")
        testing.expect_value(t, write(path, transmute([]byte)string("#!/bin/sh\n")), nil)
        mode := os.perm_number(0o751)
        testing.expect_value(t, os.change_mode(path, mode), nil)
        testing.expect_value(t, write(path, transmute([]byte)string("#!/bin/sh\necho\n")), nil)
        info, err := os.stat(path, context.temp_allocator)
        testing.expect_value(t, err, nil)
        testing.expect_value(t, info.mode, mode)
    }
}

// A rename the target refuses leaves the old file whole: no write in place.
@(test)
test_refused_rename_keeps_the_old_file :: proc(t: ^testing.T) {
    when ODIN_OS != .Windows {
        // POSIX renames over an open file.
        return
    } else {
        dir, ok := scratch(t, "refused")
        if !ok {
            return
        }
        defer os.remove_all(dir)
        target := at(dir, "held.txt")
        if err := os.write_entire_file(target, "old"); !testing.expectf(t, err == nil, "could not write %q: %v", target, err) {
            return
        }
        // os.open shares read and write but not delete, so the rename is refused.
        f, err := os.open(target)
        if !testing.expectf(t, err == nil, "could not open %q: %v", target, err) {
            return
        }
        werr := write(target, transmute([]byte)string("new"), durable = false)
        if cerr := os.close(f); cerr != nil {
            testing.expectf(t, false, "could not close %q: %v", target, cerr)
        }
        testing.expect(t, werr != nil, "a refused rename reports the error")
        testing.expect(t, holds(target, "old"), "the old file stays whole")
        no_temp_left(t, dir)
    }
}
