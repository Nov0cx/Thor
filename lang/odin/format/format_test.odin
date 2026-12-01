// Golden-file-style unit tests exercise individual options; the round-trip
// suite (below) is the broad safety net — every substantial package in this
// repo formats with no meaning change (token-stream equal, ignoring commas
// and semicolons that legitimately come and go with reflow) and is
// idempotent. A failure there is the signal to add a targeted case here.
package odinfmt

import "core:fmt"
import "core:odin/tokenizer"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(test)
test_refuses_syntax_error :: proc(t: ^testing.T) {
    _, ok := format("package p\nfoo :: proc( {\n", default_options())
    testing.expect(t, !ok, "a syntax error must refuse, never guess")
}

@(test)
test_idempotent_default :: proc(t: ^testing.T) {
    src     := "package p\nFoo::struct{x:int,y:int}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    out2, ok2 := format(out, default_options())
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, out)
}

@(test)
test_brace_style_allman :: proc(t: ^testing.T) {
    opts := default_options()
    opts.brace_style = .Allman
    src     := "package p\nf :: proc() {\n\treturn\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "proc()\n{"), out)
}

// Allman puts the brace of a switch and of every type body on its own line,
// keeps an empty body on the line, and formats its own output the same.
@(test)
test_brace_style_allman_bodies :: proc(t: ^testing.T) {
    opts := default_options()
    opts.brace_style = .Allman
    src     := "package p\nS :: struct {\n\tx: int,\n}\nE :: enum u8 {\n\tA,\n}\nU :: union #no_nil {\n\tint,\n}\nB :: bit_field u8 {\n\ta: u8 | 4,\n}\nN :: struct {}\nf :: proc(x: int) {\n\tswitch x {\n\tcase 1:\n\t}\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    for want in ([]string{"struct\n{", "enum u8\n{", "union #no_nil\n{", "bit_field u8\n{", "switch x\n\t{", "N :: struct {}"}) {
        testing.expectf(t, strings.contains(out, want), "missing %q in:\n%s", want, out)
    }
    again, again_ok := format(out, opts)
    defer delete(again)
    testing.expect(t, again_ok, "Allman output does not parse")
    testing.expect_value(t, again, out)

    // K&R breaks a procedure body only.
    opts.brace_style = .K_And_R
    kr, kr_ok := format(src, opts)
    defer delete(kr)
    testing.expect(t, kr_ok)
    testing.expect(t, strings.contains(kr, "struct {") && strings.contains(kr, "switch x {"), kr)
    testing.expect(t, strings.contains(kr, "proc(x: int)\n{"), kr)
}

// A nameless `for in` and `switch in` print one space and, under Allman, parse again.
@(test)
test_nameless_in_loops :: proc(t: ^testing.T) {
    opts := default_options()
    opts.brace_style = .Allman
    src     := "package p\nf :: proc(x: []int, u: union {int}) {\n\tfor in x {\n\t\tg()\n\t}\n\tswitch in u {\n\tcase int:\n\t}\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expectf(t, strings.contains(out, "for in x\n\t{") && strings.contains(out, "switch in u\n\t{"), "got:\n%s", out)
    again, again_ok := format(out, opts)
    defer delete(again)
    testing.expect(t, again_ok, "Allman output does not parse")
    testing.expect_value(t, again, out)
}

@(test)
test_tabs_false_uses_spaces :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    opts.spaces = 2
    src     := "package p\nFoo :: struct {\n\tx: int,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\n  x: int,"), out)
}

@(test)
test_spaces_around_colons :: proc(t: ^testing.T) {
    opts := default_options()
    opts.spaces_around_colons = true
    src     := "package p\nx: int = 1\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "x : int = 1"), out)
}

@(test)
test_align_struct_fields :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx:      int,"), out)
    testing.expect(t, strings.contains(out, "\tlonger: string,"), out)
}

@(test)
test_align_struct_fields_off :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_struct_fields = false
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx: int,"), out)
}

@(test)
test_align_run_breaks_on_blank_line :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n\n\ta: int,\n\tbb: string,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx:      int,"), out)
    testing.expect(t, strings.contains(out, "\ta:  int,"), out)
}

@(test)
test_align_run_spans_own_line_comment :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n\t// note\n\ta: int,\n\tbb: string,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx:      int,"), out)
    testing.expect(t, strings.contains(out, "\t// note\n\ta:      int,"), out)
}

@(test)
test_align_run_breaks_on_blank_line_after_comment :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n\t// note\n\n\ta: int,\n\tbb: string,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx:      int,"), out)
    testing.expect(t, strings.contains(out, "\ta:  int,"), out)
}

@(test)
test_align_constants_and_enum_span_comment :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_constant_definitions = true
    src     := "package p\nA :: 1\n// note\nLONGER :: 2\nE :: enum {\n\ta = 1,\n\t// note\n\tlonger = 2,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A      :: 1\n// note\nLONGER :: 2"), out)
    testing.expect(t, strings.contains(out, "\ta      = 1,\n\t// note\n\tlonger = 2,"), out)
}

@(test)
test_align_run_keeps_trailing_comment :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int, // why\n\tlonger: string,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx:      int, // why"), out)
    testing.expect(t, strings.contains(out, "\tlonger: string,"), out)
}

@(test)
test_align_fields_spaces_around_colons :: proc(t: ^testing.T) {
    opts := default_options()
    opts.spaces_around_colons = true
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tlonger: string,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tx      : int,"), out)
    testing.expect(t, strings.contains(out, "\tlonger : string,"), out)
}

@(test)
test_align_fields_using_prefix_in_cell :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tusing base: Bar,\n\tx: int,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tusing base: Bar,"), out)
    testing.expect(t, strings.contains(out, "\tx:          int,"), out)
}

@(test)
test_align_fields_multiline_type_not_padded :: proc(t: ^testing.T) {
    src     := "package p\nFoo :: struct {\n\tx: int,\n\tinner: struct {\n\t\ta: int,\n\t\tbb: int,\n\t},\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, assert_no_trailing_whitespace(t, "<inline>", out), out)
}

@(test)
test_align_struct_values_comp_lit :: proc(t: ^testing.T) {
    opts := default_options()
    opts.exp_multiline_composite_literals = true
    src     := "package p\nv := Foo{\n\ta = 1,\n\tlonger = 2,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\ta      = 1,"), out)
    testing.expect(t, strings.contains(out, "\tlonger = 2,"), out)
}

@(test)
test_align_struct_values_off :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_struct_values = false
    src     := "package p\nE :: enum {\n\tA = 1,\n\tLong = 2,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tA = 1,"), out)
}

