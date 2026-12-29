package font

import "base:runtime"
import "core:c"
import "core:log"
import "core:os"
import "core:slice"
import stbtt "vendor:stb/truetype"
import hb "../vendor/odin-harfbuzz/harfbuzz"
import ot "../vendor/odin-harfbuzz/harfbuzz/ot"

import "core:sync"
import "core:testing"
import "core:time"

import "../platform"

// A glyph wider than any atlas this input packs into must not be packed:
// doing so would overrun into the next row or past the buffer entirely.
// Not reachable with a shipped font manifest (every family preloads dozens
// of glyphs, so the sqrt-derived atlas dwarfs any single glyph), but the
// packer must not corrupt memory if that ever stopped being true.
@(test)
test_pack_glyph_atlas_rejects_oversized_glyph :: proc(t: ^testing.T) {
    glyphs := make([]Glyph_Bitmap, 3, context.temp_allocator)
    glyphs[0] = {width = 10, height = 10}
    glyphs[1] = {width = 100_000, height = 10} // wider than any atlas this produces
    glyphs[2] = {width = 10, height = 10}

    atlas, atlas_w, atlas_h, recs := pack_glyph_atlas(glyphs, 16, "test")
    defer delete(atlas)
    defer delete(recs)

    testing.expect_value(t, recs[1], platform.Rect{})
    for i in ([2]int{0, 2}) {
        rec := recs[i]
        testing.expect(t, rec.x >= 0 && rec.y >= 0, "negative rec origin")
        testing.expect(t, rec.x + rec.w <= cast(f32)atlas_w, "rec overruns atlas width")
        testing.expect(t, rec.y + rec.h <= cast(f32)atlas_h, "rec overruns atlas height")
    }
}

// A glyph taller than the nominal font size must grow the atlas to fit its
// own bitmap, not just the usual size-based row height.
@(test)
test_pack_glyph_atlas_grows_for_tall_glyph :: proc(t: ^testing.T) {
    glyphs := make([]Glyph_Bitmap, 2, context.temp_allocator)
    glyphs[0] = {width = 10, height = 10}
    glyphs[1] = {width = 10, height = 500} // far taller than the requested size

    atlas, _, atlas_h, recs := pack_glyph_atlas(glyphs, 16, "test")
    defer delete(atlas)
    defer delete(recs)

    rec := recs[1]
    testing.expect(t, rec.y + rec.h <= cast(f32)atlas_h, "tall glyph overruns atlas height")
}

// A row must advance by its tallest glyph: advancing by the nominal size lets
// a tall glyph overlap the rects of the row packed after it.
@(test)
test_pack_glyph_atlas_rows_do_not_overlap :: proc(t: ^testing.T) {
    glyphs := make([]Glyph_Bitmap, 40, context.temp_allocator)
    for &glyph in glyphs {
        glyph = {width = 30, height = 10}
    }
    glyphs[5] = {width = 30, height = 200} // taller than the nominal row

    atlas, _, _, recs := pack_glyph_atlas(glyphs, 16, "test")
    defer delete(atlas)
    defer delete(recs)

    for i in 0 ..< len(glyphs) {
        for j in i + 1 ..< len(glyphs) {
            a, b := recs[i], recs[j]
            overlaps := a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
            testing.expectf(t, !overlaps, "rects %d %v and %d %v overlap", i, a, j, b)
        }
    }
}

// Runs manifest loading plus the full async CPU rasterization pipeline
// headlessly (the texture upload is skipped when no GPU is ready).
// Run from the repository root: odin test font
// One test proc: both phases share the global font state, and the test runner
// runs separate tests in parallel.
@(test)
test_async_font_load :: proc(t: ^testing.T) {
    check_full_async_load(t)
    check_selective_preload(t)
    check_user_manifest(t)
    check_manifest_error_logged(t)
    check_style_faces(t)
    check_broken_manifest(t)
    check_fallback_glyphs(t)
}

// A family's own bold and italic faces are drawn through it; a style it has no
// face for stays synthetic. The faces are never listed.
@(private = "file")
check_style_faces :: proc(t: ^testing.T) {
    preload_families := [1]string{"JetBrainsMono"}
    begin_async_load("assets/fonts/fonts.json", "assets/icons/icons.json", Preload{families = preload_families[:]})
    finish_async_load()
    defer shutdown()

    for name in family_names() {
        testing.expect(t, !families[name].variant, "a style face is listed")
    }
    testing.expect(t, !set_default_family("JetBrainsMono:bold"), "a style face became the default")

    face, rest := resolve_style("JetBrainsMono", {.Bold})
    testing.expect_value(t, face, "JetBrainsMono:bold")
    testing.expect_value(t, rest, Style{})
    face, rest = resolve_style("", {.Bold, .Italic})
    testing.expect_value(t, face, "JetBrainsMono:bold_italic")
    testing.expect_value(t, rest, Style{})

    // Fira Code ships a bold face and no italic one.
    face, rest = resolve_style("FiraCode", {.Italic})
    testing.expect_value(t, face, "FiraCode")
    testing.expect_value(t, rest, Style{.Italic})
    face, rest = resolve_style("FiraCode", {.Bold, .Italic})
    testing.expect_value(t, face, "FiraCode:bold")
    testing.expect_value(t, rest, Style{.Italic})

    face, rest = resolve_style("DepartureMono", {.Bold})
    testing.expect_value(t, face, "DepartureMono")
    testing.expect_value(t, rest, Style{.Bold})

    // A face is read on first use and measures like any family.
    testing.expect(t, measure("bold", 16, "JetBrainsMono", 0, {.Bold}) > 0, "the bold face did not measure")
}

