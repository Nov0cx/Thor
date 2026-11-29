package lsp

import "core:encoding/json"
import "core:testing"

import lang ".."

// Run from the repository root: odin test lang/lsp

@(private = "file")
decode :: proc(text: string) -> Capabilities {
    value, err := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
    if err != .None {
        return {}
    }
    return capabilities_decode(value, context.temp_allocator)
}

// A provider is `true` or an options object, and both mean the method exists.
// Anything else — false, null, a key that is not there — means it does not.
@(test)
test_capabilities_providers :: proc(t: ^testing.T) {
    caps := decode(
        `{"capabilities": {
            "definitionProvider": true,
            "hoverProvider": {"workDoneProgress": true},
            "renameProvider": false,
            "referencesProvider": null,
            "completionProvider": {"triggerCharacters": ["."]},
            "semanticTokensProvider": {"legend": {"tokenTypes": []}, "full": true}
        }}`,
    )

    // Resolve_Completion rides completionProvider, the way Package_Doc rides
    // hoverProvider; whether the server actually resolves is a second question.
    testing.expect_value(t, caps.kinds, bit_set[lang.Request_Kind]{.Definition, .Hover, .Package_Doc, .Completion, .Resolve_Completion, .Semantic_Tokens})
}

// A reply that is not a capabilities object leaves a server that claims nothing,
// so no request is ever sent to it.
@(test)
test_capabilities_empty :: proc(t: ^testing.T) {
    cases := []string{"null", "{}", `{"capabilities": null}`, `{"capabilities": []}`, `{"serverInfo": {"name": "x"}}`}
    for text in cases {
        caps := decode(text)
        testing.expectf(t, caps.kinds == {}, "%q claimed %v", text, caps.kinds)
        testing.expectf(t, caps.encoding == .Utf16, "%q negotiated %v", text, caps.encoding)
        testing.expectf(t, !caps.open_close && !caps.changes && !caps.saves, "%q wants documents", text)
    }
}

// Package_Doc is Thor's own idea with no LSP method of its own; it rides
// hoverProvider, the request it is actually sent as, so the two kinds are
// claimed together and a `packageDocProvider` key (which does not exist in the
// protocol) claims neither.
@(test)
test_capabilities_package_doc_follows_hover :: proc(t: ^testing.T) {
    with_hover := decode(`{"capabilities": {"hoverProvider": true}}`)
    testing.expect(t, .Hover in with_hover.kinds)
    testing.expect(t, .Package_Doc in with_hover.kinds)

    without_hover := decode(`{"capabilities": {"packageDocProvider": true, "definitionProvider": true}}`)
    testing.expect(t, .Package_Doc not_in without_hover.kinds)
    testing.expect(t, .Definition in without_hover.kinds)
}

// utf-16 is the protocol default and the fallback for anything Thor cannot
// count in.
@(test)
test_capabilities_encoding :: proc(t: ^testing.T) {
    Case :: struct {
        text: string,
        want: Encoding,
    }
    cases := []Case{
        {`{"capabilities": {}}`, .Utf16},
        {`{"capabilities": {"positionEncoding": "utf-16"}}`, .Utf16},
        {`{"capabilities": {"positionEncoding": "utf-8"}}`, .Utf8},
        {`{"capabilities": {"positionEncoding": "UTF-8"}}`, .Utf8},
        {`{"capabilities": {"positionEncoding": "utf-32"}}`, .Utf16},
        {`{"capabilities": {"positionEncoding": 8}}`, .Utf16},
    }
    for entry in cases {
        got := decode(entry.text).encoding
        testing.expectf(t, got == entry.want, "%q gave %v, wanted %v", entry.text, got, entry.want)
    }
}

