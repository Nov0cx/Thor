package thor

import "core:os"
import "core:strings"
import "core:testing"

import "../lang"
import "../lang/odin"
import "../setting"
import "../textedit"

// A rename touching a file that is not open is written straight to disk, so the
// buffer undo stack knows nothing about it. Ctrl+Z has to take those files back
// too, or a workspace rename is only half undoable.
@(test)
test_undo_edits_in_closed_files :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_undo.tmp"
    ORIGINAL :: "alpha :: 1\nbeta :: alpha\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    // An undone set moves to the redo slot rather than being dropped, so that
    // side owns the record afterwards.
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    edits                      := []lang.Text_Edit{
        {path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "gamma"},
        {path = PATH, start = 19, end = 24, old_text = "alpha", new_text = "gamma"},
    }
    applied, files, ok, reason := thor_apply_edits(thor, edits, "", 0)
    testing.expectf(t, ok, "apply refused the edits: %s", reason)
    testing.expect_value(t, applied, 2)
    testing.expect_value(t, files, 1)

    renamed, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(renamed), "gamma :: 1\nbeta :: gamma\n")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused a file it had just written")
    restored, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(restored), ORIGINAL)

    // The set is undoable once; a second ctrl+z belongs to the focused buffer.
    testing.expect(t, !thor_undo_last_edits(thor), "the edit set undid twice")
}

// Undo hands the set to the redo slot, so ctrl+shift+z puts a whole rename back
// across the files it touched — including those that were never open.
@(test)
test_redo_edits_in_closed_files :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_redo.tmp"
    ORIGINAL :: "alpha :: 1\nbeta :: alpha\n"
    RENAMED  :: "gamma :: 1\nbeta :: gamma\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    edits            := []lang.Text_Edit{
        {path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "gamma"},
        {path = PATH, start = 19, end = 24, old_text = "alpha", new_text = "gamma"},
    }
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0)
    testing.expectf(t, ok, "apply refused the edits: %s", reason)

    testing.expect(t, thor_undo_last_edits(thor), "undo refused a file it had just written")
    undone, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(undone), ORIGINAL)

    testing.expect(t, thor_redo_last_edits(thor), "redo refused a file it had just restored")
    redone, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(redone), RENAMED)

    // Redo is spent, and the set is undoable again: the two sides hand the one
    // record back and forth.
    testing.expect(t, !thor_redo_last_edits(thor), "the edit set redid twice")
    testing.expect(t, thor_undo_last_edits(thor), "the set is undoable again after a redo")
    again, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(again), ORIGINAL)
}

// The settings own a backend's gate for every key they state, and state nothing
// for the rest — those fall back to the backend's own default. Without a client
// the fallback is fully on, which is what the in-client Odin engine always uses.
@(test)
test_backend_gate_resolves_stated_over_default :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    thor.config.general.language_backends = make(map[string]setting.Backend_Setting)
    defer {
        for key in thor.config.general.language_backends {
            delete(key)
        }
        delete(thor.config.general.language_backends)
    }

    on, features := thor_backend_gate(thor, &thor.config, ODIN_BACKEND_ID)
    testing.expect(t, on, "a backend no layer names must default to on")
    testing.expect_value(t, features, lang.FEATURES_ALL)

    // A layer that names one feature and nothing else: only that key is owned.
    thor.config.general.language_backends[strings.clone(ODIN_BACKEND_ID)] = setting.Backend_Setting{
        enabled = false,
        features = lang.FEATURES_ALL - {.Format},
        features_set = {.Format},
    }
    on, features = thor_backend_gate(thor, &thor.config, ODIN_BACKEND_ID)
    testing.expect(t, on, "an unstated enabled key must not take this struct's own default")
    testing.expect_value(t, features, lang.FEATURES_ALL - {.Format})

    // The same entry, now stating the switch too.
    thor.config.general.language_backends[ODIN_BACKEND_ID] = setting.Backend_Setting{
        enabled = false,
        enabled_set = true,
        features = lang.FEATURES_ALL,
        features_set = {},
    }
    on, features = thor_backend_gate(thor, &thor.config, ODIN_BACKEND_ID)
    testing.expect(t, !on)
    testing.expect_value(t, features, lang.FEATURES_ALL)
}

