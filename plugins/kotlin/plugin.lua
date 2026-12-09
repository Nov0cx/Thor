-- Kotlin: keywords, upper-case type names, annotations, strings and raw strings
-- with `${ }` and `$name` templates, characters, nested comments and function
-- names at a call or a definition.

local TEMPLATE = { { open = "${", close = "}" }, { open = "$" } }

thor.register_language {
    name       = "Kotlin",
    extensions = { ".kt", ".kts" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "abstract", "actual", "annotation", "as", "break", "by", "catch", "class", "companion",
                "const", "constructor", "continue", "crossinline", "data", "do", "dynamic", "else", "enum",
                "expect", "external", "field", "file", "final", "finally", "for", "fun", "get", "if",
                "import", "in", "infix", "init", "inline", "inner", "interface", "internal", "is",
                "lateinit", "noinline", "object", "open", "operator", "out", "override", "package",
                "private", "protected", "public", "reified", "return", "sealed", "set", "super", "suspend",
                "tailrec", "throw", "try", "typealias", "typeof", "val", "value", "var", "vararg", "when",
                "where", "while",
            },
            constant = { "true", "false", "null", "this", "it" },
        },
        numbers   = { hex = true, bin = true, float = true, exponent = true, separator = "_", suffixes = true },
        strings   = {
            { '"""', multiline = true, interpolate = TEMPLATE },
            { '"', escape = "\\", interpolate = TEMPLATE },
            { "'", escape = "\\", scope = "character" },
        },
        comments  = { line = "//", block = { "/*", "*/" }, nested = true },
        operators = {
            "?.", "?:", "!!", "->", "::", "..<", "..", "++", "--", "===", "!==", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "+", "-", "*", "/", "%", "!", "=", "<", ">", "?", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { fun = "function", class = "type", interface = "type", object = "type", typealias = "type", package = "namespace" },
        patterns  = {
            { match = [=[@[A-Za-z_][\w.:]*]=], scope = "attribute" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
