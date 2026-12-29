package font

import "base:runtime"
import "core:c"
import "core:log"
import "core:math"
import "core:os"
import stbtt "vendor:stb/truetype"

import "../platform"
import hb "../vendor/odin-harfbuzz/harfbuzz"
import ot "../vendor/odin-harfbuzz/harfbuzz/ot"

// Fonts asked for a character the family's atlas lacks, after the family's
// own file. The first file of each row that exists is used.
when ODIN_OS == .Windows {
    @(private = "file")
    SYSTEM_FALLBACKS := [][]string{
        {"C:/Windows/Fonts/seguisym.ttf"},
        {"C:/Windows/Fonts/msyh.ttc", "C:/Windows/Fonts/msyh.ttf", "C:/Windows/Fonts/simsun.ttc"},
        {"C:/Windows/Fonts/meiryo.ttc", "C:/Windows/Fonts/msgothic.ttc"},
        {"C:/Windows/Fonts/malgun.ttf"},
        {"C:/Windows/Fonts/seguiemj.ttf"},
        {"C:/Windows/Fonts/segoeui.ttf", "C:/Windows/Fonts/arial.ttf"},
    }
} else when ODIN_OS == .Darwin {
    @(private = "file")
    SYSTEM_FALLBACKS := [][]string{
        {"/System/Library/Fonts/Apple Symbols.ttf"},
        {"/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/STHeiti Light.ttc"},
        {"/System/Library/Fonts/Hiragino Sans GB.ttc"},
        {"/System/Library/Fonts/AppleSDGothicNeo.ttc"},
        {"/Library/Fonts/Arial Unicode.ttf", "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"},
        {"/System/Library/Fonts/Helvetica.ttc"},
    }
} else {
    @(private = "file")
    SYSTEM_FALLBACKS := [][]string{
        {
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
        },
        {
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
            "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
        },
        {"/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf", "/usr/share/fonts/noto/NotoSansSymbols2-Regular.ttf"},
        {"/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf", "/usr/share/fonts/noto/NotoSans-Regular.ttf"},
    }
}

// Side of one fallback atlas page, in pixels.
@(private = "file")
PAGE_SIZE :: 1024

// The colour emoji font, "" where its glyphs are images (CBDT, sbix), which are not read.
// It is asked first for a character that is an emoji by default.
@(private = "file")
EMOJI_FACE :: "C:/Windows/Fonts/seguiemj.ttf" when ODIN_OS == .Windows else ""

// Most layers of one colour glyph.
@(private = "file")
MAX_COLOR_LAYERS :: 128

// A font file the fallback reads glyphs from. The file is read on first need.
@(private = "file")
Fallback_Face :: struct {
    path:   string,
    data:   []u8, // owned by the font arena
    info:   stbtt.fontinfo,
    blob:   ^hb.blob_t, // owned; nil unless the font has colour layers
    face:   ^hb.face_t, // owned; nil unless the font has colour layers
    tried:  bool,
    loaded: bool,
}

// A glyph rasterized from a fallback face. `page` is 0 when no face has the
// character, which draws as a blank of `advance`.
Fallback_Glyph :: struct {
    page:     i32, // 1-based page of the sheet
    rect:     platform.Rect,
    offset_x: i32,
    offset_y: i32,
    advance:  i32,
    colored:  bool, // the page holds its own colours
}

// The shelf packer of the newest page of one pixel format.
Fallback_Shelf :: struct {
    page:  i32, // 1-based page of the sheet, 0 before the first
    pen_x: i32,
    pen_y: i32,
    row_h: i32,
}

// The glyphs one family and size took from the fallback faces, packed in
// shelves onto pages that grow on demand.
Fallback_Sheet :: struct {
    glyphs:   map[rune]Fallback_Glyph,
    pages:    [dynamic]platform.Texture,
    gray:     Fallback_Shelf, // coverage pages
    color:    Fallback_Shelf, // RGBA pages
    baseline: i32,            // the family's baseline below the line top, in pixels
    blank:    i32,            // the advance of a character no face has
}

@(private = "file")
system_faces: [dynamic]Fallback_Face

@(private = "file")
emoji_face: Fallback_Face

// Lists the system fallback faces that exist. Reads no font file.
@(private)
fallback_init :: proc() {
    system_faces = make([dynamic]Fallback_Face, font_allocator)
    emoji_face = {path = EMOJI_FACE}
    for row in SYSTEM_FALLBACKS {
        for path in row {
            if os.exists(path) {
                append(&system_faces, Fallback_Face{path = path})
                break
            }
        }
    }
}

