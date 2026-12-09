-- Jai: keywords, types, directives, notes, `#string` here-strings, strings,
-- nested comments and procedure and type names at a declaration or a call.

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
            { match = [=[#[A-Za-z_]\w*]=], scope = "preproc" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "attribute" },
            { match = [=[\$[A-Za-z_]\w*]=], scope = "type" },
        },
    },
}
