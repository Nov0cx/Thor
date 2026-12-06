package thor

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../atomicfile"
import "../editview"
import "../lang"
import "../lockfree"
import "../platform"
import "../prof"
import "../render"
import "../setting"
import "../textedit"
import ui "../vendor/loom/loom"
// Line terminator a file uses on disk. The buffer holds LF, so a CRLF file is
// collapsed on load and expanded again on save; the editing core and every byte
// offset downstream never see a CR. A file that mixes the two is Mixed: its
// buffer keeps each CR and a save writes the bytes back as they are, until the
// user picks one ending.
Line_Ending :: enum u8 {
    LF,
    CRLF,
    Mixed,
}

// One open document. The textedit state lives here, not in the editor widget,
// so undo history and cursors survive tab switches; the editor only borrows it.
Open_File :: struct {
    path:                    string, // owned
    name:                    string, // slice into path, do not free separately
    // Base name, plus a directory suffix on a collision. Owned; set by thor_update_tab_labels.
    tab_label:               string,
    state:                   textedit.State,
    // An explicit save of a LaTeX source is in flight, and a build follows it.
    latex_build_pending:     bool,
    loaded:                  bool,
    // Byte offset of the top row when a pane last showed this file; the view comes back to it.
    view_top:                int,
    // Caret and top line a session restore applies once the load lands.
    restore:                 File_View,
    restore_pending:         bool,
    load_failed:             bool,
    saving:                  bool,
    // A disk-change reload is in flight; no second reload or save starts.
    reloading:               bool,
    // The file changed again during that read, so another read follows it.
    reload_pending:          bool,
    // Changed on disk over unsaved edits, and the conflict prompt is not answered yet.
    disk_changed:            bool,
    // The tab closed while a job holds the record; freed when pending_jobs is zero.
    closed:                  bool,
    // The save worker writes nothing: the file is being deleted. Read atomically by save_worker.
    save_cancel:             bool,
    pending_jobs:            int,
    saved_revision:          u64,
    // textedit.content_id of the text on disk. An undo back to it moves
    // saved_revision to the current revision (thor_sync_saved).
    saved_content:           u64,
    last_seen_revision:      u64,
    // What the next save writes; detected on load. A file Thor creates gets the
    // zero value, LF.
    line_ending:             Line_Ending,
    // What the file is on disk; the buffer is UTF-8 with no byte order mark.
    encoding:                Encoding,
    bom:                     bool,
    // The last save was refused. Autosave waits for an edit past
    // `failed_revision` before it tries again, and a close asks first.
    save_failed:             bool,
    failed_revision:         u64,
    // Time and size on disk at the last look, for a file no watcher covers.
    disk_stamp:              Disk_Stamp,
    last_edit:               time.Tick,
    // Syntax highlight spans and the buffer revision they were computed from.
    // The spans cover `highlight_start ..< highlight_end` only — the pane's view
    // plus a margin, not the whole buffer — so a pane that scrolls out of that
    // window re-highlights. Highlighting a large file whole costs seconds.
    highlights:              [dynamic]editview.Highlight_Span,
    highlight_revision:      u64,
    highlighted:             bool,
    highlight_start:         int,
    highlight_end:           int,
    // Foldable line ranges. These follow the buffer, not the view, so they are
    // recomputed on a revision change only — never on a scroll.
    folds:                   [dynamic]editview.Fold_Range,
    folds_revision:          u64,
    folds_ready:             bool,
    // The backend's folds: the revision last asked, and whether it found none for it.
    lang_folds_asked:        u64,
    lang_folds_asked_valid:  bool,
    lang_folds_declined:     bool,
    // Indentation read off the buffer for the status bar. detect_indent walks the
    // whole file and the status bar asks every frame, so the result is cached
    // against the revision it was read from and refreshed no faster than
    // INDENT_SCAN_INTERVAL.
    indent:                  textedit.Indent_Info,
    indent_revision:         u64,
    indent_ready:            bool,
    indent_time:             f64,
    // What the analyzer proved each identifier to be, layered over the grammar's
    // spans by thor_update_highlights. `semantic_ready` marks a result having
    // landed at all, since revision 0 is a real revision. Kept across an edit —
    // dropping it would flash the file back to plain syntax colors on every
    // keystroke — but rebased onto the current text first, so a token never
    // paints part of an identifier.
    semantic:                [dynamic]lang.Semantic_Token,
    semantic_revision:       u64,
    semantic_ready:          bool,
    // The buffer text `semantic` was classified over. Owned; empty until a
    // result lands. thor_rebase_semantic diffs it against the live text to move
    // the tokens onto it.
    semantic_source:         string,
    // Inlay hints over [inlay_start, inlay_end) of `inlay_source` (owned, as are the labels).
    // `inlay_view` holds them rebased onto the live text, labels borrowed.
    inlays:                  [dynamic]editview.Inlay,
    inlay_source:            string,
    inlay_revision:          u64,
    inlay_start:             int,
    inlay_end:               int,
    inlay_ready:             bool,
    inlay_view:              [dynamic]editview.Inlay,
    inlay_view_revision:     u64,
    inlay_view_valid:        bool,
    lens:                    File_Lens,                    // reference counts after declaration names
    links:                   File_Links,                   // document links
    // The items of the plugin linters, at the revision they checked, and the diagnostics joined with
    // them; `plugin_view` is rebuilt when `diagnostics_epoch` or the items move.
    plugin_lints:            [dynamic]editview.Diagnostic, // owned messages
    plugin_lint_revision:    u64,
    plugin_lint_asked:       u64,
    plugin_lint_asked_valid: bool,
    plugin_view:             [dynamic]editview.Diagnostic, // messages borrowed
    plugin_view_valid:       bool,
    plugin_view_epoch:       u64,
    plugin_view_base:        rawptr,
    plugin_view_len:         int,
    diagnostics_epoch:       u64, // bumped by every change of the diagnostic lists
    // Document sync for a backend that mirrors the editor's buffers.
    // `lang_open` marks the mirror as started, `lang_revision` the buffer
    // revision it last received. See thor_lang_notify.
    lang_revision:           u64,
    lang_open:               bool,
    // Compiler diagnostics from the last `odin check` of this file's package,
    // and the buffer revision they were computed against. Shown only while the
    // buffer still matches that revision (an edit clears them until re-checked).
    diagnostics:             [dynamic]editview.Diagnostic,
    diagnostics_revision:    u64,
    // Live syntax errors and the revision they were parsed at. Shown when the
    // compiler diagnostics are stale.
    syntax_diagnostics:      [dynamic]editview.Diagnostic, // owned
    syntax_revision:         u64,
    syntax_ready:            bool,
    // The compiler diagnostics and the lint items of the live check, shown when both are
    // current. Messages are borrowed from the two lists above.
    merged_diagnostics:      [dynamic]editview.Diagnostic,
    // Line-level git diff vs HEAD, refreshed alongside git status. Index i
    // (0-based) holds line i's status; drives the editor's gutter diff bar.
    diff_lines:              [dynamic]editview.Diff_Line_Kind,
    // Image files bypass the text pipeline: the pixels load into a GPU texture
    // and show in the image view instead of the editor. `loaded` stays false.
    is_image:                bool,
    texture:                 platform.Texture,
    texture_loaded:          bool,
    // 3D model files take the same bypass as images: the meshes upload to the
    // GPU and show in the model view instead of the editor. `loaded` stays false.
    is_model:                bool,
    model:                   platform.Model,
    model_bounds:            platform.Bounds,
    model_loaded:            bool,
    // Any other file with a NUL in its head: the raw bytes show in the hex view. `loaded` stays false.
    is_binary:               bool,
    binary_bytes:            []u8, // owned
    binary_allocator:        mem.Allocator,
}

// Loaded via a memory mapping on a worker thread, which copies the view out and
// unmaps at once; the main thread reads the copy into the piece table and frees
// it. A live mapping stops the process that owns the file from truncating it, so
// it must not outlive the read.
Load_Job :: struct {
    queue_next:       ^Load_Job, // link in Thor.finished_loads
    owner:            ^Thor,
    file:             ^Open_File,
    path:             string, // borrowed from file; valid while pending_jobs > 0
    worker:           ^thread.Thread,
    // Reload of an already-open buffer after an external disk change, rather than
    // the initial open: the reap diffs the bytes against the buffer.
    reload:           bool,
    // The user already answered the conflict prompt for this file, so the reap
    // replaces the buffer even with unsaved edits in it.
    force:            bool,
    ok:               bool,
    binary:           bool,
    // This job decodes an image rather than parsing text; skips the NUL probe
    // (an image is binary by definition) and the line-ending prep.
    image:            bool,
    // Decoded pixels. Empty after a failed decode; on success the reap uploads
    // them to GL and frees them after.
    decoded:          platform.Image,
    data:             [^]u8,
    size:             int,
    // The file's bytes, and the allocator they came from — the worker runs
    // under the default context, not the main thread's.
    buffer:           []u8,
    buffer_allocator: mem.Allocator,
    // Line-ending prep, done on the worker so the reap does not re-scan the
    // whole file. `text` points *into* `buffer` when text_allocated is false
    // (nothing needed collapsing) — every read of `text` must happen before
    // `buffer` is freed.
    ending:           Line_Ending,
    // What the bytes were decoded from, and whether a byte order mark led them.
    encoding:         Encoding,
    bom:              bool,
    text:             string,
    text_allocated:   bool,
    text_allocator:   mem.Allocator,
}

Save_Job :: struct {
    queue_next: ^Save_Job, // link in Thor.finished_saves
    owner:      ^Thor,
    file:       ^Open_File,
    path:       string, // borrowed from file; valid while pending_jobs > 0
    text:       string, // owned snapshot, freed on the main thread
    revision:   u64,
    content:    u64, // textedit.content_id of `text`
    worker:     ^thread.Thread,
    ok:         bool,
    // The write was dropped for a pending delete, so this is no failure to
    // report and the buffer keeps its unsaved state.
    cancelled:  bool,
    err:        os.Error,
}

// What a File_Op_Job does with each of its entries.
File_Op_Kind :: enum {
    Delete,
    Copy,
    // Copy first; delete the source only if the copy fully succeeded. Used for
    // a cross-device rename/move, where os.rename cannot do it in one step.
    Move,
}

