-- Python: keywords, built-in types and constants, decorators, strings with
-- prefixes, triple-quoted strings, f-string fields, comments, indentation folds
-- and function and class names at a call or a definition.

local FIELD = { { open = "{", close = "}" } }

thor.register_language {
    name       = "Python",
    extensions = { ".py", ".pyw", ".pyi" },
    grammar    = thor.lexer {
        keywords      = {
            keyword  = {
                "and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def", "del",
                "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is",
                "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return", "try", "type",
                "while", "with", "yield",
            },
            type     = {
                "bool", "bytearray", "bytes", "complex", "dict", "float", "frozenset", "int", "list",
                "object", "set", "str", "tuple",
            },
            constant = { "True", "False", "None", "self", "cls", "NotImplemented", "Ellipsis", "__name__" },
        },
        numbers       = "python",
        strings       = {
            { '"""', escape = "\\", multiline = true },
            { "'''", escape = "\\", multiline = true },
            { '"', escape = "\\" },
            { "'", escape = "\\" },
            { 'f"""', close = '"""', escape = "\\", multiline = true, interpolate = FIELD },
            { "f'''", close = "'''", escape = "\\", multiline = true, interpolate = FIELD },
            { 'f"', close = '"', escape = "\\", interpolate = FIELD },
            { "f'", close = "'", escape = "\\", interpolate = FIELD },
            { 'F"', close = '"', escape = "\\", interpolate = FIELD },
            { "F'", close = "'", escape = "\\", interpolate = FIELD },
            { 'r"""', close = '"""', multiline = true },
            { "r'''", close = "'''", multiline = true },
            { 'r"', close = '"' },
            { "r'", close = "'" },
            { 'R"', close = '"' },
            { "R'", close = "'" },
        },
        comments      = { line = "#" },
        operators     = {
            "**=", "//=", ">>=", "<<=", "->", ":=", "**", "//", "<<", ">>", "<=", ">=", "==", "!=", "+=",
            "-=", "*=", "/=", "%=", "&=", "|=", "^=", "@=", "+", "-", "*", "/", "%", "&", "|", "^", "~",
            "=", "<", ">",
        },
        brackets      = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        indent_blocks = true,
        calls         = true,
        declares      = { def = "function", class = "type" },
        line_start    = {
            { match = [=[@[A-Za-z_][\w.]*]=], scope = "attribute" },
        },
    },
}
