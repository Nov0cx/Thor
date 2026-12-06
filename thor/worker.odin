package thor

import "base:runtime"
import "core:log"
import "core:thread"

// Starts `fn(data)` on a new thread. When the thread does not start, runs `fn` on this thread with its own
// temp allocator and returns nil, so the job still reaches its finished stack and its reap.
thor_spawn :: proc(data: $T, fn: proc(data: T)) -> ^thread.Thread {
    t := thread.create_and_start_with_poly_data(data, fn)
    if t != nil {
        return t
    }
    log.error("thor: a worker thread did not start; the job runs on the main thread")
    temp: runtime.Default_Temp_Allocator
    runtime.default_temp_allocator_init(&temp, 0, context.allocator)
    defer runtime.default_temp_allocator_destroy(&temp)
    context.temp_allocator = runtime.default_temp_allocator(&temp)
    fn(data)
    return nil
}

// Joins and frees a worker from thor_spawn. nil is a job that ran inline.
thor_reap_worker :: proc(t: ^thread.Thread) {
    if t != nil {
        thread.join(t)
        thread.destroy(t)
    }
}