// textDocumentSync is a number or an options object. The number names the change
// kind alone, and every kind but None takes open and close with it.
@(test)
test_capabilities_sync_number :: proc(t: ^testing.T) {
    none := decode(`{"capabilities": {"textDocumentSync": 0}}`)
    testing.expect(t, !none.open_close)
    testing.expect(t, !none.changes)
    testing.expect(t, !none.sync_incremental)

    full := decode(`{"capabilities": {"textDocumentSync": 1}}`)
    testing.expect(t, full.open_close)
    testing.expect(t, full.changes)
    testing.expect(t, !full.sync_incremental)

    incremental := decode(`{"capabilities": {"textDocumentSync": 2}}`)
    testing.expect(t, incremental.open_close)
    testing.expect(t, incremental.changes)
    testing.expect(t, incremental.sync_incremental)
}

// The options form states each half on its own, and `save` counts as wanted
// whether it is a boolean or the options object.
@(test)
test_capabilities_sync_options :: proc(t: ^testing.T) {
    both := decode(`{"capabilities": {"textDocumentSync": {"openClose": true, "change": 1, "save": true}}}`)
    testing.expect(t, both.open_close)
    testing.expect(t, both.changes)
    testing.expect(t, both.saves)
    testing.expect(t, !both.save_text)
    testing.expect(t, !both.sync_incremental)

    incremental := decode(`{"capabilities": {"textDocumentSync": {"openClose": true, "change": 2, "save": true}}}`)
    testing.expect(t, incremental.sync_incremental)

    save_options := decode(`{"capabilities": {"textDocumentSync": {"openClose": true, "save": {"includeText": true}}}}`)
    testing.expect(t, save_options.open_close)
    testing.expect(t, !save_options.changes)
    testing.expect(t, save_options.saves)
    testing.expect(t, save_options.save_text)

    quiet := decode(`{"capabilities": {"textDocumentSync": {"openClose": true, "change": 0, "save": false}}}`)
    testing.expect(t, quiet.open_close)
    testing.expect(t, !quiet.changes)
    testing.expect(t, !quiet.saves)
}

// A whole reply of the shape clangd sends, since the pieces are only correct
// together.
@(test)
test_capabilities_real_reply :: proc(t: ^testing.T) {
    caps := decode(
        `{"capabilities": {
            "positionEncoding": "utf-8",
            "textDocumentSync": {"openClose": true, "change": 2, "save": true},
            "definitionProvider": true,
            "hoverProvider": true,
            "documentSymbolProvider": true,
            "workspaceSymbolProvider": true,
            "referencesProvider": true,
            "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
            "completionProvider": {"resolveProvider": false},
            "renameProvider": {"prepareProvider": true},
            "codeActionProvider": {"codeActionKinds": ["quickfix"]},
            "semanticTokensProvider": {"full": true},
            "inlayHintProvider": true,
            "documentHighlightProvider": true,
            "typeDefinitionProvider": true,
            "executeCommandProvider": {"commands": ["clangd.applyFix"]}
        }, "serverInfo": {"name": "clangd", "version": "18"}}`,
    )

    testing.expect_value(t, caps.encoding, Encoding.Utf8)
    testing.expect(t, caps.open_close && caps.changes && caps.saves)
    testing.expect_value(
        t,
        caps.kinds,
        lang.FEATURES_ALL -
            {
                .Diagnostics,
                .Syntax_Diagnostics,
                .Progress,
                .Apply_Edit,
                .Message,
                .Format,
                .Format_Range,
                .Format_On_Type,
                .Resolve_Action,
                .Call_Hierarchy,
                .Type_Hierarchy,
                .Implementations,
                .Selection_Range,
                .Code_Lens,
                .Declaration,
                .Folding_Range,
                .Document_Link,
                .Linked_Editing_Range,
            },
    )
}

// completionProvider's own options: whether the server fills a candidate in on a
// second round trip, and the characters it wants to be told about.
@(test)
test_capabilities_completion_options :: proc(t: ^testing.T) {
    caps := decode(`{"capabilities": {
            "completionProvider": {"resolveProvider": true, "triggerCharacters": [".", ":"]}
        }}`)

    testing.expect(t, .Completion in caps.kinds)
    testing.expect(t, .Resolve_Completion in caps.kinds)
    testing.expect(t, caps.resolve_items)
    testing.expect_value(t, len(caps.item_triggers), 2)
    if len(caps.item_triggers) == 2 {
        testing.expect_value(t, caps.item_triggers[0], ".")
    }
}

