package thor

import "core:path/filepath"
import "core:strings"

import "../editview"
import "../lang"
import "../textedit"
// Compiler diagnostics, editor side. The check itself lives behind the language
// seam — `lang/odin/check.odin` runs `odin check` on a pool worker and answers a
// lang.Diagnostic_Report like any other request — so what is left here is only
// what needs the live buffers: mapping the compiler's line:col onto piece-table
// byte ranges, and retiring the squiggles of files the new report no longer
// flags. A language whose backend does not check simply answers nothing.

// Queues a check for `file`'s package after a save. The manager debounces it, so
// a burst — save-all across a package, or an autosave landing behind an explicit
// save — costs one compiler run instead of one per file, and cancels any check
// already running for an older revision.
thor_request_diagnostics :: proc(thor: ^Thor, file: ^Open_File) {
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_supports(&thor.lang_manager, ext) {
        return
    }
    lang.manager_request_debounced(
        &thor.lang_manager,
        .Diagnostics,
        file.path,
        ext,
        // A compiler reads the package off disk, which the save just updated, but a
        // server is told the buffer: it answers against the text the client gave it,
        // and a request that carried none would name the empty file.
        textedit.text(&file.state),
        0,
        file.state.revision,
        thor.workspace_dir,
        delay = lang.DEBOUNCE_CHECK,
    )
}

// Applies a finished report: clears the checked scope's open files, then maps
// each diagnostic onto the buffer it belongs to.
thor_apply_diagnostics :: proc(thor: ^Thor, res: ^lang.Result) {
    if !res.ok {
        return
    }
    // Each related report is applied as a result of its own; it shares the memory the result owns.
    for related in res.related {
        part := lang.Result{kind = res.kind, ok = true, revision = related.revision, report = related.report}
        thor_apply_diagnostics(thor, &part)
    }
    // Clear first, so a file whose errors were fixed — and which therefore
    // dropped out of the report entirely — loses its squiggles. Files outside
    // the checked scope keep theirs, and so does one the report has already
    // fallen behind: a save-then-keep-typing can land this report after a
    // newer edit, and clearing it would show a false all-clear until the
    // already-queued next check catches up.
    // Only the reporting source's items are replaced; another producer's stay.
    source := thor_diagnostic_source(thor, res.report.source)
    for file in thor.open_files {
        if file.loaded && !file.closed && scope_covers(file.path, res.report.scope) && report_matches_file(file, res.revision) {
            thor_clear_file_diagnostics(file, source)
        }
    }
    thor_package_problems_store(thor, res)
    for d in res.report.items {
        thor_apply_diagnostic(thor, d, res.revision, source)
    }
    for file in thor.open_files {
        if file.loaded && !file.closed {
            thor_merge_file_diagnostics(file)
        }
    }
}

// True when `revision` (the report's) still describes `file`'s buffer: either it
// is the exact revision the producer measured (a server checking the text the
// editor sent it), or the buffer still matches disk (a compiler checking the
// file). Neither holding means an edit has moved on since, and a re-check
// follows it.
@(private = "file")
report_matches_file :: proc(file: ^Open_File, revision: u64) -> bool {
    return revision == file.state.revision || file.state.revision == file.saved_revision
}

// Every source, for thor_clear_file_diagnostics.
ALL_SOURCES :: -1

// Frees a file's diagnostics of `source` (every one with ALL_SOURCES) and their owned messages.
thor_clear_file_diagnostics :: proc(file: ^Open_File, source := ALL_SOURCES) {
    kept := 0
    for d in file.diagnostics {
        if source != ALL_SOURCES && d.source != source {
            file.diagnostics[kept] = d
            kept += 1
            continue
        }
        delete(d.message)
    }
    resize(&file.diagnostics, kept)
    thor_merge_file_diagnostics(file)
}

