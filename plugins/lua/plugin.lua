-- Lua: keywords, constants, strings, long strings, long and line comments,
-- block folds and function names at a call or a definition.

thor.register_language {
    name       = "Lua",
    extensions = { ".lua" },
    grammar    = thor.lexer {
        keywords      = {
            keyword  = {
                "and", "break", "do", "else", "elseif", "end", "for", "function", "goto", "if", "in",
                "local", "not", "or", "repeat", "return", "then", "until", "while",
            },
            constant = { "true", "false", "nil", "self", "_ENV", "_G" },
        },
        numbers       = "lua",
        strings       = {
            { '"', escape = "\\", continues = true },
            { "'", escape = "\\", continues = true },
        },
        raw           = {
            { start = "--[", fill = "=", mid = "[", close_start = "]", close_end = "]", scope = "comment" },
            { start = "[", fill = "=", mid = "[", close_start = "]", close_end = "]" },
        },
        comments      = { line = "--" },
        operators     = {
            "...", "..", "==", "~=", "<=", ">=", "<<", ">>", "//", "::", "+", "-", "*", "/", "%", "^", "#",
            "&", "~", "|", "=", "<", ">",
        },
        brackets      = {
            { "{", "}" }, { "(", ")" }, { "[", "]" },
            { "function", "end" }, { "if", "end" }, { "do", "end" }, { "repeat", "until" },
        },
        calls         = true,
    },
}