// One path a file operation works on, and what came of it.
File_Op_Entry :: struct {
    src:         string, // owned
    dst:         string, // owned, empty for a delete
    err:         os.Error,
    // The delete reported success but the path is still there: Windows only
    // marks a file that still has open handles for deletion.
    left_behind: bool,
    // Move only: the copy step landed, so a non-nil err is a failed cleanup of
    // the source, not a failed move (the data is safe at dst either way).
    moved:       bool,
}

// Recursive delete and directory copy on a worker thread; both walk whole trees,
// which is too slow for the frame loop. The main thread checks every entry and
// closes the tabs of deleted files before the job starts, so the worker only
// touches the disk.
File_Op_Job :: struct {
    queue_next: ^File_Op_Job, // link in Thor.finished_file_ops
    owner:      ^Thor,
    allocator:  mem.Allocator,
    worker:     ^thread.Thread,
    kind:       File_Op_Kind,
    entries:    [dynamic]File_Op_Entry, // owned, with the strings in it
    dest_label: string,                 // owned, the folder a copy lands in, for the status message
}

// Status bar label for an ending.
thor_line_ending_label :: proc(ending: Line_Ending) -> string {
    switch ending {
    case .LF:
        return "LF"
    case .CRLF:
        return "CRLF"
    case .Mixed:
        return "Mixed"
    }
    return "LF"
}

// The ending a file uses: Mixed when it has both kinds. A file with no newline
// at all counts as LF.
thor_detect_line_ending :: proc(content: string) -> Line_Ending {
    lf, crlf := thor_count_line_endings(content)
    switch {
    case lf > 0 && crlf > 0:
        return .Mixed
    case crlf > 0:
        return .CRLF
    }
    return .LF
}

// Disk bytes as the buffer stores them: every CRLF collapsed to LF, so a mixed
// file leaves no stray CR. Hands back `content` itself with allocated = false
// when there is nothing to collapse, so a caller that frees the result must
// check `allocated` or it frees bytes it does not own.
thor_to_buffer_text :: proc(content: string, allocator := context.temp_allocator) -> (text: string, allocated: bool) {
    if !strings.contains(content, "\r\n") {
        return content, false
    }
    out, _ := strings.replace_all(content, "\r\n", "\n", allocator)
    return out, true
}

// Buffer text as it goes to disk, expanded back to CRLF when that is the file's
// ending. Always returns an owned string.
thor_to_disk_text :: proc(text: string, ending: Line_Ending, allocator := context.allocator) -> string {
    // A Mixed buffer holds its CRs already.
    if ending != .CRLF {
        return strings.clone(text, allocator)
    }
    // replace_all hands back the input unallocated when the file has no
    // newline at all; that string is temp memory, so clone it instead.
    out, allocated := strings.replace_all(text, "\n", "\r\n", allocator)
    return allocated ? out : strings.clone(text, allocator)
}

// Reads a file on a worker. The platform files filemap_windows.odin and
// filemap_posix.odin supply:
//   file_read_whole :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, ok: bool)
@(private = "file")
load_worker :: proc(job: ^Load_Job) {
    prof.thread_scope("file load")
    defer {
        free_all(context.temp_allocator)
        lockfree.stack_push(&job.owner.finished_loads, job)
    }

    job.buffer_allocator = context.allocator
    read_ok: bool
    job.buffer, read_ok = file_read_whole(job.path, job.buffer_allocator)
    if !read_ok {
        return
    }
    job.data = raw_data(job.buffer)
    job.size = len(job.buffer)

    if job.image {
        job.decoded, job.ok = platform.image_decode(filepath.ext(job.path), job.data[:job.size])
        return
    }

    bytes         := job.buffer
    encoding, bom := thor_detect_encoding(bytes)
    job.encoding = encoding
    job.bom = bom > 0
    bytes = bytes[bom:]
    job.text_allocator = context.allocator

    content := string(bytes)
    decoded := false
    if encoding != .UTF8 {
        text, decode_ok := thor_decode_utf16(bytes, encoding == .UTF16_BE, job.text_allocator)
        if !decode_ok {
            job.binary = true
            return
        }
        content, decoded = text, true
    }

    // NUL bytes in the head of the text mean it is not text; refuse instead
    // of feeding garbage to the piece table.
    probe := min(len(content), BINARY_PROBE_BYTES)
    if strings.index_byte(content[:probe], 0) >= 0 {
        job.binary = true
        if decoded {
            delete(content, job.text_allocator)
        }
        return
    }

    job.ending = thor_detect_line_ending(content)
    if job.ending == .Mixed {
        job.text, job.text_allocated = content, decoded
    } else {
        job.text, job.text_allocated = thor_to_buffer_text(content, job.text_allocator)
        // The collapse made a copy of the decoded text, or gave it back.
        if decoded && job.text_allocated {
            delete(content, job.text_allocator)
        }
        job.text_allocated ||= decoded
    }
    job.ok = true
}

// Bytes read from the head of a file to tell text from binary: a NUL is binary.
@(private)
BINARY_PROBE_BYTES :: 8000

@(private = "file")
save_worker :: proc(job: ^Save_Job) {
    prof.thread_scope("file save")
    // The write is one call with no cancel point inside it, so this is the last
    // moment a pending delete can stop the file from coming back.
    if sync.atomic_load(&job.file.save_cancel) {
        job.cancelled = true
    } else {
        job.err = atomicfile.write(job.path, transmute([]byte)job.text)
        job.ok = job.err == nil
    }
    free_all(context.temp_allocator)

    lockfree.stack_push(&job.owner.finished_saves, job)
}

@(private = "file")
file_op_worker :: proc(job: ^File_Op_Job) {
    context.allocator = job.allocator
    defer free_all(context.temp_allocator)

    for &entry in job.entries {
        switch job.kind {
        case .Delete:
            entry.err = thor_delete_tree(entry.src)
            entry.left_behind = entry.err == nil && os.exists(entry.src)
        case .Copy:
            entry.err = thor_copy_tree(entry.src, entry.dst)
        case .Move:
            entry.err = thor_copy_tree(entry.src, entry.dst)
            if entry.err == nil {
                entry.moved = true
                // Failure here means "moved, cleanup of the source failed" — not
                // data loss; thor_apply_file_op reports it distinctly.
                entry.err = thor_delete_tree(entry.src)
                entry.left_behind = entry.err == nil && os.exists(entry.src)
            }
        }
    }

    lockfree.stack_push(&job.owner.finished_file_ops, job)
}

// Starts `entries` on a worker thread and takes ownership of them. `dest_label`
// is the folder a copy lands in, named by the status message on reap.
thor_start_file_op :: proc(thor: ^Thor, kind: File_Op_Kind, entries: [dynamic]File_Op_Entry, dest_label := "") {
    if len(entries) == 0 {
        delete(entries)
        return
    }

    job := new(File_Op_Job)
    job.owner = thor
    job.allocator = context.allocator
    job.kind = kind
    job.entries = entries
    job.dest_label = strings.clone(dest_label)

    thor.inflight_jobs += 1
    job.worker = thread.create_and_start_with_poly_data(job, file_op_worker)
}

// Drains a finished file operation (called from thor_process_io): reports the
// outcome, then refreshes the explorer and git status. A failure outranks the
// count, so a partly failed batch never reads as a clean success.
@(private = "file")
thor_apply_file_op :: proc(thor: ^Thor, job: ^File_Op_Job) {
    thread.join(job.worker)
    thread.destroy(job.worker)

    verb           := job.kind == .Delete ? "delete" : job.kind == .Copy ? "copy" : "move"
    done           := 0
    moved_but_left := 0
    failed         := ""
    for entry in job.entries {
        name := thor_file_base(entry.src)
        switch {
        case entry.err != nil && job.kind == .Move && entry.moved:
            // The copy landed at dst; only cleanup of src failed. Not data loss.
            log.warnf("Moved %q to %q but could not remove the original: %v", entry.src, entry.dst, entry.err)
            moved_but_left += 1
        case entry.err != nil:
            log.warnf("Failed to %s %q: %v", verb, entry.src, entry.err)
            if failed == "" {
                failed = fmt.tprintf("Could not %s %s: %v", verb, name, entry.err)
            }
        case entry.left_behind:
            log.warnf("Delete of %q reported success but the path still exists", entry.src)
            if failed == "" {
                failed = fmt.tprintf("Could not delete %s: still in use", name)
            }
        case:
            done += 1
        }
    }

    switch {
    case failed != "":
        thor_flash_status(thor, failed, is_error = true)
    case moved_but_left > 0:
        noun := moved_but_left == 1 ? "original" : "originals"
        thor_flash_status(thor, fmt.tprintf("Moved, but couldn't remove %d %s", moved_but_left, noun), is_error = true)
    case job.kind == .Copy:
        noun := done == 1 ? "item" : "items"
        thor_flash_status(thor, fmt.tprintf("Copied %d %s into %s", done, noun, filepath.base(job.dest_label)))
    case job.kind == .Move:
        noun := done == 1 ? "item" : "items"
        thor_flash_status(thor, fmt.tprintf("Moved %d %s", done, noun))
    case done == 1:
        thor_flash_status(thor, fmt.tprintf("Deleted %s", thor_file_base(job.entries[0].src)))
    case:
        thor_flash_status(thor, fmt.tprintf("Deleted %d items", done))
    }

    for entry in job.entries {
        delete(entry.src)
        if entry.dst != "" {
            delete(entry.dst)
        }
    }
    delete(job.entries)
    delete(job.dest_label)
    free(job)
    thor.inflight_jobs -= 1

    thor_explorer_refresh(thor)
    thor_refresh_git_status(thor)
}

// The open buffer for `path` and its index in thor.open_files, or (nil, -1)
// when the file is not open.
thor_find_open_file :: proc(thor: ^Thor, path: string) -> (^Open_File, int) {
    for file, index in thor.open_files {
        if !file.closed && thor_same_path(file.path, path) {
            return file, index
        }
    }
    return nil, -1
}

// The open buffer for `path`, or nil when the file is not open.
thor_open_file_at :: proc(thor: ^Thor, path: string) -> ^Open_File {
    file, _ := thor_find_open_file(thor, path)
    return file
}

