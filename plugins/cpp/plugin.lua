-- C++: keywords, types, preprocessor directives, raw strings, characters,
-- comments, namespaces before `::`, upper-case constants and function names at
-- a call or a definition. A type name is colored where a declaration, a
-- parameter, a cast, `const` or a template argument list uses it, a CamelCase
-- name before `::` and a `_t` name everywhere.

-- Qualifiers before a pointer or reference declaration at a line start.
local QUALS = [=[(?:(?:static|const|constexpr|extern|volatile|register|inline|mutable|struct|class|union|enum|typename)\s+)*]=]
-- Template arguments, one level of nesting.
local TARGS = [=[<(?:[\w:\s,*]|<[\w:\s,*]*>)*>]=]

-- `R"x(…)x"` with each encoding prefix.
local RAW = {}
for _, prefix in ipairs({ "", "u8", "u", "U", "L" }) do
    RAW[#RAW + 1] = { start = prefix .. 'R"', fill = "^( \\\\)\"", mid = "(", close_start = ")", close_end = '"' }
end

thor.register_language {
    name       = "C++",
    extensions = { ".cpp", ".cc", ".cxx", ".c++", ".hpp", ".hh", ".hxx", ".h++", ".ipp" },
    grammar    = thor.lexer {
        keywords   = {
            keyword  = {
                "alignas", "alignof", "asm", "auto", "break", "case", "catch", "class", "co_await",
                "co_return", "co_yield", "concept", "const", "const_cast", "consteval", "constexpr",
                "constinit", "continue", "decltype", "default", "delete", "do", "dynamic_cast", "else",
                "enum", "explicit", "export", "extern", "final", "for", "friend", "goto", "if", "import",
                "inline", "module", "mutable", "namespace", "new", "noexcept", "operator", "override",
                "private", "protected", "public", "register", "reinterpret_cast", "requires", "return",
                "sizeof", "static", "static_assert", "static_cast", "struct", "switch", "template",
                "thread_local", "throw", "try", "typedef", "typeid", "typename", "union", "using",
                "virtual", "volatile", "while", "and", "and_eq", "bitand", "bitor", "compl", "not", "not_eq",
                "or", "or_eq", "xor", "xor_eq", "__restrict", "__restrict__", "__inline", "__inline__",
                "__forceinline", "__asm", "__asm__", "__volatile__", "__attribute__", "__declspec", "__extension__",
                "__cdecl", "__stdcall", "__fastcall", "defined",
            },
            type     = {
                "void", "bool", "char", "short", "int", "long", "float", "double", "signed", "unsigned",
                "wchar_t", "char8_t", "char16_t", "char32_t", "size_t", "ptrdiff_t", "intptr_t", "uintptr_t",
                "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "FILE",
            },
            constant = { "true", "false", "nullptr", "this", "NULL" },
        },
        numbers    = "c",
        strings    = {
            { '"', escape = "\\", continues = true },
            { "'", escape = "\\", scope = "character" },
        },
        raw        = RAW,
        comments   = { line = "//", block = { "/*", "*/" } },
        operators  = {
            "->*", "->", "::", "++", "--", "<=>", "<<=", ">>=", "<<", ">>", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^",
            "~", "!", "=", "<", ">", "?", ":",
        },
        brackets   = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls      = true,
        declares   = { class = "type", struct = "type", union = "type", enum = "type", namespace = "namespace", concept = "type" },
        line_start = {
            { match = [=[(#\s*include)\s*(<[^>]*>)]=], captures = { "preproc", "string" } },
            { match = [=[(#\s*define)\s+([A-Za-z_]\w*)]=], captures = { "preproc", "constant" } },
            -- The branches of `#if` share the brackets around them.
            { match = [=[#\s*(?:if|ifdef|ifndef)\b]=], scope = "preproc", branch = "if" },
            { match = [=[#\s*(?:else|elif|elifdef|elifndef)\b]=], scope = "preproc", branch = "else" },
            { match = [=[#\s*endif\b]=], scope = "preproc", branch = "end" },
            { match = [=[#\s*(?:pragma|error|warning|line|ident)(?:\s[^\n(){}\[\]]*)?]=], scope = "preproc" },
            { match = [=[#\s*\w+]=], scope = "preproc" },
            { match = QUALS .. [=[([A-Za-z_]\w*)\s*[*&][\s*&]*(?:const\s+)?[A-Za-z_]\w*\s*[;={]]=], captures = { "type" }, relex = true },
        },
        patterns   = {
            { match = [=[([A-Za-z_]\w*)\s+[A-Za-z_]\w*\s*[;=,)\[({]]=], captures = { "type" }, relex = true },
            { match = [=[([A-Za-z_]\w*)[*&]+\s+(?:const\s+)?[A-Za-z_]\w*\s*[;=,)\[{]]=], captures = { "type" }, relex = true },
            { match = [=[(const)\s+(?:struct\s+|class\s+|enum\s+)?(?:[A-Za-z_]\w*\s*::\s*)*([A-Za-z_]\w*)]=], captures = { "keyword", "type" }, relex = true },
            { match = [=[\(\s*(?:const\s+)?([A-Za-z_]\w*)\s*[*&][\s*&]*\)]=], captures = { "type" }, relex = true },
            { match = [=[\(\s*([A-Z]\w*[a-z]\w*)\s*\)\s*[\w(]]=], captures = { "type" }, relex = true },
            { match = [=[([A-Za-z_]\w*)\s*]=] .. TARGS, captures = { "type" }, relex = true },
            { match = [=[([A-Za-z_]\w*)\s*]=] .. TARGS .. [=[\s*\(]=], captures = { "function" }, relex = true },
            { match = [=[namespace\s+([A-Za-z_]\w*(?:::[A-Za-z_]\w*)+)]=], captures = { "namespace" }, relex = true },
            { match = [=[([A-Z]\w*[a-z]\w*)::]=], captures = { "type" }, lookahead = true },
            { match = [=[([A-Za-z_]\w*)::]=], captures = { "namespace" }, lookahead = true },
            { match = [=[[a-z_]\w*_t\b]=], scope = "type" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[\[\[[^\]]*\]\]]=], scope = "attribute" },
        },
    },
}