// A file that changed after the undo is left alone: what redo would write over
// is no longer what the undo put there.
@(test)
test_redo_edits_refuses_changed_file :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_redo_changed.tmp"
    ORIGINAL :: "alpha :: 1\n"
    TOUCHED  :: "something else entirely\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    edits       := []lang.Text_Edit{{path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "gamma"}}
    _, _, ok, _ := thor_apply_edits(thor, edits, "", 0)
    testing.expect(t, ok, "apply refused the edit")
    testing.expect(t, thor_undo_last_edits(thor), "undo refused the file")

    testing.expect(t, os.write_entire_file(PATH, TOUCHED) == nil, "could not touch the test file")
    testing.expect(t, !thor_redo_last_edits(thor), "redo clobbered a file that changed since")

    after, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(after), TOUCHED)
}

// A fresh edit set makes the redo chain moot, the way a buffer edit clears its
// own redo stack.
@(test)
test_new_edit_set_clears_redo :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_redo_cleared.tmp"
    ORIGINAL :: "alpha :: 1\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    first       := []lang.Text_Edit{{path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "gamma"}}
    _, _, ok, _ := thor_apply_edits(thor, first, "", 0)
    testing.expect(t, ok, "apply refused the first edit")
    testing.expect(t, thor_undo_last_edits(thor), "undo refused the file")
    testing.expect_value(t, len(thor.edit_redo), 1)

    second             := []lang.Text_Edit{{path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "delta"}}
    _, _, second_ok, _ := thor_apply_edits(thor, second, "", 0)
    testing.expect(t, second_ok, "apply refused the second edit")
    testing.expect_value(t, len(thor.edit_redo), 0)
    testing.expect(t, !thor_redo_last_edits(thor), "a new edit set left a stale redo behind")
}

// An open buffer rides its own undo entry in both directions, and the recorded
// revision has to follow each move or the next one refuses the set.
@(test)
test_redo_edits_in_an_open_buffer :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer delete(thor.status_message)

    file := new(Open_File)
    file.path = "D:/w/pkg/a.odin"
    file.loaded = true
    textedit.init(&file.state)
    textedit.set_text(&file.state, "alpha :: 1\n")
    file.saved_revision = file.state.revision
    defer {
        textedit.destroy(&file.state)
        free(file)
    }
    append(&thor.open_files, file)

    edits            := []lang.Text_Edit{{path = "D:/w/pkg/a.odin", start = 0, end = 5, old_text = "alpha", new_text = "gamma"}}
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0)
    testing.expectf(t, ok, "apply refused the edits: %s", reason)
    testing.expect_value(t, textedit.text(&file.state), "gamma :: 1\n")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused the buffer")
    testing.expect_value(t, textedit.text(&file.state), "alpha :: 1\n")
    testing.expect_value(t, thor.edit_redo[0].revision, file.state.revision)

    testing.expect(t, thor_redo_last_edits(thor), "redo refused the buffer")
    testing.expect_value(t, textedit.text(&file.state), "gamma :: 1\n")
    testing.expect_value(t, thor.edit_undo[0].revision, file.state.revision)

    // A keystroke of its own moves the buffer past the recorded entry, so the
    // set no longer applies and ctrl+z belongs to the buffer alone.
    textedit.replace_ranges(&file.state, []textedit.Replace{{start = 10, end = 10, text = "x"}})
    testing.expect(t, !thor_undo_last_edits(thor), "the set undid over a buffer that moved on")
}

// Ctrl+z in a buffer outside the set that was typed in since belongs to that
// buffer: the rename stays, and the keystroke is what undo takes back.
@(test)
test_undo_edits_leaves_set_for_other_focused_buffer :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer delete(thor.status_message)

    paths := [2]string{"D:/w/pkg/a.odin", "D:/w/pkg/c.odin"}
    files: [2]^Open_File
    for path, i in paths {
        file := new(Open_File)
        file.path = path
        file.loaded = true
        textedit.init(&file.state)
        textedit.set_text(&file.state, "alpha :: 1\n")
        file.saved_revision = file.state.revision
        files[i] = file
        append(&thor.open_files, file)
    }
    defer for file in files {
        textedit.destroy(&file.state)
        free(file)
    }

    edits            := []lang.Text_Edit{{path = paths[0], start = 0, end = 5, old_text = "alpha", new_text = "gamma"}}
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0)
    testing.expectf(t, ok, "apply refused the edits: %s", reason)

    // C has focus and was typed in after the set landed.
    signal_set(&thor.active_file, 1)
    textedit.replace_ranges(&files[1].state, []textedit.Replace{{start = 0, end = 0, text = "x"}})
    testing.expect(t, !thor_undo_last_edits(thor), "the set undid while another buffer had moved on")
    testing.expect_value(t, textedit.text(&files[0].state), "gamma :: 1\n")

    // Back in A, the set is A's last step and undo takes it back.
    signal_set(&thor.active_file, 0)
    testing.expect(t, thor_undo_last_edits(thor), "undo refused from a buffer in the set")
    testing.expect_value(t, textedit.text(&files[0].state), "alpha :: 1\n")
}