// Frees the pages of every sheet. The rest goes with the font arena.
@(private)
fallback_shutdown :: proc() {
    for _, family in families {
        for _, sheet in family.fallback {
            for page in sheet.pages {
                platform.texture_free(page)
            }
        }
    }
    for &face in system_faces {
        face_destroy(&face)
    }
    face_destroy(&emoji_face)
    system_faces = nil
}

@(private = "file")
face_destroy :: proc(face: ^Fallback_Face) {
    if face.face != nil {
        hb.face_destroy(face.face)
    }
    if face.blob != nil {
        hb.blob_destroy(face.blob)
    }
    face^ = {}
}

// The tint of a glyph in text color `color`: a colour glyph keeps its own colours and takes the alpha.
@(private)
fallback_tint :: proc(colored: bool, color: platform.Color) -> platform.Color {
    return colored ? {255, 255, 255, color.a} : color
}

// The fallback glyph of `r` for `family` at `size`, rasterized on first use.
// An icon outside the preload list comes here too. False when there is no
// family or no font state.
@(private)
fallback_glyph :: proc(family: ^Font_Family, size: i32, r: rune) -> (Fallback_Glyph, bool) {
    if family == nil || size <= 0 || font_allocator.procedure == nil {
        return {}, false
    }
    context.allocator = font_allocator
    sheet := fallback_sheet(family, size)
    if glyph, ok := sheet.glyphs[r]; ok {
        return glyph, true
    }
    glyph := fallback_rasterize(family, sheet, size, r)
    sheet.glyphs[r] = glyph
    return glyph, true
}

// The texture of 1-based page `page` of the family's sheet at `size`.
@(private)
fallback_page :: proc(family: ^Font_Family, size: i32, page: i32) -> platform.Texture {
    sheet, ok := family.fallback[size]
    if !ok || page < 1 || int(page) > len(sheet.pages) {
        return {}
    }
    return sheet.pages[page - 1]
}

@(private = "file")
fallback_sheet :: proc(family: ^Font_Family, size: i32) -> ^Fallback_Sheet {
    if sheet, ok := family.fallback[size]; ok {
        return sheet
    }
    if family.fallback == nil {
        family.fallback = make(map[i32]^Fallback_Sheet)
    }
    sheet := new(Fallback_Sheet)
    sheet.glyphs = make(map[rune]Fallback_Glyph)
    sheet.pages = make([dynamic]platform.Texture)
    sheet.baseline = size
    sheet.blank = size / 2
    info: stbtt.fontinfo
    if len(family.file_data) > 0 && stbtt.InitFont(&info, raw_data(family.file_data), stbtt.GetFontOffsetForIndex(raw_data(family.file_data), 0)) {
        scale := stbtt.ScaleForPixelHeight(&info, f32(size))
        ascent, descent, gap: c.int
        stbtt.GetFontVMetrics(&info, &ascent, &descent, &gap)
        sheet.baseline = i32(math.round(f32(ascent) * scale))
        space_advance: c.int
        stbtt.GetCodepointHMetrics(&info, ' ', &space_advance, nil)
        sheet.blank = max(i32(f32(space_advance) * scale), 1)
    }
    family.fallback[size] = sheet
    return sheet
}

// Rasterizes `r` from the first face that has it: the colour emoji face for an
// emoji, the family's own file, then the system faces. An icon font uses its own file only: a system glyph is no
// icon. A character no face has gets a blank glyph.
@(private = "file")
fallback_rasterize :: proc(family: ^Font_Family, sheet: ^Fallback_Sheet, size: i32, r: rune) -> Fallback_Glyph {
    if !family.icon_font && rune_is_emoji(r) && emoji_face.path != "" && face_load(&emoji_face) {
        if gid := stbtt.FindGlyphIndex(&emoji_face.info, r); gid != 0 {
            if glyph, ok := fallback_bake_color(&emoji_face, sheet, size, gid); ok {
                return glyph
            }
        }
    }
    own: stbtt.fontinfo
    if len(family.file_data) > 0 && stbtt.InitFont(&own, raw_data(family.file_data), stbtt.GetFontOffsetForIndex(raw_data(family.file_data), 0)) {
        if gid := stbtt.FindGlyphIndex(&own, r); gid != 0 {
            return fallback_bake(&own, sheet, size, gid)
        }
    }
    if family.icon_font {
        return Fallback_Glyph{advance = sheet.blank}
    }
    for &face in system_faces {
        if !face_load(&face) {
            continue
        }
        if gid := stbtt.FindGlyphIndex(&face.info, r); gid != 0 {
            return fallback_bake(&face.info, sheet, size, gid)
        }
    }
    return Fallback_Glyph{advance = sheet.blank}
}

