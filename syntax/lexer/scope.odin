// Native lexer grammars: a grammar table compiles once and lexes a buffer line
// by line, with one checkpoint per line start, so an edit re-lexes only the
// lines whose state changed.
package lexer

// The fixed set of token scopes. Every language colors through these names.
Scope :: enum u8 {
    None,
    Comment,
    Doc,
    Keyword,
    Type,
    Function,
    String,
    Character,
    Escape,
    Number,
    Constant,
    Operator,
    Punctuation,
    Variable,
    Parameter,
    Property,
    Attribute,
    Preproc,
    Namespace,
    Tag,
    Heading,
    Link,
    Invalid,
}

SCOPE_NAMES := [Scope]string{
    .None = "",
    .Comment = "comment",
    .Doc = "doc",
    .Keyword = "keyword",
    .Type = "type",
    .Function = "function",
    .String = "string",
    .Character = "character",
    .Escape = "escape",
    .Number = "number",
    .Constant = "constant",
    .Operator = "operator",
    .Punctuation = "punctuation",
    .Variable = "variable",
    .Parameter = "parameter",
    .Property = "property",
    .Attribute = "attribute",
    .Preproc = "preproc",
    .Namespace = "namespace",
    .Tag = "tag",
    .Heading = "heading",
    .Link = "link",
    .Invalid = "invalid",
}

// The scope of a name, false for a name outside the set.
scope_from_name :: proc(name: string) -> (Scope, bool) {
    if name == "" {
        return .None, false
    }
    for s in Scope {
        if s != .None && SCOPE_NAMES[s] == name {
            return s, true
        }
    }
    return .None, false
}
