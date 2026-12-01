package odinsema

import "core:strconv"
import "core:strings"

import odinsyntax "../syntax"

// An argument of a call and the operand it gives.
@(private)
Call_Arg :: struct {
    node:   odinsyntax.Syntax_Node,
    name:   string, // a named argument; "" when positional
    spread: bool,   // `..x`
    op:     Operand,
}

// The parameter of a procedure type as written: what binding a polymorphic call reads.
@(private)
Param_Info :: struct {
    type:        odinsyntax.Syntax_Node,
    has_type:    bool,
    poly_name:   bool, // the name is `$N` or `$T`
    name_offset: int,  // poly_name: the name after `$`
}

@(private)
call_operand :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node, expected: Type_Id) -> Operand {
    call, _            := odinsyntax.as_call_expr(n)
    callee, has_callee := odinsyntax.call_expr_callee(&call)
    if !has_callee {
        return {}
    }
    temp := scratch_begin(c)
    defer scratch_end(temp)
    args   := make([dynamic]Call_Arg, c.tmp)
    values := make([dynamic]odinsyntax.Syntax_Node, c.tmp)
    if list, ok := odinsyntax.call_expr_args(&call); ok {
        it := odinsyntax.arg_list_args(&list)
        for arg in odinsyntax.child_iter_next(&it) {
            a := Call_Arg{node = arg}
            #partial switch arg.green.kind {
            case .Field_Value:
                fv, _      := odinsyntax.as_field_value(arg)
                name, nok  := odinsyntax.field_value_name(&fv)
                value, vok := odinsyntax.field_value_value(&fv)
                if !nok || !vok {
                    continue
                }
                a.name = odinsyntax.node_text(name)
                a.node = value
            case .Spread_Expr:
                se, _      := odinsyntax.as_spread_expr(arg)
                inner, iok := odinsyntax.spread_expr_expr(&se)
                if !iok {
                    continue
                }
                a.node = inner
                a.spread = true
            }
            if _, err := append(&args, a); !note_alloc(c, err) {
                return {}
            }
            if _, err := append(&values, a.node); !note_alloc(c, err) {
                return {}
            }
        }
    }
    if d, is_directive := odinsyntax.as_directive(callee); is_directive {
        tok, _ := odinsyntax.directive_name(&d)
        return directive_call(c, file, odinsyntax.syntax_token_text(tok), values[:])
    }
    fn := expr_type(c, file, callee)
    #partial switch fn.mode {
    case .Type:
        #partial switch v in type_get(&c.table, type_base(&c.table, fn.type)) {
        case Struct_Type:
            if len(v.params) > 0 {
                eval_args(c, file, args[:], INVALID_TYPE, 0)
                return instantiate(c, fn.type, args[:])
            }
        case Union_Type:
            if len(v.params) > 0 {
                eval_args(c, file, args[:], INVALID_TYPE, 0)
                return instantiate(c, fn.type, args[:])
            }
        }
        if len(args) != 1 {
            return {mode = .Value, type = fn.type}
        }
        if v, ok := const_eval(c, file, args[0].node); ok {
            if converted, cok := const_convert(c, fn.type, v); cok {
                return {mode = .Const, type = fn.type, value = converted}
            }
        }
        return {mode = .Value, type = fn.type}
    case .Builtin:
        if item := checker_item(c, fn.symbol); item != nil {
            return builtin_call(c, file, item.name, fn.type, values[:], expected)
        }
        return builtin_call(c, file, odinsyntax.node_text(callee), fn.type, values[:], expected)
    case .Value, .Const:
        receiver: Maybe(Operand)
        if sel, is_sel := odinsyntax.as_selector_expr(callee); is_sel {
            if _, is_arrow := odinsyntax.selector_expr_arrow(&sel); is_arrow {
                if operand, ok := odinsyntax.selector_expr_operand(&sel); ok {
                    receiver = expr_type(c, file, operand)
                }
            }
        }
        if r, has_receiver := receiver.?; has_receiver {
            if _, err := inject_at(&args, 0, Call_Arg{op = r}); !note_alloc(c, err) {
                return {}
            }
            eval_args(c, file, args[1:], fn.type, 1)
        } else {
            eval_args(c, file, args[:], fn.type, 0)
        }
        return call_value(c, file, fn.type, args[:])
    }
    return {}
}

// Reads the operand of each argument. `first` is the parameter the first argument goes to. An
// argument expects the type of its parameter, by position or by name, of a procedure, or of a group
// when every member agrees on it.
@(private)
eval_args :: proc(c: ^Checker, file: File_Id, args: []Call_Arg, callee: Type_Id, first: int) {
    base        := type_base(&c.table, callee)
    p, is_proc  := type_get(&c.table, base).(Proc_Type)
    g, is_group := type_get(&c.table, base).(Proc_Group_Type)
    for &a, i in args {
        expected := INVALID_TYPE
        if a.name != "" {
            if is_proc {
                if k := param_named(p, a.name); k >= 0 && !has_poly(c, p.params[k].type, 0) {
                    expected = p.params[k].type
                }
            } else if is_group {
                expected = group_named_type(c, g, a.name)
            }
        } else if !a.spread {
            k := first + i
            if is_proc && k < len(p.params) {
                expected = p.params[k].type
            } else if is_group {
                expected = group_slot_type(c, g, k)
            }
        }
        a.op = expr_type(c, file, a.node, expected)
    }
}

// The type every member of a group with a parameter at `slot` takes there; INVALID_TYPE when they differ.
@(private)
group_slot_type :: proc(c: ^Checker, g: Proc_Group_Type, slot: int) -> Type_Id {
    agreed := INVALID_TYPE
    for m in g.members {
        p, ok := type_get(&c.table, type_base(&c.table, m)).(Proc_Type)
        if !ok {
            return INVALID_TYPE
        }
        if slot >= len(p.params) {
            continue
        }
        t := p.params[slot].type
        if t == INVALID_TYPE || has_poly(c, t, 0) || (agreed != INVALID_TYPE && t != agreed) {
            return INVALID_TYPE
        }
        agreed = t
    }
    return agreed
}

