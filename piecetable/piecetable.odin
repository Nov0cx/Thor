package piecetable

import "core:strings"

Piece_Source :: enum {
    Original,
    Add,
}

Piece :: struct {
    source: Piece_Source,
    start:  int,
    length: int,
}

Piece_Table :: struct {
    original:    string,         // owned
    add:         [dynamic]u8,    // owned
    pieces:      [dynamic]Piece, // owned
    // Total bytes, maintained by the edits so a length query walks nothing.
    length:      int,
    // The contents as buffer[front:front + size], with free space at both ends, so a patch moves the
    // shorter side of an edit. Brought up to date by piecetable_view on the first read after an edit.
    buffer:      []u8, // owned
    front:       int,
    size:        int,
    stale:       bool, // buffer must be rebuilt before it is read
    // The edits since the last read as one span: the snapshot's first `dirty_lo` bytes and last
    // `dirty_keep` bytes are still the contents' own.
    dirty:       bool,
    dirty_lo:    int,
    dirty_keep:  int,
    // Piece index and start offset of the last split, where the next scan starts; -1 when unset.
    hint_index:  int,
    hint_offset: int,
}

// A table holding `initial_text`. On an allocation failure the table is empty and the error is .Out_Of_Memory.
piecetable_create :: proc(initial_text: string = "") -> (Piece_Table, Error) {
    original, clone_err := strings.clone(initial_text)
    if clone_err != nil {
        return Piece_Table{stale = true}, .Out_Of_Memory
    }
    pt := Piece_Table{original = original, length = len(initial_text), stale = true}
    if len(pt.original) > 0 {
        if _, err := append(&pt.pieces, Piece{source = .Original, start = 0, length = len(pt.original)}); err != nil {
            piecetable_destroy(&pt)
            return Piece_Table{stale = true}, .Out_Of_Memory
        }
    }
    return pt, .None
}

piecetable_destroy :: proc(pt: ^Piece_Table) {
    delete(pt.original)
    delete(pt.add)
    delete(pt.pieces)
    delete(pt.buffer)
}

piecetable_length :: proc(pt: ^Piece_Table) -> int {
    return pt.length
}

// Replaces the contents with `text`. The new table is built first, because
// `text` can borrow this table's own snapshot, which the destroy frees. On
// .Out_Of_Memory the old contents stay.
piecetable_set_text :: proc(pt: ^Piece_Table, text: string) -> Error {
    fresh := piecetable_create(text) or_return
    piecetable_destroy(pt)
    pt^ = fresh
    return .None
}

// Splits the piece containing `pos` unless it is on a boundary, and returns the
// index of the piece starting there. Clamps `pos`; scans from the hint when it is at or before `pos`.
@(private)
piecetable_split_at :: proc(pt: ^Piece_Table, pos: int) -> int {
    if pos <= 0 {
        piecetable_set_hint(pt, 0, 0)
        return 0
    }
    if pos >= pt.length {
        // pos may be a caller's out-of-range value rather than the true end,
        // so the resulting index has no offset worth resuming from.
        piecetable_set_hint(pt, -1, 0)
        return len(pt.pieces)
    }

    i, offset := 0, 0
    if pt.hint_index >= 0 && pt.hint_index <= len(pt.pieces) && pt.hint_offset <= pos {
        i, offset = pt.hint_index, pt.hint_offset
    }

    for ; i < len(pt.pieces); i += 1 {
        piece := pt.pieces[i]
        if pos == offset {
            piecetable_set_hint(pt, i, offset)
            return i
        }
        if pos < offset + piece.length {
            local := pos - offset
            left  := Piece{source = piece.source, start = piece.start, length = local}
            right := Piece{source = piece.source, start = piece.start + local, length = piece.length - local}
            pt.pieces[i] = left
            inject_at(&pt.pieces, i + 1, right)
            piecetable_set_hint(pt, i + 1, pos)
            return i + 1
        }
        offset += piece.length
    }
    piecetable_set_hint(pt, -1, 0)
    return len(pt.pieces)
}

// Records where the next split_at may resume scanning from.
@(private)
piecetable_set_hint :: proc(pt: ^Piece_Table, index, offset: int) {
    pt.hint_index = index
    pt.hint_offset = offset
}

// Joins pieces[i - 1] and pieces[i] when they are adjacent runs of the same buffer.
@(private)
piecetable_merge_at :: proc(pt: ^Piece_Table, i: int) {
    if i <= 0 || i >= len(pt.pieces) {
        return
    }
    prev := pt.pieces[i - 1]
    next := pt.pieces[i]
    if prev.source != next.source || prev.start + prev.length != next.start {
        return
    }
    pt.pieces[i - 1].length += next.length
    ordered_remove(&pt.pieces, i)
}