// Counts the errors logged from any thread.
@(private = "file")
Error_Count :: struct {
    errors: int,
}

@(private = "file")
count_errors :: proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
    if level >= .Error {
        sync.atomic_add(&(^Error_Count)(data).errors, 1)
    }
}

// An icon manifest that cannot load is logged by the loader thread.
@(private = "file")
check_manifest_error_logged :: proc(t: ^testing.T) {
    count: Error_Count
    {
        context.logger = runtime.Logger{count_errors, &count, .Debug, {}}
        begin_async_load("assets/fonts/fonts.json", "missing/icons.json")
        finish_async_load()
        shutdown()
    }
    testing.expect(t, sync.atomic_load(&count.errors) > 0, "a missing icon manifest logged no error")
}

// A user manifest adds its families to the shipped ones and wins the default.
// Its paths are relative to its own folder.
@(private = "file")
check_user_manifest :: proc(t: ^testing.T) {
    dir  :: "thor_user_fonts.tmp"
    path :: dir + "/fonts.json"
    body := "{\"default\": \"UserMono\", \"fonts\": {\"UserMono\": {\"path\": \"../assets/fonts/Hack/Hack-Regular.ttf\"}}}"
    if !os.exists(dir) {
        testing.expect_value(t, os.make_directory(dir), nil)
    }
    testing.expect_value(t, os.write_entire_file(path, body), nil)
    defer {
        os.remove(path)
        os.remove(dir)
    }

    preload_families := [1]string{"JetBrainsMono"}
    preload_packs    := [1]string{"material"}
    begin_async_load(
        "assets/fonts/fonts.json",
        "assets/icons/icons.json",
        Preload{families = preload_families[:], icon_packs = preload_packs[:], user_manifest = path},
    )
    finish_async_load()
    defer shutdown()

    testing.expect_value(t, default_family_name, "UserMono")
    testing.expect_value(t, len(family_names()), 11)
    user, user_ok := families["UserMono"]
    testing.expect(t, user_ok, "user family not registered")
    if user_ok {
        testing.expect(t, len(user.file_data) > 0, "the user default was not read")
    }
}

