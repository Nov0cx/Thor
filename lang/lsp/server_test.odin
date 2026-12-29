package lsp

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import lang ".."

// Run from the repository root: odin test lang/lsp

@(private = "file")
LIMIT :: 5 * time.Second

// The workspace and the file in it, spelled the way the platform spells them: the
// root walk splits on the platform's separator, and the URI of a drive-letter
// path is not the URI of a rooted one.
when ODIN_OS == .Windows {
    @(private = "file")
    WORKSPACE :: "C:/ws"
    @(private = "file")
    SOURCE :: "C:/ws/src/main.fake"
    @(private = "file")
    WORKSPACE_URI :: "file:///C:/ws"
    @(private = "file")
    SOURCE_URI :: "file:///C:/ws/src/main.fake"
    @(private = "file")
    OTHER :: "C:/ws/src/other.fake"
    @(private = "file")
    OTHER_URI :: "file:///C:/ws/src/other.fake"
} else {
    @(private = "file")
    WORKSPACE :: "/ws"
    @(private = "file")
    SOURCE :: "/ws/src/main.fake"
    @(private = "file")
    WORKSPACE_URI :: "file:///ws"
    @(private = "file")
    SOURCE_URI :: "file:///ws/src/main.fake"
    @(private = "file")
    OTHER :: "/ws/src/other.fake"
    @(private = "file")
    OTHER_URI :: "file:///ws/src/other.fake"
}

// A scripted server behind a Server: the transport is the in-process Mock, so a
// whole lifetime runs with no child, no installed server and no display.
@(private = "file")
Fake :: struct {
    mock:       Mock,
    serve:      Serve,
    config:     Server_Config,
    extensions: [1]string,
    command:    [1]string,
    caps:       string,            // the initialize result it answers with
    result:     string,            // what it answers every other request with; "" answers null
    by_method:  map[string]string, // method -> reply body; overrides result for that method
    opens:      int,               // how many times a transport was asked for
    refuse:     bool,              // a second start finds no program
    silent:     bool,              // it takes every request but the handshake and never answers
    mute:       bool,              // it never answers the handshake either
    ended:      bool,              // the scripted server has been stopped
}

@(private = "file")
CAPS_ALL :: `{"capabilities":{"textDocumentSync":{"openClose":true,"change":1,"save":true},` +
    `"definitionProvider":true,"hoverProvider":true,"renameProvider":true,"completionProvider":{}}}`

@(private = "file")
fake_open :: proc(s: ^Server) -> (Transport, bool) {
    f := (^Fake)(s.open_data)
    f.opens += 1
    if f.refuse && f.opens > 1 {
        return {}, false
    }
    return mock_transport(&f.mock), true
}

@(private = "file")
fake_answer :: proc(sv: ^Serve, id: i64, method: string) {
    f := (^Fake)(sv.data)
    switch method {
    case "initialize":
        if f.mute {
            return
        }
        mock_reply(sv.mock, id, f.caps)
    case:
        if f.silent {
            return
        }
        if body, scripted := f.by_method[method]; scripted {
            mock_reply(sv.mock, id, body)
            return
        }
        mock_reply(sv.mock, id, f.result == "" ? "null" : f.result)
    }
}

// A server on a scripted transport, not started yet.
@(private = "file")
fake_server :: proc(f: ^Fake, caps: string) -> ^Server {
    f.caps = caps
    f.extensions[0] = ".fake"
    f.command[0] = "fake-language-server"
    f.config = Server_Config{id = "fake", extensions = f.extensions[:], command = f.command[:], features = lang.FEATURES_ALL, enabled = true}
    f.serve = Serve{mock = &f.mock, answer = fake_answer, data = f}
    mock_serve(&f.serve)

    s := server_create(&f.config, WORKSPACE)
    s.open = fake_open
    s.open_data = f
    return s
}

// Ends the scripted server, the way a killed process does. The serve worker goes
// first: conn_destroy frees the mock's buffers and that worker reads them.
@(private = "file")
fake_kill :: proc(f: ^Fake) {
    if !f.ended {
        mock_serve_stop(&f.serve)
        f.ended = true
    }
    mock_close(&f.mock)
}

@(private = "file")
fake_end :: proc(f: ^Fake, s: ^Server) {
    fake_kill(f)
    server_stop(s)
    server_destroy(s)
    mock_serve_destroy(&f.serve)
    delete(f.by_method)
}

@(private = "file")
wait_state :: proc(s: ^Server, want: Server_State) -> bool {
    start := time.tick_now()
    for server_state(s) != want {
        if time.tick_since(start) >= LIMIT {
            return false
        }
        time.sleep(time.Millisecond)
    }
    return true
}

@(private = "file")
wait_sent :: proc(f: ^Fake, needle: string) -> bool {
    start := time.tick_now()
    for !fake_sent(f, needle) {
        if time.tick_since(start) >= LIMIT {
            return false
        }
        time.sleep(time.Millisecond)
    }
    return true
}

@(private = "file")
wait_push :: proc(s: ^Server, res: ^lang.Result) -> bool {
    start := time.tick_now()
    for !server_poll(s, res) {
        if time.tick_since(start) >= LIMIT {
            return false
        }
        time.sleep(time.Millisecond)
    }
    return true
}

// Whether the scripted server has taken a frame holding `needle`. The bodies it
// took are the record: the mock's own buffer is drained by the serve thread.
@(private = "file")
fake_sent :: proc(f: ^Fake, needle: string) -> bool {
    sync.guard(&f.serve.mutex)
    for body in f.serve.taken {
        if strings.contains(body, needle) {
            return true
        }
    }
    return false
}

// The order two messages were sent in, -1 when one of them was not.
@(private = "file")
fake_index :: proc(f: ^Fake, needle: string) -> int {
    sync.guard(&f.serve.mutex)
    for body, index in f.serve.taken {
        if strings.contains(body, needle) {
            return index
        }
    }
    return -1
}

