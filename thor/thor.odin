package thor

import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../editview"
import "../font"
import "../lang"
import "../lang/lsp"
import "../lang/odin"
import "../lockfree"
import "../platform"
import "../plugin"
import "../prof"
import "../render"
import "../setting"
import "../shell"
import "../theme"
import "../update"
import ui "../vendor/loom/loom"
import "../watch"
// A window creation slower than this is a machine fault, not normal work, and
// gets an explanation in the log.
SLOW_WINDOW_WARN_SECS :: 2.0

Thor :: struct {
    ui_context:                    ui.Context,
    backend:                       render.Backend,
    // The editor panes, all MAX_PANES of them; the layout shows the first few.
    // Owned here: undo history and cursors outlive any one frame's tree.
    editors:                       [MAX_PANES]editview.Editor,
    // Font handles the views style with.
    font_ui:                       ui.Font,
    font_mono:                     ui.Font,
    font_icons:                    ui.Font,
    // Which overlay is up. Only one modal shows at a time; the palette and the
    // find bar sit above whatever else is open.
    settings_open:                 bool,
    // The settings modal's own rows, categories and capture; see settings_view.odin.
    settings:                      Settings_State,
    git_open:                      bool,
    problems_open:                 bool,
    problems:                      Problems_View, // see problems.odin
    undo_open:                     bool,
    undo_view:                     Undo_View,                // see undo_history.odin
    package_problems:              [dynamic]Package_Problem, // owned; diagnostics of files that are not open
    // Owned; the report sources seen this session. Index + 1 is a diagnostic's `source`.
    diagnostic_sources:            [dynamic]string,
    // The git modal's own lists, diff and commit box; see git_view.odin.
    git:                           Git_View,
    theme_editor_open:             bool,
    // The theme window's own rows and fold state; see theme_editor.odin.
    theme_editor:                  Theme_Editor,
    color_picker_open:             bool,
    // The color picker's HSV state and hex field; see color_picker.odin.
    color_picker:                  Color_Picker,
    permission_open:               bool,
    // The plugin permission prompt's rows and answers; see permission.odin.
    permission:                    Permission_Dialog,
    select_open:                   bool,
    // The select dialog's own state (title, options, live preview).
    select:                        Select_Dialog,
    // Copied, cut and pasted texts, newest first.
    clipboard_history:             [dynamic]Clipboard_Entry, // owned
    find_open:                     bool,
    find_replace_mode:             bool,
    // The find bar's query, matches and modifiers; see find.odin.
    find:                          Find_Replace,
    palette_open:                  bool,
    // The palette's own state (modes, command list, matches); see palette.odin.
    palette:                       Palette,
    menu_open:                     bool,
    // The popup menu's item list and anchor; see menu.odin.
    menu:                          Menu,
    menu_anchor:                   ui.Vec2,
    // Focus is a Loom node, so a command names the pane it wants and the view
    // hands the keyboard over on the next frame. `focus_owner` is what the view
    // saw last frame, which is what a command asking "where am I" reads.
    focus_request:                 string,
    focus_owner:                   string,
    // The build pass of the frame, 0 first. Loom runs the build up to `max_passes`
    // times; work that advances with time runs only in pass 0.
    frame_pass:                    int,
    // A texture changed its pixels, so the next frame is drawn even when its draw list did not change.
    redraw:                        bool,
    // The signature of the last draw list drawn, and when it was drawn (platform.time).
    frame_sig:                     u64,
    frame_drawn:                   f64,
    config:                        setting.Settings,
    plugins:                       plugin.Manager,
    // Where a plugin's own data directory lives: user/plugins beside the binary,
    // so plugin state survives a workspace switch and an update.
    plugin_data_root:              string, // owned
    theme:                         theme.Theme,
    // The theme picker's rows, cached so opening it does not re-parse every
    // palette. Parallel and aligned by index; see thor_available_theme_choices.
    theme_labels:                  []string,        // owned
    theme_files:                   []string,        // owned
    theme_stamp:                   i64,             // newest modification time the cache was built from
    theme_file_sig:                i64,             // size and modification time of the loaded theme file
    // Lua files this start converted from JSON, and the card that says so.
    lua_converted:                 [dynamic]string, // owned
    lua_notice_open:               bool,
    // The release notes card.
    whats_new:                     Whats_New,
    // Generator seeds of the theme window's Generate tab.
    theme_seed_background:         ui.Color,
    theme_seed_accent:             ui.Color,
    theme_seed_dark:               bool,
    // Zoom and pan of the image view, and the orbit camera and render target of
    // the model view. One per editor pane: a split can show two of either, and
    // each keeps its own camera.
    image_view:                    [MAX_PANES]Image_View,
    model_view:                    [MAX_PANES]Model_View,
    hex_view:                      [MAX_PANES]Hex_View,
    // Rendered markdown preview, shown in place of whichever pane is not
    // focused while preview is on and the active file is markdown. Toggled by
    // "View: Toggle Markdown preview".
    markdown_preview:              bool,
    latex:                         Latex_State,
    markdown_view:                 Markdown_View,
    tutorial:                      Tutorial,
    // Last frame's rect of each region a tutorial step can point at.
    region_rects:                  [Tutorial_Region]ui.Rect,
    // Tip of the day, floating over the editor. Opened on the first start of a
    // day with a workspace open, where the welcome page is not shown; the
    // welcome page shows the same tip inline.
    tip_open:                      bool,
    // The welcome page's recent folders, read at most once a second. Owned.
    welcome_recent:                []string,
    welcome_recent_at:             time.Tick,
    welcome_recent_valid:          bool,
    // The File menu's recent folders, snapshot when the menu opens. Owned.
    menu_recent:                   [dynamic]Menu_Recent,
    menu_recent_items:             [dynamic]Menu_Item,
    // The active terminal's console; nil when the last terminal is closed.
    // Modal picker for Preferences (theme/font), with live preview.
    // Modal prompt listing the plugins waiting on a permission answer.
    // Modal GUI editor for every setting (editor prefs, theme/font, keybinds).
    // Modal theme window (every color role of the active theme), opened by the
    // Theme Colors row of Settings. See theme_ui.odin.
    // Modal color picker the theme window's rows open.
    // Modal git UI (changes, commit; more views to come). See git_ui.odin.
    // Auto-reload of the config files: a signature of their modification times,
    // refreshed after each load; the poll loop reloads when it changes on disk.
    settings_sig:                  i64,
    settings_poll_time:            f64,
    command_palette_key:           setting.Keybind,
    // The chord prefix pressed last, waiting for the second press; key .None when none.
    chord_pending:                 setting.Key_Step,
    // The lead the app chords of the current press match against.
    chord_lead:                    setting.Key_Step,
    quick_open_key:                setting.Keybind,
    fullscreen_key:                setting.Keybind,
    console_toggle_key:            setting.Keybind,
    find_key:                      setting.Keybind,
    replace_key:                   setting.Keybind,
    focus_editor_key:              setting.Keybind,
    focus_explorer_key:            setting.Keybind,
    focus_terminal_key:            setting.Keybind,
    trim_whitespace_key:           setting.Keybind,
    format_key:                    setting.Keybind,
    format_selection_key:          setting.Keybind,
    align_char_key:                setting.Keybind,
    goto_line_key:                 setting.Keybind,
    last_file_key:                 setting.Keybind,
    close_tab_key:                 setting.Keybind,
    next_tab_key:                  setting.Keybind,
    previous_tab_key:              setting.Keybind,
    toggle_explorer_key:           setting.Keybind,
    // Toggles the editor split: the "toggle_split" chord, f1 by default.
    split_key:                     setting.Keybind,
    focus_pane_keys:               [MAX_PANES]setting.Keybind,
    file_to_pane_keys:             [MAX_PANES]setting.Keybind,
    focus_next_pane_key:           setting.Keybind,
    focus_previous_pane_key:       setting.Keybind,
    next_layout_key:               setting.Keybind,
    active_file:                   Signal(int),
    // Most-recently-active file before the current one, for the ctrl+e flip.
    // Cleared when that file is closed so the pointer never dangles.
    last_active_file:              ^Open_File,
    // The file tree's node set, selection and drag state; see explorer.odin.
    explorer:                      Explorer,
    // Last frame's editor column rect, the drop target of an explorer drag.
    editor_rect:                   ui.Rect,
    // The dock is arranged once per workspace: the saved layout, or the starting
    // one. After that it keeps what the user dragged it into, and the session
    // writes that back.
    dock_seeded:                   bool,
    dock_id:                       ui.Dock_Id,
    dock_layout:                   string, // owned, the restored layout, applied at the next arrange
    explorer_visible:              Signal(bool),
    console_visible:               Signal(bool),
    // What `ui.panel` reads and writes for those two. The dock keeps the pointer
    // across frames and writes through it when a tab's close button is hit, so it
    // must not be a local of the view.
    explorer_open:                 bool,
    console_open:                  bool,
    // A panel to raise the next time the dock holds its tab, since a panel
    // behind another tab is never declared and cannot take focus.
    dock_focus_request:            string,           // borrowed, a panel-name constant
    // The hammer mark the titlebar and the welcome page draw.
    top_logo_texture:              platform.Texture, // owned, unloaded at shutdown
    // Top-bar buttons added by plugins via thor.button, in registration order.
    plugin_buttons:                [dynamic]^Plugin_Top_Button,
    // Panels plugins built (thor.panel) and the two docks holding them. A dock
    // shows only while one of its panels does (see plugin_panel.odin).
    plugin_panels:                 [dynamic]^Plugin_Panel,
    // Canvas records a re-render dropped. The last draw list can still point at them, so they are freed before the next frame.
    retired_canvases:              [dynamic]^Plugin_Panel_Canvas, // owned
    // Plugins held until the user allows the permissions they ask for, and the
    // prompt that asks for one source of them (see plugin_trust.odin).
    plugin_requests:               [dynamic]Plugin_Request,
    plugin_prompt_shown:           bool,
    plugin_prompt_source:          Plugin_Source,
    // An answer asked for the plugin VM to be rebuilt; done on the next frame.
    plugin_reload_pending:         bool,
    // The release a check found (see update.odin). The titlebar button borrows
    // update_version as its label and the palette borrows update_prompt, so both
    // outlive the widgets. All owned; empty until a check finds something.
    update_version:                string,
    update_notes:                  string,
    update_url:                    string,
    update_sums_url:               string,
    update_asset:                  string,
    update_prompt:                 string,
    update_size:                   i64,
    update_state:                  Update_State,
    update_installable:            bool,
    // The prompt is asked once per found version: a dismissal is remembered in
    // sessions/update.json and the button becomes the only way back to it.
    update_prompt_shown:           bool,
    update_started:                bool,
    update_inflight:               bool,
    // Bytes of the update archive on disk, read about four times a second while it downloads.
    update_bytes:                  i64,
    update_bytes_time:             f64,
    // The running check or install job, borrowed, so a quit can ask it to stop.
    update_job:                    ^Update_Job,
    // A staged update waiting to be swapped in. Owned; the swap runs from
    // thor_poll_update and never from the io drain, which shutdown also calls.
    // The root outlives a failed swap so a retry needs no second download, so
    // the flag and not the root is what says a swap is due.
    update_swap_root:              string,
    update_swap_pending:           bool,
    // Plugins and themes the update rows list (ext_update.odin). Owned.
    ext_updates:                   [dynamic]Ext_Update,
    ext_started:                   bool,
    ext_inflight:                  bool,
    // The running plugin or theme job, borrowed, so a quit can ask it to stop.
    ext_job:                       ^Ext_Job,
    // Hold key of the item whose row opened the picker.
    ext_setting_target:            string, // owned
    // Plugin whose permission row opened the picker (see settings_ui.odin).
    plugin_setting_target:         string, // owned
    plugin_setting_source:         Plugin_Source,
    should_close:                  bool,
    // Set once an update started the new build: the session file belongs to that
    // process now, so this one must not write over it on the way out.
    relaunching:                   bool,
    window_maximized:              bool,
    window_drag:                   Window_Drag,
    window_resize:                 Window_Resize,
    explorer_width:                f32,
    console_height:                f32,
    layout:                        Pane_Layout,
    last_multi_layout:             Pane_Layout, // what toggle_split returns to
    // Share of each column, and of each row inside a column.
    col_weight:                    [LAYOUT_MAX_COLUMNS]f32,
    row_weight:                    [LAYOUT_MAX_COLUMNS][LAYOUT_MAX_ROWS]f32,
    pane_grab:                     [2]f32, // the two weights at the press that started a handle drag
    // Last frame's rect of each pane and of the area they share.
    pane_rect:                     [MAX_PANES]ui.Rect,
    panes_area:                    ui.Rect,
    pane_pick:                     Pane_Pick,
    tab_drag:                      int, // tab being dragged, -1 when none
    // Each pane's open-files index (-1 = none); the two panes can show different
    // files. active_pane is the focused one, whose file the tabbar, status bar
    // and file commands act on (mirrored into the active_file signal).
    pane_file:                     [MAX_PANES]int,
    // The scroll each pane pushed to Loom last frame.
    pane_scroll:                   [MAX_PANES]ui.Vec2,
    active_pane:                   int,
    // App/file/view commands that ship without a keybinding. Each carries its
    // config action name and resolved chord; unbound ones (KEY_NULL) never fire.
    // Dispatched globally, so only commands with no editor-local key belong here.
    app_binds:                     [dynamic]App_Bind,
    // Palette entries of the plugins' thor.on_command names; see plugin_commands.odin.
    plugin_commands:               [dynamic]^Plugin_Command, // owned
    plugin_commands_synced:        int,                      // command count at the last sync, -1 to force one
    workspace_dir:                 string,
    workspace_prefix:              string, // workspace_dir + separator, for palette display
    // True when workspace_dir has a .thor/ directory: its config overlays the
    // global settings, and it is treated as an initialized workspace.
    workspace_initialized:         bool,
    // The personal keys of .thor/settings.lua last reported, joined by ", ". Owned.
    ignored_keys_reported:         string,
    // Directory a New File/Folder prompt creates into; set from the explorer
    // right-click target or the workspace root. Owned clone.
    menu_target_dir:               string,
    // Tab index a right-click context menu was opened on (editor tabs, terminal
    // tabs), consumed by the menu's own row callbacks.
    menu_target_tab:               int,
    menu_target_terminal:          int,
    // Paths awaiting a delete confirmation (set when Delete is pressed in the
    // explorer, consumed when the confirm dialog is accepted). Owned clones; more
    // than one when the explorer selection spans several rows.
    pending_delete_paths:          [dynamic]string,
    // Message shown in the delete confirmation dialog; borrowed by the palette
    // while it is open, so it must outlive the dialog. Owned clone.
    delete_prompt:                 string,
    // File the open conflict prompt asks about (borrowed, nil when none is open),
    // and that prompt's message. The message is borrowed by the palette while the
    // prompt is open, so it must outlive it. Owned clone.
    conflict_file:                 ^Open_File,
    conflict_prompt:               string,
    // Path awaiting a rename (set when a rename is started in the explorer or
    // the File menu, consumed when the name prompt is accepted). Owned clone.
    pending_rename_path:           string,
    // Folder awaiting a this-window/new-window choice, and the prompt title the
    // picker shows. The title is borrowed by the palette while it is open, so
    // both must outlive the pick. Owned clones, cleared once the pick lands.
    pending_open_folder:           string,
    open_folder_prompt:            string,
    git_branch:                    string,
    // Repo root + separator, the prefix every git status/diff key is built from.
    // Git prints paths relative to the repo root, which is not the workspace when
    // a subdirectory is opened. Owned; "" when the workspace is not in a repo.
    git_prefix:                    string,
    // Named shell commands from <workspace>/.thor/tasks.json, reloaded on a
    // workspace switch. active_task_name is what the selector shows and the run
    // button runs, held by name so a reload can re-resolve it and the session
    // can restore it; pending_task_name carries the name between the two prompts
    // of Add Task. Both owned clones.
    tasks:                         [dynamic]^Task,
    active_task_name:              string,
    pending_task_name:             string,
    open_files:                    [dynamic]^Open_File,
    zombie_files:                  [dynamic]^Open_File,
    // Worker threads push finished jobs here; drained on the main thread every frame.
    finished_loads:                lockfree.Stack(Load_Job),
    finished_saves:                lockfree.Stack(Save_Job),
    finished_latex:                lockfree.Stack(Latex_Job),
    finished_git:                  lockfree.Stack(Git_Status_Job),
    finished_git_ops:              lockfree.Stack(Git_Op_Job),
    finished_file_ops:             lockfree.Stack(File_Op_Job),
    finished_shells:               lockfree.Stack(Shell_Detect_Job),
    finished_file_index:           lockfree.Stack(File_Index_Job),
    finished_file_searches:        lockfree.Stack(File_Search_Job),
    finished_updates:              lockfree.Stack(Update_Job),
    finished_ext_updates:          lockfree.Stack(Ext_Job),
    finished_outside_stats:        lockfree.Stack(Outside_Stat_Job),
    finished_md_images:            lockfree.Stack(Md_Image_Job),
    md_images_running:             int, // image jobs started and not yet applied
    finished_plugin_execs:         lockfree.Stack(Plugin_Exec_Job),
    // Reaped thor.exec results waiting for the run loop to call their plugin. Owned.
    plugin_exec_results:           [dynamic]^Plugin_Exec_Job,
    // The id the last thor.exec with a callback got; unique for the process.
    plugin_exec_next:              u64,
    // The tab a "could not be saved, close it?" prompt asks about, and the text
    // of the prompt. The file is borrowed; nil when the tab is gone.
    close_prompt_file:             ^Open_File,
    close_prompt:                  string, // owned
    // The look at the open files no watcher covers (watch_outside.odin).
    outside_stat_inflight:         bool,
    outside_stat_at:               time.Tick,
    inflight_jobs:                 int,
    // Quick-open's cached file list, warmed off-thread at workspace open and
    // refreshed on watcher activity; thor_palette_list_files falls back to a
    // synchronous walk while !file_index_ready. Owned, with the strings in it.
    // file_index_inflight/dirty coalesce a burst the same way git status does.
    file_index:                    [dynamic]string,
    file_index_ready:              bool,
    file_index_inflight:           bool,
    file_index_dirty:              bool,
    file_index_at:                 time.Tick,
    // Find in files. `file_search_serial` names the newest query; a worker reads
    // it to stop a scan a newer query overtook. `file_search_waiting` is a query
    // with no scan yet, started when the typing rests and no scan runs.
    file_search_serial:            u64,
    file_search_query:             string, // owned
    file_search_due:               time.Tick,
    file_search_waiting:           bool,
    file_search_inflight:          bool,
    // Plugin output printed while no terminal exists — shell detection is async,
    // so a plugin load body prints before the first one opens. Flushed into that
    // terminal when it opens. owned
    console_backlog:               strings.Builder,
    // One terminal per console tab, each on its own shell. owned
    terminals:                     [dynamic]^Terminal,
    // True between thor_terminals_init and thor_terminals_shutdown. An empty
    // terminal list and a shut-down one are the same value, so the state is
    // held apart from it.
    terminals_live:                bool,
    active_terminal:               int,
    // The terminal holds the keyboard, so a chord belongs to the shell and not
    // to the editor. Written by the console view every frame.
    console_focused:               bool,
    // The shells installed on this machine, best first. owned
    shell_profiles:                []shell.Profile,
    shell_choices:                 []Shell_Choice, // owned, one per profile
    // Working-tree status keyed by absolute path (matches tree node paths),
    // recomputed off-thread; git_status_inflight guards against overlapping runs.
    git_status:                    map[string]Git_Status,
    git_status_inflight:           bool,
    // The last git status failed and was logged; cleared by the next one that runs.
    git_status_failed:             bool,
    git_status_dirty:              bool,      // a refresh was requested while one was running
    git_status_at:                 time.Tick, // when the last refresh started; the watcher's rate limit
    // Git view op state (see git_ops.odin): the generation stamps every job so
    // results from a closed view or an earlier workspace are dropped; the
    // serial does the same for a superseded file diff; the snapshot flags
    // coalesce like git_status_inflight/dirty; one mutation runs at a time.
    git_ui_generation:             int,
    git_diff_serial:               int,
    git_ui_snapshot_inflight:      bool,
    git_ui_snapshot_dirty:         bool,
    git_mutation_inflight:         bool,
    // Commits the history view has asked for; "Load more" raises it.
    git_log_count:                 int,
    // What origin points at (owned strings; kind None while unknown), whether
    // the gh/glab CLIs answered a probe, and whether the open hosting view
    // already asked for its PR list.
    git_host:                      Git_Host_Info,
    git_has_gh:                    bool,
    git_has_glab:                  bool,
    git_cli_probed:                bool,
    git_prs_requested:             bool,
    // Discard confirmation state: the path awaiting the answer and the prompt
    // the palette borrows while it is open. Owned clones.
    git_discard_path:              string,
    git_discard_prompt:            string,
    // Language intelligence: in-client analyzers (and, later, an LSP subprocess)
    // behind one seam. Requests run on worker threads and are reaped each frame.
    lang_manager:                  lang.Manager,
    odin_engine:                   ^odin.Engine,
    // The optional subprocess LSP backend. Owned by the manager, which destroys
    // every backend it holds, so shutdown frees nothing here.
    lsp_client:                    ^lsp.Client,
    // Whether each configured server's program answers on PATH, kept between
    // Settings populates: the lookup stats every PATH directory and the table
    // holds dozens of servers. Keys and Lsp_Probe.exe owned; see thor/lsp_ui.odin.
    lsp_probes:                    map[string]Lsp_Probe,
    // The install command the Language Servers panel is asking about and the
    // prompt the palette borrows while it is open; owned.
    lsp_install_command:           string,
    lsp_install_prompt:            string,
    // Set when an lsp.lua layer changed or the user asked for a restart. Acted
    // on at the head of the run loop, never inside an event: thor_reload_lang
    // destroys the backend a dispatch may be standing on.
    lang_reload_pending:           bool,
    // Set by a settings reload: the file_targets setting reaches the Odin engine at the head of the run loop.
    file_targets_pending:          bool,
    // The one server a row or the palette asked to restart, acted on at the same
    // point and for the same reason. Owned; "" when none is owed.
    lang_restart_id:               string,
    // The workspace's lsp.lua waits on an answer (see lsp_trust.odin). The key
    // is the workspace and file digest the question is about; owned.
    lsp_trust_pending:             bool,
    lsp_trust_declined:            bool,
    lsp_trust_key:                 string,
    // Signature of the three lsp.lua layers, and the per-server states the
    // health poll last saw. Both owned; see thor/settings_watch.odin.
    lsp_sig:                       i64,
    lsp_health:                    [dynamic]Lsp_Health,
    lsp_health_poll_time:          f64,
    // Recursive async watch of the workspace tree. Its changes feed the explorer
    // (tree + git refresh) and the open buffers (reload on external edits) via
    // subscribers wired in thor_init_watcher. The two flags coalesce a burst of
    // events into a single explorer refresh per poll.
    watcher:                       watch.Watcher,
    watch_tree_dirty:              bool,
    explorer_refresh_at:           time.Tick, // when the watcher last rebuilt the tree
    watch_git_dirty:               bool,
    goto_def_key:                  setting.Keybind,
    goto_type_def_key:             setting.Keybind,
    peek_def_key:                  setting.Keybind,
    goto_symbol_key:               setting.Keybind,
    goto_workspace_symbol_key:     setting.Keybind,
    find_references_key:           setting.Keybind,
    signature_help_key:            setting.Keybind,
    package_doc_key:               setting.Keybind,
    code_actions_key:              setting.Keybind,
    // Go-to-symbol picker state: the jump targets (file + byte offset) for the
    // rows currently shown, in picker order. Rebuilt each time the picker opens;
    // the pick callback indexes into them on a later frame. Owned.
    doc_symbols:                   [dynamic]Doc_Symbol,
    // A go-to-definition whose target file is still loading; applied by
    // thor_update_files once the buffer lands. Path is an owned clone.
    pending_goto_active:           bool,
    pending_goto_path:             string,
    pending_goto_offset:           int,
    // When >0 the deferred jump targets this 1-based line/column (console error
    // output) and the offset is resolved once the buffer loads.
    pending_goto_line:             int,
    pending_goto_col:              int,
    // Where jumps came from, and where Go Back walked out of. Both owned, both
    // capped at JUMP_LIST_MAX; jump_navigating suppresses recording while those
    // two commands are the ones moving the caret.
    jump_back_key:                 setting.Keybind,
    jump_forward_key:              setting.Keybind,
    jump_back:                     [dynamic]Jump_Point,
    jump_forward:                  [dynamic]Jump_Point,
    jump_navigating:               bool,
    // In-flight hover request: the editor pane that asked and the request id, so
    // a result can be routed back to the right pane and stale ones dropped.
    hover_editor:                  ^editview.Editor,
    hover_request_id:              u64,
    // In-flight go to definition / type definition / declaration and document
    // symbols: a late answer acts only while its file is still active and unchanged.
    goto_request:                  Request_Slot,
    doc_symbols_request:           Request_Slot,
    // In-flight workspace-symbols scan: its request id. The picker opens
    // immediately in a loading state; the matching result fills it in, and a
    // superseded (or already-replaced) result is dropped.
    workspace_symbols_request_id:  u64,
    // True while that in-flight scan was re-dispatched by typing in the open
    // picker rather than by opening it: an empty result then means "no
    // matches for this text", not "nothing to show", so it must not close
    // the picker the way the initial empty-workspace case does.
    workspace_symbols_typing:      bool,
    // True when the dispatched scan targets a server-backed extension rather
    // than the native Odin engine: a server may answer an unfiltered (empty
    // query) scan with nothing until the user types (workspace/symbol on
    // clangd, gopls, ...), so an empty *initial* result there means "type to
    // search", not "no symbols in workspace" — it must not close the picker.
    workspace_symbols_needs_query: bool,
    // In-flight find-references scan: its request id. Like the workspace-symbols
    // picker, the results picker opens immediately (loading) and is filled when
    // the matching scan lands; a superseded result is dropped.
    references_request_id:         u64,
    // Hierarchies, implementations, expand selection and reference counts.
    nav:                           Nav_State,
    linked:                        Linked_Session, // linked editing of the active file
    // In-flight signature-help request: the pane it came from and its request id,
    // so a superseded result (the caret moved on to another call, or a plain tab
    // switch with no new request) is dropped rather than routed to a stale pane.
    signature_editor:              ^editview.Editor,
    signature_request_id:          u64,
    // Whether the in-flight signature request was auto-triggered (typing in a
    // call) rather than the explicit keybind. An auto request that resolves to no
    // call silently dismisses the popup; the explicit one flashes "No signature".
    signature_auto:                bool,
    // In-flight completion request: the pane it came from and its request id, so a
    // superseded result (a later keystroke fired a newer request) is dropped and
    // the candidates route back to the right editor.
    completion_editor:             ^editview.Editor,
    completion_request_id:         u64,
    // The candidates the last result offered, cloned: the Result is freed when
    // its handler returns, but the popup hands a row back on accept a keystroke
    // or more later. Path and revision are the buffer they were computed
    // against, which the applier validates their edits against.
    completion_items:              [dynamic]lang.Completion_Item,
    completion_path:               string, // owned
    completion_revision:           u64,
    // In-flight Resolve_Completion.
    resolve_request_id:            u64,
    // The popup's documentation card: the row the selection rests on (owner id)
    // and since when, the row a resolve was sent for, and its request id.
    completion_doc_owner:          int,
    completion_doc_since:          time.Tick,
    completion_doc_target:         int,
    completion_doc_request_id:     u64,
    completion_doc_view:           Markdown_View, // owned; the card's page
    // In-flight package-doc request: its request id, so a superseded result (a
    // newer F3 for another package) is dropped instead of overwriting the newer one.
    package_doc_request_id:        u64,
    // In-flight semantic-tokens request: its id and the classified buffer's path
    // (owned — the file may be closed and freed before the result lands, so it is
    // looked up by path, not held by pointer). One at a time, which throttles a
    // whole-file classification to its own round trip.
    semantic_request_id:           u64,
    // In-flight live syntax check; one at a time for every file.
    syntax_request_id:             u64,
    semantic_path:                 string,
    // The buffer snapshot that request carries (owned). It becomes the file's
    // semantic_source when the result lands, so the tokens can be rebased onto
    // later text; a request that never lands frees it instead, since tokens the
    // file already holds were classified over something else.
    semantic_source:               string,
    // In-flight inlay hints: one at a time for every file, over the window [inlay_start, inlay_end)
    // of `inlay_path` (owned), computed over `inlay_source` (owned).
    // Peek definition: the request for one, then the open peek and its editor.
    peek:                          Peek,
    inlay_request_id:              u64,
    inlay_path:                    string,
    inlay_source:                  string,
    inlay_start:                   int,
    inlay_end:                     int,
    // In-flight document highlight: its id, and the file (owned), revision and caret it asked about.
    occurrence_request_id:         u64,
    occurrence_ask_path:           string,
    occurrence_ask_revision:       u64,
    occurrence_ask_caret:          int,
    // The uses of the symbol at the caret in `occurrence_path` (owned) at `occurrence_revision`.
    occurrences:                   [dynamic]editview.Occurrence,
    occurrence_path:               string,
    occurrence_revision:           u64,
    // In-flight rename: its request id and the path of the buffer it was computed
    // against (owned), so its edits can be told apart from the ones landing in
    // other files — that buffer is validated against the snapshotted revision,
    // the others must be unmodified since the engine read them off disk.
    rename_request_id:             u64,
    rename_path:                   string,
    // In-flight code-action request, and the fixes the last one offered. The
    // Result they came from is freed as soon as the handler returns, so the edits
    // are cloned here for the pick callback to apply on a later frame; the path
    // and revision are the buffer they were computed against, which the applier
    // validates them against exactly as it does a rename's.
    code_action_request_id:        u64,
    code_action_path:              string,
    code_action_revision:          u64,
    code_action_lo:                int, // the caret or selection the offer was made at
    code_action_hi:                int,
    code_actions:                  [dynamic]Pending_Action,
    // The action whose prompt is open, by index into code_actions; -1 when none.
    // Its Resolve_Action in flight, and the title to report when it answers.
    code_action_prompted:          int,
    resolve_action_request_id:     u64,
    resolve_action_title:          string, // owned
    // In-flight Execute_Command, and the title to report when it answers: a
    // command-only fix runs on the server, so the pick only reports whether it
    // was accepted — the changes arrive later as a pushed Apply_Edit.
    execute_command_request_id:    u64,
    execute_command_title:         string, // owned
    // In-flight format request: its id and the path of the buffer it was computed
    // against (owned). format_save_pending marks a save waiting on the result,
    // which thor_apply_format runs on every terminal outcome so a save is never
    // held hostage by formatting. format_save_queue is Save All's remaining files
    // (owned paths), taken one at a time since .Format has one consumer slot.
    format_request_id:             u64,
    format_path:                   string,
    format_save_pending:           bool,
    format_save_queue:             [dynamic]string,
    // In-flight Format_Range request (Format Selection): its id and the path of
    // the buffer it was computed against (owned). Its own slot rather than
    // sharing format_path — a document format and a selection format can be
    // dispatched moments apart and must not clobber each other's routing.
    format_range_request_id:       u64,
    format_range_path:             string,
    // In-flight Format_On_Type request: its id and the buffer path (owned). No
    // save-pending bookkeeping — on-type formatting never blocks a save.
    on_type_request_id:            u64,
    on_type_path:                  string,
    // How to move the last cross-file edit set (a rename, a code action), so
    // ctrl+z takes all of it back — files that were not open were rewritten on
    // disk and have no buffer history. Exactly one set is live in each direction:
    // undo hands its record to edit_redo and redo hands it back, so every string
    // is allocated once and freed once. owned
    edit_undo:                     [dynamic]Edit_Undo_File,
    edit_redo:                     [dynamic]Edit_Undo_File,
    // The revision of each loaded buffer when the live set last moved; ctrl+z in a
    // buffer that changed since belongs to that buffer. owned
    edit_stamp:                    [dynamic]Edit_Stamp,
    // Statusline analyzer indicator: the request kinds in flight, when the
    // current busy stretch began, and whether it has lasted long enough to be
    // worth showing (see thor_lang_busy_update).
    lang_busy_kinds:               bit_set[lang.Request_Kind],
    lang_busy_since:               f64,
    lang_busy_shown:               bool,
    // The current $/progress message an LSP server is reporting (e.g.
    // "Indexing... (40%)"), owned and cloned; "" when nothing is in progress.
    // Shown in place of lang_busy_kinds' generic label when set.
    lsp_progress_message:          string,
    // Transient statusline notice (e.g. "No definition found") and the time it
    // was posted; thor_status_info hides it once STATUS_MESSAGE_SECS elapse.
    status_message:                string,
    status_message_time:           f64,
    status_message_error:          bool,
    // True when the launch gave up a folder another window holds. That window
    // owns the last-workspace record.
    launch_dropped_held:           bool,
    // Started with --wait: the window keeps no session and closes when every
    // file of `wait_files` (owned, absolute) has no tab.
    wait_mode:                     bool,
    wait_files:                    [dynamic]string,
}