// Repoints the open tabs at `old_path`, or under it when it is a folder, to
// `new_path` after a rename or a move, so they keep their buffers and save to
// the new location.
@(private)
thor_retarget_open_file :: proc(thor: ^Thor, old_path, new_path: string) {
    // A worker borrows file.path, which the free below ends. The callers settle
    // before the rename itself, so this settles nothing in the usual path.
    thor_settle_jobs_under(thor, old_path)
    canonical := new_path
    if abs, err := filepath.abs(new_path, context.temp_allocator); err == nil {
        canonical = abs
    }
    old_canon := thor_canon_path(old_path)
    for file in thor.open_files {
        if file.closed || !thor_path_within(file.path, old_path) {
            continue
        }
        // The part below the folder, in native separators.
        tail      := thor_canon_path(file.path)[len(old_canon):]
        native, _ := strings.replace_all(tail, "/", filepath.SEPARATOR_STRING, context.temp_allocator)
        delete(file.path)
        file.path = strings.concatenate({canonical, native})
        file.name = thor_file_base(file.path)
    }
    thor_update_tab_labels(thor)
}

// Directory portion of path, without the base name or a trailing separator.
@(private = "file")
file_dir :: proc(path: string) -> string {
    for i := len(path) - 1; i >= 0; i -= 1 {
        if path[i] == '\\' || path[i] == '/' {
            return path[:i]
        }
    }
    return ""
}

// Tail of dir containing its last `depth` path segments (separators kept as in
// the source). Returns the whole dir when it has fewer than `depth` segments.
@(private = "file")
dir_tail :: proc(dir: string, depth: int) -> string {
    seps := 0
    for i := len(dir) - 1; i >= 0; i -= 1 {
        if dir[i] == '\\' || dir[i] == '/' {
            seps += 1
            if seps == depth {
                return dir[i + 1:]
            }
        }
    }
    return dir
}

@(private = "file")
dir_segment_count :: proc(dir: string) -> int {
    if len(dir) == 0 {
        return 0
    }
    count := 1
    for i in 0 ..< len(dir) {
        if dir[i] == '\\' || dir[i] == '/' {
            count += 1
        }
    }
    return count
}

// Shortest trailing directory that distinguishes `file` from `group`, the open
// files that share its base name. A slice into file.path; the caller copies and
// normalizes.
@(private = "file")
thor_disambiguating_dir :: proc(file: ^Open_File, group: []^Open_File) -> string {
    dir       := file_dir(file.path)
    max_depth := max(dir_segment_count(dir), 1)

    // The directories once, not once per depth.
    others := make([dynamic]string, 0, len(group), context.temp_allocator)
    for other in group {
        if other != file {
            append(&others, file_dir(other.path))
        }
    }

    for depth in 1 ..= max_depth {
        tail   := dir_tail(dir, depth)
        unique := true
        for other in others {
            if dir_tail(other, depth) == tail {
                unique = false
                break
            }
        }
        if unique {
            return tail
        }
    }
    return dir
}

// Recomputes every open file's tab_label. A unique base name shows alone;
// colliding files get a trailing directory suffix (e.g. "state.odin — thor").
thor_update_tab_labels :: proc(thor: ^Thor) {
    // The files per base name, so a collision is a lookup and the suffix search
    // only compares against the files that can collide.
    groups := make(map[string][dynamic]^Open_File, context.temp_allocator)
    for file in thor.open_files {
        group, seen := groups[file.name]
        if !seen {
            group = make([dynamic]^Open_File, context.temp_allocator)
        }
        append(&group, file)
        groups[file.name] = group
    }

    for file in thor.open_files {
        group := groups[file.name]

        old := file.tab_label
        if len(group) == 1 {
            file.tab_label = strings.clone(file.name)
        } else {
            suffix := thor_disambiguating_dir(file, group[:])
            b      := strings.builder_make()
            strings.write_string(&b, file.name)
            if len(suffix) > 0 {
                strings.write_string(&b, " — ") // em dash
                for i in 0 ..< len(suffix) {
                    c := suffix[i]
                    strings.write_byte(&b, c == '\\' ? '/' : c)
                }
            }
            file.tab_label = strings.to_string(b)
        }
        if len(old) > 0 {
            delete(old)
        }
    }
}

thor_active_open_file :: proc(thor: ^Thor) -> ^Open_File {
    index := signal_get(&thor.active_file)
    if index < 0 || index >= len(thor.open_files) {
        return nil
    }
    return thor.open_files[index]
}

thor_open_file :: proc(thor: ^Thor, path: string) {
    thor_open_file_tab(thor, path, activate = true)
}

// Opens `path` in a tab, or finds its tab, and gives its buffer; nil for a folder. `activate`
// shows it in the active pane.
thor_open_file_tab :: proc(thor: ^Thor, path: string, activate: bool) -> ^Open_File {
    // Canonicalize so the same file opened via different path spellings (a
    // relative command path vs. the explorer's) resolves to one tab.
    canonical := path
    if abs, err := filepath.abs(path, context.temp_allocator); err == nil {
        canonical = abs
    }

    if open, index := thor_find_open_file(thor, canonical); index >= 0 {
        if activate {
            thor_set_active_file(thor, index)
        }
        return open
    }

    // A folder has no buffer. Callers that take a path from a language server,
    // a console line or a session file reach here unguarded, and the load
    // worker would leave a blank tab behind.
    if os.is_dir(canonical) {
        log.warnf("Refusing to open directory %q", canonical)
        thor_flash_status(thor, "Only files can be opened in the editor", is_error = true)
        return nil
    }

    file := new(Open_File)
    file.path = strings.clone(canonical)
    file.name = thor_file_base(file.path)
    textedit.init(&file.state)
    append(&thor.open_files, file)

    // A model uploads straight to the GPU on the main thread (raylib exports
    // no file->CPU-mesh loader, so it cannot be split like an image); an image
    // and everything else go through the async load worker.
    if thor_is_image_path(file.name) {
        file.is_image = true
        thor_start_load(thor, file, image = true, reload = false, force = false)
    } else if thor_is_model_path(file.name) {
        file.is_model = true
        thor_load_model(file)
        if file.load_failed {
            thor_fall_back_to_bytes(thor, file)
        }
    } else {
        thor_start_load(thor, file, image = false, reload = false, force = false)
    }

    thor_update_tab_labels(thor)
    if activate {
        thor_set_active_file(thor, len(thor.open_files) - 1)
    }
    return file
}

// Bookkeeping and dispatch shared by every load worker launch: marks the file
// (and Thor) as having an I/O job in flight, then starts the thread.
@(private = "file")
thor_start_load :: proc(thor: ^Thor, file: ^Open_File, image, reload, force: bool) -> ^Load_Job {
    file.pending_jobs += 1
    thor.inflight_jobs += 1
    job := new(Load_Job)
    job.owner = thor
    job.file = file
    job.path = file.path
    job.image = image
    job.reload = reload
    job.force = force
    job.worker = thread.create_and_start_with_poly_data(job, load_worker)
    return job
}

// Reloads an already-open buffer from disk after an external change, through the
// same async load path as a fresh open; a model reuploads to the GPU on the main
// thread instead. Skips a file already saving or reloading, one awaiting a
// conflict answer, and one whose initial load has not landed. The reap diffs
// rather than replaces, so our own saves echoing back through the watcher are
// no-ops, and a buffer with unsaved edits is asked about first unless `force`
// says the user already answered.
thor_reload_file :: proc(thor: ^Thor, file: ^Open_File, force := false) {
    if file.closed || file.saving {
        return
    }
    if file.is_model {
        thor_reload_gpu_asset(thor, file)
        return
    }
    if file.load_failed {
        return
    }
    if file.is_image {
        if !file.texture_loaded {
            return // initial async load still in flight; it will bring the current bytes
        }
    } else if file.is_binary {
        if file.binary_bytes == nil {
            return
        }
    } else if !file.loaded {
        return // initial load still in flight; it will bring the current bytes
    }
    if file.disk_changed && !force {
        return // the conflict prompt for the last change is still unanswered
    }
    if file.reloading {
        file.reload_pending = true // re-issued when the in-flight read lands
        return
    }

    file.reloading = true
    thor_start_load(thor, file, image = file.is_image, reload = true, force = force)
}

// Drops the analyzer's classification and the text it was taken over. The
// highlights go with it: they hold the merged overlay, so leaving them would
// keep on screen the colors this just took away.
thor_clear_file_semantic :: proc(file: ^Open_File) {
    clear(&file.semantic)
    delete(file.semantic_source)
    file.semantic_source = ""
    file.semantic_revision = 0
    file.semantic_ready = false
    file.highlighted = false
}

// Marks the buffer as the text on disk.
thor_mark_saved :: proc(file: ^Open_File) {
    file.saved_revision = file.state.revision
    file.saved_content = textedit.content_id(&file.state)
}

// Makes a buffer clean again when undo or redo came back to the saved text.
thor_sync_saved :: proc(file: ^Open_File) {
    if file.state.revision != file.saved_revision && textedit.content_id(&file.state) == file.saved_content {
        file.saved_revision = file.state.revision
    }
}

// Marks everything derived from `file`'s text stale. Every path that replaces a
// buffer wholesale must call it: textedit.set_text zeroes the revision, so data
// left behind reads as fresh at revision 0 and is never derived again.
thor_invalidate_file_derived :: proc(file: ^Open_File) {
    file.highlighted = false
    file.highlight_revision = 0
    file.folds_ready = false
    file.folds_revision = 0
    file.lang_folds_asked_valid = false
    file.indent_ready = false
    file.indent_revision = 0
    thor_clear_file_diagnostics(file)
    file.diagnostics_revision = 0
    thor_clear_file_syntax_diagnostics(file)
    thor_clear_file_semantic(file)
    thor_clear_file_inlays(file)
    thor_clear_file_lens(file)
    thor_clear_file_links(file)
    thor_clear_file_plugin_lints(file)
    file.plugin_lint_asked_valid = false
}