// The handshake: initialize with what Thor can consume, then initialized, and
// only then is the server Ready.
@(test)
test_server_handshake :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    testing.expect(t, wait_sent(&f, `"method":"initialized"`), "initialized was never sent")
    testing.expect(t, fake_sent(&f, `"method":"initialize"`))
    testing.expect(t, fake_sent(&f, `"positionEncodings":["utf-8","utf-16"]`))
    testing.expect(t, fake_sent(&f, `"snippetSupport":true`))
    testing.expect(t, fake_sent(&f, `"additionalTextEdits"`), "resolveSupport must name the deferred parts")
    testing.expect(t, fake_sent(&f, `"resourceOperations":["create","rename","delete"]`))
    testing.expect(t, fake_sent(&f, `"rootUri":"` + WORKSPACE_URI + `"`))
    testing.expect(t, fake_index(&f, `"method":"initialize"`) < fake_index(&f, `"method":"initialized"`))
}

// The reply decides what the server is asked for, and the config can decline a
// kind the server offers.
@(test)
test_server_supports :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    // Before a start, everything the config allows is claimed: a request that
    // arrives during the handshake must not be swallowed.
    testing.expect(t, server_supports(s, .Definition))
    testing.expect(t, server_supports(s, .Semantic_Tokens))

    // The config seeds the admin gate at server_create, so a later change to it
    // reaches the server through the same setter the settings use.
    server_set_admin_features(s, server_admin_features(s) - {.Hover})
    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    testing.expect(t, server_supports(s, .Definition))
    testing.expect(t, server_supports(s, .Rename))
    // Advertised, but the admin gate turned it off.
    testing.expect(t, !server_supports(s, .Hover))
    // Never advertised.
    testing.expect(t, !server_supports(s, .Semantic_Tokens))
    // Rides hoverProvider, gated by its own feature flag rather than Hover's.
    testing.expect(t, server_supports(s, .Package_Doc))
}

// The document lifetime, in order and with monotonic versions.
@(test)
test_server_document_sync :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, "one", 1)
    testing.expect(t, wait_state(s, .Ready), "the open did not start the server")
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")
    testing.expect(t, fake_sent(&f, `"languageId":"fake"`))
    testing.expect(t, fake_sent(&f, `"uri":"` + SOURCE_URI + `"`))
    testing.expect(t, fake_sent(&f, `"text":"one"`))

    server_notify(s, .Changed, SOURCE, "one two", 2)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didChange"`), "didChange never arrived")
    testing.expect(t, fake_sent(&f, `"version":2`))
    testing.expect(t, fake_sent(&f, `"text":"one two"`))

    server_notify(s, .Saved, SOURCE, "", 2)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didSave"`), "didSave never arrived")

    server_notify(s, .Closed, SOURCE, "", 2)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didClose"`), "didClose never arrived")

    open_at   := fake_index(&f, `"method":"textDocument/didOpen"`)
    change_at := fake_index(&f, `"method":"textDocument/didChange"`)
    close_at  := fake_index(&f, `"method":"textDocument/didClose"`)
    testing.expect(t, open_at < change_at && change_at < close_at, "the notifications arrived out of order")
}

// A change folds into the file's last queued change only. The server is never
// started here, so the outbox keeps everything and can be read.
@(test)
test_server_change_coalescing :: proc(t: ^testing.T) {
    extensions := [1]string{".fake"}
    command    := [1]string{"fake-language-server"}
    config     := Server_Config{id = "fake", extensions = extensions[:], command = command[:], features = lang.FEATURES_ALL, enabled = true}
    s          := server_create(&config, WORKSPACE)
    defer {
        server_stop(s)
        server_destroy(s)
    }

    server_notify(s, .Changed, SOURCE, "one", 1)
    server_notify(s, .Changed, SOURCE, "two", 2)
    testing.expect_value(t, len(s.outbox), 1)
    testing.expect_value(t, s.outbox[0].source, "two")
    testing.expect_value(t, s.outbox[0].revision, 2)

    // A close between them ends the fold: the newer text belongs after the
    // close, not before it.
    server_notify(s, .Closed, SOURCE, "", 2)
    server_notify(s, .Changed, SOURCE, "three", 3)
    testing.expect_value(t, len(s.outbox), 3)
    testing.expect_value(t, s.outbox[0].source, "two")
    testing.expect_value(t, s.outbox[1].event, lang.Doc_Event.Closed)
    testing.expect_value(t, s.outbox[2].source, "three")

    // Another file never folds into this one's.
    server_notify(s, .Changed, SOURCE + "x", "other", 1)
    testing.expect_value(t, len(s.outbox), 4)
}

// A server that asked for no synchronization is sent none.
@(test)
test_server_sync_declined :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"textDocumentSync":0,"hoverProvider":true}}`)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, "one", 1)
    testing.expect(t, wait_state(s, .Ready), "the open did not start the server")
    testing.expect(t, wait_sent(&f, `"method":"initialized"`), "initialized was never sent")

    // The change is applied to the document either way; only the wire is quiet.
    server_notify(s, .Changed, SOURCE, "two", 2)
    time.sleep(50 * time.Millisecond)
    testing.expect(t, !fake_sent(&f, "textDocument/didOpen"), "didOpen was sent to a server that declined it")
    testing.expect(t, !fake_sent(&f, "textDocument/didChange"), "didChange was sent to a server that declined it")
}

@(private = "file")
CAPS_INCREMENTAL :: `{"capabilities":{"textDocumentSync":{"openClose":true,"change":2,"save":true},` + `"definitionProvider":true}}`

// A server that advertises Incremental sync gets a ranged didChange carrying
// only the replaced substring; the first didOpen still carries the whole
// text, since there is nothing yet on the server to diff against.
@(test)
test_server_incremental_sync :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_INCREMENTAL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, "hello world", 1)
    testing.expect(t, wait_state(s, .Ready), "the open did not start the server")
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")
    testing.expect(t, fake_sent(&f, `"text":"hello world"`), "didOpen must still carry the whole buffer")

    server_notify(s, .Changed, SOURCE, "hello brave world", 2)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didChange"`), "didChange never arrived")
    testing.expect(t, fake_sent(&f, `"range"`), "an Incremental server must get a ranged change")
    testing.expect(t, fake_sent(&f, `"text":"brave "`), "the change must carry only the replaced substring")
    testing.expect(t, !fake_sent(&f, `"text":"hello brave world"`), "the whole buffer must not be resent")
}

// A server that advertises Full (or a bare TextDocumentSyncKind of 1) still
// gets the whole-buffer form — incremental sync is a per-server opt-in, never
// assumed.
@(test)
test_server_full_sync_fallback :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL) // "change":1
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, "hello world", 1)
    testing.expect(t, wait_state(s, .Ready), "the open did not start the server")
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    server_notify(s, .Changed, SOURCE, "hello brave world", 2)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didChange"`), "didChange never arrived")
    testing.expect(t, fake_sent(&f, `"text":"hello brave world"`), "a Full server must still get the whole buffer")
    testing.expect(t, !fake_sent(&f, `"range":{"start"`), "a Full server must not get a ranged change")
}