// A file that changed after the edits landed is left alone: the content that
// would be written back is no longer what the edits were computed against.
@(test)
test_undo_edits_refuses_changed_file :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_undo_changed.tmp"
    ORIGINAL :: "alpha :: 1\n"
    EDITED   :: "gamma :: 1\nextra :: 2\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    edits       := []lang.Text_Edit{{path = PATH, start = 0, end = 5, old_text = "alpha", new_text = "gamma"}}
    _, _, ok, _ := thor_apply_edits(thor, edits, "", 0)
    testing.expect(t, ok, "apply refused the edit")

    testing.expect(t, os.write_entire_file(PATH, EDITED) == nil, "could not touch the test file")
    testing.expect(t, !thor_undo_last_edits(thor), "undo clobbered a file that changed since")

    after, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(after), EDITED)
}

// An LSP code action's edit names its file the way the server spells it, which
// need not match the spelling it was opened under. The origin buffer must still
// be recognized as itself — a spelling-only difference used to fall through to
// the "already saved" branch and refuse the edit on an unsaved buffer, exactly
// the state a quick fix is applied from.
@(test)
test_apply_edits_matches_origin_regardless_of_path_spelling :: proc(t: ^testing.T) {
    OPEN_PATH :: "w/pkg/a.odin"
    EDIT_PATH :: "w/./pkg/a.odin"

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer delete(thor.status_message)

    file := new(Open_File)
    file.path = OPEN_PATH
    file.loaded = true
    textedit.init(&file.state)
    textedit.set_text(&file.state, "foo := bar\n")
    file.saved_revision = file.state.revision
    // An unsaved keystroke past what "foo" needs, so the buffer is dirty —
    // the state a quick fix is normally applied from.
    textedit.replace_ranges(&file.state, []textedit.Replace{{start = 11, end = 11, text = "x"}})
    defer {
        textedit.destroy(&file.state)
        free(file)
    }
    append(&thor.open_files, file)

    edits                      := []lang.Text_Edit{{path = EDIT_PATH, start = 0, end = 3, old_text = "foo", new_text = "baz"}}
    applied, files, ok, reason := thor_apply_edits(thor, edits, file.path, file.state.revision)
    testing.expectf(t, ok, "apply refused an edit against its own origin buffer: %s", reason)
    testing.expect_value(t, applied, 1)
    testing.expect_value(t, files, 1)
    testing.expect_value(t, textedit.text(&file.state), "baz := bar\nx")
}

// Resource_Op.Create writes an empty file when nothing is there yet.
@(test)
test_create_resource_writes_empty_file :: proc(t: ^testing.T) {
    PATH :: "thor_create_resource.tmp"
    defer thor_remove_settled(PATH)

    ok, reason := thor_create_resource(PATH, false, false)
    testing.expectf(t, ok, "create refused an empty target: %s", reason)
    data, err := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect(t, err == nil, "the file was never written")
    testing.expect_value(t, string(data), "")
}

// CreateFileOptions.ignoreIfExists: an existing target is left untouched, not
// truncated, and the op still reports success.
@(test)
test_create_resource_ignore_if_exists_leaves_content :: proc(t: ^testing.T) {
    PATH :: "thor_create_resource_ignore.tmp"
    testing.expect(t, os.write_entire_file(PATH, "kept") == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    ok, _ := thor_create_resource(PATH, false, true)
    testing.expect(t, ok, "ignore_if_exists must not refuse an existing target")
    data, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(data), "kept")
}

// Neither overwrite nor ignoreIfExists set: an existing target refuses the op.
@(test)
test_create_resource_refuses_existing_target :: proc(t: ^testing.T) {
    PATH :: "thor_create_resource_refuse.tmp"
    testing.expect(t, os.write_entire_file(PATH, "kept") == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    ok, _ := thor_create_resource(PATH, false, false)
    testing.expect(t, !ok, "create must refuse an existing target with no option set")
    data, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(data), "kept")
}

