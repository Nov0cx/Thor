package lexer

// The plain data form of a grammar table. `compile` copies what it keeps, so a
// definition can live in a temp allocator.
Grammar_Def :: struct {
    name:   string,
    main:   State_Def,
    states: []State_Def, // each has a name; `main` is the first state
}

State_Def :: struct {
    name:             string,
    inherit:          bool, // starts from a copy of the main state's primitives
    ident:            Ident_Def,
    keywords:         []Keyword_Def,
    case_insensitive: bool,
    numbers:          Maybe(Number_Def),
    strings:          []String_Def,
    raw:              []Raw_Def,
    heredoc:          []Heredoc_Def,
    comments:         Comment_Def,
    operators:        []string,
    calls:            Maybe(string), // the byte sequence after a called name, "(" by default
    declares:         []Declare_Def,
    brackets:         [][2]string,
    statement:        []string, // bracket words that count only at the start of a statement
    indent_blocks:    bool,
    line_start:       []Pattern_Def,
    patterns:         []Pattern_Def,
    embed:            string, // a state whose content is another language
    until:            string, // the text that ends an embedded state
    eol:              bool,   // the state ends at the end of its line
}

// Byte classes of an identifier, written as class content: "a-zA-Z_".
Ident_Def :: struct {
    first:   string,
    rest:    string,
    unicode: bool,
}

Keyword_Def :: struct {
    scope: Scope,
    words: []string,
}

Number_Def :: struct {
    hex:       bool,
    bin:       bool,
    oct:       bool, // 0o17
    float:     bool,
    exponent:  bool,
    separator: u8,   // 0 for none
    suffixes:  bool, // a run of identifier bytes after the digits joins the number
}

// Code inside a string. An empty `close` takes the word after `open` as a variable.
Interpolate_Def :: struct {
    open:     string,
    close:    string,
    language: string, // "self" (the default) or another lexer language
    format:   string, // bytes that start a format spec up to `close`, outside brackets: Python `{x:#x}`, shell `${x#y}`
    double:   bool,   // a doubled `open` is text: Python `{{`
    before:   string, // when set, one of these bytes follows `open`: PHP `{$x}`
}

String_Def :: struct {
    open:        string,
    close:       string,   // defaults to `open`
    escape:      string,   // one byte escapes the next character; a longer escape stands alone
    skip:        string,   // one byte that keeps the next character in the string, with no escape token
    escapes:     []string, // sequences that stand alone, checked before `close`; they share their first byte: Nix `''$`
    multiline:   bool,
    nested:      bool,  // the last byte of `open` nests: Ruby `%r{a{2}}`
    continues:   bool,  // a line that ends with `escape` goes on in the next line
    scope:       Scope, // defaults to .String
    interpolate: []Interpolate_Def,
}

// A counted delimiter: `start fill* mid` opens, `close_start fill close_end`
// closes with the same fill. Rust r#"…"#, Lua [==[…]==], C++ R"x(…)x".
Raw_Def :: struct {
    start:       string,
    fill:        string, // class content of a fill byte, "^(" for any byte but "("
    mid:         string,
    close_start: string,
    close_end:   string,
    scope:       Scope,
}

// A tag taken from the opening line ends the span on a later line.
Heredoc_Def :: struct {
    start:       string, // "<<"
    strip:       string, // bytes, one of which after `start` allows an indented end tag
    indent:      bool,   // the end tag may always be indented
    trailing:    bool,   // code may follow the end tag on its line
    tight:       bool,   // the tag follows `start` with no space, so `1 << 40` is an operator
    quotes:      string, // quote bytes around the tag; a quoted tag turns off interpolation; a backslash has no closer
    scope:       Scope,
    interpolate: []Interpolate_Def,
}

Comment_Def :: struct {
    line:   []string,
    doc:    []string, // line comment openers with the doc scope
    block:  [2]string,
    nested: bool,
    word:   bool, // a line comment starts only at the start of a word: shell `a#b` holds none
}

Declare_Def :: struct {
    keyword: string,
    scope:   Scope,
}

// The part of a conditional block a directive starts: `#if`, `#else`, `#endif`.
Branch :: enum u8 {
    None,
    If,
    Else,
    End,
}

Pattern_Def :: struct {
    match:       string,
    scope:       Scope,
    captures:    []Scope,
    push:        string,
    pop:         bool,
    set:         string,
    hook:        int,    // a caller id for a hook, -1 for none
    lookahead:   bool,   // the token ends after the last capture; the rest is lexed again
    relex:       bool,   // the match outside the captures is lexed by the primitives of the state
    not_keyword: int,    // a capture, from 1, whose text must not be a keyword; 0 for none
    open:        bool,   // the first token of the match opens a bracket node: shell `case … in`
    close:       bool,   // the first token of the match closes a bracket node: shell `esac`
    back:        bool,   // only the state changes; the match is lexed again in the new state
    force:       bool,   // the match and its captures keep their scopes where the text is a keyword
    branch:      Branch, // the first token of the match is a conditional compilation mark
}