// A server that dies during its handshake is started again after a backoff, and
// claims nothing until a handshake finishes.
@(test)
test_server_eof_during_handshake :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    // The transport ends before the reply, as a server that exits at once does.
    fake_kill(&f)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Crashed), "a dead handshake was not retried")

    // Kept for the status view: a failed server that says nothing reads exactly
    // like a language nobody configured.
    reason := server_last_error(s, context.temp_allocator)
    testing.expectf(t, strings.contains(reason, "initialize"), "the reason was %q", reason)
}

// A start that finds no program fails without a process and without a wait, and
// names the program the user has to install.
@(test)
test_server_no_program :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    f.refuse = true
    f.opens = 1 // the next open is the refused one

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Failed), "a server with no program stayed alive")
    req := lang.Request{path = SOURCE}
    testing.expect(t, !server_ensure_started(s, &req))

    reason := server_last_error(s, context.temp_allocator)
    testing.expectf(t, strings.contains(reason, "fake-language-server"), "the reason was %q", reason)
}

// A server that dies after the handshake is restarted, and a stop during the
// backoff does not wait it out.
@(test)
test_server_crash_restarts :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    f.refuse = true
    fake_kill(&f)
    testing.expect(t, wait_state(s, .Crashed), "the death was not noticed")

    // fake_end stops it while the backoff runs, which must not wait it out.
    start := time.tick_now()
    server_stop(s)
    testing.expect(t, time.tick_since(start) < RESTART_BACKOFF[0], "the stop waited out the backoff")
}

// A manual restart puts a running server back where server_create left it: the
// stopping latch is released so it starts again, and the crash count and the
// last error a give-up left behind are cleared.
@(test)
test_server_restart_resets_the_latch :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    // What a crash loop that gave up leaves behind.
    sync.lock(&s.status_mutex)
    s.restarts = RESTART_LIMIT
    sync.unlock(&s.status_mutex)
    server_note_error(s, "stopped answering")

    // The serve worker goes first: server_stop frees the mock's buffers.
    fake_kill(&f)
    server_restart(s)

    testing.expect_value(t, server_state(s), Server_State.Idle)
    testing.expect_value(t, server_restarts(s), 0)
    testing.expect_value(t, server_last_error(s, context.temp_allocator), "")

    // It starts again — a server still holding the latch never would. The second
    // open finds no program, which is how the attempt is observed with no second
    // scripted transport.
    f.refuse = true
    testing.expect(t, server_start(s, SOURCE), "a restarted server refused to start again")
    testing.expect(t, wait_state(s, .Failed), "the second start never ran")
}

// The two requests a server makes of its client, answered from the config.
@(test)
test_server_answers_configuration :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    f.config.settings = `{"fake":{"level":2}}`

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")
    // The configured settings are pushed once at the end of the handshake.
    testing.expect(t, wait_sent(&f, `"method":"workspace/didChangeConfiguration"`), "the settings were never pushed")

    mock_frame(&f.mock, `{"jsonrpc":"2.0","id":900,"method":"workspace/configuration","params":{"items":[{"section":"fake"},{"section":"other"}]}}`)
    testing.expect(t, wait_sent(&f, `[{"level":2},{"fake":{"level":2}}]`), "configuration went unanswered")

    mock_frame(&f.mock, `{"jsonrpc":"2.0","id":901,"method":"workspace/workspaceFolders"}`)
    testing.expect(t, wait_sent(&f, `[{"uri":"` + WORKSPACE_URI + `","name":"ws"}]`), "workspaceFolders went unanswered")
}

@(private = "file")
BUFFER :: "alpha beta\ngamma"

// A whole request: the file is opened on the server, the position goes out in the
// server's own coordinates, and the reply comes back as a byte offset.
@(test)
test_server_request_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.result = `{"uri":"` + SOURCE_URI + `","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}}}`

    req := lang.Request{
        kind = .Definition,
        path = SOURCE,
        ext = ".fake",
        source = BUFFER,
        offset = 6, // the "b" of "beta"
        revision = 4,
    }
    res := lang.Result{kind = .Definition}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer delete(res.location.path)

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, res.location.path, SOURCE)
    testing.expect_value(t, res.location.start, 11)
    testing.expect_value(t, res.location.end, 16)

    testing.expect(t, fake_sent(&f, `"method":"textDocument/definition"`), "the request was never sent")
    testing.expect(t, fake_sent(&f, `"uri":"` + SOURCE_URI + `"`), "the request named no file")
    testing.expect(t, fake_sent(&f, `"position":{"line":0,"character":6}`), "the caret was converted wrong")
}

// The server must hold the request's text before the request names a position in
// it, and text it already has is not sent again.
@(test)
test_server_syncs_before_a_request :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    req := lang.Request{kind = .Hover, path = SOURCE, ext = ".fake", source = BUFFER, offset = 0, revision = 4}
    res := lang.Result{kind = .Hover}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)

    open_at  := fake_index(&f, `"method":"textDocument/didOpen"`)
    hover_at := fake_index(&f, `"method":"textDocument/hover"`)
    testing.expect(t, open_at >= 0, "the file was never opened on the server")
    testing.expect(t, open_at < hover_at, "the position was sent before the text it counts over")
    testing.expect(t, fake_sent(&f, `"text":"alpha beta\ngamma"`), "the buffer was not the text that was sent")

    // A second request at the same revision has nothing to send.
    request_answer(s, &req, &res)
    testing.expect(t, !fake_sent(&f, `"method":"textDocument/didChange"`), "text the server already had was sent again")

    // A newer revision is a change, and it goes out before the second request.
    req.source = "alpha beta\ngamma delta"
    req.revision = 5
    request_answer(s, &req, &res)
    change_at := fake_index(&f, `"method":"textDocument/didChange"`)
    testing.expect(t, change_at > hover_at, "the newer text was never sent")
    testing.expect(t, fake_sent(&f, `"text":"alpha beta\ngamma delta"`), "the newer text was not the text that was sent")
}

