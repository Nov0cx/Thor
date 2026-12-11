-- Nix: keywords, constants, strings and indented strings with `${ }`
-- interpolation, paths, comments and attribute names before `=`.

local INTERP = { { open = "${", close = "}" } }

thor.register_language {
    name       = "Nix",
    extensions = { ".nix" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_'\\-" },
        keywords  = {
            keyword  = { "assert", "else", "if", "in", "inherit", "let", "or", "rec", "then", "with" },
            constant = { "true", "false", "null", "builtins", "import" },
        },
        numbers   = { float = true, exponent = true },
        strings   = {
            { '"', escape = "\\", multiline = true, interpolate = INTERP },
            { "''", multiline = true, escapes = { "'''", "''$", "''\\" }, interpolate = INTERP },
        },
        comments  = { line = "#", block = { "/*", "*/" } },
        operators = {
            "->", "//", "++", "==", "!=", "<=", ">=", "&&", "||", "...", "+", "-", "*", "/", "!", "?", "=",
            "<", ">", "@", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        patterns  = {
            { match = [=[(\.\.?)?/[A-Za-z0-9._\-+][A-Za-z0-9._\-+/]*]=], scope = "link" },
            { match = [=[~/[A-Za-z0-9._\-+/]+]=], scope = "link" },
            { match = [=[<[A-Za-z0-9._\-+/]+>]=], scope = "link" },
            { match = [=[[a-z]+://[^\s;]+]=], scope = "link" },
            { match = [=[([A-Za-z_][\w'\-]*)\s*=[^=]]=], captures = { "property" }, lookahead = true },
        },
    },
}