// Resource_Op.Delete removes the file; a target that no longer exists refuses
// rather than silently succeeding.
@(test)
test_delete_resource :: proc(t: ^testing.T) {
    PATH :: "thor_delete_resource.tmp"
    testing.expect(t, os.write_entire_file(PATH, "x") == nil, "could not create test file")

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)

    ok, reason := thor_delete_resource(thor, PATH)
    testing.expectf(t, ok, "delete refused an existing file: %s", reason)
    testing.expect(t, !os.exists(PATH), "the file was not removed")

    ok2, _ := thor_delete_resource(thor, PATH)
    testing.expect(t, !ok2, "delete must refuse a target that no longer exists")
}

// A WorkspaceEdit that deletes an open file with unsaved changes is refused whole:
// the undo record holds only the disk bytes, so the buffer text would be lost.
@(test)
test_delete_refuses_dirty_open_file :: proc(t: ^testing.T) {
    PATH :: "thor_delete_dirty.tmp"
    testing.expect(t, os.write_entire_file(PATH, "alpha :: 1\n") == nil, "could not create test file")
    defer os.remove(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)

    file := new(Open_File)
    file.path = PATH
    file.loaded = true
    textedit.init(&file.state)
    textedit.set_text(&file.state, "alpha :: 1\n")
    file.saved_revision = file.state.revision
    defer {
        textedit.destroy(&file.state)
        free(file)
    }
    append(&thor.open_files, file)
    textedit.replace_ranges(&file.state, []textedit.Replace{{start = 0, end = 0, text = "// unsaved\n"}})

    ops               := []lang.Resource_Op{{kind = .Delete, path = PATH}}
    applied, _, ok, _ := thor_apply_edits(thor, nil, "", 0, ops)
    testing.expect(t, !ok, "the delete went through over unsaved work")
    testing.expect_value(t, applied, 0)
    testing.expect(t, os.exists(PATH), "the file was removed")
    testing.expect_value(t, len(thor.open_files), 1)
    testing.expect_value(t, len(thor.edit_undo), 0)
}

// Resource_Op.Rename moves the file on disk and retargets any open tab that
// pointed at the old path, the same way thor_confirm_rename does.
@(test)
test_rename_resource_moves_file_and_retargets_tab :: proc(t: ^testing.T) {
    OLD :: "thor_rename_resource_old.tmp"
    NEW :: "thor_rename_resource_new.tmp"
    testing.expect(t, os.write_entire_file(OLD, "x") == nil, "could not create test file")
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)

    file := new(Open_File)
    file.path = strings.clone(OLD) // owned, matching a real Open_File's contract
    file.name = OLD
    file.loaded = true
    defer {
        delete(file.path)
        delete(file.tab_label)
        free(file)
    }
    append(&thor.open_files, file)

    ok, reason := thor_rename_resource(thor, OLD, NEW, false)
    testing.expectf(t, ok, "rename refused: %s", reason)
    testing.expect(t, !os.exists(OLD), "the old path still exists")
    testing.expect(t, os.exists(NEW), "the new path was never written")
    testing.expect(t, thor_same_path(file.path, NEW), "the open tab was not retargeted")
}

// A backend that claims one bare file name and one extension, for the routing
// key below.
@(private = "file")
key_handles :: proc(data: rawptr, ext: string) -> bool {
    return ext == "Makefile" || ext == ".key"
}

@(private = "file")
key_resolve :: proc(data: rawptr, req: ^lang.Request, res: ^lang.Result) {}

// A file whose name a backend claims routes by that name; everything else routes
// by its extension, so a claimed basename is the only thing that displaces one.
@(test)
test_lang_key_prefers_a_claimed_file_name :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    lang.manager_init(&thor.lang_manager)
    defer lang.manager_destroy(&thor.lang_manager)
    lang.manager_register(&thor.lang_manager, lang.Backend{name = "key-probe", handles = key_handles, resolve = key_resolve})

    testing.expect_value(t, thor_lang_key(thor, "src/Makefile"), "Makefile")
    testing.expect_value(t, thor_lang_key(thor, "src/main.key"), ".key")
    // Claimed by nobody: the extension answers, and an extensionless name that
    // no backend names still reads as "".
    testing.expect_value(t, thor_lang_key(thor, "src/notes.txt"), ".txt")
    testing.expect_value(t, thor_lang_key(thor, "src/LICENSE"), "")
}

