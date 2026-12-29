// One language server: its process, its handshake, its documents and its death.
//
// Three threads meet here: the main thread only queues document events; a worker in `resolve` waits
// for a start, then sends its request; one pump thread per server spawns, handshakes, drains the
// outbox and restarts. `state` and `caps` are published with `sync.atomic_store`; `caps` is written
// once before .Ready, so `supports` reads it with no lock.
//
// Lock order: `conn_lock` (shared for a whole round trip, exclusive when the pump replaces a dead
// connection), then `docs_mutex`. A send under either only queues. `push_mutex` is never held with
// either; `status_mutex` is a leaf.
package lsp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import lang ".."
import "../../shell"

// How long a start may take before the server is given up on. A cold clangd
// indexing a large project answers `initialize` well inside it.
DEADLINE_START :: 10 * time.Second

// How long `shutdown` may take before the process is killed instead.
DEADLINE_EXIT :: 2 * time.Second

// pushes is compacted (its drained prefix dropped) once push_head crosses this,
// instead of on every server_poll, so a chatty server pays one memmove per
// batch of takes rather than one per take.
@(private)
PUSH_COMPACT :: 64

// How long a workspace/applyEdit waits for the main thread to apply it before
// answering "applied":false on its own. Bounded so a server that sends one
// while the editor is busy (or language intelligence is off, so nothing ever
// drains the push) is not left hanging past a normal interactive deadline.
APPLY_EDIT_TIMEOUT :: 3 * time.Second

// How many times a server that died on its own is started again, and the wait
// before each. A server that crashes on the file the user is editing would
// otherwise be restarted forever.
RESTART_LIMIT :: 3
RESTART_BACKOFF := [RESTART_LIMIT]time.Duration{1 * time.Second, 4 * time.Second, 16 * time.Second}

// How many deadline misses in a row put a ready server on hold, and for how long
// it then gets no request. A reply, a restart or the cooldown ending clears it.
LATCH_STREAK   :: 3
LATCH_COOLDOWN :: 30 * time.Second

// How often a waiting worker looks at the state again.
@(private)
READY_SLICE :: 5 * time.Millisecond

Server_State :: enum {
    Idle,     // nothing has needed it yet
    Starting, // the pump has it; the handshake is running
    Ready,
    Stopping,
    Crashed, // it died and is waiting out its backoff
    Failed,  // it will not be started again this session
}

// One document event on its way to the server. The source is copied because the
// buffer it came from is borrowed for the call only.
@(private)
Doc_Notice :: struct {
    event:    lang.Doc_Event,
    path:     string, // owned
    source:   string, // owned; empty for Saved and Closed
    revision: u64,
}

Server :: struct {
    config:           ^Server_Config, // borrowed from the Client's Config
    workspace:        string,         // owned
    trigger:          string,         // owned; the file that first needed the server
    root:             string,         // owned; chosen by the pump at the first launch; guarded by status_mutex
    folders:          string,         // owned; the workspaceFolders array, as JSON text
    // Must be the Manager's allocator: a pushed result is built here and freed by
    // lang.result_free, which uses the Manager's.
    allocator:        runtime.Allocator,
    state:            Server_State,               // atomic
    // The admin gate the settings own. config.enabled/config.features seed it in
    // server_create and state nothing after that, so a server turned off in
    // lsp.lua can be turned back on in Settings. Atomic: resolve (worker
    // thread) reaches it through client_servers_for.
    admin_enabled:    bool,                       // atomic
    // The per-kind half of that gate, seeded from config.features. Atomic:
    // server_supports runs main-thread only, but this is set from the same
    // settings path as admin_enabled.
    admin_features:   bit_set[lang.Request_Kind], // atomic
    caps:             Capabilities,               // written before state becomes .Ready, never after
    caps_set:         bool,                       // pump thread only
    // What the server registered after the handshake. A leaf lock: the reader thread
    // writes, the main thread matches watched files.
    reg_mutex:        sync.Mutex,
    registrations:    [dynamic]Registration,      // owned; guarded by reg_mutex
    dyn_kinds:        bit_set[lang.Request_Kind], // atomic; the union of the registered kinds
    watching:         bool,                       // atomic; a file watcher is registered
    // The pump, and the lock that makes two starters one.
    start_mutex:      sync.Mutex,
    started:          bool,           // guarded by start_mutex
    pump:             ^thread.Thread, // owned; guarded by start_mutex
    stopping:         bool,           // atomic
    conn:             ^Conn,          // owned; guarded by conn_lock
    conn_lock:        sync.RW_Mutex,  // shared by a request in flight, taken by a swap
    // The outbox. `wake` is posted for every entry, so a pump waiting out its
    // slice leaves it at once.
    out_mutex:        sync.Mutex,
    outbox:           [dynamic]Doc_Notice,     // owned
    watched:          [dynamic]Watched_Change, // owned; guarded by out_mutex
    wake:             sync.Sema,
    // The documents the server knows about. The pump thread and a worker in
    // `resolve` both reach them, so every read and write is under `docs_mutex`;
    // the main thread needs it only before it has joined the pump.
    docs_mutex:       sync.Mutex,
    docs:             [dynamic]^Document, // owned; guarded by docs_mutex
    // What the server published without being asked, decoded by the pump and
    // taken by the main thread through the backend's poll.
    push_mutex:       sync.Mutex,
    pushes:           [dynamic]lang.Result, // owned; guarded by push_mutex
    push_head:        int,                  // read cursor into pushes; guarded by push_mutex
    // What a status read takes. The pump writes all three; the main thread reads
    // them, so a plain field would be a race. A leaf lock, held for the copy only.
    status_mutex:     sync.Mutex,
    restarts:         int,           // guarded by status_mutex
    last_error:       string,        // owned; guarded by status_mutex; "" until one start failed
    misses:           [2]int,        // deadline misses in a row, interactive then heavy; guarded by status_mutex
    latched:          bool,          // guarded by status_mutex
    latched_at:       time.Tick,     // guarded by status_mutex
    deadline_percent: int,           // test hook: scales every request deadline; 0 is 100
    latch_cooldown:   time.Duration, // test hook: 0 is LATCH_COOLDOWN
    // How the process is opened, and what it is opened from. The default starts
    // the configured command; a test replaces it with a scripted server running
    // in this process, which is what makes the lifetime testable with no server
    // installed on any of the four CI platforms.
    open:             proc(s: ^Server) -> (Transport, bool),
    open_data:        rawptr, // borrowed by `open`
}