@(test)
test_align_values_break_on_bare_member :: proc(t: ^testing.T) {
    src     := "package p\nE :: enum {\n\tA = 1,\n\tBare,\n\tCcc = 2,\n\tDddd = 3,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tA = 1,"), out)
    testing.expect(t, strings.contains(out, "\tCcc  = 2,"), out)
    testing.expect(t, assert_no_trailing_whitespace(t, "<inline>", out), out)
}

@(test)
test_align_enum_values :: proc(t: ^testing.T) {
    src     := "package p\nE :: enum {\n\tA = 1,\n\tLong = 2,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tA    = 1,"), out)
    testing.expect(t, strings.contains(out, "\tLong = 2,"), out)
}

@(test)
test_align_bit_field :: proc(t: ^testing.T) {
    src     := "package p\nB :: bit_field u32 {\n\ta: int | 3,\n\tlonger: uint | 4,\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\ta:      int  | 3,"), out)
    testing.expect(t, strings.contains(out, "\tlonger: uint | 4,"), out)
}

@(test)
test_align_constant_definitions :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_constant_definitions = true
    src     := "package p\nA :: 1\nLONGER :: 2\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A      :: 1"), out)
    testing.expect(t, strings.contains(out, "LONGER :: 2"), out)
}

@(test)
test_align_constant_definitions_off :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_constant_definitions = false
    src     := "package p\nA :: 1\nLONGER :: 2\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A :: 1"), out)
}

@(test)
test_align_struct_declarations :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_struct_declarations = true
    src     := "package p\nA :: struct {}\nLonger :: enum {}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A      :: struct {}"), out)
    testing.expect(t, strings.contains(out, "Longer :: enum {}"), out)
}

@(test)
test_align_decl_runs_do_not_mix_kinds :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_constant_definitions = true
    opts.align_struct_declarations = true
    src     := "package p\nMAX :: 64\nFoo :: struct {}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "MAX :: 64"), out)
    testing.expect(t, strings.contains(out, "Foo :: struct {}"), out)
}

@(test)
test_sort_imports :: proc(t: ^testing.T) {
    src     := "package p\n\nimport \"core:strings\"\nimport \"core:fmt\"\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:fmt\"\nimport \"core:strings\""), out)
}

@(test)
test_sort_imports_off :: proc(t: ^testing.T) {
    opts := default_options()
    opts.sort_imports = false
    src     := "package p\n\nimport \"core:strings\"\nimport \"core:fmt\"\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:strings\"\nimport \"core:fmt\""), out)
}

@(test)
test_sort_imports_ranks_collections_first :: proc(t: ^testing.T) {
    src     := "package p\n\nimport \"core:fmt\"\nimport \"../msvc\"\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:fmt\"\nimport \"../msvc\""), out)
}

@(test)
test_sort_imports_comment_pins_run :: proc(t: ^testing.T) {
    src     := "package p\n\nimport \"core:strings\"\n// keep\nimport \"core:fmt\"\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:strings\"\n// keep\nimport \"core:fmt\""), out)
}

@(test)
test_sort_imports_blank_line_splits_runs :: proc(t: ^testing.T) {
    src     := "package p\n\nimport \"core:strings\"\nimport \"core:fmt\"\n\nimport \"core:os\"\nimport \"core:mem\"\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:fmt\"\nimport \"core:strings\""), out)
    testing.expect(t, strings.contains(out, "import \"core:mem\"\nimport \"core:os\""), out)
}

@(test)
test_sort_imports_keeps_binding_name :: proc(t: ^testing.T) {
    src     := "package p\n\nimport \"core:strings\"\nimport rl \"vendor:raylib\"\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "import \"core:strings\"\nimport rl \"vendor:raylib\""), out)
}

@(test)
test_space_single_line_blocks :: proc(t: ^testing.T) {
    opts := default_options()
    opts.space_single_line_blocks = true
    src     := "package p\nf :: proc() { return }\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "proc() { return }"), out)
    out2, ok2 := format(out, opts)
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, out)
}

@(test)
test_space_single_line_blocks_off :: proc(t: ^testing.T) {
    src     := "package p\nf :: proc() { return }\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "proc() {\n\treturn\n}"), out)
}

@(test)
test_space_single_line_blocks_multiline_untouched :: proc(t: ^testing.T) {
    opts := default_options()
    opts.space_single_line_blocks = true
    src     := "package p\nf :: proc() {\n\treturn\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "proc() {\n\treturn\n}"), out)
}

@(test)
test_space_single_line_blocks_comment_untouched :: proc(t: ^testing.T) {
    opts := default_options()
    opts.space_single_line_blocks = true
    src     := "package p\nf :: proc() { return /* x */ }\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, !strings.contains(out, "{ return"), out)
}

@(test)
test_character_width_wraps_call :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 20
    src     := "package p\nf :: proc() {\n\tlongish_call(alpha, beta, gamma)\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "longish_call(\n"), out)
    testing.expect(t, strings.contains(out, "gamma,\n"), out) // trailing comma when broken
}

@(test)
test_character_width_hugs_when_it_fits :: proc(t: ^testing.T) {
    src     := "package p\nf :: proc() {\n\tg(a, b)\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "g(a, b)"), out)
}

@(test)
test_character_width_proc_lit_arg_hugs :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 20
    src     := "package p\nf :: proc() {\n\tg(a, proc() {\n\t\treturn\n\t})\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "g(a, proc() {"), out)
}

@(test)
test_character_width_wraps_proc_params :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 24
    src     := "package p\nf :: proc(alpha: int, beta: string, gamma: bool) {\n\treturn\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "proc(\n"), out)
    testing.expect(t, strings.contains(out, "\tgamma: bool,\n"), out)
}

@(test)
test_character_width_wraps_comp_lit :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 20
    src     := "package p\nv := Foo{alpha, beta, gamma}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "Foo{\n"), out)
    testing.expect(t, strings.contains(out, "gamma,\n"), out)
}

@(test)
test_character_width_wraps_binary_chain :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 30
    src     := "package p\nf :: proc() {\n\tif alpha_one && beta_two && gamma_three {\n\t}\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "if alpha_one &&\n\t\tbeta_two &&\n\t\tgamma_three {"), out)
}

@(test)
test_format_window_prints_only_overlapping_decls :: proc(t: ^testing.T) {
    src     := "package p\n\na :: proc(){x:=1}\n\n// keep\nb :: proc(){y:=2}\n"
    lo      := strings.index(src, "b ::")
    out, ok := format_window(src, lo, lo + 3, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "a :: proc(){x:=1}\n"), out) // outside the window, as written
    testing.expect(t, strings.contains(out, "// keep\nb :: proc() {\n\ty := 2\n}\n"), out)

    whole, wok := format(src, default_options())
    defer delete(whole)
    testing.expect(t, wok)
    testing.expect(t, strings.contains(whole, "b :: proc() {\n\ty := 2\n}\n"), whole)
}

@(test)
test_format_window_widens_to_alignment_run :: proc(t: ^testing.T) {
    opts := default_options()
    opts.align_constant_definitions = true
    src     := "package p\n\nA::1\nLONGER::2\n"
    lo      := strings.index(src, "A::")
    out, ok := format_window(src, lo, lo + 1, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A      :: 1\nLONGER :: 2\n"), out)
}

@(test)
test_character_width_wraps_case_list_at_commas :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 40
    src     := "package p\nf :: proc() {\n\tswitch {\n\tcase alpha in set, beta in set, gamma in set:\n\t\treturn\n\t}\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "case alpha in set,\n\t\tbeta in set,\n\t\tgamma in set:"), out)
    testing.expect(t, strings.contains(out, "switch {\n\tcase"), out) // no blank line after a tagless switch
}

// A case label sits at the level of its switch; indent_cases moves it one level in.
@(test)
test_case_indentation :: proc(t: ^testing.T) {
    src     := "package p\nf :: proc(x: int) {\n\tswitch x {\n\tcase 1:\n\t\tg()\n\t}\n}\n"
    opts    := default_options()
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "\tswitch x {\n\tcase 1:\n\t\tg()\n\t}"), out)
    opts.indent_cases = true
    out2, ok2 := format(src, opts)
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect(t, strings.contains(out2, "\tswitch x {\n\t\tcase 1:\n\t\t\tg()\n\t}"), out2)
    out3, ok3 := format(out2, opts)
    defer delete(out3)
    testing.expect(t, ok3 && out3 == out2, out3)
}

