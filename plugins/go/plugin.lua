-- Go: keywords, built-in types and constants, interpreted and raw strings,
-- runes, comments, package names and function names at a call or a definition.

thor.register_language {
    name       = "Go",
    extensions = { ".go" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
                "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range",
                "return", "select", "struct", "switch", "type", "var",
            },
            type     = {
                "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32",
                "float64", "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8",
                "uint16", "uint32", "uint64", "uintptr",
            },
            constant = { "true", "false", "nil", "iota" },
        },
        numbers   = "go",
        strings   = {
            { '"', escape = "\\" },
            { "`", multiline = true },
            { "'", escape = "\\", scope = "character" },
        },
        comments  = { line = "//", block = { "/*", "*/" } },
        operators = {
            "<<=", ">>=", "&^=", "...", ":=", "<-", "++", "--", "<<", ">>", "&^", "<=", ">=", "==", "!=",
            "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|",
            "^", "!", "=", "<", ">", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { func = "function", type = "type", package = "namespace" },
    },
}