// Starts the editor. Returns nil when the launch only raised another window;
// the caller must exit then.
init :: proc() -> ^Thor {
    prof.scope("init")
    start := time.tick_now()
    phase := start
    // The profile zone of the phase that runs, opened by the lap before it.
    phase_zone: bool
    lap :: proc(phase: ^time.Tick, zone: ^bool, name: string, next: string) {
        prof.zone_end(zone^)
        log.infof("[startup] %-24s %.1f ms", name, time.duration_milliseconds(time.tick_since(phase^)))
        phase^ = time.tick_now()
        zone^ = next != "" ? prof.zone_begin(next) : false
    }

    // Resolve the launch path (owned, absolute) BEFORE moving the CWD: a path
    // argument wins — a folder becomes the workspace, a file opens in a tab with
    // its folder as the workspace, "." is the directory Thor was called from.
    // Everything below loads relative to the CWD, which we then repoint at the
    // exe directory.
    workspace_dir: string
    startup_files: [dynamic]string // owned; opened once the UI and the session are up
    wait_mode := thor_cli_wait(os.args)
    if len(os.args) > 1 {
        workspace_dir, startup_files = thor_startup_targets(thor_cli_paths(os.args, context.temp_allocator))
    }
    defer delete(startup_files)

    if exe_path, exe_err := os.get_executable_path(context.temp_allocator); exe_err == nil {
        if set_err := os.set_working_directory(os.dir(exe_path)); set_err != nil {
            log.warnf("Could not set working directory to exe dir: %v", set_err)
        }
    } else {
        log.warnf("Could not resolve executable path: %v", exe_err)
    }

    // No path argument: pick up the last session's workspace. If there is
    // none (first run, or that folder is gone), workspace_dir stays empty
    // and the welcome page opens instead of a folder. The record sits in
    // the exe-relative sessions/ dir, so this runs after the CWD move.
    if workspace_dir == "" {
        workspace_dir = thor_last_workspace()
    }

    // Two processes on one folder would both autosave its files and write its
    // session, so a folder another window holds is never opened here.
    // A --wait window never gives its files to another window: the caller waits on this process.
    held := wait_mode ? Launch_Held.Free : thor_launch_held(workspace_dir, len(startup_files))
    if held == .Exit {
        delete(workspace_dir)
        free_all(context.temp_allocator)
        return nil
    }
    if held == .Drop {
        delete(workspace_dir)
        workspace_dir = ""
    }
    phase_zone = prof.zone_begin("load config")

    // Settle an interrupted update before anything reads assets/ or plugins/:
    // a swap that died leaves the old copy under its .old name, and this is
    // what puts it back.
    update.install_cleanup_leftovers()

    // Settings load before the font loader, so it knows which families and
    // icon packs the startup atlases must cover.
    thor := new(Thor)
    thor.launch_dropped_held = held == .Drop
    thor.wait_mode = wait_mode
    if wait_mode {
        for path in startup_files {
            append(&thor.wait_files, strings.clone(path))
        }
    }
    thor_whats_new_check(thor)
    thor_migrate_startup(thor, workspace_dir)
    thor_load_config(thor, workspace_dir)
    lap(&phase, &phase_zone, "load config", "text_begin_async_load")

    // Rasterize fonts on worker threads while the main thread creates the
    // window and builds the widget tree. Only the families in use bake now;
    // the rest register and bake on first use.
    preload_families := make([dynamic]string, context.temp_allocator)
    if fam := setting.font_family(&thor.config); fam != "" {
        append(&preload_families, fam)
    }
    preload_packs := make([dynamic]string, context.temp_allocator)
    for pack in ([4]string{setting.icon_pack_name(&thor.config), DEFAULT_ICON_PACK, setting.file_icon_pack_name(&thor.config), DEFAULT_FILE_ICON_PACK}) {
        if pack != "" && !slice.contains(preload_packs[:], pack) {
            append(&preload_packs, pack)
        }
    }
    extra_sizes := [2]i32{cast(i32)setting.font_size(&thor.config), i32(tk_font(thor, .Display))}
    font.begin_async_load(
        "assets/fonts/fonts.json",
        "assets/icons/icons.json",
        font.Preload{families = preload_families[:], icon_packs = preload_packs[:], extra_sizes = extra_sizes[:], user_manifest = USER_FONTS_PATH},
    )
    lap(&phase, &phase_zone, "text_begin_async_load", "InitWindow")

    if !platform.window_open(1280, 800, "Thor", {.Undecorated, .Resizable}) {
        log.error("No window; Thor cannot start")
    }
    platform.window_set_min_size(WINDOW_MIN_W, WINDOW_MIN_H)
    if secs := time.duration_seconds(time.tick_since(phase)); secs > SLOW_WINDOW_WARN_SECS {
        log.warnf("Window creation took %.1f s. A device or graphics driver that answers slowly delays it; see docs/troubleshooting.md.", secs)
    }
    lap(&phase, &phase_zone, "InitWindow", "lang init")

    if !platform.window_set_icon("assets/branding/thor.png") {
        log.warn("Could not load the window icon")
    }
    // The mark the titlebar and the welcome page draw. A texture needs the GL
    // context the window just made.
    if logo, ok := platform.texture_load("assets/branding/hammer.png"); ok {
        thor.top_logo_texture = logo
        // Drawn far below its size: mipmaps keep the downscale smooth.
        platform.texture_gen_mipmaps(&thor.top_logo_texture)
        platform.texture_set_filter(thor.top_logo_texture, .Trilinear)
    }
    platform.window_set_target_fps(60)

    // Loom draws through the render backend. The fonts register after the async load,
    // which needs the GL context, so the handles are taken further down.
    ui.init(&thor.ui_context, ui.Config{backend = render.init(&thor.backend)})
    plugin.manager_init(&thor.plugins)
    // Plugins are loaded later (after the console exists and the host services
    // are wired) so a plugin can print and read keybinds from its load body.
    thor_load_active_theme(thor)
    thor_reset_theme_seeds(thor)
    thor.active_file = make_signal(-1)
    thor.explorer_visible = make_signal(true)
    thor.console_visible = make_signal(true)
    signal_set_listener(&thor.explorer_visible, thor_on_visibility_changed, thor)
    signal_set_listener(&thor.console_visible, thor_on_visibility_changed, thor)
    thor.explorer_width = 250
    thor.console_height = 280
    thor.last_multi_layout = .Columns2
    thor_pane_reset_weights(thor)
    thor.pane_file = -1
    thor.tab_drag = -1
    thor.workspace_dir = workspace_dir
    if workspace_dir != "" {
        thor.workspace_prefix = strings.concatenate({workspace_dir, filepath.SEPARATOR_STRING})
        thor_apply_git_repo(thor, workspace_dir)
        if !wait_mode {
            thor_record_recent_workspace(workspace_dir)
        }
    }
    thor_load_tasks(thor)
    thor.open_files = make([dynamic]^Open_File)
    thor.zombie_files = make([dynamic]^Open_File)
    thor.lsp_probes = make(map[string]Lsp_Probe)
    thor.lsp_health = make([dynamic]Lsp_Health)
    thor.file_index = make([dynamic]string)
    strings.builder_init(&thor.console_backlog)

    // Language intelligence: registration order is precedence. The in-client Odin
    // engine goes first, so it wins for .odin files and the LSP backend serves
    // the languages it configures; a server that sets "override" for .odin takes
    // the front instead. The decision is made once, here, so no request path
    // branches on it. No server process starts until a file it claims opens.
    lang.manager_init(&thor.lang_manager)
    thor.odin_engine = odin.engine_create()
    odin.engine_set_cache_dir(thor.odin_engine, thor_odin_cache_dir())
    odin.engine_prewarm(thor.odin_engine, thor.workspace_dir)
    thor.lsp_client = lsp.client_create(thor.workspace_dir, thor_lsp_workspace_trusted(thor))
    thor_register_backends(thor)
    lap(&phase, &phase_zone, "lang init", "view state")

    log.infof("Loaded theme: %s", thor.theme.name)

    thor_palette_init(thor)
    thor_select_init(thor)
    thor_clipboard_history_load(thor)
    thor_menu_init(thor)
    thor_settings_init(thor)
    thor_theme_editor_init(thor)
    thor_color_picker_init(thor)
    thor_permission_init(thor)
    thor_find_init(thor)
    thor_git_view_init(thor)
    thor_explorer_init(thor, workspace_dir)
    lap(&phase, &phase_zone, "view state", "terminals + settings")
    thor_register_commands(thor)
    thor_wire_menus(thor)
    thor_wire_editors(thor)
    // After the tree is built: a terminal adds its console to the console stack.
    thor_terminals_init(thor)
    thor_apply_settings(thor)
    thor_settings_mark_clean(thor)
    thor_lsp_mark_clean(thor)
    lap(&phase, &phase_zone, "terminals + settings", "load plugins")

    // Now that the console and keybinds exist, expose the host services and load
    // plugins (their load body may print or query keybinds).
    thor_set_plugin_host(thor)
    thor_load_plugins(thor)
    lap(&phase, &phase_zone, "load plugins", "restore session")
    thor_set_active_file(thor, -1)
    thor_restore_session(thor)
    thor_report_ignored_keys(thor)
    // Files passed on the command line open last and in order, so the final one
    // is the active tab. thor_open_file de-dupes, so a path the session already
    // restored is activated rather than opened twice.
    for path in startup_files {
        thor_open_file(thor, path)
        delete(path)
    }
    thor_apply_layout_state(thor)
    thor_bind_extra_panes(thor)
    lap(&phase, &phase_zone, "restore session", "watcher + git + index")
    thor_refresh_git_status(thor)
    thor_refresh_file_index(thor)
    thor_init_watcher(thor)
    // Claim the workspace now that the window handle exists, so another window
    // opening this folder raises us instead of starting a duplicate.
    if !wait_mode {
        thor_register_window(thor)
    }
    lap(&phase, &phase_zone, "watcher + git + index", "text_finish_async_load")

    // Texture upload needs the GL context, so it happens here on the main
    // thread once the rasterizer threads are done.
    font.finish_async_load()
    // The font families are only registered once loading finishes, so apply the
    // configured text font here rather than before the async load.
    if fam := setting.font_family(&thor.config); fam != "" {
        if !font.set_default_family(fam) {
            log.warnf("Configured font %q is not available; using the default", fam)
        }
    }
    // Icon families are only registered once loading finishes, same as fonts
    // above. Every family in a group shares one flat set of icon names, so one
    // of them must win explicitly rather than by map iteration order.
    thor_activate_icon_pack(PRIMARY_ICON_PACK_GROUP, setting.icon_pack_name(&thor.config), DEFAULT_ICON_PACK)
    thor_activate_icon_pack(FILE_ICON_PACK_GROUP, setting.file_icon_pack_name(&thor.config), DEFAULT_FILE_ICON_PACK)
    // Both handles name the default family (""), so a font switch reaches
    // every node that draws with them.
    thor.font_ui = render.register_family(&thor.backend, "")
    thor.font_mono = render.register_family(&thor.backend, "")
    thor.font_icons = render.register_family(&thor.backend, font.ICON_FAMILY)
    lap(&phase, &phase_zone, "text_finish_async_load", "")

    // After the session: the card measures its own text, and the fonts it
    // measures with are only loaded above.
    thor_tip_open_startup(thor)

    log.infof("Startup took %.1f ms", time.duration_milliseconds(time.tick_since(start)))

    return thor
}

