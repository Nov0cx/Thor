#+build !windows
package thor

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"

// Reads the whole of `path` into a buffer from `allocator`. An empty file gives
// an empty slice and still succeeds. A plain read, not a mapping: a file that
// is truncated while it is read gives fewer bytes, where a mapping gives SIGBUS.
file_read_whole :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
    path_c := strings.clone_to_cstring(path, context.temp_allocator)

    // Read-only is the empty flag set: O_RDONLY is zero.
    fd := posix.open(path_c, {})
    if fd < 0 {
        return nil, false
    }
    defer posix.close(fd)

    info: posix.stat_t
    if posix.fstat(fd, &info) != .OK {
        return nil, false
    }
    // A directory or a device reporting no size must not read as an empty
    // buffer: a save would then write a file over it.
    if !posix.S_ISREG(info.st_mode) {
        return nil, false
    }
    if info.st_size <= 0 {
        return nil, true
    }

    size        := int(info.st_size)
    buffer, err := make([]u8, size, allocator)
    if err != nil {
        return nil, false
    }
    got := 0
    for got < size {
        n := posix.read(fd, &buffer[got], c.size_t(size - got))
        if n < 0 {
            if posix.errno() == .EINTR {
                continue
            }
            delete(buffer, allocator)
            return nil, false
        }
        if n == 0 {
            break
        }
        got += int(n)
    }
    if got == size {
        return buffer, true
    }

    // The file got shorter after the fstat.
    if got == 0 {
        delete(buffer, allocator)
        return nil, true
    }
    short, short_err := make([]u8, got, allocator)
    if short_err != nil {
        delete(buffer, allocator)
        return nil, false
    }
    copy(short, buffer[:got])
    delete(buffer, allocator)
    return short, true
}