// A server that is not running. `config` is borrowed and must outlive it.
server_create :: proc(config: ^Server_Config, workspace: string, allocator := context.allocator) -> ^Server {
    s := new(Server, allocator)
    s.config = config
    s.workspace = strings.clone(workspace, allocator)
    s.allocator = allocator
    s.state = .Idle
    s.admin_enabled = config.enabled
    s.admin_features = config.features
    s.outbox = make([dynamic]Doc_Notice, allocator)
    s.watched = make([dynamic]Watched_Change, allocator)
    s.registrations = make([dynamic]Registration, allocator)
    s.docs = make([dynamic]^Document, allocator)
    s.pushes = make([dynamic]lang.Result, allocator)
    s.open = server_open_child
    return s
}

server_state :: proc(s: ^Server) -> Server_State {
    return sync.atomic_load(&s.state)
}

// What to call a state in the interface.
server_state_name :: proc(state: Server_State) -> string {
    switch state {
    case .Idle:
        return "Not started"
    case .Starting:
        return "Starting"
    case .Ready:
        return "Ready"
    case .Stopping:
        return "Stopping"
    case .Crashed:
        return "Restarting"
    case .Failed:
        return "Failed"
    }
    return "Unknown"
}

// The project root the pump chose, "" until the first launch. Cloned, because
// the pump owns the field and may replace it.
@(private)
server_root_copy :: proc(s: ^Server, allocator: runtime.Allocator) -> string {
    sync.guard(&s.status_mutex)
    return strings.clone(s.root, allocator)
}

// Why the server last stopped answering, "" while it never has.
@(private)
server_last_error :: proc(s: ^Server, allocator: runtime.Allocator) -> string {
    sync.guard(&s.status_mutex)
    return strings.clone(s.last_error, allocator)
}

server_admin_enabled :: proc(s: ^Server) -> bool {
    return sync.atomic_load(&s.admin_enabled)
}

server_set_admin_enabled :: proc(s: ^Server, enabled: bool) {
    sync.atomic_store(&s.admin_enabled, enabled)
}

server_admin_features :: proc(s: ^Server) -> bit_set[lang.Request_Kind] {
    return sync.atomic_load(&s.admin_features)
}

server_set_admin_features :: proc(s: ^Server, features: bit_set[lang.Request_Kind]) {
    sync.atomic_store(&s.admin_features, features)
}

// Makes sure a pump exists, without waiting for it. `path` is the file that
// needed the server, which is what its root is looked for above. False means the
// server is done for this session.
server_start :: proc(s: ^Server, path: string) -> bool {
    #partial switch server_state(s) {
    case .Failed, .Stopping:
        return false
    case .Starting, .Ready, .Crashed:
        return true
    }

    sync.guard(&s.start_mutex)
    if s.started || sync.atomic_load(&s.state) != .Idle {
        return sync.atomic_load(&s.state) != .Failed
    }
    // The root is found by the pump: it stats every marker up every ancestor
    // directory, which the main thread must not wait for.
    s.trigger = strings.clone(path, s.allocator)
    sync.atomic_store(&s.state, .Starting)
    s.started = true

    // The pump inherits this context for its logger and its allocator.
    pump_context := context
    pump_context.allocator = s.allocator
    s.pump = thread.create_and_start_with_poly_data(s, server_pump, pump_context)
    return true
}

// Starts the server and waits for the handshake. Called on a worker thread, which
// may block; false means it will not answer. A cancelled request gives up at
// once, so a quit does not wait out the whole start deadline behind a worker.
server_ensure_started :: proc(s: ^Server, req: ^lang.Request) -> bool {
    if !server_start(s, req.path) {
        return false
    }
    start := time.tick_now()
    for time.tick_since(start) < DEADLINE_START {
        if lang.request_cancelled(req) {
            return false
        }
        #partial switch server_state(s) {
        case .Ready:
            return true
        case .Failed, .Stopping:
            return false
        }
        time.sleep(READY_SLICE)
    }
    return false
}

// True when the server is running and its reply or a later registration said it answers `kind`. While the
// handshake runs the answer is yes for everything it is configured for:
// otherwise the first requests after a start are swallowed and the user learns
// that a feature works only on the second try. Main thread, no lock.
server_supports :: proc(s: ^Server, kind: lang.Request_Kind) -> bool {
    if kind not_in server_admin_features(s) {
        return false
    }
    #partial switch server_state(s) {
    case .Idle, .Starting, .Crashed:
        return true
    case .Ready:
        return kind in s.caps.kinds || kind in sync.atomic_load(&s.dyn_kinds)
    }
    return false
}

// Queues a document event and returns. Main thread: it must never wait on a
// server, so nothing here touches the connection.
server_notify :: proc(s: ^Server, event: lang.Doc_Event, path, source: string, revision: u64) {
    #partial switch server_state(s) {
    case .Failed, .Stopping:
        return
    }
    if event == .Opened {
        server_start(s, path)
    }

    notice := Doc_Notice{event = event, path = strings.clone(path, s.allocator), revision = revision}
    if event == .Opened || event == .Changed {
        notice.source = strings.clone(source, s.allocator)
    }

    sync.lock(&s.out_mutex)
    // A change that has not been sent yet is replaced by the newer one: only the
    // last text is worth sending, and a stalled server must not grow the queue
    // for every keystroke. Only the file's last queued event may be folded into —
    // folding past a close would send the new text before the file was closed.
    replaced := false
    if event == .Changed {
        #reverse for &queued in s.outbox {
            if !lang.path_equal(queued.path, path) {
                continue
            }
            if queued.event == .Changed {
                delete(queued.source, s.allocator)
                queued.source = notice.source
                queued.revision = notice.revision
                replaced = true
            }
            break
        }
    }
    if replaced {
        delete(notice.path, s.allocator)
    } else {
        append(&s.outbox, notice)
    }
    sync.unlock(&s.out_mutex)
    sync.sema_post(&s.wake)
}

// Ends the server: the pump leaves, the protocol's own goodbye is sent, and the
// process is killed if it does not go. Main thread, once, with no worker in
// flight.
server_stop :: proc(s: ^Server) {
    sync.atomic_store(&s.stopping, true)
    sync.atomic_store(&s.state, .Stopping)

    sync.lock(&s.start_mutex)
    pump := s.pump
    s.pump = nil
    s.started = false
    sync.unlock(&s.start_mutex)

    if pump != nil {
        sync.sema_post(&s.wake)
        thread.join(pump)
        thread.destroy(pump)
    }
    // The pump is gone, so the connection and the documents are this thread's.
    if s.conn != nil {
        server_goodbye(s)
        sync.rw_mutex_lock(&s.conn_lock)
        conn := s.conn
        s.conn = nil
        conn_destroy(conn)
        sync.rw_mutex_unlock(&s.conn_lock)
    }
}

