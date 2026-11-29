// One round trip per request kind: the method it is sent as, the params it
// carries, and the connection it goes over. The reply is read in decode.odin.
//
// Everything here runs on a pool worker, which may block. The connection is held
// shared for the whole trip, so the pump cannot free it under a request, and the
// server's copy of the file is brought up to date first — the pump sends document
// events on its own schedule, and a position against text the server does not
// have is silently the wrong position.
package lsp

import "core:encoding/json"
import "core:log"
import "core:sync"
import "core:time"

import lang ".."

// How long an interactive request may take. Completion and signature help are
// drawn while the user types, so a slow server must not hold a worker.
DEADLINE_INTERACTIVE :: 3 * time.Second

// How long a whole-file request may take. A cold index answers references and
// semantic tokens well inside it.
DEADLINE_HEAVY :: 15 * time.Second

// The method each kind is sent as. An empty entry is a kind no server answers
// here. Package_Doc has no LSP method of its own; it rides textDocument/hover
// (decode_package_doc reads the same reply differently than decode_hover does).
// A hierarchy kind is sent as its prepare method; decode_hierarchy sends the second step.
@(private)
METHODS := [lang.Request_Kind]string{
    .Definition = "textDocument/definition",
    .Type_Definition = "textDocument/typeDefinition",
    .Hover = "textDocument/hover",
    .Document_Symbols = "textDocument/documentSymbol",
    .Workspace_Symbols = "workspace/symbol",
    .References = "textDocument/references",
    .Signature_Help = "textDocument/signatureHelp",
    .Completion = "textDocument/completion",
    .Package_Doc = "textDocument/hover",
    .Rename = "textDocument/rename",
    .Diagnostics = "textDocument/diagnostic",
    .Syntax_Diagnostics = "", // in-client only
    .Code_Actions = "textDocument/codeAction",
    .Semantic_Tokens = "textDocument/semanticTokens/full",
    .Inlay_Hints = "textDocument/inlayHint",
    .Document_Highlight = "textDocument/documentHighlight",
    .Format = "textDocument/formatting",
    .Format_Range = "textDocument/rangeFormatting",
    .Format_On_Type = "textDocument/onTypeFormatting",
    .Execute_Command = "workspace/executeCommand",
    .Resolve_Completion = "completionItem/resolve",
    .Resolve_Action = "", // in-client only
    .Call_Hierarchy = "textDocument/prepareCallHierarchy",
    .Type_Hierarchy = "textDocument/prepareTypeHierarchy",
    .Implementations = "textDocument/implementation",
    .Selection_Range = "textDocument/selectionRange",
    .Code_Lens = "textDocument/codeLens",
    .Declaration = "textDocument/declaration",
    .Folding_Range = "textDocument/foldingRange",
    .Document_Link = "textDocument/documentLink",
    .Linked_Editing_Range = "textDocument/linkedEditingRange",
    .Progress = "", // unsolicited push, never sent as an outgoing request
    .Apply_Edit = "", // unsolicited push, never sent as an outgoing request
    .Message = "", // unsolicited push, never sent as an outgoing request
}

// One request in flight, and what it needs to turn positions into byte offsets.
// Everything owned here is on the worker's temp allocator, which the pool frees
// after the job.
@(private)
Ask :: struct {
    server:                      ^Server,
    conn:                        ^Conn,
    req:                         ^lang.Request,
    uri:                         string,                 // the request file's URI
    lines:                       Line_Index,             // over req.source, in the encoding the server counts in
    texts:                       map[string]string,      // path -> LF-collapsed source; one read per file
    raws:                        map[string]^Line_Index, // path -> index over the raw disk bytes; nil marks an unreadable file
    // Semantic_Tokens only: set when the server supports delta and this file
    // has a cached resultId, which is what turns the request into
    // .../full/delta instead of .../full.
    semantic_previous_result_id: string,
    // Semantic_Tokens only: the /range method was asked, so the reply is no full array to cache.
    semantic_range:              bool,
    // Semantic_Tokens with semantic_range: the span asked for.
    semantic_lo, semantic_hi:    int,
    deadline:                    time.Duration, // what a follow-up request of the same answer may wait
}

