-- JavaScript and JSX: keywords, constants, strings, template strings with
-- `${ }` fields, comments, JSX tags, upper-case class names and function names
-- at a call or a definition.

thor.register_language {
    name       = "JavaScript",
    extensions = { ".js", ".jsx", ".mjs", ".cjs" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_$", rest = "a-zA-Z0-9_$" },
        keywords  = {
            keyword  = {
                "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger",
                "default", "delete", "do", "else", "export", "extends", "finally", "for", "from", "function",
                "get", "if", "import", "in", "instanceof", "let", "new", "of", "return", "set", "static",
                "switch", "throw", "try", "typeof", "var", "void", "while", "with", "yield",
            },
            constant = { "true", "false", "null", "undefined", "NaN", "Infinity", "this", "super", "arguments" },
        },
        numbers   = "rust",
        strings   = {
            { '"', escape = "\\" },
            { "'", escape = "\\" },
            { "`", escape = "\\", multiline = true, interpolate = { { open = "${", close = "}" } } },
        },
        comments  = { line = "//", doc = "///", block = { "/*", "*/" } },
        operators = {
            ">>>=", "...", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=", "=>", "?.", "??",
            "**", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=",
            "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^", "~", "!", "=", "<", ">", "?", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { ["function"] = "function", class = "type" },
        patterns  = {
            { match = [=[(</?)([A-Za-z][\w.\-]*)[\s/>]]=], captures = { "punctuation", "tag" }, lookahead = true },
            { match = [=[(</?)([A-Za-z][\w.\-]*)$]=], captures = { "punctuation", "tag" } },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_$]*\b]=], scope = "type" },
            { match = [=[([A-Za-z_$][\w$]*)\s*[:=]\s*(async\s+)?(function|\([^)]*\)\s*=>)]=], captures = { "function" }, lookahead = true },
        },
    },
}
