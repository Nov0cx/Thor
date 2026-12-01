package odin

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import lang ".."

// Runs a Completion request with the caret after the first `needle` in `source`, or at its `|`.
@(private = "file")
complete_at :: proc(e: ^Engine, source, needle: string, workspace := "", path := "buffer.odin") -> lang.Result {
    bar    := strings.index_byte(needle, '|')
    search := needle
    if bar >= 0 {
        search = strings.concatenate({needle[:bar], needle[bar + 1:]}, context.temp_allocator)
    } else {
        bar = len(needle)
    }
    at := strings.index(source, search)
    assert(at >= 0, needle)
    req := lang.Request{kind = .Completion, path = path, ext = ".odin", source = source, offset = at + bar, workspace = workspace}
    res := lang.Result{kind = .Completion}
    resolve(e, &req, &res)
    return res
}

@(private = "file")
completions_free :: proc(res: ^lang.Result) {
    for item in res.completions {
        delete(item.label)
        delete(item.kind)
        delete(item.detail)
        delete(item.insert)
        delete(item.filter)
        delete(item.sort)
        for edit in item.extra_edits {
            delete(edit.path)
            delete(edit.old_text)
            delete(edit.new_text)
        }
        delete(item.extra_edits)
    }
    delete(res.completions)
}

// The source with the one extra edit of `item` applied; "" when it has not exactly one.
@(private = "file")
apply_extra_edit :: proc(source: string, item: ^lang.Completion_Item) -> string {
    if item == nil || len(item.extra_edits) != 1 {
        return ""
    }
    edit := item.extra_edits[0]
    return strings.concatenate({source[:edit.start], edit.new_text, source[edit.end:]}, context.temp_allocator)
}

// The candidate labelled `label`; nil when there is none.
@(private = "file")
find_item :: proc(res: ^lang.Result, label: string) -> ^lang.Completion_Item {
    for &item in res.completions {
        if item.label == label {
            return &item
        }
    }
    return nil
}

@(private = "file")
has_label :: proc(res: ^lang.Result, label: string) -> bool {
    return find_item(res, label) != nil
}

// The position of `label` in the list; -1 when it is not there.
@(private = "file")
label_index :: proc(res: ^lang.Result, label: string) -> int {
    for item, i in res.completions {
        if item.label == label {
            return i
        }
    }
    return -1
}

// Expects the candidates `want` and none of `unwanted`.
@(private = "file")
expect_labels :: proc(t: ^testing.T, res: ^lang.Result, want: []string, unwanted: []string = nil, loc := #caller_location) {
    for w in want {
        testing.expectf(t, has_label(res, w), "missing %q", w, loc = loc)
    }
    for u in unwanted {
        testing.expectf(t, !has_label(res, u), "unexpected %q", u, loc = loc)
    }
}

@(private = "file")
expect_item :: proc(t: ^testing.T, res: ^lang.Result, label, kind, detail: string, loc := #caller_location) {
    item := find_item(res, label)
    if !testing.expectf(t, item != nil, "missing %q", label, loc = loc) {
        return
    }
    testing.expectf(t, item.kind == kind, "%q kind: got %q, want %q", label, item.kind, kind, loc = loc)
    testing.expectf(t, item.detail == detail, "%q detail: got %q, want %q", label, item.detail, detail, loc = loc)
    testing.expectf(t, item.start == -1 && item.end == -1, "%q: want no range", label, loc = loc)
}

@(private = "file")
MEMBER_SRC :: `package demo

Base :: struct {
	id: int,
}

Point :: struct {
	using base: Base,
	x, y: f32,
	label: string,
}

Color :: enum {
	Red,
	Green,
	Blue,
}

Colors :: bit_set[Color]

Shape :: union {
	Point,
	Color,
}

make_point :: proc() -> ^Point {
	return nil
}

main :: proc() {
	p: Point
	pp := &p
	_ = p.x
	_ = pp.la
	_ = make_point().y
	_ = Color.Gr
	c: Color
	cs: Colors = {.Red, .}
	s: Shape = .Bl
	if c == .R {}
	d: Color = .
}
`

