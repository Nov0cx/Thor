-- Zig: keywords, primitive and upper-case types, builtins, strings, multiline
-- `\\` strings, characters, comments, doc comments and function names at a call
-- or a definition.

thor.register_language {
    name       = "Zig",
    extensions = { ".zig", ".zon" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "addrspace", "align", "allowzero", "and", "anyframe", "asm", "async", "await", "break",
                "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer",
                "error", "export", "extern", "fn", "for", "if", "inline", "linksection", "noalias",
                "noinline", "nosuspend", "opaque", "or", "orelse", "packed", "pub", "resume", "return",
                "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable",
                "usingnamespace", "var", "volatile", "while",
            },
            type     = {
                "bool", "void", "noreturn", "type", "anyerror", "anytype", "anyopaque", "comptime_int",
                "comptime_float", "isize", "usize", "c_char", "c_short", "c_ushort", "c_int", "c_uint",
                "c_long", "c_ulong", "c_longlong", "c_ulonglong", "c_longdouble", "f16", "f32", "f64",
                "f80", "f128",
            },
            constant = { "true", "false", "null", "undefined" },
        },
        numbers   = { hex = true, bin = true, oct = true, float = true, exponent = true, separator = "_" },
        strings   = {
            { '"', escape = "\\" },
            { "'", escape = "\\", scope = "character" },
        },
        comments  = { line = "//", doc = { "///", "//!" } },
        operators = {
            "<<|=", "+%=", "-%=", "*%=", "+|=", "-|=", "*|=", "<<=", ">>=", "<<|", "+%", "-%", "*%", "+|",
            "-|", "*|", "++", "**", "=>", ".*", ".?", "..", "<<", ">>", "<=", ">=", "==", "!=", "+=", "-=",
            "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^", "~", "!", "=", "<",
            ">", "?", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { fn = "function" },
        patterns  = {
            { match = [=[\\\\.*]=], scope = "string" },
            { match = [=[@[A-Za-z_]\w*]=], scope = "function" },
            { match = [=[(error)\s*\.\s*([A-Za-z_]\w*)]=], captures = { "keyword", "constant" }, relex = true },
            { match = [=[[iu][0-9]+\b]=], scope = "type" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
