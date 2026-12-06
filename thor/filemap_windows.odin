#+build windows
package thor

import "core:mem"
import win32 "core:sys/windows"

// Reads the whole of `path` into a buffer from `allocator`. An empty file gives
// an empty slice and still succeeds. The file is mapped and copied: Windows
// refuses to truncate a mapped file, so the copy cannot fault.
file_read_whole :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
    // Every share right, or the open fails with a sharing violation whenever
    // another program holds the file: a reload runs while the editor that
    // changed the file still has it open for writing.
    wide_path := win32.utf8_to_wstring(path, context.temp_allocator)
    handle    := win32.CreateFileW(
        wide_path,
        win32.GENERIC_READ,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
        nil,
        win32.OPEN_EXISTING,
        win32.FILE_ATTRIBUTE_NORMAL,
        nil,
    )
    if handle == win32.INVALID_HANDLE_VALUE {
        return nil, false
    }
    defer win32.CloseHandle(handle)

    size: win32.LARGE_INTEGER
    if !win32.GetFileSizeEx(handle, &size) {
        return nil, false
    }
    // A zero-length mapping is an error on Windows, so an empty file stops here.
    if size <= 0 {
        return nil, true
    }

    mapping := win32.CreateFileMappingW(handle, nil, win32.PAGE_READONLY, 0, 0, nil)
    if mapping == nil {
        return nil, false
    }
    defer win32.CloseHandle(mapping)

    view := win32.MapViewOfFile(mapping, win32.FILE_MAP_READ, 0, 0, 0)
    if view == nil {
        return nil, false
    }
    defer win32.UnmapViewOfFile(view)

    buffer, err := make([]u8, int(size), allocator)
    if err != nil {
        return nil, false
    }
    copy(buffer, (cast([^]u8)view)[:size])
    return buffer, true
}
