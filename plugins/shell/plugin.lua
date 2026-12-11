-- Shell scripts: keywords and builtins, comments, quoted strings with `$( )`,
-- `${ }` and `$name` inside double quotes, variables, here-documents and
-- `name()` function definitions.

local KEYWORDS = {
    "if", "then", "elif", "else", "fi", "for", "while", "until", "do", "done",
    "case", "in", "function", "select", "return", "break", "continue",
    "exit", "local", "export", "readonly", "declare", "typeset", "source",
    "eval", "exec", "trap", "set", "unset", "shift", "alias", "unalias", "let",
    "echo", "printf", "read", "cd", "pwd", "test", "true", "false", "getopts",
    "wait", "umask", "ulimit", "times", "type", "command", "builtin",
}

-- `$name` and `${...}` inside a double-quoted string or an unquoted here-document;
-- the operator text of `${x#y}` and `${x:-y}` is a string.
local EXPAND = {
    { open = "${", close = "}", format = "#%/:^," },
    { open = "$" },
}

-- `$(` is `$` before a bracket, so a bracket inside the command nests.
local PATTERNS = {
    { match = [=[\\[^\n]]=], scope = "escape" },
    { match = [=[(\$)\(]=], captures = { "punctuation" }, relex = true, lookahead = true },
    { match = [=[\b(case)\s[^\n]*\s(in)\b]=], captures = { "keyword", "keyword" }, relex = true, push = "arms", open = true },
    { match = [=[([A-Za-z_][A-Za-z0-9_]*)\s*\(\)]=], captures = { "function" } },
    { match = [=[\$\{(?:[^{}]|\$\{[^{}]*\})*\}]=], scope = "variable" },
    { match = [=[\$[A-Za-z_][A-Za-z0-9_]*]=], scope = "variable" },
    { match = [=[\$[0-9@*#?$!\-]]=], scope = "variable" },
    { match = [=[\besac\b]=], scope = "keyword" },
}

-- `esac` is no keyword: a pattern that matches a keyword lexes it as one and does not pop.
local ARM_PATTERNS = { { match = [=[\besac\b]=], scope = "keyword", pop = true, close = true } }
for _, p in ipairs(PATTERNS) do
    ARM_PATTERNS[#ARM_PATTERNS + 1] = p
end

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
            brackets  = { { "{", "}" }, { "(", ")" }, { "[[", "]]" }, { "if", "fi", statement = "close" }, { "do", "done", statement = "close" } },
            declares  = { ["function"] = "function" },
            patterns  = PATTERNS,
        },
        states = {
            -- The arms of a `case`: a pattern before `)` is not a bracket.
            arms = {
                inherit    = true,
                line_start = {
                    { match = [=[(\(?)(?:[^\s()#;\\"']|\\[^\n]|"[^"\n]*"|'[^'\n]*')(?:[^()\n;\\"']|\\[^\n]|"[^"\n]*"|'[^'\n]*')*(\))]=], captures = { "operator", "operator" }, relex = true },
                },
                patterns   = ARM_PATTERNS,
            },
        },
    },
}