// An empty Preload bakes every family, the pre-selective-startup pipeline.
@(private = "file")
check_full_async_load :: proc(t: ^testing.T) {
    begin_async_load("assets/fonts/fonts.json", "assets/icons/icons.json")
    finish_async_load()
    defer shutdown()

    testing.expect_value(t, default_family_name, "JetBrainsMono")

    mono, family_ok := families["JetBrainsMono"]
    testing.expect(t, family_ok, "JetBrainsMono family missing")
    if family_ok {
        testing.expect_value(t, len(mono.cache), 6)
        for size in ([6]i32{14, 15, 16, 17, 18, 20}) {
            font, ok := mono.cache[size]
            testing.expect(t, ok, "font size missing from cache")
            if !ok {
                continue
            }
            testing.expect_value(t, font.size, size)
            // JetBrains Mono covers 325 of the 327 requested codepoints;
            // on top of those the shaping probes bake ligature glyphs.
            testing.expect(t, len(font.glyphs) > 325, "expected ligature glyphs beyond the 325 cmap glyphs")
            testing.expect(t, font.glyphs != nil, "glyphs not set")

            shaped, shaped_ok := mono.shaped[size]
            testing.expect(t, shaped_ok, "shaped map missing for preloaded size")
            testing.expect(t, len(shaped) > 325, "shaped map missing ligature glyphs")

            // Every glyph rect must lie inside the atlas dimensions recorded
            // during packing (texture is empty headless, so check via recs).
            for glyph in font.glyphs {
                rec := glyph.rect
                testing.expect(t, rec.x >= 0 && rec.y >= 0, "negative rec origin")
                testing.expect(t, rec.w >= 0 && rec.h >= 0, "negative rec size")
            }
        }
    }

    // Iosevka ships subset to the ranges build_codepoint_list asks for, so it
    // must cover every one of them and still carry its calt ligatures.
    iosevka, iosevka_ok := families["Iosevka"]
    testing.expect(t, iosevka_ok, "Iosevka family missing")
    if iosevka_ok {
        testing.expect_value(t, len(iosevka.cache), 4)
        for size in ([4]i32{15, 17, 18, 20}) {
            font, ok := iosevka.cache[size]
            testing.expect(t, ok, "Iosevka size missing from cache")
            if !ok {
                continue
            }
            testing.expect(t, cast(i32)len(font.glyphs) >= cast(i32)len(iosevka.codepoints), "Iosevka is missing requested codepoints")
        }
        // shape_line hands back the shared buffer, so keep the glyph id before
        // shaping again.
        arrow, arrow_n := shape_line(iosevka, "->")
        testing.expect_value(t, arrow_n, 2)
        if arrow_n == 2 {
            arrow_gid    := arrow[0].codepoint
            dash, dash_n := shape_line(iosevka, "-")
            testing.expect_value(t, dash_n, 1)
            if dash_n == 1 {
                testing.expect(t, arrow_gid != dash[0].codepoint, "'->' did not trigger ligature substitution")
            }
        }
    }

    icons, icons_ok := families[ICON_FAMILY]
    testing.expect(t, icons_ok, "icon family missing")
    if icons_ok {
        testing.expect_value(t, len(icons.cache), 3)
        for size in ([3]i32{14, 16, 18}) {
            font, ok := icons.cache[size]
            testing.expect(t, ok, "icon size missing from cache")
            if !ok {
                continue
            }
            // Every preloaded icon name must resolve to a baked glyph.
            testing.expect_value(t, cast(i32)len(font.glyphs), cast(i32)len(icons.codepoints))
        }
    }

    devicons, devicons_ok := families["devicons"]
    testing.expect(t, devicons_ok, "devicons family missing")
    if devicons_ok {
        testing.expect_value(t, len(devicons.cache), 3)
        for size in ([3]i32{14, 16, 18}) {
            font, ok := devicons.cache[size]
            testing.expect(t, ok, "devicon size missing from cache")
            if !ok {
                continue
            }
            testing.expect_value(t, cast(i32)len(font.glyphs), cast(i32)len(devicons.codepoints))
        }
    }

    mdi, mdi_ok := families["mdi"]
    testing.expect(t, mdi_ok, "mdi icon family missing")
    if mdi_ok {
        testing.expect_value(t, mdi.pack_group, "files")
        testing.expect_value(t, len(mdi.cache), 3)
        for size in ([3]i32{14, 16, 18}) {
            font, ok := mdi.cache[size]
            testing.expect(t, ok, "mdi icon size missing from cache")
            if !ok {
                continue
            }
            // MDI lives in Plane 15, so this also covers astral codepoints
            // surviving the manifest's surrogate pairs into the atlas.
            testing.expect_value(t, cast(i32)len(font.glyphs), cast(i32)len(mdi.codepoints))
        }
    }

    odin_icons, odin_ok := families["odin"]
    testing.expect(t, odin_ok, "odin icon family missing")
    if odin_ok {
        testing.expect_value(t, len(odin_icons.cache), 3)
        for size in ([3]i32{14, 16, 18}) {
            font, ok := odin_icons.cache[size]
            testing.expect(t, ok, "odin icon size missing from cache")
            if !ok {
                continue
            }
            testing.expect_value(t, cast(i32)len(font.glyphs), cast(i32)len(odin_icons.codepoints))
        }
    }

    material, material_ok := families["material"]
    testing.expect(t, material_ok, "material icon family missing")
    if material_ok {
        testing.expect_value(t, material.pack_group, "primary")
        testing.expect_value(t, len(material.cache), 3)
        for size in ([3]i32{14, 16, 18}) {
            font, ok := material.cache[size]
            testing.expect(t, ok, "material icon size missing from cache")
            if !ok {
                continue
            }
            testing.expect_value(t, cast(i32)len(font.glyphs), cast(i32)len(material.codepoints))
        }
    }

    // Backticks (and other characters JetBrains Mono substitutes via calt)
    // must still render: the baked atlas has the backtick codepoint glyph, and
    // draw_line_shaped falls back to it when shaping yields an unbaked glyph id.
    if family, ok := families["JetBrainsMono"]; ok {
        font           := get_font(17, "JetBrainsMono")
        _, backtick_ok := glyph_index(font, '`')
        testing.expect(t, backtick_ok, "backtick glyph not baked into the atlas")

        fence    := "```"
        infos, n := shape_line(family, fence)
        testing.expect_value(t, n, 3) // three glyphs, one per backtick (no ligature)
        shaped   := family.shaped[17]
        unmapped := 0
        for i in 0 ..< n {
            gid := cast(u32)infos[i].codepoint
            if _, mapped := shaped[gid]; !mapped {
                unmapped += 1
                // The unbaked case the fallback exists for; the source char is
                // a backtick, which is baked, so it still draws.
                cluster := cast(int)infos[i].cluster
                testing.expect(t, fence[cluster] == '`', "fallback source char is not a backtick")
            }
        }
        // JetBrains Mono substitutes every backtick with a contextual-alternate
        // glyph that isn't in the atlas, so the fallback path must be exercised.
        testing.expect(t, unmapped > 0, "expected backtick to hit the codepoint fallback")
    }

    // An icon outside the preload list is rasterized from its own family.
    if family, ok := families[ICON_FAMILY]; ok {
        missing: rune = 0
        for _, code in family.own_icons {
            if !slice.contains(family.codepoints, code) {
                missing = code
                break
            }
        }
        testing.expect(t, missing != 0, "every icon is preloaded; the test needs one that is not")
        if missing != 0 {
            glyph, glyph_ok := fallback_glyph(family, 16, missing)
            testing.expect(t, glyph_ok, "an icon family refused the fallback")
            testing.expect(t, glyph.rect.w > 0, "a non-preloaded icon has no bitmap")
            testing.expect(t, glyph.advance > 0, "a non-preloaded icon has no advance")
        }
    }

    // A size the manifest never named must bake the same way a preloaded one
    // does: without a shaped map, shape_place_line drops the line to the
    // codepoint fallback and the size silently loses ligatures and bidi.
    if family, ok := families["JetBrainsMono"]; ok {
        LAZY_SIZE :: 23

        _, preloaded := family.shaped[LAZY_SIZE]
        testing.expect(t, !preloaded, "test size is preloaded, so it proves nothing")

        font := get_font(LAZY_SIZE, "JetBrainsMono")
        testing.expect_value(t, font.size, i32(LAZY_SIZE))

        shaped, shaped_ok := family.shaped[LAZY_SIZE]
        testing.expect(t, shaped_ok, "lazily baked size has no shaped map")
        testing.expect(t, len(shaped) > 325, "lazily baked size is missing its ligature glyphs")
    }

    codepoint, found := icon_codepoint("folder")
    testing.expect(t, found, "folder icon missing from icon map")
    testing.expect(t, codepoint >= 0xE000, "folder icon not in private use area")

    dev_codepoint, dev_found := icon_codepoint("devicon-c-plain")
    testing.expect(t, dev_found, "devicon-c-plain missing from icon map")
    testing.expect(t, dev_codepoint >= 0xE000, "devicon glyph not in private use area")

    odin_codepoint, odin_found := icon_codepoint("odin")
    testing.expect(t, odin_found, "odin icon missing from icon map")
    testing.expect_value(t, odin_codepoint, rune(0xE900))

    seam_codepoint, seam_found := icon_codepoint("seam")
    testing.expect(t, seam_found, "seam icon missing from icon map")
    testing.expect_value(t, seam_codepoint, rune(0xE900))

    smi_codepoint, smi_found := icon_codepoint("seam-interface")
    testing.expect(t, smi_found, "seam-interface icon missing from icon map")
    testing.expect_value(t, smi_codepoint, rune(0xE901))

    // Both "icons" (tabler) and "material" claim pack_group "primary", so
    // exactly one must win as the default and be switchable at runtime.
    labels, names := icon_pack_choices("primary")
    testing.expect_value(t, len(names), 2)
    testing.expect_value(t, len(labels), 2)

    testing.expect(t, icon_set_active_pack("primary", "icons"), "tabler pack should be selectable")
    tabler_folder, tabler_found := icon_codepoint("folder")
    testing.expect(t, tabler_found, "folder missing while tabler pack active")
    testing.expect_value(t, icon_active_pack("primary"), "icons")

    testing.expect(t, icon_set_active_pack("primary", "material"), "material pack should be selectable")
    material_folder, material_found := icon_codepoint("folder")
    testing.expect(t, material_found, "folder missing while material pack active")
    testing.expect_value(t, icon_active_pack("primary"), "material")
    testing.expect(t, tabler_folder != material_folder, "expected different glyphs per pack")

    testing.expect(t, !icon_set_active_pack("primary", "devicons"), "devicons is not a primary-group pack")
    testing.expect(t, !icon_set_active_pack("primary", "no-such-pack"), "unknown pack should fail")

    // The "files" group backs the tree's filetype- names the same way.
    file_labels, file_names := icon_pack_choices("files")
    testing.expect_value(t, len(file_names), 2)
    testing.expect_value(t, len(file_labels), 2)

    testing.expect(t, icon_set_active_pack("files", "devicons"), "devicon file pack should be selectable")
    devicon_rust, devicon_rust_found := icon_codepoint("filetype-rust")
    testing.expect(t, devicon_rust_found, "filetype-rust missing while devicon pack active")
    testing.expect_value(t, icon_active_pack("files"), "devicons")

    testing.expect(t, icon_set_active_pack("files", "mdi"), "mdi file pack should be selectable")
    mdi_rust, mdi_rust_found := icon_codepoint("filetype-rust")
    testing.expect(t, mdi_rust_found, "filetype-rust missing while mdi pack active")
    testing.expect_value(t, icon_active_pack("files"), "mdi")
    testing.expect(t, devicon_rust != mdi_rust, "expected different glyphs per file pack")
    testing.expect(t, mdi_rust > 0xFFFF, "mdi glyph should decode from a surrogate pair")

    // Switching the file pack must not disturb the primary pack's names.
    testing.expect_value(t, icon_active_pack("primary"), "material")

    // Shaping "->" must substitute the ligature glyphs, and every glyph the
    // shaper emits must be drawable from the baked atlas.
    if family, ok := families["JetBrainsMono"]; ok {
        testing.expect(t, family.hb_font != nil, "HarfBuzz font not initialized")

        arrow_gids: [2]u32
        infos, n := shape_line(family, "->")
        testing.expect_value(t, n, 2)
        if n == 2 {
            arrow_gids[0] = cast(u32)infos[0].codepoint
            arrow_gids[1] = cast(u32)infos[1].codepoint

            dash_infos, dash_n := shape_line(family, "-")
            testing.expect_value(t, dash_n, 1)
            dash_gid := cast(u32)dash_infos[0].codepoint

            testing.expect(t, arrow_gids[0] != dash_gid, "'->' did not trigger ligature substitution")

            shaped := family.shaped[17]
            for gid in arrow_gids {
                _, mapped := shaped[gid]
                testing.expect(t, mapped, "ligature glyph not baked into the atlas")
            }
        }
    }

    // measure must walk the same shaped placement draw draws, or a
    // ligature (one glyph with its own advance) measures as the sum of the two
    // codepoints it replaced. Both text families are monospace, so every line
    // stays a whole number of cells wide, ligature or not. The samples are
    // ASCII, so len() is the cell count.
    for name in ([2]string{"JetBrainsMono", "Iosevka"}) {
        cell := measure("0", 17, name)
        testing.expect(t, cell > 0, "monospace cell width not measured")
        // "```" is the unbaked-glyph fallback, which must advance one cell too.
        for line in ([?]string{"->", "=>", "!=", "::", "...", "```", "a -> b", "<==>", "|||>"}) {
            testing.expect_value(t, measure(line, 17, name), cell * cast(i32)len(line))
        }
        // Multiple lines measure as the widest line.
        testing.expect_value(t, measure("ab\nabcd\na", 17, name), cell * 4)

        // A tab advances to the next stop, not by one space. A tab already on a
        // stop advances a whole span, so it is never zero-width.
        testing.expect_value(t, measure("\t", 17, name), cell * 4)
        testing.expect_value(t, measure("a\t", 17, name), cell * 4)
        testing.expect_value(t, measure("abc\t", 17, name), cell * 4)
        testing.expect_value(t, measure("abcd\t", 17, name), cell * 8)
        testing.expect_value(t, measure("\tab", 17, name), cell * 6)

        // tab_origin moves the grid: the same tab measured as if it started two
        // cells into the line reaches the same stop, so it is two cells wide.
        testing.expect_value(t, measure("\t", 17, name, cell * 2), cell * 2)
        // Measuring a line in pieces totals the same as measuring it whole.
        piece := measure("ab", 17, name)
        testing.expect_value(t, piece + measure("\tc", 17, name, piece), measure("ab\tc", 17, name))
    }

    // The tab width reaches shaping without a cache clear: a tab is placed as a
    // marker and resolved when the placement is walked, so the cached line stays
    // valid. Restored to the default for any later test.
    {
        cell   := measure("0", 17, "JetBrainsMono")
        before := shape_cache_len(&shape_cache)
        testing.expect_value(t, measure("\ta", 17, "JetBrainsMono"), cell * 5)
        set_tab_width(8)
        testing.expect_value(t, tab_width(), 8)
        testing.expect_value(t, measure("\ta", 17, "JetBrainsMono"), cell * 9)
        // The line was shaped once; the width change added no cache entry.
        testing.expect_value(t, shape_cache_len(&shape_cache), before + 1)
        set_tab_width(4)
        testing.expect_value(t, measure("\ta", 17, "JetBrainsMono"), cell * 5)
    }

    // The ligatures setting reaches shaping: with it off, "->" shapes to the
    // plain glyphs the codepoints carry. Left back on for any later test.
    // This also doubles as the shape cache's key regression test: a cache
    // that forgot the ligatures flag in its key would return the pre-toggle
    // glyphs and fail the width assertion below.
    if family, ok := families["JetBrainsMono"]; ok {
        dash_infos, dash_n := shape_line(family, "-")
        testing.expect_value(t, dash_n, 1)
        dash_gid := cast(u32)dash_infos[0].codepoint

        set_ligatures(false)
        testing.expect(t, !ligatures_enabled(), "ligature toggle not recorded")
        plain, plain_n := shape_line(family, "->")
        testing.expect_value(t, plain_n, 2)
        if plain_n == 2 {
            testing.expect_value(t, cast(u32)plain[0].codepoint, dash_gid)
        }
        // A monospace family measures the same either way.
        cell := measure("0", 17, "JetBrainsMono")
        testing.expect_value(t, measure("->", 17, "JetBrainsMono"), cell * 2)

        set_ligatures(true)
        back, back_n := shape_line(family, "->")
        testing.expect_value(t, back_n, 2)
        if back_n == 2 {
            testing.expect(t, cast(u32)back[0].codepoint != dash_gid, "ligature not restored")
        }
    }

    // A line measured twice must agree whether the second call hits the
    // cache or not, and the cache's resident count must grow only on a true
    // miss (new content), not on a repeat of content already shaped.
    defer shape_cache_clear(&shape_cache)
    line := "if x == 1 { return true }"
    w1   := measure(line, 17, "JetBrainsMono")
    w2   := measure(line, 17, "JetBrainsMono")
    testing.expect_value(t, w1, w2)

    before := shape_cache_len(&shape_cache)
    _ = measure("first unique line", 17, "JetBrainsMono")
    after_first := shape_cache_len(&shape_cache)
    testing.expect_value(t, after_first, before + 1)
    _ = measure("first unique line", 17, "JetBrainsMono")
    testing.expect_value(t, shape_cache_len(&shape_cache), after_first)
    _ = measure("second unique line", 17, "JetBrainsMono")
    testing.expect_value(t, shape_cache_len(&shape_cache), after_first + 1)

    // The x of an offset and the offset at an x agree with each other and with
    // the measured width, a ligature included.
    for text in ([]string{"if x == 1 { return }", "a -> b", "\tx"}) {
        testing.expect_value(t, offset_at(text, len(text), 17, "JetBrainsMono"), f32(measure(text, 17, "JetBrainsMono")))
        prev := f32(-1)
        for i in 0 ..= len(text) {
            x := offset_at(text, i, 17, "JetBrainsMono")
            testing.expectf(t, x >= prev, "%q: x of %d went back", text, i)
            prev = x
            if i > 0 {
                testing.expectf(t, index_at(text, x, 17, "JetBrainsMono") == i, "%q: offset %d does not round-trip", text, i)
            }
        }
    }
    // Inside the "->" ligature the offset lands part of the way through it.
    arrow_start := offset_at("a -> b", 2, 17, "JetBrainsMono")
    arrow_mid   := offset_at("a -> b", 3, 17, "JetBrainsMono")
    arrow_end   := offset_at("a -> b", 4, 17, "JetBrainsMono")
    testing.expect(t, arrow_start < arrow_mid && arrow_mid < arrow_end, "the caret inside a ligature does not move")

    // A character outside the baked set comes from the family's own file, and
    // one no font has draws as a blank that still advances.
    if family, ok := families["JetBrainsMono"]; ok {
        zhe, zhe_ok := fallback_glyph(family, 17, 0x0416)
        testing.expect(t, zhe_ok && zhe.page >= 1 && zhe.rect.w > 0, "Cyrillic Zhe was not taken from the family file")
        none, none_ok := fallback_glyph(family, 17, 0x10FFFD)
        testing.expect(t, none_ok && none.page == 0 && none.advance > 0, "a missing character has no blank advance")
        testing.expect(t, measure("\u0416\u0416", 17, "JetBrainsMono") > measure("\u0416", 17, "JetBrainsMono"), "fallback glyphs do not advance")
    }
}