// Applies a reload job's freshly mapped bytes to its open buffer, if they differ
// from what's shown. Leaves the buffer untouched when the file is unreadable or
// the disk already matches; a buffer whose unsaved edits the new bytes would
// overwrite is not replaced but queued for the conflict prompt.
@(private = "file")
thor_apply_reload :: proc(thor: ^Thor, job: ^Load_Job) {
    file := job.file
    if !job.ok {
        // deleted / locked / now binary: keep the current buffer
        log.warnf("Reload of %q read nothing; keeping the buffer", job.path)
        return
    }
    // Compare the normalized text, or a CRLF file would differ from its own
    // buffer every time and reload on each watcher event. Both already
    // computed by the worker.
    ending := job.ending
    file.encoding, file.bom = job.encoding, job.bom
    buffer_text := job.text
    // A copy: the cursor remap and the pane rebind below still read it after
    // set_text has replaced the buffer it came from.
    old_text    := textedit.text_clone(&file.state, context.temp_allocator)
    if buffer_text == old_text {
        file.line_ending = ending // an external tool may have converted it
        // The edits (or an undo of them) end at exactly what is on disk, so the
        // buffer is not dirty however many revisions it took to get there.
        thor_mark_saved(file)
        return
    }
    // Unsaved edits are never replaced behind the user's back — including edits
    // made while the job was in flight — unless the prompt was already answered.
    if !job.force && file.state.revision != file.saved_revision {
        file.disk_changed = true
        thor_prompt_disk_conflict(thor)
        return
    }

    // Move every cursor with the text it sits on, so a change above a caret does
    // not leave it on another line. Anchors move too, so a selection survives.
    prefix, suffix := thor_common_affixes(old_text, buffer_text)
    cursors        := make([dynamic]textedit.Cursor, 0, len(file.state.cursors), context.temp_allocator)
    for cursor in file.state.cursors {
        append(
            &cursors,
            textedit.Cursor{
                caret = thor_remap_offset(old_text, buffer_text, cursor.caret, prefix, suffix),
                anchor = thor_remap_offset(old_text, buffer_text, cursor.anchor, prefix, suffix),
            },
        )
    }

    file.line_ending = ending
    // One undo entry, so the reload can be undone.
    textedit.replace_text(&file.state, buffer_text)
    textedit.set_cursors(&file.state, cursors[:])
    thor_mark_saved(file)
    file.last_seen_revision = file.state.revision
    thor_apply_indent(thor, file)
    thor_invalidate_file_derived(file)
    // Re-bind here, not in thor_process_io: only this frame still holds the old
    // text the panes need to keep their view on the same lines.
    if !file.closed {
        thor_rebind_reloaded_panes(thor, file, old_text, buffer_text, prefix, suffix)
    }
}

// Asks about the first file whose disk change is waiting on an answer, unless a
// conflict prompt is already open. Enter reloads and discards the buffer's edits,
// a dismissal keeps them; either way the next waiting file is asked about after.
@(private = "file")
thor_prompt_disk_conflict :: proc(thor: ^Thor) {
    if thor.conflict_file != nil {
        return
    }
    for file in thor.open_files {
        if !file.disk_changed || file.closed {
            continue
        }
        thor.conflict_file = file
        delete(thor.conflict_prompt)
        thor.conflict_prompt = strings.concatenate({"\"", file.name, "\" changed on disk. Reload and discard your edits?"})
        thor_palette_confirm(thor, thor.conflict_prompt, thor_confirm_disk_reload, thor, thor_dismiss_disk_reload)
        return
    }
}

// Conflict prompt accepted: drop the buffer's edits for what is on disk.
@(private = "file")
thor_confirm_disk_reload :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor.conflict_file
    thor.conflict_file = nil
    if file == nil || file.closed {
        return
    }
    file.disk_changed = false
    thor_reload_file(thor, file, force = true)
    thor_flash_status(thor, "Reloaded from disk")
    thor_prompt_disk_conflict(thor)
}

// Conflict prompt dismissed: the buffer keeps its edits, and the file is only
// asked about again when it changes on disk once more.
@(private = "file")
thor_dismiss_disk_reload :: proc(data: rawptr) {
    thor := cast(^Thor)data
    file := thor.conflict_file
    thor.conflict_file = nil
    if file != nil {
        file.disk_changed = false
    }
    thor_prompt_disk_conflict(thor)
}

// Re-binds every pane showing a just-reloaded file, keeping each view on the
// text it showed: the scroll offset is held and then shifted by the lines the
// top of that view moved. The panes still hold rows over the old text, so this
// must run before the buffer is re-bound.
@(private = "file")
thor_rebind_reloaded_panes :: proc(thor: ^Thor, file: ^Open_File, old_text, new_text: string, prefix, suffix: int) {
    for index, pane in thor.pane_file {
        if index < 0 || index >= len(thor.open_files) || thor.open_files[index] != file {
            continue
        }
        editor := thor_pane_editor(thor, pane)
        top    := editview.editor_top_offset(editor)
        moved  := thor_remap_offset(old_text, new_text, top, prefix, suffix)
        shift  := textedit.line_index(new_text, moved) - textedit.line_index(old_text, top)
        thor_bind_pane(thor, pane, keep_view = true)
        editview.editor_scroll_lines(editor, shift)
    }
}

// Length of the shared prefix of two texts, and of their shared suffix beyond
// it: what lies between them is the whole change. Both end on a rune boundary,
// so a mapped offset never lands inside a rune.
@(private = "package")
thor_common_affixes :: proc(old_text, new_text: string) -> (prefix, suffix: int) {
    limit := min(len(old_text), len(new_text))
    for prefix < limit && old_text[prefix] == new_text[prefix] {
        prefix += 1
    }
    for prefix > 0 && prefix < len(new_text) && new_text[prefix] & 0xc0 == 0x80 {
        prefix -= 1
    }
    for suffix < limit - prefix && old_text[len(old_text) - 1 - suffix] == new_text[len(new_text) - 1 - suffix] {
        suffix += 1
    }
    for suffix > 0 && new_text[len(new_text) - suffix] & 0xc0 == 0x80 {
        suffix -= 1
    }
    return
}

// Byte offset in `new_text` for one in `old_text`, given their shared affixes:
// an offset before the change keeps it, one after it shifts by the change in
// length, and one inside it lands on the end of the change.
@(private = "file")
thor_remap_offset :: proc(old_text, new_text: string, pos, prefix, suffix: int) -> int {
    if pos <= prefix {
        return pos
    }
    if pos >= len(old_text) - suffix {
        return pos + len(new_text) - len(old_text)
    }
    return min(pos, len(new_text) - suffix)
}

// Recognized raster image extensions, matched case-insensitively on the name.
@(private = "file")
thor_is_image_path :: proc(name: string) -> bool {
    dot := strings.last_index_byte(name, '.')
    if dot < 0 {
        return false
    }
    ext := strings.to_lower(name[dot:], context.temp_allocator)
    switch ext {
    case ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tga", ".psd", ".hdr", ".qoi":
        return true
    }
    return false
}

// Recognized 3D model extensions, matched case-insensitively on the name.
// These are exactly what raylib's LoadModel reads; FBX has no Odin binding, so
// it stays a binary file. A .mtl beside an .obj is still just text.
@(private = "file")
thor_is_model_path :: proc(name: string) -> bool {
    dot := strings.last_index_byte(name, '.')
    if dot < 0 {
        return false
    }
    ext := strings.to_lower(name[dot:], context.temp_allocator)
    switch ext {
    case ".obj", ".gltf", ".glb", ".iqm", ".vox", ".m3d":
        return true
    }
    return false
}

// Largest model file loaded on the main thread.
MODEL_MAX_BYTES :: 64 * 1024 * 1024

// Uploads a model file to GPU meshes on the main thread. raylib resolves the
// materials and textures relative to the path it is given, so the absolute path
// matters here (Thor's working directory is the executable, not the workspace).
// On failure the tab shows the load-failed placeholder, matching a bad image.
@(private = "file")
thor_load_model :: proc(file: ^Open_File) {
    // The upload blocks the frame, so a model past MODEL_MAX_BYTES opens as bytes.
    info, stat_err := os.stat(file.path, context.temp_allocator)
    if stat_err != nil {
        file.load_failed = true
        log.warnf("Could not stat model %q: %v", file.path, stat_err)
        return
    }
    if info.size > MODEL_MAX_BYTES {
        file.load_failed = true
        log.warnf("Model %q is %d bytes, over the %d byte limit", file.path, info.size, MODEL_MAX_BYTES)
        return
    }
    model, ok := platform.model_load(file.path)
    if !ok {
        file.load_failed = true
        log.warnf("Failed to load model %q", file.path)
        return
    }
    file.model = model
    file.model_bounds = platform.model_bounds(model)
    file.model_loaded = true
}

// Reuploads a model after an external change, on the main thread where the GL
// context lives — raylib exports no file->CPU-mesh loader, so a model cannot be
// decoded off-thread the way an image is. The old handle is unloaded and its
// flag cleared first, so a failure mid-reload never marks a freed handle live.
@(private = "file")
thor_reload_gpu_asset :: proc(thor: ^Thor, file: ^Open_File) {
    if file.model_loaded {
        platform.model_free(&file.model)
        file.model_loaded = false
    }
    file.load_failed = false
    thor_load_model(file)
}

// Applies a decoded image job: uploads to a fresh texture and only then frees
// the old one, so a reload never blanks the tab between frames. Bails on a
// closed file, dropping the decoded pixels unuploaded — thor_apply_reload and
// the fresh-open branch below it are the text-file equivalents.
@(private = "file")
thor_apply_image :: proc(thor: ^Thor, job: ^Load_Job) {
    file := job.file
    if file.closed {
        return
    }
    if !job.ok {
        log.warnf("Failed to load image %q", job.path)
        if !job.reload && !thor_fall_back_to_bytes(thor, file) {
            file.load_failed = true
        }
        return
    }
    // A texture id can be reused, so the draw list alone may not show the new image.
    thor.redraw = true
    texture, uploaded := platform.texture_from_image(job.decoded)
    if !uploaded {
        if !job.reload {
            file.load_failed = true
        }
        log.warnf("Failed to upload image %q", job.path)
        return
    }
    // Smooths downscaled images; large photos are almost always shown shrunk.
    platform.texture_set_filter(texture, .Bilinear)
    old, old_loaded := file.texture, file.texture_loaded
    file.texture = texture
    file.texture_loaded = true
    if old_loaded {
        platform.texture_free(old)
    }
}