// inline_single_stmt_case keeps a body on its own line when a comment comes before it.
@(test)
test_inline_case_keeps_comments :: proc(t: ^testing.T) {
    src  := "package p\nf :: proc(x: int) {\n\tswitch x {\n\tcase 1: // a\n\t\treturn\n\tcase 2:\n\t\t// b\n\t\tg()\n\tcase 3:\n\t\tg() // c\n\t}\n}\n"
    opts := default_options()
    opts.inline_single_stmt_case = true
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "case 1: // a\n\t\treturn\n"), out)
    testing.expect(t, strings.contains(out, "case 2:\n\t\t// b\n\t\tg()\n"), out)
    testing.expect(t, strings.contains(out, "case 3: g() // c\n"), out)
}

// A for header without a post statement has one space before its body.
@(test)
test_for_without_post :: proc(t: ^testing.T) {
    src     := "package p\nf :: proc() {\n\tfor i := 0; i < 3; {\n\t\ti += 1\n\t}\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "for i := 0; i < 3; {"), out)
}

@(test)
test_binary_chain_stays_flat_when_it_fits :: proc(t: ^testing.T) {
    src     := "package p\nf :: proc() {\n\tx := a + b + c\n}\n"
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "x := a + b + c\n"), out)
}

@(test)
test_character_width_wraps_result_list :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 40
    src     := "package p\nf :: proc() -> (alpha: int, beta: string, gamma: bool) {\n\treturn\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "-> (\n"), out)
    testing.expect(t, strings.contains(out, "\tgamma: bool,\n) {"), out)
}

@(test)
test_comp_lit_group_off_under_exp_multiline :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 20
    opts.exp_multiline_composite_literals = true
    src     := "package p\nv := Foo{alpha, beta, gamma}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "Foo{alpha, beta, gamma}"), out)
    out2, ok2 := format(out, opts)
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, out)
}

@(test)
test_character_width_zero :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 0
    src     := "package p\nf :: proc() {\n\tg(a, b)\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "g(a, b)"), out)
}

@(test)
test_asm_template_round_trip :: proc(t: ^testing.T) {
    src     := `package p

f :: proc() -> int {
	g := asm(a: int, b: int) -> (int) [x: int = %rax, y -> x, #volatile, #clobber %rcx] {
		mov %rax, [%rsp + 0x8]
		lea %r10, [%rsp + %rcx*8 - 0x10]
		mov [%gs:0x10]:u8, 0x0
		test %flags.z
		push {%r0..=%r7}
		pop {%r0, %r1}
		jnb .end
	.loop:
		jnz .loop
	.end:
		#align 16
		ret
	}(1, 2)
	return g
}
`
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok, out)
    before := token_stream(src)
    defer delete(before)
    after := token_stream(out)
    defer delete(after)
    if len(before) != len(after) {
        fmt.println("ASM TOKEN COUNT MISMATCH: before:", len(before), "after:", len(after), "\n", out)
        testing.fail(t)
        return
    }
    for i in 0 ..< len(before) {
        if before[i].kind != after[i].kind || before[i].text != after[i].text {
            fmt.println("ASM TOKEN MISMATCH at", i, "before:", before[i], "after:", after[i], "\n", out)
            testing.fail(t)
            return
        }
    }
    out2, ok2 := format(out, default_options())
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, out)
}

@(test)
test_asm_template_newlines_and_selector :: proc(t: ^testing.T) {
    src     := `package p

wrapped :: asm(x: u64) -> (result: u64)
[
	x -> result = %rax,
]
{
	inc result
}

call_c :: asm() [#clobber %rax, #volatile, #align_stack] {
	call libc.rand
}
`
    out, ok := format(src, default_options())
    defer delete(out)
    if !testing.expect(t, ok, out) {
        return
    }
    testing.expect(t, strings.contains(out, "call libc.rand"), out)
    testing.expect(t, strings.contains(out, "inc result"), out)
    out2, ok2 := format(out, default_options())
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, out)
}

@(test)
test_asm_body_keeps_comments :: proc(t: ^testing.T) {
    src     := `package p

f :: proc() {
	asm() {
		// touch the guard page
		mov %rax, 0x1 // the first one
		ret
	}()
}
`
    out, ok := format(src, default_options())
    defer delete(out)
    testing.expect(t, ok, out)
    testing.expect(t, strings.contains(out, "// touch the guard page"), out)
    testing.expect(t, strings.contains(out, "mov %rax, 0x1"), out)
    testing.expect(t, strings.contains(out, "// the first one"), out)
}

// A comment and the number of tokens of meaning before it.
@(private)
Comment_Anchor :: struct {
    text:   string,
    tokens: int,
}