@(private = "file")
face_load :: proc(face: ^Fallback_Face) -> bool {
    if face.tried {
        return face.loaded
    }
    face.tried = true
    data, err := os.read_entire_file_from_path(face.path, font_allocator)
    if err != nil {
        log.warnf("Fallback font %q cannot be read: %v", face.path, err)
        return false
    }
    face.data = data
    if !stbtt.InitFont(&face.info, raw_data(data), stbtt.GetFontOffsetForIndex(raw_data(data), 0)) {
        log.warnf("Fallback font %q cannot be parsed", face.path)
        return false
    }
    face.loaded = true
    blob    := hb.blob_create(raw_data(data), c.uint(len(data)), .MEMORY_MODE_READONLY, nil, nil)
    hb_face := hb.face_create(blob, 0)
    if ot.color_has_layers(hb_face) && ot.color_has_palettes(hb_face) {
        face.blob, face.face = blob, hb_face
    } else {
        hb.face_destroy(hb_face)
        hb.blob_destroy(blob)
    }
    return true
}

// Rasterizes the COLR layers of glyph `gid`, each filled with its palette
// colour, onto a colour page. False when the glyph has no layers.
@(private = "file")
fallback_bake_color :: proc(face: ^Fallback_Face, sheet: ^Fallback_Sheet, size: i32, gid: c.int) -> (glyph: Fallback_Glyph, ok: bool) {
    if face.face == nil {
        return {}, false
    }
    layers: [MAX_COLOR_LAYERS]ot.color_layer_t
    count := c.uint(len(layers))
    total := ot.color_glyph_get_layers(face.face, hb.codepoint_t(gid), 0, &count, raw_data(layers[:]))
    if total == 0 || total > len(layers) {
        return {}, false
    }

    scale := stbtt.ScaleForPixelHeight(&face.info, f32(size))
    x0, y0, x1, y1 := max(c.int), max(c.int), min(c.int), min(c.int)
    for layer in layers[:count] {
        lx0, ly0, lx1, ly1: c.int
        stbtt.GetGlyphBitmapBox(&face.info, c.int(layer.glyph), scale, scale, &lx0, &ly0, &lx1, &ly1)
        if lx1 > lx0 && ly1 > ly0 {
            x0, y0 = min(x0, lx0), min(y0, ly0)
            x1, y1 = max(x1, lx1), max(y1, ly1)
        }
    }
    if x1 <= x0 || y1 <= y0 || x1 - x0 > PAGE_SIZE || y1 - y0 > PAGE_SIZE {
        return {}, false
    }

    width, height := x1 - x0, y1 - y0
    pixels, err := make([][4]u8, int(width * height), context.temp_allocator)
    if err != nil {
        return {}, false
    }
    for layer in layers[:count] {
        w, h, xoff, yoff: c.int
        bitmap := stbtt.GetGlyphBitmap(&face.info, scale, scale, c.int(layer.glyph), &w, &h, &xoff, &yoff)
        if bitmap == nil {
            continue
        }
        defer stbtt.FreeBitmap(bitmap, nil)
        color := palette_color(face.face, layer.color_index)
        for y in 0 ..< h {
            for x in 0 ..< w {
                px, py := x + xoff - x0, y + yoff - y0
                if px >= 0 && py >= 0 && px < width && py < height {
                    at := &pixels[py * width + px]
                    at^ = color_over(at^, color, bitmap[y * w + x])
                }
            }
        }
    }

    advance: c.int
    stbtt.GetGlyphHMetrics(&face.info, gid, &advance, nil)
    glyph = {advance = max(i32(f32(advance) * scale), 1), colored = true}
    glyph.page, glyph.rect = sheet_place(sheet, &sheet.color, .RGBA, width, height, raw_data(pixels)) or_return
    glyph.offset_x = x0
    glyph.offset_y = sheet.baseline + y0
    return glyph, true
}

// Entry `index` of the first palette. 0xFFFF is the text colour, which a baked
// glyph does not know, so it is a gray that shows on light and dark.
@(private)
palette_color :: proc(face: ^hb.face_t, index: c.uint) -> [4]u8 {
    color: ot.color_t
    count: c.uint = 1
    if index != 0xFFFF {
        ot.color_palette_get_colors(face, 0, index, &count, cast([^]ot.color_t)&color)
    }
    if index == 0xFFFF || count == 0 {
        return {128, 128, 128, 255}
    }
    // HarfBuzz packs a colour as BGRA, blue in the high byte.
    v := u32(color)
    return {u8(v >> 8), u8(v >> 16), u8(v >> 24), u8(v)}
}