// Stops the server and puts it back where server_create left it, so the next
// document event or request starts a fresh process. Same precondition as
// server_stop — main thread, no worker in flight — because it is server_stop
// that does the work; `stopping` is a one-way latch everywhere else, and this is
// the one place it is released.
//
// The documents are kept: server_launch opens them all again, which is what
// makes a restart invisible above this line. So are `caps`, which `supports`
// reads with no lock and the same program would only re-advertise. The give-up
// a crash loop reached is cleared — a manual restart is the user overruling it.
server_restart :: proc(s: ^Server) {
    server_stop(s)

    sync.lock(&s.start_mutex)
    s.started = false
    sync.unlock(&s.start_mutex)

    delete(s.trigger, s.allocator)
    s.trigger = ""

    sync.lock(&s.status_mutex)
    s.restarts = 0
    delete(s.last_error, s.allocator)
    s.last_error = ""
    s.misses = {}
    s.latched = false
    sync.unlock(&s.status_mutex)

    // Both belong to the process that just went: queued events the new one gets
    // through the document re-open, and pushes (diagnostics) about its own text.
    server_drop_outbox(s)

    sync.lock(&s.push_mutex)
    for &res in s.pushes[s.push_head:] {
        server_drop_push(s, &res)
    }
    clear(&s.pushes)
    s.push_head = 0
    sync.unlock(&s.push_mutex)

    sync.atomic_store(&s.stopping, false)
    sync.atomic_store(&s.state, .Idle)
}

// Frees the server. server_stop must have run.
server_destroy :: proc(s: ^Server) {
    for doc in s.docs {
        document_destroy(doc)
        free(doc, s.allocator)
    }
    delete(s.docs)
    for &res in s.pushes[s.push_head:] {
        server_drop_push(s, &res)
    }
    delete(s.pushes)
    capabilities_destroy(&s.caps)
    server_drop_outbox(s)
    delete(s.outbox)
    server_registrations_clear(s)
    delete(s.registrations)
    delete(s.watched)
    delete(s.workspace, s.allocator)
    delete(s.trigger, s.allocator)
    delete(s.root, s.allocator)
    delete(s.last_error, s.allocator)
    delete(s.folders, s.allocator)
    free(s, s.allocator)
}

// The pump. It owns the connection and the documents for its whole life.
@(private)
server_pump :: proc(s: ^Server) {
    // core:thread frees a thread's temp arena only for a thread it gave the
    // default context to, and this one inherited its starter's. Logging and the
    // process spawn both allocate from it, so the pump frees it itself.
    defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
        runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
    }

    for {
        launched, spawned := server_launch(s)
        if sync.atomic_load(&s.stopping) {
            return
        }
        // A program that did not spawn is not there; trying again finds the same.
        if !launched && !spawned {
            sync.atomic_store(&s.state, .Failed)
            server_drop_outbox(s)
            return
        }
        if launched {
            server_clear_latch(s)
            sync.atomic_store(&s.state, .Ready)
            log.debugf("lsp: %s started, answering %v", s.config.id, s.caps.kinds)

            server_serve(s)
            if sync.atomic_load(&s.stopping) {
                return
            }
            // The connection ended without anyone asking it to.
            server_teardown(s)
        }

        restarts := server_restarts(s)
        if restarts >= RESTART_LIMIT {
            log.warnf("lsp: %s failed %d times and will not be started again", s.config.id, restarts + 1)
            // A failed handshake keeps its own message, which names the cause.
            if launched {
                server_note_error(s, fmt.tprintf("stopped answering %d times and will not be started again", restarts + 1))
            }
            sync.atomic_store(&s.state, .Failed)
            server_drop_outbox(s)
            return
        }
        sync.atomic_store(&s.state, .Crashed)
        if launched {
            log.warnf("lsp: %s died; restarting", s.config.id)
            server_note_error(s, "stopped answering; restarting")
        }
        if !server_backoff(s, RESTART_BACKOFF[restarts]) {
            return
        }
        sync.lock(&s.status_mutex)
        s.restarts += 1
        sync.unlock(&s.status_mutex)
        sync.atomic_store(&s.state, .Starting)
    }
}

// How many times the server has been started again after dying.
@(private)
server_restarts :: proc(s: ^Server) -> int {
    sync.guard(&s.status_mutex)
    return s.restarts
}

// Index into Server.misses: interactive requests 0, whole-file ones 1.
@(private)
miss_class :: proc(kind: lang.Request_Kind) -> int {
    return request_deadline(kind, 100) == DEADLINE_HEAVY ? 1 : 0
}

// True while the server is on hold after repeated deadline misses. The hold ends
// by itself once the cooldown has passed.
server_latched :: proc(s: ^Server) -> bool {
    sync.guard(&s.status_mutex)
    if !s.latched {
        return false
    }
    cooldown := s.latch_cooldown > 0 ? s.latch_cooldown : LATCH_COOLDOWN
    if time.tick_since(s.latched_at) >= cooldown {
        s.latched = false
        s.misses = {}
        return false
    }
    return true
}

@(private)
server_clear_latch :: proc(s: ^Server) {
    sync.guard(&s.status_mutex)
    s.latched = false
    s.misses = {}
}

// A reply of any kind, an error included, proves the server is alive.
@(private)
server_note_answered :: proc(s: ^Server, kind: lang.Request_Kind) {
    sync.guard(&s.status_mutex)
    s.misses[miss_class(kind)] = 0
}

// A request that ran out its deadline. LATCH_STREAK of them in a row, with no
// reply of the same class between, put the server on hold.
@(private)
server_note_missed :: proc(s: ^Server, kind: lang.Request_Kind) {
    if sync.atomic_load(&s.state) != .Ready {
        return
    }
    sync.lock(&s.status_mutex)
    class := miss_class(kind)
    s.misses[class] += 1
    tripped := s.misses[class] >= LATCH_STREAK && !s.latched
    if tripped {
        s.latched = true
        s.latched_at = time.tick_now()
    }
    sync.unlock(&s.status_mutex)
    if tripped {
        log.warnf("lsp: %s is not answering in time; no requests for a while", s.config.id)
        server_note_error(s, "not answering in time; paused")
    }
}

// Records why a start or a connection ended, replacing what was there. The pump
// calls it at the moment the reason is known — a status read must never reach
// for the connection itself, since conn_lock is held shared for a whole round
// trip and a read of it could wait out a request.
@(private)
server_note_error :: proc(s: ^Server, text: string) {
    message := strings.clone(text, s.allocator)
    sync.lock(&s.status_mutex)
    delete(s.last_error, s.allocator)
    s.last_error = message
    sync.unlock(&s.status_mutex)
}

