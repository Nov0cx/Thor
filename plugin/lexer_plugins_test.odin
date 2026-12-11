package plugin

import "core:testing"

@(private = "file")
Check :: struct {
    needle: string,
    role:   string,
}

@(private = "file")
Plugin_Case :: struct {
    key:    string,
    src:    string,
    checks: []Check,
    fold:   [2]int, // a fold that must exist, {-1, -1} for none
}

// The first message a plugin printed while it loaded.
@(private = "file")
Load_Log :: struct {
    buf: [8192]u8,
    n:   int,
}

@(private = "file")
record_print :: proc(host: rawptr, text: string) {
    l := cast(^Load_Log)host
    if l.n == 0 {
        l.n = copy(l.buf[:], text)
    }
}

// Each bundled grammar plugin on thor.lexer colors its key constructs, keeps its spans ordered and folds.
@(test)
test_ported_lexer_plugins_highlight :: proc(t: ^testing.T) {
    m: Manager
    manager_init(&m)
    defer manager_destroy(&m)
    load_log: Load_Log
    m.host = &load_log
    m.print_proc = record_print
    manager_load(&m)
    testing.expectf(t, load_log.n == 0, "a plugin printed while it loaded: %s", string(load_log.buf[:load_log.n]))

    cases := []Plugin_Case{
        {
            ".c",
            "#include <stdio.h>\n#define MAX 4\nstruct point { int x; };\nint main(void) {\n    char c = 'a'; // note\n    return printf(\"hi\\n\", MAX);\n}\n",
            {
                {"#include", "conflict"},
                {"<stdio.h>", "strings"},
                {"MAX", "conflict"},
                {"struct", "keywords"},
                {"point", "warning"},
                {"int", "warning"},
                {"main", "functions"},
                {"'a'", "strings"},
                {"// note", "comments"},
                {"printf", "functions"},
                {"\"hi", "strings"},
                {"\\n", "conflict"},
                {"4", "numbers"},
            },
            {3, 6},
        },
        {
            ".cpp",
            "#include <vector>\nnamespace app {\nclass Widget {};\nauto s = R\"x(raw \"q\")x\";\nint run() { return std::max(1, 2); }\n}\n",
            {
                {"#include", "conflict"},
                {"<vector>", "strings"},
                {"namespace", "keywords"},
                {"app", "accent_secondary"},
                {"Widget", "warning"},
                {"R\"x(", "strings"},
                {"raw", "strings"},
                {"std", "accent_secondary"},
                {"max", "functions"},
                {"run", "functions"},
            },
            {1, 5},
        },
        {
            ".cs",
            "using System;\n[Serializable]\nclass A {\n  string s = \"hi\"; // note\n  string v = @\"C:\\x\"\"y\";\n  string i = $\"n={n}\";\n  void Run() { Console.WriteLine('c'); }\n}\n",
            {
                {"class", "keywords"},
                {"A {", "warning"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"Serializable", "attributes"},
                {"@\"C:", "strings"},
                {"\"\"", "conflict"},
                {"{n}", "foreground"},
                {"Run", "functions"},
                {"'c'", "strings"},
            },
            {2, 7},
        },
        {
            ".go",
            "package main\n\nfunc add(a int) int {\n\treturn a + 1 // note\n}\nvar s = `raw`\n",
            {
                {"package", "keywords"},
                {"main", "accent_secondary"},
                {"add", "functions"},
                {"int", "warning"},
                {"`raw`", "strings"},
                {"// note", "comments"},
                {"1", "numbers"},
            },
            {2, 4},
        },
        {
            ".java",
            "@Override\nclass A {\n  String s = \"hi\"; // note\n  static final int MAX = 1;\n  void run() { foo('c'); }\n}\n",
            {
                {"@Override", "attributes"},
                {"class", "keywords"},
                {"String", "warning"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"MAX", "conflict"},
                {"run", "functions"},
                {"foo", "functions"},
                {"'c'", "strings"},
            },
            {1, 5},
        },
        {
            ".kt",
            "fun main() {\n  val s = \"hi $name ${x}\" // note\n}\n",
            {{"fun", "keywords"}, {"main", "functions"}, {"\"hi ", "strings"}, {"$name", "variables"}, {"${", "foreground"}, {"// note", "comments"}},
            {0, 2},
        },
        {
            ".rs",
            "#[derive(Debug)]\nstruct P<'a> { s: &'a str }\n/// doc\nfn main() {\n    let s = \"hi\"; // note\n    let c = 'x';\n    println!(\"{}\", r#\"raw\"#);\n}\n",
            {
                {"#[derive(Debug)]", "attributes"},
                {"struct", "keywords"},
                {"P<", "warning"},
                {"'a", "keywords"},
                {"str }", "warning"},
                {"/// doc", "comments"},
                {"main", "functions"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"'x'", "strings"},
                {"println!", "functions"},
                {"r#\"raw\"#", "strings"},
            },
            {3, 7},
        },
        {
            ".zig",
            "const std = @import(\"std\");\npub fn main() void {\n    const s = \"hi\"; // note\n    const m =\n        \\\\multi\n    ;\n}\n",
            {
                {"@import", "functions"},
                {"fn", "keywords"},
                {"main", "functions"},
                {"void", "warning"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"\\\\multi", "strings"},
            },
            {1, 6},
        },
        {
            ".jai",
            "#import \"Basic\";\nmain :: () {\n    s := #string END\nraw\nEND;\n    print(\"hi\"); // note\n}\n",
            {
                {"#import", "conflict"},
                {"main", "functions"},
                {"#string", "operators"},
                {"raw", "strings"},
                {"END", "tags"},
                {"print", "functions"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
            },
            {1, 6},
        },
        {
            ".py",
            "@dataclass\nclass A:\n    def run(self):\n        s = f\"hi {x}\"  # note\n        return None\n",
            {
                {"@dataclass", "attributes"},
                {"class A", "keywords"},
                {"A:", "warning"},
                {"run", "functions"},
                {"self", "conflict"},
                {"f\"hi", "strings"},
                {"{x}", "foreground"},
                {"# note", "comments"},
                {"None", "conflict"},
            },
            {2, 4},
        },
        {
            ".py",
            "def f(a: Node, b: int) -> typing.Optional:\n" +
                "    x: Item = type(a)\n" +
                "    m = re.match(r'(\\')(\"', b'\\x41(') + rb'\\d'\n" +
                "    match x:\n" +
                "        case \"a\":\n" +
                "            pass\n" +
                "    type Alias = int\n" +
                "    s = f'{x:#x} {d[\"k\"]:>{w}} {(lambda v: v)(1)}'\n" +
                "    d = {\n" +
                "        logging.DEBUG: lg.EVENT_TYPE,\n" +
                "    }\n" +
                "    return (m)\n",
            {
                {"Node", "warning"},
                {"Optional", "warning"},
                {"Item", "warning"},
                {"type(a)", "functions"},
                {"match(r", "functions"},
                {"r'(", "strings"},
                {"\"', b", "strings"},
                {"b'", "strings"},
                {"41(", "conflict"},
                {"rb'", "strings"},
                {"\\d", "strings"},
                {"match x", "keywords"},
                {"case", "keywords"},
                {"\"a\"", "strings"},
                {"type Alias", "keywords"},
                {":#x", "strings"},
                {"\"k\"", "strings"},
                {":>", "strings"},
                {"lambda", "keywords"},
                {"v)(1)", ""},
                {"EVENT_TYPE", ""},
                {"return", "keywords"},
            },
            {0, 11},
        },
        {
            ".kt",
            "data class Point(val value: Int)\nvalue class Id(val v: Long)\nvar size: Int = 0\n    private set(value) { field = value }\nfun f(m: Map<String, Int>) = m.get(\"a\") ?: data.file\n",
            {
                {"data class", "keywords"},
                {"Point", "warning"},
                {"value:", ""},
                {"value class", "keywords"},
                {"Id", "warning"},
                {"set(", "keywords"},
                {"field", ""},
                {"get(", "functions"},
                {"data.", ""},
                {"file\n", ""},
            },
            {-1, -1},
        },
        {
            ".sh",
            "f() {\n" +
                "  x=$(a (b) c)\n" +
                "  case \"$1\" in\n" +
                "    -h|--help|\"\") usage ;;\n" +
                "    x) echo \":)\" ${a/${b}/c} ;;\n" +
                "    *) echo \"${x#*=} ${y:-d}\" ;;\n" +
                "  esac\n" +
                "  echo 'q'\n" +
                "}\n",
            {
                {"f()", "functions"},
                {"case", "keywords"},
                {"in\n", "keywords"},
                {"\"\")", "strings"},
                {") usage", "operators"},
                {"\":)\"", "strings"},
                {"${a/", "variables"},
                {"/c}", "variables"},
                {") echo \"$", "operators"},
                {"#*=", "strings"},
                {":-d", "strings"},
                {"\" ;;", "strings"},
                {"esac", "keywords"},
                {"'q'", "strings"},
            },
            {0, 8},
        },
        {"BUILD", "cc_library(\n    name = \"x\",\n)\n", {{"cc_library", "functions"}, {"name", "variables"}, {"\"x\"", "strings"}}, {0, 2}},
        {
            ".rb",
            "class A\n  def run?\n    s = \"hi #{x}\" # note\n    @v = :sym\n    t = <<~EOS\n      text\n    EOS\n" +
                "    w = %w[a (b] + [s.scan /a\\/(/, 1 << 4] if x =~ %r!(!\n" +
                "    z = y / 2 + f(<<EOF)\nbody (\nEOF\n" +
                "  end\nend\n",
            {
                {"class", "keywords"},
                {"A\n", "warning"},
                {"run?", "functions"},
                {"\"hi ", "strings"},
                {"#{", "foreground"},
                {"# note", "comments"},
                {"@v", "variables"},
                {":sym", "conflict"},
                {"<<~", "operators"},
                {"text", "strings"},
                {"EOS\n", "tags"},
                {"%w", "strings"},
                {"scan", "functions"},
                {"/a\\/", "strings"},
                {"if", "keywords"},
                {"%r!", "strings"},
                {"<< 4", "operators"},
                {"4]", "numbers"},
                {"y / 2", ""},
                {"/ 2", "operators"},
                {"<<EOF", "operators"},
                {"body", "strings"},
                {"EOF\n  end", "tags"},
            },
            {1, 10},
        },
        {".rb", "=begin\ndocs\n=end\nx = 1\n", {{"=begin", "comments"}, {"docs", "comments"}, {"=end", "comments"}, {"1", "numbers"}}, {-1, -1}},
        {".rb", "R = /\n  (a # b\n/x\nf(1)\n", {{"/\n", "strings"}, {"(a # b", "strings"}, {"/x", "strings"}, {"f(", "functions"}, {"1)", "numbers"}}, {-1, -1}},
        {
            ".lua",
            "--[[ long\ncomment ]]\nlocal s = [==[raw]==]\nif s then\n    print(s)\nend\n",
            {{"--[[ long", "comments"}, {"comment ]]", "comments"}, {"local", "keywords"}, {"[==[raw", "strings"}, {"print", "functions"}},
            {3, 4},
        },
        {
            ".php",
            "<html>\n<?php\nfunction f($a) {\n  $s = \"hi $a\"; // note\n  #[Attr]\n  return <<<EOT\n  text\n  EOT;\n}\n?>\n<p>\n",
            {
                {"<html>", ""},
                {"<?php", "conflict"},
                {"function", "keywords"},
                {"f(", "functions"},
                {"$a", "variables"},
                {"\"hi ", "strings"},
                {"// note", "comments"},
                {"#[Attr]", "attributes"},
                {"<<<", "operators"},
                {"text", "strings"},
                {"?>", "conflict"},
                {"<p>", ""},
            },
            {2, 8},
        },
        {
            ".php",
            "<?php\n" +
                "#[AsCommand(name: 'x', list: [1])]\n" +
                "function f(?Foo $a, A|B $b, int ...$c): \\App\\Bar {\n" +
                "  $x = new Collection($a) ?: Cache::get('\\d');\n" +
                "  try { } catch (Exception $e) { return $a instanceof Foo; }\n" +
                "}\n",
            {
                {"#", "attributes"},
                {"AsCommand", "attributes"},
                {"[1]", "foreground"},
                {"Foo $a", "warning"},
                {"A|", "warning"},
                {"B $b", "warning"},
                {"int", "warning"},
                {"\\App\\Bar", "warning"},
                {"Collection", "warning"},
                {"Cache", "warning"},
                {"get(", "functions"},
                {"'\\d'", "strings"},
                {"Exception", "warning"},
                {"Foo;", "warning"},
                {"return", "keywords"},
            },
            {2, 5},
        },
        {
            ".js",
            "class A {}\nconst add = (a, b) => a + b;\nconst s = `t ${x}`; // note\nconst e = <div className=\"a\"></div>;\nconsole.log(NaN);\n",
            {
                {"class", "keywords"},
                {"A {", "warning"},
                {"add", "functions"},
                {"`t ", "strings"},
                {"${", "foreground"},
                {"// note", "comments"},
                {"div", "tags"},
                {"log", "functions"},
                {"NaN", "conflict"},
            },
            {-1, -1},
        },
        {
            ".ts",
            "interface P {\n  x: number\n}\n@Component\nfunction f<T>(a: T): string { return a; }\n",
            {{"interface", "keywords"}, {"P {", "warning"}, {"number", "warning"}, {"@Component", "attributes"}, {"f<", "functions"}, {"string", "warning"}},
            {0, 2},
        },
        {".tsx", "const App = () => <Main title=\"x\" />;\n", {{"App", "functions"}, {"Main", "tags"}, {"\"x\"", "strings"}}, {-1, -1}},
        {
            ".hs",
            "{-# LANGUAGE GADTs #-}\nmodule Main where\nmain :: IO ()\nmain = putStrLn \"hi\" -- note\nok = True || Data.Map.null m\n{- block {- nested -} -}\nc = 'x'\n",
            {
                {"{-#", "conflict"},
                {"module", "keywords"},
                {"Main", "warning"},
                {"main ::", "functions"},
                {"IO", "warning"},
                {"\"hi\"", "strings"},
                {"True", "conflict"},
                {"Data.Map", "warning"},
                {"-- note", "comments"},
                {"{- block", "comments"},
                {"nested -} -}", "comments"},
                {"'x'", "strings"},
            },
            {-1, -1},
        },
        {
            ".ml",
            "let rec fact n = if n = 0 then 1 else n * fact (n - 1) (* note *)\nmodule M = struct\n  let s = {|raw|}\nend\nlet c = 'x'\ntype 'a t = 'a list\n",
            {
                {"let", "keywords"},
                {"fact", "functions"},
                {"(* note *)", "comments"},
                {"M =", "accent_secondary"},
                {"struct", "keywords"},
                {"{|raw|}", "strings"},
                {"'x'", "strings"},
                {"'a", "warning"},
                {"list", "warning"},
            },
            {1, 3},
        },
        {
            ".nix",
            "{ pkgs, ... }:\nlet\n  src = ./src;\n  s = ''\n    hi ${pkgs.x} ''${a#b} '''\n  '';\nin pkgs // { inherit src; }\n",
            {
                {"let", "keywords"},
                {"src =", "variables"},
                {"./src", "links"},
                {"''", "strings"},
                {"${", "foreground"},
                {"''$", "conflict"},
                {"{a#b}", "strings"},
                {"'''", "conflict"},
                {"inherit", "keywords"},
                {"//", "operators"},
            },
            {3, 5},
        },
        {
            ".lisp",
            "#| block |#\n(defun add (a b)\n  #\\a)\n",
            {{"#| block", "comments"}, {"defun", "keywords"}, {"add", "functions"}, {"#\\a", "strings"}},
            {1, 2},
        },
        {
            ".nim",
            "proc add*(a: int): int {.inline.} =\n  ## doc\n  result = a + 1 # note\n#[ block ]#\nlet s = \"\"\"multi\"\"\"\n",
            {
                {"proc", "keywords"},
                {"add", "functions"},
                {"int", "warning"},
                {"{.inline.}", "attributes"},
                {"## doc", "comments"},
                {"result", "conflict"},
                {"# note", "comments"},
                {"#[ block ]#", "comments"},
                {"\"\"\"multi", "strings"},
            },
            {0, 2},
        },
        {
            ".nim",
            "##[\ndocs (\n]##\nproc f(n: var PNode, s: seq[Sym]): Res =\n  x = (n and 0b01'u8) + ord('(')\n",
            {
                {"##[", "comments"},
                {"docs (", "comments"},
                {"PNode", "warning"},
                {"Sym", "warning"},
                {"Res", "warning"},
                {"0b01'u8", "numbers"},
                {"'('", "strings"},
                {") + ord", "foreground"},
            },
            {0, 2},
        },
        {
            ".pas",
            "{$MODE OBJFPC}\nprogram Foo;\n(* block *)\nprocedure Run;\nbegin\n  WriteLn('it''s', #13);\nend;\nbegin\nend.\n",
            {
                {"{$MODE", "conflict"},
                {"program", "keywords"},
                {"Foo", "accent_secondary"},
                {"(* block *)", "comments"},
                {"Run", "functions"},
                {"begin", "keywords"},
                {"'it", "strings"},
                {"''", "conflict"},
                {"#13", "strings"},
            },
            {4, 6},
        },
        {
            ".pas",
            "type TFoo = class(TBase)\nend;\nfunction TFoo.Run(a, b: TItem; c: Integer): Classes.TList;\nvar x: TBar;\nbegin\n  x := a;\nend;\n",
            {
                {"TBase", "warning"},
                {"TFoo.", "warning"},
                {"Run", "functions"},
                {"TItem", "warning"},
                {"Integer", "warning"},
                {"Classes.TList", "warning"},
                {"TBar", "warning"},
                {"x :=", ""},
                {"begin", "keywords"},
            },
            {4, 6},
        },
        {
            ".tf",
            "resource \"a\" \"b\" {\n  ami = \"${var.x}\"\n  user_data = <<-EOF\n    echo hi\n  EOF\n  n = max(1, 2)\n}\n",
            {
                {"resource", "keywords"},
                {"ami", "variables"},
                {"${", "foreground"},
                {"user_data", "variables"},
                {"<<-", "operators"},
                {"echo hi", "strings"},
                {"EOF\n  n", "tags"},
                {"max", "functions"},
            },
            {0, 6},
        },
        {
            ".sm",
            "#import \"Basic\";\nVec :: struct { x: f32; }\nfib :: (n: s64) -> s64 {\n    if n <= 1  return n; // c\n    for 0..<n { print(\"x\\n\"); }\n    s := #string END\n    text\n    END;\n    @note\n}\n",
            {
                {"#import", "conflict"},
                {"Vec", "warning"},
                {"struct", "keywords"},
                {"f32", "warning"},
                {"fib", "functions"},
                {"s64", "warning"},
                {"if", "keywords"},
                {"return", "keywords"},
                {"// c", "comments"},
                {"0", "numbers"},
                {"..<", "operators"},
                {"print", "functions"},
                {"\"x", "strings"},
                {"\\n", "conflict"},
                {"#string", "operators"},
                {"text", "strings"},
                {"END;", "tags"},
                {"@note", "attributes"},
            },
            {2, 9},
        },
        {
            ".sm",
            "Box :: struct { v: *Vec; a: [..] Item; b: [4]Slot; m: HashMap(Key, $V); }\n" +
                "Id :: #type,distinct u32;\n" +
                "make :: (p: Basic.Pool, args: ..Arg) -> *Box, Err {\n" +
                "    for item, i: list { x := Box.{}; y := Cell.[]; }\n" +
                "    s: struct { n: int; }\n" +
                "    q := cast(*Node) p;\n" +
                "    r := cast(Small) q;\n" +
                "    z := sizeOf(Thing) + newArray(10, Elem);\n" +
                "    w := new(Cell(Inner));\n" +
                "    cb: (a: Left) -> Right;\n" +
                "}\n",
            {
                {"Box ::", "warning"},
                {"*Vec", "operators"},
                {"Vec;", "warning"},
                {"[..]", "foreground"},
                {"..] Item", "operators"},
                {"Item;", "warning"},
                {"4]Slot", "numbers"},
                {"Slot", "warning"},
                {"HashMap", "warning"},
                {"Key,", "warning"},
                {"$V", "warning"},
                {"Id ::", "warning"},
                {"#type", "conflict"},
                {"distinct", "keywords"},
                {"u32", "warning"},
                {"make", "functions"},
                {"Basic", ""},
                {"Pool", "warning"},
                {"..Arg", "operators"},
                {"Arg)", "warning"},
                {"-> *", "operators"},
                {"Box, Err", "warning"},
                {"Err", "warning"},
                {"for item", "keywords"},
                {"item,", ""},
                {"list", ""},
                {"Box.{", "warning"},
                {"Cell.[", "warning"},
                {"struct { n", "keywords"},
                {"int;", "warning"},
                {"cast(*", "keywords"},
                {"(*Node", "foreground"},
                {"Node", "warning"},
                {"Small", "warning"},
                {"sizeOf", "functions"},
                {"Thing", "warning"},
                {"10", "numbers"},
                {"Elem", "warning"},
                {"Inner", "warning"},
                {"Left", "warning"},
                {"Right", "warning"},
            },
            {2, 10},
        },
        {
            ".sm",
            "decode :: (s: string) -> cp: u32, size: s64 {\n" +
                "    m: HashMap(u32, Value);\n" +
                "    f: Fixed(s32, n);\n" +
                "    print(\"%\", sizeOf(c) + typeInfo(Thing));\n" +
                "    return .{ a };\n" +
                "}\n",
            {
                {"cp:", ""},
                {"u32", "warning"},
                {"size:", ""},
                {"HashMap", "warning"},
                {"Value", "warning"},
                {"Fixed", "warning"},
                {"n)", ""},
                {"c)", ""},
                {"Thing", "warning"},
                {"return", "keywords"},
            },
            {0, 5},
        },
        {
            ".c",
            "static Vec2 *make(Vec2 v, size_t n) {\n" +
                "    Vec2 *p = (Vec2 *)malloc(n);\n" +
                "    struct stat st;\n" +
                "    pthread_t th;\n" +
                "    x = a * b;\n" +
                "    y = (Vec2)v;\n" +
                "    return \"\\x41\\101\\u00e9\";\n" +
                "}\n",
            {
                {"Vec2 v", "warning"},
                {"v,", ""},
                {"Vec2 *p", "warning"},
                {"(Vec2 *)", "foreground"},
                {"Vec2 *)", "warning"},
                {"st;", ""},
                {"pthread_t", "warning"},
                {"a *", ""},
                {"b;", ""},
                {"Vec2)v", "warning"},
                {"return", "keywords"},
                {"41\\101", "conflict"},
                {"01\\u", "conflict"},
                {"e9\"", "conflict"},
            },
            {0, 7},
        },
        {
            ".c",
            "int len(const Str *s, const char *c);\n#pragma clang loop unroll(disable)\nNode* n = 0;\n",
            {
                {"Str", "warning"},
                {"const Str", "keywords"},
                {"s,", ""},
                {"char", "warning"},
                {"loop", "conflict"},
                {"(disable", "foreground"},
                {"Node", "warning"},
            },
            {-1, -1},
        },
        {
            ".cpp",
            "std::vector<Widget> items;\n" +
                "void draw(const std::string& name, Canvas& c) {\n" +
                "    auto p = std::make_unique<Shape>(1);\n" +
                "    Point origin{0, 0};\n" +
                "    Layout::Row row;\n" +
                "    int n = a < b && c > d;\n" +
                "    return static_cast<int>(n);\n" +
                "}\n",
            {
                {"std::vector", "accent_secondary"},
                {"vector<", "warning"},
                {"Widget>", ""},
                {"const std", "keywords"},
                {"std::string", "accent_secondary"},
                {"string&", "warning"},
                {"Canvas", "warning"},
                {"make_unique", "functions"},
                {"Point", "warning"},
                {"Layout", "warning"},
                {"Row row", "warning"},
                {"a <", ""},
                {"c >", ""},
                {"static_cast", "keywords"},
            },
            {1, 7},
        },
        {
            ".cs",
            "[Obsolete(\"old (x\")]\n" +
                "public Task<Result> Run(List<Item> items, int? count, Node[] nodes) {\n" +
                "    var map = new Dictionary<string, Entry>();\n" +
                "    var w = new StringWriter(value);\n" +
                "    if (o is Widget w2 && assemblyName != null) return (Shape)o;\n" +
                "    var t = typeof(Handler);\n" +
                "    var q = from c in cs join d in ds on c.Id equals d.Id group c by c.Key into g select g;\n" +
                "    return a ? b : c;\n" +
                "}\n",
            {
                {"Obsolete", "attributes"},
                {"\"old (x\"", "strings"},
                {"Task", "warning"},
                {"Result", "warning"},
                {"Run", "functions"},
                {"List", "warning"},
                {"Item", "warning"},
                {"count", ""},
                {"Node", "warning"},
                {"new Dictionary", "keywords"},
                {"Dictionary", "warning"},
                {"string, Entry", "warning"},
                {"Entry", "warning"},
                {"StringWriter", "warning"},
                {"value", ""},
                {"Widget", "warning"},
                {"assemblyName", ""},
                {"Shape", "warning"},
                {"Handler", "warning"},
                {"on c", "keywords"},
                {"equals", "keywords"},
                {"group", "keywords"},
                {"by", "keywords"},
                {"a ?", ""},
            },
            {1, 8},
        },
        {
            ".java",
            "module app.core {\n" +
                "    requires transitive java.sql;\n" +
                "    exports app.api to app.web;\n" +
                "}\n" +
                "public sealed class Shape permits Circle {\n" +
                "    record Point(int x, int y) {}\n" +
                "    void move(Object to, Module module, Rec record) { if (from == to) return; }\n" +
                "}\n",
            {
                {"module app", "keywords"},
                {"requires", "keywords"},
                {"transitive", "keywords"},
                {"exports", "keywords"},
                {"to app", "keywords"},
                {"permits", "keywords"},
                {"record Point", "keywords"},
                {"Point", "warning"},
                {"to,", ""},
                {"module,", ""},
                {"record)", ""},
                {"to)", ""},
            },
            {4, 7},
        },
        {
            ".go",
            "type Server struct {\n" +
                "\tEngine *gin.Engine `json:\"e\"`\n" +
                "\tnames  []string\n" +
                "}\n" +
                "func (s *Server) Run(ctx context.Context, opts ...Option) (n int, err error) {\n" +
                "\tvar buf bytes.Buffer\n" +
                "\tm := make(map[string]Route)\n" +
                "\tp := &Point{X: 1}\n" +
                "\tif r, ok := v.(*Request); ok {\n" +
                "\t\treturn err\n" +
                "\t}\n" +
                "\tx := 0o17 + 1_000 + 0x1p-2 + 2i\n" +
                "\treturn n, nil\n" +
                "}\n",
            {
                {"Engine *", ""},
                {"gin.", "accent_secondary"},
                {"Engine `", "warning"},
                {"string\n", "warning"},
                {"Server)", "warning"},
                {"context.", "accent_secondary"},
                {"Context", "warning"},
                {"Option", "warning"},
                {"n int", ""},
                {"error)", "warning"},
                {"bytes", "accent_secondary"},
                {"Buffer", "warning"},
                {"make", "functions"},
                {"Route", "warning"},
                {"Point", "warning"},
                {"Request", "warning"},
                {"return err", "keywords"},
                {"err\n", ""},
                {"0o17", "numbers"},
                {"1_000", "numbers"},
                {"0x1p-2", "numbers"},
                {"2i", "numbers"},
            },
            {4, 13},
        },
        {
            ".rs",
            "#[cfg(not(target_os = \"macos\"))]\n" +
                "fn run(p: &std::path::Path) -> Option<u8> {\n" +
                "    match crate::util::find(p) {\n" +
                "        Some(x) => Ok(x),\n" +
                "        None => Err(Error::new(\"\\u{FFFD}\")),\n" +
                "    }\n" +
                "}\n",
            {
                {"#[", "attributes"},
                {"cfg", "attributes"},
                {"(not", "foreground"},
                {"not(", "functions"},
                {"\"macos\"", "strings"},
                {"std", "accent_secondary"},
                {"path::", "accent_secondary"},
                {"Path", "warning"},
                {"crate", "keywords"},
                {"util", "accent_secondary"},
                {"Some", "conflict"},
                {"Ok", "conflict"},
                {"None", "conflict"},
                {"Err", "conflict"},
                {"Error", "warning"},
                {"\\u{FFFD}", "conflict"},
            },
            {1, 6},
        },
        {
            ".zig",
            "fn open(a: std.mem.Allocator) error{OutOfMemory}!u32 {\n    return error.OutOfMemory;\n}\n",
            {{"Allocator", "warning"}, {"error.", "keywords"}, {"OutOfMemory;", "conflict"}, {"u32", "warning"}},
            {0, 2},
        },
        {
            ".ts",
            "function f(s: string) {\n" +
                "  const re = /[\"'(]+\\//g, n = a / b / c;\n" +
                "  if (s.match(/^#x=([a-z0-9_-]+)$/)) return /x/.test(s);\n" +
                "  const o = {\n" +
                "    type: `a ${s}\n b`,\n" +
                "    get: map.get(s), d: m.delete(s) ?? x?.type,\n" +
                "  };\n" +
                "  foo(/* note */ s);\n" +
                "}\n",
            {
                {"/[\"'(]", "strings"},
                {"/g", "strings"},
                {"/ b", "operators"},
                {"b /", ""},
                {"/^#x", "strings"},
                {"0-9_-", "strings"},
                {"/x/", "strings"},
                {"test", "functions"},
                {"type:", ""},
                {"get:", ""},
                {"get(s)", "functions"},
                {"delete", "functions"},
                {"type,", ""},
                {"/* note */", "comments"},
            },
            {0, 9},
        },
        {
            ".tsx",
            "const [v, set] = useState<string>(\"\");\nconst ok = a<b && c > d;\nreturn (\n  <div id={`x ${f({a: 1})}`}><b>hi</b></div>\n);\n",
            {{"string>", "warning"}, {"a<b", ""}, {"<b &&", "operators"}, {"div", "tags"}, {"<b>", "foreground"}, {"b>hi", "tags"}, {"div>\n", "tags"}},
            {2, 4},
        },
        {
            ".js",
            "const re = /\"[(]/g;\nx = m.get(k).delete(1) / 2 / 3;\nconst o = {\n  get: 1,\n};\n",
            {{"/\"[(]/g", "strings"}, {"get(k)", "functions"}, {"delete", "functions"}, {"/ 2", "operators"}, {"get:", ""}},
            {2, 4},
        },
    }

    for c in cases {
        testing.expectf(t, supports(&m, c.key), "%s registered", c.key)
        spans := highlight(&m, "", c.src, c.key, context.allocator)
        defer spans_free(spans)
        testing.expectf(t, len(spans) > 0, "%s spans produced", c.key)
        for chk in c.checks {
            got := role_covering(spans, c.src, chk.needle)
            testing.expectf(t, got == chk.role, "%s %q: role %q, want %q", c.key, chk.needle, got, chk.role)
        }
        for i in 1 ..< len(spans) {
            testing.expectf(t, spans[i - 1].end <= spans[i].start, "%s spans overlap or unordered", c.key)
        }
        if c.fold[0] < 0 {
            continue
        }
        folds := fold_ranges(&m, "", c.src, c.key, context.temp_allocator)
        found := false
        for f in folds {
            if f.start_line == c.fold[0] && f.end_line == c.fold[1] {
                found = true
            }
        }
        testing.expectf(t, found, "%s: no fold %v in %v", c.key, c.fold, folds)
    }
}