// A WorkspaceEdit's resource operations join the same Ctrl+Z record its text
// edits do, so a refactor that made, moved and removed files is taken back whole
// and put back again.
@(test)
test_undo_and_redo_resource_ops :: proc(t: ^testing.T) {
    MADE :: "thor_resource_made.tmp"
    OLD  :: "thor_resource_old.tmp"
    NEW  :: "thor_resource_new.tmp"
    GONE :: "thor_resource_gone.tmp"

    testing.expect(t, os.write_entire_file(OLD, "moved") == nil, "could not create test file")
    testing.expect(t, os.write_entire_file(GONE, "removed") == nil, "could not create test file")
    defer thor_remove_settled(MADE)
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)
    defer thor_remove_settled(GONE)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    ops              := []lang.Resource_Op{{kind = .Create, path = MADE}, {kind = .Rename, path = OLD, new_path = NEW}, {kind = .Delete, path = GONE}}
    _, _, ok, reason := thor_apply_edits(thor, nil, "", 0, ops)
    testing.expectf(t, ok, "apply refused the resource ops: %s", reason)
    testing.expect(t, os.exists(MADE), "Create never wrote its file")
    testing.expect(t, os.exists(NEW) && !os.exists(OLD), "Rename never moved its file")
    testing.expect(t, !os.exists(GONE), "Delete never removed its file")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused the set it had just applied")
    testing.expect(t, !os.exists(MADE), "undo left the created file behind")
    testing.expect(t, os.exists(OLD) && !os.exists(NEW), "undo did not move the file back")
    restored, rerr := os.read_entire_file(GONE, context.temp_allocator)
    testing.expect(t, rerr == nil, "undo did not put the deleted file back")
    testing.expect_value(t, string(restored), "removed")

    testing.expect(t, thor_redo_last_edits(thor), "redo refused the set it had just reversed")
    testing.expect(t, os.exists(MADE), "redo did not make the file again")
    testing.expect(t, os.exists(NEW) && !os.exists(OLD), "redo did not move the file again")
    testing.expect(t, !os.exists(GONE), "redo did not remove the file again")
}

// Resource operations with a `seq` run in that order: a delete followed by a
// create of the same path leaves the new, empty file.
@(test)
test_resource_ops_run_in_sequence_order :: proc(t: ^testing.T) {
    SAME :: "thor_resource_seq.tmp"

    testing.expect(t, os.write_entire_file(SAME, "old") == nil, "could not create test file")
    defer thor_remove_settled(SAME)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    ops              := []lang.Resource_Op{{seq = 0, kind = .Delete, path = SAME}, {seq = 1, kind = .Create, path = SAME}}
    _, _, ok, reason := thor_apply_edits(thor, nil, "", 0, ops)
    testing.expectf(t, ok, "apply refused the resource ops: %s", reason)
    data, rerr := os.read_entire_file(SAME, context.temp_allocator)
    testing.expect(t, rerr == nil, "the created file is missing")
    testing.expect_value(t, string(data), "")
}

// A delete whose target is a directory cannot be put back from a string, so the
// set is applied with no record at all rather than one that half reverses.
@(test)
test_resource_op_on_a_directory_is_not_undoable :: proc(t: ^testing.T) {
    DIR :: "thor_resource_dir.tmp"
    testing.expect(t, os.make_directory(DIR) == nil, "could not create test directory")
    defer thor_remove_settled(DIR)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    ops              := []lang.Resource_Op{{kind = .Delete, path = DIR}}
    _, _, ok, reason := thor_apply_edits(thor, nil, "", 0, ops)
    testing.expectf(t, ok, "apply refused a directory delete: %s", reason)
    testing.expect(t, !os.exists(DIR), "the directory was not removed")
    testing.expect(t, !thor_undo_last_edits(thor), "an unreversible set must leave nothing to undo")
}

// The record follows a rename, so undoing one that moved an open file takes the
// tab back to the old path with it.
@(test)
test_undo_rename_retargets_the_open_tab :: proc(t: ^testing.T) {
    OLD :: "thor_resource_tab_old.tmp"
    NEW :: "thor_resource_tab_new.tmp"
    testing.expect(t, os.write_entire_file(OLD, "x") == nil, "could not create test file")
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    file := new(Open_File)
    file.path = strings.clone(OLD)
    file.name = OLD
    file.loaded = true
    defer {
        delete(file.path)
        delete(file.tab_label)
        free(file)
    }
    append(&thor.open_files, file)

    ops         := []lang.Resource_Op{{kind = .Rename, path = OLD, new_path = NEW}}
    _, _, ok, _ := thor_apply_edits(thor, nil, "", 0, ops)
    testing.expect(t, ok, "apply refused the rename")
    testing.expect(t, thor_same_path(file.path, NEW), "the tab did not follow the rename")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused the rename it had just applied")
    testing.expect(t, thor_same_path(file.path, OLD), "the tab did not follow the undo")
}