// Records the repo `workspace_dir` sits in: the key prefix git output is joined
// onto, and the branch name for the status bar. Both stay "" outside a repo.
thor_apply_git_repo :: proc(thor: ^Thor, workspace_dir: string) {
    root, git_dir, ok := thor_find_git_repo(workspace_dir)
    if !ok {
        return
    }
    thor.git_prefix = strings.concatenate({root, filepath.SEPARATOR_STRING})
    thor.git_branch = thor_read_git_branch(git_dir)
}

// The repo root at or above `dir`, and the directory that holds HEAD. `.git` is a
// directory in a normal checkout and a file naming a `gitdir:` in a worktree or a
// submodule, where HEAD lives at that target instead. Both results are scratch.
thor_find_git_repo :: proc(dir: string) -> (root, git_dir: string, ok: bool) {
    if dir == "" {
        return
    }
    current := thor_abs_path(dir)
    for {
        dot_git, join_err := filepath.join({current, ".git"}, context.temp_allocator)
        if join_err != nil {
            return
        }
        if os.is_dir(dot_git) {
            return current, dot_git, true
        }
        if target, has := thor_read_gitdir_pointer(current, dot_git); has {
            return current, target, true
        }
        parent := thor_parent_dir(current)
        if parent == current {
            return
        }
        current = parent
    }
}