// The startup path: only the named families and icon packs bake; the rest
// register for the pickers and bake on first use (get_font) or ahead of a
// picker (prebake_async).
@(private = "file")
check_selective_preload :: proc(t: ^testing.T) {
    preload_families := [1]string{"Iosevka"}
    preload_packs    := [2]string{"material", "mdi"}
    extra_sizes      := [1]i32{28}
    begin_async_load(
        "assets/fonts/fonts.json",
        "assets/icons/icons.json",
        Preload{families = preload_families[:], icon_packs = preload_packs[:], extra_sizes = extra_sizes[:]},
    )
    finish_async_load()
    defer shutdown()

    // The manifest default always bakes, with the extra size on top.
    jetbrains, jetbrains_ok := families["JetBrainsMono"]
    testing.expect(t, jetbrains_ok, "JetBrainsMono family missing")
    if jetbrains_ok {
        testing.expect_value(t, len(jetbrains.cache), 7) // 6 manifest sizes + 28
        font, ok := jetbrains.cache[28]
        testing.expect(t, ok, "extra size 28 not baked")
        if ok {
            testing.expect_value(t, font.size, i32(28))
        }
    }

    iosevka, iosevka_ok := families["Iosevka"]
    testing.expect(t, iosevka_ok, "Iosevka family missing")
    if iosevka_ok {
        testing.expect_value(t, len(iosevka.cache), 5) // 4 manifest sizes + 28
        testing.expect(t, iosevka.hb_font != nil, "baked family has no shaping font")
    }

    // Outside the preload set: registered without file data or atlases, but
    // still listed for the font picker.
    cascadia, cascadia_ok := families["CascadiaCode"]
    testing.expect(t, cascadia_ok, "deferred family not registered")
    if cascadia_ok {
        testing.expect_value(t, len(cascadia.file_data), 0)
        testing.expect_value(t, len(cascadia.cache), 0)
        testing.expect(t, cascadia.hb_font == nil, "deferred family has a shaping font")
    }
    testing.expect_value(t, len(family_names()), 10)

    // Wanted icon packs bake at the manifest sizes; the others defer, yet their
    // names still resolve (the pack pickers need the full map).
    material, material_ok := families["material"]
    testing.expect(t, material_ok, "material icon family missing")
    if material_ok {
        testing.expect_value(t, len(material.cache), 3)
    }
    tabler, tabler_ok := families[ICON_FAMILY]
    testing.expect(t, tabler_ok, "deferred icon family not registered")
    if tabler_ok {
        testing.expect_value(t, len(tabler.file_data), 0)
        testing.expect_value(t, len(tabler.cache), 0)
    }
    _, dev_found := icon_codepoint("devicon-c-plain")
    testing.expect(t, dev_found, "deferred pack's icon missing from the icon map")

    // First use of a deferred family reads, probes and bakes it, ligatures and
    // shaping font included.
    lazy := get_font(17, "CascadiaCode")
    testing.expect_value(t, lazy.size, i32(17))
    if cascadia_ok {
        testing.expect(t, len(cascadia.file_data) > 0, "lazy bake did not read the file")
        testing.expect(t, cascadia.hb_font != nil, "lazy bake has no shaping font")
        shaped, shaped_ok := cascadia.shaped[17]
        testing.expect(t, shaped_ok, "lazy bake has no shaped map")
        testing.expect(t, len(shaped) > 0, "lazy shaped map is empty")

        arrow, arrow_n := shape_line(cascadia, "->")
        testing.expect_value(t, arrow_n, 2)
        if arrow_n == 2 {
            arrow_gid    := arrow[0].codepoint
            dash, dash_n := shape_line(cascadia, "-")
            testing.expect_value(t, dash_n, 1)
            if dash_n == 1 {
                testing.expect(t, arrow_gid != dash[0].codepoint, "lazy '->' did not trigger ligature substitution")
            }
        }
    }

    // Prebake bakes off-thread and publishes through the pump.
    prebake_names := [1]string{"FiraCode"}
    spawned       := prebake_async(prebake_names[:], extra_sizes[:])
    testing.expect_value(t, spawned, 5) // 4 manifest sizes + 28
    published := 0
    for _ in 0 ..< 10_000 {
        published += pump_async()
        if published >= spawned {
            break
        }
        time.sleep(time.Millisecond)
    }
    testing.expect_value(t, published, spawned)
    fira, fira_ok := families["FiraCode"]
    testing.expect(t, fira_ok, "FiraCode family missing")
    if fira_ok {
        testing.expect_value(t, len(fira.cache), 5)
        testing.expect(t, fira.hb_font != nil, "prebaked family has no shaping font")
        _, shaped_ok := fira.shaped[28]
        testing.expect(t, shaped_ok, "prebaked size has no shaped map")
    }

    // Everything cached: a repeat spawns nothing and publishes nothing.
    testing.expect_value(t, prebake_async(prebake_names[:], extra_sizes[:]), 0)
    testing.expect_value(t, pump_async(), 0)
}

