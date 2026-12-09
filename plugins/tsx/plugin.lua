-- TSX: TypeScript with JSX tags. Keywords, built-in types, constants,
-- decorators, strings, template strings with `${ }` fields, comments, JSX tags,
-- upper-case type names and function names at a call or a definition.

thor.register_language {
    name       = "TSX",
    extensions = { ".tsx" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_$", rest = "a-zA-Z0-9_$" },
        keywords  = {
            keyword  = {
                "abstract", "accessor", "as", "asserts", "async", "await", "break", "case", "catch", "class",
                "const", "continue", "debugger", "declare", "default", "delete", "do", "else", "enum",
                "export", "extends", "finally", "for", "from", "function", "get", "if", "implements",
                "import", "in", "infer", "instanceof", "interface", "is", "keyof", "let", "module",
                "namespace", "new", "of", "override", "private", "protected", "public", "readonly",
                "return", "satisfies", "set", "static", "switch", "throw", "try", "type", "typeof",
                "unique", "var", "void", "while", "with", "yield",
            },
            type     = {
                "any", "bigint", "boolean", "never", "number", "object", "string", "symbol", "unknown",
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
        declares  = {
            ["function"] = "function", class = "type", interface = "type", type = "type", enum = "type",
            namespace = "namespace",
        },
        patterns  = {
            { match = [=[(</?)([A-Za-z][\w.\-]*)[\s/>]]=], captures = { "punctuation", "tag" }, lookahead = true },
            { match = [=[(</?)([A-Za-z][\w.\-]*)$]=], captures = { "punctuation", "tag" } },
            { match = [=[@[A-Za-z_$][\w$.]*]=], scope = "attribute" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_$]*\b]=], scope = "type" },
            { match = [=[([A-Za-z_$][\w$]*)\s*[:=]\s*(async\s+)?(function|\([^)]*\)\s*=>)]=], captures = { "function" }, lookahead = true },
        },
    },
}
