package syntax

import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../prof"
import "./lexer"

// The engine a language highlights with. None for a language with only a Lua
// `highlight` function, or no highlighting.
Engine :: enum u8 {
    None,
    Lexer,
    Odin,
}

// Buffers whose lexed state stays resident.
LEX_SLOTS       :: 8
// The most bytes lexed on the calling thread to reach a window; a longer gap goes to a worker.
LEX_FRAME_BYTES :: 1 << 20
// The slice a grammar with a Lua hook lexes per call, on the calling thread.
LEX_HOOK_SLICE  :: 4 * time.Millisecond

@(private)
Lex_Entry :: struct {
    path:   string, // owned
    lang:   string, // owned
    source: string, // owned
    doc:    lexer.Doc,
    used:   u64,
}

// A whole lex of one buffer on a worker thread.
@(private)
Lex_Job :: struct {
    path:       string, // owned
    lang:       string, // owned
    source:     string, // owned
    generation: u64,
    doc:        lexer.Doc,
    done:       bool, // set by the worker
    worker:     ^thread.Thread,
}

// The lexer grammars and the resident lexed buffers.
Lex_Engine :: struct {
    grammars:  map[string]^lexer.Grammar, // keys and values owned
    registry:  lexer.Registry,
    entries:   [dynamic]^Lex_Entry,
    jobs:      [dynamic]^Lex_Job,
    clock:     u64,
    hook:      lexer.Hook_Proc,
    hook_data: rawptr,
}

@(private)
lex_engine_init :: proc(e: ^Lex_Engine) {
    e.grammars = make(map[string]^lexer.Grammar)
    lexer.registry_init(&e.registry)
    e.entries = make([dynamic]^Lex_Entry)
    e.jobs = make([dynamic]^Lex_Job)
}

@(private)
lex_engine_destroy :: proc(e: ^Lex_Engine) {
    for job in e.jobs {
        thread.join(job.worker)
        thread.destroy(job.worker)
        lex_job_free(job)
    }
    delete(e.jobs)
    for entry in e.entries {
        lex_entry_free(entry)
    }
    delete(e.entries)
    for k, g in e.grammars {
        delete(k)
        lexer.grammar_destroy(g)
    }
    delete(e.grammars)
    lexer.registry_destroy(&e.registry)
}

@(private)
lex_entry_free :: proc(entry: ^Lex_Entry) {
    lexer.doc_destroy(&entry.doc)
    delete(entry.path)
    delete(entry.lang)
    delete(entry.source)
    free(entry)
}

@(private)
lex_job_free :: proc(job: ^Lex_Job) {
    lexer.doc_destroy(&job.doc)
    delete(job.path)
    delete(job.lang)
    delete(job.source)
    free(job)
}

// Takes ownership of a compiled grammar for `lang_id`, replacing an earlier one.
register_lexer :: proc(h: ^Highlighter, lang_id: string, g: ^lexer.Grammar) {
    e := &h.lex
    lex_jobs_wait(e)
    if old, ok := e.grammars[lang_id]; ok {
        for i := len(e.entries) - 1; i >= 0; i -= 1 {
            if e.entries[i].doc.grammar == old {
                lex_entry_free(e.entries[i])
                ordered_remove(&e.entries, i)
            }
        }
        lexer.grammar_destroy(old)
        e.grammars[lang_id] = g
    } else {
        e.grammars[strings.clone(lang_id)] = g
    }
    lexer.registry_add(&e.registry, lang_id, g)
}

// Sets the procedure that runs a pattern's Lua hook.
set_lexer_hook :: proc(h: ^Highlighter, hook: lexer.Hook_Proc, data: rawptr) {
    h.lex.hook = hook
    h.lex.hook_data = data
    for entry in h.lex.entries {
        entry.doc.hook = hook
        entry.doc.hook_data = data
    }
}

// True when a lexer grammar is registered for the id.
supports_lexer :: proc(h: ^Highlighter, lang_id: string) -> bool {
    return lang_id in h.lex.grammars
}