// Moves a binary job's raw bytes into the file for the hex view.
@(private = "file")
thor_apply_binary :: proc(thor: ^Thor, job: ^Load_Job) {
    file := job.file
    if file.closed {
        return
    }
    thor_drop_binary(file)
    file.is_binary = true
    file.load_failed = false
    file.binary_bytes = job.buffer
    file.binary_allocator = job.buffer_allocator
    job.buffer = nil
    thor.redraw = true
}

// Frees the hex view's bytes of a file.
@(private = "file")
thor_drop_binary :: proc(file: ^Open_File) {
    if file.binary_bytes != nil {
        delete(file.binary_bytes, file.binary_allocator)
    }
    file.binary_bytes = nil
    file.is_binary = false
}

// An image or model that does not decode opens as plain bytes instead.
@(private = "file")
thor_fall_back_to_bytes :: proc(thor: ^Thor, file: ^Open_File) -> bool {
    if !os.exists(file.path) {
        return false
    }
    file.is_image = false
    file.is_model = false
    file.load_failed = false
    thor_start_load(thor, file, image = false, reload = false, force = false)
    return true
}

thor_close_file :: proc(thor: ^Thor, index: int) {
    if index < 0 || index >= len(thor.open_files) {
        return
    }
    file := thor.open_files[index]
    if thor.last_active_file == file {
        thor.last_active_file = nil
    }
    if thor.conflict_file == file {
        thor.conflict_file = nil // its prompt outlives the tab; answer nothing
    }
    if thor.close_prompt_file == file {
        thor.close_prompt_file = nil
    }
    if thor.peek.open && thor.peek.file == file {
        thor.peek.file = nil
        thor.peek.opened_here = false
        thor_peek_close(thor)
    }
    thor_lang_notify(thor, file, .Closed)
    ordered_remove(&thor.open_files, index)
    thor_update_tab_labels(thor)

    // Fix up every pane for the shift: the closed slot falls back to its
    // neighbour (or none), later slots shift down one.
    for &pane_index in thor.pane_file {
        if pane_index == index {
            pane_index = min(index, len(thor.open_files) - 1)
        } else if pane_index > index {
            pane_index -= 1
        }
    }
    thor_sync_active_signal(thor)
    for pane in 0 ..< thor_pane_count(thor) {
        thor_bind_pane(thor, pane)
    }

    if file.pending_jobs > 0 {
        file.closed = true
        append(&thor.zombie_files, file)
    } else {
        thor_free_open_file(file, thor)
    }
    if thor.wait_mode && thor_wait_satisfied(thor.wait_files[:], thor.open_files[:]) {
        log.info("Every waited file is closed; exiting")
        thor.should_close = true
    }
}

// True when no file of `wait` has a tab in `open`.
thor_wait_satisfied :: proc(wait: []string, open: []^Open_File) -> bool {
    for path in wait {
        for file in open {
            if thor_same_path(path, file.path) {
                return false
            }
        }
    }
    return true
}

// `force` writes a buffer that matches its last save, for bytes that change
// without an edit as a line-ending switch does. Skips a file with a reload in
// flight — that read is unsynchronized against a write, so racing them could
// land a torn read in the buffer. The buffer stays dirty and autosave retries.
// `closing` writes the buffer of a tab that is closed already.
thor_save_file :: proc(thor: ^Thor, file: ^Open_File, force := false, closing := false) {
    if !file.loaded || file.saving || (file.closed && !closing) || file.reloading {
        return
    }
    if !force && file.state.revision == file.saved_revision {
        return
    }

    file.saving = true
    file.save_cancel = false
    file.pending_jobs += 1
    thor.inflight_jobs += 1

    job := new(Save_Job)
    job.owner = thor
    job.file = file
    job.path = file.path
    job.text = thor_to_disk_text(textedit.text(&file.state), file.line_ending)
    job.text = thor_encode_text(job.text, file.encoding, file.bom, context.allocator)
    job.revision = file.state.revision
    job.content = textedit.checkpoint(&file.state)
    job.worker = thread.create_and_start_with_poly_data(job, save_worker)
}

// Switches what the file writes on disk. A clean buffer is written out at once,
// since converting the file is the whole point of the action; a dirty one keeps
// its pending edits and converts with the next save.
thor_set_line_ending :: proc(thor: ^Thor, file: ^Open_File, ending: Line_Ending) {
    if file == nil || !file.loaded || file.line_ending == ending || ending == .Mixed {
        return
    }
    // A Mixed buffer holds its CRs. One edit takes them out, and the next save
    // writes the one ending.
    if file.line_ending == .Mixed {
        text, _ := thor_to_buffer_text(textedit.text(&file.state))
        cursors := slice.clone(file.state.cursors[:], context.temp_allocator)
        textedit.replace_text(&file.state, text)
        textedit.set_cursors(&file.state, cursors)
    }
    file.line_ending = ending
    thor_flash_status(thor, fmt.tprintf("Line endings: %s", thor_line_ending_label(ending)))
    if file.state.revision == file.saved_revision {
        thor_save_file(thor, file, force = true)
    }
}

// Status bar click and the palette toggle: flips the active file's ending.
thor_toggle_line_ending :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if file := thor_active_open_file(thor); file != nil {
        thor_set_line_ending(thor, file, file.line_ending == .LF ? .CRLF : .LF)
    }
}

// Ctrl+S from the editor widget: save the active file immediately.
thor_request_save :: proc(data: rawptr) {
    thor := cast(^Thor)data
    if file := thor_active_open_file(thor); file != nil {
        thor_save_explicit(thor, file)
    }
}

// Called once per frame from the run loop: reaps finished I/O threads and
// kicks off autosaves for buffers that went quiet while dirty.
thor_update_files :: proc(thor: ^Thor) {
    prof.proc_scope()
    thor_process_io(thor)
    thor_apply_pending_goto(thor)

    // Orphan-save insurance: a .Format result cancelled before thor_apply_format
    // would strand format_save_pending and the save queue forever. With no format
    // left in flight, the pending file saves unformatted and the queue moves on.
    if thor.format_request_id != 0 && !lang.manager_has_request(&thor.lang_manager, thor.format_request_id) {
        thor.format_request_id = 0
    }
    if thor.format_request_id == 0 && (thor.format_save_pending || len(thor.format_save_queue) > 0) {
        thor_finish_pending_format_save(thor)
    }

    // The same insurance for the classification slot, which holds one request at
    // a time for every file. A cancelled result never reaches thor_update_semantic
    // — a workspace switch, a server restart or a feature toggle drops it — and
    // the slot would then refuse every later request for the process's life.
    // Ahead of lang.manager_dispatch in the run loop, so a result reaped this
    // frame has already cleared the slot through its handler.
    if thor.semantic_request_id != 0 && !lang.manager_has_request(&thor.lang_manager, thor.semantic_request_id) {
        thor.semantic_request_id = 0
        delete(thor.semantic_path)
        thor.semantic_path = ""
        delete(thor.semantic_source)
        thor.semantic_source = ""
    }
    thor_recover_inlay_slot(thor)
    thor_recover_lens_slot(thor)
    thor_recover_fold_slot(thor)
    thor_recover_link_slot(thor)
    thor_recover_linked_slot(thor)
    thor_recover_occurrence_slot(thor)
    thor_peek_tick(thor)
    if thor.syntax_request_id != 0 && !lang.manager_has_request(&thor.lang_manager, thor.syntax_request_id) {
        thor.syntax_request_id = 0
    }

    autosave_delay := time.Duration(setting.autosave_delay_ms(&thor.config)) * time.Millisecond
    for file in thor.open_files {
        if !file.loaded || file.saving {
            continue
        }
        thor_sync_saved(file)
        if file.state.revision != file.last_seen_revision {
            file.last_seen_revision = file.state.revision
            file.last_edit = time.tick_now()
            continue
        }
        if file.state.revision == file.saved_revision {
            continue
        }
        // A refused save is not tried again until the buffer changes.
        if file.save_failed && file.state.revision == file.failed_revision {
            continue
        }
        if time.tick_since(file.last_edit) >= autosave_delay {
            thor_save_file(thor, file)
        }
    }

    // The highlight pass runs in the pane's own paint, not here: it reads the
    // visual rows to scope its window, and the rows are rebuilt after this
    // frame's keystrokes are dispatched.

    // Push (or clear, when the buffer moved past the checked revision) each
    // visible pane's diagnostics.
    for pane in 0 ..< thor_pane_count(thor) {
        thor_request_pane_syntax_diagnostics(thor, pane)
        thor_sync_pane_diagnostics(thor, pane)
        thor_sync_pane_inlays(thor, pane)
        thor_sync_pane_occurrences(thor, pane)
        // Each visible pane's git diff lines for the gutter bar.
        thor_sync_pane_diff(thor, pane)
    }
}

// Re-parses the file shown in `pane` if its highlights are missing, stale, or no
// longer cover what the pane displays — the spans span a window around the view,
// so scrolling out of it needs a fresh one just as an edit does.
@(private = "package")
thor_highlight_editor_file :: proc(thor: ^Thor, file: ^Open_File, editor: ^editview.Editor) {
    if !file.loaded {
        return
    }
    // Folds run on their own cadence: they cover the whole buffer, so they wait
    // for it to go quiet instead of following every keystroke or scroll.
    thor_update_folds(thor, file)
    thor_request_links(thor, file)
    thor_update_plugin_lints(thor, file)
    if !file.highlighted || file.state.revision != file.highlight_revision {
        thor_update_highlights(thor, file)
        return
    }
    visible_start, visible_end, ok := editview.editor_visible_byte_range(editor)
    if ok && (visible_start < file.highlight_start || visible_end > file.highlight_end) {
        thor_update_highlights(thor, file)
    }
}

// Appends every job on `stack` to `out`, oldest first.
@(private = "file")
thor_take_jobs :: proc(stack: ^lockfree.Stack($T), out: ^[dynamic]^T) {
    for job := lockfree.stack_take(stack); job != nil; job = job.queue_next {
        append(out, job)
    }
}