// The type every member of a group with a parameter named `name` takes there; INVALID_TYPE when they differ.
@(private)
group_named_type :: proc(c: ^Checker, g: Proc_Group_Type, name: string) -> Type_Id {
    agreed := INVALID_TYPE
    for m in g.members {
        p, ok := type_get(&c.table, type_base(&c.table, m)).(Proc_Type)
        if !ok {
            return INVALID_TYPE
        }
        k := param_named(p, name)
        if k < 0 {
            continue
        }
        t := p.params[k].type
        if t == INVALID_TYPE || has_poly(c, t, 0) || (agreed != INVALID_TYPE && t != agreed) {
            return INVALID_TYPE
        }
        agreed = t
    }
    return agreed
}

// The result of calling a value of type `callee`; no arguments when `args` is nil.
@(private)
call_result :: proc(c: ^Checker, callee: Type_Id) -> Operand {
    return call_value(c, NO_FILE, callee, nil)
}

@(private)
call_value :: proc(c: ^Checker, file: File_Id, callee: Type_Id, args: []Call_Arg) -> Operand {
    base := type_base(&c.table, callee)
    #partial switch v in type_get(&c.table, base) {
    case Proc_Type:
        return proc_call(c, v, base, args)
    case Proc_Group_Type:
        chosen, first_fit := choose_member(c, file, v, args)
        if chosen == INVALID_TYPE {
            if r, ok := group_result(c, v); ok {
                return r
            }
            if first_fit != INVALID_TYPE {
                chosen = first_fit
            } else if len(v.members) > 0 {
                chosen = v.members[0]
            } else {
                return {}
            }
        }
        p, ok := type_get(&c.table, type_base(&c.table, chosen)).(Proc_Type)
        if !ok {
            return {}
        }
        return proc_call(c, p, type_base(&c.table, chosen), args)
    }
    return {}
}

// The member of a procedure group a call picks: the one with the highest score_call. `chosen` is
// INVALID_TYPE when no member takes the arguments or the best score is shared (an ambiguous call).
// `first_fit` is the first member whose parameters take the arguments, whatever their types.
// `file` is where the arguments are; an argument with no operand is read again per member with the
// parameter type as expected, unless `file` is NO_FILE.
@(private)
choose_member :: proc(c: ^Checker, file: File_Id, g: Proc_Group_Type, args: []Call_Arg) -> (chosen, first_fit: Type_Id) {
    best_score := -1
    tied       := false
    for m in g.members {
        p, ok := type_get(&c.table, type_base(&c.table, m)).(Proc_Type)
        if !ok {
            continue
        }
        slots, fits := match_args(c, p, args)
        if !fits {
            continue
        }
        if first_fit == INVALID_TYPE {
            first_fit = m
        }
        s := score_call(c, file, p, args, slots)
        switch {
        case s < 0:
        case s > best_score:
            chosen, best_score, tied = m, s, false
        case s == best_score && m != chosen:
            tied = true
        }
    }
    if tied {
        chosen = INVALID_TYPE
    }
    return
}

// The result the members of a group agree on; false when they differ.
@(private)
group_result :: proc(c: ^Checker, g: Proc_Group_Type) -> (Operand, bool) {
    result := Operand{}
    for m, i in g.members {
        p, ok := type_get(&c.table, type_base(&c.table, m)).(Proc_Type)
        if !ok {
            return {}, false
        }
        r := proc_result(c, p, type_base(&c.table, m))
        if r.optional {
            r = single_value(c, r)
        }
        if i == 0 {
            result = r
        } else if r.mode != result.mode || r.type != result.type {
            return {}, false
        }
    }
    return result, len(g.members) > 0
}

@(private)
proc_call :: proc(c: ^Checker, p: Proc_Type, pid: Type_Id, args: []Call_Arg) -> Operand {
    if !p.generic {
        return proc_result(c, p, pid)
    }
    slots, fits := match_args(c, p, args)
    if !fits {
        return proc_result(c, p, pid)
    }
    env, ok := bind_generic(c, p, args, slots)
    if !ok || len(env) == 0 {
        return proc_result(c, p, pid)
    }
    return generic_result(c, p, env)
}

// The results of procedure type `p`: no value, one, or a Tuple of all of them.
@(private)
proc_result :: proc(c: ^Checker, p: Proc_Type, pid: Type_Id) -> Operand {
    if p.diverging || len(p.results) == 0 {
        return {mode = .No_Value}
    }
    if len(p.results) == 1 {
        return {mode = .Value, type = p.results[0].type}
    }
    optional := p.tags != {}
    if t, ok := c.results[pid]; ok {
        return {mode = .Value, type = t, optional = optional}
    }
    temp := scratch_begin(c)
    defer scratch_end(temp)
    types, terr := make([]Type_Id, len(p.results), c.tmp)
    if !note_alloc(c, terr) {
        return {}
    }
    for r, i in p.results {
        types[i] = r.type
    }
    t := type_tuple(&c.table, types)
    if _, entry, _, err := map_entry(&c.results, pid); note_alloc(c, err) {
        entry^ = t
    }
    return {mode = .Value, type = t, optional = optional}
}

// The results of a polymorphic procedure, read again with its parameters bound.
@(private)
generic_result :: proc(c: ^Checker, p: Proc_Type, env: []Binding) -> Operand {
    node, ok := node_of_kind(c, p.file, p.offset, .Proc_Type)
    if !ok {
        return {}
    }
    pt, _                := odinsyntax.as_proc_type(node)
    results, has_results := odinsyntax.proc_type_results(&pt)
    if p.diverging || !has_results {
        return {mode = .No_Value}
    }
    saved := c.env
    c.env = env
    params := read_params(c, p.file, odinsyntax.Syntax_Node(results))
    c.env = saved
    switch len(params) {
    case 0:
        return {mode = .No_Value}
    case 1:
        return {mode = .Value, type = params[0].type}
    }
    types, err := make([]Type_Id, len(params), c.tmp)
    if !note_alloc(c, err) {
        return {}
    }
    for r, i in params {
        types[i] = r.type
    }
    return {mode = .Value, type = type_tuple(&c.table, types), optional = p.tags != {}}
}

// The parameter each argument goes to; false when the arguments do not fit the parameters.
@(private)
match_args :: proc(c: ^Checker, p: Proc_Type, args: []Call_Arg) -> ([]int, bool) {
    slots, miss := match_slots(c, p, args)
    return slots, miss.kind == .None
}

// Why arguments do not fit the parameters of a procedure.
Call_Problem_Kind :: enum u8 {
    None,
    Missing,                // a parameter with no default gets no argument
    Too_Many,               // a positional argument past the last parameter
    Unknown_Name,           // a named argument that names no parameter
    Duplicate_Name,         // an argument for a parameter that an earlier one fills
    Positional_After_Named, // a positional argument after a named one
}