// A default whose file is missing gives way to a family that loads, a repeated
// size bakes once, and an icon of a family that does not register has no name.
@(private = "file")
check_broken_manifest :: proc(t: ^testing.T) {
    DIR :: "thor_broken_fonts.tmp"
    testing.expect_value(t, os.make_directory_all(DIR), nil)
    defer os.remove_all(DIR)
    fonts := `{"default": "Gone", "fonts": {"Gone": {"path": "gone.ttf"}, "Kept": {"path": "../assets/fonts/Hack/Hack-Regular.ttf", "preload_sizes": [14, 14, 0]}}}`
    icons := `{"preload_sizes": [14], "fonts": {"lost": {"font": "gone.ttf", "icons": {"thor-lost": "x"}}}}`
    testing.expect_value(t, os.write_entire_file(DIR + "/fonts.json", fonts), nil)
    testing.expect_value(t, os.write_entire_file(DIR + "/icons.json", icons), nil)

    // The loader reports the broken files; only its log is silenced.
    {
        context.logger = log.nil_logger()
        begin_async_load(DIR + "/fonts.json", DIR + "/icons.json")
        finish_async_load()
    }
    defer shutdown()

    testing.expect_value(t, default_family_name, "Kept")
    if kept, ok := families["Kept"]; testing.expect(t, ok, "the good family is missing") {
        testing.expect_value(t, len(kept.preload_sizes), 1)
        testing.expect_value(t, len(kept.cache), 1)
    }
    testing.expect(t, measure("abc", 14) > 0, "the default does not measure")
    _, mapped := icon_codepoint("thor-lost")
    testing.expect(t, !mapped, "an icon points at a family that did not register")
}

