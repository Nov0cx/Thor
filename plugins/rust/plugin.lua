-- Rust: keywords, primitive and upper-case types, lifetimes, attributes, macros,
-- strings, raw strings, characters, nested comments, doc comments and function
-- names at a call or a definition.

thor.register_language {
    name       = "Rust",
    extensions = { ".rs" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
                "extern", "fn", "for", "if", "impl", "in", "let", "loop", "macro_rules", "match", "mod",
                "move", "mut", "pub", "ref", "return", "static", "struct", "super", "trait", "type",
                "unsafe", "use", "where", "while", "yield", "try",
            },
            type     = {
                "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64",
                "i128", "isize", "f32", "f64",
            },
            constant = { "true", "false", "self", "Self", "Some", "None", "Ok", "Err" },
        },
        numbers   = "rust",
        strings   = {
            { '"', escape = "\\", multiline = true },
            { 'b"', close = '"', escape = "\\", multiline = true },
            { 'c"', close = '"', escape = "\\", multiline = true },
        },
        raw       = {
            { start = "r", fill = "#", mid = '"', close_start = '"' },
            { start = "br", fill = "#", mid = '"', close_start = '"' },
            { start = "cr", fill = "#", mid = '"', close_start = '"' },
        },
        comments  = { line = "//", doc = { "///", "//!" }, block = { "/*", "*/" }, nested = true },
        operators = {
            "<<=", ">>=", "..=", "...", "::", "->", "=>", "..", "<<", ">>", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^",
            "!", "=", "<", ">", "?", ":", "@",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { fn = "function", struct = "type", enum = "type", trait = "type", type = "type", mod = "namespace" },
        patterns  = {
            { match = [=[b?'(\\[^\n][^'\n]*|[^\\'\n])']=], scope = "character" },
            { match = [=[r#[A-Za-z_]\w*]=], captures = { "" } },
            -- `union` is a keyword only at a declaration.
            { match = [=[(union)\s+([A-Z]\w*)]=], captures = { "keyword", "type" }, relex = true },
            { match = [=['[A-Za-z_]\w*]=], scope = "keyword" },
            { match = [=[(#!?)\[\s*([A-Za-z_][\w:]*)]=], captures = { "attribute", "attribute" }, relex = true },
            { match = [=[([a-z_][a-z0-9_]*)::]=], captures = { "namespace" }, lookahead = true, not_keyword = 1 },
            { match = [=[([A-Za-z_]\w*!)\s*[(\[{]]=], captures = { "function" }, lookahead = true },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
