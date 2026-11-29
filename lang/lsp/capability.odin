// What a server said it can do, read from the `initialize` reply. The value is
// written once, before the server becomes .Ready, and never again — that is what
// lets `supports` read it on the main thread with no lock.
package lsp

import "base:runtime"
import "core:encoding/json"
import "core:strings"

import lang ".."

// The `initialize` result key that advertises each request kind. Indexed by
// Request_Kind, so a new kind must name its key here as well. Package_Doc has no
// LSP equivalent of its own; it rides hoverProvider, the request it is actually
// sent as, so the two kinds are claimed together. Resolve_Completion rides
// completionProvider the same way — whether the server actually resolves is a
// second question, answered by `resolve_completions`.
@(private)
PROVIDER_KEYS := [lang.Request_Kind]string{
    .Definition = "definitionProvider",
    .Type_Definition = "typeDefinitionProvider",
    .Hover = "hoverProvider",
    .Document_Symbols = "documentSymbolProvider",
    .Workspace_Symbols = "workspaceSymbolProvider",
    .References = "referencesProvider",
    .Signature_Help = "signatureHelpProvider",
    .Completion = "completionProvider",
    .Package_Doc = "hoverProvider",
    .Rename = "renameProvider",
    .Diagnostics = "diagnosticProvider",
    .Syntax_Diagnostics = "", // in-client only; no server claims it
    .Code_Actions = "codeActionProvider",
    .Semantic_Tokens = "semanticTokensProvider",
    .Inlay_Hints = "inlayHintProvider",
    .Document_Highlight = "documentHighlightProvider",
    .Format = "documentFormattingProvider",
    .Format_Range = "documentRangeFormattingProvider",
    .Format_On_Type = "documentOnTypeFormattingProvider",
    .Execute_Command = "executeCommandProvider",
    .Resolve_Completion = "completionProvider",
    .Resolve_Action = "", // in-client only; a server resolves its own actions
    .Call_Hierarchy = "callHierarchyProvider",
    .Type_Hierarchy = "typeHierarchyProvider",
    .Implementations = "implementationProvider",
    .Selection_Range = "selectionRangeProvider",
    .Code_Lens = "codeLensProvider",
    .Declaration = "declarationProvider",
    .Folding_Range = "foldingRangeProvider",
    .Document_Link = "documentLinkProvider",
    .Linked_Editing_Range = "linkedEditingRangeProvider",
    .Progress = "", // unsolicited push; no capability gate, same as Package_Doc
    .Apply_Edit = "", // unsolicited push; no capability gate, same as Package_Doc
    .Message = "", // unsolicited push; no capability gate
}

// What one entry of a server's semantic-token legend means to Thor. `valid` is
// false for a token type that is dropped, so a server token can never overrule a
// grammar color with a worse one.
Token_Legend_Entry :: struct {
    kind:  lang.Token_Kind,
    valid: bool,
}

// One immutable answer per question the client asks of a server.
Capabilities :: struct {
    kinds:            bit_set[lang.Request_Kind],
    encoding:         Encoding,                 // how the server counts characters
    open_close:       bool,                     // it wants didOpen and didClose
    changes:          bool,                     // it wants didChange
    sync_incremental: bool,                     // didChange may send a range instead of the whole buffer
    saves:            bool,                     // it wants didSave
    save_text:        bool,                     // SaveOptions.includeText: didSave carries the buffer
    prepare_rename:   bool,                     // renameProvider.prepareProvider
    resolve_actions:  bool,                     // codeActionProvider.resolveProvider
    resolve_items:    bool,                     // completionProvider.resolveProvider
    resolve_lenses:   bool,                     // codeLensProvider.resolveProvider
    resolve_links:    bool,                     // documentLinkProvider.resolveProvider
    token_legend:     []Token_Legend_Entry,     // owned; indexed by the server's tokenTypes
    token_modifiers:  [32]lang.Token_Modifiers, // indexed by the bit of the server's tokenModifiers
    token_delta:      bool,                     // semanticTokensProvider.full.delta: the /full/delta method may be asked for
    token_full:       bool,                     // semanticTokensProvider.full
    token_range:      bool,                     // semanticTokensProvider.range: the /range method may be asked for
    on_type_triggers: []string,                 // owned; documentOnTypeFormattingProvider's trigger characters
    item_triggers:    []string,                 // owned; completionProvider's trigger characters
    allocator:        runtime.Allocator,        // what built token_legend
}