// Grows `array` so `extra` more elements fit without an allocation, doubling as append does. False when the allocation fails.
@(private)
piecetable_room :: proc(array: ^[dynamic]$T, extra: int) -> bool {
    need := len(array) + extra
    if need <= cap(array) {
        return true
    }
    return reserve(array, max(need, 2 * cap(array), 8)) == nil
}

// Why a checked edit did nothing.
Error :: enum {
    None,
    Out_Of_Range,
    Out_Of_Memory,
}

// True when `pos` can start an edit: 0 <= pos <= length. The end is included,
// because an insert appends there.
piecetable_valid_offset :: proc(pt: ^Piece_Table, pos: int) -> bool {
    return pos >= 0 && pos <= pt.length
}

// True when `count` bytes from `pos` stay inside the buffer. Overflow-safe.
piecetable_valid_range :: proc(pt: ^Piece_Table, pos, count: int) -> bool {
    return pos >= 0 && count >= 0 && pos <= pt.length && count <= pt.length - pos
}

// Inserts `text` at `pos`. An out-of-range `pos` is clamped; use
// piecetable_insert_checked for an offset from outside. On .Out_Of_Memory the
// table is unchanged.
piecetable_insert :: proc(pt: ^Piece_Table, pos: int, text: string) -> Error {
    if len(text) == 0 {
        return .None
    }
    // Room for the text and for a split plus a new piece, so nothing below can fail half-way.
    if !piecetable_room(&pt.add, len(text)) || !piecetable_room(&pt.pieces, 2) {
        return .Out_Of_Memory
    }

    add_start := len(pt.add)
    append(&pt.add, text)
    piecetable_note_edit(pt, clamp(pos, 0, pt.length), 0)

    // Split before the length grows, or an append misses the end-of-buffer fast path.
    index := piecetable_split_at(pt, pos)
    pt.length += len(text)
    // The split's own hint is the true offset it landed on (pos itself may be
    // an out-of-range value split_at only clamped), so extend from that.
    at_split := pt.hint_index == index
    // Sequential typing lands at the end of the piece written by the previous
    // insert; extend it rather than adding another.
    if index > 0 {
        prev := &pt.pieces[index - 1]
        if prev.source == .Add && prev.start + prev.length == add_start {
            prev.length += len(text)
            if at_split {
                pt.hint_offset += len(text)
            }
            return .None
        }
    }
    inject_at(&pt.pieces, index, Piece{source = .Add, start = add_start, length = len(text)})
    if at_split {
        piecetable_set_hint(pt, index + 1, pt.hint_offset + len(text))
    }
    return .None
}

// Deletes `delete_length` bytes at `pos`. The range must satisfy
// piecetable_valid_range; a range that leaves the buffer removes only the part
// inside it. Use piecetable_delete_checked for a caller-supplied range. On
// .Out_Of_Memory the table is unchanged.
piecetable_delete :: proc(pt: ^Piece_Table, pos: int, delete_length: int) -> Error {
    if delete_length <= 0 {
        return .None
    }
    // Room for both splits, so nothing below can fail half-way.
    if !piecetable_room(&pt.pieces, 2) {
        return .Out_Of_Memory
    }

    start_index    := piecetable_split_at(pt, pos)
    // The split's own hint is the true offset it landed on (pos itself may be
    // an out-of-range value split_at only clamped); the second split below
    // overwrites the hint, so capture it now.
    start_at_split := pt.hint_index == start_index
    start_offset   := pt.hint_offset
    end_index      := piecetable_split_at(pt, pos + delete_length)
    // A range past the end removes less than asked, so count what really goes.
    removed        := 0
    for i in start_index ..< end_index {
        removed += pt.pieces[i].length
    }
    if removed > 0 {
        piecetable_note_edit(pt, clamp(pos, 0, pt.length), removed)
    }
    pt.length -= removed
    remove_range(&pt.pieces, start_index, end_index)
    before := len(pt.pieces)
    // Removing the span can leave two runs of one buffer touching again.
    piecetable_merge_at(pt, start_index)
    if start_at_split && len(pt.pieces) == before {
        // No merge: pieces[start_index] still starts exactly at start_offset.
        piecetable_set_hint(pt, start_index, start_offset)
    } else {
        // The merge folded the boundary into one piece, or the start itself
        // was clamped; the next split must rescan from the top.
        piecetable_set_hint(pt, -1, 0)
    }
    return .None
}

// Bounds-checked piecetable_insert: an out-of-range `pos` changes nothing and
// reports .Out_Of_Range.
@(require_results)
piecetable_insert_checked :: proc(pt: ^Piece_Table, pos: int, text: string) -> Error {
    if !piecetable_valid_offset(pt, pos) {
        return .Out_Of_Range
    }
    return piecetable_insert(pt, pos, text)
}