@(private)
comment_anchors :: proc(src: string) -> [dynamic]Comment_Anchor {
    t: tokenizer.Tokenizer
    tokenizer.init(&t, src, "<probe>")
    out: [dynamic]Comment_Anchor
    tokens := 0
    for {
        tok := tokenizer.scan(&t)
        #partial switch tok.kind {
        case .EOF:
            return out
        case .Comment:
            append(&out, Comment_Anchor{strings.trim_right_space(tok.text), tokens})
        case .Semicolon, .Comma:
        case:
            tokens += 1
        }
    }
}

@(private)
token_stream :: proc(src: string) -> [dynamic]tokenizer.Token {
    t: tokenizer.Tokenizer
    tokenizer.init(&t, src, "<probe>")
    t.flags += {.Insert_Semicolon}
    out: [dynamic]tokenizer.Token
    for {
        tok := tokenizer.scan(&t)
        #partial switch tok.kind {
        case .Comment:
            continue
        case .Semicolon:
            continue // Optional_Semicolons noise, or a real ';' the formatter splits onto its own line — neither is a meaning change
        case .Comma:
            continue // a trailing comma before ) or } comes and goes with line-wrapping (the printer wraps long lists) — not a meaning change
        }
        append(&out, tok)
        if tok.kind == .EOF {
            break
        }
    }
    return out
}

// Alignment is whitespace, so the token stream cannot see it at all: a cell
// padded on the wrong line, or a run that pads a member with nothing after it,
// is token-identical and visibly broken. Nothing this printer emits ever
// legitimately ends a line with a space or a tab.
@(private)
assert_no_trailing_whitespace :: proc(t: ^testing.T, path, out: string) -> bool {
    rest := out
    for line_no := 1; ; line_no += 1 {
        line := rest
        if cut := strings.index_byte(rest, '\n'); cut >= 0 {
            line = rest[:cut]
            rest = rest[cut + 1:]
        } else {
            rest = ""
        }
        if len(line) > 0 {
            if last := line[len(line) - 1]; last == ' ' || last == '\t' {
                fmt.println("TRAILING WHITESPACE:", path, "line", line_no, ":", line)
                testing.fail(t)
                return false
            }
        }
        if len(rest) == 0 {
            break
        }
    }
    return true
}

@(private)
assert_round_trip :: proc(t: ^testing.T, path: string) {
    src, err := os.read_entire_file_from_path(path, context.allocator)
    if err != nil {
        fmt.println("skip (unreadable):", path)
        return
    }
    defer delete(src)
    source   := string(src)
    // The token-stream comparison is order-sensitive and sort_imports is
    // exactly a reordering, so meaning is checked with sorting off; the
    // defaults then get the two checks that survive a reorder (below).
    unsorted := default_options()
    unsorted.sort_imports = false
    out, fok := format(source, unsorted)
    defer delete(out)
    _ = os.write_entire_file("bin/test/last_out.odin.txt", transmute([]u8)out)
    if !fok {
        fmt.println("FORMAT FAILED (syntax error):", path)
        testing.fail(t)
        return
    }
    if !assert_no_trailing_whitespace(t, path, out) {
        return
    }

    // A comment stays between the same two tokens.
    comments_before := comment_anchors(source)
    defer delete(comments_before)
    comments_after := comment_anchors(out)
    defer delete(comments_after)
    for c, i in comments_before {
        if i >= len(comments_after) || comments_after[i] != c {
            got := i < len(comments_after) ? comments_after[i] : Comment_Anchor{}
            fmt.println("COMMENT MOVED:", path, "want", c, "got", got)
            testing.fail(t)
            return
        }
    }

    before := token_stream(source)
    defer delete(before)
    after := token_stream(out)
    defer delete(after)
    if len(before) != len(after) {
        fmt.println("TOKEN COUNT MISMATCH:", path, "before:", len(before), "after:", len(after))
        n        := min(len(before), len(after))
        diverged := false
        for i in 0 ..< n {
            if before[i].kind != after[i].kind || before[i].text != after[i].text {
                fmt.println("  first diff at token", i, "before:", before[i], "after:", after[i])
                diverged = true
                break
            }
        }
        if !diverged {
            fmt.println("  all", n, "common tokens matched; extra/missing tail. Last few before shared boundary:")
            lo := max(0, n - 5)
            for i in lo ..< n {
                fmt.println("   before[", i, "]=", before[i])
            }
            fmt.println("  tail of the longer side:")
            if len(before) > len(after) {
                for i in n ..< len(before) {
                    fmt.println("   before[", i, "]=", before[i])
                }
            } else {
                for i in n ..< len(after) {
                    fmt.println("   after[", i, "]=", after[i])
                }
            }
        }
        testing.fail(t)
        return
    }
    for i in 0 ..< len(before) {
        if before[i].kind != after[i].kind || before[i].text != after[i].text {
            fmt.println("TOKEN MISMATCH:", path, "at", i, "before:", before[i], "after:", after[i])
            testing.fail(t)
            return
        }
    }

    out2, fok2 := format(out, unsorted)
    defer delete(out2)
    if !fok2 {
        fmt.println("NOT IDEMPOTENT (second format failed):", path)
        testing.fail(t)
        return
    }
    if out2 != out {
        fmt.println("NOT IDEMPOTENT:", path)
        _ = os.write_entire_file("bin/test/idem_1.odin.txt", transmute([]u8)out)
        _ = os.write_entire_file("bin/test/idem_2.odin.txt", transmute([]u8)out2)
        testing.fail(t)
        return
    }

    if !assert_sorted_round_trip(t, path, source) {
        return
    }
    fmt.println("OK", path, len(before), "tokens")
}

// The default options, sorting included: still parses, still converges, and no
// token was dropped or duplicated. A multiset compare is the strongest check
// that survives a reorder, and reordering is the only thing sort_imports does.
@(private)
assert_sorted_round_trip :: proc(t: ^testing.T, path, source: string) -> bool {
    sorted, ok := format(source, default_options())
    defer delete(sorted)
    if !ok {
        fmt.println("FORMAT FAILED (sorted):", path)
        testing.fail(t)
        return false
    }
    if !assert_no_trailing_whitespace(t, path, sorted) {
        return false
    }

    again, ok2 := format(sorted, default_options())
    defer delete(again)
    if !ok2 || again != sorted {
        fmt.println("NOT IDEMPOTENT (sorted):", path)
        _ = os.write_entire_file("bin/test/idem_1.odin.txt", transmute([]u8)sorted)
        _ = os.write_entire_file("bin/test/idem_2.odin.txt", transmute([]u8)again)
        testing.fail(t)
        return false
    }

    before := token_stream(source)
    defer delete(before)
    after := token_stream(sorted)
    defer delete(after)
    if len(before) != len(after) {
        fmt.println("TOKEN COUNT MISMATCH (sorted):", path, len(before), "vs", len(after))
        testing.fail(t)
        return false
    }
    slice.sort_by(before[:], token_less)
    slice.sort_by(after[:], token_less)
    for i in 0 ..< len(before) {
        if before[i].kind != after[i].kind || before[i].text != after[i].text {
            fmt.println("TOKEN MULTISET MISMATCH (sorted):", path, "at", i, before[i], after[i])
            testing.fail(t)
            return false
        }
    }
    return true
}