// Spawns the process and runs the handshake. The documents of a server that died
// are opened again, so a restart is invisible above this line. `spawned` is false
// when the process did not start.
@(private)
server_launch :: proc(s: ^Server) -> (launched: bool, spawned: bool) {
    if s.root == "" {
        root := server_root(s, s.trigger)
        s.folders = folders_json(root, s.allocator)
        sync.lock(&s.status_mutex)
        s.root = root
        sync.unlock(&s.status_mutex)
    }
    transport, opened := s.open(s)
    if !opened {
        // The two ways a start fails read the same from here, so the message
        // names the one the user can act on: an uninstalled server.
        log.warnf("lsp: %s did not start (%v)", s.config.id, s.config.command)
        if _, found := executable_find(s.config.command[0], s.workspace, context.temp_allocator); found {
            server_note_error(s, fmt.tprintf("%s could not be started", s.config.command[0]))
        } else {
            server_note_error(s, fmt.tprintf("%s was not found on PATH", s.config.command[0]))
        }
        return false, false
    }
    conn := conn_start(
        transport,
        s.allocator,
        Conn_Answers{
            settings = s.config.settings,
            folders = s.folders,
            apply_edit = server_apply_edit,
            apply_edit_data = s,
            register = server_register,
            register_data = s,
        },
    )
    sync.rw_mutex_lock(&s.conn_lock)
    s.conn = conn
    sync.rw_mutex_unlock(&s.conn_lock)

    params      := initialize_params(s)
    // A stop cancels the handshake, so it does not wait out the deadline.
    result, err := conn_call(s.conn, "initialize", params, DEADLINE_START, &s.stopping)
    delete(params, s.allocator)
    if err != .None {
        tail := conn_stderr_tail(s.conn, s.allocator)
        log.warnf("lsp: %s did not answer initialize (%v) %s", s.config.id, err, tail)
        // Snapshotted here rather than read live later: conn_lock is held shared
        // for a whole round trip, and the connection is about to be torn down.
        server_note_error(s, fmt.tprintf("did not answer initialize (%v) %s", err, strings.trim_space(tail)))
        delete(tail, s.allocator)
        conn_free_value(s.conn, result)
        server_teardown(s)
        return false, true
    }
    // Decoded from the first handshake only. `supports` reads this with no lock,
    // so a restart must not write it again: the same program advertises the same
    // capabilities, and a re-decode would only make the read a race.
    if !s.caps_set {
        s.caps = capabilities_decode(result, s.allocator)
        s.caps_set = true
    }
    conn_free_value(s.conn, result)

    sent := server_send(s, "initialized", "{}")
    if sent && s.config.settings != "" {
        settings := strings.concatenate({`{"settings":`, s.config.settings, "}"}, s.allocator)
        sent = server_send(s, "workspace/didChangeConfiguration", settings)
        delete(settings, s.allocator)
    }
    if !sent {
        server_note_error(s, "closed the connection during the handshake")
        server_teardown(s)
        return false, true
    }
    sync.lock(&s.docs_mutex)
    for doc in s.docs {
        server_send_open(s, doc, language_id_for_path(doc.path))
    }
    sync.unlock(&s.docs_mutex)
    return true, true
}

// Drains the outbox until the server is stopped or the connection ends.
@(private)
server_serve :: proc(s: ^Server) {
    for !sync.atomic_load(&s.stopping) {
        if conn_state(s.conn) == .Closed {
            return
        }
        server_flush(s)
        server_drain_pushes(s)
        free_all(context.temp_allocator) // this thread's own arena; nothing here outlives a slice
        sync.sema_wait_with_timeout(&s.wake, POLL_SLICE)
    }
}

// The reply a server sending workspace/applyEdit is blocked on, shared by the
// pump thread (which answers within APPLY_EDIT_TIMEOUT) and the main thread
// (which may apply it and call back through lang.Result.on_applied). `refs`
// starts at 2, so it outlives whichever side finishes first.
@(private)
Apply_Wait :: struct {
    done:      sync.Sema,
    applied:   bool,
    allocator: runtime.Allocator,
    refs:      int, // atomic
    // Atomic: APPLY_OPEN, then APPLY_TAKEN by the main thread or APPLY_EXPIRED by the reader.
    claim:     int,
}

@(private)
APPLY_OPEN :: 0
@(private)
APPLY_TAKEN :: 1
@(private)
APPLY_EXPIRED :: 2

@(private)
apply_wait_release :: proc(wait: ^Apply_Wait) {
    if sync.atomic_sub(&wait.refs, 1) == 1 {
        free(wait, wait.allocator)
    }
}

// lang.Result.on_applied for a pushed Apply_Edit: wakes the pump thread waiting
// in server_apply_edit. May run after that wait timed out, which is harmless —
// the post lands on a semaphore nobody takes again, and apply_wait_release still
// frees the struct once both sides are through.
@(private)
lsp_apply_done :: proc(token: rawptr, applied: bool) {
    wait := cast(^Apply_Wait)token
    wait.applied = applied
    sync.sema_post(&wait.done)
    apply_wait_release(wait)
}

// Conn_Answers.apply_edit: decodes a server's workspace/applyEdit and routes
// it through the push channel for a main-thread apply, same all-or-nothing
// applier Rename and Code Actions already go through. Reader thread; blocks
// up to APPLY_EDIT_TIMEOUT. `data` is the owning Server.
@(private)
server_apply_edit :: proc(data: rawptr, params: json.Value) -> bool {
    s := cast(^Server)data
    if !server_admin_enabled(s) || .Apply_Edit not_in server_admin_features(s) {
        return false
    }
    object, is_object := params.(json.Object)
    if !is_object {
        return false
    }
    edit_value, has_edit := object["edit"]
    if !has_edit {
        return false
    }

    // No live request: a workspace/applyEdit is server-initiated, not the
    // answer to anything Thor asked. An empty path never matches a real file
    // in resolve_range/ask_source, so every edit resolves through the
    // server's held documents or disk, same as a file the request did not
    // itself name.
    req := lang.Request{}
    ask := Ask{
        server = s,
        req = &req,
        texts = make(map[string]string, allocator = context.temp_allocator),
        raws = make(map[string]^Line_Index, allocator = context.temp_allocator),
    }

    edits        := make([dynamic]lang.Text_Edit, s.allocator)
    resource_ops := make([dynamic]lang.Resource_Op, s.allocator)
    if !decode_workspace_edit(&ask, edit_value, &edits, &resource_ops) {
        delete(edits)
        delete(resource_ops)
        return false
    }
    if len(edits) == 0 && len(resource_ops) == 0 {
        delete(edits)
        delete(resource_ops)
        return true // an edit that touches nothing is trivially applied
    }
    // Result.edits promises ascending (path, start); the server sends what it
    // likes. The applier splices a closed file by that order, as decode_rename
    // also sorts for.
    slice.sort_by(edits[:], proc(a, b: lang.Text_Edit) -> bool {
        if a.path != b.path {
            return a.path < b.path
        }
        return a.start < b.start
    })

    wait := new(Apply_Wait, s.allocator)
    wait.allocator = s.allocator
    wait.refs = 2

    sync.lock(&s.push_mutex)
    append(&s.pushes, lang.Result{kind = .Apply_Edit, ok = true, edits = edits, resource_ops = resource_ops, token = wait, on_applied = lsp_apply_done})
    sync.unlock(&s.push_mutex)

    got := sync.sema_wait_with_timeout(&wait.done, APPLY_EDIT_TIMEOUT)
    if !got {
        // An expired edit is never applied. One the main thread took is being applied now.
        if _, expired := sync.atomic_compare_exchange_strong(&wait.claim, APPLY_OPEN, APPLY_EXPIRED); !expired {
            sync.sema_wait(&wait.done)
            got = true
        }
    }
    applied := got && wait.applied
    apply_wait_release(wait)
    return applied
}