// The first reason the arguments of a call do not fit.
@(private)
Slot_Miss :: struct {
    kind:  Call_Problem_Kind,
    arg:   int, // the argument; -1 for Missing
    param: int, // Missing: the parameter
}

// The parameter each argument goes to, or the first reason the arguments do not fit.
@(private)
match_slots :: proc(c: ^Checker, p: Proc_Type, args: []Call_Arg) -> ([]int, Slot_Miss) {
    slots, serr   := make([]int, len(args), c.tmp)
    covered, cerr := make([]bool, len(p.params), c.tmp)
    if !note_alloc(c, serr) || !note_alloc(c, cerr) {
        return nil, {kind = .Too_Many, arg = -1}
    }
    pos   := 0
    named := false
    for a, i in args {
        k := -1
        if a.name != "" {
            named = true
            for param, j in p.params {
                if param.name == a.name || (len(param.name) == len(a.name) + 1 && param.name[0] == '$' && param.name[1:] == a.name) {
                    k = j
                    break
                }
            }
            if k < 0 {
                return nil, {kind = .Unknown_Name, arg = i}
            }
            if covered[k] && .Variadic not_in p.params[k].flags {
                return nil, {kind = .Duplicate_Name, arg = i}
            }
        } else if named {
            return nil, {kind = .Positional_After_Named, arg = i}
        } else if pos < len(p.params) {
            k = pos
            if .Variadic not_in p.params[pos].flags {
                pos += 1
            }
        } else if len(p.params) > 0 && (.Variadic in p.params[len(p.params) - 1].flags || .C_Vararg in p.params[len(p.params) - 1].flags) {
            k = len(p.params) - 1
        }
        if k < 0 {
            return nil, {kind = .Too_Many, arg = i}
        }
        slots[i] = k
        covered[k] = true
    }
    for param, j in p.params {
        if !covered[j] && !param.has_default && .Variadic not_in param.flags && .C_Vararg not_in param.flags {
            return nil, {kind = .Missing, arg = -1, param = j}
        }
    }
    return slots, {}
}

// The distance of an argument from the type of its parameter, as the compiler's
// check_distance_between_types measures it: lower is a closer match.
@(private)
Distance :: enum i64 {
    Exact   = 0, // the same type
    Default = 1, // an untyped constant into its default type, or a type into typeid
    Poly    = 2, // a polymorphic parameter
    Convert = 3, // the same underlying type, a union variant, rawptr, an embedded struct, #any_int
    Untyped = 4, // an untyped constant into another type that holds it
    Unknown = 5, // the operand is not known
    Any     = 8, // into `any`
    Max     = 10,
}

// How well arguments match the parameters they go to; -1 when one cannot be passed.
// Each argument adds C*C - d*d for its distance d with C = 3*Distance.Max, as the compiler's
// assign_score_function does, so one far argument costs more than several near ones gain.
// A variadic parameter adds one to the distance.
@(private)
score_call :: proc(c: ^Checker, file: File_Id, p: Proc_Type, args: []Call_Arg, slots: []int) -> int {
    bound: []Proc_Param
    if p.generic {
        env, ok := bind_generic(c, p, args, slots)
        if !ok || !where_holds(c, p, env) {
            return -1
        }
        bound = bound_params(c, p, env)
    }
    scale := 3 * i64(Distance.Max)
    score: i64
    for a, i in args {
        param := p.params[slots[i]]
        d: i64
        if p.generic && has_poly(c, param.type, 0) {
            d = i64(Distance.Poly)
            if slots[i] < len(bound) {
                if t := bound[slots[i]].type; t != INVALID_TYPE && !has_poly(c, t, 0) {
                    bd := assign_distance(c, t, a.op, .Any_Int in param.flags, a.spread)
                    if bd < 0 {
                        return -1
                    }
                    d = max(d, bd)
                }
            }
        } else {
            op := a.op
            if op.mode == .Invalid && file != NO_FILE && a.node.green != nil && !a.spread {
                op = expr_type(c, file, a.node, param.type)
                if op.mode == .Invalid && a.node.green.kind == .Implicit_Selector {
                    return -1
                }
            }
            d = assign_distance(c, param.type, op, .Any_Int in param.flags, a.spread)
            if d < 0 {
                return -1
            }
        }
        if .Variadic in param.flags || .C_Vararg in param.flags {
            d += 1
        }
        score += scale * scale - d * d
    }
    return int(score)
}

// The parameters of a polymorphic procedure read again with `env` bound; nil when they cannot be read.
@(private)
bound_params :: proc(c: ^Checker, p: Proc_Type, env: []Binding) -> []Proc_Param {
    node, ok := node_of_kind(c, p.file, p.offset, .Proc_Type)
    if !ok {
        return nil
    }
    pt, _              := odinsyntax.as_proc_type(node)
    params, has_params := odinsyntax.proc_type_params(&pt)
    if !has_params {
        return nil
    }
    saved := c.env
    c.env = env
    defer c.env = saved
    out := read_params(c, p.file, odinsyntax.Syntax_Node(params))
    return len(out) == len(p.params) ? out : nil
}

// True when a type has a polymorphic parameter in it.
@(private)
has_poly :: proc(c: ^Checker, t: Type_Id, depth: int) -> bool {
    if depth > 16 {
        return false
    }
    #partial switch v in type_get(&c.table, t) {
    case Poly_Param_Type:
        return true
    case Pointer_Type:
        return has_poly(c, v.elem, depth + 1)
    case Multi_Pointer_Type:
        return has_poly(c, v.elem, depth + 1)
    case Slice_Type:
        return has_poly(c, v.elem, depth + 1)
    case Array_Type:
        return v.len < 0 || has_poly(c, v.elem, depth + 1)
    case Enumerated_Array_Type:
        return has_poly(c, v.index, depth + 1) || has_poly(c, v.elem, depth + 1)
    case Dynamic_Array_Type:
        return has_poly(c, v.elem, depth + 1)
    case Map_Type:
        return has_poly(c, v.key, depth + 1) || has_poly(c, v.value, depth + 1)
    case Bit_Set_Type:
        return has_poly(c, v.elem, depth + 1)
    case Matrix_Type:
        return has_poly(c, v.elem, depth + 1)
    case Simd_Type:
        return has_poly(c, v.elem, depth + 1)
    case Soa_Type:
        return has_poly(c, v.elem, depth + 1)
    case Named_Type:
        if inst, ok := c.instances[t]; ok {
            for a in inst.args {
                if a.mode == .Type && has_poly(c, a.type, depth + 1) {
                    return true
                }
            }
        }
    }
    return false
}