// `src` at `coverage` over `dst`, both with straight alpha.
@(private)
color_over :: proc(dst, src: [4]u8, coverage: u8) -> [4]u8 {
    sa := f32(src.a) / 255 * f32(coverage) / 255
    if sa <= 0 {
        return dst
    }
    da := f32(dst.a) / 255 * (1 - sa)
    a  := sa + da
    out: [4]u8
    for i in 0 ..< 3 {
        out[i] = u8((f32(src[i]) * sa + f32(dst[i]) * da) / a + 0.5)
    }
    out.a = u8(a * 255 + 0.5)
    return out
}

// Rasterizes glyph `gid` of `info` onto the sheet's current page, with the
// family's baseline.
@(private = "file")
fallback_bake :: proc(info: ^stbtt.fontinfo, sheet: ^Fallback_Sheet, size: i32, gid: c.int) -> Fallback_Glyph {
    scale := stbtt.ScaleForPixelHeight(info, f32(size))
    advance: c.int
    stbtt.GetGlyphHMetrics(info, gid, &advance, nil)
    glyph := Fallback_Glyph{advance = max(i32(f32(advance) * scale), 1)}

    width, height, xoff, yoff: c.int
    bitmap := stbtt.GetGlyphBitmap(info, scale, scale, gid, &width, &height, &xoff, &yoff)
    if bitmap == nil {
        return glyph
    }
    defer stbtt.FreeBitmap(bitmap, nil)
    if width <= 0 || height <= 0 || width > PAGE_SIZE || height > PAGE_SIZE {
        return glyph
    }

    // Gray is full, alpha is coverage, the format of the main atlas.
    pixels, err := make([][2]u8, int(width * height), context.temp_allocator)
    if err != nil {
        return glyph
    }
    for &pixel, i in pixels {
        pixel = {255, bitmap[i]}
    }
    page, rect, placed := sheet_place(sheet, &sheet.gray, .Gray_Alpha, width, height, raw_data(pixels))
    if !placed {
        return glyph
    }
    glyph.page = page
    glyph.rect = rect
    glyph.offset_x = xoff
    glyph.offset_y = sheet.baseline + yoff
    return glyph
}

// Puts `width` × `height` pixels on the newest page of `shelf`, or on a new one
// when it is full. `pixels` are in `format`, the format of every page of the shelf.
@(private = "file")
sheet_place :: proc(sheet: ^Fallback_Sheet, shelf: ^Fallback_Shelf, format: platform.Pixel_Format, width, height: i32, pixels: rawptr) -> (
    page: i32,
    rect: platform.Rect,
    ok: bool,
) {
    if shelf.pen_x + width + 1 > PAGE_SIZE {
        shelf.pen_x = 0
        shelf.pen_y += shelf.row_h + 1
        shelf.row_h = 0
    }
    if shelf.page == 0 || shelf.pen_y + height > PAGE_SIZE {
        page_add(sheet, format) or_return
        shelf^ = {page = i32(len(sheet.pages))}
    }
    rect = {f32(shelf.pen_x), f32(shelf.pen_y), f32(width), f32(height)}
    if texture := sheet.pages[shelf.page - 1]; texture.id != 0 {
        platform.texture_update(texture, rect, pixels)
    }
    shelf.pen_x += width + 1
    shelf.row_h = max(shelf.row_h, height)
    return shelf.page, rect, true
}

// Opens a new empty page. Without a GL context the page has no texture, and
// the glyphs keep their places and advances.
@(private = "file")
page_add :: proc(sheet: ^Fallback_Sheet, format: platform.Pixel_Format) -> bool {
    texture: platform.Texture
    if platform.window_ready() {
        data, err := make([]u8, PAGE_SIZE * PAGE_SIZE * (format == .RGBA ? 4 : 2), runtime.heap_allocator())
        if err != nil {
            log.errorf("No memory for a %dx%d fallback glyph page", PAGE_SIZE, PAGE_SIZE)
            return false
        }
        ok: bool
        texture, ok = platform.texture_from_pixels(raw_data(data), PAGE_SIZE, PAGE_SIZE, format)
        delete(data, runtime.heap_allocator())
        if !ok {
            log.errorf("Could not upload a fallback glyph page")
            return false
        }
        platform.texture_set_filter(texture, .Bilinear)
    }
    append(&sheet.pages, texture)
    return true
}
