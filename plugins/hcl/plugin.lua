-- HCL and Terraform: block keywords, constants, strings with `${ }` and `%{ }`
-- templates, here-documents, comments, attribute names before `=` and function
-- names at a call.

local TEMPLATE = { { open = "${", close = "}" }, { open = "%{", close = "}" } }

thor.register_language {
    name       = "HCL",
    extensions = { ".tf", ".tfvars", ".hcl" },
    grammar    = thor.lexer {
        ident     = { first = "a-zA-Z_", rest = "a-zA-Z0-9_\\-" },
        keywords  = {
            keyword  = {
                "resource", "data", "variable", "output", "module", "provider", "locals", "terraform",
                "backend", "required_providers", "dynamic", "content", "lifecycle", "provisioner",
                "connection", "moved", "import", "check", "removed", "for", "in", "if", "else", "endif",
                "endfor", "for_each",
            },
            type     = { "string", "number", "bool", "list", "map", "set", "object", "tuple", "any" },
            constant = { "true", "false", "null" },
        },
        numbers   = { hex = true, float = true, exponent = true },
        strings   = { { '"', escape = "\\", interpolate = TEMPLATE } },
        heredoc   = { { start = "<<", strip = "-", interpolate = TEMPLATE } },
        comments  = { line = { "#", "//" }, block = { "/*", "*/" } },
        operators = {
            "=>", "...", "==", "!=", "<=", ">=", "&&", "||", "+", "-", "*", "/", "%", "!", "=", "<", ">",
            "?", ":",
        },
        brackets  = { { "{", "}" }, { "(", ")" }, { "[", "]" } },
        calls     = true,
        patterns  = {
            { match = [=[([A-Za-z_][\w\-]*)\s*=[^=>]]=], captures = { "property" }, lookahead = true },
        },
    },
}