// A rename target that already exists refuses the op unless the server asked
// to overwrite it.
@(test)
test_rename_resource_refuses_existing_target :: proc(t: ^testing.T) {
    OLD :: "thor_rename_resource_refuse_old.tmp"
    NEW :: "thor_rename_resource_refuse_new.tmp"
    testing.expect(t, os.write_entire_file(OLD, "x") == nil, "could not create test file")
    testing.expect(t, os.write_entire_file(NEW, "y") == nil, "could not create test file")
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)

    ok, _ := thor_rename_resource(thor, OLD, NEW, false)
    testing.expect(t, !ok, "rename must refuse an existing target with no overwrite")
    testing.expect(t, os.exists(OLD), "the old file must be left alone on refusal")
}

// The indicator waits out LANG_BUSY_DELAY_SECS of unbroken work: a request
// answered in a few frames must never flash it, and a break resets the wait.
@(test)
test_lang_busy_needs_a_sustained_stretch :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)

    thor_lang_busy_update(thor, {.Completion}, 1.0)
    testing.expect(t, !thor.lang_busy_shown, "the indicator should not show the instant work starts")

    thor_lang_busy_update(thor, {.Completion}, 1.0 + LANG_BUSY_DELAY_SECS)
    testing.expect(t, thor.lang_busy_shown, "the indicator should show once the delay elapses")

    // Idle clears it, and the next stretch is timed from its own start.
    thor_lang_busy_update(thor, {}, 2.0)
    testing.expect(t, !thor.lang_busy_shown, "an idle manager should clear the indicator")

    thor_lang_busy_update(thor, {.Semantic_Tokens}, 3.0)
    testing.expect(t, !thor.lang_busy_shown, "a fresh stretch should restart the delay")
}

// The label names the most user-visible kind in flight, not whatever the
// passes that run while typing happen to be doing alongside it.
@(test)
test_lang_busy_label_prefers_the_visible_kind :: proc(t: ^testing.T) {
    testing.expect_value(t, thor_lang_busy_label({.Semantic_Tokens}), "Analyzing...")
    testing.expect_value(t, thor_lang_busy_label({.Semantic_Tokens, .Diagnostics}), "Checking...")
    testing.expect_value(t, thor_lang_busy_label({.Semantic_Tokens, .References}), "Finding references...")
    testing.expect_value(t, thor_lang_busy_label({.Completion, .Hover}), "Resolving...")
}