// Reads the `initialize` result. A reply that is not an object leaves a server
// that claims nothing, which is what stops a request reaching one that would
// answer an error to every one of them.
capabilities_decode :: proc(result: json.Value, allocator := context.allocator) -> Capabilities {
    caps      := Capabilities{encoding = .Utf16, allocator = allocator}
    root, rok := result.(json.Object)
    if !rok {
        return caps
    }
    advertised, aok := root["capabilities"].(json.Object)
    if !aok {
        return caps
    }

    for key, kind in PROVIDER_KEYS {
        if key != "" && provider(advertised, key) {
            caps.kinds += {kind}
        }
    }
    caps.encoding = encoding_of(advertised)
    decode_sync(&caps, advertised["textDocumentSync"])
    decode_legend(&caps, advertised["semanticTokensProvider"])
    decode_on_type_triggers(&caps, advertised["documentOnTypeFormattingProvider"])
    if options, ok := advertised["renameProvider"].(json.Object); ok {
        if flag, fok := options["prepareProvider"].(json.Boolean); fok {
            caps.prepare_rename = bool(flag)
        }
    }
    if options, ok := advertised["codeActionProvider"].(json.Object); ok {
        if flag, fok := options["resolveProvider"].(json.Boolean); fok {
            caps.resolve_actions = bool(flag)
        }
    }
    if options, ok := advertised["documentLinkProvider"].(json.Object); ok {
        if flag, fok := options["resolveProvider"].(json.Boolean); fok {
            caps.resolve_links = bool(flag)
        }
    }
    if options, ok := advertised["codeLensProvider"].(json.Object); ok {
        if flag, fok := options["resolveProvider"].(json.Boolean); fok {
            caps.resolve_lenses = bool(flag)
        }
    }
    if options, ok := advertised["completionProvider"].(json.Object); ok {
        if flag, fok := options["resolveProvider"].(json.Boolean); fok {
            caps.resolve_items = bool(flag)
        }
        if triggers, tok := options["triggerCharacters"].(json.Array); tok {
            caps.item_triggers = string_list(triggers, caps.allocator)
        }
    }
    return caps
}

// Frees the legend. Safe on a Capabilities no reply ever filled, which is what a
// server that never started leaves behind.
capabilities_destroy :: proc(caps: ^Capabilities) {
    if caps.token_legend != nil {
        delete(caps.token_legend, caps.allocator)
        caps.token_legend = nil
    }
    if caps.on_type_triggers != nil {
        for s in caps.on_type_triggers {
            delete(s, caps.allocator)
        }
        delete(caps.on_type_triggers, caps.allocator)
        caps.on_type_triggers = nil
    }
    if caps.item_triggers != nil {
        for s in caps.item_triggers {
            delete(s, caps.allocator)
        }
        delete(caps.item_triggers, caps.allocator)
        caps.item_triggers = nil
    }
}

// True when a provider key is advertised. A provider is `true` or an options
// object, and both mean the same thing here: the options describe how the method
// behaves, not whether it exists.
@(private)
provider :: proc(advertised: json.Object, key: string) -> bool {
    value, ok := advertised[key]
    if !ok {
        return false
    }
    if flag, is_bool := value.(json.Boolean); is_bool {
        return bool(flag)
    }
    if _, is_object := value.(json.Object); is_object {
        return true
    }
    return false
}

// The negotiated encoding. utf-16 is the protocol's default and its fallback: a
// server that names an encoding Thor did not offer is answered in the one every
// server must support.
@(private)
encoding_of :: proc(advertised: json.Object) -> Encoding {
    name, ok := advertised["positionEncoding"].(json.String)
    if !ok {
        return .Utf16
    }
    if strings.equal_fold(string(name), "utf-8") {
        return .Utf8
    }
    return .Utf16
}

