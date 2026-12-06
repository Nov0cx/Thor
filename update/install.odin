package update

// Staging an update, and cleaning up after one.
//
// install_apply only ever adds: it downloads, verifies and unpacks into
// STAGE_DIR and stops there. Nothing beside the running binary is touched until
// the caller performs the swap, so a failure at any step leaves the install as
// it was and the next start removes the staging folder.

import "core:log"
import "core:os"
import "core:path/filepath"
// Used on some platforms only.
@(require)
import "core:strings"
import "core:sync"

@(require)
import "../shell"

// The binary, its console twin on Windows and the library it loads. Locked exactly alike, so the swap moves
// them as one group and a failure there is the only one that needs a rollback.
@(rodata)
LOCKED_NAMES := [?]string{"thor" + EXE_SUFFIX, "thor.com", "lua54.dll"} when ODIN_OS == .Windows else [?]string{"thor" + EXE_SUFFIX}

// The directories the swap replaces, each renamed aside before its new copy
// lands. settings/ is in the list because it holds shipped defaults only — what
// the user writes lives in user/, which no update touches. libs/ holds the
// dylibs the process maps, so only macOS carries it.
@(rodata)
SWAPPED_DIRS := [?]string{"libs", "assets", "plugins", "docs", "settings"} when ODIN_OS == .Darwin else [?]string{"assets", "plugins", "docs", "settings"}

// Every name a swap replaces, in the swap's own order. One list, so a name the
// swap gains cannot escape the restore.
swapped_names :: proc(allocator := context.temp_allocator) -> []string {
    names := make([dynamic]string, 0, len(LOCKED_NAMES) + len(SWAPPED_DIRS), allocator)
    for name in LOCKED_NAMES {
        append(&names, name)
    }
    for dir in SWAPPED_DIRS {
        append(&names, dir)
    }
    return names[:]
}

// The file the writability probe creates and removes.
@(private = "file")
PROBE_FILE :: ".update-probe"

// Whether this build may replace itself. A debug build and a build run out of
// the repository's bin/ are refused: they are not what a release archive holds,
// and overwriting one would throw away a working tree.
installable :: proc() -> (ok: bool, why: Status) {
    when ODIN_DEBUG {
        return false, .Not_Installable
    }
    if in_dev_tree() {
        return false, .Not_Installable
    }
    if !install_dir_writable() {
        return false, .Not_Installable
    }
    return true, .Ok
}

// Whether the working directory — the executable's own, since Thor moves there
// at start — takes a new file. This is the /opt and Program Files case.
install_dir_writable :: proc() -> bool {
    handle, err := os.open(PROBE_FILE, {.Write, .Create, .Trunc})
    if err != nil {
        return false
    }
    if close_err := os.close(handle); close_err != nil {
        log.warnf("Could not close %q: %v", PROBE_FILE, close_err)
    }
    if remove_err := os.remove(PROBE_FILE); remove_err != nil {
        log.warnf("Could not remove %q: %v", PROBE_FILE, remove_err)
    }
    return true
}

// Whether the executable sits in the repository's own bin/debug or bin/release.
// A staged build there has assets/ beside it like a release does, so the
// build.odin above it is what tells the two apart.
@(private = "file")
in_dev_tree :: proc() -> bool {
    exe, err := os.get_executable_path(context.temp_allocator)
    if err != nil {
        return false
    }
    dir  := os.dir(exe)
    name := filepath.base(dir)
    if name != "debug" && name != "release" && name != "test" {
        return false
    }
    parent := os.dir(dir)
    if filepath.base(parent) != "bin" {
        return false
    }
    driver, join_err := filepath.join({os.dir(parent), "build.odin"}, context.temp_allocator)
    if join_err != nil {
        return false
    }
    return os.exists(driver)
}

// The step `install_apply` is in. The worker stores it, the main thread reads it for the title bar.
Install_Phase :: enum u32 {
    Idle,
    Downloading,
    Verifying,
    Extracting,
}

// Bytes of the archive downloaded so far, read from the partial file in the staging folder.
// Zero before the first byte and when the file is not there.
staged_bytes :: proc(asset: string) -> i64 {
    path, ok := stage_path(asset, context.temp_allocator)
    if !ok {
        return 0
    }
    info, err := os.stat(path, context.temp_allocator)
    if err != nil {
        return 0
    }
    return info.size
}

