-- Ruby: keywords, constants, symbols, instance and global variables, strings
-- with `#{ }` interpolation, here-documents, `=begin` blocks, comments,
-- indentation folds and method names at a call or a definition.

local INTERP = { { open = "#{", close = "}" } }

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
            strings       = {
                { '"', escape = "\\", multiline = true, interpolate = INTERP },
                { "'", escape = "\\", multiline = true },
                { "`", escape = "\\", multiline = true, interpolate = INTERP },
            },
            heredoc       = {
                { start = "<<~", indent = true, quotes = [['"]], interpolate = INTERP },
                { start = "<<-", indent = true, quotes = [['"]], interpolate = INTERP },
            },
            comments      = { line = "#" },
            operators     = {
                "**=", "<=>", "===", "...", "&&=", "||=", "<<=", ">>=", "**", "..", "::", "=>", "->", "=~",
                "!~", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=",
                "|=", "^=", "&.", "+", "-", "*", "/", "%", "&", "|", "^", "~", "!", "=", "<", ">", "?",
            },
            brackets      = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
            indent_blocks = true,
            calls         = true,
            declares      = { def = "function", class = "type", module = "namespace" },
            line_start    = {
                { match = [=[=begin.*]=], scope = "comment", push = "block_comment" },
            },
            patterns      = {
                { match = "::", scope = "operator" },
                { match = [=[:[A-Za-z_]\w*[?!=]?]=], scope = "constant" },
                { match = [=[:"[^"]*"]=], scope = "constant" },
                { match = [=[([A-Za-z_]\w*:)\s]=], captures = { "constant" }, lookahead = true },
                { match = [=[@@?[A-Za-z_]\w*]=], scope = "variable" },
                { match = [=[\$[A-Za-z_]\w*]=], scope = "variable" },
                { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
            },
        },
        states = {
            block_comment = {
                line_start = { { match = [=[=end.*]=], scope = "comment", pop = true } },
                patterns   = { { match = ".+", scope = "comment" } },
            },
        },
    },
}