// The `gitdir: <path>` a `.git` file names, made absolute against the directory
// holding it. A worktree writes an absolute path, a submodule a relative one.
@(private = "file")
thor_read_gitdir_pointer :: proc(dir, pointer_path: string) -> (git_dir: string, ok: bool) {
    data, read_err := os.read_entire_file(pointer_path, context.temp_allocator)
    if read_err != nil {
        return
    }
    PREFIX :: "gitdir:"
    text := strings.trim_space(string(data))
    if !strings.has_prefix(text, PREFIX) {
        return
    }
    target := strings.trim_space(text[len(PREFIX):])
    if target == "" {
        return
    }
    if filepath.is_abs(target) {
        return target, true
    }
    joined, join_err := filepath.join({dir, target}, context.temp_allocator)
    if join_err != nil {
        return
    }
    return joined, true
}

// Branch name out of `<git_dir>/HEAD`, or the short commit hash when detached.
thor_read_git_branch :: proc(git_dir: string) -> string {
    head_path, join_err := filepath.join({git_dir, "HEAD"}, context.temp_allocator)
    if join_err != nil {
        return ""
    }
    data, read_err := os.read_entire_file(head_path, context.temp_allocator)
    if read_err != nil {
        return ""
    }

    head := strings.trim_space(string(data))
    REF_PREFIX :: "ref: refs/heads/"
    if strings.has_prefix(head, REF_PREFIX) {
        return strings.clone(head[len(REF_PREFIX):])
    }
    if len(head) >= 8 {
        // Detached head: show the short commit hash.
        return strings.clone(head[:8])
    }
    return ""
}