thor_process_io :: proc(thor: ^Thor) {
    thor_file_search_tick(thor)
    file_searches := make([dynamic]^File_Search_Job, context.temp_allocator)
    outside_stats := make([dynamic]^Outside_Stat_Job, context.temp_allocator)
    loads         := make([dynamic]^Load_Job, context.temp_allocator)
    saves         := make([dynamic]^Save_Job, context.temp_allocator)
    git           := make([dynamic]^Git_Status_Job, context.temp_allocator)
    git_ops       := make([dynamic]^Git_Op_Job, context.temp_allocator)
    ops           := make([dynamic]^File_Op_Job, context.temp_allocator)
    shells        := make([dynamic]^Shell_Detect_Job, context.temp_allocator)
    file_index    := make([dynamic]^File_Index_Job, context.temp_allocator)
    updates       := make([dynamic]^Update_Job, context.temp_allocator)
    ext_updates   := make([dynamic]^Ext_Job, context.temp_allocator)
    md_images     := make([dynamic]^Md_Image_Job, context.temp_allocator)
    plugin_execs  := make([dynamic]^Plugin_Exec_Job, context.temp_allocator)

    thor_take_jobs(&thor.finished_md_images, &md_images)
    thor_take_jobs(&thor.finished_plugin_execs, &plugin_execs)
    thor_take_jobs(&thor.finished_loads, &loads)
    thor_take_jobs(&thor.finished_saves, &saves)
    thor_take_jobs(&thor.finished_git, &git)
    thor_take_jobs(&thor.finished_git_ops, &git_ops)
    thor_take_jobs(&thor.finished_file_ops, &ops)
    thor_take_jobs(&thor.finished_shells, &shells)
    thor_take_jobs(&thor.finished_file_index, &file_index)
    thor_take_jobs(&thor.finished_file_searches, &file_searches)
    thor_take_jobs(&thor.finished_outside_stats, &outside_stats)
    thor_take_jobs(&thor.finished_updates, &updates)
    thor_take_jobs(&thor.finished_ext_updates, &ext_updates)

    for job in shells {
        thor_apply_shell_profiles(thor, job)
    }
    thor_reap_plugin_execs(thor, plugin_execs[:])

    thor_process_terminals(thor)

    // A file the last git refresh did not know about is outside the diff's
    // pathspec (git_diff_command), so its gutter stays empty until one runs
    // that names it. A restore opening many files coalesces into one refresh.
    opened := false
    for job in loads {
        thread.join(job.worker)
        thread.destroy(job.worker)

        file      := job.file
        reload    := job.reload
        // Read before the free below; job is gone by the time these decide
        // the .Opened notify and the re-bind.
        image     := job.image
        reloading := reload
        // A text buffer that turned binary on disk keeps its text; a hex view
        // that turned to text takes the fresh-open path.
        binary    := job.binary && (!reload || file.is_binary)
        if reload && job.ok && file.is_binary {
            thor_drop_binary(file)
            reload = false
        }
        opened ||= !reload && !image && job.ok
        if image {
            thor_apply_image(thor, job)
        } else if binary {
            thor_apply_binary(thor, job)
        } else if reload {
            thor_apply_reload(thor, job)
        } else if job.ok {
            file.line_ending = job.ending
            file.encoding, file.bom = job.encoding, job.bom
            textedit.set_text(&file.state, job.text)
            file.loaded = true
            thor_mark_saved(file)
            file.last_seen_revision = file.state.revision
            thor_apply_indent(thor, file)
            thor_apply_lexical(thor, file)
            thor_restore_backup(thor, file)
            thor_apply_file_view(file)
            if thor_big_file(file) {
                log.infof(
                    "Large file %q: semantic highlighting, inlay hints, reference counts, folding, live diagnostics and language servers are off",
                    job.path,
                )
                thor_flash_status(thor, fmt.tprintf("%s is large: semantic highlighting, hints, folding and language servers are off", file.name), false)
            }
        } else {
            file.load_failed = true
            log.warnf("Failed to load %q", job.path)
        }

        // job.text may alias job.buffer (nothing needed collapsing), so every
        // read of it above must happen before buffer is freed here.
        if job.text_allocated {
            delete(job.text, job.text_allocator)
        }
        if job.buffer != nil {
            delete(job.buffer, job.buffer_allocator)
        }
        platform.image_free(&job.decoded)
        free(job)

        file.pending_jobs -= 1
        thor.inflight_jobs -= 1
        if reloading {
            file.reloading = false
            // The file changed again while this read ran (or it ran mid-write and
            // read a half-written file), so read once more.
            if file.reload_pending {
                file.reload_pending = false
                thor_reload_file(thor, file)
            }
        }

        if image || binary {
            // thor_update_editor_view already swaps the image view in per
            // frame from texture_loaded; binding here is what settles the
            // editor's placeholder text underneath it, on both an open and a
            // reload (a reload does not fall into the branch below).
            if !file.closed {
                thor_rebind_file_panes(thor, file)
            }
        } else if !file.closed && !reload {
            // A fresh load always re-binds (to show the buffer or the failure
            // placeholder); a reload that replaced the buffer re-bound itself.
            // The document mirror starts here, not in thor_open_file: before
            // the read lands there is no text to send.
            thor_apply_file_target(thor, file)
            thor_lang_notify(thor, file, .Opened)
            thor_rebind_file_panes(thor, file)
        }
        thor_reap_file(thor, file)
    }
    if opened {
        thor_refresh_git_status(thor)
    }

    for job in saves {
        thread.join(job.worker)
        thread.destroy(job.worker)

        file := job.file
        file.saving = false
        if job.ok {
            // The buffer can be past the saved text, or back at it by an undo.
            file.saved_content = job.content
            file.saved_revision = job.revision
            file.save_failed = false
            thor_sync_saved(file)
            // The tab closed while this save ran and the buffer moved on: the
            // new job keeps the record alive past the reap below.
            if file.closed && thor_file_dirty(file) {
                thor_save_file(thor, file, closing = true)
            }
            // A fresh save queues a re-check of the file's package; a language
            // with no checking backend queues nothing.
            if !file.closed {
                thor_lang_notify(thor, file, .Saved)
                thor_request_diagnostics(thor, file)
            }
            if file.latex_build_pending && !file.saving {
                file.latex_build_pending = false
                if !file.closed {
                    thor_latex_build_file(thor, file)
                }
            }
        } else if !job.cancelled {
            file.latex_build_pending = false
            file.save_failed = true
            file.failed_revision = file.state.revision
            // Nothing can ask about a closed tab: its edits go to a backup.
            if file.closed {
                thor_write_backup(file)
            }
            log.warnf("Failed to save %q: %v", job.path, job.err)
            thor_flash_status(thor, fmt.tprintf("Could not save %s: %v", filepath.base(job.path), job.err), is_error = true)
        }

        delete(job.text)
        free(job)

        file.pending_jobs -= 1
        thor.inflight_jobs -= 1
        thor_reap_file(thor, file)
    }

    for job in git {
        thor_apply_git_status(thor, job)
    }

    for job in git_ops {
        thor_apply_git_op(thor, job)
    }

    for job in ops {
        thor_apply_file_op(thor, job)
    }

    for job in file_index {
        thor_apply_file_index(thor, job)
    }
    for job in file_searches {
        thor_apply_file_search(thor, job)
    }
    for job in outside_stats {
        thor_apply_outside_stats(thor, job)
    }

    for job in updates {
        thor_apply_update_job(thor, job)
    }
    for job in ext_updates {
        thor_apply_ext_job(thor, job)
    }
    for job in md_images {
        thor_apply_md_image(thor, job)
    }
    thor_reap_latex(thor)

    // A save may have changed the working tree; refresh the status so the
    // explorer highlighting stays current.
    if len(saves) > 0 {
        thor_refresh_git_status(thor)
    }
}

// `thor` is optional so a headless test can free a file with no backend: it is
// only the draw-command texture table the image view registers into.
thor_free_open_file :: proc(file: ^Open_File, thor: ^Thor = nil) {
    if file.texture_loaded {
        if thor != nil {
            render.forget_texture(&thor.backend, file.texture)
        }
        platform.texture_free(file.texture)
    }
    if file.model_loaded {
        platform.model_free(&file.model)
    }
    thor_drop_binary(file)
    textedit.destroy(&file.state)
    delete(file.highlights)
    delete(file.folds)
    delete(file.semantic)
    delete(file.semantic_source)
    thor_clear_file_inlays(file)
    delete(file.inlays)
    delete(file.inlay_view)
    thor_destroy_file_lens(file)
    thor_destroy_file_links(file)
    thor_destroy_file_plugin_lints(file)
    thor_clear_file_diagnostics(file)
    delete(file.diagnostics)
    thor_clear_file_syntax_diagnostics(file)
    delete(file.syntax_diagnostics)
    delete(file.merged_diagnostics)
    delete(file.diff_lines)
    delete(file.tab_label)
    delete(file.path)
    free(file)
}

@(private = "file")
thor_reap_file :: proc(thor: ^Thor, file: ^Open_File) {
    if !file.closed || file.pending_jobs > 0 {
        return
    }
    for zombie, index in thor.zombie_files {
        if zombie == file {
            unordered_remove(&thor.zombie_files, index)
            break
        }
    }
    thor_free_open_file(file, thor)
}

// Blocks until every load/save thread has finished; called from shutdown so
// worker threads never outlive the Thor instance they point into.
thor_drain_io :: proc(thor: ^Thor) {
    prof.proc_scope()
    for thor.inflight_jobs > 0 {
        thor_process_io(thor)
        if thor.inflight_jobs > 0 {
            time.sleep(time.Millisecond)
        }
        free_all(context.temp_allocator)
    }
}

// Stops a save that is writing under `path` and waits for every job on those
// files to reap. A delete or a rename runs against the same names, so without
// this the two race: a write landing after a delete puts the file back, one
// landing after a rename re-creates the old name, and Load_Job.path/Save_Job.path
// borrow file.path, which a retarget frees. Zombie files count: a tab closed
// earlier can still be saving. Blocks the frame, which a job already in flight is
// short enough for.
@(private = "file")
thor_settle_jobs_under :: proc(thor: ^Thor, path: string) {
    for {
        pending := thor_cancel_jobs_under(thor.open_files, path)
        pending |= thor_cancel_jobs_under(thor.zombie_files, path)
        if !pending {
            return
        }
        thor_process_io(thor)
        time.sleep(time.Millisecond)
        free_all(context.temp_allocator)
    }
}