// Package_Doc reuses hover's wire method, but decode_package_doc keeps the
// reply as Markdown rather than flattening it the way decode_hover does.
@(test)
test_server_package_doc_uses_hover_and_keeps_markdown :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    f.result = `{"contents":{"kind":"markdown","value":"# package fmt\n\n` + "```" + `odin\nprintln :: proc(args: ..any)\n` + "```" + `"}}`

    req := lang.Request{kind = .Package_Doc, path = SOURCE, ext = ".fake", source = BUFFER, offset = 0, revision = 1}
    res := lang.Result{kind = .Package_Doc}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer delete(res.doc.title)
    defer delete(res.doc.path)
    defer delete(res.doc.text)

    testing.expect(t, fake_sent(&f, `"method":"textDocument/hover"`), "Package_Doc was not sent as hover")
    testing.expect(t, res.ok)
    testing.expect(t, strings.contains(res.doc.text, "```"), "markdown fencing was stripped")
}

// A document event the pump flushes after a request already synced the same file
// must not put the older text back. The revision is monotonic per file, so an
// older one is a queued event the request overtook.
@(test)
test_server_publish_never_goes_backwards :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    sync.lock(&s.docs_mutex)
    server_publish(s, SOURCE, "three", 3)
    server_publish(s, SOURCE, "two", 2)
    doc, found := server_find(s, SOURCE)
    sync.unlock(&s.docs_mutex)

    testing.expect(t, found, "the document was never created")
    if !found {
        return
    }
    testing.expect_value(t, doc.text, "three")
    testing.expect_value(t, doc.revision, u64(3))
    testing.expect(t, wait_sent(&f, `"text":"three"`), "the newer text was never sent")
    testing.expect(t, !fake_sent(&f, `"text":"two"`), "the older text was sent after the newer one")
}

// A request the editor abandoned ends at once and tells the server to stop
// working, instead of holding a worker until the deadline.
@(test)
test_server_request_cancels :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    f.silent = true
    cancel := false
    req    := lang.Request{kind = .Completion, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1, cancel = &cancel}
    res    := lang.Result{kind = .Completion}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")

    // The editor gives up while the request is in flight, which is what a newer
    // keystroke does.
    cancel = true
    start := time.tick_now()
    request_answer(s, &req, &res)
    testing.expect(t, time.tick_since(start) < DEADLINE_INTERACTIVE, "the cancel did not end the wait")
    testing.expect(t, !res.ok, "a cancelled request must find nothing")
    testing.expect(t, wait_sent(&f, `"method":"$/cancelRequest"`), "the server was never told to stop")
}

// LATCH_STREAK deadline misses in a row put the server on hold: the next request
// ends at once without reaching the server, a restart lifts the hold, and a reply
// resets the count.
@(test)
test_server_latches_after_repeated_misses :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    s.deadline_percent = 1 // 30 ms
    f.silent = true
    req := lang.Request{kind = .Completion, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")

    for _ in 0 ..< LATCH_STREAK - 1 {
        res := lang.Result{kind = .Completion}
        request_answer(s, &req, &res)
    }
    testing.expect(t, !server_latched(s), "latched before the streak")

    res := lang.Result{kind = .Completion}
    request_answer(s, &req, &res)
    testing.expect(t, server_latched(s), "not latched after the streak")

    // While latched nothing is sent, so a silent server costs no wait.
    f.silent = false
    start := time.tick_now()
    request_answer(s, &req, &res)
    testing.expect(t, time.tick_since(start) < 20 * time.Millisecond, "a latched request waited")
    testing.expect(t, !res.ok, "a latched request must find nothing")

    server_restart(s)
    testing.expect(t, !server_latched(s), "a restart did not lift the hold")
}

// A reply between misses resets the count; a cancel is not a miss.
@(test)
test_server_miss_streak_resets_on_reply :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    s.deadline_percent = 1
    req := lang.Request{kind = .Completion, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")

    for _ in 0 ..< LATCH_STREAK - 1 {
        f.silent = true
        res := lang.Result{kind = .Completion}
        request_answer(s, &req, &res)
    }
    server_note_answered(s, .Completion)
    f.silent = true
    res := lang.Result{kind = .Completion}
    request_answer(s, &req, &res)
    testing.expect(t, !server_latched(s), "a reply did not reset the streak")

    cancel := true
    req.cancel = &cancel
    for _ in 0 ..< LATCH_STREAK + 1 {
        request_answer(s, &req, &res)
    }
    testing.expect(t, !server_latched(s), "a cancel counted as a miss")
}

// A kind that reaches this backend with no method behind it costs no round trip.
@(test)
test_server_request_without_a_method :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    req := lang.Request{kind = .Progress, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1}
    res := lang.Result{kind = .Progress}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)

    testing.expect(t, !res.ok)
    testing.expect(t, !fake_sent(&f, `"method":"textDocument/didOpen"`), "a kind with no method still synced the file")
}

// A push the pump decodes and the main thread takes. CAPS_ALL advertises no
// diagnosticProvider: publishDiagnostics needs no capability of its own.
@(test)
test_server_publishes_diagnostics :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 9)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    // A file the editor never opened has no buffer to place a position in.
    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"` +
            SOURCE_URI +
            `x","diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"foreign"}]}}`,
    )
    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"` +
            SOURCE_URI +
            `","diagnostics":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},"severity":1,"message":"boom"}]}}`,
    )

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the push never reached the queue")
    defer server_drop_push(s, &res)

    testing.expect(t, res.ok)
    testing.expect_value(t, res.kind, lang.Request_Kind.Diagnostics)
    testing.expect_value(t, res.id, u64(0)) // nothing asked for it
    testing.expect_value(t, res.revision, u64(9))
    testing.expect_value(t, res.report.scope, SOURCE)
    testing.expect_value(t, len(res.report.items), 1)
    if len(res.report.items) != 1 {
        return
    }
    testing.expect_value(t, res.report.items[0].message, "boom")
    testing.expect_value(t, res.report.items[0].line, 2)
    testing.expect_value(t, res.report.items[0].col, 1)

    // The foreign one was dropped, not queued behind it.
    empty: lang.Result
    testing.expect(t, !server_poll(s, &empty), "a push for a file the editor never opened was kept")
}