@(private)
lex_jobs_wait :: proc(e: ^Lex_Engine) {
    for job in e.jobs {
        thread.join(job.worker)
        thread.destroy(job.worker)
        lex_job_free(job)
    }
    clear(&e.jobs)
}

// Installs finished whole-buffer lexes whose buffer has not changed since.
@(private)
lex_poll :: proc(e: ^Lex_Engine) {
    for i := len(e.jobs) - 1; i >= 0; i -= 1 {
        job := e.jobs[i]
        if !sync.atomic_load(&job.done) {
            continue
        }
        unordered_remove(&e.jobs, i)
        thread.join(job.worker)
        thread.destroy(job.worker)
        for entry in e.entries {
            if entry.path == job.path && entry.lang == job.lang && entry.doc.generation == job.generation {
                if lexer.doc_valid(&job.doc) > lexer.doc_valid(&entry.doc) {
                    generation := entry.doc.generation
                    lexer.doc_destroy(&entry.doc)
                    entry.doc = job.doc
                    entry.doc.generation = generation
                    entry.doc.hook = e.hook
                    entry.doc.hook_data = e.hook_data
                    job.doc = {}
                }
                break
            }
        }
        lex_job_free(job)
    }
}

@(private)
lex_worker :: proc(job: ^Lex_Job) {
    prof.thread_scope("lex buffer")
    lexer.doc_lex_until(&job.doc, job.source, lexer.doc_line_count(&job.doc))
    sync.atomic_store(&job.done, true)
}

// The common prefix and suffix of two texts, as the edit that turns `old` into `new`.
@(private)
lex_diff :: proc(old, new: string) -> (start, old_end, new_end: int) {
    n := min(len(old), len(new))
    for start < n && old[start] == new[start] {
        start += 1
    }
    oe, ne := len(old), len(new)
    for oe > start && ne > start && old[oe - 1] == new[ne - 1] {
        oe -= 1
        ne -= 1
    }
    return start, oe, ne
}

// The lexed state of the buffer at `path`, brought up to `source`.
@(private)
lex_entry :: proc(e: ^Lex_Engine, g: ^lexer.Grammar, path, lang_id, source: string, relex_to: int) -> ^Lex_Entry {
    e.clock += 1
    for entry in e.entries {
        if entry.path != path || entry.lang != lang_id {
            continue
        }
        entry.used = e.clock
        if entry.source != source {
            start, old_end, new_end := lex_diff(entry.source, source)
            delete(entry.source)
            entry.source = strings.clone(source)
            line := lexer.doc_line_of(&entry.doc, min(relex_to, len(entry.source)))
            lexer.doc_edit(&entry.doc, entry.source, start, old_end, new_end, relex_to = line)
        }
        return entry
    }
    if len(e.entries) >= LEX_SLOTS {
        oldest := 0
        for entry, i in e.entries {
            if entry.used < e.entries[oldest].used {
                oldest = i
            }
        }
        lex_entry_free(e.entries[oldest])
        ordered_remove(&e.entries, oldest)
    }
    entry := new(Lex_Entry)
    entry.path = strings.clone(path)
    entry.lang = strings.clone(lang_id)
    entry.source = strings.clone(source)
    entry.used = e.clock
    lexer.doc_init(&entry.doc, g, entry.source)
    entry.doc.hook = e.hook
    entry.doc.hook_data = e.hook_data
    append(&e.entries, entry)
    return entry
}