@(private)
token_less :: proc(a, b: tokenizer.Token) -> bool {
    if a.kind != b.kind {
        return a.kind < b.kind
    }
    return a.text < b.text
}

@(test)
test_round_trip_real_files :: proc(t: ^testing.T) {
    paths := []string{
        "lang/lang.odin",
        "lang/feature.odin",
        "lang/source.odin",
        "lang/odin/config.odin",
        "lang/odin/engine.odin",
        "lang/odin/resolve.odin",
        "lang/odin/actions.odin",
        "lang/odin/completion.odin",
        "lang/odin/container.odin",
        "lang/odin/using.odin",
        "lang/odin/typeref.odin",
        "lang/odin/infer.odin",
        "lang/odin/decl.odin",
        "lang/odin/index.odin",
        "lang/odin/symbols.odin",
        "lang/odin/semantic.odin",
        "lang/odin/check.odin",
        "lang/odin/packagedoc.odin",
        "lang/odin/builtins.odin",
        "lang/odin/path_windows.odin",
        "lang/odin/path_posix.odin",
        "lang/lsp/config.odin",
        "lang/lsp/requests.odin",
        "lang/lsp/decode.odin",
        "lang/lsp/server.odin",
        "lang/lsp/position.odin",
        "lang/lsp/capability.odin",
        "textedit/ops.odin",
        "textedit/textedit.odin",
        "piecetable/piecetable.odin",
        "thor/files.odin",
        "thor/lang_host.odin",
        "thor/thor.odin",
        "thor/commands.odin",
        "thor/actions.odin",
        "thor/build.odin",
        "thor/git.odin",
        "thor/codeactions.odin",
        "thor/windows.odin",
        "thor/settings_ui.odin",
        "thor/terminal.odin",
        "thor/menus.odin",
        "widgets/editor.odin",
        "widgets/console.odin",
        "widgets/command_palette.odin",
        "ui/context.odin",
        "ui/text.odin",
        "ui/shape.odin",
        "watch/poll.odin",
        "watch/scan.odin",
        "watch/watch_windows.odin",
        "watch/watch_posix.odin",
        "shell/shell_windows.odin",
        "shell/shell_posix.odin",
        "shell/session_windows.odin",
        "shell/child_windows.odin",
        "shell/profile_windows.odin",
        "setting/setting.odin",
        "syntax/syntax.odin",
        "treecache/treecache.odin",
        "plugin/plugin.odin",
        "plugin/sandbox.odin",
        "plugin/view.odin",
        "msvc/msvc.odin",
        "build.odin",
    }
    for p in paths {
        assert_round_trip(t, p)
    }
}

// Formats `src`, expects `want` in the result, and expects the result to
// format to itself, which also proves it still parses.
@(private = "file")
expect_keeps :: proc(t: ^testing.T, src, want: string, loc := #caller_location) {
    out, ok := format(src, default_options())
    defer delete(out)
    if !testing.expectf(t, ok, "format refused:\n%s", src, loc = loc) {
        return
    }
    testing.expectf(t, strings.contains(out, want), "expected %q in:\n%s", want, out, loc = loc)
    out2, ok2 := format(out, default_options())
    defer delete(out2)
    testing.expectf(t, ok2, "the result no longer parses:\n%s", out, loc = loc)
    testing.expect_value(t, out2, out, loc = loc)
}

@(test)
test_maybe_assertion_keeps_question :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: proc(m: Maybe(int)) {\n\tv := m.?\n\tw := m.(int)\n}\n", "v := m.?\n")
    expect_keeps(t, "package p\nf :: proc(m: Maybe(int)) {\n\tw := m.(int)\n}\n", "w := m.(int)\n")
}

@(test)
test_repeated_unary_keeps_space :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: proc(x: int) {\n\ta := - -x\n}\n", "a := - -x\n")
    expect_keeps(t, "package p\nf :: proc(x: int) {\n\ta := + +x\n}\n", "a := + +x\n")
    expect_keeps(t, "package p\nf :: proc(x: bool) {\n\ta := !!x\n}\n", "a := !!x\n")
    expect_keeps(t, "package p\nf :: proc(x: int) {\n\ta := -+x\n}\n", "a := -+x\n")
}

@(test)
test_proc_literal_keeps_inlining :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: #force_inline proc(c: u8) -> u8 {\n\treturn c\n}\n", "f :: #force_inline proc(c: u8) -> u8 {")
    expect_keeps(t, "package p\nf :: #force_no_inline proc() {\n}\n", "f :: #force_no_inline proc() {")

    data, err := os.read_entire_file("search/search.odin", context.allocator)
    if !testing.expect(t, err == nil, "search/search.odin did not read") {
        return
    }
    defer delete(data)
    out, ok := format(string(data), default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "fold :: #force_inline proc("), "search.odin lost its #force_inline")
}

@(test)
test_check_directives_kept :: proc(t: ^testing.T) {
    head :: "package p\nf :: proc(a: []int, v: any) {\n"
    expect_keeps(t, head + "\t#no_bounds_check x := a[0]\n}\n", "\t#no_bounds_check x := a[0]\n")
    expect_keeps(t, head + "\t#bounds_check {\n\t\ty := a[1]\n\t}\n}\n", "\t#bounds_check {\n")
    expect_keeps(t, head + "\t#no_bounds_check for i in a {\n\t\t_ = i\n\t}\n}\n", "\t#no_bounds_check for i in a {\n")
    expect_keeps(t, head + "\t#type_assert w := v.(int)\n}\n", "\t#type_assert w := v.(int)\n")
    expect_keeps(t, head + "\t#no_type_assert w := v.(int)\n}\n", "\t#no_type_assert w := v.(int)\n")
    expect_keeps(t, head + "\tq := #no_bounds_check a[2] + 1\n}\n", "\tq := #no_bounds_check a[2] + 1\n")
    expect_keeps(t, head + "\t#no_bounds_check #no_type_assert u := a[3]\n}\n", "\t#no_bounds_check #no_type_assert u := a[3]\n")
}

