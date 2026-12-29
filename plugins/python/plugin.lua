-- Python: keywords, built-in types and constants, decorators, strings with
-- prefixes, triple-quoted strings, f-string fields, comments, indentation folds
-- and function and class names at a call or a definition. `match`, `case` and
-- `type` are keywords only where they start their statement; a type name is
-- colored after `->` and in an annotation.

local FIELD = { { open = "{", close = "}", format = ":", double = true } }

-- The common string prefixes with each quote; a grammar holds at most 64
-- openers. A raw string keeps `\` and the character after it, so `r'\''` does
-- not end at the second quote.
local STRINGS = {}
local function add(prefixes, opts)
    for _, p in ipairs(prefixes) do
        for _, q in ipairs({ '"""', "'''", '"', "'" }) do
            STRINGS[#STRINGS + 1] = {
                p .. q,
                close       = q,
                multiline   = #q == 3,
                continues   = #q == 1,
                escape      = opts.escape,
                skip        = opts.skip,
                interpolate = opts.interpolate,
            }
        end
    end
end
add({ "", "b", "B", "u" }, { escape = "\\" })
add({ "r", "R", "rb", "br" }, { skip = "\\" })
add({ "f", "F" }, { escape = "\\", interpolate = FIELD })
add({ "rf", "fr" }, { skip = "\\", interpolate = FIELD })

-- A class name with its module path, not an upper-case constant; a built-in type is a keyword already.
local BASE = [=[(?:[A-Za-z_]\w*\.)*([A-Z][A-Za-z0-9]*[a-z]\w*|[A-Z])]=]
local NAME = BASE .. [=[\b]=]

thor.register_language {
    name       = "Python",
    extensions = { ".py", ".pyw", ".pyi" },
    grammar    = thor.lexer {
        keywords      = {
            keyword  = {
                "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
                "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda",
                "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield",
            },
            type     = {
                "bool", "bytearray", "bytes", "complex", "dict", "float", "frozenset", "int", "list",
                "object", "set", "str", "tuple",
            },
            constant = { "True", "False", "None", "self", "cls", "NotImplemented", "Ellipsis", "__name__" },
        },
        numbers       = "python",
        strings       = STRINGS,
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
            { match = [=[(match|case)\s[^\n]*:\s*$]=], captures = { "keyword" }, relex = true, lookahead = true },
            { match = [=[(match|case)\s[^\n]*:\s*#[^\n]*$]=], captures = { "keyword" }, relex = true, lookahead = true },
            { match = [=[(type)\s+[A-Za-z_]\w*\s*(?:\[[^\]\n]*\])?\s*=]=], captures = { "keyword" }, relex = true, lookahead = true },
            { match = [=[([A-Za-z_][\w.]*)\s*:\s*]=] .. NAME, captures = { "", "type" }, relex = true, not_keyword = 1 },
        },
        patterns      = {
            { match = [=[->\s*]=] .. NAME, captures = { "type" }, relex = true },
            { match = [=[except\*?\s+]=] .. NAME, captures = { "type" }, relex = true },
            { match = [=[class\s+([A-Za-z_]\w*)\s*\(\s*]=] .. BASE .. [=[(?:\s*,\s*]=] .. BASE .. [=[)?(?:\s*,\s*]=] .. BASE .. [=[)?\s*[,)\[]]=], captures = { "type", "type", "type", "type" }, relex = true },
            { match = [=[[(,]\s*\**[A-Za-z_]\w*\s*:\s*]=] .. NAME, captures = { "type" }, relex = true },
        },
    },
}
