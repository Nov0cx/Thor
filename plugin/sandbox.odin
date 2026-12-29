// Per-plugin sandbox. Every plugin runs in its own `_ENV` table holding a
// curated standard library and a `thor` API trimmed to the permissions its
// manifest.lua grants. The VM stays shared, so this contains buggy and rogue
// plugins — it is not a boundary against native code.
package plugin

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:log"
import "core:path/filepath"
import "core:strings"
import "core:time"

import lua "vendor:lua/5.4"

import "../luaconf"

// A capability a plugin must list in manifest.lua to reach the matching host
// service. What is not listed here is always granted: register_language, print,
// on_command, theme, workspace, active_path, keybind, refresh_git, permissions
// and the thor.syntax bindings — every one of them waits to be called.
Permission :: enum {
    Exec,  // thor.exec
    Read,  // thor.read
    Write, // thor.write, thor.doc
    Ui,    // thor.button, menu, panel, prompt, pick, confirm
    Keys,  // thor.on_key
    Tick,  // thor.on_tick
    Lint,  // thor.lint
}

Permissions :: distinct bit_set[Permission]

// Wall-clock time one call into a plugin may take. The editor draws on this
// thread, so a runaway loop would otherwise freeze the window.
CALL_BUDGET :: 2 * time.Second

// Instructions between budget checks.
@(private)
HOOK_STEP :: 10_000

// Least time a blocking host call gets, so a command that answers at once still
// can when the budget is already spent.
@(private)
MIN_NATIVE_BUDGET :: 100 * time.Millisecond

// Base library functions dropped from the shared globals: each one either runs
// code the sandbox never saw (load/dofile/loadfile) or reaches the collector.
@(private)
UNSAFE_BASE := []cstring{"load", "loadstring", "dofile", "loadfile", "collectgarbage"}

// The only `os` entries a plugin keeps. execute/remove/rename/exit/getenv and
// tmpname all reach past the sandbox.
@(private)
OS_KEPT := []cstring{"clock", "date", "difftime", "time"}

// A loaded plugin: the folder it came from, what it may do, and the environment
// its chunk runs in.
Plugin :: struct {
    id:         string, // owned; the folder name
    dir:        string, // owned; absolute plugin folder
    perms:      Permissions,
    env_ref:    int, // registry ref of the _ENV table, or NOREF
    module_ref: int, // registry ref of the require() cache, or NOREF
    tick_ref:   int, // registry ref of the thor.on_tick handler, or NOREF
    // Net bytes the state grew by while this plugin ran. Approximate: a collection
    // during its call can free what another plugin allocated.
    mem_used:   int,
}

// A Lua callback plus the plugin that registered it, so a failure is reported
// against its author and runs under that plugin's budget.
Callback :: struct {
    owner: int, // index into Manager.plugins, or -1 for a hostless caller
    ref:   int, // registry ref, or NOREF
}

// Longest subject a plugin's string.find, match, gmatch or gsub takes.
MAX_PATTERN_SUBJECT :: 16 * 1024 * 1024

// Opens only the standard libraries a plugin may use, then trims what is left.
// io, package and debug are never loaded at all, so no path through the VM can
// reach them.
@(private)
open_safe_libs :: proc(L: ^lua.State) {
    lua.L_requiref(L, "_G", lua.open_base, 1)
    lua.pop(L, 1)
    lua.L_requiref(L, lua.TABLIBNAME, lua.open_table, 1)
    lua.pop(L, 1)
    lua.L_requiref(L, lua.STRLIBNAME, lua.open_string, 1)
    lua.pop(L, 1)
    luaconf.guard_string_patterns(L, MAX_PATTERN_SUBJECT)
    lua.L_requiref(L, lua.MATHLIBNAME, lua.open_math, 1)
    lua.pop(L, 1)
    lua.L_requiref(L, lua.UTF8LIBNAME, lua.open_utf8, 1)
    lua.pop(L, 1)
    lua.L_requiref(L, lua.COLIBNAME, lua.open_coroutine, 1)
    lua.pop(L, 1)
    lua.L_requiref(L, lua.OSLIBNAME, lua.open_os, 1)
    lua.pop(L, 1)

    for name in UNSAFE_BASE {
        lua.pushnil(L)
        lua.setglobal(L, name)
    }
    trim_os(L)
    lock_string_metatable(L)
    guard_coroutines(L)
    guard_base(L)
}