// Turns what the server pushed into results the main thread takes with
// server_poll. A method nothing here reads is dropped, or a server that logs on
// every keystroke grows the queue without bound. The pump drains it because the
// pump owns the connection: a main-thread drain would read `conn` while a restart
// replaces it.
@(private)
server_drain_pushes :: proc(s: ^Server) {
    for {
        note, ok := conn_take_notification(s.conn)
        if !ok {
            return
        }
        // The admin gate, which a push would otherwise walk around. The settings
        // own it, so turning Diagnostics off for one server stops its pushes too.
        // The advertised capabilities are not asked: publishDiagnostics needs none.
        // A server turned off in Settings is not polled, so what it pushes is dropped.
        features := server_admin_enabled(s) ? server_admin_features(s) : {}
        if note.method == "textDocument/publishDiagnostics" && .Diagnostics in features {
            if res, decoded := decode_publish_diagnostics(s, note.params); decoded {
                sync.lock(&s.push_mutex)
                append(&s.pushes, res)
                sync.unlock(&s.push_mutex)
            }
        }
        if note.method == "$/progress" && .Progress in features {
            if res, decoded := decode_progress(note.params); decoded {
                sync.lock(&s.push_mutex)
                append(&s.pushes, res)
                sync.unlock(&s.push_mutex)
            }
        }
        if note.method == "window/logMessage" {
            server_log_message(s, note.params)
        }
        if note.method == "window/showMessage" && .Message in features {
            if text, type, decoded := decode_message(note.params); decoded {
                server_push_message(s, text, type == 1)
            }
        }
        conn_free_notification(s.conn, note)
    }
}

// Writes a window/logMessage to the editor log under the server id.
@(private)
server_log_message :: proc(s: ^Server, params: json.Value) {
    text, type, ok := decode_message(params)
    if !ok {
        return
    }
    text = strings.trim_right_space(text)
    switch type {
    case 1:
        log.errorf("lsp %s: %s", s.config.id, text)
    case 2:
        log.warnf("lsp %s: %s", s.config.id, text)
    case 3:
        log.infof("lsp %s: %s", s.config.id, text)
    case:
        log.debugf("lsp %s: %s", s.config.id, text)
    }
}

// Queues a window/showMessage. A message the main thread has not taken yet is
// replaced, so a server that repeats itself cannot grow the queue.
@(private)
server_push_message :: proc(s: ^Server, text: string, is_error: bool) {
    sync.guard(&s.push_mutex)
    for &pending in s.pushes[s.push_head:] {
        if pending.kind == .Message {
            delete(pending.message.text, s.allocator)
            pending.message = {strings.clone(text, s.allocator), is_error}
            return
        }
    }
    append(&s.pushes, lang.Result{kind = .Message, ok = true, message = {strings.clone(text, s.allocator), is_error}})
}

// Takes the oldest decoded push. Main thread, called until it answers false.
// Advances a read cursor instead of shifting the array on every take — an
// ordered_remove(0) per call is an O(n) memmove, O(n²) per frame for a server
// that pushes fast. The drained prefix is dropped in one copy once push_head
// crosses PUSH_COMPACT, or at once when the cursor catches up to the end.
@(private)
server_poll :: proc(s: ^Server, res: ^lang.Result) -> bool {
    sync.guard(&s.push_mutex)
    for s.push_head < len(s.pushes) && !server_claim_push(s, &s.pushes[s.push_head]) {
        server_drop_push(s, &s.pushes[s.push_head])
        s.push_head += 1
    }
    if s.push_head >= len(s.pushes) {
        clear(&s.pushes)
        s.push_head = 0
        return false
    }
    res^ = s.pushes[s.push_head]
    s.push_head += 1
    if s.push_head >= len(s.pushes) {
        clear(&s.pushes)
        s.push_head = 0
    } else if s.push_head >= PUSH_COMPACT {
        remaining := len(s.pushes) - s.push_head
        copy(s.pushes[:remaining], s.pushes[s.push_head:])
        resize(&s.pushes, remaining)
        s.push_head = 0
    }
    return true
}

// Claims a push for the main thread. An Apply_Edit the reader already answered is refused.
@(private)
server_claim_push :: proc(s: ^Server, res: ^lang.Result) -> bool {
    if res.kind != .Apply_Edit {
        return true
    }
    wait     := cast(^Apply_Wait)res.token
    _, taken := sync.atomic_compare_exchange_strong(&wait.claim, APPLY_OPEN, APPLY_TAKEN)
    return taken
}

// Frees a push nobody took: Diagnostics, Progress and Apply_Edit are the only
// kinds ever queued. An undrained Apply_Edit still has a reader thread
// waiting on its reply (server_apply_edit) — answering it "not applied"
// through the same on_applied path a real apply would use is what lets that
// wait's refcount reach 0 and free the Apply_Wait, instead of leaking it.
@(private)
server_drop_push :: proc(s: ^Server, res: ^lang.Result) {
    delete(res.report.scope, s.allocator)
    delete(res.report.source, s.allocator)
    for item in res.report.items {
        delete(item.path, s.allocator)
        delete(item.message, s.allocator)
    }
    delete(res.report.items)
    delete(res.progress.message, s.allocator)
    delete(res.message.text, s.allocator)
    if res.kind == .Apply_Edit {
        for edit in res.edits {
            delete(edit.path, s.allocator)
            delete(edit.old_text, s.allocator)
            delete(edit.new_text, s.allocator)
        }
        delete(res.edits)
        for op in res.resource_ops {
            delete(op.path, s.allocator)
            delete(op.new_path, s.allocator)
        }
        delete(res.resource_ops)
        if res.on_applied != nil {
            res.on_applied(res.token, false)
        }
    }
}

