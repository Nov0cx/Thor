// Addresses and slices of a local that outlive its frame (`mem/dangling-slice`).
package odinsema

import "core:strings"

import odinsyntax "../syntax"

// The root local of the place `n` and the offset of the expression that takes its address or
// slice, when `n` is `&x`, `&x.f`, `&x[i]` or `x[a:b]` with `x` a by-value local of the procedure.
// A `@(static)` local, a `for &v` variable and a pointer or slice local are left out.
dangling_place :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node) -> (offset: int, name: string, ok: bool) {
    n := n
    for n.green.kind == .Paren_Expr {
        p, _ := odinsyntax.as_paren_expr(n)
        n = odinsyntax.paren_expr_expr(&p) or_return
    }
    #partial switch n.green.kind {
    case .Unary_Expr:
        u, _ := odinsyntax.as_unary_expr(n)
        op   := odinsyntax.unary_expr_op(&u) or_return
        if op.green.kind != .And {
            return
        }
        operand := odinsyntax.unary_expr_operand(&u) or_return
        root    := by_value_root(c, file, operand) or_return
        return int(n.offset), root_name(root), true
    case .Slice_Expr:
        se, _   := odinsyntax.as_slice_expr(n)
        operand := odinsyntax.slice_expr_operand(&se) or_return
        if !fixed_array(c, file, operand) {
            return
        }
        root := by_value_root(c, file, operand) or_return
        return int(n.offset), root_name(root), true
    }
    return
}

// True when assigning to the place `lhs` stores into memory that outlives the frame: a global, a
// named result, or what a pointer or slice parameter points at.
// A named result counts only when `results` is set.
outliving_store :: proc(c: ^Checker, file: File_Id, lhs: odinsyntax.Syntax_Node, results := true) -> bool {
    n               := lhs
    through_pointer := false
    for {
        #partial switch n.green.kind {
        case .Paren_Expr:
            p, _ := odinsyntax.as_paren_expr(n)
            n = odinsyntax.paren_expr_expr(&p) or_return
        case .Deref_Expr:
            d, _ := odinsyntax.as_deref_expr(n)
            n = odinsyntax.deref_expr_operand(&d) or_return
            through_pointer = true
        case .Selector_Expr:
            sel, _   := odinsyntax.as_selector_expr(n)
            _, arrow := odinsyntax.selector_expr_arrow(&sel)
            n = odinsyntax.selector_expr_operand(&sel) or_return
            through_pointer ||= arrow || !inline_record(c, file, n)
        case .Index_Expr:
            ie, _ := odinsyntax.as_index_expr(n)
            n = odinsyntax.index_expr_operand(&ie) or_return
            through_pointer ||= !fixed_array(c, file, n)
        case .Ident:
            r := lookup_name(c, file, odinsyntax.node_text(n), int(n.offset))
            #partial switch r.kind {
            case .Item:
                return true
            case .Local:
                if r.local.kind == .Result {
                    return results && !through_pointer
                }
                if r.local.kind == .Param && through_pointer {
                    t := type_get(&c.table, type_base(&c.table, expr_type(c, file, n).type))
                    #partial switch _ in t {
                    case Pointer_Type, Multi_Pointer_Type, Slice_Type:
                        return true
                    }
                }
                if r.local.kind == .Var && through_pointer {
                    return points_outliving(c, file, n, r.local.name_offset)
                }
            }
            return false
        case:
            return false
        }
    }
}

