-- PHP: the text outside `<?php … ?>` stays plain. Inside: keywords, types,
-- constants, variables, attributes, strings with `$name` and `{$ }`
-- interpolation, heredocs and nowdocs, comments and function names at a call or
-- a definition.

local INTERP = { { open = "{$", close = "}" }, { open = "$" } }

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
                    { "'", escape = "\\", multiline = true },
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
                    { match = [=[#\[[^\]]*\]]=], scope = "attribute" },
                    { match = [=[\$[A-Za-z_]\w*]=], scope = "variable" },
                },
            },
        },
    },
}