@(test)
test_bare_block_has_no_leading_space :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: proc() {\n\t{\n\t\tz := 1\n\t}\n}\n", "\n\t{\n\t\tz := 1\n\t}\n")
    expect_keeps(t, "package p\nf :: proc() {\n\tblk: {\n\t\tbreak blk\n\t}\n}\n", "\n\tblk: {\n")
    expect_keeps(t, "package p\nf :: proc() {\n\tdefer {\n\t\tz := 1\n\t}\n}\n", "\n\tdefer {\n")
}

// A block comment over several lines adds no blank line after it.
@(test)
test_multi_line_block_comment_keeps_its_gap :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: proc() {\n\ta := 1\n\t/* one\n\t   two */\n\tb := 2\n}\n", "\ta := 1\n\t/* one\n\t   two */\n\tb := 2\n")
    expect_keeps(t, "package p\n/*\nhead\n*/\nX :: 1\n", "*/\nX :: 1\n")
    expect_keeps(t, "package p\nX :: 1 /* a\nb */\nY :: 2\n", "b */\nY :: 2\n")
}

@(test)
test_stacked_attributes_keep_their_order :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\n@(private)\n@(require_results)\nf :: proc() -> int {\n\treturn 1\n}\n", "@(private)\n@(require_results)\nf ::")
}

// A declaration the printer joins onto one line gives the same comment column in both passes.
@(test)
test_comment_column_after_join_is_stable :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nA :: 1 // one\nLONGER :: f(\n\t2) // two\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect_value(t, out, "package p\nA      :: 1    // one\nLONGER :: f(2) // two\n")
    again, again_ok := format(out, opts)
    defer delete(again)
    testing.expect(t, again_ok)
    testing.expect_value(t, again, out)

    fields          := "package p\nS :: struct {\n\ta: int, // one\n\tlonger: [\n\t\t2]int, // two\n}\n"
    first, first_ok := format(fields, opts)
    defer delete(first)
    testing.expect(t, first_ok)
    second, second_ok := format(first, opts)
    defer delete(second)
    testing.expect(t, second_ok)
    testing.expect_value(t, second, first)

    // A declaration that stays over several lines keeps its comment where it is.
    kept    := "package p\nA :: 1 // one\nS :: struct {\n    x: int,\n} // two\n"
    k, k_ok := format(kept, opts)
    defer delete(k)
    testing.expect(t, k_ok)
    testing.expect_value(t, k, kept)
}

// A comment between an attribute and its declaration stays there, not in the parameter list.
@(test)
test_comment_after_attribute_keeps_its_place :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\n@(private)\n// doc\nfoo :: proc(x: int) {}\n", "@(private)\n// doc\nfoo :: proc(x: int)")
    expect_keeps(t, "package p\n@(private) // why\nfoo :: proc(x: int) {}\n", "@(private) // why\nfoo :: proc(x: int)")
    expect_keeps(
        t,
        "package p\n@(private)\n// one\n@(require_results)\n// two\nf :: proc() -> int {\n\treturn 1\n}\n",
        "@(private)\n// one\n@(require_results)\n// two\nf ::",
    )
    expect_keeps(t, "package p\nf :: proc() {\n\t@(static)\n\t// count\n\tn: int\n}\n", "@(static)\n\t// count\n\tn: int")
}

@(test)
test_comment_before_first_member_keeps_its_line :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nFoo :: struct {\n\t// first\n\tx: int,\n}\n", "struct {\n\t// first\n\tx: int,")
    expect_keeps(t, "package p\nFoo :: struct { // note\n\tx: int,\n}\n", "struct { // note\n\tx: int,")
    expect_keeps(t, "package p\nE :: enum u8 {\n\t// first\n\tX,\n}\n", "enum u8 {\n\t// first\n\tX,")
    expect_keeps(t, "package p\nE :: enum { // note\n\tX,\n}\n", "enum { // note\n\tX,")
    expect_keeps(t, "package p\nU :: union {\n\t// first\n\tint,\n}\n", "union {\n\t// first\n\tint,")
    expect_keeps(t, "package p\nB :: bit_field u8 {\n\t// first\n\tx: u8 | 4,\n}\n", "bit_field u8 {\n\t// first\n\tx: u8 | 4,")
}

@(test)
test_header_comment_stays_above_tags :: proc(t: ^testing.T) {
    expect_keeps(t, "// Header\n\n#+build windows\npackage p\n", "// Header\n\n#+build windows\npackage p\n")
    expect_keeps(t, "#+build windows\n// Doc\npackage p\n", "#+build windows\n// Doc\npackage p\n")
}

@(test)
test_byte_order_mark_is_kept :: proc(t: ^testing.T) {
    out, ok := format("\xef\xbb\xbfpackage p\n", default_options())
    defer delete(out)
    testing.expect(t, ok)
    testing.expect_value(t, out, "\xef\xbb\xbfpackage p\n")
}

// A window that holds a comment the printer would not emit is declined, never printed without it.
@(test)
test_format_window_never_drops_a_comment :: proc(t: ^testing.T) {
    src     := "package p\n\n@(private)\n// doc\nX :: 1\n"
    lo      := strings.index(src, "X ::")
    out, ok := format_window(src, lo, lo + 1, default_options())
    defer delete(out)
    testing.expect(t, !ok || strings.contains(out, "// doc"), "the comment survives or the window is declined")
}

// An integer option out of its range takes its default and is named.
@(test)
test_validate_options_resets_out_of_range :: proc(t: ^testing.T) {
    opts := default_options()
    opts.character_width = 5
    opts.spaces = 0
    opts.tabs_width = 4
    opts.newline_limit = 99
    reset := validate_options(&opts, context.temp_allocator)
    testing.expect_value(t, len(reset), 3)
    testing.expect_value(t, opts.character_width, default_options().character_width)
    testing.expect_value(t, opts.spaces, default_options().spaces)
    testing.expect_value(t, opts.newline_limit, default_options().newline_limit)
    testing.expect_value(t, opts.tabs_width, 4)
    testing.expect_value(t, len(validate_options(&opts, context.temp_allocator)), 0)
}