// `x.` lists the fields of the operand, through `using` and a pointer.
@(test)
test_completion_members :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    res := complete_at(e, MEMBER_SRC, "_ = p.")
    expect_labels(t, &res, {"base", "x", "y", "label", "id"}, {"main", "Point", "int"})
    expect_item(t, &res, "x", "field", "f32")
    expect_item(t, &res, "id", "field", "int")
    testing.expect(t, label_index(&res, "x") < label_index(&res, "label"), "fields keep declaration order")
    testing.expect(t, label_index(&res, "label") < label_index(&res, "id"), "promoted fields follow the direct ones")
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "_ = pp.la")
    expect_labels(t, &res, {"label"}, {"x", "base"})
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "make_point().")
    expect_labels(t, &res, {"x", "y", "label"})
    completions_free(&res)

    // `p.` with nothing after it, at the end of a body.
    tail := "package demo\n\nP :: struct {\n\tx: int,\n}\n\nmain :: proc() {\n\tp: P\n\tp.\n}\n"
    res = complete_at(e, tail, "\tp.")
    expect_labels(t, &res, {"x"})
    completions_free(&res)

    // `p.` with a statement on the next line.
    next := "package demo\n\nP :: struct {\n\tx: int,\n}\n\nmain :: proc() {\n\tp: P\n\tp.\n\ty := 1\n\t_ = y\n}\n"
    res = complete_at(e, next, "\tp.")
    expect_labels(t, &res, {"x"}, {"y"})
    completions_free(&res)
}

// An enum type before the dot, and an implicit selector, list the enum members.
@(test)
test_completion_enum :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    res := complete_at(e, MEMBER_SRC, "Color.Gr")
    expect_labels(t, &res, {"Green"}, {"Red", "Blue"})
    expect_item(t, &res, "Green", "enum_member", "Color")
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "d: Color = .")
    expect_labels(t, &res, {"Red", "Green", "Blue"}, {"x", "main"})
    testing.expect(t, label_index(&res, "Red") < label_index(&res, "Green"), "members keep declaration order")
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "{.Red, .")
    expect_labels(t, &res, {"Red", "Green", "Blue"})
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "s: Shape = .Bl")
    expect_labels(t, &res, {"Blue"}, {"Red"})
    completions_free(&res)

    res = complete_at(e, MEMBER_SRC, "c == .R")
    expect_labels(t, &res, {"Red"}, {"Green"})
    completions_free(&res)
}

// More places an implicit selector takes its enum from: an argument, a field value, a return and a case.
@(test)
test_completion_implicit_places :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

Axis :: enum { Horizontal, Vertical }
Speed :: enum { Fast, Slow }

Layout :: struct {
	axis: Axis,
}

f :: proc(s: Speed, a: Axis) {}

pick :: proc() -> (int, Axis) {
	return 0, .
}

main :: proc(a: Axis) {
	f(.Fast, .)
	l := Layout{axis = .}
	switch a {
	case .:
	}
	b: Axis = .
	_ = l
}
`
    for needle in ([]string{"f(.Fast, .", "axis = .", "return 0, .", "case .", "b: Axis = ."}) {
        res := complete_at(e, src, needle)
        testing.expectf(t, has_label(&res, "Horizontal") && has_label(&res, "Vertical"), "%q: missing the Axis members", needle)
        testing.expectf(t, !has_label(&res, "Fast"), "%q: Fast belongs to another enum", needle)
        completions_free(&res)
    }
}

// A bare prefix lists locals in reach, package names, imports, keywords and builtins.
@(test)
test_completion_bare :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

import "core:fmt"
import str "core:strings"

counter :: 100

count_items :: proc() -> int {
	return 0
}

other :: proc() {
	count_other := 1
	_ = count_other
}

main :: proc(count_param: int) {
	count_local: int = 2
	_ = coun
	count_later := 3
	_ = st
	_ = cont
	_ = le
	_ = coun + count_later + count_local
}
`
    res := complete_at(e, src, "_ = coun|\n")
    expect_labels(t, &res, {"counter", "count_items", "count_local", "count_param"}, {"count_other", "count_later", "coun", "main"})
    expect_item(t, &res, "count_items", "function", "count_items :: proc() -> int")
    expect_item(t, &res, "counter", "constant", "counter :: 100")
    expect_item(t, &res, "count_local", "var", "int")
    testing.expect(t, label_index(&res, "count_local") < label_index(&res, "counter"), "locals come before package names")
    completions_free(&res)

    res = complete_at(e, src, "_ = st|\n")
    expect_labels(t, &res, {"str", "string"}, {"fmt"})
    expect_item(t, &res, "str", "namespace", "import str \"core:strings\"")
    expect_item(t, &res, "string", "keyword", "")
    completions_free(&res)

    res = complete_at(e, src, "_ = cont")
    expect_labels(t, &res, {"context", "continue"})
    completions_free(&res)

    if odin_root(&e.root) != "" {
        res = complete_at(e, src, "_ = le|\n")
        expect_labels(t, &res, {"len"})
        testing.expect(t, find_item(&res, "len") != nil && find_item(&res, "len").kind == "function", "len is a procedure")
        completions_free(&res)
    }
}

