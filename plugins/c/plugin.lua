-- C: keywords, types, preprocessor directives, strings, characters, comments,
-- upper-case constants and function names at a call or a definition. A type
-- name is colored where a declaration, a parameter or a cast uses it, and a
-- `_t` name everywhere.

-- Qualifiers before a pointer declaration at a line start.
local QUALS = [=[(?:(?:static|const|extern|volatile|register|inline|struct|union|enum)\s+)*]=]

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
                "alignof", "static_assert", "thread_local", "typeof", "typeof_unqual", "__restrict", "__restrict__",
                "__inline", "__inline__", "__forceinline", "__asm", "__asm__", "__volatile__", "__attribute__",
                "__declspec", "__extension__", "__cdecl", "__stdcall", "__fastcall", "defined",
            },
            type     = {
                "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "bool",
                "_Bool", "_Complex", "size_t", "ssize_t", "ptrdiff_t", "intptr_t", "uintptr_t", "int8_t",
                "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "va_list",
                "wchar_t", "char8_t", "char16_t", "char32_t", "FILE",
            },
            constant = { "NULL", "true", "false", "nullptr" },
        },
        numbers    = "c",
        strings    = {
            { '"', escape = "\\", continues = true },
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
            -- The branches of `#if` share the brackets around them.
            { match = [=[#\s*(?:if|ifdef|ifndef)\b]=], scope = "preproc", branch = "if" },
            { match = [=[#\s*(?:else|elif|elifdef|elifndef)\b]=], scope = "preproc", branch = "else" },
            { match = [=[#\s*endif\b]=], scope = "preproc", branch = "end" },
            { match = [=[#\s*(?:pragma|error|warning|line|ident)(?:\s[^\n(){}\[\]]*)?]=], scope = "preproc" },
            { match = [=[#\s*\w+]=], scope = "preproc" },
            { match = QUALS .. [=[([A-Za-z_]\w*)\s*\*[\s*]*(?:const\s+)?[A-Za-z_]\w*\s*[;=]]=], captures = { "type" }, relex = true },
        },
        patterns   = {
            { match = [=[([A-Za-z_]\w*)\s+[A-Za-z_]\w*\s*[;=,)\[(]]=], captures = { "type" }, relex = true },
            { match = [=[([A-Za-z_]\w*)\*+\s+(?:const\s+)?[A-Za-z_]\w*\s*[;=,)\[]]=], captures = { "type" }, relex = true },
            { match = [=[(const)\s+(?:struct\s+|union\s+|enum\s+)?([A-Za-z_]\w*)]=], captures = { "keyword", "type" }, relex = true },
            { match = [=[\(\s*(?:const\s+)?(?:struct\s+|union\s+|enum\s+)?([A-Za-z_]\w*)\s*\*[\s*]*\)]=], captures = { "type" }, relex = true },
            { match = [=[\(\s*([A-Z]\w*[a-z]\w*)\s*\)\s*[\w(]]=], captures = { "type" }, relex = true },
            { match = [=[[a-z_]\w*_t\b]=], scope = "type" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
        },
    },
}