// A server that completes but never resolves claims the kind through the same
// provider key, so the request path checks resolve_items rather than the bit.
@(test)
test_capabilities_completion_without_resolve :: proc(t: ^testing.T) {
    caps := decode(`{"capabilities": {"completionProvider": true}}`)

    testing.expect(t, .Completion in caps.kinds)
    testing.expect(t, !caps.resolve_items, "no resolveProvider means no second round trip")
    testing.expect_value(t, len(caps.item_triggers), 0)
}

// documentFormattingProvider / documentRangeFormattingProvider both follow the
// same bool-or-options rule as every other provider key.
@(test)
test_capabilities_formatting_providers :: proc(t: ^testing.T) {
    caps := decode(
        `{"capabilities": {
            "documentFormattingProvider": true,
            "documentRangeFormattingProvider": {"workDoneProgress": true}
        }}`,
    )
    testing.expect(t, .Format in caps.kinds)
    testing.expect(t, .Format_Range in caps.kinds)
    testing.expect(t, .Format_On_Type not_in caps.kinds)
}

// documentOnTypeFormattingProvider's firstTriggerCharacter is required and
// moreTriggerCharacter optional; both land in on_type_triggers, in order.
@(test)
test_capabilities_on_type_triggers :: proc(t: ^testing.T) {
    with_more := decode(
        `{"capabilities": {
            "documentOnTypeFormattingProvider": {
                "firstTriggerCharacter": "}",
                "moreTriggerCharacter": [";", "\n"]
            }
        }}`,
    )
    testing.expect(t, .Format_On_Type in with_more.kinds)
    testing.expect_value(t, len(with_more.on_type_triggers), 3)
    testing.expect_value(t, with_more.on_type_triggers[0], "}")
    testing.expect_value(t, with_more.on_type_triggers[1], ";")
    testing.expect_value(t, with_more.on_type_triggers[2], "\n")

    first_only := decode(`{"capabilities": {"documentOnTypeFormattingProvider": {"firstTriggerCharacter": ":"}}}`)
    testing.expect_value(t, len(first_only.on_type_triggers), 1)
    testing.expect_value(t, first_only.on_type_triggers[0], ":")

    absent := decode(`{"capabilities": {}}`)
    testing.expect(t, absent.on_type_triggers == nil)
}

// renameProvider.prepareProvider and codeActionProvider.resolveProvider are
// each one flag inside an options object — a bare `true` claims the method but
// not the sub-option, and PROVIDER_KEYS alone cannot see that far.
@(test)
test_capabilities_prepare_and_resolve_options :: proc(t: ^testing.T) {
    both := decode(
        `{"capabilities": {
            "renameProvider": {"prepareProvider": true},
            "codeActionProvider": {"resolveProvider": true}
        }}`,
    )
    testing.expect(t, both.prepare_rename)
    testing.expect(t, both.resolve_actions)

    bare := decode(`{"capabilities": {"renameProvider": true, "codeActionProvider": true}}`)
    testing.expect(t, !bare.prepare_rename)
    testing.expect(t, !bare.resolve_actions)

    absent := decode(`{"capabilities": {}}`)
    testing.expect(t, !absent.prepare_rename)
    testing.expect(t, !absent.resolve_actions)
}

// The legend's tokenModifiers name the bit each modifier takes.
@(test)
test_capabilities_token_modifiers :: proc(t: ^testing.T) {
    caps := decode(
        `{"capabilities": {"semanticTokensProvider": {"full": true, "legend": {"tokenTypes": ["variable"], "tokenModifiers": ["declaration", "deprecated", "readonly"]}}}}`,
    )
    testing.expect_value(t, caps.token_modifiers[0], lang.Token_Modifiers{})
    testing.expect_value(t, caps.token_modifiers[1], lang.Token_Modifiers{.Deprecated})
    testing.expect_value(t, caps.token_modifiers[2], lang.Token_Modifiers{.Constant})
}