// A name whose type is the expected one comes first and is preselected.
@(test)
test_completion_expected_rank :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

value_count: int
value_name: string

main :: proc() {
	value_flag := true
	value_text := "a"
	s: string = value
	_ = value_flag
	_ = value_text
	_ = s
}
`
    res := complete_at(e, src, "s: string = value")
    defer completions_free(&res)
    expect_labels(t, &res, {"value_count", "value_name", "value_flag", "value_text"})
    if len(res.completions) < 4 {
        return
    }
    first, second := res.completions[0].label, res.completions[1].label
    testing.expectf(t, first == "value_name" && second == "value_text", "the string names rank first: got %q, %q", first, second)
    testing.expect(t, res.completions[0].preselect, "the first expected match is preselected")
    testing.expect(t, label_index(&res, "value_name") < label_index(&res, "value_count"), "a typed package value ranks above another type")
    testing.expect(t, !find_item(&res, "value_flag").preselect, "only one row is preselected")
}

// A `using` local brings its fields into scope.
@(test)
test_completion_using :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

Entity :: struct {
	health: int,
	height: f32,
}

update :: proc(using ent: ^Entity) {
	_ = he
}

tick :: proc(ent: Entity) {
	using ent
	_ = hei
}
`
    res := complete_at(e, src, "_ = he")
    expect_labels(t, &res, {"health", "height"})
    expect_item(t, &res, "height", "field", "f32")
    completions_free(&res)

    res = complete_at(e, src, "_ = hei")
    expect_labels(t, &res, {"height"}, {"health"})
    completions_free(&res)
}

// A struct literal offers the fields it does not set yet.
@(test)
test_completion_comp_lit_fields :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

Rect :: struct {
	width, height: int,
	wrap: bool,
}

