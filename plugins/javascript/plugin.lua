-- JavaScript and JSX: keywords, constants, strings, template strings with
-- `${ }` fields, comments, JSX tags, upper-case class names and function names
-- at a call or a definition. A regular expression literal is a string where a
-- value starts; a keyword after `.` is a property name; `<` opens a tag only
-- where a value starts.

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
local KEYS       = "get|set|delete|from|of|as|in|new|async|await|function|class|return|import|export|void|"
    .. "typeof|let|var|const|with|yield|static"

-- Contextual keywords that are also common variable names.
local NAMES  = "get|set|from|of|as|async"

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
        declares  = { ["function"] = "function", class = "type" },
        line_start = {
            { match = "(" .. REGEX .. ")", captures = { "string" } },
            { match = "(" .. KEYS .. [=[)\s*:]=], captures = { "" }, lookahead = true },
            { match = [=[(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "punctuation", "tag" }, relex = true, lookahead = true },
            { match = [=[(<)(]=] .. TAG .. [=[)$]=], captures = { "punctuation", "tag" }, relex = true },
        },
        patterns  = {
            { match = BEFORE .. "(" .. REGEX .. ")", captures = { "string" }, relex = true },
            { match = [=[}\s*(/]=] .. TAIL .. ")", captures = { "string" }, relex = true },
            { match = [=[(return|typeof|case|delete|void)\s*(]=] .. REGEX .. ")", captures = { "keyword", "string" }, relex = true },
            { match = [=[(in|of|yield|await)\s+(]=] .. REGEX .. ")", captures = { "keyword", "string" }, relex = true },
            -- A keyword in the place of a name: a key inside a line, a member access, an assignment, a call.
            { match = "[{,(]\\s*(" .. KEYS .. [=[)\s*:]=], captures = { "" }, relex = true, force = true, lookahead = true },
            { match = "\\b(" .. NAMES .. [=[)(?:\s*[;,)\]}]|\??\.|\s*=[^>])]=], captures = { "" }, relex = true, force = true, lookahead = true },
            { match = [=[\b(get|set|from|of)\(]=], captures = { "function" }, relex = true, force = true, lookahead = true },
            { match = [=[\??\.\s*([A-Za-z_$][\w$]*)\s*\(]=], captures = { "function" }, lookahead = true },
            { match = [=[\??\.\s*([a-z_$][\w$]*)]=], captures = { "" } },
            { match = [=[(</)(]=] .. TAG .. ")", captures = { "punctuation", "tag" }, relex = true },
            { match = BEFORE_TAG .. [=[(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "punctuation", "tag" }, relex = true, lookahead = true },
            { match = BEFORE_TAG .. [=[(<)(]=] .. TAG .. [=[)$]=], captures = { "punctuation", "tag" }, relex = true },
            { match = [=[(return)\s*(<)(]=] .. TAG .. [=[)[\s/>]]=], captures = { "keyword", "punctuation", "tag" }, relex = true, lookahead = true },
            { match = [=[(return)\s*(<)(]=] .. TAG .. [=[)$]=], captures = { "keyword", "punctuation", "tag" }, relex = true },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_$]*\b]=], scope = "type" },
            { match = [=[([A-Za-z_$][\w$]*)\s*[:=]\s*(async\s+)?(function|\([^)]*\)\s*=>)]=], captures = { "function" }, lookahead = true },
        },
    },
}
