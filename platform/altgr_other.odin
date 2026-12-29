#+build !linux
package platform

// Whether Right Alt types characters. macOS types with Option in every layout; Windows asks the
// layout in render/altgr_windows.odin.
right_alt_types :: proc() -> bool {
    return true
}