main :: proc() {
	a := Rect{width = 1, w}
	b: Rect = {h}
	_ = a
	_ = b
}
`
    res := complete_at(e, src, "width = 1, w")
    expect_labels(t, &res, {"wrap"}, {"width"})
    if item := find_item(&res, "wrap"); item != nil {
        testing.expect_value(t, item.insert, "wrap = ")
        testing.expect_value(t, item.kind, "field")
    }
    completions_free(&res)

    res = complete_at(e, src, "{h")
    expect_labels(t, &res, {"height"})
    completions_free(&res)
}

// Nothing in a comment, a string or a number.
@(test)
test_completion_inside_literals :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := "package demo\n\nvalue :: 1\n\nmain :: proc() {\n\t// val\n\t/* val */\n\ts := \"val\n\tn := 1.\n\tm := 12\n}\n"
    for needle in ([]string{"// val", "/* val", "\"val", "1.", "12"}) {
        res := complete_at(e, src, needle)
        testing.expectf(t, !res.ok && len(res.completions) == 0, "%q: want no candidates, got %d", needle, len(res.completions))
        completions_free(&res)
    }
}

// `pkg.` lists the public declarations of the imported package; a bare prefix lists sibling files.
@(test)
test_completion_packages :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    lib_src := "package lib\n\nscale :: proc(v: int, by: int) -> int {\n\treturn v * by\n}\n\nshift :: 3\n\n@(private)\nscale_hidden :: 1\n"
    sib_src := "package app\n\nsib_value :: 7\n\n@(private = \"file\")\nsib_hidden :: 8\n"
    far_src := "package other\n\nsib_far :: 1\n"
    root    := fixture(t, "completion_packages", {{"lib/lib.odin", lib_src}, {"app/sibling.odin", sib_src}, {"other/far.odin", far_src}})
    defer os.remove_all(root)
    main_src  := "package app\n\nimport \"../lib\"\n\nmain :: proc() {\n\t_ = lib.sc\n\t_ = lib.\n\t_ = sib\n}\n"
    main_path := fixture_path(root, "app/main.odin")

    res := complete_at(e, main_src, "lib.sc", workspace = root, path = main_path)
    expect_labels(t, &res, {"scale"}, {"shift", "scale_hidden"})
    expect_item(t, &res, "scale", "function", "scale :: proc(v: int, by: int) -> int")
    completions_free(&res)

    res = complete_at(e, main_src, "_ = lib.", workspace = root, path = main_path)
    expect_labels(t, &res, {"scale", "shift"}, {"scale_hidden", "main"})
    completions_free(&res)

    res = complete_at(e, main_src, "_ = sib", workspace = root, path = main_path)
    expect_labels(t, &res, {"sib_value"}, {"sib_hidden", "sib_far"})
    completions_free(&res)
}

// The workspace config turns completion off.
@(test)
test_completion_disabled :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src  := "package app\n\nvalue :: 3\n\nmain :: proc() {\n\t_ = val\n}\n"
    root := fixture(t, "completion_disabled", {{".thor/odin-analyzer.lua", `return { enable_completion = false }`}})
    defer os.remove_all(root)
    res := complete_at(e, src, "_ = val", workspace = root, path = fixture_path(root, "main.odin"))
    defer completions_free(&res)
    testing.expect(t, !res.ok && len(res.completions) == 0, "a disabled completion must answer nothing")
}

// `x.(` lists the variants of the union the operand is.
@(test)
test_completion_union_variants :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := "package demo\n\nPoint :: struct {\n\tx: int,\n}\n\nShape :: union {\n\tPoint,\n\tint,\n\t^Point,\n}\n\nmain :: proc() {\n\ts: Shape\n\t_ = s.(\n}\n"
    res := complete_at(e, src, "s.(")
    expect_labels(t, &res, {"Point", "int", "^Point"}, {"x", "main"})
    expect_item(t, &res, "Point", "type", "Shape")
    testing.expect(t, label_index(&res, "Point") < label_index(&res, "int"), "variants keep declaration order")
    completions_free(&res)

    typed := "package demo\n\nPoint :: struct {\n\tx: int,\n}\n\nShape :: union {\n\tPoint,\n\tint,\n}\n\nmain :: proc() {\n\ts: Shape\n\tp := s.(Po\n\ty := 1\n}\n"
    res = complete_at(e, typed, "s.(Po")
    expect_labels(t, &res, {"Point"}, {"int"})
    completions_free(&res)
}

// `x->` lists only the procedure members, and the call snippet leaves out the receiver.
@(test)
test_completion_arrow :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := "package demo\n\nObj :: struct {\n\tadd:   proc(self: ^Obj, n: int) -> int,\n\tclear: proc(self: ^Obj),\n\tcount: int,\n}\n\nmain :: proc() {\n\to: ^Obj\n\to->\n}\n"
    res := complete_at(e, src, "o->")
    defer completions_free(&res)
    expect_labels(t, &res, {"add", "clear"}, {"count", "main"})
    if item := find_item(&res, "add"); item != nil {
        testing.expect(t, item.snippet, "a procedure member is a snippet")
        testing.expect_value(t, item.insert, "add(${1:n})$0")
    }
    if item := find_item(&res, "clear"); item != nil {
        testing.expect_value(t, item.insert, "clear()$0")
    }
}

// A procedure whose one result is the expected type ranks with the expected values.
@(test)
test_completion_proc_result_rank :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

make_count :: proc() -> int {
	return 0
}

make_name :: proc() -> string {
	return ""
}

main :: proc() {
	make_pair :: proc() -> (string, int) {
		return "", 0
	}
	make_local :: proc() -> string {
		return ""
	}
	s: string = make
	_ = s
}
`
    res := complete_at(e, src, "s: string = make")
    defer completions_free(&res)
    expect_labels(t, &res, {"make_count", "make_name", "make_pair", "make_local"})
    name, local, count, pair := label_index(&res, "make_name"), label_index(&res, "make_local"), label_index(&res, "make_count"), label_index(&res, "make_pair")
    testing.expectf(t, name >= 0 && name < count && name < pair, "make_name ranks first: %d, %d, %d", name, count, pair)
    testing.expectf(t, local >= 0 && local < count && local < pair, "make_local ranks first: %d, %d, %d", local, count, pair)
    testing.expect(t, len(res.completions) > 0 && res.completions[0].preselect, "the first expected match is preselected")
}

