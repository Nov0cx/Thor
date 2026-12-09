-- Odin syntax highlighting and folds from Thor's own Odin parser. Scopes take
-- their default theme roles; only the analyzer's own captures are mapped here.

local t = thor.theme

thor.register_language {
    name       = "Odin",
    extensions = { ".odin" },
    engine     = "odin",
    colors     = {
        -- Named by the analyzer's semantic tokens: nothing in the file, its
        -- imports or the workspace declares the name.
        unresolved = t.muted,
        inactive   = t.muted, -- a `when` branch the build target makes false
        deprecated = t.muted,
    },
}