// Sends one request and fills `res` from the reply. A kind with no method, a
// connection that ended, a deadline, a cancel and a reply that named nothing all
// leave res.ok false, which the seam reads as "found nothing".
request_answer :: proc(s: ^Server, req: ^lang.Request, res: ^lang.Result) {
    method := METHODS[req.kind]
    if method == "" || server_latched(s) {
        return
    }

    sync.rw_mutex_shared_lock(&s.conn_lock)
    defer sync.rw_mutex_shared_unlock(&s.conn_lock)
    if s.conn == nil {
        return
    }
    server_sync_document(s, req)

    ask := Ask{
        server = s,
        conn = s.conn,
        req = req,
        uri = uri_from_path(req.path, context.temp_allocator),
        lines = line_index_build(req.source, s.caps.encoding, context.temp_allocator),
        texts = make(map[string]string, allocator = context.temp_allocator),
        raws = make(map[string]^Line_Index, allocator = context.temp_allocator),
    }

    // A span asked for, or a server with no full method, takes /range.
    if req.kind == .Semantic_Tokens {
        ask.semantic_range, ask.semantic_lo, ask.semantic_hi = semantic_span(s.caps, req)
        if ask.semantic_range {
            method = "textDocument/semanticTokens/range"
        }
    }

    // A cached resultId turns this into a delta request — cheaper for the
    // server to answer and for us to decode, on every keystroke's re-fetch.
    if req.kind == .Semantic_Tokens && s.caps.token_delta && !ask.semantic_range {
        if id := server_semantic_result_id(s, req.path, context.temp_allocator); id != "" {
            ask.semantic_previous_result_id = id
            method = "textDocument/semanticTokens/full/delta"
        }
    }

    // A server that advertises prepareProvider gets one veto before the rename
    // itself: a null (or defaultBehavior:false) reply means "not renameable
    // here", and sending textDocument/rename anyway would ask a question the
    // server already answered.
    if req.kind == .Rename && s.caps.prepare_rename && !prepare_rename_ok(&ask) {
        return
    }

    // Resolve_Completion rides completionProvider, which every completing server
    // advertises; only one that also sets resolveProvider answers the method.
    if req.kind == .Resolve_Completion && (!s.caps.resolve_items || req.item == "") {
        return
    }

    // Another backend already answered a merge: wait no longer than its budget, and a cut is no miss of this server.
    deadline  := request_deadline(req.kind, s.deadline_percent)
    merge_cut := false
    if req.merge_by != {} {
        left := time.tick_diff(time.tick_now(), req.merge_by)
        if left <= 0 {
            return
        }
        if left < deadline {
            deadline, merge_cut = left, true
        }
    }

    ask.deadline = deadline
    params     := request_params(&ask)
    value, err := conn_call(ask.conn, method, params, deadline, req.cancel)
    defer conn_free_value(ask.conn, value)
    #partial switch err {
    case .Timeout:
        log.debugf("lsp: %s answered %v to %s", s.config.id, err, method)
        if !merge_cut {
            server_note_missed(s, req.kind)
        }
        return
    case .Server_Error:
        log.debugf("lsp: %s answered %v to %s", s.config.id, err, method)
        server_note_answered(s, req.kind)
        return
    case .None:
        server_note_answered(s, req.kind)
    case:
        return
    }
    request_decode(&ask, value, res)
}

