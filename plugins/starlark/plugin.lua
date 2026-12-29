-- Starlark (Bazel BUILD, WORKSPACE and .bzl files): keywords, constants,
-- strings, triple-quoted strings, comments, indentation folds and function names
-- at a call or a definition.

thor.register_language {
    name       = "Starlark",
    extensions = {
        "BUILD", "BUILD.bazel", "WORKSPACE", "WORKSPACE.bazel", ".bzl", ".star", "MODULE.bazel"
    },
    grammar    = thor.lexer {
        keywords      = {
            keyword  = {
                "and", "break", "continue", "def", "elif", "else", "for", "if", "in", "lambda", "load",
                "not", "or", "pass", "return",
            },
            constant = { "True", "False", "None" },
        },
        numbers       = "python",
        strings       = {
            { '"""', escape = "\\", multiline = true },
            { "'''", escape = "\\", multiline = true },
            { '"', escape = "\\" },
            { "'", escape = "\\" },
            { 'r"""', close = '"""', multiline = true },
            { "r'''", close = "'''", multiline = true },
            { 'r"', close = '"' },
            { "r'", close = "'" },
        },
        comments      = { line = "#" },
        operators     = {
            "//=", "**", "//", "<<", ">>", "<=", ">=", "==", "!=", "+=", "-=", "*=", "/=", "%=", "&=", "|=",
            "^=", "+", "-", "*", "/", "%", "&", "|", "^", "~", "=", "<", ">",
        },
        brackets      = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        indent_blocks = true,
        calls         = true,
        declares      = { def = "function" },
        patterns      = {
            { match = [=[([A-Za-z_]\w*)\s*=[^=]]=], captures = { "property" }, lookahead = true },
        },
    },
}
