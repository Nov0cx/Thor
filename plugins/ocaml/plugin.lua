-- OCaml: keywords, built-in types, upper-case modules and constructors, type
-- variables, strings, quoted strings, characters, nested comments, block words
-- and names after `let` and `type`.

thor.register_language {
    name       = "OCaml",
    extensions = { ".ml", ".mli" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_'" },
        keywords  = {
            keyword  = {
                "and", "as", "assert", "class", "constraint", "downto", "else", "exception", "external",
                "for", "fun", "function", "functor", "if", "in", "include", "inherit", "initializer",
                "lazy", "let", "match", "method", "module", "mutable", "new", "nonrec", "of", "open",
                "private", "rec", "then", "to", "try", "type", "val", "virtual", "when", "while", "with",
                "lor", "lxor", "mod", "land", "lsl", "lsr", "asr", "or",
            },
            type     = {
                "int", "float", "bool", "char", "string", "bytes", "unit", "list", "array", "option",
                "ref", "exn", "int32", "int64", "nativeint",
            },
            constant = { "true", "false" },
        },
        numbers   = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_", suffixes = true },
        strings   = { { '"', escape = "\\", multiline = true } },
        raw       = { { start = "{", fill = "a-z_", mid = "|", close_start = "|", close_end = "}" } },
        comments  = { block = { "(*", "*)" }, nested = true },
        operators = {
            "->", "<-", ":=", "::", "|>", "@@", ";;", "==", "!=", "<>", "<=", ">=", "&&", "||", "+.", "-.",
            "*.", "/.", "**", "+", "-", "*", "/", "=", "<", ">", "|", "&", "@", "^", "!", ":", "~", "?",
        },
        brackets  = {
            { "(", ")" }, { "[", "]" }, { "{", "}" }, { "begin", "end" }, { "struct", "end" },
            { "sig", "end" }, { "object", "end" }, { "do", "done" },
        },
        declares  = { let = "variable", rec = "function", type = "type", module = "namespace" },
        patterns  = {
            -- A binding with a parameter is a function.
            { match = [=[(?:let|and)\s+(?:rec\s+)?([a-z_][\w']*)\s+[A-Za-z_(~?{\[]]=], captures = { "function" }, relex = true, lookahead = true, not_keyword = 1 },
            { match = [=[module\b]=], scope = "keyword", force = true, push = "path" },
            { match = [=[(?:open!?|include)\s+([A-Z][\w']*)]=], captures = { "namespace" }, relex = true },
            { match = [=['(\\[^\n][^'\n]*|[^\\'\n])']=], scope = "character" },
            { match = [=['[a-z_]\w*]=], scope = "type" },
            { match = [=[[A-Z][\w']*]=], scope = "constant" },
            { match = [=[([A-Z][\w']*)\s*\.]=], captures = { "namespace" }, lookahead = true },
        },
        states    = {
            -- The rest of a line after `module`: a capitalized name is a module.
            path = {
                inherit  = true,
                eol      = true,
                patterns = {
                    { match = [=[(?:struct|sig|in|let|fun)\b]=], back = true, pop = true },
                    { match = [=[[A-Z][\w']*]=], scope = "namespace" },
                },
            },
        },
    },
}