// The params of one request. Every kind but Workspace_Symbols names the document;
// all but the whole-file ones name a position in it as well.
@(private)
request_params :: proc(ask: ^Ask) -> string {
    // workspace/symbol names no document at all. `req.query` is "" for an
    // unfiltered scan (the picker's initial fetch); a server that only answers
    // a non-empty query (clangd, gopls) lists nothing until one is typed.
    if ask.req.kind == .Workspace_Symbols {
        out := make([dynamic]u8, context.temp_allocator)
        append(&out, `{"query":`)
        write_quoted(&out, ask.req.query)
        append(&out, `}`)
        return string(out[:])
    }

    // workspace/executeCommand names no document either. The arguments ride
    // through as the raw JSON array the offer carried, so a server sees back
    // exactly the shape it sent.
    if ask.req.kind == .Execute_Command {
        out := make([dynamic]u8, context.temp_allocator)
        append(&out, `{"command":`)
        write_quoted(&out, ask.req.command)
        if ask.req.command_args != "" {
            append(&out, `,"arguments":`)
            append(&out, ask.req.command_args)
        }
        append(&out, `}`)
        return string(out[:])
    }

    // completionItem/resolve takes the candidate itself as its params: the server
    // gets back the object it sent, `data` and all, and answers a filled-in copy.
    if ask.req.kind == .Resolve_Completion {
        return ask.req.item
    }

    out := make([dynamic]u8, context.temp_allocator)
    append(&out, `{"textDocument":{"uri":`)
    write_quoted(&out, ask.uri)
    append(&out, `}`)

    #partial switch ask.req.kind {
    case .Document_Symbols, .Format, .Code_Lens, .Folding_Range, .Document_Link:
    case .Diagnostics:
        if id := server_diagnostic_result_id(ask.server, ask.req.path, context.temp_allocator); id != "" {
            append(&out, `,"previousResultId":`)
            write_quoted(&out, id)
        }
    case .Selection_Range:
        line, character := position_from_offset(&ask.lines, ask.req.offset)
        append(&out, `,"positions":[{"line":`)
        write_number(&out, i64(line))
        append(&out, `,"character":`)
        write_number(&out, i64(character))
        append(&out, `}]`)
    case .Semantic_Tokens:
        if ask.semantic_range {
            write_range(&out, &ask.lines, ask.semantic_lo, ask.semantic_hi)
        } else if ask.semantic_previous_result_id != "" {
            append(&out, `,"previousResultId":`)
            write_quoted(&out, ask.semantic_previous_result_id)
        }
    case .Format_Range, .Inlay_Hints:
        // Format_Range: a selection aligned to whole lines; Inlay_Hints: the visible window.
        write_range(&out, &ask.lines, ask.req.offset, ask.req.end)
    case .Code_Actions:
        // req.end == req.offset outside a selection, so this is a zero-width
        // range at the caret exactly as before; a real selection sends its
        // actual span, unlocking selection-scoped actions.
        start_line, start_character := position_from_offset(&ask.lines, ask.req.offset)
        end_line, end_character     := position_from_offset(&ask.lines, ask.req.end)
        append(&out, `,"range":{"start":{"line":`)
        write_number(&out, i64(start_line))
        append(&out, `,"character":`)
        write_number(&out, i64(start_character))
        append(&out, `},"end":{"line":`)
        write_number(&out, i64(end_line))
        append(&out, `,"character":`)
        write_number(&out, i64(end_character))
        append(&out, `}}`)
    case:
        line, character := position_from_offset(&ask.lines, ask.req.offset)
        append(&out, `,"position":{"line":`)
        write_number(&out, i64(line))
        append(&out, `,"character":`)
        write_number(&out, i64(character))
        append(&out, `}`)
    }

    #partial switch ask.req.kind {
    case .References:
        // A declaration is not a use of itself; Thor's own references drop it.
        append(&out, `,"context":{"includeDeclaration":false}`)
    case .Completion:
        // TriggerCharacter (2) only for a character the server itself named — a
        // server that offers members solely on its own trigger lists nothing
        // when the same keystroke arrives as Invoked (1).
        if trigger_character(ask) {
            append(&out, `,"context":{"triggerKind":2,"triggerCharacter":`)
            write_quoted(&out, ask.req.trigger)
            append(&out, `}`)
        } else {
            append(&out, `,"context":{"triggerKind":1}`)
        }
    case .Rename:
        append(&out, `,"newName":`)
        write_quoted(&out, ask.req.new_name)
    case .Code_Actions:
        // A server that gates a fix on seeing its own diagnostic (basedpyright's
        // "add missing import") needs it echoed back here; the cache is kept
        // per-document by document_replace_diagnostics.
        start_line, start_character := position_from_offset(&ask.lines, ask.req.offset)
        end_line, end_character     := position_from_offset(&ask.lines, ask.req.end)
        diagnostics                 := server_code_action_diagnostics(
            ask.server,
            ask.req.path,
            start_line,
            start_character,
            end_line,
            end_character,
            context.temp_allocator,
        )
        append(&out, `,"context":{"diagnostics":[`)
        append(&out, diagnostics)
        append(&out, `]}`)
    case .Format_On_Type:
        append(&out, `,"ch":`)
        write_quoted(&out, ask.req.trigger)
        append_formatting_options(&out, ask)
    case .Format, .Format_Range:
        append_formatting_options(&out, ask)
    }
    append(&out, `}`)
    return string(out[:])
}

// FormattingOptions.tabSize/insertSpaces from the buffer's indent. tabSize falls
// back to 4 when the request carries no buffer tab width.
@(private)
append_formatting_options :: proc(out: ^[dynamic]u8, ask: ^Ask) {
    tab_size := ask.req.tab_size
    if tab_size <= 0 {
        tab_size = 4
    }
    append(out, `,"options":{"tabSize":`)
    write_number(out, i64(tab_size))
    append(out, ask.req.use_tabs ? `,"insertSpaces":false}` : `,"insertSpaces":true}`)
}