// Replaces pcall, xpcall and setmetatable. The stock pcall would catch the
// budget error, and a `__gc` finaliser runs with hooks off, so with no budget.
@(private)
guard_base :: proc(L: ^lua.State) {
    lua.pushcfunction(L, sb_pcall)
    lua.setglobal(L, "pcall")
    lua.pushcfunction(L, sb_xpcall)
    lua.setglobal(L, "xpcall")
    lua.getglobal(L, "setmetatable")
    lua.pushcclosure(L, sb_setmetatable, 1)
    lua.setglobal(L, "setmetatable")
}

// True once the running call has overrun CALL_BUDGET.
@(private)
budget_is_spent :: proc "c"(L: ^lua.State) -> bool {
    m := (^Manager)((^rawptr)(lua.getextraspace(L))^)
    return m != nil && m.budget_spent
}

// pcall(f, ...): the stock body, but a spent budget is raised again.
@(private)
sb_pcall :: proc "c"(L: ^lua.State) -> c.int {
    lua.L_checkany(L, 1)
    lua.pushboolean(L, true)
    lua.insert(L, 1)
    status := lua.pcall(L, lua.gettop(L) - 2, lua.MULTRET, 0, 0, sb_pcall_done)
    return sb_pcall_done(L, status, 0)
}

// xpcall(f, msgh, ...): the stock body, but a spent budget is raised again.
@(private)
sb_xpcall :: proc "c"(L: ^lua.State) -> c.int {
    n := lua.gettop(L)
    lua.L_checktype(L, 2, c.int(lua.TFUNCTION))
    lua.pushboolean(L, true)
    lua.pushvalue(L, 1)
    lua.rotate(L, 3, 2)
    status := lua.pcall(L, n - 2, lua.MULTRET, 2, 2, sb_pcall_done)
    return sb_pcall_done(L, status, 2)
}

// Ends a protected call, also as the continuation after a yield. `extra` is the
// count of stack slots below the results.
@(private)
sb_pcall_done :: proc "c"(L: ^lua.State, status: c.int, extra: lua.KContext) -> c.int {
    if status != c.int(lua.Status.OK) && status != c.int(lua.Status.YIELD) {
        if budget_is_spent(L) {
            return c.int(lua.error(L))
        }
        lua.pushboolean(L, false)
        lua.pushvalue(L, -2)
        return 2
    }
    return lua.gettop(L) - c.int(extra)
}

// setmetatable(t, mt): refuses a metatable with a `__gc` entry, then calls the
// stock one. Lua marks an object for finalisation only at this call, and any
// value counts, since it can become a function later.
@(private)
sb_setmetatable :: proc "c"(L: ^lua.State) -> c.int {
    if lua.type(L, 2) == .TABLE {
        lua.pushstring(L, "__gc")
        lua.rawget(L, 2)
        if !lua.isnil(L, -1) {
            return c.int(lua.L_error(L, "__gc is not available to a plugin"))
        }
        lua.pop(L, 1)
    }
    lua.pushvalue(L, upvalueindex(1))
    lua.insert(L, 1)
    lua.call(L, lua.gettop(L) - 1, lua.MULTRET)
    return lua.gettop(L)
}

// Replaces the global `os` table with one holding only the clock entries.
@(private)
trim_os :: proc(L: ^lua.State) {
    lua.getglobal(L, "os")
    if !lua.istable(L, -1) {
        lua.pop(L, 1)
        return
    }
    source := lua.gettop(L)
    lua.createtable(L, 0, c.int(len(OS_KEPT)))
    kept := lua.gettop(L)
    for name in OS_KEPT {
        lua.getfield(L, source, name)
        lua.setfield(L, kept, name)
    }
    lua.setglobal(L, "os") // pops the trimmed table
    lua.pop(L, 1) // the original
}

// Locks the metatable every string shares, so one plugin cannot redefine
// `("x"):gsub` under another plugin's feet.
@(private)
lock_string_metatable :: proc(L: ^lua.State) {
    lua.pushstring(L, "")
    if lua.getmetatable(L, -1) != 0 {
        lua.pushstring(L, "locked")
        lua.setfield(L, -2, "__metatable")
        lua.pop(L, 1)
    }
    lua.pop(L, 1)
}

