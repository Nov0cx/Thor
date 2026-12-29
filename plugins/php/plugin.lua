-- PHP: the text outside `<?php … ?>` stays plain. Inside: keywords, types,
-- constants, variables, attributes, strings with `$name` and `{$ }`
-- interpolation, heredocs and nowdocs, comments and function names at a call or
-- a definition. A class name is a type after `new`, before `::`, in a
-- parameter, a union or a return type, and in `catch`.

local INTERP = { { open = "{", close = "}", before = "$" }, { open = "$", before = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_" } }

-- A class name, qualified or not.
local NAME = [=[\\?[A-Za-z_][\w\\]*]=]

thor.register_language {
    name       = "PHP",
    extensions = { ".php", ".phtml", ".php3", ".php4", ".php5" },
    grammar    = thor.lexer {
        main   = {
            patterns = {
                { match = [=[<\?(php|=)?]=], scope = "preproc", push = "php" },
            },
        },
        states = {
            php = {
                case_insensitive = true,
                keywords         = {
                    keyword  = {
                        "abstract", "and", "as", "break", "callable", "case", "catch", "class", "clone",
                        "const", "continue", "declare", "default", "do", "echo", "else", "elseif", "empty",
                        "enddeclare", "endfor", "endforeach", "endif", "endswitch", "endwhile", "enum",
                        "extends", "final", "finally", "fn", "for", "foreach", "function", "global", "goto",
                        "if", "implements", "include", "include_once", "instanceof", "insteadof",
                        "interface", "isset", "list", "match", "namespace", "new", "or", "print", "private",
                        "protected", "public", "readonly", "require", "require_once", "return", "static",
                        "switch", "throw", "trait", "try", "unset", "use", "var", "while", "xor", "yield",
                    },
                    type     = {
                        "array", "bool", "float", "int", "string", "void", "mixed", "never", "object",
                        "iterable", "self", "parent",
                    },
                    constant = { "true", "false", "null", "__CLASS__", "__DIR__", "__FILE__", "__FUNCTION__", "__LINE__", "__METHOD__", "__NAMESPACE__" },
                },
                numbers          = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_" },
                strings          = {
                    { '"', escape = "\\", multiline = true, interpolate = INTERP },
                    { "'", skip = "\\", multiline = true },
                },
                heredoc          = {
                    { start = "<<<", quotes = [['"]], indent = true, trailing = true, interpolate = INTERP },
                },
                comments         = { line = { "//", "#" }, block = { "/*", "*/" } },
                operators        = {
                    "<=>", "**=", "...", "??=", "===", "!==", "?->", "->", "=>", "::", "??", "++", "--", "**",
                    "<<", ">>", "<=", ">=", "==", "!=", "<>", "&&", "||", "+=", "-=", "*=", "/=", ".=", "%=",
                    "+", "-", "*", "/", "%", ".", "&", "|", "^", "~", "!", "=", "<", ">", "?", ":", "@",
                },
                brackets         = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
                calls            = true,
                declares         = {
                    ["function"] = "function", class = "type", interface = "type", trait = "type",
                    enum = "type", namespace = "namespace",
                },
                patterns         = {
                    { match = [=[\?>]=], scope = "preproc", pop = true },
                    { match = [=[(#)\[\s*(]=] .. NAME .. ")", captures = { "attribute", "attribute" }, relex = true },
                    { match = [=[(?:new|instanceof|extends|implements|insteadof)\s+(]=] .. NAME .. ")", captures = { "type" }, relex = true },
                    { match = [=[(]=] .. NAME .. [=[)\s*::]=], captures = { "type" }, relex = true, lookahead = true, not_keyword = 1 },
                    { match = [=[(]=] .. NAME .. [=[)\s+&?(?:\.\.\.)?\$]=], captures = { "type" }, relex = true, lookahead = true, not_keyword = 1 },
                    { match = [=[(]=] .. NAME .. [=[)\s*\|\s*(]=] .. NAME .. [=[)\s+&?(?:\.\.\.)?\$]=], captures = { "type", "type" }, relex = true, lookahead = true, not_keyword = 1 },
                    { match = [=[\)\s*:\s*\??(]=] .. NAME .. [=[)(?:\s*\|\s*(]=] .. NAME .. "))?", captures = { "type", "type" }, relex = true, not_keyword = 1 },
                    { match = [=[catch\s*\(\s*(]=] .. NAME .. ")", captures = { "type" }, relex = true },
                    { match = [=[namespace\s+(]=] .. NAME .. ")", captures = { "namespace" }, relex = true },
                    { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
                    { match = [=[\$[A-Za-z_]\w*]=], scope = "variable" },
                },
            },
        },
    },
}