run :: proc(thor: ^Thor) {
    for !platform.window_should_close() && !thor.should_close {
        prof.scope("frame")
        frame_start := platform.time()
        poll_zone   := prof.zone_begin("poll")
        thor_poll_dropped_files(thor)
        thor_poll_window_state(thor)
        thor_poll_watcher(thor)
        thor_poll_outside_files(thor)
        thor_poll_settings(thor)
        // Before anything dispatches: the rebuild drains the manager and
        // destroys the LSP backend, which no in-flight request may be inside.
        thor_poll_lang_reload(thor)
        thor_poll_file_targets(thor)
        thor_update_files(thor)
        thor_linked_tick(thor)
        thor_sync_lang_documents(thor)
        prof.zone_end(poll_zone)
        lang.manager_dispatch(&thor.lang_manager, thor, thor_on_lang_result)
        thor_poll_lang_busy(thor)
        thor_poll_lsp_health(thor)
        // Asked here, not during init: the prompt takes focus, and init still
        // opens files and restores the session after the plugins load. The
        // rebuild an answer asks for is done here too, not in the dialog
        // callback, which dispatches from widgets the rebuild destroys.
        thor_poll_plugin_reload(thor)
        thor_prompt_plugin_permissions(thor)
        thor_prompt_lsp_trust(thor)
        // Here for the same reason: the update prompt takes focus, and the swap
        // it can start replaces the files the frame below would draw from.
        thor_poll_update(thor)
        if font.pump_async() > 0 {
            thor.redraw = true
        }
        plugin_zone := prof.zone_begin("plugins")
        thor_dispatch_plugin_execs(thor)
        plugin.manager_poll_syntax(&thor.plugins)
        plugin.manager_dispatch_tick(&thor.plugins)
        thor_sync_plugin_commands(thor)
        prof.zone_end(plugin_zone)
        thor_sync_active_pane(thor)

        // Loom builds the tree from the state above and hands back a draw list.
        // It runs the build again while a pass changes what the last one laid out.
        thor_free_retired_canvases(thor)
        input := render.poll_input(&thor.backend)
        thor.frame_pass = 0
        for ui.frame(input) {
            prof.scope("build")
            thor_frame(thor)
            thor.frame_pass += 1
        }
        list := ui.draw_list()

        if thor_frame_unchanged(thor, list) {
            // The window keeps the last frame. frame_end polls the input, so poll it here.
            prof.scope("idle")
            platform.poll_events()
            if wait := FRAME_TIME - (platform.time() - frame_start); wait > 0 {
                time.sleep(time.Duration(wait * f64(time.Second)))
            }
            free_all(context.temp_allocator)
            continue
        }

        prof.scope("present")
        platform.frame_begin(thor.theme.contrast)
        // The 3D pass owns the whole GL state for its target, so it runs before
        // the draw list rather than from inside it.
        models_zone := prof.zone_begin("models")
        thor_render_models(thor)
        prof.zone_end(models_zone)
        draw_zone := prof.zone_begin("draw list")
        render.draw(&thor.backend, list)
        prof.zone_end(draw_zone)
        // The swap, the vsync wait and the frame-rate wait.
        swap_zone := prof.zone_begin("swap")
        platform.frame_end()
        prof.zone_end(swap_zone)

        free_all(context.temp_allocator)
    }
}