// Marks every save under `path` as cancelled, answering whether a job on one of
// those files is still running. Re-run each round: thor_process_io frees the
// records that reap. A load has no cancel of its own and is waited out.
@(private = "file")
thor_cancel_jobs_under :: proc(files: [dynamic]^Open_File, path: string) -> (pending: bool) {
    for file in files {
        if file.pending_jobs == 0 || !thor_path_within(file.path, path) {
            continue
        }
        if file.saving {
            sync.atomic_store(&file.save_cancel, true)
        }
        pending = true
    }
    return
}

// Closes every tab at or under `path`. A deleted folder takes its open files
// with it: left open, autosave would write one straight back to disk.
@(private = "file")
thor_close_files_under :: proc(thor: ^Thor, path: string) {
    // Backwards, so closing one never shifts an index still to be visited.
    for index := len(thor.open_files) - 1; index >= 0; index -= 1 {
        if thor_path_within(thor.open_files[index].path, path) {
            thor_close_file(thor, index)
        }
    }
}

// Tree widget callback: a file row was clicked in the explorer.
thor_tree_open :: proc(data: rawptr, path: string) {
    thor := cast(^Thor)data
    thor_open_file(thor, path)
}

// Tree widget callback / menu entry: Delete was pressed on a row. Deletes the
// whole explorer selection when the row belongs to it, so a multi-select acts as
// one action. Opens a confirmation dialog; thor_confirm_delete does the removal.
thor_tree_delete :: proc(data: rawptr, path: string) {
    thor := cast(^Thor)data
    if path == "" {
        return
    }

    thor_clear_pending_deletes(thor)
    selection := thor_explorer_selection(thor)
    if len(selection) > 1 && slice.contains(selection, path) {
        for selected in selection {
            append(&thor.pending_delete_paths, strings.clone(selected))
        }
    } else {
        append(&thor.pending_delete_paths, strings.clone(path))
    }

    delete(thor.delete_prompt)
    if len(thor.pending_delete_paths) > 1 {
        thor.delete_prompt = fmt.aprintf("Delete %d items?", len(thor.pending_delete_paths))
    } else {
        thor.delete_prompt = strings.concatenate({"Delete \"", thor_file_base(path), "\"?"})
    }

    thor_palette_confirm(thor, thor.delete_prompt, thor_confirm_delete, thor)
}

thor_clear_pending_deletes :: proc(thor: ^Thor) {
    for path in thor.pending_delete_paths {
        delete(path)
    }
    clear(&thor.pending_delete_paths)
}

// Confirmation accepted: close any tab for each path and hand the removals to a
// worker. Deleting a folder walks its whole tree, so it never runs on the main
// thread; thor_apply_file_op reports every outcome in the status bar.
thor_confirm_delete :: proc(data: rawptr) {
    thor := cast(^Thor)data
    defer thor_clear_pending_deletes(thor)

    entries: [dynamic]File_Op_Entry
    for path in thor.pending_delete_paths {
        thor_settle_jobs_under(thor, path)
        thor_close_files_under(thor, path)
        append(&entries, File_Op_Entry{src = strings.clone(path)})
    }
    thor_start_file_op(thor, .Delete, entries)
}

// Tree callback / menu entry: begin renaming `path`. Opens the name prompt
// seeded with the current base name; the rename runs in thor_confirm_rename.
thor_begin_rename :: proc(thor: ^Thor, path: string) {
    if path == "" {
        return
    }
    delete(thor.pending_rename_path)
    thor.pending_rename_path = strings.clone(path)

    thor_palette_prompt(thor, "New name", thor_confirm_rename, thor, thor_file_base(path))
}

// Name prompt accepted: rename the file/folder on disk within its directory and
// retarget any open tab that pointed at it.
thor_confirm_rename :: proc(data: rawptr, name: string) {
    thor     := cast(^Thor)data
    old_path := thor.pending_rename_path
    defer {
        delete(thor.pending_rename_path)
        thor.pending_rename_path = ""
    }

    name := name
    name = strings.trim_space(name)
    if old_path == "" || name == "" {
        return
    }

    new_path, join_err := filepath.join({filepath.dir(old_path), name}, context.temp_allocator)
    if join_err != nil {
        log.warnf("Cannot rename %q to %q: %v", old_path, name, join_err)
        thor_flash_status(thor, "Could not rename", is_error = true)
        return
    }
    if thor_same_path(old_path, new_path) {
        return
    }
    if os.exists(new_path) {
        log.warnf("Cannot rename to %q: already exists", new_path)
        thor_flash_status(thor, "Could not rename: already exists", is_error = true)
        return
    }
    // Before the rename, not after: a write still open on the old name fails it on
    // Windows, and one that lands after it re-creates the name the user renamed away.
    thor_settle_jobs_under(thor, old_path)
    if err := thor_rename_settled(old_path, new_path); err != nil {
        if !thor_is_cross_device_error(err) {
            log.warnf("Failed to rename %q to %q: %v", old_path, new_path, err)
            thor_flash_status(thor, "Could not rename", is_error = true)
            return
        }
        // os.rename cannot cross volumes; fall back to copy+delete. A directory
        // goes through the async File_Op_Job machinery (files.odin's own comment
        // on File_Op_Job: a whole-tree walk is too slow for the frame loop) — a
        // single file is cheap enough to do here, in place.
        if os.is_dir(old_path) {
            entries: [dynamic]File_Op_Entry
            append(&entries, File_Op_Entry{src = strings.clone(old_path), dst = strings.clone(new_path)})
            thor_start_file_op(thor, .Move, entries, dest_label = filepath.dir(new_path))
            return
        }
        if cerr := thor_copy_tree(old_path, new_path); cerr != nil {
            log.warnf("Failed to copy %q to %q across devices: %v", old_path, new_path, cerr)
            thor_flash_status(thor, "Could not rename", is_error = true)
            return
        }
        if derr := thor_delete_tree(old_path); derr != nil {
            log.warnf("Renamed %q to %q but could not remove the original: %v", old_path, new_path, derr)
            thor_flash_status(thor, "Renamed, but couldn't remove the original", is_error = true)
            // fall through: the copy landed, so the tab still retargets below.
        }
    }

    thor_retarget_open_file(thor, old_path, new_path)

    thor_explorer_refresh(thor)
    thor_refresh_git_status(thor)
}

// Tree widget callback: a row was dropped onto dst_dir. Reparents the file or
// folder on disk and retargets any open tab that pointed at it (folders never
// match an open file, matching thor_confirm_rename's rename behavior).
thor_tree_move :: proc(data: rawptr, src_path: string, dst_dir: string) {
    thor := cast(^Thor)data

    new_path, join_err := filepath.join({dst_dir, thor_file_base(src_path)}, context.temp_allocator)
    if join_err != nil {
        log.warnf("Cannot move %q into %q: %v", src_path, dst_dir, join_err)
        thor_flash_status(thor, "Could not move", is_error = true)
        return
    }
    if thor_same_path(src_path, new_path) {
        return
    }
    if os.exists(new_path) {
        log.warnf("Cannot move %q to %q: already exists", src_path, new_path)
        thor_flash_status(thor, "Could not move: already exists", is_error = true)
        return
    }
    thor_settle_jobs_under(thor, src_path)
    if err := thor_rename_settled(src_path, new_path); err != nil {
        if !thor_is_cross_device_error(err) {
            log.warnf("Failed to move %q to %q: %v", src_path, new_path, err)
            thor_flash_status(thor, "Could not move", is_error = true)
            return
        }
        if os.is_dir(src_path) {
            entries: [dynamic]File_Op_Entry
            append(&entries, File_Op_Entry{src = strings.clone(src_path), dst = strings.clone(new_path)})
            thor_start_file_op(thor, .Move, entries, dest_label = dst_dir)
            return
        }
        if cerr := thor_copy_tree(src_path, new_path); cerr != nil {
            log.warnf("Failed to copy %q to %q across devices: %v", src_path, new_path, cerr)
            thor_flash_status(thor, "Could not move", is_error = true)
            return
        }
        if derr := thor_delete_tree(src_path); derr != nil {
            log.warnf("Moved %q to %q but could not remove the original: %v", src_path, new_path, derr)
            thor_flash_status(thor, "Moved, but couldn't remove the original", is_error = true)
            // fall through: the copy landed, so the tab still retargets below.
        }
    }

    thor_retarget_open_file(thor, src_path, new_path)

    thor_explorer_refresh(thor)
    thor_refresh_git_status(thor)
}

// Rows were dragged out of the explorer and released at `position`. Dropping on
// the editor column opens the files as tabs, in the pane under the pointer; anywhere else (title bar, status
// bar, off-window) the drag is abandoned.
thor_tree_drag_out :: proc(thor: ^Thor, paths: []string, position: ui.Vec2) {
    if !ui.rect_contains(thor.editor_rect, position) {
        return
    }
    // Dropped on a pane: the files open there.
    if pane := thor_pane_at(thor, position); pane >= 0 {
        thor_focus_pane(thor, pane)
    }
    opened := 0
    for path in paths {
        if os.is_dir(path) {
            continue
        }
        thor_open_file(thor, path)
        opened += 1
    }
    if opened == 0 {
        thor_flash_status(thor, "Only files can be opened in the editor", is_error = true)
    }
}

// Whether `path` is a symbolic link or a Windows junction. os.lstat cannot tell
// on Windows — its file info carries a zero reparse tag — but os.read_link reads
// the reparse point and fails on a path that is not one.
@(private = "file")
thor_is_link :: proc(path: string) -> bool {
    link, err := os.read_link(path, context.allocator)
    if err != nil {
        return false
    }
    if link == "" { // a reparse point of some other kind, and no allocation
        return false
    }
    delete(link, context.allocator)
    return true
}