// Shallow-clones the table at the top of the stack, replacing it there. Used
// so a plugin's copy of a stdlib table (`string`, `table`, `math`, …) is its
// own object — mutating it cannot reach another plugin or the host.
@(private)
clone_table_shallow :: proc(L: ^lua.State) {
    src := lua.gettop(L)
    lua.createtable(L, 0, 0)
    dst := lua.gettop(L)
    lua.pushnil(L)
    for lua.next(L, src) != 0 {
        lua.pushvalue(L, -2) // key
        lua.pushvalue(L, -2) // value
        lua.rawset(L, dst)
        lua.pop(L, 1)
    }
    lua.remove(L, src)
}

// Builds the plugin's `_ENV`: a copy of the trimmed globals, its own `thor`
// table, `print` routed to the console, and a folder-local `require`. Leaves
// the table on the stack.
@(private)
push_sandbox_env :: proc(m: ^Manager, index: int) {
    L := m.state
    lua.createtable(L, 0, 32)
    env := lua.gettop(L)

    // Copy the surviving globals. A table is cloned one level deep, so a plugin cannot mutate
    // another plugin's or the host's copy; functions and numbers stay shared.
    lua.rawgeti(L, lua.REGISTRYINDEX, lua.RIDX_GLOBALS)
    globals := lua.gettop(L)
    lua.pushnil(L)
    for lua.next(L, globals) != 0 {
        lua.pushvalue(L, -2) // key
        lua.pushvalue(L, -2) // value
        if lua.istable(L, -1) {
            clone_table_shallow(L)
        }
        lua.rawset(L, env)
        lua.pop(L, 1)
    }
    lua.pop(L, 1)

    // `_G` inside a plugin means its own environment, never the real globals.
    lua.pushvalue(L, env)
    lua.setfield(L, env, "_G")

    push_closure(L, m, index, api_print)
    lua.setfield(L, env, "print")
    push_closure(L, m, index, api_require)
    lua.setfield(L, env, "require")

    push_api_table(m, index)
    lua.setfield(L, env, "thor")
}

// Pushes a C closure carrying the manager and the calling plugin's index, the
// two upvalues every API function reads.
@(private)
push_closure :: proc(L: ^lua.State, m: ^Manager, index: int, fn: lua.CFunction) {
    lua.pushlightuserdata(L, rawptr(m))
    lua.pushinteger(L, lua.Integer(index))
    lua.pushcclosure(L, fn, 2)
}

// The manager and plugin index behind the running API call.
@(private)
caller :: proc "c"(L: ^lua.State) -> (m: ^Manager, index: int) {
    m = cast(^Manager)lua.touserdata(L, upvalueindex(1))
    index = int(lua.tointeger(L, upvalueindex(2)))
    return
}

// The plugin behind the running API call, or nil when the index is out of range.
@(private)
caller_plugin :: proc(m: ^Manager, index: int) -> ^Plugin {
    if m == nil || index < 0 || index >= len(m.plugins) {
        return nil
    }
    return &m.plugins[index]
}

// Name used in log lines for the plugin at `index`.
@(private)
plugin_id :: proc(m: ^Manager, index: int) -> string {
    if p := caller_plugin(m, index); p != nil {
        return p.id
    }
    return "<host>"
}

// Cuts a call short once it has held the frame for CALL_BUDGET. Only `L` comes
// through the Lua hook signature, so the manager is read back from the state's
// extraspace (set once in manager_init; a coroutine's state inherits it).
@(private)
budget_hook :: proc "c"(L: ^lua.State, _: ^lua.Debug) {
    context = runtime.default_context()
    m := (^Manager)((^rawptr)(lua.getextraspace(L))^)
    if time.tick_since(m.active_start) < CALL_BUDGET {
        return
    }
    m.budget_spent = true
    lua.pushstring(L, "plugin exceeded its time budget")
    lua.error(L)
}

// What is left of the running call's budget. The hook counts instructions, so
// it cannot cut short a host call that blocks — such a call bounds itself with
// this instead.
@(private)
budget_left :: proc(m: ^Manager) -> time.Duration {
    return max(CALL_BUDGET - time.tick_since(m.active_start), MIN_NATIVE_BUDGET)
}