// The semantic-token legend: the server's own list of token type names, which is
// what the indices of a token stream point into. A server that sends no legend
// gets no tokens read, since an index into a missing list names nothing.
// `full` is a bare `true` (full only) or `{"delta": true}` (full and delta).
@(private)
decode_legend :: proc(caps: ^Capabilities, value: json.Value) {
    options, ook := value.(json.Object)
    if !ook {
        return
    }
    #partial switch full in options["full"] {
    case json.Boolean:
        caps.token_full = bool(full)
    case json.Object:
        caps.token_full = true
        if flag, dok := full["delta"].(json.Boolean); dok {
            caps.token_delta = bool(flag)
        }
    }
    #partial switch range in options["range"] {
    case json.Boolean:
        caps.token_range = bool(range)
    case json.Object:
        caps.token_range = true
    }
    legend, lok := options["legend"].(json.Object)
    if !lok {
        return
    }
    if modifiers, mok := legend["tokenModifiers"].(json.Array); mok {
        for entry, bit in modifiers[:min(len(modifiers), len(caps.token_modifiers))] {
            name, _ := entry.(json.String)
            switch string(name) {
            case "deprecated":
                caps.token_modifiers[bit] = {.Deprecated}
            case "readonly":
                caps.token_modifiers[bit] = {.Constant}
            }
        }
    }
    names, nok := legend["tokenTypes"].(json.Array)
    if !nok || len(names) == 0 {
        return
    }
    entries := make([]Token_Legend_Entry, len(names), caps.allocator)
    for entry, index in names {
        name, is_name := entry.(json.String)
        if !is_name {
            continue
        }
        entries[index].kind, entries[index].valid = token_kind_of(string(name))
    }
    caps.token_legend = entries
}

// documentOnTypeFormattingProvider's trigger characters: a required
// `firstTriggerCharacter` plus an optional `moreTriggerCharacter` array. Not an
// object (the provider key is absent, or a server that only claims formatting/
// rangeFormatting) leaves the list empty, which manager_on_type_trigger reads
// as "never".
@(private)
decode_on_type_triggers :: proc(caps: ^Capabilities, value: json.Value) {
    options, ook := value.(json.Object)
    if !ook {
        return
    }
    first, fok := options["firstTriggerCharacter"].(json.String)
    if !fok || first == "" {
        return
    }
    triggers := make([dynamic]string, caps.allocator)
    append(&triggers, strings.clone(string(first), caps.allocator))
    if more, mok := options["moreTriggerCharacter"].(json.Array); mok {
        for entry in more {
            if s, sok := entry.(json.String); sok && s != "" {
                append(&triggers, strings.clone(string(s), caps.allocator))
            }
        }
    }
    caps.on_type_triggers = triggers[:]
}

// The Token_Kind a legend name means. A name Thor has no kind for is dropped:
// the seam is sparse by design, and `keyword`, `string`, `comment`, `number` and
// `operator` are already colored by the grammar. `Unresolved` is never produced —
// the absence of a token is not proof that a name is undeclared.
@(private)
token_kind_of :: proc(name: string) -> (lang.Token_Kind, bool) {
    switch name {
    case "parameter":
        return .Parameter, true
    case "variable":
        return .Local, true
    case "property", "member":
        return .Field, true
    case "function", "method":
        return .Procedure, true
    case "class", "struct", "interface", "enum", "type", "typeParameter", "typeAlias":
        return .Type, true
    case "enumMember":
        return .Enum_Member, true
    case "namespace", "module":
        return .Package, true
    }
    return .Local, false
}

// `textDocumentSync` is a TextDocumentSyncKind number or an options object. The
// number names the change kind alone, so open and close go with any kind but
// None. Kind 2 is Incremental; Thor sends a ranged didChange only when this is
// set, and falls back to the whole-buffer form otherwise — a content change
// with no range is the protocol's whole-document form and stays valid for any
// server, so the fallback is never wrong, only less efficient.
@(private)
decode_sync :: proc(caps: ^Capabilities, value: json.Value) {
    if kind, ok := number(value); ok {
        caps.open_close = kind != 0
        caps.changes = kind != 0
        caps.sync_incremental = kind == 2
        return
    }
    options, ook := value.(json.Object)
    if !ook {
        return
    }
    if flag, fok := options["openClose"].(json.Boolean); fok {
        caps.open_close = bool(flag)
    }
    if kind, kok := number(options["change"]); kok {
        caps.changes = kind != 0
        caps.sync_incremental = kind == 2
    }
    // `save` is a boolean or a SaveOptions object, whose includeText asks for the text.
    if save, sok := options["save"]; sok {
        if flag, fok := save.(json.Boolean); fok {
            caps.saves = bool(flag)
        } else if object, sobj := save.(json.Object); sobj {
            caps.saves = true
            if include, iok := object["includeText"].(json.Boolean); iok {
                caps.save_text = bool(include)
            }
        }
    }
}
