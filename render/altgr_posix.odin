#+build !windows
package render

import "../platform"

// Asked only while Right Alt is down, so the X11 round trip costs no idle frame.
layout_has_alt_gr :: proc() -> bool {
    return platform.right_alt_types()
}