@(private)
server_flush :: proc(s: ^Server) {
    for {
        sync.lock(&s.out_mutex)
        if len(s.outbox) == 0 {
            sync.unlock(&s.out_mutex)
            server_send_watched(s)
            return
        }
        notice := s.outbox[0]
        ordered_remove(&s.outbox, 0)
        sync.unlock(&s.out_mutex)

        server_apply(s, notice)
        notice_destroy(s, &notice)
    }
}

// One document event, as the notification the server expects. A capability the
// server did not advertise is not sent: a server that asked for no sync gets no
// sync.
@(private)
server_apply :: proc(s: ^Server, notice: Doc_Notice) {
    sync.guard(&s.docs_mutex)
    switch notice.event {
    case .Opened, .Changed:
        server_publish(s, notice.path, notice.source, notice.revision)
    case .Saved:
        doc, found := server_find(s, notice.path)
        if !found || !doc.open || !s.caps.saves {
            return
        }
        params := did_save_params(doc, s.caps.save_text, s.allocator)
        _ = server_send(s, "textDocument/didSave", params)
        delete(params, s.allocator)
    case .Closed:
        doc, found := server_find(s, notice.path)
        if !found {
            return
        }
        if doc.open && s.caps.open_close {
            params := did_identify_params(doc, s.allocator)
            _ = server_send(s, "textDocument/didClose", params)
            delete(params, s.allocator)
        }
        server_forget(s, doc)
    }
}

// Moves the server's copy of one file to `source`, as a didOpen or a didChange.
// Text the server already has is not sent again: the revision is monotonic per
// file, so an older one is a queued event a request already overtook. The caller
// holds docs_mutex.
@(private)
server_publish :: proc(s: ^Server, path, source: string, revision: u64) {
    doc, found := server_find(s, path)
    if found && doc.open && revision <= doc.revision {
        return
    }

    // The incremental range is computed against the document's text and
    // Line_Index as they stand *before* the update — server_document below
    // overwrites both — so this has to run first. Only the resulting ints and
    // the replacement substring (borrowed from `source`, which outlives this
    // call) survive past it.
    incremental := found && doc.open && s.caps.sync_incremental
    start_line, start_char, end_line, end_char := 0, 0, 0, 0
    replacement := ""
    if incremental {
        start, old_end, new_end := source_edit(doc.text, source)
        start_line, start_char = position_from_offset(&doc.lines, start)
        end_line, end_char = position_from_offset(&doc.lines, old_end)
        replacement = source[start:new_end]
    }

    doc = server_document(s, path, source, revision)
    if !doc.open {
        server_send_open(s, doc, language_id_for_path(path))
        return
    }
    if !s.caps.changes {
        return
    }
    params: string
    if incremental {
        params = did_change_incremental_params(doc, start_line, start_char, end_line, end_char, replacement, s.allocator)
    } else {
        params = did_change_params(doc, s.allocator)
    }
    if !server_send(s, "textDocument/didChange", params) {
        doc.open = false // the next start opens it with the whole text
    }
    delete(params, s.allocator)
}

// Makes the server's copy of the request's file match `req.source` before a
// position is sent against it. The pump drains the outbox on its own schedule, so
// a request that trusted it could name a position in text the server does not
// have. Worker thread, holding conn_lock shared.
@(private)
server_sync_document :: proc(s: ^Server, req: ^lang.Request) {
    sync.guard(&s.docs_mutex)
    server_publish(s, req.path, req.source, req.revision)
}

// The byte range a server's two positions name in a document it already holds,
// converted against that document's own text. False when it holds no such
// document. Worker thread; nothing escapes the lock.
@(private)
server_range_in_open :: proc(s: ^Server, path: string, start_line, start_char, end_line, end_char: int) -> (int, int, bool) {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return 0, 0, false
    }
    return offset_from_position(&doc.lines, start_line, start_char), offset_from_position(&doc.lines, end_line, end_char), true
}

// The text of a document this server already holds, cloned under docs_mutex so
// a concurrent didChange cannot free it out from under the caller. This is what
// makes old_text verification see an open buffer's real contents instead of a
// stale copy on disk.
@(private)
server_document_text :: proc(s: ^Server, path: string, allocator := context.allocator) -> (string, bool) {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return "", false
    }
    return strings.clone(doc.text, allocator), true
}

// The document's cached resultId from its last full or delta semanticTokens
// reply, cloned under docs_mutex — "" when there is none yet (never fetched,
// or dropped by server_clear_semantic). Empty when the document isn't open.
@(private)
server_semantic_result_id :: proc(s: ^Server, path: string, allocator := context.allocator) -> string {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found || doc.semantic_result_id == "" {
        return ""
    }
    return strings.clone(doc.semantic_result_id, allocator)
}

// The document's cached resultId of its last full pull diagnostics report, or "".
@(private)
server_diagnostic_result_id :: proc(s: ^Server, path: string, allocator := context.allocator) -> string {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found || doc.diagnostic_result_id == "" {
        return ""
    }
    return strings.clone(doc.diagnostic_result_id, allocator)
}

// The document's cached flat token array, cloned under docs_mutex — what a
// delta reply's edits are applied against.
@(private)
server_semantic_data :: proc(s: ^Server, path: string, allocator := context.allocator) -> []i64 {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return nil
    }
    return slice.clone(doc.semantic_data, allocator)
}

// Replaces the document's cached semanticTokens state after a full or delta
// reply decodes cleanly, so the *next* request for this file can ask for a
// delta. No-op when the document has since closed.
@(private)
server_store_semantic :: proc(s: ^Server, path: string, data: []i64, result_id: string) {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return
    }
    delete(doc.semantic_data, doc.allocator)
    doc.semantic_data = slice.clone(data, doc.allocator)
    delete(doc.semantic_result_id, doc.allocator)
    doc.semantic_result_id = strings.clone(result_id, doc.allocator)
}

// Drops the document's cached semanticTokens state — the server's delta
// disagreed with what we cached (a restart, most likely), so the next request
// asks for `full` again instead of feeding a bad array back into another
// delta. No-op when the document has since closed.
@(private)
server_clear_semantic :: proc(s: ^Server, path: string) {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return
    }
    delete(doc.semantic_data, doc.allocator)
    doc.semantic_data = nil
    delete(doc.semantic_result_id, doc.allocator)
    doc.semantic_result_id = ""
}

// The cached diagnostics for `path` that overlap `[start,end)`, joined as the
// inner text of a JSON array (e.g. `{"...":...},{"...":...}`), or "" when the
// document is unknown or nothing overlaps. Overlap is inclusive at the edges,
// so a zero-width caret range still matches a diagnostic that starts or ends
// exactly there. Cloned out under docs_mutex like every other accessor here.
@(private)
server_code_action_diagnostics :: proc(s: ^Server, path: string, start_line, start_char, end_line, end_char: int, allocator := context.allocator) -> string {
    sync.guard(&s.docs_mutex)
    doc, found := server_find(s, path)
    if !found {
        return ""
    }
    parts := make([dynamic]string, context.temp_allocator)
    for d in doc.diagnostics {
        if position_after(d.start_line, d.start_char, end_line, end_char) {
            continue
        }
        if position_after(start_line, start_char, d.end_line, d.end_char) {
            continue
        }
        append(&parts, d.json)
    }
    if len(parts) == 0 {
        return ""
    }
    return strings.clone(strings.join(parts[:], ",", context.temp_allocator), allocator)
}