@(private = "file")
phase_set :: proc(phase: ^Install_Phase, value: Install_Phase) {
    if phase != nil {
        sync.atomic_store(phase, value)
    }
}

// Downloads, verifies and unpacks a release into STAGE_DIR. On success `root`
// is the unpacked folder the swap copies from. Runs on a worker thread and
// reads `cancel` between download slices.
install_apply :: proc(plan: Install_Plan, agent: string, cancel: ^bool, phase: ^Install_Phase = nil, allocator := context.allocator) -> (result: Install_Result) {
    if ok, why := installable(); !ok {
        result.status = why
        return result
    }

    tools, has_tools := tools_detect(target_archive(plan.target), cancel)
    if cancelled(cancel) {
        result.status = .Cancelled
        return result
    }
    if !has_tools {
        result.status = .No_Tools
        return result
    }

    // A leftover from an interrupted run, so its absence is the wanted state
    // and only a failure to reach it counts.
    if err := os.remove_all(STAGE_DIR); err != nil && os.exists(STAGE_DIR) {
        log.warnf("Could not clear %q: %v", STAGE_DIR, err)
        result.status = .Install_Failed
        return result
    }
    if err := os.make_directory_all(STAGE_DIR); err != nil {
        log.warnf("Could not make %q: %v", STAGE_DIR, err)
        result.status = .Install_Failed
        return result
    }
    // Every failure below leaves nothing behind: the staging folder is the only
    // thing written, and it goes with the error.
    staged := false
    defer if !staged {
        if err := os.remove_all(STAGE_DIR); err != nil {
            log.warnf("Could not clear %q: %v", STAGE_DIR, err)
        }
    }

    archive_path, archive_ok := stage_path(plan.asset, context.temp_allocator)
    if !archive_ok {
        result.status = .Install_Failed
        return result
    }
    phase_set(phase, .Downloading)
    if !fetch_file(tools, plan.url, archive_path, agent, cancel) {
        result.status = cancelled(cancel) ? .Cancelled : .Download_Failed
        return result
    }
    if info, stat_err := os.stat(archive_path, context.temp_allocator); stat_err != nil || info.size != plan.size {
        result.status = .Bad_Size
        return result
    }

    sums_path, sums_ok := stage_path(SUMS_ASSET, context.temp_allocator)
    if !sums_ok {
        result.status = .Install_Failed
        return result
    }
    if !fetch_file(tools, plan.sums_url, sums_path, agent, cancel) {
        result.status = cancelled(cancel) ? .Cancelled : .No_Asset
        return result
    }
    sums_data, sums_err := os.read_entire_file(sums_path, context.temp_allocator)
    if sums_err != nil {
        result.status = .No_Asset
        return result
    }
    expected, listed := checksums_find(string(sums_data), plan.asset)
    if !listed {
        result.status = .No_Asset
        return result
    }
    phase_set(phase, .Verifying)
    digest, hashed := sha256_file(archive_path)
    if !hashed {
        result.status = .Unreadable_Download
        return result
    }
    if !digest_matches(digest, expected) {
        result.status = .Bad_Checksum
        return result
    }

    unpacked, unpacked_ok := stage_path("x", context.temp_allocator)
    if !unpacked_ok {
        result.status = .Install_Failed
        return result
    }
    if err := os.make_directory_all(unpacked); err != nil {
        log.warnf("Could not make %q: %v", unpacked, err)
        result.status = .Install_Failed
        return result
    }
    phase_set(phase, .Extracting)
    if !extract_archive(tools, archive_path, unpacked, cancel) {
        result.status = cancelled(cancel) ? .Cancelled : .Extract_Failed
        return result
    }

    root, rooted := archive_root(unpacked, plan.target, allocator)
    if !rooted {
        result.status = .Bad_Archive
        return result
    }

    when ODIN_OS == .Darwin {
        // curl does not set the quarantine attribute, but a future transport
        // could, and the release notes tell the user to clear it by hand.
        command           := strings.concatenate({"xattr -dr com.apple.quarantine \"", root, "\""}, context.temp_allocator)
        output, code, ran := shell.run_status(command, "", XATTR_TIMEOUT)
        if !ran || code != 0 {
            log.warnf("Could not clear the quarantine mark on %q (exit %d): %s", root, code, strings.trim_space(output))
        }
        delete(output)
    }
    when ODIN_OS == .Windows {
        // curl marks nothing, but the PowerShell transport can, and the mark
        // would stop the binary this update relaunches. A failure here costs
        // only the warning, so it is not one the install reports.
        command           := unblock_command(root, context.temp_allocator)
        output, code, ran := shell.run_status(command, "", UNBLOCK_TIMEOUT)
        if !ran || code != 0 {
            log.warnf("Could not clear the download mark on %q (exit %d): %s", root, code, strings.trim_space(output))
        }
        delete(output)
    }
    when ODIN_OS != .Windows {
        exe, join_err := filepath.join({root, target_exe_name(plan.target)}, context.temp_allocator)
        if join_err != nil {
            result.status = .Install_Failed
            return result
        }
        if err := os.change_mode(exe, os.perm_number(0o755)); err != nil {
            log.warnf("Could not make %q executable: %v", exe, err)
        }
    }

    staged = true
    result.status = .Ok
    result.root = root
    return result
}