// Bounds-checked piecetable_delete: a range that leaves the buffer, or a
// negative one, changes nothing and reports .Out_Of_Range.
@(require_results)
piecetable_delete_checked :: proc(pt: ^Piece_Table, pos: int, delete_length: int) -> Error {
    if !piecetable_valid_range(pt, pos, delete_length) {
        return .Out_Of_Range
    }
    return piecetable_delete(pt, pos, delete_length)
}

// Widens the dirty span by an edit at `pos` that removes `removed` bytes of the current contents.
@(private)
piecetable_note_edit :: proc(pt: ^Piece_Table, pos, removed: int) {
    if pt.stale {
        return
    }
    keep := max(pt.length - pos - removed, 0)
    if !pt.dirty {
        pt.dirty, pt.dirty_lo, pt.dirty_keep = true, pos, keep
        return
    }
    pt.dirty_lo = min(pt.dirty_lo, pos)
    pt.dirty_keep = min(pt.dirty_keep, keep)
}

@(private)
piecetable_piece_bytes :: proc(pt: ^Piece_Table, piece: Piece) -> string {
    switch piece.source {
    case .Original:
        return pt.original
    case .Add:
        return string(pt.add[:])
    }
    return ""
}

// The full contents as one string, borrowed from the table. Valid until the
// first read that follows an edit — that read patches the snapshot in place.
// Callers that keep the text across an edit need piecetable_to_string.
piecetable_view :: proc(pt: ^Piece_Table) -> string {
    if pt.stale {
        piecetable_rebuild(pt)
    } else if pt.dirty {
        piecetable_patch(pt)
    }
    return string(pt.buffer[pt.front:pt.front + pt.size])
}

// Free space kept at each end of a snapshot of `n` bytes.
@(private)
piecetable_slack :: proc(n: int) -> int {
    return max(n / 16, 4096)
}

// Copies `count` bytes of the contents from offset `from` into `dst`.
@(private)
piecetable_copy_range :: proc(pt: ^Piece_Table, dst: []u8, from, count: int) {
    offset, written := 0, 0
    for piece in pt.pieces {
        if written >= count {
            break
        }
        piece_end := offset + piece.length
        if piece_end > from {
            lo    := max(from, offset) - offset
            n     := min(piece.length - lo, count - written)
            bytes := piecetable_piece_bytes(pt, piece)
            copy(dst[written:], bytes[piece.start + lo:piece.start + lo + n])
            written += n
        }
        offset = piece_end
    }
}

// Builds the snapshot from the pieces into a new buffer with slack at both ends.
@(private)
piecetable_rebuild :: proc(pt: ^Piece_Table) {
    slack      := piecetable_slack(pt.length)
    fresh, err := make([]u8, pt.length + 2 * slack)
    // A wrong snapshot could be saved over the file, so no text is better than stale text.
    if err != nil {
        panic("piecetable: out of memory for the text snapshot")
    }
    piecetable_copy_range(pt, fresh[slack:], 0, pt.length)
    delete(pt.buffer)
    pt.buffer, pt.front, pt.size = fresh, slack, pt.length
    pt.stale, pt.dirty = false, false
}

// Brings the snapshot up to date from the dirty span: the shorter of the kept prefix and suffix
// moves, and only the span is copied from the pieces.
@(private)
piecetable_patch :: proc(pt: ^Piece_Table) {
    lo, keep := pt.dirty_lo, pt.dirty_keep
    old_n, new_n := pt.size, pt.length
    delta       := new_n - old_n
    middle      := new_n - lo - keep
    suffix_fits := pt.front + new_n <= len(pt.buffer)
    prefix_fits := pt.front - delta >= 0 && pt.front - delta + new_n <= len(pt.buffer)
    switch {
    case delta == 0:
    case prefix_fits && (lo <= keep || !suffix_fits):
        copy(pt.buffer[pt.front - delta:], pt.buffer[pt.front:pt.front + lo])
        pt.front -= delta
    case suffix_fits:
        copy(pt.buffer[pt.front + lo + middle:], pt.buffer[pt.front + old_n - keep:pt.front + old_n])
    case:
        slack      := piecetable_slack(new_n)
        fresh, err := make([]u8, new_n + 2 * slack)
        if err != nil {
            panic("piecetable: out of memory for the text snapshot")
        }
        copy(fresh[slack:], pt.buffer[pt.front:pt.front + lo])
        copy(fresh[slack + lo + middle:], pt.buffer[pt.front + old_n - keep:pt.front + old_n])
        delete(pt.buffer)
        pt.buffer, pt.front = fresh, slack
    }
    piecetable_copy_range(pt, pt.buffer[pt.front + lo:pt.front + lo + middle], lo, middle)
    pt.size = new_n
    pt.dirty = false
}

// Materializes the full contents as a single string using the given allocator.
piecetable_to_string :: proc(pt: ^Piece_Table, allocator := context.allocator) -> string {
    return strings.clone(piecetable_view(pt), allocator)
}