// Deletes a file, or a directory and everything below it. Written out instead
// of left to os.remove_all because that is SHFileOperationW on Windows, a shell
// call the file-op worker has no COM apartment for.
thor_delete_tree :: proc(path: string) -> os.Error {
    if !os.is_dir(path) {
        return thor_remove_settled(path)
    }
    // os.is_dir follows links, so a junction reads as a directory here. Remove
    // the link alone — a recursion through it deletes the contents of the target.
    if thor_is_link(path) {
        return thor_remove_settled(path)
    }

    handle, open_err := os.open(path)
    if open_err != nil {
        return open_err
    }
    infos, dir_err := os.read_dir(handle, -1, context.allocator)
    _ = os.close(handle) // an open handle blocks the remove of the directory itself
    if dir_err != nil {
        return dir_err
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    for info in infos {
        if err := thor_delete_tree(info.fullpath); err != nil {
            return err
        }
    }
    return thor_remove_settled(path)
}

// The longest a remove waits for a file to settle before it reports the failure.
@(private = "file")
REMOVE_SETTLE_MAX :: 64 * time.Millisecond

// A remove that gives a scanner time to let go. Windows hands a file that was
// just written to the virus scanner, which keeps it open for some milliseconds,
// thus a remove answers Permission_Denied for a file nothing in Thor holds.
// Retried with a growing wait; POSIX unlinks a file that is open, thus it
// removes on the first call.
@(private)
thor_remove_settled :: proc(path: string) -> os.Error {
    err := os.remove(path)
    when ODIN_OS == .Windows {
        for wait := time.Millisecond; err != nil && wait <= REMOVE_SETTLE_MAX; wait *= 2 {
            if !os.exists(path) {
                return nil // something else won the race, and the path is gone either way
            }
            time.sleep(wait)
            err = os.remove(path)
        }
    }
    return err
}

// A rename that gives a scanner time to let go, for the reason thor_remove_settled
// states. A cross-device error is returned at once: no wait changes it.
@(private = "file")
thor_rename_settled :: proc(old_path, new_path: string) -> os.Error {
    err := os.rename(old_path, new_path)
    when ODIN_OS == .Windows {
        for wait := time.Millisecond; err != nil && wait <= REMOVE_SETTLE_MAX; wait *= 2 {
            if thor_is_cross_device_error(err) || !os.exists(old_path) {
                break
            }
            time.sleep(wait)
            err = os.rename(old_path, new_path)
        }
    }
    return err
}

// Copies a file or a whole directory tree to `dst`. Directories recurse; an
// existing destination is left untouched and reported, so a copy can never
// silently overwrite. Runs on the file-op worker, and frees each directory
// listing on the way out, so peak memory follows the tree depth, not its size.
thor_copy_tree :: proc(src, dst: string) -> os.Error {
    if os.exists(dst) {
        return os.General_Error.Exist
    }
    if !os.is_dir(src) {
        return os.copy_file(dst, src)
    }
    // A directory link is skipped, not followed: a copy through it duplicates the
    // tree of the target, and does not stop when the target holds the link.
    if thor_is_link(src) {
        return nil
    }

    if err := os.make_directory(dst); err != nil {
        return err
    }

    handle, open_err := os.open(src)
    if open_err != nil {
        return open_err
    }
    defer os.close(handle)

    infos, dir_err := os.read_dir(handle, -1, context.allocator)
    if dir_err != nil {
        return dir_err
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    for info in infos {
        child_dst, join_err := filepath.join({dst, info.name}, context.allocator)
        if join_err != nil {
            return join_err
        }
        defer delete(child_dst, context.allocator)

        if err := thor_copy_tree(info.fullpath, child_dst); err != nil {
            return err
        }
    }
    return nil
}

// Resource_Op.Create's non-interactive counterpart to thor_prompt_new_file: no
// tab is opened and no confirmation dialog runs — invoking Rename, a Code
// Action or a pushed edit already implied the user's intent.
@(private)
thor_create_resource :: proc(path: string, overwrite, ignore_if_exists: bool) -> (ok: bool, reason: string) {
    if os.exists(path) {
        if ignore_if_exists && !overwrite {
            return true, "" // CreateFileOptions: a no-op, not an error
        }
        if !overwrite {
            return false, "the target already exists"
        }
    }
    if err := os.write_entire_file(path, []byte{}); err != nil {
        return false, "could not create the file"
    }
    return true, ""
}

// Resource_Op.Rename's non-interactive counterpart to thor_confirm_rename:
// same cross-device fallback and open-tab retarget, minus the confirmation
// prompt and the "already exists" refusal when the server asked to overwrite.
@(private)
thor_rename_resource :: proc(thor: ^Thor, old_path, new_path: string, overwrite: bool) -> (ok: bool, reason: string) {
    if thor_same_path(old_path, new_path) {
        return true, ""
    }
    if !overwrite && os.exists(new_path) {
        return false, "the target already exists"
    }
    thor_settle_jobs_under(thor, old_path)
    if err := thor_rename_settled(old_path, new_path); err != nil {
        if !thor_is_cross_device_error(err) {
            return false, "could not rename the file"
        }
        if cerr := thor_copy_tree(old_path, new_path); cerr != nil {
            return false, "could not rename the file"
        }
        if derr := thor_delete_tree(old_path); derr != nil {
            return false, "renamed, but couldn't remove the original"
        }
    }

    thor_retarget_open_file(thor, old_path, new_path)
    return true, ""
}

// Resource_Op.Delete's non-interactive counterpart to thor_confirm_delete:
// synchronous (thor_delete_tree directly), not the async File_Op_Job path —
// a resource op is a handful of small files, not a whole-tree explorer delete.
@(private)
thor_delete_resource :: proc(thor: ^Thor, path: string) -> (ok: bool, reason: string) {
    if !os.exists(path) {
        return false, "the file no longer exists"
    }
    thor_settle_jobs_under(thor, path)
    if _, index := thor_find_open_file(thor, path); index >= 0 {
        thor_close_file(thor, index)
    }
    if err := thor_delete_tree(path); err != nil {
        return false, "could not delete the file"
    }
    return true, ""
}


// Outcome of queueing an import. Already_There is not a failure: the caller
// falls back to opening the path, so a drop onto its own folder still does
// something.
Import_Result :: enum {
    Queued,
    Already_There,
    Failed,
}

// Checks a path dropped from outside the editor against `dst_dir` and queues the
// copy in `entries` for thor_start_file_op. A name collision is reported rather
// than overwritten, on disk or against a copy queued earlier in the same drop.
// Every failure flashes its reason, so no branch leaves the drop looking ignored.
thor_queue_import :: proc(thor: ^Thor, entries: ^[dynamic]File_Op_Entry, src_path, dst_dir: string) -> Import_Result {
    name               := thor_file_base(src_path)
    new_path, join_err := filepath.join({dst_dir, name}, context.temp_allocator)
    if join_err != nil {
        log.warnf("Cannot import %q into %q: %v", src_path, dst_dir, join_err)
        thor_flash_status(thor, fmt.tprintf("Could not copy %s: %v", name, join_err), is_error = true)
        return .Failed
    }
    if thor_same_path(src_path, new_path) {
        return .Already_There
    }

    taken := os.exists(new_path)
    if !taken {
        for entry in entries^ {
            if thor_same_path(entry.dst, new_path) {
                taken = true
                break
            }
        }
    }
    if taken {
        log.warnf("Cannot import %q into %q: already exists", src_path, dst_dir)
        thor_flash_status(thor, fmt.tprintf("%s already exists here", name), is_error = true)
        return .Failed
    }
    // Copying a folder into itself would recurse until the disk gave out.
    if os.is_dir(src_path) && thor_path_within(new_path, src_path) {
        thor_flash_status(thor, "Cannot copy a folder into itself", is_error = true)
        return .Failed
    }

    append(entries, File_Op_Entry{src = strings.clone(src_path), dst = strings.clone(new_path)})
    return .Queued
}

// One image a markdown page names, under its absolute path.
Md_Image :: struct {
    texture: platform.Texture, // owned once `loaded`
    loaded:  bool,
    loading: bool, // a decode job is in flight
    used:    bool, // the page built last names it
}

Md_Image_Job :: struct {
    queue_next: ^Md_Image_Job, // link in Thor.finished_md_images
    owner:      ^Thor,
    allocator:  mem.Allocator,
    worker:     ^thread.Thread,
    path:       string, // owned
    decoded:    platform.Image,
    ok:         bool,
}

MD_IMAGE_JOBS_MAX  :: 4
MD_IMAGE_BYTES_MAX :: 32 << 20

// Starts the decode of one image file for the markdown preview.
thor_md_image_start :: proc(thor: ^Thor, path: string) {
    thor.md_images_running += 1
    job := new(Md_Image_Job)
    job.owner = thor
    job.allocator = context.allocator
    job.path = strings.clone(path)
    thor.inflight_jobs += 1
    job.worker = thread.create_and_start_with_poly_data(job, md_image_worker)
}

@(private = "file")
md_image_worker :: proc(job: ^Md_Image_Job) {
    context.allocator = job.allocator
    defer {
        free_all(context.temp_allocator)
        lockfree.stack_push(&job.owner.finished_md_images, job)
    }

    info, serr := os.stat(job.path, context.temp_allocator)
    if serr != nil || info.type != .Regular || info.size <= 0 || info.size > MD_IMAGE_BYTES_MAX {
        return
    }
    data, err := os.read_entire_file(job.path, context.allocator)
    if err != nil {
        return
    }
    defer delete(data)
    if len(data) == 0 || len(data) > MD_IMAGE_BYTES_MAX {
        return
    }
    job.decoded, job.ok = platform.image_decode(filepath.ext(job.path), data)
}

// Applies a decoded image to the preview that asked for it and lays the page
// out again. A preview that no longer names the image drops the pixels.
@(private = "file")
thor_apply_md_image :: proc(thor: ^Thor, job: ^Md_Image_Job) {
    thread.join(job.worker)
    thread.destroy(job.worker)
    thor.inflight_jobs -= 1
    thor.md_images_running -= 1
    defer {
        platform.image_free(&job.decoded)
        delete(job.path)
        free(job)
    }

    view         := &thor.markdown_view
    image, found := &view.images[job.path]
    if !found {
        return
    }
    image.loading = false
    view.built = false
    if !job.ok {
        log.warnf("Failed to load image %q", job.path)
        return
    }
    // A texture id can be reused, so the draw list alone may not show the new image.
    thor.redraw = true
    texture, uploaded := platform.texture_from_image(job.decoded)
    if !uploaded {
        log.warnf("Failed to upload image %q", job.path)
        return
    }
    platform.texture_set_filter(texture, .Bilinear)
    image.texture = texture
    image.loaded = true
}

// Frees the texture of one markdown image.
thor_md_image_unload :: proc(thor: ^Thor, image: ^Md_Image) {
    if image.loaded {
        render.forget_texture(&thor.backend, image.texture)
        platform.texture_free(image.texture)
    }
    image^ = {}
}
