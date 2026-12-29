-- C#: keywords, types, verbatim, interpolated and raw strings, characters,
-- comments, doc comments, preprocessor lines and function names at a call or a
-- definition. A type name is colored where a declaration, a parameter, a cast,
-- a generic argument list, `new`, `is`, `as` or `typeof` uses it.

local INTERP = { { open = "{", close = "}", format = ":", double = true } }
-- `$$"""` takes a field in doubled braces, a single brace is text.
local INTERP2 = { { open = "{{", close = "}}" } }

local ID    = [=[[A-Za-z_]\w*]=]
local QID   = "(?:" .. ID .. [=[\s*\.\s*)*(]=] .. ID .. [=[)\??]=]
-- A generic name and up to three plain type arguments.
local GEN   = "(" .. ID .. [=[)\s*<\s*]=] .. QID .. [=[(?:\s*,\s*]=] .. QID .. [=[)?(?:\s*,\s*]=] .. QID .. [=[)?\s*>]=]
-- Type arguments with one level of nesting.
local TARGS = [=[<(?:[\w.\s,?\[\]]|<[\w.\s,?\[\]]*>)*>]=]
local ARRAY = [=[(?:\[[,\s]*\])*]=]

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
                "switch", "throw", "try", "typeof", "unchecked", "unsafe", "using", "var",
                "virtual", "volatile", "when", "where", "while", "yield", "and", "or", "not", "with",
                "from", "select", "orderby", "join", "let", "into", "ascending", "descending", "global",
                "scoped",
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
            { '$$"""', close = '"""', multiline = true, interpolate = INTERP2 },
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
            { match = [=[#\s*if[\s(!].*]=], scope = "preproc", branch = "if" },
            { match = [=[#\s*(?:else|elif)(?:\W.*)?]=], scope = "preproc", branch = "else" },
            { match = [=[#\s*endif(?:\W.*)?]=], scope = "preproc", branch = "end" },
            { match = [=[#\s*\w+.*]=], scope = "preproc" },
            { match = [=[\[(?:\w+:\s*)?([A-Za-z_][\w.]*)\s*[(\],]]=], captures = { "attribute" }, relex = true },
        },
        patterns   = {
            { match = [=[(new|is|as)\s+(?:[A-Za-z_]\w*\s*\.\s*)*([A-Za-z_]\w*)(?:\s*[;=,)({])?]=], captures = { "keyword", "type" }, relex = true },
            { match = [=[(new)\s+(?:[A-Za-z_]\w*\s*\.\s*)*]=] .. GEN, captures = { "keyword", "type", "type", "type", "type" }, relex = true },
            { match = [=[namespace\s+([A-Za-z_][\w.]*)]=], captures = { "namespace" }, relex = true },
            { match = [=[(typeof|sizeof|default)\s*\(\s*(?:[A-Za-z_]\w*\s*\.\s*)*([A-Za-z_]\w*)]=], captures = { "keyword", "type" }, relex = true },
            { match = "(" .. ID .. ")" .. ARRAY .. [=[\s+]=] .. ID .. [=[\s*[;=,)({]]=], captures = { "type" }, relex = true },
            { match = "(" .. ID .. ")" .. ARRAY .. [=[\?\s*]=] .. ID .. [=[\s*[;=,){]]=], captures = { "type" }, relex = true },
            { match = GEN, captures = { "type", "type", "type", "type" }, relex = true },
            { match = "(" .. ID .. [=[)\s*]=] .. TARGS, captures = { "type" }, relex = true },
            { match = "(" .. ID .. [=[)\s*]=] .. TARGS .. [=[\s*\(]=], captures = { "function" }, relex = true },
            { match = GEN .. [=[\s*\(]=], captures = { "function", "type", "type", "type" }, relex = true },
            { match = [=[\(\s*([A-Z]\w*)\s*\)\s*[\w(]]=], captures = { "type" }, relex = true },
            { match = [=[(on)\s+[\w.]+\s+(equals)\s]=], captures = { "keyword", "keyword" }, relex = true },
            { match = [=[(group)\s+[\w.]+\s+(by)\s]=], captures = { "keyword", "keyword" }, relex = true },
        },
    },
}
