package render

import "core:testing"

import ui "../vendor/loom/loom"

@(test)
test_rrect_path_count_ignores_radius :: proc(t: ^testing.T) {
    b: Backend
    b.opts.arc_segments = DEFAULT_ARC_SEGMENTS
    defer delete(b.path_a)
    defer delete(b.path_b)

    box := ui.Rect{0, 0, 40, 20}
    rrect_path(&b, &b.path_a, box, {tl = 1, tr = 1, br = 1, bl = 1})
    // A 1 px border insets the radius to 0; the ring still pairs every point.
    rrect_path(&b, &b.path_b, {1, 1, 38, 18}, {})
    testing.expect_value(t, len(b.path_a), 4 * (DEFAULT_ARC_SEGMENTS + 1))
    testing.expect_value(t, len(b.path_b), len(b.path_a))

    rrect_path(&b, &b.path_b, box, ui.Radius{tl = 6})
    testing.expect_value(t, len(b.path_b), len(b.path_a))
}

// A rounded image samples the same texture area as the plain quad.
@(test)
test_image_vertex_maps_the_box_onto_the_area :: proc(t: ^testing.T) {
    box := ui.Rect{10, 20, 40, 80}
    uv  := ui.Rect{0.5, 0.25, 0.5, 0.5}
    testing.expect_value(t, image_vertex(box, uv, {10, 20}).uv, [2]f32{0.5, 0.25})
    testing.expect_value(t, image_vertex(box, uv, {50, 100}).uv, [2]f32{1, 0.75})
    center := image_vertex(box, uv, {30, 60})
    testing.expect_value(t, center.uv, [2]f32{0.75, 0.5})
    testing.expect_value(t, center.pos, [2]f32{30, 60})
}
