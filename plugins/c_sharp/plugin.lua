-- C#: keywords, types, verbatim, interpolated and raw strings, characters,
-- comments, doc comments, preprocessor lines and function names at a call or a
-- definition.

local INTERP = { { open = "{", close = "}" } }

thor.register_language {
    name       = "C#",
    extensions = { ".cs", ".csx" },
    grammar    = thor.lexer {
        keywords   = {
            keyword  = {
                "abstract", "as", "async", "await", "base", "break", "case", "catch", "checked", "class",
                "const", "continue", "default", "delegate", "do", "else", "enum", "event", "explicit",
                "extern", "finally", "fixed", "for", "foreach", "get", "goto", "if", "implicit", "in", "init",
                "interface", "internal", "is", "lock", "nameof", "namespace", "new", "operator", "out",
                "override", "params", "partial", "private", "protected", "public", "readonly", "record",
                "ref", "required", "return", "sealed", "set", "sizeof", "stackalloc", "static", "struct",
                "switch", "throw", "try", "typeof", "unchecked", "unsafe", "using", "value", "var",
                "virtual", "volatile", "when", "where", "while", "yield", "and", "or", "not", "with",
                "from", "select", "orderby", "group", "join", "let", "into", "on", "equals", "by",
                "ascending", "descending", "global", "file", "scoped",
            },
            type     = {
                "bool", "byte", "sbyte", "char", "decimal", "double", "float", "int", "uint", "long",
                "ulong", "short", "ushort", "object", "string", "void", "dynamic", "nint", "nuint",
            },
            constant = { "true", "false", "null", "this" },
        },
        numbers    = { hex = true, bin = true, float = true, exponent = true, separator = "_", suffixes = true },
        strings    = {
            { '"""', multiline = true },
            { '$"""', close = '"""', multiline = true, interpolate = INTERP },
            { '$@"', close = '"', escape = '""', multiline = true, interpolate = INTERP },
            { '@$"', close = '"', escape = '""', multiline = true, interpolate = INTERP },
            { '@"', close = '"', escape = '""', multiline = true },
            { '$"', close = '"', escape = "\\", interpolate = INTERP },
            { '"', escape = "\\" },
            { "'", escape = "\\", scope = "character" },
        },
        comments   = { line = "//", doc = "///", block = { "/*", "*/" } },
        operators  = {
            "=>", "??=", "??", "?.", "++", "--", "<<=", ">>=", "<<", ">>", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^",
            "~", "!", "=", "<", ">", "?", ":", "::",
        },
        brackets   = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls      = true,
        declares   = {
            class = "type", struct = "type", interface = "type", enum = "type", record = "type",
            namespace = "namespace", delegate = "type",
        },
        line_start = {
            { match = [=[#\s*\w+.*]=], scope = "preproc" },
            { match = [=[\[[A-Za-z_][\w.]*(\([^)]*\))?\]]=], scope = "attribute" },
        },
    },
}
