package odin

// memory_windows.odin and memory_posix.odin each supply:
//
//     process_memory :: proc() -> (resident, peak, private: int)
//
// The resident and private bytes of this process and the peak resident bytes, zero when unknown. bench_test.odin reads it.
