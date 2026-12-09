package lexer

// The number presets of `numbers = "<name>"`.
number_preset :: proc(name: string) -> (Number_Def, bool) {
    switch name {
    case "c":
        return {hex = true, bin = true, float = true, exponent = true, separator = '\'', suffixes = true}, true
    case "rust", "go":
        return {hex = true, bin = true, oct = true, float = true, exponent = true, separator = '_', suffixes = true}, true
    case "python":
        return {hex = true, bin = true, oct = true, float = true, exponent = true, separator = '_', suffixes = true}, true
    case "odin":
        return {hex = true, bin = true, oct = true, float = true, exponent = true, separator = '_', suffixes = true}, true
    case "lua":
        return {hex = true, float = true, exponent = true}, true
    case "json":
        return {float = true, exponent = true}, true
    }
    return {}, false
}

@(private)
is_hex :: #force_inline proc "contextless"(b: u8) -> bool {
    return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
}

@(private)
digits :: proc(s: string, i: int, sep: u8, hex: bool) -> int {
    j := i
    for j < len(s) {
        b := s[j]
        if (hex ? is_hex(b) : b >= '0' && b <= '9') || (sep != 0 && b == sep && j > i) {
            j += 1
        } else {
            break
        }
    }
    return j
}

// The end of the number that starts at `i`.
@(private)
scan_number :: proc(s: string, i: int, nd: Number_Def, st: ^State) -> int {
    j := i
    if s[j] == '0' && j + 1 < len(s) {
        x        := s[j + 1] | 0x20
        prefixed := false
        if nd.hex && x == 'x' {
            j = digits(s, j + 2, nd.separator, true)
            if nd.float && j < len(s) && s[j] == '.' {
                j = digits(s, j + 1, nd.separator, true)
            }
            if nd.exponent && j < len(s) && (s[j] | 0x20) == 'p' {
                j = exponent(s, j)
            }
            prefixed = true
        } else if nd.bin && x == 'b' {
            j = digits(s, j + 2, nd.separator, false)
            prefixed = true
        } else if nd.oct && x == 'o' {
            j = digits(s, j + 2, nd.separator, false)
            prefixed = true
        }
        if prefixed {
            return suffix(s, j, nd, st)
        }
    }
    j = digits(s, j, nd.separator, false)
    if nd.float && j + 1 < len(s) && s[j] == '.' && s[j + 1] >= '0' && s[j + 1] <= '9' {
        j = digits(s, j + 1, nd.separator, false)
    }
    if nd.exponent && j < len(s) && (s[j] | 0x20) == 'e' {
        j = exponent(s, j)
    }
    return suffix(s, j, nd, st)
}

@(private)
exponent :: proc(s: string, i: int) -> int {
    j := i + 1
    if j < len(s) && (s[j] == '+' || s[j] == '-') {
        j += 1
    }
    if j < len(s) && s[j] >= '0' && s[j] <= '9' {
        return digits(s, j, 0, false)
    }
    return i
}

@(private)
suffix :: proc(s: string, i: int, nd: Number_Def, st: ^State) -> int {
    if !nd.suffixes {
        return i
    }
    j := i
    for j < len(s) && (.Ident_Rest in st.class[s[j]]) {
        j += 1
    }
    return j
}