// The codepoint path takes a character its set lacks from the fallback faces,
// and an emoji comes from the colour face where the system has one.
@(private = "file")
check_fallback_glyphs :: proc(t: ^testing.T) {
    preload_families := [1]string{"JetBrainsMono"}
    begin_async_load("assets/fonts/fonts.json", "assets/icons/icons.json", Preload{families = preload_families[:]})
    finish_async_load()
    defer shutdown()
    family, ok := families["JetBrainsMono"]
    if !testing.expect(t, ok, "JetBrainsMono family missing") {
        return
    }

    ZHE :: '\u0416'
    zhe, zhe_ok := fallback_glyph(family, 17, ZHE)
    testing.expect(t, zhe_ok && zhe.page > 0 && !zhe.colored, "Cyrillic Zhe has no gray glyph")
    set := Glyph_Set{size = 34, glyphs = {{value = '?', advance = 99}}}
    set.index = make(map[rune]i32, context.temp_allocator)
    set.index['?'] = 0
    testing.expect_value(t, codepoint_run(family, set, "\u0416", 0, 0, 17, {}, false), f32(zhe.advance))
    testing.expect_value(t, codepoint_run(nil, set, "\u0416", 0, 0, 17, {}, false), 49.5)

    when ODIN_OS == .Windows {
        if os.exists("C:/Windows/Fonts/seguiemj.ttf") {
            gray          := family.fallback[17].gray
            grin, grin_ok := fallback_glyph(family, 17, 0x1F600)
            testing.expect(t, grin_ok && grin.colored && grin.page > 0 && grin.rect.w > 4, "the emoji has no colour glyph")
            testing.expect(t, grin.page != zhe.page, "a colour glyph is on a gray page")
            // A colour page does not close the gray one.
            testing.expect_value(t, family.fallback[17].gray, gray)
            ya, _ := fallback_glyph(family, 17, 0x042F)
            testing.expect_value(t, ya.page, zhe.page)
        }
    }
}