// Nesting deeper than the formatter takes is refused, not printed; nesting
// under the limit still formats.
@(test)
test_refuses_deep_nesting :: proc(t: ^testing.T) {
    nest :: proc(levels: int) -> string {
        b := strings.builder_make(context.temp_allocator)
        strings.write_string(&b, "package p\nx := ")
        for _ in 0 ..< levels {
            strings.write_byte(&b, '(')
        }
        strings.write_byte(&b, '1')
        for _ in 0 ..< levels {
            strings.write_byte(&b, ')')
        }
        strings.write_byte(&b, '\n')
        return strings.to_string(b)
    }
    _, deep_ok := format(nest(MAX_NESTING / PAREN_COST + 1), default_options())
    testing.expect(t, !deep_ok, "a nesting past MAX_NESTING formatted")
    out, ok := format(nest(MAX_NESTING / PAREN_COST), default_options())
    defer delete(out)
    testing.expect(t, ok, "a nesting under MAX_NESTING was refused")

    // A chain of alternating operators recurses in the printer only.
    b := strings.builder_make(context.temp_allocator)
    strings.write_string(&b, "package p\nx := 1")
    for i in 0 ..< MAX_DEPTH + 10 {
        strings.write_string(&b, i % 2 == 0 ? " + 1" : " - 1")
    }
    strings.write_byte(&b, '\n')
    _, chain_ok := format(strings.to_string(b), default_options())
    testing.expect(t, !chain_ok, "a chain past MAX_DEPTH formatted")

    // A run of one operator is printed by a loop, so its length is no limit.
    same := strings.builder_make(context.temp_allocator)
    strings.write_string(&same, "package p\nx := 1")
    for _ in 0 ..< MAX_DEPTH + 10 {
        strings.write_string(&same, " + 1")
    }
    strings.write_byte(&same, '\n')
    long_out, long_ok := format(strings.to_string(same), default_options())
    defer delete(long_out)
    testing.expect(t, long_ok, "a one-operator chain past MAX_DEPTH was refused")
}

// A comment inside an argument, parameter or composite-literal list, or between
// the operands of a binary expression, stays where it was written, and a second
// format leaves the output as it is.
@(test)
test_comments_inside_lists_stay_in_place :: proc(t: ^testing.T) {
    Case :: struct {
        src, want: string,
    }
    cases := []Case{
        {"package p\nf :: proc() {\n\tfoo(a, // first\n\t\tb)\n\tx := 1\n}\n", "package p\nf :: proc() {\n\tfoo(\n\t\ta, // first\n\t\tb,\n\t)\n\tx := 1\n}\n"},
        {
            "package p\ng :: proc(\n\t// the count\n\tn: int,\n\tm: int, // the other\n) {\n}\n",
            "package p\ng :: proc(\n\t// the count\n\tn: int,\n\tm: int, // the other\n) {}\n",
        },
        {"package p\nw := []int{\n\t1, // one\n\t2,\n\t// end\n}\n", "package p\nw := []int{\n\t1, // one\n\t2,\n\t// end\n}\n"},
        {"package p\ny := a + // why\n\tb\nz := a + /* c */ b\n", "package p\ny := a + // why\n\tb\nz := a + /* c */ b\n"},
        {
            "package p\nf :: proc() {\n\tx := a[/* i */ 0]\n\ty := b[0 /* j */]\n\tz := c. /* f */ d\n}\n",
            "package p\nf :: proc() {\n\tx := a[/* i */ 0]\n\ty := b[0 /* j */]\n\tz := c. /* f */ d\n}\n",
        },
        {"package p\nf :: proc() {\n\tx := a[0, // row\n\t\t1]\n\tw := 2\n}\n", "package p\nf :: proc() {\n\tx := a[0, // row\n\t\t1]\n\tw := 2\n}\n"},
        {"package p\nf :: proc() {\n\tx := (a + // why\n\t\tb)\n\tw := 2\n}\n", "package p\nf :: proc() {\n\tx := (a + // why\n\t\tb)\n\tw := 2\n}\n"},
        {"package p\nf :: proc() {\n\tx := (// lead\n\t\ta)\n\tw := 2\n}\n", "package p\nf :: proc() {\n\tx := (// lead\n\t\ta)\n\tw := 2\n}\n"},
        {"package p\nx := T{a = /* x */ 1, b = 2}\n", "package p\nx := T{a = /* x */ 1, b = 2}\n"},
        {"package p\nx := T{a /* x */ = 1, b = 2}\n", "package p\nx := T{a /* x */ = 1, b = 2}\n"},
        {"package p\nx := a if /* c */ b else c\n", "package p\nx := a if /* c */ b else c\n"},
        {"package p\nx := a ? /* c */ b : c\n", "package p\nx := a ? /* c */ b : c\n"},
        {"package p\nf :: proc() {\n\tx := g() or_else /* d */ 0\n}\n", "package p\nf :: proc() {\n\tx := g() or_else /* d */ 0\n}\n"},
        {"package p\nf :: proc() {\n\tx := g() or_else // d\n\t\t0\n\tw := 2\n}\n", "package p\nf :: proc() {\n\tx := g() or_else // d\n\t\t0\n\tw := 2\n}\n"},
        {"package p\nx := cast(/* t */ int)y\n", "package p\nx := cast(/* t */ int)y\n"},
        {"package p\nx := cast(int /* t */)y\n", "package p\nx := cast(int /* t */)y\n"},
        {"package p\nx := cast(int) /* t */ y\n", "package p\nx := cast(int) /* t */ y\n"},
        {
            "package p\nf :: proc() {\n\tx := v.(/* u */ T)\n\ty := v.(T /* u */)\n}\n",
            "package p\nf :: proc() {\n\tx := v.(/* u */ T)\n\ty := v.(T /* u */)\n}\n",
        },
        {"package p\ng :: proc{a, b}\nh :: proc{\n\ta, // one\n\tb,\n}\n", "package p\ng :: proc{a, b}\nh :: proc{\n\ta, // one\n\tb,\n}\n"},
        {"package p\nforeign import lib {\n\t\"a.lib\", // one\n\t\"b.lib\",\n}\n", "package p\nforeign import lib {\n\t\"a.lib\", // one\n\t\"b.lib\",\n}\n"},
    }
    for c in cases {
        out, ok := format(c.src, default_options())
        defer delete(out)
        testing.expect(t, ok)
        testing.expect_value(t, out, c.want)
        again, again_ok := format(out, default_options())
        defer delete(again)
        testing.expect(t, again_ok)
        testing.expect_value(t, again, out)
    }
}

@(test)
test_comment_column_over_aligned_fields :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nS :: struct {\n    a: int, // c1\n    bbbbbb: i8, // c2\n    c: f32,\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    want := "package p\nS :: struct {\n    a:      int, // c1\n    bbbbbb: i8,  // c2\n    c:      f32,\n}\n"
    testing.expect_value(t, out, want)
}

