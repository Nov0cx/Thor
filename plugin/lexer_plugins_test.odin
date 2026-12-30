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
                {"#include", "preprocessor"},
                {"<stdio.h>", "strings"},
                {"MAX", "constants"},
                {"struct", "keywords"},
                {"point", "types"},
                {"int", "types"},
                {"main", "functions"},
                {"'a'", "strings"},
                {"// note", "comments"},
                {"printf", "functions"},
                {"\"hi", "strings"},
                {"\\n", "escapes"},
                {"4", "numbers"},
            },
            {3, 6},
        },
        {
            ".cpp",
            "#include <vector>\nnamespace app {\nclass Widget {};\nauto s = R\"x(raw \"q\")x\";\nint run() { return std::max(1, 2); }\n}\n",
            {
                {"#include", "preprocessor"},
                {"<vector>", "strings"},
                {"namespace", "keywords"},
                {"app", "namespaces"},
                {"Widget", "types"},
                {"R\"x(", "strings"},
                {"raw", "strings"},
                {"std", "namespaces"},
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
                {"A {", "types"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"Serializable", "attributes"},
                {"@\"C:", "strings"},
                {"\"\"", "escapes"},
                {"{n}", "punctuation"},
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
                {"main", "namespaces"},
                {"add", "functions"},
                {"int", "types"},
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
                {"String", "types"},
                {"\"hi\"", "strings"},
                {"// note", "comments"},
                {"MAX", "constants"},
                {"run", "functions"},
                {"foo", "functions"},
                {"'c'", "strings"},
            },
            {1, 5},
        },
        {
            ".kt",
            "fun main() {\n  val s = \"hi $name ${x}\" // note\n}\n",
            {{"fun", "keywords"}, {"main", "functions"}, {"\"hi ", "strings"}, {"$name", "variables"}, {"${", "punctuation"}, {"// note", "comments"}},
            {0, 2},
        },
        {
            ".rs",
            "#[derive(Debug)]\nstruct P<'a> { s: &'a str }\n/// doc\nfn main() {\n    let s = \"hi\"; // note\n    let c = 'x';\n    println!(\"{}\", r#\"raw\"#);\n}\n",
            {
                {"#[derive(Debug)]", "attributes"},
                {"struct", "keywords"},
                {"P<", "types"},
                {"'a", "keywords"},
                {"str }", "types"},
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
                {"void", "types"},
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
                {"#import", "preprocessor"},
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
                {"A:", "types"},
                {"run", "functions"},
                {"self", "constants"},
                {"f\"hi", "strings"},
                {"{x}", "punctuation"},
                {"# note", "comments"},
                {"None", "constants"},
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
                {"Node", "types"},
                {"Optional", "types"},
                {"Item", "types"},
                {"type(a)", "functions"},
                {"match(r", "functions"},
                {"r'(", "strings"},
                {"\"', b", "strings"},
                {"b'", "strings"},
                {"41(", "escapes"},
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
                {"Point", "types"},
                {"value:", ""},
                {"value class", "keywords"},
                {"Id", "types"},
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
        {"BUILD", "cc_library(\n    name = \"x\",\n)\n", {{"cc_library", "functions"}, {"name", "properties"}, {"\"x\"", "strings"}}, {0, 2}},
        {
            ".rb",
            "class A\n  def run?\n    s = \"hi #{x}\" # note\n    @v = :sym\n    t = <<~EOS\n      text\n    EOS\n" +
                "    w = %w[a (b] + [s.scan /a\\/(/, 1 << 4] if x =~ %r!(!\n" +
                "    z = y / 2 + f(<<EOF)\nbody (\nEOF\n" +
                "  end\nend\n",
            {
                {"class", "keywords"},
                {"A\n", "types"},
                {"run?", "functions"},
                {"\"hi ", "strings"},
                {"#{", "punctuation"},
                {"# note", "comments"},
                {"@v", "variables"},
                {":sym", "constants"},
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
            {1, 11},
        },
        {".rb", "=begin\ndocs\n=end\nx = 1\n", {{"=begin", "comments"}, {"docs", "comments"}, {"=end", "comments"}, {"1", "numbers"}}, {-1, -1}},
        {".rb", "R = /\n  (a # b\n/x\nf(1)\n", {{"/\n", "strings"}, {"(a # b", "strings"}, {"/x", "strings"}, {"f(", "functions"}, {"1)", "numbers"}}, {-1, -1}},
        {
            ".lua",
            "--[[ long\ncomment ]]\nlocal s = [==[raw]==]\nif s then\n    print(s)\nend\n",
            {{"--[[ long", "comments"}, {"comment ]]", "comments"}, {"local", "keywords"}, {"[==[raw", "strings"}, {"print", "functions"}},
            {3, 5},
        },
        {".lua", "local f = function()\n  repeat\n    x()\n  until done\nend\n", {{"repeat", "keywords"}}, {1, 3}},
        {".rb", "def a\n  return if x\n  y = 1 unless z\nend\n", {{"unless", "keywords"}}, {0, 3}},
        {".rb", "x = if a\n  1\nend\nr.end\n", {{"if", "keywords"}}, {0, 2}},
        {".rb", "s = <<~DATA\n  #{k || \"l\"}\nDATA\nif ok == ?/\n  1\nend\n", {{"?/", "strings"}}, {3, 5}},
        {".sh", "if [ x ]; then\n  case $a in\n    b) y ;;\n  esac\nfi\n", {{"if", "keywords"}}, {0, 4}},
        {".sh", "if [ x ]; then\n  case $a in\n    b) y ;;\n  esac\nfi\n", {{"esac", "keywords"}}, {1, 3}},
        {".sh", "for f in *; do\n  echo done\ndone\n", {{"do", "keywords"}}, {0, 2}},
        {".pas", "type\n  TFoo = class(TBase)\n    x: Integer;\n  end;\n  TBar = class;\nbegin\nend.\n", {{"TBase", "types"}}, {1, 3}},
        {
            ".php",
            "<html>\n<?php\nfunction f($a) {\n  $s = \"hi $a\"; // note\n  #[Attr]\n  return <<<EOT\n  text\n  EOT;\n}\n?>\n<p>\n",
            {
                {"<html>", ""},
                {"<?php", "preprocessor"},
                {"function", "keywords"},
                {"f(", "functions"},
                {"$a", "variables"},
                {"\"hi ", "strings"},
                {"// note", "comments"},
                {"#[Attr]", "attributes"},
                {"<<<", "operators"},
                {"text", "strings"},
                {"?>", "preprocessor"},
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
                {"[1]", "punctuation"},
                {"Foo $a", "types"},
                {"A|", "types"},
                {"B $b", "types"},
                {"int", "types"},
                {"\\App\\Bar", "types"},
                {"Collection", "types"},
                {"Cache", "types"},
                {"get(", "functions"},
                {"'\\d'", "strings"},
                {"Exception", "types"},
                {"Foo;", "types"},
                {"return", "keywords"},
            },
            {2, 5},
        },
        {
            ".js",
            "class A {}\nconst add = (a, b) => a + b;\nconst s = `t ${x}`; // note\nconst e = <div className=\"a\"></div>;\nconsole.log(NaN);\n",
            {
                {"class", "keywords"},
                {"A {", "types"},
                {"add", "functions"},
                {"`t ", "strings"},
                {"${", "punctuation"},
                {"// note", "comments"},
                {"div", "tags"},
                {"log", "functions"},
                {"NaN", "constants"},
            },
            {-1, -1},
        },
        {
            ".ts",
            "interface P {\n  x: number\n}\n@Component\nfunction f<T>(a: T): string { return a; }\n",
            {{"interface", "keywords"}, {"P {", "types"}, {"number", "types"}, {"@Component", "attributes"}, {"f<", "functions"}, {"string", "types"}},
            {0, 2},
        },
        {".tsx", "const App = () => <Main title=\"x\" />;\n", {{"App", "functions"}, {"Main", "tags"}, {"\"x\"", "strings"}}, {-1, -1}},
        {
            ".hs",
            "{-# LANGUAGE GADTs #-}\nmodule Main where\nmain :: IO ()\nmain = putStrLn \"hi\" -- note\nok = True || Data.Map.null m\n{- block {- nested -} -}\nc = 'x'\n",
            {
                {"{-#", "preprocessor"},
                {"module", "keywords"},
                {"Main", "types"},
                {"main ::", "functions"},
                {"IO", "types"},
                {"\"hi\"", "strings"},
                {"True", "constants"},
                {"Data.Map", "types"},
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
                {"M =", "namespaces"},
                {"struct", "keywords"},
                {"{|raw|}", "strings"},
                {"'x'", "strings"},
                {"'a", "types"},
                {"list", "types"},
            },
            {1, 3},
        },
        {
            ".nix",
            "{ pkgs, ... }:\nlet\n  src = ./src;\n  s = ''\n    hi ${pkgs.x} ''${a#b} '''\n  '';\nin pkgs // { inherit src; }\n",
            {
                {"let", "keywords"},
                {"src =", "properties"},
                {"./src", "links"},
                {"''", "strings"},
                {"${", "punctuation"},
                {"''$", "escapes"},
                {"{a#b}", "strings"},
                {"'''", "escapes"},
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
                {"int", "types"},
                {"{.inline.}", "attributes"},
                {"## doc", "comments"},
                {"result", "constants"},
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
                {"PNode", "types"},
                {"Sym", "types"},
                {"Res", "types"},
                {"0b01'u8", "numbers"},
                {"'('", "strings"},
                {") + ord", "punctuation"},
            },
            {0, 2},
        },
        {
            ".pas",
            "{$MODE OBJFPC}\nprogram Foo;\n(* block *)\nprocedure Run;\nbegin\n  WriteLn('it''s', #13);\nend;\nbegin\nend.\n",
            {
                {"{$MODE", "preprocessor"},
                {"program", "keywords"},
                {"Foo", "namespaces"},
                {"(* block *)", "comments"},
                {"Run", "functions"},
                {"begin", "keywords"},
                {"'it", "strings"},
                {"''", "escapes"},
                {"#13", "strings"},
            },
            {4, 6},
        },
        {
            ".pas",
            "type TFoo = class(TBase)\nend;\nfunction TFoo.Run(a, b: TItem; c: Integer): Classes.TList;\nvar x: TBar;\nbegin\n  x := a;\nend;\n",
            {
                {"TBase", "types"},
                {"TFoo.", "types"},
                {"Run", "functions"},
                {"TItem", "types"},
                {"Integer", "types"},
                {"Classes.TList", "types"},
                {"TBar", "types"},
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
                {"ami", "properties"},
                {"${", "punctuation"},
                {"user_data", "properties"},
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
                {"#import", "preprocessor"},
                {"Vec", "types"},
                {"struct", "keywords"},
                {"f32", "types"},
                {"fib", "functions"},
                {"s64", "types"},
                {"if", "keywords"},
                {"return", "keywords"},
                {"// c", "comments"},
                {"0", "numbers"},
                {"..<", "operators"},
                {"print", "functions"},
                {"\"x", "strings"},
                {"\\n", "escapes"},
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
                {"Box ::", "types"},
                {"*Vec", "operators"},
                {"Vec;", "types"},
                {"[..]", "punctuation"},
                {"..] Item", "operators"},
                {"Item;", "types"},
                {"4]Slot", "numbers"},
                {"Slot", "types"},
                {"HashMap", "types"},
                {"Key,", "types"},
                {"$V", "types"},
                {"Id ::", "types"},
                {"#type", "preprocessor"},
                {"distinct", "keywords"},
                {"u32", "types"},
                {"make", "functions"},
                {"Basic", ""},
                {"Pool", "types"},
                {"..Arg", "operators"},
                {"Arg)", "types"},
                {"-> *", "operators"},
                {"Box, Err", "types"},
                {"Err", "types"},
                {"for item", "keywords"},
                {"item,", ""},
                {"list", ""},
                {"Box.{", "types"},
                {"Cell.[", "types"},
                {"struct { n", "keywords"},
                {"int;", "types"},
                {"cast(*", "keywords"},
                {"(*Node", "punctuation"},
                {"Node", "types"},
                {"Small", "types"},
                {"sizeOf", "functions"},
                {"Thing", "types"},
                {"10", "numbers"},
                {"Elem", "types"},
                {"Inner", "types"},
                {"Left", "types"},
                {"Right", "types"},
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
                {"u32", "types"},
                {"size:", ""},
                {"HashMap", "types"},
                {"Value", "types"},
                {"Fixed", "types"},
                {"n)", ""},
                {"c)", ""},
                {"Thing", "types"},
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
                {"Vec2 v", "types"},
                {"v,", ""},
                {"Vec2 *p", "types"},
                {"(Vec2 *)", "punctuation"},
                {"Vec2 *)", "types"},
                {"st;", ""},
                {"pthread_t", "types"},
                {"a *", ""},
                {"b;", ""},
                {"Vec2)v", "types"},
                {"return", "keywords"},
                {"41\\101", "escapes"},
                {"01\\u", "escapes"},
                {"e9\"", "escapes"},
            },
            {0, 7},
        },
        {
            ".c",
            "int len(const Str *s, const char *c);\n#pragma clang loop unroll(disable)\nNode* n = 0;\n",
            {
                {"Str", "types"},
                {"const Str", "keywords"},
                {"s,", ""},
                {"char", "types"},
                {"loop", "preprocessor"},
                {"(disable", "punctuation"},
                {"Node", "types"},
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
                {"std::vector", "namespaces"},
                {"vector<", "types"},
                {"Widget>", ""},
                {"const std", "keywords"},
                {"std::string", "namespaces"},
                {"string&", "types"},
                {"Canvas", "types"},
                {"make_unique", "functions"},
                {"Point", "types"},
                {"Layout", "types"},
                {"Row row", "types"},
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
                {"Task", "types"},
                {"Result", "types"},
                {"Run", "functions"},
                {"List", "types"},
                {"Item", "types"},
                {"count", ""},
                {"Node", "types"},
                {"new Dictionary", "keywords"},
                {"Dictionary", "types"},
                {"string, Entry", "types"},
                {"Entry", "types"},
                {"StringWriter", "types"},
                {"value", ""},
                {"Widget", "types"},
                {"assemblyName", ""},
                {"Shape", "types"},
                {"Handler", "types"},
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
                {"Point", "types"},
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
                {"gin.", "namespaces"},
                {"Engine `", "types"},
                {"string\n", "types"},
                {"Server)", "types"},
                {"context.", "namespaces"},
                {"Context", "types"},
                {"Option", "types"},
                {"n int", ""},
                {"error)", "types"},
                {"bytes", "namespaces"},
                {"Buffer", "types"},
                {"make", "functions"},
                {"Route", "types"},
                {"Point", "types"},
                {"Request", "types"},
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
                {"(not", "punctuation"},
                {"not(", "functions"},
                {"\"macos\"", "strings"},
                {"std", "namespaces"},
                {"path::", "namespaces"},
                {"Path", "types"},
                {"crate", "keywords"},
                {"util", "namespaces"},
                {"Some", "constants"},
                {"Ok", "constants"},
                {"None", "constants"},
                {"Err", "constants"},
                {"Error", "types"},
                {"\\u{FFFD}", "escapes"},
            },
            {1, 6},
        },
        {
            ".zig",
            "fn open(a: std.mem.Allocator) error{OutOfMemory}!u32 {\n    return error.OutOfMemory;\n}\n",
            {{"Allocator", "types"}, {"error.", "keywords"}, {"OutOfMemory;", "constants"}, {"u32", "types"}},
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
            {{"string>", "types"}, {"a<b", ""}, {"<b &&", "operators"}, {"div", "tags"}, {"<b>", "punctuation"}, {"b>hi", "tags"}, {"div>\n", "tags"}},
            {2, 4},
        },
        {
            ".js",
            "const re = /\"[(]/g;\nx = m.get(k).delete(1) / 2 / 3;\nconst o = {\n  get: 1,\n};\n",
            {{"/\"[(]/g", "strings"}, {"get(k)", "functions"}, {"delete", "functions"}, {"/ 2", "operators"}, {"get:", ""}},
            {2, 4},
        },
        {
            ".c",
            "#if A\n" + "if (x) {\n" + "#else\n" + "if (y) {\n" + "#endif\n" + "}\n" + "#if defined(X)\n" + "char *s = \"a\\\n" + " b\";\n",
            {{"defined", "keywords"}, {"b\";", "strings"}},
            {1, 5},
        },
        {".cc", "namespace a::b {\n" + "auto s = u8R\"x(a)x\";\n" + "}\n", {{"a::b", "namespaces"}, {"u8R\"x(a)x\"", "strings"}}, {0, 2}},
        {
            ".cs",
            "namespace A.B.C;\n" + "var s = $\"{{x}} {y:F2}\";\n" + "if (a) {\n" + "  f();\n" + "}\n",
            {{"A.B.C", "namespaces"}, {"{{", "escapes"}, {"y:", ""}, {"F2", "strings"}},
            {2, 4},
        },
        {
            ".hs",
            "x = a --> b\n" + "-- yes\n" + "f = '\\'' : \"a\\\n" + "   \\b\"\n" + "type family F a\n" + "rec y = family\n",
            {{"-->", "operators"}, {"-- yes", "comments"}, {"'\\''", "strings"}, {"family F", "keywords"}, {"rec", ""}, {"family\n", ""}},
            {-1, -1},
        },
        {
            ".jai",
            "Foo :: struct { x: *Bar; y: Vec(T, Pair(A)); }\n" +
                "f :: (cb: (k: Key) -> Val) -> A, C {\n" +
                "    for x: arr foo(x);\n" +
                "    return cast(*Foo) p;\n" +
                "}\n",
            {
                {"Bar", "types"},
                {"Vec", "types"},
                {"Pair", "types"},
                {"Key", "types"},
                {"Val", "types"},
                {"C {", "types"},
                {"arr", ""},
                {"foo", "functions"},
                {"Foo) p", "types"},
            },
            {1, 4},
        },
        {
            ".java",
            "package a.b.c;\n" + "public @interface Foo {\n" + "}\n" + "int x = when(y);\n",
            {{"a.b.c", "namespaces"}, {"interface", "keywords"}, {"Foo", "types"}, {"when", "functions"}},
            {1, 2},
        },
        {
            ".js",
            "const a = { get: 2, in: 3 };\n" +
                "set.add(1);\n" +
                "this.from = from;\n" +
                "get(url);\n" +
                "const s = 'a\\\n" +
                "if';\n" +
                "class A { get x() {} }\n" +
                "if (a) {} /x\"/.test(b);\n",
            {{"get:", ""}, {"in:", ""}, {"set", ""}, {"from =", ""}, {"get(url", "functions"}, {"if'", "strings"}, {"get x", "keywords"}, {"/x\"/", "strings"}},
            {-1, -1},
        },
        {
            ".ts",
            "const { type } = y;\n" + "export type T = keyof U;\n" + "import a, { b } from \"c\";\n" + "x as Foo;\n" + "foo({ enum: 1 });\n",
            {{"type }", ""}, {"type T", "keywords"}, {"from", "keywords"}, {"as", "keywords"}, {"enum", ""}},
            {-1, -1},
        },
        {
            ".tsx",
            "const a = <p>{t ? <I text={i.n} /> : i.n}</p>;\n" + "const b = <H as=\"h4\" />;\n",
            {{"/> : i", "operators"}, {"i.n}</", ""}, {"p>;", "tags"}, {"as=", ""}},
            {-1, -1},
        },
        {
            ".kt",
            "package a.b.c\n" + "val x = \"y \\\"${f(\n" + "    1,\n" + ")}\\\"\" + z\n" + "fun `a b`() {\n" + "    set(\"a\", 1)\n" + "}\n" + "  private set\n",
            {{"a.b.c", "namespaces"}, {"1,", "numbers"}, {"z", ""}, {"`a b`", "functions"}, {"set(", "functions"}, {"set\n", "keywords"}},
            {4, 6},
        },
        {
            ".ml",
            "let f x = 1\n" + "let g = Some 2\n" + "let rec loop n = Foo.bar Ok\n" + "module M = Map.Make (String)\n",
            {
                {"f x", "functions"},
                {"g =", "variables"},
                {"Some", "constants"},
                {"loop", "functions"},
                {"Foo", "namespaces"},
                {"Ok", "constants"},
                {"M =", "namespaces"},
                {"String", "namespaces"},
            },
            {-1, -1},
        },
        {".nim", "proc `+`*(a: Vec): Vec = Vec(x: 1)\n" + "proc run() = discard\n", {{"`+`", "functions"}, {"Vec(", "types"}, {"run", "functions"}}, {-1, -1}},
        {
            ".pas",
            "type\n" + "{$IFDEF A}\n" + "  TFoo = class(TBar)\n" + "{$ELSE}\n" + "  TFoo = class(TBaz)\n" + "{$ENDIF}\n" + "    x: Integer;\n" + "  end;\n",
            {{"TFoo", "types"}, {"TBar", "types"}, {"Integer", "types"}, {"{$ELSE}", "preprocessor"}},
            {2, 7},
        },
        {
            ".php",
            "<?php\n" + "namespace A\\B;\n" + "$y = \"it $name {$this->f(\"{$w}s\")} $5\";\n" + "$z = MAX_SIZE;\n" + "if ($a) {\n" + "  g();\n" + "}\n",
            {
                {"A\\B", "namespaces"},
                {"$name", "variables"},
                {"$this", "variables"},
                {"f(", "functions"},
                {"$w", "variables"},
                {"s\")}", "strings"},
                {"$5", "strings"},
                {"MAX_SIZE", "constants"},
            },
            {4, 6},
        },
        {
            ".py",
            "class A(Base, x.Other):\n" + "    pass\n" + "try:\n" + "    x\n" + "except ValueError:\n" + "    f\"{{a}} {b:>{w}}\"\n" + "y = \"a\\\n" + "if\"\n",
            {{"Base", "types"}, {"Other", "types"}, {"ValueError", "types"}, {"{{", "escapes"}, {"b:", ""}, {"if\"", "strings"}},
            {-1, -1},
        },
        {
            ".rb",
            "def f(a)\n" +
                "  return a || /.*/ unless a && b\n" +
                "  x = $'.lines + $1\n" +
                "  g({ for: 1 })\n" +
                "  while x\n" +
                "    y\n" +
                "  end\n" +
                "end\n" +
                "M = %r{/\\.{0,2}$}\n" +
                "MAX = Foo::BAR\n" +
                "__END__\n" +
                "- a = b do\n",
            {
                {"/.*/", "strings"},
                {"$'", "variables"},
                {"lines", ""},
                {"$1", "variables"},
                {"for:", "constants"},
                {"while", "keywords"},
                {"{0,2}$}", "strings"},
                {"Foo", "types"},
                {"BAR", "constants"},
                {"do\n", ""},
            },
            {0, 7},
        },
        {
            ".rs",
            "let a = b'x';\n" + "let c = b\"q\";\n" + "let union = br#\"a\"#;\n" + "union Foo { a: u8 }\n" + "let d = '\\'';\n" + "let r#type = 1;\n",
            {
                {"b'x'", "strings"},
                {"b\"q\"", "strings"},
                {"union =", ""},
                {"br#\"a\"#", "strings"},
                {"union Foo", "keywords"},
                {"Foo", "types"},
                {"'\\''", "strings"},
                {"r#type", ""},
            },
            {-1, -1},
        },
        {
            ".sh",
            "f() {\n" +
                "  xargs -r --no-run-if-empty a\n" +
                "  case \"$a\" in\n" +
                "    '' | *[![:lower:]]*) return 1 ;;\n" +
                "    (d|e)*) if (( i++ )); then b; fi ;;\n" +
                "  esac\n" +
                "  dd if=/dev/zero\n" +
                "  nix eval flake#x # note\n" +
                "  echo \"${P-(}${a[$w[1]]}\" $'don\\'t' <<< \"s\"\n" +
                "}\n",
            {
                {"--no-run-if-empty", ""},
                {"return", "keywords"},
                {"if ((", "keywords"},
                {"if=", ""},
                {"esac", "keywords"},
                {"#x", ""},
                {"# note", "comments"},
                {"-(", "strings"},
                {"\\'", "escapes"},
                {"t'", "strings"},
                {"\"s\"", "strings"},
            },
            {0, 9},
        },
        {
            ".zsh",
            "f() {\n" +
                "  if (( #name == 1 )) && [[ $a == (#b)(*[[:space:]]##)* ]] {\n" +
                "    echo a # note\n" +
                "  }\n" +
                "  if { ! g; } {\n" +
                "    b=$h[$c[$d]]\n" +
                "  }\n" +
                "  (( x = 8 | #key ))\n" +
                "  if [[ $a =~ '^[[:space:]]{0,3}-' ]]; then c; fi\n" +
                "  echo last\n" +
                "}\n",
            {{"if ((", "keywords"}, {"#name", ""}, {"#b)", ""}, {"##)", ""}, {"# note", "comments"}, {"#key", ""}, {"echo last", "keywords"}},
            {0, 10},
        },
        {
            ".sh",
            "f() {\n" +
                "  case \"$a\" in\n" +
                "    \\(\\)) b ;;\n" +
                "    {) c ;&\n" +
                "    \\'*) d ;;\n" +
                "  esac\n" +
                "  x=${y//\\}/\\\\\\}} z=${y#\"}\"}\n" +
                "  w=$(g)#h l=\"${o#\"={\"}\"\n" +
                "  (g)# tail\n" +
                "  cat <<\\END\n" +
                "  { $v (\n" +
                "END\n" +
                "}\n",
            {{"esac", "keywords"}, {"${y//", "variables"}, {"#h", ""}, {"# tail", "comments"}, {"\\END", "tags"}, {"$v", "strings"}, {"END\n}", "tags"}},
            {0, 12},
        },
        {".pas", "type\n  T = (&Record, &Class);\nprocedure P;\nbegin\n  x\nend;\n", {{"&Record", ""}, {"procedure", "keywords"}}, {3, 5}},
        {".js", "function f(e) {\n  return/^[^)(]*$/u.test(e)\n}\n", {{"return", "keywords"}, {"/^[", "strings"}, {"test", "functions"}}, {0, 2}},
        {
            ".sm",
            "f :: (a: *T, b: [N] Vec(T)) -> [] *Item, bool {\n" + "    x: Map(K, V);\n" + "    y := cast(T) .Type;\n" + "}\n",
            {{"T,", "types"}, {"N]", ""}, {"Vec", "types"}, {"Item", "types"}, {"bool", "types"}, {"Map", "types"}, {"K,", "types"}, {"Type;", ""}},
            {0, 3},
        },
    }

    for c in cases {
        testing.expectf(t, supports(&m, c.key), "%s registered", c.key)
        spans := highlight(&m, "", c.src, c.key, context.temp_allocator)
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
