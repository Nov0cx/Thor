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
    { open = "${", close = "}", format = "#%/:^,=+-" },
    { open = "$" },
}

-- A case pattern up to its `)`: words of plain text, quoted text, expansions and groups,
-- separated by `|`. A lone group is none, so `((i++))` is arithmetic.
local PLAIN = [=[[^\s()#;\\"'|$<>&]|\\[^\n]|"(?:[^"\\\n]|\\[^\n])*"|'[^'\n]*'|\$'(?:[^'\\\n]|\\[^\n])*'|<\d*-\d*>|\$\{[^}\n]*\}|\$\(\([^()\n]*\)\)|\$~?[\w'?@*#]]=]
local GROUP = [=[\((?:[^()\\\n"']|\\[^\n]|"[^"\n]*"|'[^'\n]*')*\)]=]
local WORD  = "(?:(?:" .. PLAIN .. ")(?:" .. PLAIN .. "|#|" .. GROUP .. ")*|" .. GROUP .. "(?:" .. PLAIN .. "|" .. GROUP .. ")+)"
local ARM   = [=[(\()?\s*]=] .. WORD .. [=[(?:\s*\|\s*]=] .. WORD .. [=[)*\s*(\))]=]
local WHAT  = [=[(?:"[^"\n]*"|'[^'\n]*'|[^\s"';])+]=]

-- The condition of an `if` on one line, quoted text whole.
local COND = [=[(?:[^\n;"'\\]|\\[^\n]|"(?:[^"\\\n]|\\[^\n])*"|'[^'\n]*')*]=]

-- `${...}` with up to three more levels inside; an escaped or quoted brace closes none.
local QUOTED = [=[\\[^\n]|"(?:[^"\\\n]|\\[^\n])*"|'[^'\n]*']=]
local BRACED = [=[(?:[^{}\\"']|]=] .. QUOTED .. ")*"
for _ = 1, 3 do
    BRACED = [=[(?:[^{}\\"']|]=] .. QUOTED .. [=[|\$\{]=] .. BRACED .. [=[\})*]=]
end

-- `$(` is `$` before a bracket, so a bracket inside the command nests.
local PATTERNS = {
    -- A word with a hyphen holds no keyword: `--no-run-if-empty`.
    { match = [=[(-*[A-Za-z_]\w*(?:-+[A-Za-z_]\w*)+)]=], captures = { "" }, force = true },
    -- The brackets of a glob class and of nested indexes are no `[[ ]]` test.
    { match = [=[(\[[!^]?(?:[^\[\]\s"'$\\]|\\[^\n]|\[[:.=]\w+[:.=]\])+\])]=], captures = { "" } },
    { match = [=[(\[)[^\[\]\s"']*(\[)[^\[\]\s"']*(\]\])]=], captures = { "", "", "" }, relex = true, force = true },
    -- The base of an arithmetic result: `$(( [##16] #c ))`.
    { match = [=[(\[##?\d+\](?:\s*#\w+)?)]=], captures = { "" } },
    -- zsh: glob flags `(#b)`, the character code `(( #name ))` and an `if` with a brace body, which has no `fi`.
    { match = [=[(\(#(?:[bBeilImMsuU]+|a\d+|a?\$\w+|c\d*,?\d*|q[^()\s]*)\))]=], captures = { "" } },
    { match = [=[(#\\?\w+)\s*\)\)]=], captures = { "" }, force = true, lookahead = true },
    { match = [=[\(\(\s*(#+\\?\w+)]=], captures = { "" }, relex = true, force = true, lookahead = true },
    { match = [=[\b(if)\s]=] .. COND .. [=[(?:\)\)|\]\])\s*\{\s]=], captures = { "keyword" }, relex = true, force = true, lookahead = true },
    { match = [=[\b(if)\s]=] .. COND .. [=[(?:\)\)|\]\])\s*\{$]=], captures = { "keyword" }, relex = true, force = true, lookahead = true },
    { match = [=[\b(if)\s+(?:!\s+)?\{\s[^\n]*\s\}\s+\{\s*$]=], captures = { "keyword" }, relex = true, force = true, lookahead = true },
    { match = [=[\\[^\n]]=], scope = "escape" },
    { match = [=[(\$)\(]=], captures = { "punctuation" }, relex = true, lookahead = true },
    { match = [=[\b(case)\s[^\n]*\s(in)\s*$]=], captures = { "keyword", "keyword" }, relex = true, push = "arms", open = true },
    { match = [=[\b(case)\s+]=] .. WHAT .. [=[\s+(in)\b]=], captures = { "keyword", "keyword" }, relex = true, push = "arms", open = true },
    { match = [=[\b(case)\s+]=] .. WHAT .. [=[\s+(in)\s+]=] .. ARM, captures = { "keyword", "keyword", "operator", "operator" }, relex = true, push = "arms", open = true },
    -- A word before `=` is an argument or a variable: `dd if=x`.
    { match = [=[\b(if|do|for|in|set|type|time|test)=]=], captures = { "" }, relex = true, force = true, lookahead = true },
    { match = [=[([A-Za-z_][A-Za-z0-9_.:-]*)\s*\(\)]=], captures = { "function" } },
    { match = [=[\$\{]=] .. BRACED .. [=[\}]=], scope = "variable" },
    { match = [=[\$[A-Za-z_][A-Za-z0-9_]*]=], scope = "variable" },
    { match = [=[\$[0-9@*#?$!\-]]=], scope = "variable" },
    { match = [=[\besac\b]=], scope = "keyword" },
}

-- `esac` is no keyword: a pattern that matches a keyword lexes it as one and does not pop.
local ARM_PATTERNS = {
    { match = [=[(;;&?|;&|;\|)\s*]=] .. ARM, captures = { "operator", "operator", "operator" }, relex = true },
    { match = [=[\besac\b]=], scope = "keyword", pop = true, close = true },
}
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
                { "$'", close = "'", escape = "\\", multiline = true },
                {
                    '"', escape = "\\", multiline = true,
                    interpolate = { { open = "$(", close = ")" }, EXPAND[1], EXPAND[2] },
                },
            },
            heredoc   = {
                { start = "<<", strip = "-", quotes = [['"\]], interpolate = EXPAND },
            },
            comments  = { line = "#", word = true },
            operators = { "<<<", "&&", "||", ";;", ">>", "|", "&", ";", "<", ">", "=" },
            brackets  = { { "{", "}" }, { "(", ")" }, { "[[", "]]" }, { "if", "fi", statement = "close" }, { "do", "done", statement = "close" } },
            declares  = { ["function"] = "function" },
            line_start = {
                { match = [=[(case)\s+]=] .. WHAT .. [=[\s*$]=], captures = { "keyword" }, relex = true, push = "case_head", open = true },
            },
            patterns  = PATTERNS,
        },
        states = {
            -- A `case` with its `in` on a later line.
            case_head = {
                inherit  = true,
                patterns = { { match = [=[\bin\b]=], scope = "keyword", force = true, set = "arms" } },
            },
            -- The arms of a `case`: a pattern before `)` is not a bracket.
            arms = {
                inherit    = true,
                line_start = {
                    -- An escaped character or a brace alone is no bracket: `\{)`.
                    { match = [=[((?:\\[^\n])+\*?|[{}])\s*(\))]=], captures = { "", "operator" } },
                    { match = ARM, captures = { "operator", "operator" }, relex = true },
                    { match = [=[(case)\s+]=] .. WHAT .. [=[\s*$]=], captures = { "keyword" }, relex = true, push = "case_head", open = true },
                },
                patterns   = ARM_PATTERNS,
            },
        },
    },
}