// Sends textDocument/prepareRename at the caret. False means "not renameable
// here": an RPC error, a null reply, or an explicit defaultBehavior:false. A
// Range, a {range,placeholder} object or defaultBehavior:true all mean go
// ahead — textDocument/rename itself still verifies the identifier.
@(private)
prepare_rename_ok :: proc(ask: ^Ask) -> bool {
    out := make([dynamic]u8, context.temp_allocator)
    append(&out, `{"textDocument":{"uri":`)
    write_quoted(&out, ask.uri)
    append(&out, `},"position":{"line":`)
    line, character := position_from_offset(&ask.lines, ask.req.offset)
    write_number(&out, i64(line))
    append(&out, `,"character":`)
    write_number(&out, i64(character))
    append(&out, `}}`)

    value, err := conn_call(ask.conn, "textDocument/prepareRename", string(out[:]), DEADLINE_INTERACTIVE, ask.req.cancel)
    defer conn_free_value(ask.conn, value)
    if err != .None {
        return false
    }
    if _, is_null := value.(json.Null); is_null {
        return false
    }
    if object, ok := value.(json.Object); ok {
        if flag, fok := object["defaultBehavior"].(json.Boolean); fok {
            return bool(flag)
        }
    }
    return true
}

// True when the character that opened the popup is one the server asked to be
// told about.
@(private)
trigger_character :: proc(ask: ^Ask) -> bool {
    if ask.req.trigger == "" {
        return false
    }
    for t in ask.server.caps.item_triggers {
        if t == ask.req.trigger {
            return true
        }
    }
    return false
}

@(private)
request_deadline :: proc(kind: lang.Request_Kind, percent := 100) -> time.Duration {
    deadline := DEADLINE_INTERACTIVE
    #partial switch kind {
    case .Document_Symbols,
        .Workspace_Symbols,
        .References,
        .Diagnostics,
        .Semantic_Tokens,
        .Rename,
        .Package_Doc,
        .Format,
        .Format_Range,
        .Code_Lens,
        .Folding_Range,
        .Document_Link:
        deadline = DEADLINE_HEAVY
    }
    if percent > 0 && percent != 100 {
        deadline = deadline * time.Duration(percent) / 100
    }
    return deadline
}

// The LF-collapsed text of a file, read once per request. The request's own file
// needs no read: its buffer came with it. A file the server already holds open
// answers from that buffer, not disk — the server's positions were computed
// against it, and disk can be stale or (as in a workspace-wide rename touching
// an unsaved tab) simply wrong.
@(private)
ask_source :: proc(ask: ^Ask, path: string) -> (string, bool) {
    if lang.path_equal(path, ask.req.path) {
        return ask.req.source, true
    }
    if text, found := ask.texts[path]; found {
        return text, text != ""
    }
    if text, held := server_document_text(ask.server, path, context.temp_allocator); held {
        // thor:ignore mem/temp-escape
        ask.texts[clone_temp(path)] = text
        return text, true
    }
    text, read := lang.source_read(path, context.temp_allocator)
    ask.texts[clone_temp(path)] = read ? text : ""
    return text, read
}

// The line index of a file as the server read it, CRLF intact, built once per
// request. nil means the file could not be read.
@(private)
ask_raw_index :: proc(ask: ^Ask, path: string) -> ^Line_Index {
    if index, found := ask.raws[path]; found {
        return index
    }
    key       := clone_temp(path)
    raw, read := read_raw(path)
    if !read {
        ask.raws[key] = nil
        return nil
    }
    index := new(Line_Index, context.temp_allocator)
    index^ = line_index_build(raw, ask.server.caps.encoding, context.temp_allocator)
    // thor:ignore mem/temp-escape
    ask.raws[key] = index
    return index
}

// Writes `,"range":{...}` for the byte span [lo, hi).
@(private = "file")
write_range :: proc(out: ^[dynamic]u8, lines: ^Line_Index, lo, hi: int) {
    start_line, start_character := position_from_offset(lines, lo)
    end_line, end_character     := position_from_offset(lines, hi)
    append(out, `,"range":{"start":{"line":`)
    write_number(out, i64(start_line))
    append(out, `,"character":`)
    write_number(out, i64(start_character))
    append(out, `},"end":{"line":`)
    write_number(out, i64(end_line))
    append(out, `,"character":`)
    write_number(out, i64(end_character))
    append(out, `}}`)
}

// Whether a semantic-token request takes /range, and its span: a request that names a span, or a server with no full method.
@(private)
semantic_span :: proc(caps: Capabilities, req: ^lang.Request) -> (use_range: bool, lo, hi: int) {
    if !caps.token_range || (req.end <= req.offset && caps.token_full) {
        return
    }
    if req.end > req.offset {
        return true, req.offset, req.end
    }
    return true, 0, len(req.source)
}