// Replaces coroutine.create and coroutine.wrap with versions that hook the
// thread they make. A Lua hook is per thread, so a stock coroutine runs with no
// budget and a loop inside it never ends.
@(private)
guard_coroutines :: proc(L: ^lua.State) {
    lua.getglobal(L, "coroutine")
    if !lua.istable(L, -1) {
        lua.pop(L, 1)
        return
    }
    lua.pushcfunction(L, co_create)
    lua.setfield(L, -2, "create")
    lua.pushcfunction(L, co_wrap)
    lua.setfield(L, -2, "wrap")
    lua.pushcfunction(L, co_resume)
    lua.setfield(L, -2, "resume")
    lua.pop(L, 1)
}

// coroutine.resume(co, ...): the stock body, but a spent budget is raised again
// and not returned as `false, message`.
@(private)
co_resume :: proc "c"(L: ^lua.State) -> c.int {
    co := lua.tothread(L, 1)
    if co == nil {
        return lua.L_typeerror(L, 1, "coroutine")
    }
    nargs := lua.gettop(L) - 1
    if lua.checkstack(co, nargs) == 0 {
        lua.pushboolean(L, false)
        lua.pushstring(L, "too many arguments to resume")
        return 2
    }
    lua.xmove(L, co, nargs)

    nres: c.int
    status := lua.resume(co, L, nargs, &nres)
    if status != .OK && status != .YIELD {
        lua.xmove(co, L, 1)
        if budget_is_spent(L) {
            return c.int(lua.error(L))
        }
        lua.pushboolean(L, false)
        lua.insert(L, -2)
        return 2
    }
    if lua.checkstack(L, nres + 1) == 0 {
        lua.settop(co, -nres - 1)
        lua.pushboolean(L, false)
        lua.pushstring(L, "too many results to resume")
        return 2
    }
    lua.pushboolean(L, true)
    lua.xmove(co, L, nres)
    return nres + 1
}

// coroutine.create(f): the stock body, plus the budget hook on the new thread.
@(private)
co_create :: proc "c"(L: ^lua.State) -> c.int {
    lua.L_checktype(L, 1, c.int(lua.TFUNCTION))
    co := lua.newthread(L)
    lua.sethook(co, budget_hook, lua.MASKCOUNT, HOOK_STEP)
    lua.pushvalue(L, 1)
    lua.xmove(L, co, 1)
    return 1
}

// coroutine.wrap(f): a hooked thread behind a closure that resumes it.
@(private)
co_wrap :: proc "c"(L: ^lua.State) -> c.int {
    co_create(L)
    lua.pushcclosure(L, co_wrap_resume, 1)
    return 1
}

// The function coroutine.wrap returns: resumes the thread it carries and raises
// what the thread failed with, budget errors included.
@(private)
co_wrap_resume :: proc "c"(L: ^lua.State) -> c.int {
    co := lua.tothread(L, upvalueindex(1))
    if co == nil {
        return c.int(lua.L_error(L, "cannot resume dead coroutine"))
    }
    nargs := lua.gettop(L)
    if lua.checkstack(co, nargs) == 0 {
        return c.int(lua.L_error(L, "too many arguments to resume"))
    }
    lua.xmove(L, co, nargs)

    nres: c.int
    status := lua.resume(co, L, nargs, &nres)
    if status != .OK && status != .YIELD {
        lua.xmove(co, L, 1)
        return c.int(lua.error(L))
    }
    if lua.checkstack(L, nres + 1) == 0 {
        lua.settop(co, -nres - 1)
        return c.int(lua.L_error(L, "too many results to resume"))
    }
    lua.xmove(co, L, nres)
    return nres
}

// Calls the function sitting under `nargs` arguments on the stack of `L`, under
// the time budget. Logs a failure against the owning plugin and returns whether
// the call completed; on success `nres` results are left on the stack.
// `L` is the thread that holds the function: the main state, or the coroutine a
// host call came from.
// A nested call keeps the outer call's start, so re-entry cannot extend the
// budget or clear the hook the outer call still needs.
@(private)
call_guarded :: proc(m: ^Manager, L: ^lua.State, owner: int, nargs, nres: c.int, what: string) -> bool {
    nested := lua.gethook(L) != nil
    if !nested {
        m.budget_spent = false
        m.active_start = time.tick_now()
        lua.sethook(L, budget_hook, lua.MASKCOUNT, HOOK_STEP)
        m.in_call = true
        m.active_owner = owner
    }
    status := lua.pcall(L, nargs, nres, 0)
    if !nested {
        m.in_call = false
        m.active_owner = -1
        lua.sethook(L, nil, lua.HookMask{}, 0)
    }
    if status != 0 {
        log.warnf("plugin %s: %s failed: %s", plugin_id(m, owner), what, lua.tostring(L, -1))
        lua.pop(L, 1)
        return false
    }
    return true
}

