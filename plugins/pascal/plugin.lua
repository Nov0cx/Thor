-- Pascal and Delphi: case-insensitive keywords, built-in types, constants,
-- compiler directives, strings with `''`, character codes, `//`, `{ }` and
-- `(* *)` comments, block words and routine names after `procedure` and
-- `function`.

-- A word in any case, for a pattern: "class" -> "[Cc][Ll][Aa][Ss][Ss]".
local function ci(word)
    return (word:gsub("%a", function(c) return "[" .. c:upper() .. c:lower() .. "]" end))
end

-- A class, object or interface type opens a block up to its `end`; a forward declaration,
-- `class(TBase);` and `class of` do not.
local KIND = "(" .. ci("class") .. "|" .. ci("object") .. "|" .. ci("interface") .. "|" .. ci("dispinterface") .. ")"

thor.register_language {
    name       = "Pascal",
    extensions = { ".pas", ".pp", ".inc", ".lpr", ".dpr" },
    grammar    = thor.lexer {
        case_insensitive = true,
        keywords         = {
            keyword  = {
                "and", "array", "as", "asm", "case", "class", "const", "constructor", "destructor", "div",
                "do", "downto", "else", "except", "exports", "file", "finalization", "finally", "for",
                "function", "goto", "if", "implementation", "in", "inherited", "initialization", "inline",
                "interface", "is", "label", "library", "mod", "not", "object", "of", "on", "or", "out",
                "packed", "procedure", "program", "property", "raise", "repeat", "resourcestring", "set",
                "shl", "shr", "then", "threadvar", "to", "type", "unit", "until", "uses", "var", "while",
                "with", "xor", "absolute", "abstract", "override", "overload", "private", "protected",
                "public", "published", "reintroduce", "virtual", "forward", "external", "strict", "exit",
                "specialize", "generic", "helper", "operator",
            },
            type     = {
                "integer", "cardinal", "shortint", "smallint", "longint", "int64", "byte", "word", "longword",
                "qword", "real", "single", "double", "extended", "currency", "boolean", "char", "widechar",
                "ansichar", "string", "ansistring", "widestring", "unicodestring", "shortstring", "pchar",
                "pointer", "variant", "text", "tobject",
            },
            constant = { "true", "false", "nil", "self", "result" },
        },
        numbers          = { float = true, exponent = true },
        strings          = {
            { "'", escape = "''" },
            { "(*", close = "*)", multiline = true, scope = "comment" },
            { "{", close = "}", multiline = true, scope = "comment" },
        },
        comments         = { line = "//" },
        operators        = { ":=", "<=", ">=", "<>", "..", "+", "-", "*", "/", "=", "<", ">", "^", "@", ":" },
        brackets         = {
            { "(", ")" }, { "[", "]" }, { "begin", "end" }, { "case", "end" }, { "record", "end" },
            { "try", "end" }, { "repeat", "until" }, { "asm", "end" }, { "unit", "end" },
        },
        declares         = {
            procedure = "function", ["function"] = "function", constructor = "function",
            destructor = "function", program = "namespace", unit = "namespace",
        },
        patterns         = {
            -- `&Record` is a name, not a keyword.
            { match = [=[(&[A-Za-z_]\w*)]=], captures = { "" }, force = true },
            { match = [=[=\s*]=] .. KIND .. [=[\s*(?:\(\s*([A-Za-z_][\w.]*)[^)]*\))?\s*;]=], captures = { "keyword", "type" }, relex = true },
            { match = [=[=\s*]=] .. KIND .. [=[\s+]=] .. ci("of") .. [=[\b]=], captures = { "keyword" }, relex = true },
            { match = [=[=\s*]=] .. KIND .. [=[\b]=], captures = { "keyword" }, relex = true, open = true },
            { match = [=[=\s*]=] .. KIND .. [=[\s*\(\s*([A-Za-z_][\w.]*)]=], captures = { "keyword", "type" }, relex = true, open = true },
            { match = [=[(procedure|function|constructor|destructor)\s+([A-Za-z_]\w*)\s*\.\s*([A-Za-z_]\w*)]=], captures = { "keyword", "type", "function" }, relex = true },
            { match = [=[([A-Za-z_]\w*)\s*:\s*([A-Za-z_][\w.]*)\s*[;)=]]=], captures = { "", "type" }, relex = true, lookahead = true, not_keyword = 1 },
            { match = [=[\)\s*:\s*([A-Za-z_][\w.]*)]=], captures = { "type" }, relex = true },
            { match = [=[(class|interface)\s*\(\s*([A-Za-z_][\w.]*)]=], captures = { "keyword", "type" }, relex = true },
            -- The branches of `{$IFDEF}` share the blocks around them.
            { match = [=[\{\$]=] .. ci("if") .. "(?:" .. ci("def") .. "|" .. ci("ndef") .. "|" .. ci("opt") .. [=[)?[^A-Za-z}][^}]*\}]=], scope = "preproc", branch = "if" },
            { match = [=[\{\$]=] .. ci("else") .. [=[[^}]*\}]=], scope = "preproc", branch = "else" },
            { match = [=[\{\$(?:]=] .. ci("endif") .. "|" .. ci("ifend") .. [=[)[^}]*\}]=], scope = "preproc", branch = "end" },
            { match = [=[\{\$[^}]*\}]=], scope = "preproc" },
            -- `TName`, `IName` and `PName` are types by convention.
            { match = [=[(?:T[A-Z]|P[A-Z]|I[A-Z][a-z])\w*[a-z]\w*]=], scope = "type" },
            { match = [=[\(\*\$([^*]|\*[^)])*\*\)]=], scope = "preproc" },
            { match = [=[#(\$[0-9A-Fa-f]+|[0-9]+)]=], scope = "character" },
            { match = [=[\$[0-9A-Fa-f]+]=], scope = "number" },
            { match = [=[%[01]+]=], scope = "number" },
            { match = [=[&[0-7]+]=], scope = "number" },
        },
    },
}