// The element type a spread argument passes.
@(private)
spread_elem :: proc(c: ^Checker, t: Type_Id) -> Type_Id {
    #partial switch v in type_get(&c.table, type_base(&c.table, t)) {
    case Slice_Type:
        return v.elem
    case Array_Type:
        return v.elem
    case Dynamic_Array_Type:
        return v.elem
    }
    return INVALID_TYPE
}

// The Distance of an operand from a parameter of type `to`; -1 when it cannot be passed.
@(private)
assign_distance :: proc(c: ^Checker, to: Type_Id, op: Operand, any_int, spread: bool) -> i64 {
    t    := &c.table
    from := op.type
    if spread {
        from = spread_elem(c, from)
    }
    if to == INVALID_TYPE || op.mode == .Invalid {
        return i64(Distance.Unknown)
    }
    tb     := type_base(t, to)
    to_any := false
    if b, ok := type_get(t, tb).(Basic_Type); ok {
        to_any = b.kind == .Any
        if op.mode == .Type {
            return b.kind == .Typeid ? i64(Distance.Default) : -1
        }
    } else if op.mode == .Type {
        return -1
    }
    if from == INVALID_TYPE {
        return i64(Distance.Unknown)
    }
    if from == to {
        return i64(Distance.Exact)
    }
    fb := type_base(t, from)
    if u, ok := type_get(t, from).(Untyped_Type); ok {
        if untyped_holds(c, u.kind, to, op.value) {
            return to == type_default(t, from) ? i64(Distance.Default) : i64(Distance.Untyped)
        }
        return to_any ? i64(Distance.Any) : -1
    }
    if type_underlying(t, to) == type_underlying(t, from) {
        return i64(Distance.Convert)
    }
    if any_int && type_is_integer(t, to) {
        // `#any_int` takes any integer and any enum.
        if _, is_enum := type_get(t, fb).(Enum_Type); is_enum || type_is_integer(t, from) {
            return i64(Distance.Convert)
        }
    }
    if to_any {
        return i64(Distance.Any)
    }
    #partial switch v in type_get(t, tb) {
    case Basic_Type:
        if v.kind == .Rawptr {
            #partial switch f in type_get(t, fb) {
            case Pointer_Type, Multi_Pointer_Type:
                return i64(Distance.Convert)
            case Basic_Type:
                // A distinct `rawptr` (`HANDLE`).
                if f.kind == .Rawptr {
                    return i64(Distance.Convert)
                }
            }
        }
    case Union_Type:
        for variant in v.variants {
            if variant == from || type_underlying(t, variant) == type_underlying(t, from) {
                return i64(Distance.Convert)
            }
        }
    case Proc_Type:
        if _, ok := type_get(t, fb).(Proc_Type); ok {
            return i64(Distance.Convert)
        }
    case Pointer_Type:
        // `^[6]f32` is `^Matrix` when `Matrix :: [6]f32` is not distinct.
        if f, ok := type_get(t, fb).(Pointer_Type); ok && (embeds(c, f.elem, v.elem) || type_underlying(t, f.elem) == type_underlying(t, v.elem)) {
            return i64(Distance.Convert)
        }
    case Multi_Pointer_Type:
        if f, ok := type_get(t, fb).(Multi_Pointer_Type); ok && type_underlying(t, f.elem) == type_underlying(t, v.elem) {
            return i64(Distance.Convert)
        }
    case Slice_Type:
        if f, ok := type_get(t, fb).(Slice_Type); ok && type_underlying(t, f.elem) == type_underlying(t, v.elem) {
            return i64(Distance.Convert)
        }
    }
    // A struct with a `using` field of type `to` converts to it.
    if _, is_struct := type_get(t, fb).(Struct_Type); is_struct && embeds(c, from, to) {
        return i64(Distance.Convert)
    }
    return -1
}

// True when an untyped constant of `kind` with `value` can be passed as type `to`. An integer
// target must hold the value; a float constant goes into an integer only when it is integral.
@(private)
untyped_holds :: proc(c: ^Checker, kind: Untyped_Kind, to: Type_Id, value: Const_Value) -> bool {
    t := &c.table
    switch kind {
    case .Int, .Rune:
        if type_is_integer(t, to) {
            return integer_holds(c, to, value)
        }
        return type_is_numeric(t, to)
    case .Float:
        if type_is_integer(t, to) {
            f, is_float := value.(f64)
            if !is_float {
                return value == nil || integer_holds(c, to, value)
            }
            if f < -9.2e18 || f > 9.2e18 || f64(i64(f)) != f {
                return false
            }
            return integer_holds(c, to, i64(f))
        }
        return type_is_float(t, to) || type_is_complex(t, to) || type_is_quaternion(t, to)
    case .Complex, .Quaternion:
        return type_is_complex(t, to) || type_is_quaternion(t, to)
    case .String:
        return type_is_string(t, to)
    case .Bool:
        return type_is_boolean(t, to)
    case .Nil:
        #partial switch v in type_get(t, type_base(t, to)) {
        case Pointer_Type, Multi_Pointer_Type, Slice_Type, Dynamic_Array_Type, Map_Type, Proc_Type, Union_Type:
            return true
        case Basic_Type:
            #partial switch v.kind {
            case .Rawptr, .Cstring, .Cstring16, .Any, .Typeid:
                return true
            }
        }
        return false
    case .Uninit:
        return true
    }
    return false
}

// True when the integer type `to` holds the constant `value`; a value or a bound that is not known holds.
@(private)
integer_holds :: proc(c: ^Checker, to: Type_Id, value: Const_Value) -> bool {
    v: i64
    #partial switch x in value {
    case i64:
        v = x
    case rune:
        v = i64(x)
    case:
        return true
    }
    lo, hi, ok := integer_bounds(c, to)
    if !ok {
        return v >= 0 || !basic_unsigned(c, to)
    }
    return v >= lo && v <= hi
}

// True when `t` is an unsigned integer type.
@(private)
basic_unsigned :: proc(c: ^Checker, t: Type_Id) -> bool {
    b, ok := type_get(&c.table, type_base(&c.table, t)).(Basic_Type)
    if !ok {
        return false
    }
    #partial switch b.kind {
    case .Uint, .U8, .U16, .U32, .U64, .U128, .Uintptr, .U16le, .U32le, .U64le, .U128le, .U16be, .U32be, .U64be, .U128be:
        return true
    }
    return false
}

