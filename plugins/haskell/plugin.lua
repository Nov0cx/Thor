-- Haskell: keywords, pragmas, upper-case types and constructors, strings,
-- characters, nested comments, operators and names at a type signature.

thor.register_language {
    name       = "Haskell",
    extensions = { ".hs" },
    grammar    = thor.lexer {
        ident      = { first = "a-zA-Z_", rest = "a-zA-Z0-9_'" },
        keywords   = {
            keyword = {
                "case", "class", "data", "default", "deriving", "do", "else", "forall", "foreign",
                "hiding", "if", "import", "in", "infix", "infixl", "infixr", "instance", "let", "mdo",
                "module", "newtype", "of", "qualified", "then", "type", "where",
            },
            constant = { "True", "False" },
        },
        numbers    = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_" },
        strings    = { { '"', escape = "\\", continues = true } },
        comments   = { line = "--", block = { "{-", "-}" }, nested = true },
        operators  = { "::", "->", "<-", "=>", "..", "=", "|", "\\", "@", "~", "!" },
        brackets   = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        line_start = {
            { match = [=[([a-z_][\w']*)\s*::]=], captures = { "function" }, lookahead = true },
        },
        patterns   = {
            { match = [=[\{-#.*#-\}]=], scope = "preproc" },
            { match = [=['(\\[^\n][^'\n]*|[^\\'\n])']=], scope = "character" },
            { match = [=[(?:type|data)\s+(family)\b]=], captures = { "keyword" }, relex = true },
            { match = [=[(proc)\s+[^\n]*->]=], captures = { "keyword" }, relex = true },
            { match = [=[---*[^!#$%&*+./<=>?@\\^|~:\-\n][^\n]*]=], scope = "comment" },
            { match = "---*$", scope = "comment" },
            { match = [=[[A-Z][\w']*(\.[A-Z][\w']*)*]=], scope = "type" },
            { match = [=[[!#$%&*+./<=>?@\\^|~:\-]+]=], scope = "operator" },
        },
    },
}