// A procedure candidate inserts a call snippet with its required parameters as stops.
@(test)
test_completion_proc_snippets :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src  := `package demo

scale :: proc(v: int, by: int) -> int {
	return v * by
}

scale_opt :: proc(a, b: int, c := 1) {}

scale_none :: proc() {}

main :: proc() {
	scale_local :: proc(x: $T) {}
	_ = sca
	scale(1, 2)
}
`
    res  := complete_at(e, src, "_ = sca")
    want := [?][2]string{
        {"scale", "scale(${1:v}, ${2:by})$0"},
        {"scale_opt", "scale_opt(${1:a}, ${2:b})$0"},
        {"scale_none", "scale_none()$0"},
        {"scale_local", "scale_local(${1:x})$0"},
    }
    for w in want {
        item := find_item(&res, w[0])
        if !testing.expectf(t, item != nil, "missing %q", w[0]) {
            continue
        }
        testing.expectf(t, item.snippet, "%q is a snippet", w[0])
        testing.expect_value(t, item.insert, w[1])
    }
    completions_free(&res)

    res = complete_at(e, src, "\tsca|le(1, 2)")
    if item := find_item(&res, "scale"); testing.expect(t, item != nil, "missing scale before a paren") {
        testing.expect(t, !item.snippet && item.insert == "", "no snippet before an existing paren")
    }
    completions_free(&res)

    root := fixture(t, "completion_snippets_off", {{".thor/odin-analyzer.lua", `return { enable_snippets = false }`}})
    defer os.remove_all(root)
    res = complete_at(e, src, "_ = sca", workspace = root, path = fixture_path(root, "main.odin"))
    if item := find_item(&res, "scale"); testing.expect(t, item != nil, "missing scale with snippets off") {
        testing.expect(t, !item.snippet && item.insert == "", "the config turns snippets off")
    }
    completions_free(&res)
}

// A declaration head gives the call snippet; snippet syntax in it is escaped.
@(test)
test_completion_signature_snippet :: proc(t: ^testing.T) {
    cases := [?][3]string{
        {"f", "f :: proc(a, b: int) -> int", "f(${1:a}, ${2:b})$0"},
        {"f", "f :: proc(int, string)", "f(${1:int}, ${2:string})$0"},
        {"f", "f :: proc \"c\" (x: i32)", "f(${1:x})$0"},
        {"f", "f :: proc(m: map[string]int, cb: proc(a, b: int), opt := 2)", "f(${1:m}, ${2:cb})$0"},
        {"f", "f :: proc(using p: ^P, $T: typeid, #any_int n: int)", "f(${1:p}, ${2:T}, ${3:n})$0"},
        {"f", "f :: proc(s: struct{})", "f(${1:s})$0"},
        {"f", "f :: proc(struct{x: int})", "f(${1:struct{x: int\\}})$0"},
        {"f", "f :: proc(a := 1)", "f($0)"},
        {"f", "f :: proc_alias", ""},
    }
    for c in cases {
        testing.expect_value(t, signature_snippet(c[0], c[1]), c[2])
    }
}