// Declining diagnostics for this server declines its pushes too: the poll
// channel must not walk around the gate a request goes through. The gate is the
// admin one the settings own, not the lsp.lua seed, so turning the feature off
// in Settings stops the pushes without a restart.
@(test)
test_server_push_obeys_the_admin_gate :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    server_set_admin_features(s, server_admin_features(s) - {.Diagnostics})

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"` +
            SOURCE_URI +
            `","diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"boom"}]}}`,
    )
    time.sleep(50 * time.Millisecond)

    res: lang.Result
    testing.expect(t, !server_poll(s, &res), "a declined kind arrived through the push channel")
}

// A server turned off is not polled, so its pushes are dropped, not queued, and
// an applyEdit is refused.
@(test)
test_server_off_drops_pushes :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")
    server_set_admin_enabled(s, false)

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"` +
            SOURCE_URI +
            `","diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"boom"}]}}`,
    )
    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":9,"method":"workspace/applyEdit","params":{"edit":{"changes":{"` +
            SOURCE_URI +
            `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"newText":"ALPHA"}]}}}}`,
    )
    testing.expect(t, wait_sent(&f, `"id":9,"result":{"applied":false}`), "the applyEdit of a server turned off was not refused")
    time.sleep(50 * time.Millisecond)

    server_set_admin_enabled(s, true)
    res: lang.Result
    testing.expect(t, !server_poll(s, &res), "a push of a server turned off was queued")
}

// $/progress needs no capability of its own, like publishDiagnostics: "begin"
// decodes a message (title, with the percentage appended), "end" clears it.
@(test)
test_server_progress_push :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(&f.mock, `{"jsonrpc":"2.0","method":"$/progress","params":{"token":"1","value":{"kind":"begin","title":"Indexing","percentage":0}}}`)
    begin: lang.Result
    testing.expect(t, wait_push(s, &begin), "the begin push never reached the queue")
    testing.expect_value(t, begin.kind, lang.Request_Kind.Progress)
    testing.expect(t, begin.ok)
    testing.expect(t, !begin.progress.done)
    testing.expect_value(t, begin.progress.message, "Indexing (0%)")
    server_drop_push(s, &begin)

    mock_frame(&f.mock, `{"jsonrpc":"2.0","method":"$/progress","params":{"token":"1","value":{"kind":"end"}}}`)
    end: lang.Result
    testing.expect(t, wait_push(s, &end), "the end push never reached the queue")
    testing.expect_value(t, end.kind, lang.Request_Kind.Progress)
    testing.expect(t, end.progress.done)
    testing.expect_value(t, end.progress.message, "")
    server_drop_push(s, &end)
}

// A server turned off while it holds a file still gets the close, so a later start does not reopen it.
@(test)
test_client_closes_on_a_disabled_server :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    c: Client
    c.servers = make([dynamic]^Server, 0)
    defer delete(c.servers)
    append(&c.servers, s)

    notify(&c, .Opened, SOURCE, ".fake", BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    testing.expect(t, client_set_server_enabled(&c, "fake", false))
    notify(&c, .Closed, SOURCE, ".fake", "", 0)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didClose"`), "the disabled server never got the close")
}

// A server turned off closes its documents, so turned on again it opens the current text.
@(test)
test_client_reopens_after_reenable :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    c: Client
    c.servers = make([dynamic]^Server, 0)
    defer delete(c.servers)
    append(&c.servers, s)

    notify(&c, .Opened, SOURCE, ".fake", BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    testing.expect(t, client_set_server_enabled(&c, "fake", false))
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didClose"`), "turning the server off sent no close")

    notify(&c, .Changed, SOURCE, ".fake", "edited_while_off", 2)
    testing.expect(t, client_set_server_enabled(&c, "fake", true))
    testing.expect(t, client_server_enabled(&c, "fake"))
    notify(&c, .Opened, SOURCE, ".fake", "edited_while_off", 2)
    testing.expect(t, wait_sent(&f, `edited_while_off`), "the server never got the current text")
    open := fake_index(&f, `edited_while_off`)
    testing.expect(t, open > fake_index(&f, `"method":"textDocument/didClose"`))
}

// window/showMessage reaches the queue as a Message; a second one before the take replaces the first.
@(test)
test_server_show_message_push :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(&f.mock, `{"jsonrpc":"2.0","method":"window/logMessage","params":{"type":4,"message":"chatter"}}`)
    mock_frame(&f.mock, `{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":3,"message":"first"}}`)
    mock_frame(&f.mock, `{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":1,"message":"no toolchain"}}`)
    time.sleep(100 * time.Millisecond)

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the message never reached the queue")
    testing.expect_value(t, res.kind, lang.Request_Kind.Message)
    testing.expect_value(t, res.message.text, "no toolchain")
    testing.expect(t, res.message.error)
    server_drop_push(s, &res)

    other: lang.Result
    testing.expect(t, !server_poll(s, &other), "a replaced message or a log line reached the queue")
}

// server_poll advances a read cursor instead of shifting the array on every
// take, compacting the drained prefix away once it crosses PUSH_COMPACT. From
// the caller's side that must still behave like a plain FIFO, including
// across the compaction boundary, and server_destroy must still free a
// partial drain left in the queue.
@(test)
test_server_poll_is_fifo_and_resets :: proc(t: ^testing.T) {
    extensions := [1]string{".fake"}
    command    := [1]string{"x"}
    config     := Server_Config{id = "fake", extensions = extensions[:], command = command[:], features = lang.FEATURES_ALL, enabled = true}
    s          := server_create(&config, "")
    defer {
        server_stop(s)
        server_destroy(s)
    }

    total :: PUSH_COMPACT + 10
    for i in 0 ..< total {
        append(&s.pushes, lang.Result{id = u64(i)})
    }

    res: lang.Result
    for i in 0 ..< total - 5 {
        testing.expect(t, server_poll(s, &res))
        testing.expect_value(t, res.id, u64(i))
    }
    testing.expect(t, len(s.pushes) <= 10, "the drained prefix must have been compacted away")

    // A partial drain (5 pushes left) is what server_destroy must still free.
    testing.expect(t, server_poll(s, &res))
    testing.expect_value(t, res.id, u64(total - 5))
}