// Adds one diagnostic to its matching open file, converting line:col to a byte
// range against the live buffer. `revision` is the report's, i.e. the buffer
// state its producer measured.
@(private = "file")
thor_apply_diagnostic :: proc(thor: ^Thor, d: lang.Diagnostic, revision: u64, source: int) {
    file, _ := thor_find_open_file(thor, d.path)
    if file == nil || !file.loaded {
        return
    }
    // A package check reports many files under one revision, so the disk test
    // in report_matches_file is what keeps the files other than the saved one.
    if !report_matches_file(file, revision) {
        return
    }
    item := editor_diagnostic(file, d)
    item.source = source
    append(&file.diagnostics, item)
    file.diagnostics_revision = file.state.revision
}

// `d` mapped onto `file`'s live buffer, with its message cloned.
@(private = "file")
editor_diagnostic :: proc(file: ^Open_File, d: lang.Diagnostic) -> editview.Diagnostic {
    text  := textedit.text(&file.state)
    line0 := d.line - 1
    start := textedit.state_line_start(&file.state, line0) + (d.col - 1)
    start = clamp(start, 0, len(text))
    return editview.Diagnostic{
        start = start,
        end = diagnostic_token_end(text, start),
        line = line0,
        severity = editor_severity(d.severity),
        message = strings.clone(d.message),
        code = d.code,
        lint = d.lint,
    }
}

// Queues a live syntax check of the file a pane shows. Called every frame; one
// request at a time for every file, and none while the file's errors are current.
thor_request_pane_syntax_diagnostics :: proc(thor: ^Thor, pane: int) {
    if thor.syntax_request_id != 0 {
        return
    }
    index := thor.pane_file[pane]
    if index < 0 || index >= len(thor.open_files) {
        return
    }
    file := thor.open_files[index]
    if !file.loaded || (file.syntax_ready && file.syntax_revision == file.state.revision) || thor_big_file(file) {
        return
    }
    ext := thor_lang_key(thor, file.name)
    if !lang.manager_allows(&thor.lang_manager, ext, .Syntax_Diagnostics) {
        return
    }
    thor.syntax_request_id = lang.manager_request_debounced(
        &thor.lang_manager,
        .Syntax_Diagnostics,
        file.path,
        ext,
        textedit.text(&file.state),
        0,
        file.state.revision,
        thor.workspace_dir,
        delay = lang.DEBOUNCE_HOVER,
    )
}

// Stores a live syntax check on its file. A result for an older revision is
// dropped; the next frame asks again for the current one.
thor_apply_syntax_diagnostics :: proc(thor: ^Thor, res: ^lang.Result) {
    if res.id != thor.syntax_request_id {
        return
    }
    thor.syntax_request_id = 0
    if !res.ok {
        return
    }
    file, _ := thor_find_open_file(thor, res.report.scope)
    if file == nil || !file.loaded || res.revision != file.state.revision {
        return
    }
    thor_clear_file_syntax_diagnostics(file)
    for d in res.report.items {
        if thor_same_path(d.path, res.report.scope) {
            append(&file.syntax_diagnostics, editor_diagnostic(file, d))
        }
    }
    file.syntax_revision = res.revision
    file.syntax_ready = true
    thor_merge_file_diagnostics(file)
    if res.report.package_wide {
        thor_apply_package_syntax_diagnostics(thor, file, res)
    }
}

// Stores the items of a package-wide live check on the other open, unmodified files the report
// covers; the report is read from disk, so a modified buffer keeps its own check.
@(private = "file")
thor_apply_package_syntax_diagnostics :: proc(thor: ^Thor, primary: ^Open_File, res: ^lang.Result) {
    for other in thor.open_files {
        if other == primary || other.closed || !other.loaded || thor_file_dirty(other) {
            continue
        }
        if !thor_report_covers(&res.report, other.path) {
            continue
        }
        thor_clear_file_syntax_diagnostics(other)
        for d in res.report.items {
            if thor_same_path(d.path, other.path) {
                append(&other.syntax_diagnostics, editor_diagnostic(other, d))
            }
        }
        other.syntax_revision = other.state.revision
        other.syntax_ready = true
        thor_merge_file_diagnostics(other)
    }
}

