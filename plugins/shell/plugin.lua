-- Shell scripts: keywords and builtins, comments, quoted strings with `$( )`,
-- `${ }` and `$name` inside double quotes, variables, here-documents and
-- `name()` function definitions.

local KEYWORDS = {
    "if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done",
    "case", "esac", "in", "function", "select", "return", "break", "continue",
    "exit", "local", "export", "readonly", "declare", "typeset", "source",
    "eval", "exec", "trap", "set", "unset", "shift", "alias", "unalias", "let",
    "echo", "printf", "read", "cd", "pwd", "test", "true", "false", "getopts",
    "wait", "umask", "ulimit", "times", "type", "command", "builtin",
}

-- `$name` and `${...}` inside a double-quoted string or an unquoted here-document.
local EXPAND = {
    { open = "${", close = "}" },
    { open = "$" },
}

thor.register_language {
    name       = "Shell",
    extensions = { ".sh", ".bash", ".zsh", ".ksh", ".bashrc", ".zshrc", ".profile", ".envrc" },
    grammar    = thor.lexer {
        main   = {
            keywords  = { keyword = KEYWORDS },
            numbers   = {},
            strings   = {
                { "'", multiline = true },
                {
                    '"', escape = "\\", multiline = true,
                    interpolate = { { open = "$(", close = ")" }, EXPAND[1], EXPAND[2] },
                },
            },
            heredoc   = {
                { start = "<<", strip = "-", quotes = [['"]], interpolate = EXPAND },
            },
            comments  = { line = "#" },
            operators = { "&&", "||", ";;", ">>", "|", "&", ";", "<", ">", "=" },
            brackets  = { { "{", "}" }, { "(", ")" }, { "[[", "]]" } },
            declares  = { ["function"] = "function" },
            patterns  = {
                { match = [=[\$\(]=], scope = "punctuation", push = "subshell" },
                { match = [=[([A-Za-z_][A-Za-z0-9_]*)\s*\(\)]=], captures = { "function" } },
                { match = [=[\$\{[^}]*\}]=], scope = "variable" },
                { match = [=[\$[A-Za-z_][A-Za-z0-9_]*]=], scope = "variable" },
                { match = [=[\$[0-9@*#?$!\-]]=], scope = "variable" },
            },
        },
        states = {
            subshell = {
                inherit  = true,
                patterns = { { match = [=[\)]=], scope = "punctuation", pop = true } },
            },
        },
    },
}