@(test)
test_comment_column_enum_and_off :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nE :: enum {\n    A, // x\n    Longer, // y\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect_value(t, out, "package p\nE :: enum {\n    A,      // x\n    Longer, // y\n}\n")
    opts.align_comments = false
    out2, ok2 := format(src, opts)
    defer delete(out2)
    testing.expect(t, ok2)
    testing.expect_value(t, out2, "package p\nE :: enum {\n    A, // x\n    Longer, // y\n}\n")
}

@(test)
test_comment_column_case_and_decls :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nA :: 1 // one\nLONGER :: 2 // two\n\nf :: proc(x: int) {\n    switch x {\n    case 1: // a\n    case 22222: // b\n    }\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "A      :: 1 // one\nLONGER :: 2 // two\n"), out)
    testing.expect(t, strings.contains(out, "case 1:     // a\n    case 22222: // b\n"), out)
    out2, ok2 := format(out, opts)
    defer delete(out2)
    testing.expect(t, ok2 && out2 == out, out2)
}

@(test)
test_format_window_matches_full_with_comment_runs :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src      := "package p\n\nA :: 1 // one\nLONGER :: 2 // two\n\nZ :: 3\n"
    full, ok := format(src, opts)
    defer delete(full)
    testing.expect(t, ok)
    lo       := strings.index(src, "A ::")
    win, ok2 := format_window(src, lo, lo + 1, opts)
    defer delete(win)
    testing.expect(t, ok2)
    testing.expect_value(t, win, full)
}

@(test)
test_align_typed_and_variable_runs :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nf :: proc() {\n    a := 1\n    longer := 2\n\n    x: int = 1\n    yyyy: f32 = 2\n}\n\nA: int : 1\nLONGER: f32 : 2\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "    a      := 1\n    longer := 2\n"), out)
    testing.expect(t, strings.contains(out, "    x:    int = 1\n    yyyy: f32 = 2\n"), out)
    testing.expect(t, strings.contains(out, "A:      int : 1\nLONGER: f32 : 2\n"), out)
    opts.align_variable_declarations = false
    out2, ok2 := format(src, opts)
    defer delete(out2)
    testing.expect(t, ok2 && strings.contains(out2, "    a := 1\n    longer := 2\n"), out2)
}

@(test)
test_align_field_defaults :: proc(t: ^testing.T) {
    opts := default_options()
    opts.tabs = false
    src     := "package p\nS :: struct {\n    a: int \"p\",\n    bbb: f32 \"q\",\n    c: i8,\n    d: string \"x\",\n    ee: u8 \"y\",\n}\n"
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok)
    testing.expect(t, strings.contains(out, "    a:   int \"p\",\n    bbb: f32 \"q\",\n    c:   i8,\n    d:   string \"x\",\n    ee:  u8     \"y\",\n"), out)
    out2, ok2 := format(out, opts)
    defer delete(out2)
    testing.expect(t, ok2 && out2 == out, out2)
}

// Formats `src` with `opts`, expects `want`, and expects a second pass to keep it.
@(private = "file")
expect_stable :: proc(t: ^testing.T, src, want: string, opts: Options, loc := #caller_location) {
    out, ok := format(src, opts)
    defer delete(out)
    testing.expect(t, ok, loc = loc)
    testing.expect_value(t, out, want, loc = loc)
    out2, ok2 := format(out, opts)
    defer delete(out2)
    testing.expect(t, ok2, loc = loc)
    testing.expect_value(t, out2, out, loc = loc)
}

@(test)
test_foreign_import_expr_keeps_braces :: proc(t: ^testing.T) {
    expect_stable(
        t,
        "package p\nforeign import lib { platform.DIR + \"blake3\" }\n",
        "package p\nforeign import lib {platform.DIR + \"blake3\"}\n",
        default_options(),
    )
    expect_stable(t, "package p\nforeign import lib { \"blake3\" }\n", "package p\nforeign import lib \"blake3\"\n", default_options())
}

@(test)
test_else_after_do_body_own_line :: proc(t: ^testing.T) {
    opts := default_options()
    opts.convert_do = false
    src := "package p\nf :: proc() {\n\tif a do x = 1\n\telse if b do x = 2\n\telse do x = 3\n}\n"
    expect_stable(t, src, src, opts)
}

@(test)
test_expanded_literal_aligns_first_pass :: proc(t: ^testing.T) {
    opts := default_options()
    opts.exp_multiline_composite_literals = true
    src  := "package p\nf :: proc() -> T {\n\treturn {data = r, put = proc() {\n\t\tg()\n\t}}\n}\n"
    want := "package p\nf :: proc() -> T {\n\treturn {\n\t\tdata = r,\n\t\tput  = proc() {\n\t\t\tg()\n\t\t},\n\t}\n}\n"
    expect_stable(t, src, want, opts)
}

@(test)
test_lone_trailing_comment_one_space :: proc(t: ^testing.T) {
    src := "package p\nR :: struct {\n\tputs:   [dynamic]Put,\n\tbodies: [dynamic][]byte, // cloned\n}\n"
    expect_stable(t, src, src, default_options())
}

@(test)
test_trailing_comment_stays_after_its_item :: proc(t: ^testing.T) {
    opts := default_options()
    opts.exp_multiline_composite_literals = true
    expect_stable(t, "package p\nx := T{a = 1, bbb = 2, // c\n\td = 3}\n", "package p\nx := T{\n\ta   = 1,\n\tbbb = 2, // c\n\td   = 3,\n}\n", opts)
    expect_stable(
        t,
        "package p\nS :: struct {a: int, bbb: int, // c\n\td: int}\n",
        "package p\nS :: struct {\n\ta:   int,\n\tbbb: int, // c\n\td:   int,\n}\n",
        opts,
    )
    expect_stable(
        t,
        "package p\nf :: proc() {\n\ta := 1; bbb := 2 // c\n\td := 3\n}\n",
        "package p\nf :: proc() {\n\ta   := 1\n\tbbb := 2 // c\n\td   := 3\n}\n",
        opts,
    )
}

// A `\` continuation is kept, the operator first on the next line; the rest of the chain stays on its line.
@(test)
test_line_continuation_keeps_break :: proc(t: ^testing.T) {
    expect_keeps(t, "package p\nf :: proc() {\n\tok := a && b \\\n\t\t&& c && d\n}\n", "ok := a && b \\\n\t\t&& c && d\n")
    expect_keeps(t, "package p\nf :: proc() {\n\tok := a && \\\n\tb\n}\n", "ok := a \\\n\t\t&& b\n")
    expect_keeps(t, "package p\nf :: proc() {\n\tok := a && b // x \\\n\tok = c\n}\n", "ok := a && b // x \\\n")
}