// Pushes the callback `cb` and calls it under its owner's budget. `push_args`
// runs with the function already on the stack. False when the ref is unset or
// the call failed.
@(private)
call_callback :: proc(m: ^Manager, cb: Callback, nargs, nres: c.int, what: string, push_args: proc(L: ^lua.State) = nil) -> bool {
    if cb.ref == NOREF {
        return false
    }
    L := m.state
    lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(cb.ref))
    if !lua.isfunction(L, -1) {
        lua.pop(L, 1)
        return false
    }
    if push_args != nil {
        push_args(L)
    }
    return call_guarded(m, L, cb.owner, nargs, nres, what)
}

// thor.print(...) and the sandbox's `print`: appends a line to the host's
// output. Takes any values, tab-separated and through `__tostring`, like Lua's own print.
@(private)
api_print :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, _ := caller(L)
    if m == nil || m.print_proc == nil {
        return 0
    }
    context.allocator = m.allocator
    context.logger = m.logger
    line := strings.builder_make(context.temp_allocator)
    for i in 1 ..= lua.gettop(L) {
        if i > 1 {
            strings.write_byte(&line, '\t')
        }
        size: c.size_t
        text := lua.L_tostring(L, i, &size) // pushes the string
        strings.write_string(&line, string((cast([^]u8)text)[:size]))
        lua.pop(L, 1)
    }
    m.print_proc(m.host, strings.to_string(line))
    return 0
}

// require("name"): loads `<plugin dir>/name.lua` into the same sandbox and
// caches its result, so a plugin can span several files. Only plain names
// resolve — no separators, no `..`, nothing outside the plugin's own folder.
@(private)
api_require :: proc "c"(L: ^lua.State) -> c.int {
    context = runtime.default_context()
    m, index := caller(L)
    p        := caller_plugin(m, index)
    if p == nil || lua.type(L, 1) != .STRING {
        return 0
    }
    context.allocator = m.allocator
    context.logger = m.logger

    name := string(lua.tostring(L, 1))
    if !is_module_name(name) {
        lua.L_error(L, "require: %s is not a module of this plugin", lua.tostring(L, 1))
        return 0
    }

    lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(p.module_ref))
    cache := lua.gettop(L)
    lua.getfield(L, cache, strings.clone_to_cstring(name, context.temp_allocator))
    if !lua.isnil(L, -1) {
        return 1
    }
    lua.pop(L, 1)

    path, jerr := filepath.join({p.dir, strings.concatenate({name, ".lua"}, context.temp_allocator)}, context.temp_allocator)
    if jerr != nil {
        lua.L_error(L, "require: could not resolve %s", strings.clone_to_cstring(name, context.temp_allocator))
        return 0
    }
    if lua.L_loadfile(L, strings.clone_to_cstring(path, context.temp_allocator), CHUNK_MODE) != .OK {
        lua.L_error(L, "require: %s", lua.tostring(L, -1))
        return 0
    }
    // A main chunk's first upvalue is _ENV; point it at the plugin's sandbox so
    // the module sees exactly what the plugin does.
    lua.rawgeti(L, lua.REGISTRYINDEX, lua.Integer(p.env_ref))
    lua.setupvalue(L, -2, 1)
    if !call_guarded(m, L, index, 0, 1, "require") {
        lua.pushnil(L)
        return 1
    }
    if lua.isnil(L, -1) {
        lua.pop(L, 1)
        lua.pushboolean(L, true)
    }
    lua.pushvalue(L, -1)
    lua.setfield(L, cache, strings.clone_to_cstring(name, context.temp_allocator))
    return 1
}

