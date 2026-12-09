local t = thor.theme

-- INI and config files: full-line `;` or `#` comments, [section] headers, and
-- `key = value` / `key : value` pairs. Values get strings, numbers, booleans and
-- trailing comments.
thor.register_language {
    name       = "INI",
    extensions = { ".ini", ".cfg", ".conf", ".editorconfig", ".gitconfig", ".properties", ".gitmodules" },
    grammar    = thor.lexer {
        ident            = { first = "a-zA-Z_", rest = [[a-zA-Z0-9_.\-]] },
        case_insensitive = true,
        keywords         = {
            constant = { "true", "false", "yes", "no", "on", "off", "none", "null" },
        },
        numbers          = { float = true },
        strings          = { { '"', escape = "\\" }, { "'" } },
        operators        = { "=", ":" },
        line_start       = {
            { match = [=[[;#].*]=], scope = "comment" },
            { match = [=[\[[^\]]*\]]=], scope = "heading" },
            { match = [=[[^=:\s\[;#]([^=:]*[^=:\s])?]=], scope = "property" },
        },
        patterns         = {
            { match = [=[[;#].*]=], scope = "comment" },
            { match = [=[-[0-9]+(\.[0-9]*)?]=], scope = "number" },
            -- A run that holds `;` or `#` past its start is plain text: a comment needs white space before it.
            { match = [=[[^\sA-Za-z0-9_.\-=:;#"'][^\s]*]=] },
            { match = [=[[A-Za-z_][A-Za-z0-9_.\-]*[^\sA-Za-z0-9_.\-=:][^\s]*]=] },
        },
    },
    colors     = { property = t.attributes },
}