// True when (a_line, a_char) is strictly after (b_line, b_char).
@(private)
position_after :: proc(a_line, a_char, b_line, b_char: int) -> bool {
    if a_line != b_line {
        return a_line > b_line
    }
    return a_char > b_char
}

// Sends a notification. False when it is lost, which means the connection is
// closed: the pump starts the server again and opens every document anew.
@(private)
server_send :: proc(s: ^Server, method, params: string) -> bool {
    if conn_notify(s.conn, method, params) {
        return true
    }
    log.debugf("lsp: %s: %s was not sent, the connection is closed", s.config.id, method)
    return false
}

// Opens `doc` on the server. A didOpen that is lost leaves it closed.
@(private)
server_send_open :: proc(s: ^Server, doc: ^Document, language_id: string) {
    if s.caps.open_close {
        params := did_open_params(doc, language_id, s.allocator)
        defer delete(params, s.allocator)
        if !server_send(s, "textDocument/didOpen", params) {
            doc.open = false
            return
        }
    }
    doc.open = true
}

// The document for `path`, created at version 1 or moved to the new text. The
// caller holds docs_mutex.
@(private)
server_document :: proc(s: ^Server, path, text: string, revision: u64) -> ^Document {
    if doc, found := server_find(s, path); found {
        document_set_text(doc, text)
        doc.revision = revision
        return doc
    }
    doc := new(Document, s.allocator)
    document_init(doc, path, text, s.caps.encoding, s.allocator)
    doc.revision = revision
    append(&s.docs, doc)
    return doc
}

// The caller holds docs_mutex.
@(private)
server_find :: proc(s: ^Server, path: string) -> (^Document, bool) {
    for doc in s.docs {
        if lang.path_equal(doc.path, path) {
            return doc, true
        }
    }
    return nil, false
}

// The caller holds docs_mutex.
@(private)
server_forget :: proc(s: ^Server, doc: ^Document) {
    for other, index in s.docs {
        if other != doc {
            continue
        }
        ordered_remove(&s.docs, index)
        break
    }
    document_destroy(doc)
    free(doc, s.allocator)
}

// Queues a close for every document the server holds.
@(private)
server_close_all :: proc(s: ^Server) {
    paths := make([dynamic]string, context.temp_allocator)
    sync.lock(&s.docs_mutex)
    for doc in s.docs {
        append(&paths, strings.clone(doc.path, context.temp_allocator))
    }
    sync.unlock(&s.docs_mutex)
    for path in paths {
        server_notify(s, .Closed, path, "", 0)
    }
}

// The protocol's goodbye: `shutdown` and then `exit`. A server that answers
// neither is killed by conn_destroy.
@(private)
server_goodbye :: proc(s: ^Server) {
    if conn_state(s.conn) == .Closed {
        return
    }
    result, _ := conn_call(s.conn, "shutdown", "", DEADLINE_EXIT)
    conn_free_value(s.conn, result)
    _ = conn_notify(s.conn, "exit", "")
}

// Ends a connection that will not be used again, leaving the documents in place
// for the next start to open. The write lock is what makes the free safe: it is
// taken only once every request in flight has left the connection.
@(private)
server_teardown :: proc(s: ^Server) {
    sync.rw_mutex_lock(&s.conn_lock)
    conn := s.conn
    s.conn = nil
    if conn != nil {
        conn_destroy(conn)
    }
    sync.rw_mutex_unlock(&s.conn_lock)
    if conn == nil {
        return
    }
    server_registrations_clear(s)

    sync.lock(&s.docs_mutex)
    for doc in s.docs {
        doc.open = false
    }
    sync.unlock(&s.docs_mutex)
}

// Waits out a restart delay, in slices, so a stop does not have to wait for it.
// False means the server was stopped meanwhile.
@(private)
server_backoff :: proc(s: ^Server, delay: time.Duration) -> bool {
    start := time.tick_now()
    for time.tick_since(start) < delay {
        if sync.atomic_load(&s.stopping) {
            return false
        }
        sync.sema_wait_with_timeout(&s.wake, POLL_SLICE)
    }
    return !sync.atomic_load(&s.stopping)
}

@(private)
server_drop_outbox :: proc(s: ^Server) {
    sync.guard(&s.out_mutex)
    for &notice in s.outbox {
        notice_destroy(s, &notice)
    }
    clear(&s.outbox)
}

@(private)
notice_destroy :: proc(s: ^Server, notice: ^Doc_Notice) {
    delete(notice.path, s.allocator)
    delete(notice.source, s.allocator)
    notice^ = {}
}

// The default `open`: the configured command as a child process.
@(private)
server_open_child :: proc(s: ^Server) -> (Transport, bool) {
    cmd, resolved := command_resolve(s.config.command, s.workspace, s.allocator)
    if !resolved {
        return {}, false
    }
    defer command_destroy(&cmd)
    cwd := s.root
    if s.config.cwd != "" {
        cwd = s.config.cwd
        if s.workspace != "" && !filepath.is_abs(cwd) {
            joined, err := filepath.join({s.workspace, cwd}, context.temp_allocator)
            if err != nil {
                log.warnf("lsp: %s: cannot join cwd %q to the workspace: %v", s.config.id, cwd, err)
                return {}, false
            }
            cwd = joined
        }
    }
    return transport_child(shell.Child_Spec{exe = cmd.exe, args = cmd.args, cwd = cwd, env = s.config.env})
}

// The directory the server is rooted at: the nearest one at or above the file
// that holds a configured marker, and the workspace when none does. A server is
// started once, so the first file that needs it decides.
@(private)
server_root :: proc(s: ^Server, path: string) -> string {
    // filepath.dir borrows from `path`, and every step up is a slice of that same
    // string, so the walk allocates only the paths it stats.
    dir := filepath.dir(path)
    for at := dir; len(s.config.root_markers) > 0 && at != ""; {
        if has_marker(at, s.config.root_markers, s.allocator) {
            return strings.clone(at, s.allocator)
        }
        at = parent_dir(at) or_break
    }

    if s.workspace != "" {
        return strings.clone(s.workspace, s.allocator)
    }
    return strings.clone(dir, s.allocator)
}

