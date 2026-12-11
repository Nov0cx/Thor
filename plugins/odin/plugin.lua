-- Odin syntax highlighting and folds from Thor's own Odin parser. Each scope the
-- parser and the analyzer give takes the theme role named here; change a role to
-- recolor that scope in every theme, or the role's color in the theme to recolor
-- it in one theme only.

local t = thor.theme

thor.register_language {
    name       = "Odin",
    extensions = { ".odin" },
    engine     = "odin",
    colors     = {
        comment            = t.comments,
        keyword            = t.keywords,
        type               = t.types,
        ["type.builtin"]   = t.types, -- int, string, rawptr, ...
        ["type.distinct"]  = t.types, -- a distinct type, from the analyzer
        ["function"]       = t.functions,
        string             = t.strings,
        character          = t.strings,
        escape             = t.escapes,
        number             = t.numbers,
        constant           = t.constants,
        ["constant.builtin"] = t.constants, -- nil, true, false, context
        operator           = t.operators,
        punctuation        = t.punctuation,
        variable           = t.variables,
        parameter          = t.parameters,
        property           = t.properties,
        field              = t.properties, -- a struct field, from the analyzer
        attribute          = t.attributes,
        preproc            = t.preprocessor, -- #directives and #+build tags
        namespace          = t.namespaces,
        invalid            = t.error,
        -- Named by the analyzer's semantic tokens: nothing in the file, its
        -- imports or the workspace declares the name.
        unresolved         = t.muted,
        inactive           = t.muted, -- a `when` branch the build target makes false
        deprecated         = t.muted,
    },
}
