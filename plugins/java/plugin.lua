-- Java: keywords, primitive types, upper-case type names, annotations, strings,
-- text blocks, characters, comments and function names at a call or a definition.
-- The words of a module declaration, `record` and `permits` are keywords only
-- where they start such a clause, since they are names elsewhere.

thor.register_language {
    name       = "Java",
    extensions = { ".java" },
    grammar    = thor.lexer {
        keywords  = {
            keyword  = {
                "abstract", "assert", "break", "case", "catch", "class", "continue", "default", "do",
                "else", "enum", "extends", "final", "finally", "for", "if", "implements", "import",
                "instanceof", "interface", "native", "new", "package", "private", "protected", "public",
                "return", "sealed", "static", "strictfp", "super", "switch", "synchronized", "throw",
                "throws", "transient", "try", "var", "volatile", "while", "yield",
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
        declares  = { class = "type", interface = "type", enum = "type", package = "namespace" },
        line_start = {
            { match = [=[(?:(open)\s+)?(module)\s+[\w.]+\s*\{]=], captures = { "keyword", "keyword" }, relex = true },
            { match = [=[(requires)\s+(?:(transitive|static)\s+)?[\w.]+]=], captures = { "keyword", "keyword" }, relex = true },
            { match = [=[(exports|opens)\s+[\w.]+(?:\s+(to)\s)?]=], captures = { "keyword", "keyword" }, relex = true },
            { match = [=[(uses)\s+[\w.]+]=], captures = { "keyword" }, relex = true },
            { match = [=[(provides)\s+[\w.]+\s+(with)\s]=], captures = { "keyword", "keyword" }, relex = true },
        },
        patterns  = {
            { match = [=[@interface\b]=], scope = "keyword" },
            { match = [=[@[A-Za-z_][\w.]*]=], scope = "attribute" },
            { match = [=[@interface\s+([A-Z]\w*)]=], captures = { "type" }, relex = true },
            { match = [=[package\s+([A-Za-z_][\w.]*)]=], captures = { "namespace" }, relex = true },
            { match = [=[(case)\s[^\n]*\s(when)\s]=], captures = { "keyword", "keyword" }, relex = true },
            { match = [=[(record)\s+([A-Z]\w*)\s*[(<]]=], captures = { "keyword", "type" }, relex = true },
            { match = [=[(permits)\s+[A-Z]]=], captures = { "keyword" }, relex = true },
            { match = [=[[A-Z][A-Z0-9_]+\b]=], scope = "constant" },
            { match = [=[[A-Z][A-Za-z0-9_]*\b]=], scope = "type" },
        },
    },
}
