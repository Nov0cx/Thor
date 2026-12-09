-- Seam (https://github.com/Nov0cx/Seam): keywords, built-in types, constants,
-- `#` directives, `@` notes, `#string` here-strings, strings, nested comments,
-- polymorphic `$T` parameters, procedure names at a declaration or a call, and
-- type names at a declaration, after `:` and `->`, in `cast`, `#type`,
-- `sizeOf`-style calls, polymorphic arguments and before `.{` / `.[`.

-- A type: pointer, array and variadic prefixes, a module qualifier, the name
-- and up to three polymorphic arguments. Each name is one capture; a pattern
-- holds at most nine. Where a value can stand too (an argument), only a
-- CamelCase name or a `$T` is a type, as the Seam naming rules give.
local ID     = [=[[A-Za-z_]\w*]=]
local PREFIX = [=[(?:\*\s*|\[[^\]\n]*\]\s*|\.\.\s*)*]=]
local QUAL   = "(?:" .. ID .. [=[\s*\.\s*)*]=]
local NAME   = PREFIX .. QUAL .. [=[(\$?]=] .. ID .. ")"
local CAMEL  = PREFIX .. QUAL .. [=[(\$?[A-Z]\w*)]=]
local ARG    = [=[\s*,\s*]=] .. NAME
local VALUE  = "(?:" .. CAMEL .. [=[|[^,()\n]*)]=]
local POLY   = [=[(?:\s*\(\s*]=] .. VALUE .. [=[(?:\s*,\s*]=] .. VALUE .. [=[)?(?:\s*,\s*]=] .. VALUE .. ")?)?"
local TY     = NAME .. POLY
local CTY    = CAMEL .. POLY
local CLOSE  = [=[\s*[{;#)]]=]
local EOL    = [=[\s*$]=]
local LIST   = ARG .. "(?:" .. ARG .. ")?(?:" .. ARG .. ")?(?:" .. ARG .. ")?(?:" .. ARG .. ")?(?:" .. ARG .. ")?(?:" .. ARG .. ")?(?:" .. ARG .. ")?"

local function rep(scope, n)
    local out = {}
    for i = 1, n do
        out[i] = scope
    end
    return out
end

local TYPES   = rep("type", 9)
local ALIAS   = [=[(#type)(?:\s*,\s*(distinct))?\s+]=] .. TY
local ALIASED = { "preproc", "keyword", "type", "type", "type", "type" }

thor.register_language {
    name       = "Seam",
    extensions = { ".sm", ".smi" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_", unicode = true },
        keywords  = {
            keyword  = {
                "if", "else", "then", "ifx", "for", "return", "defer", "errdefer", "or_return", "or_else",
                "or_break", "case", "switch", "break", "continue", "struct", "union", "enum", "enum_flags",
                "using", "cast", "xx", "push_context", "operator",
            },
            type     = {
                "s8", "s16", "s32", "s64", "int", "u8", "u16", "u32", "u64", "f32", "f64", "float", "bool",
                "string", "void", "Type", "Any", "Code", "TypedCode", "TypeInfo",
            },
            constant = { "true", "false", "null", "it", "itIndex", "context", "OS" },
        },
        numbers   = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_" },
        strings   = { { '"', escape = "\\" } },
        heredoc   = { { start = "#string", indent = true, trailing = true } },
        comments  = { line = "//", block = { "/*", "*/" }, nested = true },
        operators = {
            "<<=", ">>=", "..<", "..=", "::", ":=", "..", "->", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||",
            "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", ".*", "+", "-", "*", "/", "%", "&", "|", "^",
            "~", "!", "=", "<", ">", ":", "$", "`",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        patterns  = {
            { match = [=[([A-Za-z_]\w*)\s*::\s*\(]=], captures = { "function" }, lookahead = true },
            { match = "(" .. ID .. [=[)\s*::\s*(?:struct|union|enum|enum_flags)\b]=], captures = { "type" }, relex = true },
            { match = "(" .. ID .. [=[)\s*::\s*]=] .. ALIAS, captures = { "type", table.unpack(ALIASED) }, relex = true },
            { match = [=[(for)\s+(?:<=?\w*\s*)?(?:\*\s*)?]=] .. ID .. [=[\s*(?:,\s*]=] .. ID .. [=[\s*)?:]=], captures = { "keyword" }, relex = true },
            { match = [=[:\s*(struct|union|enum|enum_flags)\b]=], captures = { "keyword" }, relex = true },
            { match = [=[:\s*]=] .. TY, captures = TYPES, relex = true },
            { match = [=[->\s*(?:]=] .. ID .. [=[\s*:\s*)?]=] .. TY, captures = TYPES, relex = true },
            { match = [=[->\s*]=] .. TY .. [=[\s*,\s*]=] .. TY .. "(?:" .. ARG .. ")?" .. CLOSE, captures = TYPES, relex = true },
            { match = [=[->\s*]=] .. TY .. [=[\s*,\s*]=] .. TY .. "(?:" .. ARG .. ")?" .. EOL, captures = TYPES, relex = true },
            { match = [=[->\s*]=] .. NAME .. LIST .. CLOSE, captures = TYPES, relex = true },
            { match = [=[->\s*]=] .. NAME .. LIST .. EOL, captures = TYPES, relex = true },
            { match = [=[cast\s*\(\s*]=] .. TY, captures = TYPES, relex = true },
            { match = [=[(?:sizeOf|alignOf|offsetOf|typeInfo|new)\s*\(\s*]=] .. CTY, captures = TYPES, relex = true },
            { match = [=[newArray\s*\(\s*[^,()\n]*,\s*]=] .. CTY, captures = TYPES, relex = true },
            { match = ALIAS, captures = ALIASED, relex = true },
            { match = "(?:" .. ID .. [=[\.)*(]=] .. ID .. [=[)\.[{\[]]=], captures = { "type" }, relex = true },
            { match = [=[#[A-Za-z_]\w*]=], scope = "preproc" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "attribute" },
            { match = [=[\$[A-Za-z_]\w*]=], scope = "type" },
            { match = "'", scope = "invalid" },
        },
    },
}
