-- Seam (https://github.com/Nov0cx/Seam): keywords, built-in types, constants,
-- `#` directives, `@` notes, `#string` here-strings, strings, nested comments,
-- polymorphic `$T` parameters, procedure names at a declaration or a call, and
-- type names at a declaration, after `:` and `->`, in `cast`, `#type`,
-- `sizeOf`-style calls, polymorphic arguments and before `.{` / `.[`.

-- A type: pointer, array and variadic prefixes, a module qualifier, the name
-- and up to three polymorphic arguments; a longer or nested list goes on in
-- the `poly` state. Where a value can stand too (an argument), only a
-- CamelCase name or a `$T` is a type, as the Seam naming rules give.
local ID     = [=[[A-Za-z_]\w*]=]
local PREFIX = [=[(?:\*\s*|~\s*(?:s(?:8|16|32|64)\s+)?|#simd\s*|\[[^\]\n]*\]\s*|\.\.\s*)*]=]
local QUAL   = "(?:" .. ID .. [=[\s*\.\s*)*]=]
local NAME   = PREFIX .. QUAL .. [=[(\$?]=] .. ID .. ")"
local CAMEL  = PREFIX .. QUAL .. [=[(\$?[A-Z]\w*)]=]
local VALUE  = "(?:" .. CAMEL .. [=[|[^,()\n]*)]=]
local POLY   = [=[(?:\s*\(\s*]=] .. VALUE .. [=[(?:\s*,\s*]=] .. VALUE .. [=[)?(?:\s*,\s*]=] .. VALUE .. ")?)?"
local TY     = NAME .. POLY
local CTY    = CAMEL .. POLY

local function rep(scope, n)
    local out = {}
    for i = 1, n do
        out[i] = scope
    end
    return out
end

local TYPES   = rep("type", 4)
local ALIAS   = [=[(#type)(?:\s*,\s*(distinct))?\s+]=] .. TY
local ALIASED = { "preproc", "keyword", "type", "type", "type", "type" }

-- `x: Table(` in a state whose `(` already opens the `poly` state.
local GROUP   = { match = [=[:\s*]=] .. NAME .. [=[\s*\(]=], captures = TYPES, relex = true }
-- The `[N]` of an array type: the names inside are values.
local INDEX   = { match = [=[\[]=], scope = "punctuation", open = true, push = "index" }

thor.register_language {
    name       = "Seam",
    extensions = { ".sm", ".smi" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_", unicode = true },
        keywords  = {
            keyword  = {
                "if", "else", "then", "ifx", "for", "return", "defer", "errdefer", "or_return", "or_else",
                "or_break", "case", "break", "continue", "struct", "union", "enum", "enum_flags",
                "using", "cast", "xx", "push_context", "operator",
            },
            type     = {
                "s8", "s16", "s32", "s64", "int", "u8", "u16", "u32", "u64", "f32", "f64", "float", "bool",
                "string", "void", "Type", "Any", "Code", "TypedCode", "TypeInfo",
                "TypeInfoTag", "TypeInfoInteger", "TypeInfoPointer", "TypeInfoEnum", "TypeInfoStruct",
                "TypeInfoArray", "TypeInfoDistinct", "TypeInfoSimd", "TypeInfoRelativePointer",
                "TypeInfoProcedure", "TypeInfoStructMember", "TypeInfoInterface",
                "TypeInfoInterfaceParameter", "TypeInfoInterfaceProcedure", "TypeInfoInterfaceConstant",
                "TypeInfoInterfaceType", "TypeInfoInterfaceArgument", "TypeInfoInterfaceValue",
                "TypeInfoInterfaceInstance", "InterfaceProcedureKind", "SourceCodeLocation",
                "ForFlags",
            },
            constant = { "true", "false", "null", "it", "itIndex", "context", "OS", "ARCH", "CPU_FEATURES" },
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
            { match = [=[:\s*]=] .. NAME, captures = TYPES, relex = true },
            { match = [=[:\s*]=] .. NAME .. [=[\s*\(]=], captures = TYPES, relex = true, push = "poly" },
            { match = "->", scope = "operator", push = "returns" },
            { match = [=[cast\s*\(\s*]=] .. TY, captures = TYPES, relex = true },
            { match = [=[(?:sizeOf|alignOf|offsetOf|typeInfo|new)\s*\(\s*]=] .. CTY, captures = TYPES, relex = true },
            { match = [=[newArray\s*\(\s*[^,()\n]*,\s*]=] .. CTY, captures = TYPES, relex = true },
            { match = ALIAS, captures = ALIASED, relex = true },
            { match = "(?:" .. ID .. [=[\.)*(]=] .. ID .. [=[)\.[{\[]]=], captures = { "type" }, relex = true },
            -- A member name is plain or a call, also where it is spelled as a built-in name: `.Type`.
            { match = [=[\.([A-Za-z_]\w*)]=], captures = { "" }, relex = true, force = true },
            { match = [=[\.([A-Za-z_]\w*)\s*\(]=], captures = { "function" }, relex = true, force = true, lookahead = true },
            { match = [=[#[A-Za-z_]\w*]=], scope = "preproc" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "attribute" },
            { match = [=[\$[A-Za-z_]\w*]=], scope = "type" },
            { match = "'", scope = "invalid" },
        },
        states    = {
            -- The results after `->`: each name is a type but the one before a `:`.
            returns = {
                inherit  = true,
                eol      = true,
                patterns = {
                    { match = "#simd", scope = "preproc" },
                    { match = [=[[{};)=]|#[A-Za-z_]\w*]=], back = true, pop = true },
                    { match = QUAL .. "(" .. ID .. ")", captures = { "type" }, relex = true },
                    GROUP,
                    INDEX,
                    { match = [=[(]=] .. ID .. [=[)\s*:]=], captures = { "" }, relex = true, force = true, lookahead = true },
                    { match = [=[\(]=], scope = "punctuation", open = true, push = "poly" },
                },
            },
            index   = {
                inherit  = true,
                patterns = { INDEX, { match = [=[\]]=], scope = "punctuation", close = true, pop = true } },
            },
            -- Polymorphic arguments and grouped results: a CamelCase name is a type.
            poly    = {
                inherit  = true,
                patterns = {
                    { match = [=[\(]=], scope = "punctuation", open = true, push = "poly" },
                    { match = [=[\)]=], scope = "punctuation", close = true, pop = true },
                    { match = QUAL .. [=[(\$?[A-Z]\w*)]=], captures = { "type" }, relex = true },
                    GROUP,
                    INDEX,
                    { match = [=[([A-Za-z_]\w*)\s*[:=]]=], captures = { "" }, relex = true, force = true, lookahead = true },
                },
            },
        },
    },
}
