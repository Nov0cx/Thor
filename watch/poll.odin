package watch

import "base:intrinsics"
import "core:time"

// Polling fallback watcher: snapshots the tree on an interval and emits diffs.

// Interval between snapshots and sleep slice for shutdown checks.
@(private)
SCAN_INTERVAL :: 1 * time.Second

@(private)
SLEEP_SLICE :: 100 * time.Millisecond

// Snapshots the tree until `stopping` is set, emitting what moved between two snapshots. The caller
// supplies the flag its own watch_stop writes. Two owned snapshots swap roles, so steady state allocates nothing.
@(private)
poll_worker :: proc(w: ^Watcher, stopping: ^bool) {
    a, b: Scan
    scan_tree(&a, w.root, w.allocator)
    defer scan_destroy(&a)
    defer scan_destroy(&b)

    previous := &a
    current  := &b
    for !intrinsics.atomic_load(stopping) {
        poll_sleep(stopping)
        if intrinsics.atomic_load(stopping) {
            break
        }

        scan_tree(current, w.root, w.allocator)
        for change in scan_diff(previous^, current^) {
            watch_emit(w, change.kind, change.path)
        }
        previous, current = current, previous
        free_all(context.temp_allocator)
    }
}

// Sleeps one interval, but wakes often enough to see a shutdown.
@(private)
poll_sleep :: proc(stopping: ^bool) {
    slept: time.Duration
    for slept < SCAN_INTERVAL && !intrinsics.atomic_load(stopping) {
        time.sleep(SLEEP_SLICE)
        slept += SLEEP_SLICE
    }
}
