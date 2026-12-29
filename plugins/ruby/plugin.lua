-- Ruby: keywords, constants, symbols, instance and global variables, strings
-- with `#{ }` interpolation, here-documents, `=begin` blocks, comments,
-- block folds and method names at a call or a definition. A regular
-- expression literal and a `%` literal are strings.

local INTERP = { { open = "#{", close = "}" } }

-- The `%` literals: `%r{…}`, `%w[…]`, `%q(…)`, `%{…}` and the rest.
local STRINGS = {
    { '"', escape = "\\", multiline = true, interpolate = INTERP },
    { "'", escape = "\\", multiline = true },
    { "`", escape = "\\", multiline = true, interpolate = INTERP },
}
for _, kind in ipairs({ "r", "q", "Q", "w", "W", "i", "I", "" }) do
    local interp = (kind == "q" or kind == "w" or kind == "i") and nil or INTERP
    for _, pair in ipairs({ { "{", "}" }, { "(", ")" }, { "[", "]" }, { "<", ">" } }) do
        STRINGS[#STRINGS + 1] = { "%" .. kind .. pair[1], close = pair[2], escape = "\\", multiline = true, nested = true, interpolate = interp }
    end
end
STRINGS[#STRINGS + 1] = { "%r!", close = "!", escape = "\\", multiline = true, interpolate = INTERP }
STRINGS[#STRINGS + 1] = { "%r|", close = "|", escape = "\\", multiline = true, interpolate = INTERP }

-- A regular expression literal: a class may hold `/`, the body does not start with a space or `=`.
local CLASS  = [=[\[(?:[^\]\\\n]|\\.)*\]]=]
local REGEX  = [=[/(?:[^/\s=\\\[]|\\.|]=] .. CLASS .. [=[)(?:[^/\\\[\n]|\\.|]=] .. CLASS .. [=[)*/[imxounse]*]=]
-- The tokens a regular expression literal can follow.
local BEFORE = [=[(?:[=(,\[!&|?{};~]|=~)+\s*]=]

thor.register_language {
    name       = "Ruby",
    extensions = { ".rb", ".rake", ".gemspec", ".ru" },
    grammar    = thor.lexer {
        main   = {
            ident         = { first = "a-zA-Z_", rest = "a-zA-Z0-9_?!" },
            keywords      = {
                keyword  = {
                    "BEGIN", "END", "alias", "and", "begin", "break", "case", "class", "def", "defined?",
                    "do", "else", "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or",
                    "redo", "rescue", "retry", "return", "then", "undef", "unless", "until", "when", "while",
                    "yield", "require", "require_relative", "include", "extend", "prepend", "attr_reader",
                    "attr_writer", "attr_accessor", "private", "protected", "public", "raise", "lambda",
                    "proc", "loop",
                },
                constant = { "true", "false", "nil", "self", "super", "__FILE__", "__LINE__", "__method__" },
            },
            numbers       = "rust",
            strings       = STRINGS,
            heredoc       = {
                { start = "<<", strip = "-~", tight = true, quotes = [['"]], interpolate = INTERP },
            },
            comments      = { line = "#" },
            operators     = {
                "**=", "<=>", "===", "...", "&&=", "||=", "<<=", ">>=", "**", "..", "::", "=>", "->", "=~",
                "!~", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=",
                "|=", "^=", "&.", "+", "-", "*", "/", "%", "&", "|", "^", "~", "!", "=", "<", ">", "?",
            },
            -- `if`, `unless`, `while`, `until` and `for` open a block only where a statement starts, not as `x if y`.
            brackets      = {
                { "{", "}" }, { "(", ")" }, { "[", "]" },
                { "def", "end" }, { "class", "end" }, { "module", "end" }, { "do", "end" }, { "begin", "end" },
                { "case", "end" }, { "if", "end", statement = "open" }, { "unless", "end", statement = "open" },
                { "while", "end", statement = "open" }, { "until", "end", statement = "open" },
                { "for", "end", statement = "open" },
            },
            calls         = true,
            declares      = { def = "function", class = "type", module = "namespace" },
            line_start    = {
                { match = [=[=begin.*]=], scope = "comment", push = "block_comment" },
                { match = [=[(__END__)$]=], captures = { "constant" }, push = "data" },
                { match = [=[(while|until|for)(?:\s|\()]=], captures = { "keyword" }, relex = true, open = true, push = "loop_head" },
                { match = "(" .. REGEX .. ")", captures = { "string" } },
            },
            patterns      = {
                -- A character literal `?/` or `?\n`, not a `?` before a regular expression.
                { match = [=[\?(?:\\[^\n]|[^\s\w\\])]=], scope = "character" },
                { match = BEFORE .. "(" .. REGEX .. ")", captures = { "string" }, relex = true },
                { match = BEFORE .. "(/)$", captures = { "string" }, relex = true, push = "regex" },
                { match = [=[([A-Za-z_]\w*[?!]?)\s+(]=] .. REGEX .. ")", captures = { "function", "string" }, relex = true },
                { match = "::", scope = "operator" },
                { match = [=[:[A-Za-z_]\w*[?!=]?]=], scope = "constant" },
                { match = [=[:"[^"]*"]=], scope = "constant" },
                { match = [=[([A-Za-z_]\w*:)\s]=], captures = { "constant" }, lookahead = true },
                { match = [=[@@?[A-Za-z_]\w*]=], scope = "variable" },
                { match = [=[\$(?:[A-Za-z_]\w*|\d+|-\w|[!@&`'+~=/\\,;.<>*$?:"])]=], scope = "variable" },
                { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
                { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
            },
        },
        states = {
            -- The `do` on the line of a loop is no block of its own.
            loop_head = {
                inherit  = true,
                eol      = true,
                patterns = { { match = [=[do\b]=], scope = "keyword", force = true, pop = true } },
            },
            -- The text after `__END__` is no code.
            data = { patterns = { { match = [=[(.+)]=], captures = { "" } } } },
            block_comment = {
                line_start = { { match = [=[=end.*]=], scope = "comment", pop = true } },
                patterns   = { { match = ".+", scope = "comment" } },
            },
            -- A regular expression that goes on past its line, as `/x` ones do.
            regex = {
                patterns = {
                    { match = [=[(?:[^/\\\n]|\\.)+]=], scope = "string" },
                    { match = [=[/[imxounse]*]=], scope = "string", pop = true },
                },
            },
        },
    },
}