// A package the buffer does not import is offered with the import it needs, and `alias.` of an
// unbound alias lists the public names of the one package of that name.
@(test)
test_completion_auto_import :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    config := `return { collections = { { name = "shared", path = "shared" } } }`
    mathx  := "package mathx\n\nclamp_to :: proc(v, hi: int) -> int {\n\treturn min(v, hi)\n}\n\n@(private)\nclamp_hidden :: 1\n"
    root   := fixture(
        t,
        "completion_auto_import",
        {
            {".thor/odin-analyzer.lua", config},
            {"shared/mathx/mathx.odin", mathx},
            {"shared/mathx/tests/tests.odin", "package tests\n"},
            {"app/other.odin", "package app\n"},
        },
    )
    defer os.remove_all(root)
    main_path := fixture_path(root, "app/main.odin")

    bare := "package app\n\nmain :: proc() {\n\t_ = math\n\t_ = tes\n\t_ = ap\n}\n"
    res  := complete_at(e, bare, "_ = math", workspace = root, path = main_path)
    item := find_item(&res, "mathx")
    if testing.expect(t, item != nil, "missing mathx") {
        testing.expect_value(t, item.kind, "namespace")
        testing.expect_value(
            t,
            apply_extra_edit(bare, item),
            "package app\n\nimport \"shared:mathx\"\n\nmain :: proc() {\n\t_ = math\n\t_ = tes\n\t_ = ap\n}\n",
        )
    }
    completions_free(&res)

    res = complete_at(e, bare, "_ = tes", workspace = root, path = main_path)
    expect_labels(t, &res, nil, {"tests"})
    completions_free(&res)

    res = complete_at(e, bare, "_ = ap", workspace = root, path = main_path)
    expect_labels(t, &res, nil, {"app"})
    completions_free(&res)

    imported := "package app\n\nimport \"core:fmt\"\n\nmain :: proc() {\n\t_ = mathx.cl\n\tfmt.println()\n}\n"
    res = complete_at(e, imported, "mathx.cl", workspace = root, path = main_path)
    expect_labels(t, &res, {"clamp_to"}, {"clamp_hidden"})
    want := "package app\n\nimport \"core:fmt\"\nimport \"shared:mathx\"\n\nmain :: proc() {\n\t_ = mathx.cl\n\tfmt.println()\n}\n"
    testing.expect_value(t, apply_extra_edit(imported, find_item(&res, "clamp_to")), want)
    completions_free(&res)

    guarded := "package app\n\nimport \"core:fmt\"\n\nwhen ODIN_OS == .Windows {\n\timport \"core:sys/windows\"\n}\n\nmain :: proc() {\n\t_ = mathx.cl\n\tfmt.println()\n}\n"
    res = complete_at(e, guarded, "mathx.cl", workspace = root, path = main_path)
    want = "package app\n\nimport \"core:fmt\"\nimport \"shared:mathx\"\n\nwhen ODIN_OS == .Windows {\n\timport \"core:sys/windows\"\n}\n\nmain :: proc() {\n\t_ = mathx.cl\n\tfmt.println()\n}\n"
    testing.expect_value(t, apply_extra_edit(guarded, find_item(&res, "clamp_to")), want)
    completions_free(&res)

    done := "package app\n\nimport \"shared:mathx\"\n\nmain :: proc() {\n\t_ = math\n}\n"
    res = complete_at(e, done, "_ = math", workspace = root, path = main_path)
    if item = find_item(&res, "mathx"); testing.expect(t, item != nil, "missing the imported mathx") {
        testing.expect(t, len(item.extra_edits) == 0, "an imported package needs no import")
    }
    completions_free(&res)

    if odin_root(&e.root) != "" {
        res = complete_at(e, bare, "_ = math", workspace = root, path = main_path)
        if item = find_item(&res, "math"); testing.expect(t, item != nil, "missing core:math") {
            testing.expect_value(t, item.detail, "import \"core:math\"")
        }
        completions_free(&res)
    }
}

// `alias.` of an unbound alias that two packages of one rank are named lists the names of both, each
// with its own import; a name both declare comes from the shallower one.
@(test)
test_completion_auto_import_same_name :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    config := `return { collections = { { name = "shared", path = "shared" } } }`
    root   := fixture(
        t,
        "completion_auto_import_same_name",
        {
            {".thor/odin-analyzer.lua", config},
            {"shared/a/util/util.odin", "package util\n\nalpha :: 1\nboth :: 1\n"},
            {"shared/b/util/util.odin", "package util\n\nbeta :: 2\nboth :: 2\n"},
            {"app/other.odin", "package app\n"},
        },
    )
    defer os.remove_all(root)
    main_path := fixture_path(root, "app/main.odin")

    src := "package app\n\nmain :: proc() {\n\t_ = util.\n}\n"
    res := complete_at(e, src, "util.", workspace = root, path = main_path)
    defer completions_free(&res)
    expect_labels(t, &res, {"alpha", "beta", "both"})
    with_import :: proc(path: string) -> string {
        return fmt.tprintf("package app\n\nimport \"%s\"\n\nmain :: proc() {{\n\t_ = util.\n}}\n", path)
    }
    testing.expect_value(t, apply_extra_edit(src, find_item(&res, "alpha")), with_import("shared:a/util"))
    testing.expect_value(t, apply_extra_edit(src, find_item(&res, "beta")), with_import("shared:b/util"))
    testing.expect_value(t, apply_extra_edit(src, find_item(&res, "both")), with_import("shared:a/util"))
}

