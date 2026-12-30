-- TSX: TypeScript with JSX tags. Keywords, built-in types, constants,
-- decorators, strings, template strings with `${ }` fields, comments, JSX tags,
-- upper-case type names and function names at a call or a definition. A
-- regular expression literal is a string where a value starts; a keyword after
-- `.` is a property name; `<` opens a tag only where a value starts.

-- A regular expression literal: a class may hold `/`, the body does not start with `*`.
local CLASS      = [=[\[(?:[^\]\\\n]|\\.)*\]]=]
local REGEX      = [=[/(?:[^/*\\\[\n]|\\.|]=] .. CLASS .. [=[)(?:[^/\\\[\n]|\\.|]=] .. CLASS .. [=[)*/[dgimsuyv]*]=]
-- The tokens a regular expression literal or a tag can follow.
local BEFORE     = [=[(?:=>|[=(,:\[!&|?{;])+\s*]=]
-- After a `}` a `/>` closes a tag.
local TAIL       = [=[(?:[^/*\\\[\n>]|\\.|]=] .. CLASS .. [=[)(?:[^/\\\[\n]|\\.|]=] .. CLASS .. [=[)*/[dgimsuyv]*]=]
local BEFORE_TAG = [=[(?:=>|[=(,:\[!&|?{};>])\s*]=]
local TAG        = [=[[A-Za-z][\w.\-]*]=]
-- Keywords that are also common property names.
local KEYS       = "type|get|set|delete|from|of|as|is|in|new|module|namespace|readonly|static|private|public|protected|"
    .. "abstract|async|await|function|class|return|import|export|void|typeof|keyof|unique|declare|enum|"
    .. "interface|let|var|const|with|yield|override|accessor|infer|satisfies|asserts"

-- Contextual keywords that are also common variable names.
local NAMES  = "get|set|from|of|as|async|type|is|module|namespace|declare|readonly|abstract|override|accessor|satisfies|asserts|unique|infer"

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
            { '"', escape = "\\", continues = true },
            { "'", escape = "\\", continues = true },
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
        line_start = {
            { match = "(" .. REGEX .. ")", captures = { "string" } },
            { match = "(" .. KEYS .. [=[)\??\s*:]=], captures = { "" }, lookahead = true },
            { match = [=[(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "punctuation", "tag" }, relex = true, lookahead = true },
            { match = [=[(<)(]=] .. TAG .. [=[)$]=], captures = { "punctuation", "tag" }, relex = true },
        },
        patterns  = {
            { match = BEFORE .. "(" .. REGEX .. ")", captures = { "string" }, relex = true },
            { match = [=[}\s*(/]=] .. TAIL .. ")", captures = { "string" }, relex = true },
            { match = [=[(return|typeof|case|delete|void)\s*(]=] .. REGEX .. ")", captures = { "keyword", "string" }, relex = true },
            { match = [=[(in|of|yield|await)\s+(]=] .. REGEX .. ")", captures = { "keyword", "string" }, relex = true },
            -- A keyword in the place of a name: a key inside a line, a member access, an assignment, a call.
            { match = "[{,(]\\s*(" .. KEYS .. [=[)\??\s*:]=], captures = { "" }, relex = true, force = true, lookahead = true },
            { match = "\\b(" .. NAMES .. [=[)(?:\s*[;,)\]}]|\??\.|\s*=[^>])]=], captures = { "" }, relex = true, force = true, lookahead = true },
            { match = [=[\b(get|set|from|of)\(]=], captures = { "function" }, relex = true, force = true, lookahead = true },
            { match = [=[\??\.\s*([A-Za-z_$][\w$]*)\s*\(]=], captures = { "function" }, lookahead = true },
            { match = [=[\??\.\s*([a-z_$][\w$]*)]=], captures = { "" } },
            { match = [=[(</)(]=] .. TAG .. ")", captures = { "punctuation", "tag" }, relex = true },
            { match = BEFORE_TAG .. [=[(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "punctuation", "tag" }, relex = true, lookahead = true },
            { match = BEFORE_TAG .. [=[(<)(]=] .. TAG .. [=[)$]=], captures = { "punctuation", "tag" }, relex = true },
            { match = [=[(return)\s*(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "keyword", "punctuation", "tag" }, relex = true, lookahead = true },
            { match = [=[(return)\s*(<)(]=] .. TAG .. [=[)$]=], captures = { "keyword", "punctuation", "tag" }, relex = true },
            { match = [=[@[A-Za-z_$][\w$.]*]=], scope = "attribute" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_$]*\b]=], scope = "type" },
            { match = [=[([A-Za-z_$][\w$]*)\s*[:=]\s*(async\s+)?(function|\([^)]*\)\s*=>)]=], captures = { "function" }, lookahead = true },
        },
    },
}