// The directory above `dir`, a slice of it. A root keeps its separator, since a
// bare "C:" names the current directory of that drive. False above a root.
@(private)
parent_dir :: proc(dir: string) -> (string, bool) {
    separator := strings.last_index_any(dir, "/\\")
    if separator < 0 {
        return "", false
    }
    // "//server" is the host of a share, not a directory.
    if separator == 1 && (dir[0] == '/' || dir[0] == '\\') {
        return "", false
    }
    end := separator
    if separator == 0 || dir[separator - 1] == ':' {
        end = separator + 1
    }
    if end == len(dir) {
        return "", false
    }
    return dir[:end], true
}

@(private)
has_marker :: proc(dir: string, markers: []string, allocator: runtime.Allocator) -> bool {
    for marker in markers {
        path, err := filepath.join({dir, marker}, allocator)
        if err != nil {
            continue
        }
        found := os.exists(path)
        delete(path, allocator)
        if found {
            return true
        }
    }
    return false
}

// [{"uri":...,"name":...}], the answer to workspace/workspaceFolders and part of
// the initialize params.
@(private)
folders_json :: proc(root: string, allocator: runtime.Allocator) -> string {
    if root == "" {
        return ""
    }
    uri := uri_from_path(root, allocator)
    defer delete(uri, allocator)
    out := make([dynamic]u8, allocator)
    append(&out, `[{"uri":`)
    write_quoted(&out, uri)
    append(&out, `,"name":`)
    write_quoted(&out, filepath.base(root))
    append(&out, `}]`)
    return string(out[:])
}

@(private)
initialize_params :: proc(s: ^Server) -> string {
    out := make([dynamic]u8, s.allocator)
    append(&out, `{"processId":`)
    write_number(&out, i64(os.get_pid()))
    append(&out, `,"clientInfo":{"name":"Thor"}`)
    if s.root == "" {
        append(&out, `,"rootUri":null,"rootPath":null,"workspaceFolders":null`)
    } else {
        uri := uri_from_path(s.root, s.allocator)
        defer delete(uri, s.allocator)
        append(&out, `,"rootUri":`)
        write_quoted(&out, uri)
        append(&out, `,"rootPath":`)
        write_quoted(&out, s.root)
        append(&out, `,"workspaceFolders":`)
        append(&out, s.folders)
    }
    append(&out, `,"capabilities":`)
    append(&out, CLIENT_CAPABILITIES)
    if s.config.init_options != "" {
        append(&out, `,"initializationOptions":`)
        append(&out, s.config.init_options)
    }
    append(&out, "}")
    return string(out[:])
}

// What Thor can consume and nothing else, so a server never sends a shape that
// would be dropped. utf-8 is offered first, since a server that counts in bytes
// removes the position conversion entirely. `resourceOperations` names the three
// thor_apply_edits applies, so a rename that moves a file is not refused.
//
// A completion item may carry labelDetails, an InsertReplaceEdit (the `replace`
// range is used) and a list may share itemDefaults; decode_completion reads all three.
// dynamicRegistration is true for DYNAMIC_KINDS and watched files only.
@(private)
CLIENT_CAPABILITIES :: `{` +
    `"general":{"positionEncodings":["utf-8","utf-16"]},` +
    `"window":{"workDoneProgress":true},` +
    `"workspace":{"configuration":true,"workspaceFolders":true,` +
    `"didChangeConfiguration":{"dynamicRegistration":false},` +
    `"didChangeWatchedFiles":{"dynamicRegistration":true,"relativePatternSupport":true},` +
    `"executeCommand":{"dynamicRegistration":true},` +
    `"symbol":{"dynamicRegistration":true},` +
    `"workspaceEdit":{"documentChanges":true,"resourceOperations":["create","rename","delete"]}},` +
    `"textDocument":{` +
    `"synchronization":{"dynamicRegistration":false,"didSave":true,"willSave":false,"willSaveWaitUntil":false},` +
    `"completion":{"dynamicRegistration":false,"contextSupport":true,` +
    `"completionItem":{"snippetSupport":true,"documentationFormat":["markdown","plaintext"],"deprecatedSupport":false,"preselectSupport":true,` +
    `"insertReplaceSupport":true,"labelDetailsSupport":true,` +
    `"resolveSupport":{"properties":["detail","documentation","additionalTextEdits","command"]}},` +
    `"completionList":{"itemDefaults":["editRange","insertTextFormat","data"]}},` +
    `"hover":{"dynamicRegistration":true,"contentFormat":["plaintext","markdown"]},` +
    `"signatureHelp":{"dynamicRegistration":true,` +
    `"signatureInformation":{"documentationFormat":["plaintext"],"parameterInformation":{"labelOffsetSupport":true}}},` +
    `"definition":{"dynamicRegistration":true,"linkSupport":true},` +
    `"typeDefinition":{"dynamicRegistration":true,"linkSupport":true},` +
    `"references":{"dynamicRegistration":true},` +
    `"documentSymbol":{"dynamicRegistration":true,"hierarchicalDocumentSymbolSupport":true},` +
    `"codeAction":{"dynamicRegistration":true,` +
    `"codeActionLiteralSupport":{"codeActionKind":{"valueSet":["quickfix","refactor","source"]}},` +
    `"resolveSupport":{"properties":["edit"]}},` +
    `"rename":{"dynamicRegistration":true,"prepareSupport":true},` +
    `"formatting":{"dynamicRegistration":true},` +
    `"rangeFormatting":{"dynamicRegistration":true},` +
    `"onTypeFormatting":{"dynamicRegistration":false},` +
    `"publishDiagnostics":{"relatedInformation":false,"versionSupport":true},` +
    `"inlayHint":{"dynamicRegistration":true},` +
    `"documentHighlight":{"dynamicRegistration":true},` +
    `"callHierarchy":{"dynamicRegistration":false},` +
    `"typeHierarchy":{"dynamicRegistration":false},` +
    `"selectionRange":{"dynamicRegistration":false},` +
    `"codeLens":{"dynamicRegistration":false},` +
    `"declaration":{"dynamicRegistration":true,"linkSupport":true},` +
    `"foldingRange":{"dynamicRegistration":false,"lineFoldingOnly":true},` +
    `"documentLink":{"dynamicRegistration":false,"tooltipSupport":false},` +
    `"linkedEditingRange":{"dynamicRegistration":false},` +
    `"semanticTokens":{"dynamicRegistration":false,"requests":{"full":{"delta":true},"range":true},"formats":["relative"],` +
    `"tokenModifiers":["declaration","definition","readonly","static","deprecated","abstract","async","modification","documentation","defaultLibrary"],` +
    `"tokenTypes":["namespace","type","class","enum","interface","struct","typeParameter","parameter",` +
    `"variable","property","enumMember","event","function","method","macro","keyword","modifier",` +
    `"comment","string","number","regexp","operator"]}}}`