// A server-initiated workspace/applyEdit: decoded into the push queue, and
// once the "main thread" (here, the test) calls the completion the server
// gets back the reply it was blocked on.
@(test)
test_apply_edit_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":9,"method":"workspace/applyEdit","params":{"edit":{"changes":{"` +
            SOURCE_URI +
            `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"newText":"ALPHA"}]}}}}`,
    )

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the applyEdit push never reached the queue")
    testing.expect_value(t, res.kind, lang.Request_Kind.Apply_Edit)
    testing.expect(t, res.ok)
    testing.expect_value(t, len(res.edits), 1)
    if len(res.edits) == 1 {
        testing.expect_value(t, res.edits[0].path, SOURCE)
        testing.expect_value(t, res.edits[0].old_text, "alpha")
        testing.expect_value(t, res.edits[0].new_text, "ALPHA")
    }
    testing.expect(t, res.on_applied != nil, "the reply the server is blocked on must be answerable")

    // The editor applied it; this is thor_apply_pushed_edit's half of the deal.
    res.on_applied(res.token, true)
    testing.expect(t, wait_sent(&f, `"id":9,"result":{"applied":true}`), "the server never saw its edit applied")

    for edit in res.edits {
        delete(edit.path)
        delete(edit.old_text)
        delete(edit.new_text)
    }
    delete(res.edits)
}

// A server may list one file's edits in any order. Result.edits promises
// ascending (path, start), and the applier splices a closed file straight by
// that order, so the push has to sort what the server sent.
@(test)
test_apply_edit_push_sorts_edits :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    // "gamma" (line 1, byte 11) before "alpha" (line 0, byte 0).
    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":9,"method":"workspace/applyEdit","params":{"edit":{"changes":{"` +
            SOURCE_URI +
            `":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},"newText":"GAMMA"},` +
            `{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"newText":"ALPHA"}]}}}}`,
    )

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the applyEdit push never reached the queue")
    testing.expect_value(t, len(res.edits), 2)
    if len(res.edits) == 2 {
        testing.expect_value(t, res.edits[0].start, 0)
        testing.expect_value(t, res.edits[0].new_text, "ALPHA")
        testing.expect_value(t, res.edits[1].start, 11)
        testing.expect_value(t, res.edits[1].new_text, "GAMMA")
    }

    testing.expect(t, res.on_applied != nil, "the reply the server is blocked on must be answerable")
    if res.on_applied != nil {
        res.on_applied(res.token, true)
        testing.expect(t, wait_sent(&f, `"id":9,"result":{"applied":true}`), "the server never saw its edit applied")
    }

    for edit in res.edits {
        delete(edit.path)
        delete(edit.old_text)
        delete(edit.new_text)
    }
    delete(res.edits)
}

// A resource operation (delete) inside a pushed applyEdit decodes into
// resource_ops the same way Rename's decode_workspace_edit does.
@(test)
test_apply_edit_push_carries_resource_ops :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":9,"method":"workspace/applyEdit","params":{"edit":{"documentChanges":[` + `{"kind":"delete","uri":"` + OTHER_URI + `"}]}}}`,
    )

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the applyEdit push never reached the queue")
    testing.expect(t, res.ok)
    testing.expect_value(t, len(res.resource_ops), 1)
    if len(res.resource_ops) == 1 {
        testing.expect_value(t, res.resource_ops[0].kind, lang.Resource_Op_Kind.Delete)
        testing.expect_value(t, res.resource_ops[0].path, OTHER)
    }
    testing.expect(t, res.on_applied != nil, "the reply the server is blocked on must be answerable")

    res.on_applied(res.token, true)
    testing.expect(t, wait_sent(&f, `"id":9,"result":{"applied":true}`), "the server never saw its edit applied")

    for op in res.resource_ops {
        delete(op.path)
        delete(op.new_path)
    }
    delete(res.resource_ops)
}

// An applyEdit push carrying resource ops that nobody drains (a server torn
// down mid-flight) must have its resource_ops freed by server_drop_push, the
// same as its edits — this only shows up as a leak under the tracking
// allocator, so it needs its own coverage rather than relying on the round
// trip test above (which always drains its own push).
@(test)
test_server_drop_push_frees_resource_ops :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":9,"method":"workspace/applyEdit","params":{"edit":{"documentChanges":[` + `{"kind":"delete","uri":"` + OTHER_URI + `"}]}}}`,
    )

    res: lang.Result
    testing.expect(t, wait_push(s, &res), "the applyEdit push never reached the queue")
    testing.expect_value(t, len(res.resource_ops), 1)

    server_drop_push(s, &res)
    testing.expect(t, wait_sent(&f, `"id":9,"result":{"applied":false}`), "an undrained apply must still answer the server")
}

// A pushed applyEdit the editor does not take within APPLY_EDIT_TIMEOUT is
// answered "applied":false and expires: a later poll drops it unapplied.
@(test)
test_apply_edit_times_out_when_never_applied :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","id":10,"method":"workspace/applyEdit","params":{"edit":{"changes":{"` +
            SOURCE_URI +
            `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"newText":"ALPHA"}]}}}}`,
    )

    testing.expect(t, wait_sent(&f, `"id":10,"result":{"applied":false}`), "a starved apply must still answer, not hang the server")

    res: lang.Result
    testing.expect(t, !server_poll(s, &res), "an expired apply reached the editor")
}

// workspace/symbol carries no document and no position, only the query.
@(test)
test_server_workspace_symbols_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.result = `[{"name":"gamma","kind":12,"location":{"uri":"` + SOURCE_URI + `","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}}}}]`

    req := lang.Request{kind = .Workspace_Symbols, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1}
    res := lang.Result{kind = .Workspace_Symbols}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer {
        for symbol in res.symbols {
            delete(symbol.name)
            delete(symbol.kind)
            delete(symbol.signature)
            delete(symbol.path)
        }
        delete(res.symbols)
    }

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, len(res.symbols), 1)
    if len(res.symbols) != 1 {
        return
    }
    testing.expect_value(t, res.symbols[0].name, "gamma")
    testing.expect_value(t, res.symbols[0].path, SOURCE)
    testing.expect_value(t, res.symbols[0].offset, 11)

    testing.expect(t, fake_sent(&f, `"method":"workspace/symbol"`), "the request was never sent")
    testing.expect(t, fake_sent(&f, `{"query":""}`), "the query was not the empty one")
}

// A non-empty req.query — the picker's typed text — reaches the server
// verbatim, not the hardcoded empty string.
@(test)
test_server_workspace_symbols_query :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.result = "[]"

    req := lang.Request{kind = .Workspace_Symbols, path = SOURCE, ext = ".fake", source = BUFFER, revision = 1, query = "gamma"}
    res: lang.Result
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)

    testing.expect(t, fake_sent(&f, `"method":"workspace/symbol"`), "the request was never sent")
    testing.expect(t, fake_sent(&f, `{"query":"gamma"}`), "the typed query was not sent verbatim")
}