// True when the pointer or slice local `n`, declared at `name_offset`, is set once by
// `name := init` to memory that outlives the frame: a pointer or slice parameter, a global, or the
// address of a place in one.
@(private = "file")
points_outliving :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node, name_offset: int) -> bool {
    #partial switch _ in type_get(&c.table, type_base(&c.table, expr_type(c, file, n).type)) {
    case Pointer_Type, Multi_Pointer_Type, Slice_Type:
    case:
        return false
    }
    path := node_path(c, file, name_offset)
    decl: odinsyntax.Syntax_Node
    body: odinsyntax.Syntax_Node
    found, has_body := false, false
    #reverse for d in path {
        if !found && d.green.kind == .Value_Decl {
            decl, found = d, true
        } else if found && d.green.kind == .Proc_Lit {
            body, has_body = d, true
            break
        }
    }
    if !found || !has_body || is_constant_decl(decl) {
        return false
    }
    vd, _  := odinsyntax.as_value_decl(decl)
    names  := odinsyntax.value_decl_names(&vd) or_return
    values := odinsyntax.value_decl_values(&vd) or_return
    name_items, value_items := odinsyntax.name_list_names(&names), nil_items(values)
    _, first := odinsyntax.child_iter_next(&name_items)
    if _, more := odinsyntax.child_iter_next(&name_items); !first || more || len(value_items) != 1 {
        return false
    }
    init := strip_parens(value_items[0])
    #partial switch init.green.kind {
    case .Ident:
        r  := lookup_name(c, file, odinsyntax.node_text(init), int(init.offset))
        ok := r.kind == .Item || r.kind == .Local && r.local.kind == .Param
        if !ok {
            return false
        }
    case .Unary_Expr:
        u, _    := odinsyntax.as_unary_expr(init)
        op      := odinsyntax.unary_expr_op(&u) or_return
        operand := odinsyntax.unary_expr_operand(&u) or_return
        if op.green.kind != .And || !outliving_store(c, file, operand, false) {
            return false
        }
    case:
        return false
    }
    return !reassigned(body, odinsyntax.node_text(n))
}

// True when an assignment under `n`, outside nested procedure literals, has the plain name `name`
// as a target.
@(private = "file")
reassigned :: proc(n: odinsyntax.Syntax_Node, name: string) -> bool {
    n := n
    #partial switch n.green.kind {
    case .Proc_Lit:
    // The body the walk starts at is the literal itself.
    case .Assign_Stmt:
        a, _ := odinsyntax.as_assign_stmt(n)
        if lhs, has := odinsyntax.assign_stmt_lhs(&a); has {
            for target in nil_items(lhs) {
                if odinsyntax.node_text(strip_parens(target)) == name {
                    return true
                }
            }
        }
    }
    it := odinsyntax.child_iter(&n, {kinds = ~odinsyntax.Kind_Set{}})
    for child in odinsyntax.child_iter_next(&it) {
        if child.green.kind != .Proc_Lit && reassigned(child, name) {
            return true
        }
    }
    return false
}

// True when `n` is a call that takes `context.temp_allocator`, or a `tprint*` call.
@(private)
temp_call :: proc(n: odinsyntax.Syntax_Node) -> bool {
    if n.green.kind != .Call_Expr {
        return false
    }
    ce, _ := odinsyntax.as_call_expr(n)
    if callee, has := odinsyntax.call_expr_callee(&ce); has {
        text := odinsyntax.node_text(callee)
        if strings.has_suffix(text, "tprint") || strings.has_suffix(text, "tprintf") || strings.has_suffix(text, "tprintln") {
            return true
        }
    }
    list := odinsyntax.call_expr_args(&ce) or_return
    it   := odinsyntax.arg_list_args(&list)
    for arg in odinsyntax.child_iter_next(&it) {
        if strings.has_suffix(odinsyntax.node_text(arg), "context.temp_allocator") {
            return true
        }
    }
    return false
}

// True when `n` is in a procedure whose name has `temp` or `tprint` in it.
@(private)
temp_helper :: proc(n: odinsyntax.Syntax_Node) -> bool {
    for p := n.parent; p != nil; p = p.parent {
        if p.green.kind != .Value_Decl {
            continue
        }
        v, _       := odinsyntax.as_value_decl(p^)
        names, has := odinsyntax.value_decl_names(&v)
        if !has {
            return false
        }
        text := odinsyntax.node_text(odinsyntax.Syntax_Node(names))
        return strings.contains(text, "temp") || strings.contains(text, "tprint")
    }
    return false
}

// True when `n` is in the body of the package-level `main`, whose frame lives as long as the program.
in_package_main :: proc(n: odinsyntax.Syntax_Node) -> bool {
    p := n
    for p.green.kind != .Proc_Lit {
        if p.parent == nil {
            return false
        }
        p = p.parent^
    }
    d := p.parent
    if d != nil && d.green.kind == .Expr_List {
        d = d.parent
    }
    if d == nil || d.green.kind != .Value_Decl || d.parent == nil || d.parent.green.kind != .Root {
        return false
    }
    v, _  := odinsyntax.as_value_decl(d^)
    names := odinsyntax.value_decl_names(&v) or_return
    return odinsyntax.node_text(odinsyntax.Syntax_Node(names)) == "main"
}

