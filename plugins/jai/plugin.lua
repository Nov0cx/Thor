-- Jai: keywords, types, directives, notes, `#string` here-strings, strings,
-- nested comments and procedure and type names at a declaration or a call.

-- A type: pointer, array and variadic prefixes, a module qualifier and the name. Where a value
-- can stand too, only a capitalized name or a `$T` is a type.
local ID     = [=[[A-Za-z_]\w*]=]
local PREFIX = [=[(?:\*\s*|\[[^\]\n]*\]\s*|\.\.\s*)*]=]
local QUAL   = "(?:" .. ID .. [=[\.)*]=]
local NAME   = PREFIX .. QUAL .. [=[(\$?\$?]=] .. ID .. ")"
local CAMEL  = PREFIX .. QUAL .. [=[(\$?\$?[A-Z]\w*)]=]
local GROUP  = { match = [=[:\s*]=] .. NAME .. [=[\s*\(]=], captures = { "type" }, relex = true }
local INDEX  = { match = [=[\[]=], scope = "punctuation", open = true, push = "index" }

thor.register_language {
    name       = "Jai",
    extensions = { ".jai" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_", unicode = true },
        keywords  = {
            keyword  = {
                "if", "ifx", "else", "then", "case", "for", "while", "break", "continue", "return", "defer",
                "using", "cast", "xx", "inline", "no_inline", "struct", "union", "enum", "enum_flags",
                "remove", "push_context", "operator", "interface", "size_of", "type_of", "type_info",
                "is_constant", "initializer_of", "align_of",
            },
            type     = {
                "s8", "s16", "s32", "s64", "u8", "u16", "u32", "u64", "int", "float", "float32", "float64",
                "bool", "string", "void", "Type", "Any", "Code",
            },
            constant = { "true", "false", "null", "it", "it_index", "context", "temp" },
        },
        numbers   = { hex = true, bin = true, float = true, exponent = true, separator = "_" },
        strings   = { { '"', escape = "\\" } },
        heredoc   = { { start = "#string", indent = true, trailing = true } },
        comments  = { line = "//", block = { "/*", "*/" }, nested = true },
        operators = {
            "::", ":=", "..", "->", "<<=", ">>=", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=",
            "-=", "*=", "/=", "%=", "&=", "|=", "^=", ".*", "+", "-", "*", "/", "%", "&", "|", "^", "~",
            "!", "=", "<", ">", ":", "$",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        patterns  = {
            { match = [=[([A-Za-z_]\w*)\s*::\s*(inline\s+)?\(]=], captures = { "function" }, lookahead = true },
            { match = [=[([A-Za-z_]\w*)\s*::\s*(struct|union|enum|enum_flags)\b]=], captures = { "type" }, lookahead = true },
            { match = [=[(for)\s+(?:<=?\s*)?(?:\*\s*)?]=] .. ID .. [=[\s*(?:,\s*]=] .. ID .. [=[\s*)?:]=], captures = { "keyword" }, relex = true },
            { match = [=[:\s*]=] .. NAME, captures = { "type" }, relex = true },
            { match = [=[:\s*]=] .. NAME .. [=[\s*\(]=], captures = { "type" }, relex = true, push = "poly" },
            { match = "->", scope = "operator", push = "returns" },
            { match = [=[(cast)(?:\s*,\s*\w+)*\s*\(\s*]=] .. NAME, captures = { "keyword", "type" }, relex = true },
            { match = [=[(?:size_of|align_of|type_info|New|NewArray)\s*\(\s*(?:[^,()\n]*,\s*)?]=] .. CAMEL, captures = { "type" }, relex = true },
            { match = QUAL .. "(" .. ID .. [=[)\.[{\[]]=], captures = { "type" }, relex = true },
            { match = [=[\.([A-Za-z_]\w*)]=], captures = { "" }, relex = true, force = true },
            { match = [=[\.([A-Za-z_]\w*)\s*\(]=], captures = { "function" }, relex = true, force = true, lookahead = true },
            { match = [=[#[A-Za-z_]\w*]=], scope = "preproc" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "attribute" },
            { match = [=[\$[A-Za-z_]\w*]=], scope = "type" },
        },
        states    = {
            -- The results after `->`: each name is a type but the one before a `:`.
            returns = {
                inherit  = true,
                eol      = true,
                patterns = {
                    { match = [=[[{};)=]|#[A-Za-z_]\w*]=], back = true, pop = true },
                    { match = QUAL .. "(" .. ID .. ")", captures = { "type" }, relex = true },
                    GROUP,
                    INDEX,
                    { match = [=[(]=] .. ID .. [=[)\s*:]=], captures = { "" }, relex = true, force = true, lookahead = true },
                    { match = [=[\(]=], scope = "punctuation", open = true, push = "poly" },
                },
            },
            index   = {
                inherit  = true,
                patterns = { INDEX, { match = [=[\]]=], scope = "punctuation", close = true, pop = true } },
            },
            -- Polymorphic arguments and grouped results: a capitalized name is a type.
            poly    = {
                inherit  = true,
                patterns = {
                    { match = [=[\(]=], scope = "punctuation", open = true, push = "poly" },
                    { match = [=[\)]=], scope = "punctuation", close = true, pop = true },
                    { match = QUAL .. [=[(\$?[A-Z]\w*)]=], captures = { "type" }, relex = true },
                    GROUP,
                    INDEX,
                    { match = [=[([A-Za-z_]\w*)\s*[:=]]=], captures = { "" }, relex = true, force = true, lookahead = true },
                },
            },
        },
    },
}