// The file_targets setting reaches the engine at the head of the frame after a reload. A file whose target
// moved is asked about again: a check is queued, the tokens and hints go stale, and a classification in
// flight for the old target is dropped. A file whose target stayed keeps what it has.
@(test)
test_file_targets_apply_and_refresh :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    lang.manager_init(&thor.lang_manager)
    thor.odin_engine = odin.engine_create()
    lang.manager_register(&thor.lang_manager, odin.engine_backend(thor.odin_engine))
    thor.config.general.file_targets = make(map[string]string)
    defer {
        for file in thor.open_files {
            thor_free_open_file(file)
        }
        delete(thor.open_files)
        lang.manager_destroy(&thor.lang_manager)
        delete(thor.config.general.file_targets)
    }
    thor.workspace_dir = "thor_file_target_ws.tmp"

    open :: proc(thor: ^Thor, path: string) -> ^Open_File {
        file := new(Open_File)
        file.path = strings.clone(path)
        file.name = file.path
        textedit.init(&file.state)
        textedit.set_text(&file.state, "package demo\n")
        file.loaded = true
        file.semantic_ready = true
        file.inlay_ready = true
        file.syntax_ready = true
        file.highlighted = true
        append(&thor.open_files, file)
        return file
    }
    a := open(thor, "thor_file_target_ws.tmp/src/a.odin")
    b := open(thor, "thor_file_target_ws.tmp/src/b.odin")

    triple, own := thor_file_build_target(thor, a)
    testing.expect(t, triple != "" && !own)
    thor.semantic_request_id = lang.manager_request_debounced(&thor.lang_manager, .Semantic_Tokens, a.path, ".odin", "package demo\n", 0, a.state.revision, "")
    testing.expect(t, thor.semantic_request_id != 0)

    thor.config.general.file_targets["src/a.odin"] = "freestanding_wasm32"
    thor_poll_file_targets(thor)
    _, own = thor_file_build_target(thor, a)
    testing.expect(t, !own, "nothing applies until a reload asks for it")

    thor.file_targets_pending = true
    thor_poll_file_targets(thor)
    testing.expect(t, !thor.file_targets_pending)
    triple, own = thor_file_build_target(thor, a)
    testing.expect_value(t, triple, "freestanding_wasm32")
    testing.expect(t, own)
    testing.expect(t, !a.semantic_ready && !a.inlay_ready && !a.syntax_ready && !a.highlighted)
    testing.expect(t, lang.manager_debounce_pending(&thor.lang_manager, .Diagnostics), "a check is queued")
    testing.expect(t, !lang.manager_has_request(&thor.lang_manager, thor.semantic_request_id), "the old classification is dropped")
    testing.expect(t, b.semantic_ready && b.inlay_ready && b.syntax_ready && b.highlighted, "a file whose target stayed keeps its answers")
    _, own = thor_file_build_target(thor, b)
    testing.expect(t, !own)

    // A target the compiler does not know takes the workspace default.
    thor.config.general.file_targets["src/a.odin"] = "plan9_amd64"
    thor.file_targets_pending = true
    thor_poll_file_targets(thor)
    _, own = thor_file_build_target(thor, a)
    testing.expect(t, !own)

    // A file that opens takes its target before its first request.
    thor.config.general.file_targets["src/c.odin"] = "linux_arm64"
    c := open(thor, "thor_file_target_ws.tmp/src/c.odin")
    thor_apply_file_target(thor, c)
    triple, own = thor_file_build_target(thor, c)
    testing.expect_value(t, triple, "linux_arm64")
    testing.expect(t, own)
    testing.expect(t, c.semantic_ready, "an open asks nothing again")
}

// Nested call rewrites give edits that overlap; the batch is refused before any file is written.
@(test)
test_apply_edits_refuses_overlap :: proc(t: ^testing.T) {
    PATH     :: "thor_edit_overlap.tmp"
    ORIGINAL :: "add(add(1, 2), 3)\n"

    testing.expect(t, os.write_entire_file(PATH, ORIGINAL) == nil, "could not create test file")
    defer thor_remove_settled(PATH)

    thor := new(Thor)
    defer free(thor)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    edits            := []lang.Text_Edit{
        {path = PATH, start = 4, end = 13, old_text = ORIGINAL[4:13], new_text = "x"},
        {path = PATH, start = 4, end = 16, old_text = ORIGINAL[4:16], new_text = "y"},
    }
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0)
    testing.expect(t, !ok, "overlapping edits were applied")
    testing.expect_value(t, reason, "the edits overlap")

    kept, _ := os.read_entire_file(PATH, context.temp_allocator)
    testing.expect_value(t, string(kept), ORIGINAL)
}

@(test)
test_md_image_path_safe :: proc(t: ^testing.T) {
    testing.expect(t, !thor_md_image_path_safe(""), "empty")
    testing.expect(t, !thor_md_image_path_safe(`\\host\share\a.png`), "UNC")
    testing.expect(t, !thor_md_image_path_safe("//host/share/a.png"), "UNC slashes")
    testing.expect(t, !thor_md_image_path_safe("/dev/zero"), "device")
    testing.expect(t, thor_md_image_path_safe("docs/a.png"), "plain relative path")
}