// The frame time at the 60 FPS target.
FRAME_TIME :: 1.0 / 60.0

// The longest a frame is left undrawn when nothing changes.
REDRAW_INTERVAL :: 1.0

// True when `list` draws what the window shows, so the frame needs no draw and no swap. Records the
// signature of a frame that is drawn.
thor_frame_unchanged :: proc(thor: ^Thor, list: ui.Draw_List) -> bool {
    sig, stable := render.list_signature(list)
    now         := platform.time()
    unchanged   := stable && !thor.redraw && sig == thor.frame_sig && now - thor.frame_drawn < REDRAW_INTERVAL && !thor_models_showing(thor)
    if !unchanged {
        thor.frame_sig = stable ? sig : 0
        thor.frame_drawn = now
        thor.redraw = false
    }
    return unchanged
}

shutdown :: proc(thor: ^Thor) {
    prof.scope("shutdown")
    thor_unregister_window(thor.workspace_dir)
    // An update saved the session before it started the new build, which has
    // restored from that file; a second save here would write over it.
    if !thor.relaunching {
        thor_save_session(thor)
    }
    // Before the buffers are freed: an edit younger than the autosave delay is
    // written, and a buffer the disk refuses goes to a backup.
    thor_flush_dirty_files(thor)
    delete(thor.close_prompt)
    // Stop the watcher first so no new reload jobs are queued while we drain.
    thor_shutdown_watcher(thor)
    thor_terminals_shutdown(thor)
    // A download in flight would otherwise hold the drain for the rest of the
    // archive; asked to stop, it gives up after the current slice.
    thor_cancel_update(thor)
    thor_latex_cancel_all(thor)
    thor_drain_io(thor)
    thor_free_plugin_execs(thor)

    for file in thor.open_files {
        thor_free_open_file(file, thor)
    }
    delete(thor.open_files)
    thor_welcome_recent_free(thor)
    thor_menu_recent_free(thor)
    delete(thor.menu_recent)
    delete(thor.menu_recent_items)
    delete(thor.zombie_files)
    thor_file_search_destroy(thor)
    thor_clear_update(thor)
    thor_clear_file_index(thor)
    thor_free_theme_choices(thor)
    for &view in thor.model_view {
        thor_model_view_destroy(thor, &view)
    }
    thor_markdown_view_destroy(thor, &thor.markdown_view)
    thor_latex_destroy(thor)
    thor_markdown_view_destroy(thor, &thor.completion_doc_view)
    thor_tutorial_destroy(thor)
    thor_whats_new_destroy(thor)
    strings.builder_destroy(&thor.console_backlog)
    thor_clear_plugin_commands(thor)
    delete(thor.plugin_commands)
    delete(thor.app_binds)
    thor_clear_git_status(thor)
    thor_package_problems_destroy(thor)
    delete(thor.workspace_dir)
    delete(thor.workspace_prefix)
    for path in thor.wait_files {
        delete(path)
    }
    delete(thor.wait_files)
    delete(thor.ignored_keys_reported)
    delete(thor.dock_layout)
    delete(thor.plugin_data_root)
    delete(thor.menu_target_dir)
    thor_clear_pending_deletes(thor)
    delete(thor.pending_delete_paths)
    delete(thor.delete_prompt)
    delete(thor.conflict_prompt)
    delete(thor.pending_rename_path)
    thor_clear_pending_open_folder(thor)
    delete(thor.git_branch)
    delete(thor.git_prefix)
    delete(thor.git_discard_path)
    delete(thor.git_discard_prompt)
    git_host_info_destroy(&thor.git_host)
    thor_clear_tasks(thor)
    delete(thor.active_task_name)
    delete(thor.pending_task_name)
    lang.manager_destroy(&thor.lang_manager)
    thor_lsp_probes_destroy(thor)
    thor_lsp_health_destroy(thor)
    delete(thor.lsp_install_command)
    delete(thor.lsp_install_prompt)
    delete(thor.lang_restart_id)
    delete(thor.lsp_trust_key)
    delete(thor.pending_goto_path)
    thor_clear_jump_list(thor)
    delete(thor.jump_back)
    delete(thor.jump_forward)
    delete(thor.rename_path)
    delete(thor.code_action_path)
    thor_undo_history_destroy(thor)
    delete(thor.execute_command_title)
    delete(thor.resolve_action_title)
    thor_completion_clear(thor)
    delete(thor.semantic_path)
    delete(thor.semantic_source)
    delete(thor.inlay_path)
    delete(thor.inlay_source)
    thor_nav_destroy(thor)
    thor_linked_destroy(thor)
    thor_clear_occurrences(thor)
    delete(thor.occurrences)
    delete(thor.format_path)
    delete(thor.format_range_path)
    delete(thor.on_type_path)
    delete(thor.goto_request.path)
    delete(thor.doc_symbols_request.path)
    for p in thor.format_save_queue {
        delete(p)
    }
    delete(thor.format_save_queue)
    thor_clear_edit_undo(thor)
    thor_clear_edit_redo(thor)
    thor_clear_code_actions(thor)
    delete(thor.code_actions)
    delete(thor.status_message)
    delete(thor.lsp_progress_message)
    thor_clear_doc_symbols(thor)
    delete(thor.doc_symbols)
    thor_clear_plugin_buttons(thor)
    delete(thor.plugin_buttons)
    thor_clear_plugin_panels(thor)
    delete(thor.plugin_panels)
    thor_free_retired_canvases(thor)
    delete(thor.retired_canvases)
    thor_clear_plugin_requests(thor)
    delete(thor.plugin_requests)
    delete(thor.plugin_setting_target)
    setting.destroy(&thor.config)
    plugin.manager_destroy(&thor.plugins)

    theme.destroy(&thor.theme)
    thor_palette_destroy(thor)
    thor_select_destroy(thor)
    thor_clipboard_history_save(thor)
    thor_clipboard_history_destroy(thor)
    thor_menu_destroy(thor)
    thor_settings_destroy(thor)
    thor_theme_editor_destroy(thor)
    thor_free_lua_converted(thor)
    thor_color_picker_destroy(thor)
    thor_permission_destroy(thor)
    thor_find_destroy(thor)
    thor_git_view_destroy(thor)
    thor_explorer_destroy(thor)
    for &editor in thor.editors {
        editview.editor_destroy(&editor)
    }
    thor_peek_destroy(thor)
    thor_pane_pick_cancel(thor)
    ui.destroy(&thor.ui_context)
    render.destroy(&thor.backend)
    font.shutdown()
    platform.texture_free(thor.top_logo_texture)
    platform.window_close()
    free(thor)
}

