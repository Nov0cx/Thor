-- C++: keywords, types, preprocessor directives, raw strings, characters,
-- comments, namespaces before `::`, upper-case constants and function names at
-- a call or a definition.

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
                "virtual", "volatile", "while",
            },
            type     = {
                "void", "bool", "char", "short", "int", "long", "float", "double", "signed", "unsigned",
                "wchar_t", "char8_t", "char16_t", "char32_t", "size_t", "ptrdiff_t", "intptr_t", "uintptr_t",
                "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t",
            },
            constant = { "true", "false", "nullptr", "this", "NULL" },
        },
        numbers    = "c",
        strings    = {
            { '"', escape = "\\" },
            { "'", escape = "\\", scope = "character" },
        },
        raw        = {
            { start = 'R"', fill = "^( \\\\)\"", mid = "(", close_start = ")", close_end = '"' },
        },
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
            { match = [=[#\s*\w+]=], scope = "preproc" },
        },
        patterns   = {
            { match = [=[([A-Za-z_]\w*)::]=], captures = { "namespace" }, lookahead = true },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[\[\[[^\]]*\]\]]=], scope = "attribute" },
        },
    },
}
