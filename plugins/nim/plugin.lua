-- Nim: keywords, built-in types, constants, pragmas, strings, triple-quoted
-- and raw strings, characters, comments, doc comments, nested block comments,
-- indentation folds and routine names at a call or a definition.

thor.register_language {
    name       = "Nim",
    extensions = { ".nim", ".nims", ".nimble" },
    grammar    = thor.lexer {
        keywords      = {
            keyword  = {
                "addr", "and", "as", "asm", "bind", "block", "break", "case", "cast", "concept", "const",
                "continue", "converter", "defer", "discard", "distinct", "div", "do", "elif", "else", "end",
                "enum", "except", "export", "finally", "for", "from", "func", "if", "import", "in", "include",
                "interface", "is", "isnot", "iterator", "let", "macro", "method", "mixin", "mod",
                "not", "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref", "return", "shl",
                "shr", "static", "template", "try", "tuple", "type", "using", "var", "when", "while", "xor",
                "yield",
            },
            type     = {
                "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32", "uint64",
                "float", "float32", "float64", "bool", "char", "string", "cstring", "pointer", "seq",
                "array", "set", "openArray", "varargs", "void", "auto", "any", "untyped", "typed", "byte",
                "Natural", "Positive",
            },
            constant = { "true", "false", "nil", "result" },
        },
        numbers       = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_", suffixes = true },
        strings       = {
            { '"""', multiline = true },
            { '"', escape = "\\" },
            { 'r"', close = '"', escape = '""' },
            { "'", escape = "\\", scope = "character" },
        },
        comments      = { line = "#", doc = "##", block = { "#[", "]#" }, nested = true },
        operators     = {
            "..<", "..", "==", "!=", "<=", ">=", "+=", "-=", "*=", "/=", "&=", "=>", "->", "+", "-", "*", "/",
            "&", "@", "$", "=", "<", ">", ":", "^", "~", "!",
        },
        brackets      = { { "(", ")" }, { "[", "]" }, { "{", "}" } },
        indent_blocks = true,
        calls         = true,
        declares      = {
            proc = "function", func = "function", method = "function", iterator = "function",
            template = "function", macro = "function", converter = "function",
        },
        patterns      = {
            { match = [=[\{\.[^}]*\.?\}]=], scope = "attribute" },
            { match = [=[##\[([^\]]|\][^#])*\]##]=], scope = "doc" },
        },
    },
}