// Smallest window an edge drag leaves.
WINDOW_MIN_W             :: 480
WINDOW_MIN_H             :: 320
// Cursor travel that turns a titlebar press on a maximized window into a restore.
WINDOW_UNMAXIMIZE_TRAVEL :: 4

Window_Edge :: enum u8 {
    Left,
    Top,
    Right,
    Bottom,
}

Window_Edges :: bit_set[Window_Edge]

// An edge drag in progress; `edges` is empty when none is.
Window_Resize :: struct {
    edges:       Window_Edges,
    start_rect:  [4]f32, // x, y, w, h in desktop coordinates
    start_mouse: [2]f32, // desktop coordinates
}

// A titlebar drag in progress.
Window_Drag :: struct {
    grab:        [2]f32, // x as a share of the width, y in pixels
    anchored:    bool,   // start_pos and start_mouse are set
    handed_off:  bool,   // the window manager moves the window
    start_pos:   [2]f32, // desktop coordinates
    start_mouse: [2]f32, // desktop coordinates
}

// The cursor in desktop coordinates. A window that moves under a still cursor
// keeps the last mouse event platform saw, so the OS answer comes first.
@(private = "file")
thor_desktop_mouse :: proc() -> [2]f32 {
    if pos, ok := thor_cursor_screen(); ok {
        return pos
    }
    return platform.window_position() + platform.mouse_position()
}

