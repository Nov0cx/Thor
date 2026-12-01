package odin

import "core:strings"
import "core:testing"

import lang ".."
import odinsema "sema"

@(test)
test_live_redeclared_in_package :: proc(t: ^testing.T) {
    root := fixture(
        t,
        "live_redeclared_package",
        {
            {"app/other.odin", "package app\n\nshared :: proc() {}\n"},
            {"app/other_linux.odin", "package app\n\nposix_only :: 1\n"},
            {"app/hidden.odin", "#+private file\npackage app\n\nhidden :: 1\n"},
            {"app/flags.odin", "package app\n\nOTHER :: true\n\nwhen OTHER {\n\tcross :: 1\n}\n"},
        },
    )
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

g :: proc() {}
g :: proc() {}
shared :: 1
hidden :: 2

when ODIN_OS == .Windows {
	twin :: 1
} else {
	twin :: 2
}

FLAG :: true

when FLAG {
	flagged :: 1
}
flagged :: 2

when !FLAG {
	quiet :: 1
}
quiet :: 2

cross :: 2

@(private = "file")
own := true
own :: proc() -> bool { return own }

@(private = "file")
both := 1
@(private = "file")
both :: proc() {}

main :: proc() {}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"g ::", "Redeclaration of 'g' in this scope", 1},
            {"shared ::", "Redeclaration of 'shared' in this scope", 0},
            {"flagged :: 2", "Redeclaration of 'flagged' in this scope", 0},
            {"cross ::", "Redeclaration of 'cross' in this scope", 0},
            {"both ::", "Redeclaration of 'both' in this scope", 0},
        },
    )
}