// A set that creates, edits and renames the same file is checked against what its
// own steps leave, so it undoes and redoes whole; a file changed since is refused.
@(test)
test_undo_and_redo_create_edit_rename_of_one_file :: proc(t: ^testing.T) {
    MADE  :: "thor_chain_made.tmp"
    MOVED :: "thor_chain_moved.tmp"
    OLD   :: "thor_chain_old.tmp"
    NEW   :: "thor_chain_new.tmp"

    testing.expect(t, os.write_entire_file(OLD, "one two") == nil, "could not create test file")
    defer thor_remove_settled(MADE)
    defer thor_remove_settled(MOVED)
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    ops              := []lang.Resource_Op{
        {seq = 0, kind = .Create, path = MADE},
        {seq = 2, kind = .Rename, path = MADE, new_path = MOVED},
        {seq = 4, kind = .Rename, path = OLD, new_path = NEW},
    }
    edits            := []lang.Text_Edit{{seq = 1, path = MADE, new_text = "made"}, {seq = 3, path = OLD, end = 3, old_text = "one", new_text = "1"}}
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0, ops)
    testing.expectf(t, ok, "apply refused the set: %s", reason)
    thor_expect_file(t, MOVED, "made")
    thor_expect_file(t, NEW, "1 two")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused the set it had just applied")
    testing.expect(t, !os.exists(MADE) && !os.exists(MOVED), "undo left the created file behind")
    testing.expect(t, !os.exists(NEW), "undo left the renamed file behind")
    thor_expect_file(t, OLD, "one two")

    testing.expect(t, thor_redo_last_edits(thor), "redo refused the set it had just reversed")
    thor_expect_file(t, MOVED, "made")
    thor_expect_file(t, NEW, "1 two")

    testing.expect(t, os.write_entire_file(NEW, "changed") == nil, "could not change test file")
    testing.expect(t, !thor_undo_last_edits(thor), "undo clobbered a renamed file that changed since")
    thor_expect_file(t, NEW, "changed")
    thor_expect_file(t, MOVED, "made")
}

// An open buffer that the set edits and then renames undoes and redoes, and
// an edit after the set refuses the undo.
@(test)
test_undo_and_redo_edit_and_rename_of_an_open_file :: proc(t: ^testing.T) {
    OLD :: "thor_chain_open_old.tmp"
    NEW :: "thor_chain_open_new.tmp"
    testing.expect(t, os.write_entire_file(OLD, "one two") == nil, "could not create test file")
    defer thor_remove_settled(OLD)
    defer thor_remove_settled(NEW)

    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    file := new(Open_File)
    file.path = strings.clone(OLD)
    file.name = OLD
    file.loaded = true
    textedit.init(&file.state)
    textedit.set_text(&file.state, "one two")
    file.saved_revision = file.state.revision
    defer {
        textedit.destroy(&file.state)
        delete(file.path)
        delete(file.tab_label)
        free(file)
    }
    append(&thor.open_files, file)

    ops              := []lang.Resource_Op{{seq = 2, kind = .Rename, path = OLD, new_path = NEW}}
    edits            := []lang.Text_Edit{{seq = 1, path = OLD, end = 3, old_text = "one", new_text = "1"}}
    _, _, ok, reason := thor_apply_edits(thor, edits, "", 0, ops)
    testing.expectf(t, ok, "apply refused the set: %s", reason)
    testing.expect_value(t, textedit.text(&file.state), "1 two")

    testing.expect(t, thor_undo_last_edits(thor), "undo refused the set it had just applied")
    testing.expect_value(t, textedit.text(&file.state), "one two")
    testing.expect(t, thor_same_path(file.path, OLD), "the tab did not follow the undo")

    testing.expect(t, thor_redo_last_edits(thor), "redo refused the set it had just reversed")
    testing.expect_value(t, textedit.text(&file.state), "1 two")
    testing.expect(t, thor_same_path(file.path, NEW), "the tab did not follow the redo")

    textedit.insert_text(&file.state, "x")
    testing.expect(t, !thor_undo_last_edits(thor), "the set undid over a buffer that moved on")
}

@(private = "file")
thor_expect_file :: proc(t: ^testing.T, path, want: string, loc := #caller_location) {
    data, err := os.read_entire_file(path, context.temp_allocator)
    testing.expectf(t, err == nil, "%s is missing", path, loc = loc)
    testing.expect_value(t, string(data), want, loc = loc)
}

// An undo that a write stops keeps its error on the status bar and leaves no redo.
@(test)
test_incomplete_undo_keeps_its_message :: proc(t: ^testing.T) {
    thor := new(Thor)
    defer free(thor)
    thor.open_files = make([dynamic]^Open_File)
    defer delete(thor.open_files)
    defer thor_clear_edit_undo(thor)
    defer thor_clear_edit_redo(thor)
    defer delete(thor.status_message)

    // The parent folder of the deleted file is gone, so it cannot be written back.
    append(&thor.edit_undo, Edit_Undo_File{kind = .Deleted, path = strings.clone("thor_undo_no_such_dir/a.tmp"), before = strings.clone("x")})
    testing.expect(t, thor_undo_last_edits(thor), "undo refused the set")
    testing.expect(t, strings.has_prefix(thor.status_message, "Undo incomplete"), thor.status_message)
    testing.expect_value(t, len(thor.edit_redo), 0)
}