// True when a package-wide report checked the file `path`.
@(private = "file")
thor_report_covers :: proc(report: ^lang.Diagnostic_Report, path: string) -> bool {
    for covered in report.covered {
        if thor_same_path(covered, path) {
            return true
        }
    }
    return false
}

// Frees a file's live syntax errors and marks them stale.
thor_clear_file_syntax_diagnostics :: proc(file: ^Open_File) {
    for d in file.syntax_diagnostics {
        delete(d.message)
    }
    clear(&file.syntax_diagnostics)
    file.syntax_revision = 0
    file.syntax_ready = false
    thor_merge_file_diagnostics(file)
}

// Rebuilds `merged_diagnostics`: the compiler's items and the lint items of the live check,
// empty when the live check has none.
@(private = "file")
thor_merge_file_diagnostics :: proc(file: ^Open_File) {
    file.diagnostics_epoch += 1
    clear(&file.merged_diagnostics)
    lints := 0
    for d in file.syntax_diagnostics {
        if d.lint {
            lints += 1
        }
    }
    if lints == 0 {
        return
    }
    reserve(&file.merged_diagnostics, len(file.diagnostics) + lints)
    append(&file.merged_diagnostics, ..file.diagnostics[:])
    for d in file.syntax_diagnostics {
        if d.lint {
            append(&file.merged_diagnostics, d)
        }
    }
}

// The diagnostics to show for `file` at its current revision: the compiler's
// when current, with the live lint items when those are current too, else the
// live diagnostics, else none; the plugin lint items of the revision join each.
thor_file_live_diagnostics :: proc(file: ^Open_File) -> []editview.Diagnostic {
    return thor_with_plugin_lints(file, thor_file_base_diagnostics(file))
}

@(private = "file")
thor_file_base_diagnostics :: proc(file: ^Open_File) -> []editview.Diagnostic {
    if !file.loaded {
        return nil
    }
    live := file.syntax_ready && file.syntax_revision == file.state.revision
    if file.diagnostics_revision == file.state.revision {
        if live && len(file.merged_diagnostics) > 0 {
            return file.merged_diagnostics[:]
        }
        return file.diagnostics[:]
    }
    if file.syntax_ready && file.syntax_revision == file.state.revision {
        return file.syntax_diagnostics[:]
    }
    return nil
}

// The seam's severity as the editor's. Both carry the same levels; the split
// is what keeps the language layer free of widget types.
editor_severity :: proc(severity: lang.Diagnostic_Severity) -> editview.Diagnostic_Severity {
    switch severity {
    case .Error:
        return .Error
    case .Warning:
        return .Warning
    case .Information:
        return .Information
    case .Hint:
        return .Hint
    }
    return .Error
}

// End of the token to underline from `start`: the run of identifier characters,
// or a short fixed span (bounded to the line) when the caret is not on one, so a
// point diagnostic still shows something.
@(private)
diagnostic_token_end :: proc(text: string, start: int) -> int {
    end := start
    for end < len(text) {
        c := text[end]
        if c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
            end += 1
        } else {
            break
        }
    }
    if end == start {
        for end < len(text) && end < start + 6 && text[end] != '\n' && text[end] != '\r' {
            end += 1
        }
        end = max(end, min(start + 1, len(text)))
    }
    return end
}

// True when a report's `scope` covers `path`: the scope names that file, or the
// directory it sits directly in. A compiler checks a package and answers a
// directory; a language server checks one buffer and answers its path. Both are
// absolute, but they reach here from different producers, so each is cleaned
// before the compare, which also tolerates a trailing separator.
@(private)
scope_covers :: proc(path, scope: string) -> bool {
    if scope == "" {
        return false
    }
    if thor_same_path(path, scope) {
        return true
    }
    return thor_same_path(filepath.dir(path), strings.trim_right(scope, "/\\"))
}