// True when a struct embeds `inner` through `using` fields.
@(private)
embeds :: proc(c: ^Checker, outer, inner: Type_Id) -> bool {
    budget := USING_VISITS
    return embeds_at(c, outer, inner, 0, &budget)
}

@(private = "file")
embeds_at :: proc(c: ^Checker, outer, inner: Type_Id, depth: int, budget: ^int) -> bool {
    if depth > USING_DEPTH || budget^ <= 0 {
        return false
    }
    budget^ -= 1
    s, ok := type_get(&c.table, deref_base(c, outer)).(Struct_Type)
    if !ok {
        return false
    }
    for f in s.fields {
        if !f.is_using && !f.is_subtype {
            continue
        }
        if f.type == inner || type_underlying(&c.table, f.type) == type_underlying(&c.table, inner) {
            return true
        }
        if p, is_ptr := type_get(&c.table, type_base(&c.table, f.type)).(Pointer_Type); is_ptr && p.elem == inner {
            return true
        }
        if embeds_at(c, f.type, inner, depth + 1, budget) {
            return true
        }
    }
    return false
}

// The parameters of a Param_List as written, in the order read_params gives them.
@(private)
param_infos :: proc(c: ^Checker, list: odinsyntax.Syntax_Node) -> []Param_Info {
    list := list
    out  := make([dynamic]Param_Info, c.tmp)
    it   := odinsyntax.child_iter(&list, {kinds = {.Field}})
    for field in odinsyntax.child_iter_next(&it) {
        f, _ := odinsyntax.as_field(field)
        base := Param_Info{name_offset = -1}
        base.type, base.has_type = odinsyntax.field_type(&f)
        names, has_names := odinsyntax.field_names(&f)
        if !has_names {
            if _, err := append(&out, base); !note_alloc(c, err) {
                return nil
            }
            continue
        }
        nit := odinsyntax.name_list_names(&names)
        for name in odinsyntax.child_iter_next(&nit) {
            info := base
            if pt, is_poly := odinsyntax.as_poly_type(name); is_poly {
                if ident, ok := odinsyntax.poly_type_name(&pt); ok {
                    info.poly_name = true
                    info.name_offset = int(ident.offset)
                }
            }
            if _, err := append(&out, info); !note_alloc(c, err) {
                return nil
            }
        }
    }
    return out[:]
}

// Binds the polymorphic parameters of `p` from the arguments. False when an argument does not fit
// the shape of its parameter: `[]$T` against a map.
@(private)
bind_generic :: proc(c: ^Checker, p: Proc_Type, args: []Call_Arg, slots: []int) -> ([]Binding, bool) {
    node, ok := node_of_kind(c, p.file, p.offset, .Proc_Type)
    if !ok {
        return nil, true
    }
    pt, _              := odinsyntax.as_proc_type(node)
    params, has_params := odinsyntax.proc_type_params(&pt)
    if !has_params {
        return nil, true
    }
    infos := param_infos(c, odinsyntax.Syntax_Node(params))
    env   := make([dynamic]Binding, c.tmp)
    saved := c.env
    defer c.env = saved
    for a, i in args {
        k := slots[i]
        if k >= len(infos) {
            continue
        }
        info := infos[k]
        if info.poly_name {
            bound := Operand{}
            #partial switch a.op.mode {
            case .Type:
                bound = {mode = .Type, type = a.op.type}
            case .Const:
                bound = {mode = .Const, type = a.op.type, value = a.op.value}
            case .Value:
                bound = {mode = .Const, type = type_default(&c.table, a.op.type)}
            case:
                continue
            }
            if _, err := append(&env, Binding{local_symbol(p.file, info.name_offset), bound}); !note_alloc(c, err) {
                return nil, false
            }
            if info.has_type && a.op.mode == .Type {
                if spec, has_spec := typeid_specialization(info.type); has_spec {
                    if !unify(c, p.file, spec, a.op.type, &env) {
                        return nil, false
                    }
                }
            } else if info.has_type && strings.contains_rune(odinsyntax.node_text(info.type), '$') {
                // `$x: $T` binds `T` to the default type of the constant.
                if !unify(c, p.file, info.type, type_default(&c.table, a.op.type), &env) {
                    return nil, false
                }
            }
            continue
        }
        if !info.has_type || !strings.contains_rune(odinsyntax.node_text(info.type), '$') {
            continue
        }
        type_node := info.type
        arg       := type_default(&c.table, a.op.type)
        if e, is_ellipsis := odinsyntax.as_ellipsis_type(type_node); is_ellipsis {
            elem, eok := odinsyntax.ellipsis_type_elem(&e)
            if !eok {
                continue
            }
            type_node = elem
            if a.spread {
                arg = spread_elem(c, arg)
            }
        }
        if a.op.mode == .Type || !unify(c, p.file, type_node, arg, &env) {
            return nil, false
        }
    }
    return env[:], true
}

// The type after `/` in `typeid/T`.
@(private)
typeid_specialization :: proc(n: odinsyntax.Syntax_Node) -> (odinsyntax.Syntax_Node, bool) {
    n := n
    if t, ok := odinsyntax.as_typeid_type(n); ok {
        return odinsyntax.typeid_type_specialization(&t)
    }
    if b, ok := odinsyntax.as_binary_expr(n); ok {
        if lhs, lok := odinsyntax.binary_expr_lhs(&b); lok && lhs.green.kind == .Typeid_Type {
            return odinsyntax.binary_expr_rhs(&b)
        }
    }
    return {}, false
}

// True when type `a` and type `b` are the same for a parameter with no polymorphic part.
@(private)
same_type :: proc(c: ^Checker, a, b: Type_Id) -> bool {
    return a == b || type_underlying(&c.table, a) == type_underlying(&c.table, b)
}

@(private)
bind_poly :: proc(c: ^Checker, file: File_Id, ident: odinsyntax.Syntax_Node, op: Operand, env: ^[dynamic]Binding) -> bool {
    sym := local_symbol(file, int(ident.offset))
    for b in env {
        if b.symbol == sym {
            return true
        }
    }
    _, err := append(env, Binding{sym, op})
    return note_alloc(c, err)
}