// True when the lexer can answer for [lo, hi) of the buffer at `path` without
// a long lex on the calling thread. Else the lex goes on on a worker thread
// (or, for a grammar with a Lua hook, in slices) and a later call returns true.
lexer_ready :: proc(h: ^Highlighter, path, source, lang_id: string, lo, hi: int) -> bool {
    e := &h.lex
    lex_poll(e)
    g, ok := e.grammars[lang_id]
    if !ok {
        return true
    }
    entry  := lex_entry(e, g, path, lang_id, source, hi)
    doc    := &entry.doc
    target := lexer.doc_line_of(doc, clamp(max(hi - 1, lo), 0, len(source)))
    if lexer.doc_valid(doc) > target {
        return true
    }
    if lexer.grammar_has_hook(g) {
        start := time.tick_now()
        for time.tick_since(start) < LEX_HOOK_SLICE {
            if lexer.doc_lex_until(doc, entry.source, target, 64 << 10) {
                return true
            }
        }
        return false
    }
    gap := doc.line_starts[target] - doc.line_starts[lexer.doc_valid(doc)]
    if gap <= LEX_FRAME_BYTES {
        lexer.doc_lex_until(doc, entry.source, target)
        return true
    }
    for job in e.jobs {
        if job.path == path && job.lang == lang_id && job.generation == doc.generation {
            return false
        }
    }
    job := new(Lex_Job)
    job.path = strings.clone(path)
    job.lang = strings.clone(lang_id)
    job.source = strings.clone(source)
    job.generation = doc.generation
    lexer.doc_init(&job.doc, g, job.source)
    job.worker = thread.create_and_start_with_poly_data(job, lex_worker)
    if job.worker == nil {
        lex_job_free(job)
        lexer.doc_lex_until(doc, entry.source, target)
        return true
    }
    append(&e.jobs, job)
    return false
}

// Spans of the tokens that intersect [lo, hi), each tagged with its scope name.
lexer_highlight_range :: proc(h: ^Highlighter, path, source, lang_id: string, lo, hi: int, allocator := context.allocator) -> []Span {
    e     := &h.lex
    g, ok := e.grammars[lang_id]
    if !ok {
        return nil
    }
    entry  := lex_entry(e, g, path, lang_id, source, hi)
    doc    := &entry.doc
    target := lexer.doc_line_of(doc, clamp(max(hi - 1, lo), 0, len(source)))
    lexer.doc_lex_until(doc, entry.source, target)
    toks := lexer.doc_tokens(doc, lo, hi, context.temp_allocator)
    out  := make([dynamic]Span, 0, len(toks), allocator)
    for t in toks {
        if t.scope == .None {
            continue
        }
        append(&out, Span{start = t.start, end = t.end, capture = lexer.SCOPE_NAMES[t.scope]})
    }
    return out[:]
}

// Foldable line ranges from the token tree of the whole buffer.
lexer_fold_ranges :: proc(h: ^Highlighter, path, source, lang_id: string, allocator := context.allocator) -> []Fold_Range {
    e     := &h.lex
    g, ok := e.grammars[lang_id]
    if !ok {
        return nil
    }
    entry := lex_entry(e, g, path, lang_id, source, len(source))
    doc   := &entry.doc
    lexer.doc_lex_until(doc, entry.source, lexer.doc_line_count(doc))
    folds := lexer.doc_folds(doc, entry.source, context.temp_allocator)
    out   := make([dynamic]Fold_Range, 0, len(folds), allocator)
    for f in folds {
        append(&out, Fold_Range{f.start_line, f.end_line})
    }
    return out[:]
}

// The compiled grammar of a lexer language, nil when none is registered.
lexer_grammar :: proc(h: ^Highlighter, lang_id: string) -> ^lexer.Grammar {
    return h.lex.grammars[lang_id] or_else nil
}

// Every token of the buffer at `path`, from its resident lexed state, lexed to the end.
lexer_buffer_tokens :: proc(h: ^Highlighter, path, source, lang_id: string, allocator := context.allocator) -> []lexer.Doc_Token {
    e     := &h.lex
    g, ok := e.grammars[lang_id]
    if !ok {
        return nil
    }
    lex_poll(e)
    entry := lex_entry(e, g, path, lang_id, source, len(source))
    doc   := &entry.doc
    lexer.doc_lex_until(doc, entry.source, lexer.doc_line_count(doc))
    return lexer.doc_tokens(doc, 0, len(entry.source), allocator)
}