// A package made after the first request is offered once the index is older than its ttl.
@(test)
test_completion_auto_import_new_package :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    config := `return { collections = { { name = "shared", path = "shared" } } }`
    root   := fixture(
        t,
        "completion_auto_import_new_package",
        {{".thor/odin-analyzer.lua", config}, {"shared/old/old.odin", "package old\n"}, {"app/other.odin", "package app\n"}},
    )
    defer os.remove_all(root)
    main_path := fixture_path(root, "app/main.odin")
    src       := "package app\n\nmain :: proc() {\n\t_ = fres\n}\n"

    res := complete_at(e, src, "_ = fres", workspace = root, path = main_path)
    expect_labels(t, &res, nil, {"freshpkg"})
    completions_free(&res)

    fresh := fixture_path(root, "shared/freshpkg")
    testing.expect_value(t, os.make_directory_all(fresh), nil)
    testing.expect_value(t, os.write_entire_file(fixture_path(root, "shared/freshpkg/fresh.odin"), "package freshpkg\n"), nil)
    res = complete_at(e, src, "_ = fres", workspace = root, path = main_path)
    expect_labels(t, &res, nil, {"freshpkg"})
    completions_free(&res)

    e.packages.ttl = 0
    res = complete_at(e, src, "_ = fres", workspace = root, path = main_path)
    expect_labels(t, &res, {"freshpkg"})
    completions_free(&res)
}

// The source with the item's range replaced by its insert; snippet stops and escapes are left as written.
@(private = "file")
apply_item :: proc(source: string, item: ^lang.Completion_Item) -> string {
    return strings.concatenate({source[:item.start], item.insert, source[item.end:]}, context.temp_allocator)
}

// `x.if`, `x.for` and `x.defer_delete` replace the operand and the dot with a snippet.
@(test)
test_completion_postfix :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := "package demo\n\nmain :: proc() {\n\titems := make([dynamic]int)\n\titems.\n}\n"
    res := complete_at(e, src, "\titems.")
    expect_labels(t, &res, {"if", "for", "fori", "var", "return", "defer_delete", "ifnil"}, {"ifnot", "switch", "defer_free"})
    item := find_item(&res, "defer_delete")
    if testing.expect(t, item != nil) {
        testing.expect(t, item.snippet, "postfix inserts a snippet")
        testing.expect_value(t, apply_item(src, item), "package demo\n\nmain :: proc() {\n\titems := make([dynamic]int)\n\tdefer delete(items)$0\n}\n")
    }
    item = find_item(&res, "for")
    if testing.expect(t, item != nil) {
        testing.expect_value(t, item.insert, "for ${1:v} in items {\n\t$0\n}")
        testing.expect_value(t, src[item.start:item.end], "items.")
    }
    completions_free(&res)

    // The typed word filters, and the range covers it.
    src = "package demo\n\nmain :: proc() {\n\tok := true\n\tok.if\n}\n"
    res = complete_at(e, src, "ok.if")
    expect_labels(t, &res, {"if", "ifnot"}, {"for", "var"})
    item = find_item(&res, "if")
    if testing.expect(t, item != nil) {
        testing.expect_value(t, src[item.start:item.end], "ok.if")
    }
    completions_free(&res)

    // A package qualifier and a type get none.
    src = "package demo\n\nimport \"core:fmt\"\n\nmain :: proc() {\n\tfmt.\n}\n"
    res = complete_at(e, src, "\tfmt.")
    expect_labels(t, &res, {}, {"if", "for", "var"})
    completions_free(&res)
}

// A pointer gets the nil and free templates; an enum gets switch and for.
@(test)
test_completion_postfix_types :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := "package demo\n\nC :: enum {\n\tA,\n\tB,\n}\n\nmain :: proc(p: ^int, c: C) {\n\tp.\n\tc.\n}\n"
    res := complete_at(e, src, "\tp.")
    expect_labels(t, &res, {"ifnil", "ifnotnil", "defer_free"}, {"switch", "for", "defer_delete"})
    completions_free(&res)

    res = complete_at(e, src, "\tc.")
    expect_labels(t, &res, {"switch", "if"}, {"defer_free", "ifnil"})
    completions_free(&res)
}

// A comment between the comma and the word does not hide the fields.
@(test)
test_completion_comp_lit_fields_after_comment :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    src := `package demo

Rect :: struct {
    width, height: int,
    wrap: bool,
}

main :: proc() {
    a := Rect{
        width = 1, // set
        /* more */
        w
    }
    _ = a
}
`
    res := complete_at(e, src, "more */\n        w|")
    expect_labels(t, &res, {"wrap"}, {"width"})
    completions_free(&res)
}