@(test)
test_live_redeclared_import :: proc(t: ^testing.T) {
    root := fixture(t, "live_redeclared_import", {{"app/a.odin", "package app\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

import "core:fmt"
import fmt "core:strings"
import _ "core:mem"
import _ "core:os"

fmt_value :: 1

main :: proc() { fmt.println("a") }
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(t, &res, src, {{"fmt \"core:strings\"", "Redeclaration of 'fmt' in this scope", 0}})
}

@(test)
test_live_redeclared_locals :: proc(t: ^testing.T) {
    root := fixture(t, "live_redeclared_locals", {{"app/a.odin", "package app\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

g :: proc() -> int { return 1 }

f :: proc(x: int, x: int) {
	y := 1
	y := 2
	z, y := 3, 4
	A :: 1
	A :: 2
	_ = z
}

h :: proc(a: int) -> (r: int) {
	a := a
	r := 1
	{
		r := 2
		_ = r
	}
	return
}

k :: proc() {
	s: union{int, f32}
	switch v in s {
	case int:
		v := v
		_ = v
	case f32:
	}
	for i in 0 ..< 2 {
		i := i
		_ = i
	}
	if n := g(); n > 0 {
		n := 3
		_ = n
	}
	L: for {
		break L
	}
	L := 1
	_ = L
	when ODIN_OS == .Windows {
		w := 1
		_ = w
	} else {
		w := 2
		_ = w
	}
}

main :: proc() {}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"x: int) {", "Redeclaration of 'x' in this scope", 0},
            {"y := 2", "Redeclaration of 'y' in this scope", 0},
            {"y := 3", "Redeclaration of 'y' in this scope", 0},
            {"A :: 2", "Redeclaration of 'A' in this scope", 0},
            {"r := 1", "Direct shadowing of the named return value 'r' in this scope", 0},
            {"v := v", "Redeclaration of 'v' in this scope", 0},
        },
    )
}

// A file with syntax errors reports only those.
@(test)
test_live_syntax_errors_first :: proc(t: ^testing.T) {
    root := fixture(t, "live_syntax_first", {{"app/a.odin", "package app\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := "package app\n\ng :: proc() {}\ng :: proc() {}\nmain :: proc() {\n    foo(1,\n}\n"
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    testing.expect(t, res.ok)
    for d in res.report.items {
        testing.expectf(t, !strings.has_prefix(d.message, "Redeclaration"), "a broken file must report syntax errors only, got %q", d.message)
    }
}

@(test)
test_live_undeclared_names :: proc(t: ^testing.T) {
    root := fixture(
        t,
        "live_undeclared",
        {
            {".thor/odin-analyzer.lua", `return { target = { os = "windows", arch = "amd64" } }`},
            {"app/other.odin", "package app\n\nsibling :: proc() -> int { return 1 }\n"},
            {"app/other_linux.odin", "package app\n\nposix_only :: 1\n"},
            {"app/q/q.odin", "package q\n\nopen :: proc() {}\n@(private) hidden :: proc() {}\n@(private = \"file\") secret :: proc() {}\n"},
            {"app/q/q_private.odin", "#+private\npackage q\n\ntagged :: proc() {}\n"},
            {"app/lib.odin", "package app\n\nforeign import syslib \"system:foo\"\n"},
        },
    )
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

import "q"
import "base:intrinsics"

Point :: struct { x: int }
Mode :: enum { A, B = A, C = B + 1 }

foreign syslib {
	ext :: proc() ---
}

main :: proc() {
	_ = zork
	_ = sibling() + posix_only + len("a")
	_ = offset_of(Point, x)
	q.open()
	q.hidden()
	q.secret()
	q.tagged()
	q.missing()
	_ = intrinsics.count_ones(1)
	_ = intrinsics.nope_zq(1)
	when ODIN_NOPE {
	}
	when ODIN_OS == .Linux {
		_ = posix_only
		q.gone()
	}
}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"zork", "Undeclared name: zork", 0},
            {"posix_only +", "Undeclared name: posix_only", 0},
            {"q.hidden", "'hidden' is not exported by 'q'", 0},
            {"q.secret", "'secret' is not declared by 'q'", 0},
            {"q.tagged", "'tagged' is not exported by 'q'", 0},
            {"q.missing", "'missing' is not declared by 'q'", 0},
            {"intrinsics.nope_zq", "'nope_zq' is not declared by 'intrinsics'", 0},
            {"ODIN_NOPE", "Undeclared name: ODIN_NOPE", 0},
        },
    )

    // A file out of the build sees the other files out of the build.
    linux := "package app\n\nuse_posix :: proc() -> int { return posix_only }\n"
    lres  := live_check(e, linux, root, fixture_path(root, "app/use_linux.odin"))
    defer free_live(&lres)
    expect_errors(t, &lres, linux, {})
}

@(test)
test_live_unresolved_imports :: proc(t: ^testing.T) {
    root := fixture(t, "live_imports", {{"app/q/q.odin", "package q\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

import "q"
import "nothere"
import "core:fmt/nothere"
import "nope:x"
import "core:fmt"

main :: proc() {}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"import \"nothere\"", "Path does not exist: nothere", 0},
            {"import \"core:fmt/", "Path does not exist: core:fmt/nothere", 0},
            {"import \"nope", "Unknown library collection: 'nope'", 0},
        },
    )
}

// No live error over the packages of the repository, which compile clean.
@(test)
test_live_clean_sources :: proc(t: ^testing.T) {
    e := engine_create()
    defer engine_destroy(e)

    checked := 0
    for dir in ([]string{
        "atomicfile",
        "editview",
        "font",
        "input",
        "lang",
        "lang/lsp",
        "lang/odin",
        "lang/odin/format",
        "lang/odin/sema",
        "lang/odin/syntax",
        "lang/odin/syntax/gen",
        "lockfree",
        "luaconf",
        "main",
        "markdown",
        "msvc",
        "piecetable",
        "plugin",
        "render",
        "search",
        "setting",
        "shell",
        "snippet",
        "syntax",
        "textedit",
        "theme",
        "thor",
        "treecache",
        "update",
        "vt",
        "watch",
    }) {
        files, err := odinsema.package_dir_files(dir)
        if !testing.expectf(t, err == nil, "%s: could not list", dir) {
            continue
        }
        defer odinsema.package_dir_files_destroy(files)
        for path in files {
            src, ok := lang.source_read(path, context.allocator)
            if !testing.expectf(t, ok, "%s: could not read", path) {
                continue
            }
            defer delete(src)
            res := live_check(e, src, ".", path)
            defer free_live(&res)
            testing.expectf(t, res.ok, "%s: no answer", path)
            for d in res.report.items {
                testing.expectf(t, false, "%s:%d:%d: %s", path, d.line, d.col, d.message)
            }
            checked += 1
        }
    }
    testing.expect(t, checked > 100, "too few files checked")

    // The same check finds an undeclared name in a real file.
    src, ok := lang.source_read("thor/view.odin", context.allocator)
    if !testing.expect(t, ok, "thor/view.odin: could not read") {
        return
    }
    defer delete(src)
    probe := strings.concatenate({src, "\nzz_probe :: proc() { _ = zz_not_declared }\n"}, context.temp_allocator)
    res   := live_check(e, probe, ".", "thor/view.odin")
    defer free_live(&res)
    testing.expect_value(t, len(res.report.items), 1)
    if len(res.report.items) == 1 {
        testing.expect_value(t, res.report.items[0].message, "Undeclared name: zz_not_declared")
    }
}

// A local in a `when` branch counts when the configured target surely takes the branch.
@(test)
test_live_redeclared_under_when :: proc(t: ^testing.T) {
    root := fixture(
        t,
        "live_redeclared_when",
        {{".thor/odin-analyzer.lua", `return { target = { os = "windows", arch = "amd64" } }`}, {"app/a.odin", "package app\n"}},
    )
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

import "base:intrinsics"

FLAG :: true
SIMD :: false when ODIN_ARCH == .amd64 && !intrinsics.has_target_feature("sse2") else false when ODIN_ARCH == .arm64 && !intrinsics.has_target_feature("neon") else true

f :: proc() {
	when ODIN_OS == .Windows {
		w := 1
		_ = w
	}
	w := 3
	_ = w
	when ODIN_OS == .Linux {
		z := 1
		_ = z
	}
	z := 3
	_ = z
	when ODIN_OS == .Windows {
		q := 1
	} else {
		q := 2
	}
	when ODIN_OS == .Linux {
		r := 1
		_ = r
	} else when ODIN_OS == .Darwin {
		r := 2
		_ = r
	} else {
		r := 3
		_ = r
	}
	r := 4
	_ = r
	when FLAG {
		u := 1
		_ = u
	}
	u := 2
	_ = u
	OFF :: !FLAG
	when OFF {
		k := 1
		_ = k
	}
	k := 2
	_ = k
	when FLAG && ODIN_OS == .Linux {
		h := 1
		_ = h
	}
	h := 2
	_ = h
	when FLAG && ODIN_OS == .Windows {
		j := 1
		_ = j
	}
	j := 2
	_ = j
	when ODIN_OS == .Linux {
		for {
			n := 1
			n := 2
			_ = n
		}
	}	when SIMD {
		v := 1
		v := 2
		_ = v
	}
}

main :: proc() {}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"w := 3", "Redeclaration of 'w' in this scope", 0},
            {"r := 4", "Redeclaration of 'r' in this scope", 0},
            {"u := 2", "Redeclaration of 'u' in this scope", 0},
            {"j := 2", "Redeclaration of 'j' in this scope", 0},
            {"v := 2", "Redeclaration of 'v' in this scope", 0},
        },
    )
}

@(test)
test_live_duplicate_labels_and_members :: proc(t: ^testing.T) {
    root := fixture(t, "live_duplicate_members", {{"app/a.odin", "package app\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

S :: struct {
	x: int,
	y: int,
	inner: struct {
		x: int,
	},
	x: f32,
}
E :: enum {
	A,
	B,
	A,
}
U :: struct($T: typeid, $T: typeid) {}
B :: bit_field u8 {
	a: u8 | 2,
	a: u8 | 2,
}

f :: proc() {
	L: for {
		{
			L: for {
				break L
			}
		}
		break
	}
	g := proc() {
		L: for {
			break L
		}
	}
	_ = g
	M: {
		break M
	}
	M: {
		break M
	}
}

main :: proc() {
	f()
}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"x: f32", "Redeclaration of 'x' in this scope", 0},
            {"A,", "'A' is already declared in this enumeration", 1},
            {"T: typeid) {}", "Redeclaration of 'T' in this scope", 0},
            {"a: u8", "'a' is already declared in this bit_field", 1},
            {"L: for", "Duplicate label with the name 'L'", 1},
            {"M: {", "Duplicate label with the name 'M'", 1},
        },
    )
}

@(test)
test_live_codes_and_ignores :: proc(t: ^testing.T) {
    root := fixture(t, "live_ignores", {{"app/q/q.odin", "package q\n\n@(private) hidden :: 1\n"}})
    e    := engine_create()
    defer engine_destroy(e)

    src := `package app

import "q"
import "nothere"
// thor:ignore-file import/unresolved

g :: proc() {}
g :: proc() {}

main :: proc() {
	_ = zork
	// thor:ignore name/undeclared
	_ = zork_two
	_ = zork_three // thor:ignore
	_ = q.hidden // thor:ignore name/undeclared
	// thor:ignore name/bogus
	_ = zork_four
	// thor:ignored is not a marker
	_ = zork_five
	// thor:ignore name/voilà
}
`
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(
        t,
        &res,
        src,
        {
            {"g ::", "Redeclaration of 'g' in this scope", 1},
            {"zork", "Undeclared name: zork", 0},
            {"q.hidden", "'hidden' is not exported by 'q'", 0},
            {"name/bogus", "Unknown diagnostic id 'name/bogus'", 0},
            {"zork_four", "Undeclared name: zork_four", 0},
            {"zork_five", "Undeclared name: zork_five", 0},
            {"name/voilà", "Unknown diagnostic id 'name/voilà'", 0},
        },
    )
    codes := []string{"name/redeclared", "name/undeclared", "name/private", "", "name/undeclared", "name/undeclared"}
    for d, i in res.report.items {
        if i < len(codes) {
            testing.expectf(t, d.code == codes[i], "item %d: code %q, want %q", i, d.code, codes[i])
        }
    }
    if len(res.report.items) > 3 {
        testing.expect_value(t, res.report.items[3].severity, lang.Diagnostic_Severity.Warning)
    }
}

@(test)
test_live_import_cycles :: proc(t: ^testing.T) {
    root := fixture(
        t,
        "live_import_cycles",
        {
            {"app/b/b.odin", "package b\n\nimport \"../c\"\n\nf :: proc() { c.g() }\n"},
            {"app/c/c.odin", "package c\n\nimport app \"..\"\n\ng :: proc() { app.main() }\n"},
            {"app/d/d.odin", "package d\n\nh :: proc() {}\n"},
        },
    )
    e    := engine_create()
    defer engine_destroy(e)

    src := "package app\n\nimport \"b\"\nimport \"d\"\n\nmain :: proc() {\n\tb.f()\n\td.h()\n}\n"
    res := live_check(e, src, root, fixture_path(root, "app/main.odin"))
    defer free_live(&res)
    expect_errors(t, &res, src, {{"import \"b\"", "Cyclic importation of 'b'", 0}})
    for d in res.report.items {
        testing.expect(t, d.code == CODE_CYCLE, "a cycle carries the cycle id")
    }
}
