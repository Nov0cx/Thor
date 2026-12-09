-- Java: keywords, primitive types, upper-case type names, annotations, strings,
-- text blocks, characters, comments and function names at a call or a definition.

thor.register_language {
    name       = "Java",
    extensions = { ".java" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "abstract", "assert", "break", "case", "catch", "class", "continue", "default", "do",
                "else", "enum", "exports", "extends", "final", "finally", "for", "if", "implements",
                "import", "instanceof", "interface", "module", "native", "new", "open",
                "opens", "package", "permits", "private", "protected", "provides", "public", "record",
                "requires", "return", "sealed", "static", "strictfp", "super", "switch", "synchronized",
                "throw", "throws", "to", "transient", "transitive", "try", "uses", "var", "volatile",
                "when", "while", "with", "yield",
            },
            type     = { "boolean", "byte", "char", "double", "float", "int", "long", "short", "void" },
            constant = { "true", "false", "null", "this" },
        },
        numbers   = { hex = true, bin = true, float = true, exponent = true, separator = "_", suffixes = true },
        strings   = {
            { '"""', multiline = true, escape = "\\" },
            { '"', escape = "\\" },
            { "'", escape = "\\", scope = "character" },
        },
        comments  = { line = "//", block = { "/*", "*/" } },
        operators = {
            ">>>=", "<<=", ">>=", ">>>", "->", "::", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&",
            "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^",
            "~", "!", "=", "<", ">", "?", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        declares  = { class = "type", interface = "type", enum = "type", record = "type", package = "namespace" },
        patterns  = {
            { match = [=[@[A-Za-z_][\w.]*]=], scope = "attribute" },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