// Matches a parameter type expression against an argument type and binds its `$T` and `$N`.
// False when the shapes differ.
@(private)
unify :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node, arg: Type_Id, env: ^[dynamic]Binding) -> bool {
    if arg == INVALID_TYPE || c.depth >= EXPR_DEPTH {
        c.cut += 1
        dep_taint(c)
        return true
    }
    c.depth += 1
    defer c.depth -= 1
    n := n
    t := &c.table
    if !strings.contains_rune(odinsyntax.node_text(n), '$') {
        c.env = env[:]
        want := type_expr(c, file, n)
        return want == INVALID_TYPE || has_poly(c, want, 0) || same_type(c, want, arg)
    }
    base := type_base(t, arg)
    // A `$T` of the body around the call matches by its specialization.
    if pp, is_poly := type_get(t, base).(Poly_Param_Type); is_poly && n.green.kind != .Poly_Type && n.green.kind != .Paren_Expr {
        return pp.specialization == INVALID_TYPE || unify(c, file, n, pp.specialization, env)
    }
    #partial switch n.green.kind {
    case .Poly_Type:
        pt, _     := odinsyntax.as_poly_type(n)
        ident, ok := odinsyntax.poly_type_name(&pt)
        if !ok {
            return true
        }
        if !bind_poly(c, file, odinsyntax.Syntax_Node(ident), {mode = .Type, type = arg}, env) {
            return false
        }
        if spec, has_spec := odinsyntax.poly_type_specialization(&pt); has_spec {
            return unify(c, file, spec, arg, env)
        }
        return true
    case .Paren_Expr:
        p, _      := odinsyntax.as_paren_expr(n)
        inner, ok := odinsyntax.paren_expr_expr(&p)
        return !ok || unify(c, file, inner, arg, env)
    case .Pointer_Type:
        v, ok     := type_get(t, base).(Pointer_Type)
        p, _      := odinsyntax.as_pointer_type(n)
        elem, eok := odinsyntax.pointer_type_elem(&p)
        return ok && (!eok || unify(c, file, elem, v.elem, env))
    case .Multi_Pointer_Type:
        v, ok     := type_get(t, base).(Multi_Pointer_Type)
        p, _      := odinsyntax.as_multi_pointer_type(n)
        elem, eok := odinsyntax.multi_pointer_type_elem(&p)
        return ok && (!eok || unify(c, file, elem, v.elem, env))
    case .Dynamic_Array_Type:
        // `[dynamic; N]T` has a fixed capacity, which no checked type has.
        for child in odinsyntax.green_children(n.green) {
            if tok, is_token := odinsyntax.element_token(child); is_token && tok.kind == .Semicolon {
                return false
            }
        }
        v, ok     := type_get(t, base).(Dynamic_Array_Type)
        d, _      := odinsyntax.as_dynamic_array_type(n)
        elem, eok := odinsyntax.dynamic_array_type_elem(&d)
        return ok && (!eok || unify(c, file, elem, v.elem, env))
    case .Array_Type:
        a, _              := odinsyntax.as_array_type(n)
        elem, eok         := odinsyntax.array_type_elem(&a)
        len_node, has_len := odinsyntax.array_type_len(&a)
        #partial switch v in type_get(t, base) {
        case Slice_Type:
            return !has_len && (!eok || unify(c, file, elem, v.elem, env))
        case Array_Type:
            if !has_len {
                return false
            }
            if lp, is_poly := odinsyntax.as_poly_type(len_node); is_poly {
                if ident, iok := odinsyntax.poly_type_name(&lp); iok && v.len >= 0 {
                    if !bind_poly(c, file, odinsyntax.Syntax_Node(ident), {mode = .Const, type = type_basic(.Int), value = v.len}, env) {
                        return false
                    }
                }
            } else if v.len >= 0 && !strings.contains_rune(odinsyntax.node_text(len_node), '$') {
                c.env = env[:]
                if want, known := const_eval(c, file, len_node); known {
                    if n, is_int := want.(i64); is_int && n != v.len {
                        return false
                    }
                }
            }
            return !eok || unify(c, file, elem, v.elem, env)
        case Enumerated_Array_Type:
            return has_len && unify(c, file, len_node, v.index, env) && (!eok || unify(c, file, elem, v.elem, env))
        }
        return false
    case .Map_Type:
        v, ok := type_get(t, base).(Map_Type)
        if !ok {
            return false
        }
        m, _ := odinsyntax.as_map_type(n)
        if key, kok := odinsyntax.map_type_key(&m); kok && !unify(c, file, key, v.key, env) {
            return false
        }
        value, vok := odinsyntax.map_type_value(&m)
        return !vok || unify(c, file, value, v.value, env)
    case .Bit_Set_Type:
        v, ok := type_get(t, base).(Bit_Set_Type)
        if !ok {
            return false
        }
        b, _ := odinsyntax.as_bit_set_type(n)
        if elem, eok := odinsyntax.bit_set_type_elem(&b); eok && !v.range && !unify(c, file, elem, v.elem, env) {
            return false
        }
        backing, bok := odinsyntax.bit_set_type_backing(&b)
        return !bok || v.backing == INVALID_TYPE || unify(c, file, backing, v.backing, env)
    case .Matrix_Type:
        v, ok := type_get(t, base).(Matrix_Type)
        if !ok {
            return false
        }
        m, _ := odinsyntax.as_matrix_type(n)
        if rows, rok := odinsyntax.matrix_type_rows(&m); rok {
            bind_length(c, file, rows, v.rows, env)
        }
        if cols, cok := odinsyntax.matrix_type_columns(&m); cok {
            bind_length(c, file, cols, v.cols, env)
        }
        elem, eok := odinsyntax.matrix_type_elem(&m)
        return !eok || unify(c, file, elem, v.elem, env)
    case .Tag_Expr:
        tag, _    := odinsyntax.as_tag_expr(n)
        inner, ok := odinsyntax.tag_expr_expr(&tag)
        if !ok {
            return true
        }
        #partial switch v in type_get(t, base) {
        case Soa_Type:
            #partial switch inner.green.kind {
            case .Array_Type:
                a, _              := odinsyntax.as_array_type(inner)
                elem, eok         := odinsyntax.array_type_elem(&a)
                len_node, has_len := odinsyntax.array_type_len(&a)
                if has_len ? v.kind != .Array : v.kind != .Slice {
                    return false
                }
                if has_len {
                    bind_length(c, file, len_node, v.len, env)
                }
                return !eok || unify(c, file, elem, v.elem, env)
            case .Dynamic_Array_Type:
                d, _      := odinsyntax.as_dynamic_array_type(inner)
                elem, eok := odinsyntax.dynamic_array_type_elem(&d)
                return v.kind == .Dynamic && (!eok || unify(c, file, elem, v.elem, env))
            }
            return false
        case Simd_Type:
            a, is_array := odinsyntax.as_array_type(inner)
            if !is_array {
                return false
            }
            if len_node, has_len := odinsyntax.array_type_len(&a); has_len {
                bind_length(c, file, len_node, v.len, env)
            }
            elem, eok := odinsyntax.array_type_elem(&a)
            return !eok || unify(c, file, elem, v.elem, env)
        }
        if d, has_directive := odinsyntax.tag_expr_directive(&tag); has_directive {
            if name := strings.trim_space(odinsyntax.node_text(d)); name == "#soa" || name == "#simd" {
                return false
            }
        }
        return unify(c, file, inner, arg, env)
    case .Proc_Type:
        v, ok := type_get(t, base).(Proc_Type)
        if !ok {
            return false
        }
        pt, _ := odinsyntax.as_proc_type(n)
        if params, has_params := odinsyntax.proc_type_params(&pt); has_params {
            if !unify_fields(c, file, odinsyntax.Syntax_Node(params), v.params, env) {
                return false
            }
        }
        if results, has_results := odinsyntax.proc_type_results(&pt); has_results {
            return unify_fields(c, file, odinsyntax.Syntax_Node(results), v.results, env)
        }
        return true
    case .Call_Expr:
        inst, ok := c.instances[arg]
        if !ok {
            return false
        }
        call, _     := odinsyntax.as_call_expr(n)
        callee, cok := odinsyntax.call_expr_callee(&call)
        if !cok {
            return true
        }
        c.env = env[:]
        if g := expr_type(c, file, callee); g.mode != .Type || g.type != inst.generic {
            return false
        }
        list, lok := odinsyntax.call_expr_args(&call)
        if !lok {
            return true
        }
        it := odinsyntax.arg_list_args(&list)
        i  := 0
        for a in odinsyntax.child_iter_next(&it) {
            defer i += 1
            if i >= len(inst.args) {
                break
            }
            ia := inst.args[i]
            if pt, is_poly := odinsyntax.as_poly_type(a); is_poly && ia.mode == .Const {
                if ident, iok := odinsyntax.poly_type_name(&pt); iok && !bind_poly(c, file, odinsyntax.Syntax_Node(ident), ia, env) {
                    return false
                }
                continue
            }
            if ia.mode == .Type && !unify(c, file, a, ia.type, env) {
                return false
            }
        }
        return true
    }
    return true
}