// A pulled report names the file and no position in it.
@(test)
test_server_pull_diagnostics_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.result = `{"kind":"full","items":[` + `{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},"severity":2,"message":"unused"}]}`

    req := lang.Request{kind = .Diagnostics, path = SOURCE, ext = ".fake", source = BUFFER, revision = 3}
    res := lang.Result{kind = .Diagnostics}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer server_drop_push(s, &res)

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, res.report.scope, SOURCE)
    testing.expect_value(t, len(res.report.items), 1)
    if len(res.report.items) != 1 {
        return
    }
    testing.expect_value(t, res.report.items[0].message, "unused")
    testing.expect_value(t, res.report.items[0].line, 2)
    testing.expect_value(t, res.report.items[0].severity, lang.Diagnostic_Severity.Warning)

    testing.expect(t, fake_sent(&f, `"method":"textDocument/diagnostic"`), "the request was never sent")
    testing.expect(t, !fake_sent(&f, `"position"`), "a whole-file request named a position")
}

// A server that advertises prepareProvider is asked first, and a WorkspaceEdit
// spanning two files — the request's own and one already held open — comes back
// sorted as one edit per file.
@(test)
test_server_rename_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"renameProvider":{"prepareProvider":true}}}`)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    sync.lock(&s.docs_mutex)
    server_document(s, OTHER, "one\nalpha two\n", 1)
    sync.unlock(&s.docs_mutex)

    f.by_method["textDocument/prepareRename"] = `{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}}}`
    f.by_method["textDocument/rename"] = `{"changes":{"` +
        SOURCE_URI +
        `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"newText":"renamed"}],"` +
        OTHER_URI +
        `":[{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},"newText":"renamed"}]}}`

    req := lang.Request{
        kind = .Rename,
        path = SOURCE,
        ext = ".fake",
        source = BUFFER, // caret on "alpha"
        offset = 0,
        revision = 1,
        new_name = "renamed",
    }
    res := lang.Result{kind = .Rename}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer {
        for edit in res.edits {
            delete(edit.path)
            delete(edit.old_text)
            delete(edit.new_text)
        }
        delete(res.edits)
    }

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, len(res.edits), 2)
    if len(res.edits) == 2 {
        testing.expect_value(t, res.edits[0].path, SOURCE)
        testing.expect_value(t, res.edits[1].path, OTHER)
    }

    testing.expect(t, fake_sent(&f, `"method":"textDocument/prepareRename"`), "prepareRename was never sent")
    testing.expect(t, fake_sent(&f, `"method":"textDocument/rename"`), "rename was never sent")
    testing.expect(
        t,
        fake_index(&f, `"method":"textDocument/prepareRename"`) < fake_index(&f, `"method":"textDocument/rename"`),
        "rename was sent before prepareRename answered",
    )
}

// A formatting reply — a single whole-file TextEdit, the shape most real
// formatters answer with — comes back re-diffed into the minimal edit the one
// changed line needs, and the request's tab_size rides along as tabSize.
@(test)
test_server_format_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"documentFormattingProvider":true}}`)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    f.result = `[{"range":{"start":{"line":0,"character":0},"end":{"line":2,"character":0}},` + `"newText":"alpha beta\nGAMMA\n"}]`

    req := lang.Request{kind = .Format, path = SOURCE, ext = ".fake", source = "alpha beta\ngamma\n", revision = 1, tab_size = 2}
    res := lang.Result{kind = .Format}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer {
        for edit in res.edits {
            delete(edit.path)
            delete(edit.old_text)
            delete(edit.new_text)
        }
        delete(res.edits)
    }

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, len(res.edits), 1)
    if len(res.edits) == 1 {
        testing.expect_value(t, res.edits[0].old_text, "gamma\n")
        testing.expect_value(t, res.edits[0].new_text, "GAMMA\n")
    }

    testing.expect(t, fake_sent(&f, `"method":"textDocument/formatting"`), "the request was never sent")
    testing.expect(t, fake_sent(&f, `"options":{"tabSize":2,"insertSpaces":true}`), "tabSize was not sent")
}

// on_type_trigger answers only from the advertised trigger set, and only once
// the server is Ready — before that the trigger list has not been decoded.
@(test)
test_server_on_type_trigger :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"documentOnTypeFormattingProvider":` + `{"firstTriggerCharacter":"}","moreTriggerCharacter":[";"]}}}`)
    defer fake_end(&f, s)

    c := new(Client, context.allocator)
    c.allocator = context.allocator
    c.workspace = strings.clone(WORKSPACE)
    c.servers = make([dynamic]^Server, context.allocator)
    append(&c.servers, s)
    defer {
        delete(c.servers)
        delete(c.workspace)
        free(c)
    }

    testing.expect(t, !on_type_trigger(c, ".fake", "}"), "triggered before the server was ready")

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_state(s, .Ready), "the handshake did not finish")

    testing.expect(t, on_type_trigger(c, ".fake", "}"))
    testing.expect(t, on_type_trigger(c, ".fake", ";"))
    testing.expect(t, !on_type_trigger(c, ".fake", "\n"))
}

