-- Go: keywords, built-in types and constants, interpreted and raw strings,
-- runes, comments, package names and function names at a call or a definition.
-- A type name is colored after a declared name (a field, a parameter, `var`),
-- after a parameter list, before a composite literal and in a type assertion,
-- `make` and `new`, with its package qualifier.

local ID    = [=[[A-Za-z_]\w*]=]
local NAMES = "(" .. ID .. [=[)(?:\s*,\s*]=] .. ID .. ")*"
-- Pointer, slice, array, variadic, channel and map prefixes, then the qualified name.
local TY    = [=[(?:\*|\[[^\]\n]*\]|\.\.\.|chan\s+|<-\s*chan\s+|map\[[^\]\n]*\])*(?:(]=] .. ID .. [=[)\.)?(]=] .. ID .. ")"

thor.register_language {
    name       = "Go",
    extensions = { ".go" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
                "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range",
                "return", "select", "struct", "switch", "type", "var",
            },
            type     = {
                "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32",
                "float64", "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8",
                "uint16", "uint32", "uint64", "uintptr",
            },
            constant = { "true", "false", "nil", "iota" },
        },
        numbers   = "go",
        strings   = {
            { '"', escape = "\\" },
            { "`", multiline = true },
            { "'", escape = "\\", scope = "character" },
        },
        comments  = { line = "//", block = { "/*", "*/" } },
        operators = {
            "<<=", ">>=", "&^=", "...", ":=", "<-", "++", "--", "<<", ">>", "&^", "<=", ">=", "==", "!=",
            "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|",
            "^", "!", "=", "<", ">", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { func = "function", type = "type", package = "namespace" },
        line_start = {
            { match = NAMES .. [=[\s+]=] .. TY .. [=[\s*(?:[`=,)]|//)]=], captures = { "", "namespace", "type" }, relex = true, lookahead = true, not_keyword = 1 },
            { match = NAMES .. [=[\s+]=] .. TY .. [=[\s*$]=], captures = { "", "namespace", "type" }, relex = true, lookahead = true, not_keyword = 1 },
        },
        patterns  = {
            { match = [=[[(\[,]\s*]=] .. NAMES .. [=[\s+]=] .. TY .. [=[\s*[,)\]]]=], captures = { "", "namespace", "type" }, relex = true, lookahead = true, not_keyword = 1 },
            { match = [=[(var|const)\s+]=] .. NAMES .. [=[\s+]=] .. TY, captures = { "keyword", "", "namespace", "type" }, relex = true, lookahead = true, not_keyword = 2 },
            { match = [=[\)\s*]=] .. TY .. [=[\s*[{,)=]]=], captures = { "namespace", "type" }, relex = true, lookahead = true, not_keyword = 2 },
            { match = [=[\)\s*]=] .. TY .. [=[\s*$]=], captures = { "namespace", "type" }, relex = true, lookahead = true, not_keyword = 2 },
            { match = TY .. [=[\{]=], captures = { "namespace", "type" }, relex = true, lookahead = true, not_keyword = 2 },
            { match = [=[\.\(]=] .. TY .. [=[\)]=], captures = { "namespace", "type" }, relex = true, lookahead = true, not_keyword = 2 },
            { match = [=[(make|new)\(]=] .. TY, captures = { "function", "namespace", "type" }, relex = true },
        },
    },
}
