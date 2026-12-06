package watch

import "base:runtime"
import "core:strings"
import "core:thread"

import "../lockfree"

// What happened to a path on disk. A rename surfaces as a Deleted of the old
// name and a Created of the new one, so consumers never have to correlate a pair.
Change_Kind :: enum u8 {
    Created,
    Modified,
    Deleted,
}

// A single filesystem change under the watched root. `path` is absolute with
// native separators (backslash on Windows). It is watcher-owned and only valid
// for the duration of the subscriber callback — copy it to keep it past that.
Change :: struct {
    kind: Change_Kind,
    path: string,
}

// Delivered on the main thread (from watcher_poll) once per change. `data` is the
// opaque pointer supplied at subscribe time.
Callback :: #type proc(data: rawptr, change: Change)

// A queued Change.
@(private)
Change_Node :: struct {
    queue_next: ^Change_Node,
    change:     Change, // path owned by Watcher.allocator
}

@(private)
Subscriber :: struct {
    callback: Callback,
    data:     rawptr,
}

// Recursive async watch of one directory tree. A worker thread collects changes
// and hands them to the main thread, which drains them in watcher_poll and fans
// them out to subscribers. Deliberately generic: the explorer, the open-file
// buffers and (later) the language backend each subscribe without the watcher
// knowing about them.
Watcher :: struct {
    root:        string, // owned, absolute directory watched recursively
    allocator:   runtime.Allocator,
    subscribers: [dynamic]Subscriber,
    // Worker -> main hand-off. The worker pushes onto `incoming`; each poll moves
    // it into `pending`, which only the main thread touches. Change paths are
    // allocator-owned and freed after they are dispatched.
    incoming:    lockfree.Stack(Change_Node),
    pending:     [dynamic]Change,
    head:        int,      // first undispatched entry of `pending`; entries before it are freed
    platform:    Platform, // what the platform's worker needs
    worker:      ^thread.Thread,
    running:     bool,
}

// The worker is platform code: watch_windows.odin (ReadDirectoryChangesW), watch_linux.odin (inotify)
// and watch_posix.odin (kqueue) each supply:
//
//     Platform :: struct                     // what the worker needs
//     watch_start   :: proc(w: ^Watcher) -> bool // opens it; false when the tree cannot be watched
//     watch_worker  :: proc(w: ^Watcher)         // the worker body
//     watch_stop    :: proc(w: ^Watcher)         // makes the worker body return
//     watch_release :: proc(w: ^Watcher)         // frees what watch_start opened

// Starts watching `root` recursively. Returns false when the directory can't be
// watched; the Watcher is then inert and still safe to destroy. The worker thread
// runs until watcher_destroy.
watcher_init :: proc(w: ^Watcher, root: string) -> bool {
    w.allocator = context.allocator
    w.root = strings.clone(root)
    w.subscribers = make([dynamic]Subscriber)
    w.pending = make([dynamic]Change)

    if !watch_start(w) {
        return false
    }

    w.worker = thread.create_and_start_with_poly_data(w, watch_worker)
    if w.worker == nil {
        // Inert, and destroy must not join a thread that never started.
        watch_release(w)
        return false
    }
    w.running = true
    return true
}

// Registers a subscriber. Meant to be called at setup, before the poll loop runs;
// like watcher_poll it touches `subscribers` on the main thread only.
watcher_subscribe :: proc(w: ^Watcher, callback: Callback, data: rawptr) {
    if !w.running {
        return
    }
    append(&w.subscribers, Subscriber{callback = callback, data = data})
}

// Cap on how many changes one watcher_poll dispatches. A burst larger than
// this (a build writing thousands of files) is spread over several frames
// instead of stalling one; the rest stays in `pending` for the next poll.
WATCH_DRAIN_MAX :: 256

// How far the read cursor may run ahead before the dispatched head is dropped.
// Without it a burst longer than the drain rate grows `pending` for as long as
// it lasts, since the buffer is otherwise reclaimed only once it empties.
@(private)
WATCH_COMPACT_AT :: 4096

// Drains up to WATCH_DRAIN_MAX changes gathered since the last call and
// delivers each to every subscriber. Call once per frame on the main thread.
// Change paths are freed after dispatch, so a subscriber must copy anything
// it keeps.
watcher_poll :: proc(w: ^Watcher) {
    if !w.running {
        return
    }

    node := lockfree.stack_take(&w.incoming)
    for node != nil {
        next := node.queue_next
        append(&w.pending, node.change)
        free(node, w.allocator)
        node = next
    }

    changes := make([dynamic]Change, context.temp_allocator)
    count   := min(len(w.pending) - w.head, WATCH_DRAIN_MAX)
    append(&changes, ..w.pending[w.head:][:count])
    w.head += count
    // Reclaim only once the queue is empty; a burst is dispatched by moving the
    // cursor, not by memmoving the tail under the mutex on every poll. A burst
    // that outruns the drain never empties it, so the tail moves down once the
    // cursor is far enough for the copy to be worth its cost.
    if w.head >= len(w.pending) {
        clear(&w.pending)
        w.head = 0
    } else if w.head >= WATCH_COMPACT_AT {
        remaining := copy(w.pending[:], w.pending[w.head:])
        resize(&w.pending, remaining)
        w.head = 0
    }

    for change in changes {
        for sub in w.subscribers {
            sub.callback(sub.data, change)
        }
        delete(change.path, w.allocator)
    }
}

// Stops the worker and releases everything. Safe on an inert (failed-init)
// watcher, and safe twice: closing the workspace destroys it and quitting
// destroys it again.
watcher_destroy :: proc(w: ^Watcher) {
    if w.running {
        watch_stop(w)
        thread.join(w.worker)
        thread.destroy(w.worker)
        w.running = false
    }
    watch_release(w)
    // Changes gathered but never polled still own their path strings. The ones
    // before `head` were dispatched and freed already.
    for change in w.pending[w.head:] {
        delete(change.path, w.allocator)
    }
    node := lockfree.stack_take(&w.incoming)
    for node != nil {
        next := node.queue_next
        delete(node.change.path, w.allocator)
        free(node, w.allocator)
        node = next
    }
    delete(w.pending)
    delete(w.subscribers)
    delete(w.root)
    w^ = {} // inert again, so the next destroy frees nothing a second time
}

// Clones `path` into watcher-owned memory and queues the change for the main thread.
@(private)
watch_emit :: proc(w: ^Watcher, kind: Change_Kind, path: string) {
    node, err := new(Change_Node, w.allocator)
    if err != nil {
        return
    }
    node.change = Change{kind = kind, path = strings.clone(path, w.allocator)}
    lockfree.stack_push(&w.incoming, node)
}