// The window rect after an edge drag of `delta` from `start`. A grabbed left or
// top edge moves the origin; the opposite edge stays put at the minimum size.
window_resize_rect :: proc(start: [4]f32, delta: [2]f32, edges: Window_Edges, min_size: [2]f32) -> [4]f32 {
    x0, y0 := start[0], start[1]
    x1, y1 := start[0] + start[2], start[1] + start[3]
    if .Left in edges {
        x0 = min(x0 + delta[0], x1 - min_size[0])
    }
    if .Right in edges {
        x1 = max(x1 + delta[0], x0 + min_size[0])
    }
    if .Top in edges {
        y0 = min(y0 + delta[1], y1 - min_size[1])
    }
    if .Bottom in edges {
        y1 = max(y1 + delta[1], y0 + min_size[1])
    }
    return {x0, y0, x1 - x0, y1 - y0}
}

// The window position that keeps the grabbed point under the cursor.
window_drag_target :: proc(start_pos, start_mouse, mouse: [2]f32) -> [2]f32 {
    return start_pos + (mouse - start_mouse)
}

thor_window_drag_begin :: proc(thor: ^Thor) {
    mouse := platform.mouse_position()
    width := f32(platform.window_size().x)
    thor.window_drag = {grab = {width > 0 ? mouse.x / width : 0, mouse.y}}
    if !thor.window_maximized {
        thor_window_drag_anchor(thor)
    }
}

// Gives the drag to the window manager, else records where it starts. The
// start puts the grabbed share of the current width under the cursor, which is
// also right after a maximized window restores to a new width.
@(private = "file")
thor_window_drag_anchor :: proc(thor: ^Thor, restored := false) {
    d := &thor.window_drag
    d.start_mouse = thor_desktop_mouse()
    d.start_pos = d.start_mouse - {d.grab[0] * f32(platform.window_size().x), d.grab[1]}
    // The window manager keeps the window where it is, so a restored window goes under the cursor first.
    if restored {
        platform.window_set_position(i32(math.round(d.start_pos.x)), i32(math.round(d.start_pos.y)))
    }
    if thor_wm_begin_drag({}) {
        d.handed_off = true
        return
    }
    d.anchored = true
}

// Keeps the grabbed point under the cursor. Anchored on the desktop cursor at
// the start, not on frame deltas: on X11 the window-relative mouse of a queued
// event is stale once the window has moved, and the sum jitters.
thor_window_drag_move :: proc(thor: ^Thor) {
    d := &thor.window_drag
    if d.handed_off {
        return
    }
    if thor.window_maximized {
        mouse := platform.mouse_position()
        grab  := [2]f32{d.grab[0] * f32(platform.window_size().x), d.grab[1]}
        if abs(mouse.x - grab[0]) > WINDOW_UNMAXIMIZE_TRAVEL || abs(mouse.y - grab[1]) > WINDOW_UNMAXIMIZE_TRAVEL {
            thor_toggle_maximize(thor)
            d.anchored = false
        }
        return
    }
    // The restored size lands a frame after the toggle.
    if !d.anchored {
        thor_window_drag_anchor(thor, restored = true)
        return
    }
    t      := window_drag_target(d.start_pos, d.start_mouse, thor_desktop_mouse())
    pos    := platform.window_position()
    target := [2]i32{i32(math.round(t.x)), i32(math.round(t.y))}
    // A move of zero still costs an X11 round trip.
    if target != {i32(math.round(pos.x)), i32(math.round(pos.y))} {
        platform.window_set_position(target[0], target[1])
    }
}

thor_window_resize_begin :: proc(thor: ^Thor, edges: Window_Edges) {
    if thor_wm_begin_drag(edges) {
        thor.window_resize = {}
        return
    }
    pos := platform.window_position()
    thor.window_resize = {
        edges = edges,
        start_rect = {pos.x, pos.y, f32(platform.window_size().x), f32(platform.window_size().y)},
        start_mouse = thor_desktop_mouse(),
    }
}

thor_window_resize_move :: proc(thor: ^Thor) {
    r := &thor.window_resize
    if r.edges == {} {
        return
    }
    rect := window_resize_rect(r.start_rect, thor_desktop_mouse() - r.start_mouse, r.edges, {WINDOW_MIN_W, WINDOW_MIN_H})
    pos  := platform.window_position()
    x, y := i32(math.round(rect[0])), i32(math.round(rect[1]))
    w, h := i32(math.round(rect[2])), i32(math.round(rect[3]))
    if x != i32(math.round(pos.x)) || y != i32(math.round(pos.y)) {
        platform.window_set_position(x, y)
    }
    if w != platform.window_size().x || h != platform.window_size().y {
        platform.window_set_size(w, h)
    }
}

thor_window_resize_end :: proc(thor: ^Thor) {
    thor.window_resize = {}
}

// Whether the edges take a drag: an undecorated window has no OS border, but a
// maximized or fullscreen one has nothing to resize.
thor_window_resizable :: proc(thor: ^Thor) -> bool {
    return !thor.window_maximized && !platform.window_covers_screen()
}