@(test)
test_rune_is_emoji :: proc(t: ^testing.T) {
    for r in ([]rune{0x231A, 0x2705, 0x1F600, 0x1F680, 0x1FAFF}) {
        testing.expectf(t, rune_is_emoji(r), "U+%X", int(r))
    }
    // The last three have an emoji form but draw as text by default.
    for r in ([]rune{'a', 0x2500, 0x4E00, 0x20000, 0x2764, 0x00A9, 0x1F321}) {
        testing.expectf(t, !rune_is_emoji(r), "U+%X", int(r))
    }
}

// The red circle emoji has a red layer, so the channels are in the right order.
@(test)
test_palette_color_order :: proc(t: ^testing.T) {
    PATH :: "C:/Windows/Fonts/seguiemj.ttf"
    if !os.exists(PATH) {
        return
    }
    data, err := os.read_entire_file(PATH, context.allocator)
    if !testing.expect_value(t, err, nil) {
        return
    }
    defer delete(data)
    info: stbtt.fontinfo
    testing.expect(t, bool(stbtt.InitFont(&info, raw_data(data), 0)))
    blob := hb.blob_create(raw_data(data), c.uint(len(data)), .MEMORY_MODE_READONLY, nil, nil)
    defer hb.blob_destroy(blob)
    face := hb.face_create(blob, 0)
    defer hb.face_destroy(face)

    layers: [16]ot.color_layer_t
    count := c.uint(len(layers))
    ot.color_glyph_get_layers(face, hb.codepoint_t(stbtt.FindGlyphIndex(&info, 0x1F534)), 0, &count, raw_data(layers[:]))
    red := false
    for layer in layers[:count] {
        color := palette_color(face, layer.color_index)
        red |= color.r > 180 && color.g < 110 && color.b < 110 && color.a == 255
        testing.expectf(t, color.b <= color.r, "layer color %v is blue", color)
    }
    testing.expect(t, red, "the red circle has no red layer")
}

@(test)
test_color_over :: proc(t: ^testing.T) {
    red, blue := [4]u8{255, 0, 0, 255}, [4]u8{0, 0, 255, 255}
    testing.expect_value(t, color_over({}, red, 255), red)
    testing.expect_value(t, color_over(blue, red, 0), blue)
    testing.expect_value(t, color_over(blue, red, 255), red)
    // On nothing the colour stays whole and only the alpha drops.
    testing.expect_value(t, color_over({}, red, 128), [4]u8{255, 0, 0, 128})
}