// Matches the fields of a parameter or result list against the checked parameters of a procedure
// type. A list of another length binds nothing and fits.
@(private = "file")
unify_fields :: proc(c: ^Checker, file: File_Id, list: odinsyntax.Syntax_Node, params: []Proc_Param, env: ^[dynamic]Binding) -> bool {
    infos := param_infos(c, list)
    if len(infos) != len(params) {
        return true
    }
    for info, i in infos {
        if !info.has_type || !strings.contains_rune(odinsyntax.node_text(info.type), '$') {
            continue
        }
        if !unify(c, file, info.type, params[i].type, env) {
            return false
        }
    }
    return true
}

// Binds `$N` of a length to `value`.
@(private)
bind_length :: proc(c: ^Checker, file: File_Id, n: odinsyntax.Syntax_Node, value: i64, env: ^[dynamic]Binding) {
    pt, is_poly := odinsyntax.as_poly_type(n)
    if !is_poly || value < 0 {
        return
    }
    if ident, ok := odinsyntax.poly_type_name(&pt); ok {
        bind_poly(c, file, odinsyntax.Syntax_Node(ident), {mode = .Const, type = type_basic(.Int), value = value}, env)
    }
}

// `List(int)`: the instance of a polymorphic record, made once per checker for each list of arguments.
// The default value of each parameter of a polymorphic record, one entry per name; a node with no
// green when a parameter has none. Nil when the parameters cannot be read.
@(private = "file")
record_param_defaults :: proc(c: ^Checker, file: File_Id, offset: int, kind: odinsyntax.Syntax_Kind, count: int) -> []odinsyntax.Syntax_Node {
    record, ok := node_of_kind(c, file, offset, kind)
    if !ok {
        return nil
    }
    list: odinsyntax.Param_List
    has_list := false
    if kind == .Struct_Type {
        st, _ := odinsyntax.as_struct_type(record)
        list, has_list = odinsyntax.struct_type_params(&st)
    } else {
        ut, _ := odinsyntax.as_union_type(record)
        list, has_list = odinsyntax.union_type_params(&ut)
    }
    if !has_list {
        return nil
    }
    out    := make([dynamic]odinsyntax.Syntax_Node, c.tmp)
    fields := odinsyntax.param_list_fields(&list)
    for field in odinsyntax.child_iter_next(&fields) {
        f, _   := odinsyntax.as_field(field)
        def, _ := odinsyntax.field_default(&f)
        n      := 1
        if names, has_names := odinsyntax.field_names(&f); has_names {
            n = 0
            it := odinsyntax.name_list_names(&names)
            for _ in odinsyntax.child_iter_next(&it) {
                n += 1
            }
        }
        for _ in 0 ..< n {
            if _, err := append(&out, def); !note_alloc(c, err) {
                return nil
            }
        }
    }
    return len(out) == count ? out[:] : nil
}