// True for a bare module name: letters, digits, `_` and `-` only, so nothing
// can climb out of the plugin folder.
@(private)
is_module_name :: proc(name: string) -> bool {
    if name == "" {
        return false
    }
    for ch in name {
        switch ch {
        case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
            continue
        }
        return false
    }
    return true
}

// The name a permission goes by in manifest.lua and in the console.
permission_name :: proc(perm: Permission) -> string {
    switch perm {
    case .Exec:
        return "exec"
    case .Read:
        return "read"
    case .Write:
        return "write"
    case .Ui:
        return "ui"
    case .Keys:
        return "keys"
    case .Tick:
        return "tick"
    case .Lint:
        return "lint"
    }
    return ""
}

// The permission a manifest name asks for.
permission_from_name :: proc(name: string) -> (Permission, bool) {
    for perm in Permission {
        if permission_name(perm) == name {
            return perm, true
        }
    }
    return .Exec, false
}

// The names of every permission in `perms`, in declaration order.
permission_names :: proc(perms: Permissions, allocator := context.allocator) -> []string {
    out := make([dynamic]string, 0, len(Permission), allocator)
    for perm in Permission {
        if perm in perms {
            append(&out, permission_name(perm))
        }
    }
    return out[:]
}

// The permissions named by `names`; unknown names are skipped.
permissions_from_names :: proc(names: []string) -> Permissions {
    perms: Permissions
    for name in names {
        if perm, ok := permission_from_name(name); ok {
            perms += {perm}
        }
    }
    return perms
}

// The manifest file beside plugin.lua.
MANIFEST_FILE :: "manifest.lua"

// Reads manifest.lua beside plugin.lua. It runs in the luaconf sandbox, apart
// from the plugin VM, so the permissions are known before any plugin code runs.
// A missing or malformed file grants nothing, which is all a syntax-only plugin
// needs.
manifest_permissions :: proc(dir: string) -> Permissions {
    path, jerr := filepath.join({dir, MANIFEST_FILE}, context.temp_allocator)
    if jerr != nil {
        return {}
    }
    parsed, status, message := luaconf.eval_file(path)
    if status == .Failed {
        log.warnf("plugin %q: %s; granting no permissions", dir, message)
        return {}
    }
    root, is_object := parsed.(json.Object)
    if status != .Ok || !is_object {
        return {}
    }
    list, has_list := luaconf.as_array(root["permissions"])
    if !has_list {
        return {}
    }

    perms: Permissions
    for entry in list {
        name, is_string := entry.(json.String)
        if !is_string {
            continue
        }
        if perm, known := permission_from_name(name); known {
            perms += {perm}
        } else {
            log.warnf("plugin %q: unknown permission %q", dir, name)
        }
    }
    return perms
}

// The optional `version` and `source` ("owner/repo") of manifest.lua, in the
// temp allocator. Both are empty when the manifest does not set them.
manifest_info :: proc(dir: string) -> (version: string, source: string) {
    path, jerr := filepath.join({dir, MANIFEST_FILE}, context.temp_allocator)
    if jerr != nil {
        return "", ""
    }
    parsed, status, _ := luaconf.eval_file(path)
    root, is_object   := parsed.(json.Object)
    if status != .Ok || !is_object {
        return "", ""
    }
    if v, ok := root["version"].(json.String); ok {
        version = v
    }
    if s, ok := root["source"].(json.String); ok {
        source = s
    }
    return version, source
}

// The plugin's own data directory under the host's data root, for state that
// must outlive a workspace switch. Empty when the host names no root. The
// result uses the temp allocator.
@(private)
plugin_data_dir :: proc(m: ^Manager, index: int) -> (dir: string, ok: bool) {
    p := caller_plugin(m, index)
    if p == nil || m.data_root_proc == nil {
        return "", false
    }
    root := m.data_root_proc(m.host)
    if root == "" {
        return "", false
    }
    joined, jerr := filepath.join({root, p.id}, context.temp_allocator)
    if jerr != nil {
        return "", false
    }
    return joined, true
}