// A null prepareRename reply refuses the rename before it is ever asked.
@(test)
test_server_rename_prepare_refusal :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"renameProvider":{"prepareProvider":true}}}`)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.by_method["textDocument/prepareRename"] = "null"

    req := lang.Request{kind = .Rename, path = SOURCE, ext = ".fake", source = BUFFER, offset = 0, revision = 1, new_name = "renamed"}
    res := lang.Result{kind = .Rename}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)

    testing.expect(t, !res.ok, "a refused prepareRename must find nothing")
    testing.expect(t, wait_sent(&f, `"method":"textDocument/prepareRename"`), "prepareRename was never sent")
    testing.expect(t, !fake_sent(&f, `"method":"textDocument/rename"`), "rename was sent after prepareRename refused")
}

// An action with no inline edit is resolved eagerly, on the same worker, before
// the offer reaches the result.
@(test)
test_server_code_actions_resolve_round_trip :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, `{"capabilities":{"codeActionProvider":{"resolveProvider":true}}}`)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.by_method["textDocument/codeAction"] = `[{"title":"Add import","kind":"quickfix","data":{"id":7}}]`
    f.by_method["codeAction/resolve"] = `{"title":"Add import","kind":"quickfix","edit":{"changes":{"` +
        SOURCE_URI +
        `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"// x\n"}]}}}`

    req := lang.Request{kind = .Code_Actions, path = SOURCE, ext = ".fake", source = BUFFER, offset = 0, revision = 1}
    res := lang.Result{kind = .Code_Actions}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)
    defer {
        for action in res.actions {
            delete(action.title)
            delete(action.kind)
            for edit in action.edits {
                delete(edit.path)
                delete(edit.old_text)
                delete(edit.new_text)
            }
            delete(action.edits)
        }
        delete(res.actions)
    }

    testing.expect(t, res.ok, "the reply did not reach the result")
    testing.expect_value(t, len(res.actions), 1)
    if len(res.actions) != 1 {
        return
    }
    testing.expect_value(t, res.actions[0].title, "Add import")
    testing.expect_value(t, len(res.actions[0].edits), 1)
    if len(res.actions[0].edits) == 1 {
        testing.expect_value(t, res.actions[0].edits[0].new_text, "// x\n")
    }

    testing.expect(t, fake_sent(&f, `"method":"textDocument/codeAction"`), "codeAction was never sent")
    testing.expect(t, fake_sent(&f, `"method":"codeAction/resolve"`), "codeAction/resolve was never sent")
    testing.expect(t, fake_sent(&f, `"data":{"id":7}`), "the resolve params did not echo the action back")
}

// A pushed diagnostic is threaded into the next codeAction request's context —
// what lets a server (basedpyright, notably) offer a fix that depends on seeing its
// own diagnostic there, "add missing import" chief among them. One outside the
// requested range is left out.
@(test)
test_server_code_actions_diagnostics_context :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)
    f.by_method["textDocument/codeAction"] = `[]`

    server_notify(s, .Opened, SOURCE, BUFFER, 1)
    testing.expect(t, wait_sent(&f, `"method":"textDocument/didOpen"`), "didOpen never arrived")

    mock_frame(
        &f.mock,
        `{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"` +
            SOURCE_URI +
            `","diagnostics":[` +
            `{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}},"severity":1,"code":"reportMissingImports","message":"in range"},` +
            `{"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":5}},"severity":1,"code":"unrelated","message":"out of range"}` +
            `]}}`,
    )
    diag: lang.Result
    testing.expect(t, wait_push(s, &diag), "the diagnostics push never reached the queue")
    server_drop_push(s, &diag)

    req := lang.Request{
        kind = .Code_Actions,
        path = SOURCE,
        ext = ".fake",
        source = BUFFER, // "alpha beta\ngamma"
        offset = 0,
        end = 5, // "alpha" selected, overlapping only the first diagnostic
        revision = 1,
    }
    res := lang.Result{kind = .Code_Actions}
    request_answer(s, &req, &res)

    testing.expect(t, fake_sent(&f, `"code":"reportMissingImports"`), "the overlapping diagnostic never reached the codeAction request")
    testing.expect(t, !fake_sent(&f, `"code":"unrelated"`), "a diagnostic outside the requested range leaked into the codeAction request")
}

// req.end == req.offset (the zero value outside a selection) sends the same
// zero-width range as before; a real selection sends its actual span.
@(test)
test_server_code_actions_selection_range :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    defer fake_end(&f, s)
    defer free_all(context.temp_allocator)

    req := lang.Request{
        kind = .Code_Actions,
        path = SOURCE,
        ext = ".fake",
        source = BUFFER, // "alpha beta\ngamma"
        offset = 0,
        end = 5, // "alpha" selected
        revision = 1,
    }
    res := lang.Result{kind = .Code_Actions}
    testing.expect(t, server_ensure_started(s, &req), "the server did not start")
    request_answer(s, &req, &res)

    testing.expect(
        t,
        fake_sent(&f, `"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":5}}`),
        "the selection's end never reached the request",
    )
}

// A stop during the handshake cancels it, and does not wait out its deadline.
@(test)
test_server_stop_cancels_handshake :: proc(t: ^testing.T) {
    f: Fake
    s := fake_server(&f, CAPS_ALL)
    f.mute = true
    defer fake_end(&f, s)

    testing.expect(t, server_start(s, SOURCE))
    testing.expect(t, wait_sent(&f, `"method":"initialize"`), "the handshake never started")
    start := time.tick_now()
    server_stop(s)
    testing.expect(t, time.tick_since(start) < DEADLINE_START / 2, "the stop waited out the handshake")
}

// The walk up ends at the root, which keeps its separator.
@(test)
test_parent_dir_stops_at_the_root :: proc(t: ^testing.T) {
    Case :: struct {
        dir:  string,
        want: string, // "" when there is none
    }
    for c in ([]Case{
        {`C:\ws\src`, `C:\ws`},
        {`C:\ws`, `C:\`},
        {`C:\`, ""},
        {"C:/ws", "C:/"},
        {"C:", ""},
        {"/home/ws", "/home"},
        {"/home", "/"},
        {"/", ""},
        {`\\server\share\ws`, `\\server\share`},
        {`\\server`, ""},
        {"ws", ""},
        {"", ""},
    }) {
        got, ok := parent_dir(c.dir)
        testing.expectf(t, got == c.want && ok == (c.want != ""), "%q: got %q %v, want %q", c.dir, got, ok, c.want)
    }
}

// A didOpen that the closed connection drops leaves the document closed, so the
// next start opens it.
@(test)
test_lost_open_leaves_the_document_closed :: proc(t: ^testing.T) {
    mock: Mock
    s := Server{allocator = context.allocator}
    s.caps.open_close = true
    s.conn = conn_start(mock_transport(&mock), context.allocator)
    defer conn_destroy(s.conn)

    doc: Document
    document_init(&doc, WORKSPACE, "text", s.caps.encoding, context.allocator)
    defer document_destroy(&doc)
    server_send_open(&s, &doc, "fake")
    testing.expect(t, doc.open, "the open was not sent")

    mock_close(&mock)
    start := time.tick_now()
    for conn_state(s.conn) != .Closed && time.tick_since(start) < LIMIT {
        time.sleep(time.Millisecond)
    }
    server_send_open(&s, &doc, "fake")
    testing.expect(t, !doc.open, "a lost didOpen reads as open")
}
