-- Kotlin: keywords, upper-case type names, annotations, strings and raw strings
-- with `${ }` and `$name` templates, characters, nested comments and function
-- names at a call or a definition. `value`, `data`, `expect`, `actual`, `get`
-- and `set` are keywords only where they start a declaration.

local TEMPLATE = { { open = "${", close = "}" }, { open = "$" } }

-- Modifiers before a declaration.
local MODS = [=[(?:(?:private|protected|internal|public|override|open|final|abstract|inline|suspend|inner|enum|sealed|data|value|annotation|expect|actual)\s+)*]=]

thor.register_language {
    name       = "Kotlin",
    extensions = { ".kt", ".kts" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "abstract", "annotation", "as", "break", "by", "catch", "class", "companion", "const",
                "constructor", "continue", "crossinline", "do", "else", "enum", "external", "final",
                "finally", "for", "fun", "if", "import", "in", "infix", "init", "inline", "inner",
                "interface", "internal", "is", "lateinit", "noinline", "object", "open", "operator", "out",
                "override", "package", "private", "protected", "public", "reified", "return", "sealed",
                "super", "suspend", "tailrec", "throw", "try", "typealias", "typeof", "val", "var",
                "vararg", "when", "where", "while",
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
        line_start = {
            -- An accessor, not a call of `get` or `set`.
            { match = MODS .. [=[(get|set)\s*\(\s*\w*\s*\)\s*(?::[^=\n{]*)?[={]]=], captures = { "keyword" }, relex = true },
            { match = MODS .. [=[(get|set)\s*$]=], captures = { "keyword" }, relex = true },
        },
        patterns  = {
            { match = [=[(value|data|expect|actual)\s+(?:]=] .. MODS .. [=[)(?:class|interface|object|fun|val|var|typealias)\b]=], captures = { "keyword" }, relex = true, lookahead = true },
            { match = [=[package\s+([A-Za-z_][\w.]*)]=], captures = { "namespace" }, relex = true },
            { match = [=[`[^`\n]+`]=], captures = { "" } },
            { match = [=[(`[^`\n]+`)\s*\(]=], captures = { "function" }, lookahead = true },
            { match = [=[@[A-Za-z_][\w.:]*]=], scope = "attribute" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