// Resolves `path` for a plugin and checks it stays inside a root the plugin may
// touch: the open workspace, its own folder, or its data directory. A relative
// path is taken against the workspace, so `thor.doc(".thor/git/status.md")`
// lands where the user expects rather than beside the executable; a plugin
// reaches its data directory through the absolute path thor.data_path gives.
// A path that goes through a link below its root is refused: the link can lead
// out of the root. The check is made before the host opens the file, so a link
// made between the two is not seen.
// The result uses the temp allocator.
@(private)
resolve_path :: proc(m: ^Manager, index: int, path: string) -> (resolved: string, ok: bool) {
    p := caller_plugin(m, index)
    if p == nil || path == "" {
        return "", false
    }

    full := path
    if !filepath.is_abs(path) {
        root := m.workspace_proc != nil ? m.workspace_proc(m.host) : ""
        if root == "" {
            return "", false
        }
        jerr: runtime.Allocator_Error
        full, jerr = filepath.join({root, path}, context.temp_allocator)
        if jerr != nil {
            return "", false // an empty path would resolve to the process directory
        }
    }
    clean, aerr := path_absolute(full, context.temp_allocator)
    if aerr != nil {
        cleaned, cerr := filepath.clean(full, context.temp_allocator)
        if cerr != nil {
            return "", false
        }
        clean = cleaned
    }

    root, found := "", false
    if m.workspace_proc != nil {
        if workspace := m.workspace_proc(m.host); workspace != "" && is_within(clean, workspace) {
            root, found = workspace, true
        }
    }
    if !found && is_within(clean, p.dir) {
        root, found = p.dir, true
    }
    if !found {
        if data, dok := plugin_data_dir(m, index); dok && is_within(clean, data) {
            root, found = data, true
        }
    }
    if !found {
        log.warnf("plugin %s: %q is outside the workspace, the plugin folder and the plugin data folder", p.id, path)
        return "", false
    }
    if has_link_below(clean, root) {
        log.warnf("plugin %s: %q goes through a link", p.id, path)
        return "", false
    }
    return clean, true
}

// What a path names, with no link followed.
@(private)
Link_State :: enum {
    Missing, // nothing is there
    Plain,   // a file or a folder
    Link,    // a symbolic link or a junction
    Unknown, // it could not be read
}

// link_windows.odin and link_posix.odin supply:
//   path_link_state :: proc(path: string) -> Link_State
//   path_absolute :: proc(path: string, allocator: runtime.Allocator) -> (string, os.Error)

// True when a component of `path` below `root` is a symbolic link or a junction.
// `path` must be within `root` (is_within). The walk ends at the first component
// that does not exist; a component that cannot be read counts as a link.
@(private)
has_link_below :: proc(path, root: string) -> bool {
    base, err := path_absolute(root, context.temp_allocator)
    if err != nil {
        cleaned_root, cerr := filepath.clean(root, context.temp_allocator)
        if cerr != nil {
            return true
        }
        base = cleaned_root
    }
    for len(base) > 0 && filepath.is_separator(base[len(base) - 1]) {
        base = base[:len(base) - 1]
    }
    for i := len(base) + 1; i <= len(path); i += 1 {
        if i < len(path) && !filepath.is_separator(path[i]) {
            continue
        }
        switch path_link_state(path[:i]) {
        case .Missing:
            return false
        case .Link, .Unknown:
            return true
        case .Plain:
        }
    }
    return false
}

// True when `path` is `root` or sits under it. Windows folds case and separators,
// because `C:\Work` and `c:/work` are one folder there. POSIX compares exactly:
// case and `\` are significant, so folding would make two different folders equal.
@(private)
is_within :: proc(path, root: string) -> bool {
    base, err := path_absolute(root, context.temp_allocator)
    if err != nil {
        cleaned_root, cerr := filepath.clean(root, context.temp_allocator)
        if cerr != nil {
            return false
        }
        base = cleaned_root
    }
    cleaned, cerr := filepath.clean(path, context.temp_allocator)
    if cerr != nil {
        return false
    }
    lhs, rhs := cleaned, base
    when ODIN_OS == .Windows {
        lhs = strings.to_lower(lhs, context.temp_allocator)
        rhs = strings.to_lower(rhs, context.temp_allocator)
        lhs, _ = strings.replace_all(lhs, "\\", "/", context.temp_allocator)
        rhs, _ = strings.replace_all(rhs, "\\", "/", context.temp_allocator)
    }
    rhs = strings.trim_suffix(rhs, "/")
    if lhs == rhs {
        return true
    }
    return strings.has_prefix(lhs, strings.concatenate({rhs, "/"}, context.temp_allocator))
}