// True when a `defer` in the block of `stmt` assigns to the place `target`, which resets it on exit.
cleared_by_defer :: proc(stmt, target: odinsyntax.Syntax_Node) -> bool {
    p := stmt.parent
    if p == nil {
        return false
    }
    want := odinsyntax.node_text(target)
    it   := odinsyntax.child_iter(p, {kinds = ~odinsyntax.Kind_Set{}})
    for sibling in odinsyntax.child_iter_next(&it) {
        if sibling.green.kind == .Defer_Stmt && strings.contains(odinsyntax.node_text(sibling), want) {
            return true
        }
    }
    return false
}

// The name of the identifier `root`.
@(private = "file")
root_name :: proc(root: odinsyntax.Syntax_Node) -> string {
    return odinsyntax.node_text(root)
}

// True when `n` has a fixed array type, which a slice of keeps pointing into the frame.
@(private = "file")
fixed_array :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node) -> bool {
    t := type_get(&c.table, type_base(&c.table, expr_type(c, file, n).type))
    #partial switch _ in t {
    case Array_Type, Enumerated_Array_Type:
        return true
    }
    return false
}

// The identifier at the root of the place `n` when every step from it stays inside the local's own
// storage (a field of a record, an element of a fixed array) and it names a plain local.
@(private = "file")
by_value_root :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node) -> (root: odinsyntax.Syntax_Node, ok: bool) {
    n := n
    for {
        #partial switch n.green.kind {
        case .Paren_Expr:
            p, _ := odinsyntax.as_paren_expr(n)
            n = odinsyntax.paren_expr_expr(&p) or_return
        case .Selector_Expr:
            sel, _ := odinsyntax.as_selector_expr(n)
            if _, arrow := odinsyntax.selector_expr_arrow(&sel); arrow {
                return
            }
            operand := odinsyntax.selector_expr_operand(&sel) or_return
            if !inline_record(c, file, operand) {
                return
            }
            n = operand
        case .Index_Expr:
            ie, _   := odinsyntax.as_index_expr(n)
            operand := odinsyntax.index_expr_operand(&ie) or_return
            if !fixed_array(c, file, operand) {
                return
            }
            n = operand
        case .Ident:
            return n, plain_local(c, file, n)
        case:
            return
        }
    }
}

// True when `n` is a record or a union held by value, whose fields lie in its own storage.
@(private = "file")
inline_record :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node) -> bool {
    t := type_get(&c.table, type_base(&c.table, expr_type(c, file, n).type))
    #partial switch _ in t {
    case Struct_Type, Union_Type:
        return true
    }
    return false
}

// True when the identifier `n` names a variable or named result of a procedure body that is held
// by value in the frame.
@(private = "file")
plain_local :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node) -> bool {
    r := lookup_name(c, file, odinsyntax.node_text(n), int(n.offset))
    if r.kind != .Local || r.local.is_using {
        return false
    }
    if r.local.kind != .Var && r.local.kind != .Result {
        return false
    }
    if static_local(c, file, r.local.name_offset) {
        return false
    }
    t := type_get(&c.table, type_base(&c.table, expr_type(c, file, n).type))
    #partial switch _ in t {
    case Pointer_Type, Multi_Pointer_Type, Slice_Type, Dynamic_Array_Type, Map_Type:
        return false
    }
    return true
}

// True when the local declared at `name_offset` has a `static` attribute.
@(private = "file")
static_local :: proc(c: ^Checker, file: File_Id, name_offset: int) -> bool {
    path := node_path(c, file, name_offset)
    #reverse for d in path {
        if d.green.kind != .Value_Decl {
            continue
        }
        v, _  := odinsyntax.as_value_decl(d)
        attrs := odinsyntax.value_decl_attributes(&v)
        for attr in odinsyntax.child_iter_next(&attrs) {
            if contains_static(attr) {
                return true
            }
        }
        return false
    }
    return false
}

// True when the attribute `n` names or sets `static`.
@(private = "file")
contains_static :: proc(n: odinsyntax.Syntax_Node) -> bool {
    n     := n
    a, _  := odinsyntax.as_attribute(n)
    elems := odinsyntax.attribute_elems(&a)
    for e in odinsyntax.child_iter_next(&elems) {
        text := odinsyntax.node_text(e)
        if text == "static" || (len(text) > 6 && text[:6] == "static" && (text[6] == ' ' || text[6] == '=')) {
            return true
        }
    }
    return false
}
