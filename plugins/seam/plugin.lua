-- Seam (https://github.com/Nov0cx/Seam): keywords, built-in types, constants,
-- `#` directives, `@` notes, `#string` here-strings, strings, nested comments,
-- polymorphic `$T` parameters and procedure and type names at a declaration or
-- a call.

thor.register_language {
    name       = "Seam",
    extensions = { ".sm", ".smi" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_", unicode = true },
        keywords  = {
            keyword  = {
                "if", "else", "then", "ifx", "for", "return", "defer", "errdefer", "or_return", "or_else",
                "or_break", "case", "switch", "break", "continue", "struct", "union", "enum", "enum_flags",
                "using", "cast", "xx", "push_context", "operator",
            },
            type     = {
                "s8", "s16", "s32", "s64", "int", "u8", "u16", "u32", "u64", "f32", "f64", "float", "bool",
                "string", "void", "Type", "Any", "Code", "TypedCode", "TypeInfo",
            },
            constant = { "true", "false", "null", "it", "itIndex", "context", "OS" },
        },
        numbers   = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_" },
        strings   = { { '"', escape = "\\" } },
        heredoc   = { { start = "#string", indent = true, trailing = true } },
        comments  = { line = "//", block = { "/*", "*/" }, nested = true },
        operators = {
            "<<=", ">>=", "..<", "..=", "::", ":=", "..", "->", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||",
            "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", ".*", "+", "-", "*", "/", "%", "&", "|", "^",
            "~", "!", "=", "<", ">", ":", "$", "`",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        patterns  = {
            { match = [=[([A-Za-z_]\w*)\s*::\s*\(]=], captures = { "function" }, lookahead = true },
            { match = [=[([A-Za-z_]\w*)\s*::\s*(struct|union|enum|enum_flags)\b]=], captures = { "type" }, lookahead = true },
            { match = [=[#[A-Za-z_]\w*]=], scope = "preproc" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "attribute" },
            { match = [=[\$[A-Za-z_]\w*]=], scope = "type" },
            { match = "'", scope = "invalid" },
        },
    },
}
