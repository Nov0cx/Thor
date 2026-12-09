-- C: keywords, types, preprocessor directives, strings, characters, comments,
-- upper-case constants and function names at a call or a definition.

thor.register_language {
    name       = "C",
    extensions = { ".c", ".h" },
    grammar    = thor.lexer {
        keywords   = {
            keyword  = {
                "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern",
                "for", "goto", "if", "inline", "register", "restrict", "return", "sizeof", "static",
                "struct", "switch", "typedef", "union", "volatile", "while", "_Alignas", "_Alignof",
                "_Atomic", "_Generic", "_Noreturn", "_Static_assert", "_Thread_local", "alignas",
                "alignof", "static_assert", "thread_local", "typeof", "typeof_unqual",
            },
            type     = {
                "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "bool",
                "_Bool", "_Complex", "size_t", "ssize_t", "ptrdiff_t", "intptr_t", "uintptr_t", "int8_t",
                "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "va_list",
                "wchar_t", "char8_t", "char16_t", "char32_t",
            },
            constant = { "NULL", "true", "false", "nullptr" },
        },
        numbers    = "c",
        strings    = {
            { '"', escape = "\\" },
            { "'", escape = "\\", scope = "character" },
        },
        comments   = { line = "//", block = { "/*", "*/" } },
        operators  = {
            "->", "++", "--", "<<=", ">>=", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=",
            "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^", "~", "!", "=",
            "<", ">", "?", ":",
        },
        brackets   = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls      = true,
        declares   = { struct = "type", union = "type", enum = "type" },
        line_start = {
            { match = [=[(#\s*include)\s*(<[^>]*>)]=], captures = { "preproc", "string" } },
            { match = [=[(#\s*define)\s+([A-Za-z_]\w*)]=], captures = { "preproc", "constant" } },
            { match = [=[#\s*\w+]=], scope = "preproc" },
        },
        patterns   = {
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
        },
    },
}