@(private)
instantiate :: proc(c: ^Checker, generic: Type_Id, args: []Call_Arg) -> Operand {
    named, is_named := type_get(&c.table, generic).(Named_Type)
    if !is_named {
        return {mode = .Type, type = generic}
    }
    params: []Proc_Param
    record_file: File_Id
    record_offset: int
    kind: odinsyntax.Syntax_Kind
    #partial switch v in type_get(&c.table, type_underlying(&c.table, generic)) {
    case Struct_Type:
        params, record_file, record_offset, kind = v.params, v.file, v.offset, .Struct_Type
    case Union_Type:
        params, record_file, record_offset, kind = v.params, v.file, v.offset, .Union_Type
    case:
        return {mode = .Type, type = generic}
    }
    ops, oerr := make([]Operand, len(params), c.tmp)
    if !note_alloc(c, oerr) {
        return {}
    }
    bindings := make([dynamic]Binding, c.tmp)
    pos      := 0
    for a in args {
        k := -1
        if a.name != "" {
            for p, j in params {
                if p.name == a.name || (len(p.name) > 0 && p.name[0] == '$' && p.name[1:] == a.name) {
                    k = j
                }
            }
        } else {
            k = pos
            pos += 1
        }
        if k < 0 || k >= len(params) {
            continue
        }
        op: Operand
        #partial switch a.op.mode {
        case .Type:
            op = {mode = .Type, type = a.op.type}
        case .Const:
            op = {mode = .Const, type = a.op.type, value = a.op.value}
        case:
            continue
        }
        ops[k] = op
        if params[k].name_offset >= 0 {
            if _, err := append(&bindings, Binding{local_symbol(record_file, params[k].name_offset), op}); !note_alloc(c, err) {
                return {}
            }
        }
    }
    // A parameter no argument sets takes its default (`Chan(T)` is `Chan(T, .Both)`).
    if defaults := record_param_defaults(c, record_file, record_offset, kind, len(params)); defaults != nil {
        for &op, k in ops {
            if op.mode != .Invalid || defaults[k].green == nil {
                continue
            }
            saved := c.env
            c.env = bindings[:]
            dop := expr_type(c, record_file, defaults[k], params[k].type)
            c.env = saved
            #partial switch dop.mode {
            case .Type:
                op = {mode = .Type, type = dop.type}
            case .Const:
                op = {mode = .Const, type = params[k].type != INVALID_TYPE ? params[k].type : dop.type, value = dop.value}
            case:
                continue
            }
            if params[k].name_offset >= 0 {
                if _, err := append(&bindings, Binding{local_symbol(record_file, params[k].name_offset), op}); !note_alloc(c, err) {
                    return {}
                }
            }
        }
    }
    key, key_ok := instance_key(c, named.symbol, ops)
    if !key_ok {
        return {}
    }
    if memo, ok := c.inst_cache[key]; ok {
        dep_use(c, memo.node)
        return {mode = .Type, type = memo.type}
    }
    if len(c.instances) >= INSTANCES_MAX || c.depth >= EXPR_DEPTH {
        return {} // `Foo :: struct($T: typeid) { a: Foo([]T), b: Foo([^]T) }` grows without end
    }
    c.depth += 1
    defer c.depth -= 1
    node, saved_frame := dep_enter(c)
    defer dep_leave(c, saved_frame)
    name := strings.builder_make(c.tmp)
    strings.write_string(&name, named.name)
    strings.write_byte(&name, '(')
    for op, i in ops {
        if i > 0 {
            strings.write_string(&name, ", ")
        }
        switch {
        case op.mode == .Type:
            strings.write_string(&name, type_string(&c.table, op.type, c.tmp))
        case op.value != nil:
            write_const(&name, op.value)
        case:
            strings.write_string(&name, params[i].name)
        }
    }
    strings.write_byte(&name, ')')
    inst := type_named_instance(&c.table, named.symbol, strings.to_string(name), named.qualifier)
    if inst == INVALID_TYPE {
        return {}
    }
    stored_key, kerr  := strings.clone(key, c.alloc)
    stored_args, aerr := make([]Operand, len(ops), c.alloc)
    if !note_alloc(c, kerr) || !note_alloc(c, aerr) {
        return {}
    }
    copy(stored_args, ops)
    if _, entry, _, err := map_entry(&c.inst_cache, stored_key); note_alloc(c, err) {
        entry^ = Memo_Type{inst, node}
    }
    if _, entry, _, err := map_entry(&c.instances, inst); note_alloc(c, err) {
        entry^ = Instance{generic, stored_args}
    }
    if node, ok := node_of_kind(c, record_file, record_offset, kind); ok {
        saved := c.env
        c.env = bindings[:]
        underlying := kind == .Struct_Type ? struct_type(c, record_file, node) : union_type(c, record_file, node)
        c.env = saved
        if int(underlying) < len(c.table.types) && underlying != INVALID_TYPE {
            #partial switch &v in c.table.types[underlying] {
            case Struct_Type:
                v.params = nil
            case Union_Type:
                v.params = nil
            }
        }
        type_set_underlying(&c.table, inst, underlying)
    }
    return {mode = .Type, type = inst}
}

// The cache key of a record instance in c.tmp; false when an append fails.
@(private)
instance_key :: proc(c: ^Checker, sym: Symbol, ops: []Operand) -> (string, bool) {
    buf := make([dynamic]byte, c.tmp)
    put_int :: proc(c: ^Checker, buf: ^[dynamic]byte, tag: byte, v: i64) -> bool {
        digits: [24]byte
        s       := strconv.write_int(digits[:], v, 10)
        _, terr := append(buf, tag)
        _, err  := append(buf, s)
        return note_alloc(c, terr) && note_alloc(c, err)
    }
    if !put_int(c, &buf, 'f', i64(sym.file)) || !put_int(c, &buf, 'i', i64(sym.item)) || !put_int(c, &buf, 'c', i64(sym.child)) {
        return "", false
    }
    for op in ops {
        if !put_int(c, &buf, op.mode == .Type ? 't' : 'v', i64(op.type)) {
            return "", false
        }
        ok := true
        switch x in op.value {
        case i64:
            ok = put_int(c, &buf, 'I', x)
        case Wide_Int:
            ok = put_int(c, &buf, 'W', x.neg ? 1 : 0) && put_int(c, &buf, 'H', i64(i128(x.mag) >> 64)) && put_int(c, &buf, 'L', i64(x.mag))
        case f64:
            ok = put_int(c, &buf, 'F', transmute(i64)x)
        case bool:
            ok = put_int(c, &buf, 'B', x ? 1 : 0)
        case rune:
            ok = put_int(c, &buf, 'R', i64(x))
        case string:
            _, err := append(&buf, x)
            ok = put_int(c, &buf, 'S', i64(len(x))) && note_alloc(c, err)
        }
        if !ok {
            return "", false
        }
    }
    return string(buf[:]), true
}

@(private)
write_const :: proc(sb: ^strings.Builder, v: Const_Value) {
    switch x in v {
    case i64:
        strings.write_i64(sb, x)
    case Wide_Int:
        strings.write_string(sb, wide_text(x.neg, x.mag, context.temp_allocator))
    case f64:
        strings.write_f64(sb, x, 'g')
    case string:
        strings.write_quoted_string(sb, x)
    case bool:
        strings.write_string(sb, x ? "true" : "false")
    case rune:
        strings.write_quoted_rune(sb, x)
    }
}