// Frees what an install owns.
install_result_destroy :: proc(result: ^Install_Result, allocator := context.allocator) {
    delete(result.root, allocator)
    delete(result.detail, allocator)
    result^ = {}
}

// The single folder an archive unpacks to. Requiring exactly one entry is also
// what refuses an archive that spills its files over the staging directory.
@(private = "file")
archive_root :: proc(dir: string, target: Target, allocator := context.allocator) -> (root: string, ok: bool) {
    entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
    if err != nil || len(entries) != 1 || entries[0].type != .Directory {
        return "", false
    }
    found, join_err := filepath.join({dir, entries[0].name}, allocator)
    if join_err != nil {
        return "", false
    }
    exe, exe_err := filepath.join({found, target_exe_name(target)}, context.temp_allocator)
    if exe_err != nil || !os.exists(exe) {
        delete(found, allocator)
        return "", false
    }
    return found, true
}

// A path inside the staging folder.
@(private = "file")
stage_path :: proc(name: string, allocator := context.allocator) -> (path: string, ok: bool) {
    joined, err := filepath.join({STAGE_DIR, name}, allocator)
    if err != nil {
        log.errorf("Could not build a path under %q: %v", STAGE_DIR, err)
        return "", false
    }
    return joined, true
}

@(private)
cancelled :: proc(cancel: ^bool) -> bool {
    return cancel != nil && sync.atomic_load(cancel)
}

// Settles what a swap left behind under `install`. For each name: a staged copy
// that never reached its live name goes, and the backup goes when the new copy
// is in place and comes back when it is not.
restore_names :: proc(install: string, names: []string) {
    drop_fresh(install, names)
    for live in names {
        live_path, old, ok := swap_paths(install, live, context.temp_allocator)
        if !ok {
            continue
        }
        if !os.exists(old) {
            continue
        }
        if os.exists(live_path) {
            if err := remove_path(old); err != nil {
                log.warnf("Could not remove %q: %v", old, err)
            }
            continue
        }
        log.warnf("An interrupted update left %q behind, putting it back", old)
        if err := os.rename(old, live_path); err != nil {
            log.errorf("Could not restore %q: %v", live_path, err)
        }
    }
}

// restore_names over every name a swap replaces.
install_restore :: proc(install: string) {
    restore_names(install, swapped_names())
}

// Settles whatever a previous run left behind in the working directory, and
// must run before anything reads assets/, plugins/ or settings/. The one case
// it cannot answer is a death between the binary's rename and its copy, where
// there is no binary left to run this.
install_cleanup_leftovers :: proc() {
    install_restore(".")
    for dir in ([?]string{STAGE_DIR, EXT_STAGE_DIR}) {
        if err := os.remove_all(dir); err != nil && os.exists(dir) {
            log.warnf("Could not clear %q: %v", dir, err)
        }
    }
}

// The extension the running platform's binary carries.
EXE_SUFFIX :: ".exe" when ODIN_OS == .Windows else ""
