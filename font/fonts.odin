package font

import "base:runtime"
import "core:encoding/json"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

import hb "../vendor/odin-harfbuzz/harfbuzz"

// Arena owning all font-system memory. The bootstrap thread fills it, ownership
// hands to the main thread at finish_async_load, and shutdown frees it.
font_arena: virtual.Arena
font_allocator: runtime.Allocator

// A font family is one TTF file plus the codepoint set baked into its atlases.
// The file data stays resident so non-preloaded sizes load on demand.
Font_Family :: struct {
    name:          string,
    path:          string,
    file_data:     []u8,   // owned
    codepoints:    []rune, // owned
    preload_sizes: []i32,  // owned
    // Icon fonts have no ligatures, so the shaping probes skip them.
    icon_font:     bool,
    // The family names of this family's own bold, italic and bold italic faces,
    // by `transmute(u8)` of the style; "" where the manifest names none.
    variants:      [4]string, // owned
    // A style face of another family: drawn through it, never listed or chosen.
    variant:       bool,
    // Glyph ids the ligature probes reach, collected once per family: shaping
    // returns the same ids at every pixel size. `ligature_scan` says the probe
    // ran, since an empty result is a valid answer.
    ligature_gids: []u32, // owned
    ligature_scan: bool,
    // Icon families only. Display name for pickers, and the group name
    // ("primary") that makes this family an alternative to sibling families
    // in the same group, swappable at runtime via icon_set_active_pack.
    label:         string,
    pack_group:    string,
    // Icon families only: every name this family defines, independent of
    // `preload` — the source icon_set_active_pack repoints icon_map from.
    own_icons:     map[string]rune,              // owned
    cache:         map[i32]Glyph_Set,            // owned
    // Per preloaded size: glyph index -> atlas entry, for the HarfBuzz
    // shaped draw path (includes ligature glyphs, which have no codepoint).
    shaped:        map[i32]map[u32]Shaped_Glyph, // owned
    // Persistent HarfBuzz objects for main-thread shaping at draw time;
    // created in finish_async_load, destroyed in shutdown.
    hb_blob:       ^hb.blob_t,                   // owned
    hb_face:       ^hb.face_t,                   // owned
    hb_font:       ^hb.font_t,                   // owned
    // Ascent minus descent in font units: the em stb_truetype scales a pixel size by.
    hb_em_height:  f32,
    // Per size: the characters the atlas lacks, taken from fallback faces.
    fallback:      map[i32]^Fallback_Sheet, // owned
}

// Family name of the manifest's primary (UI) icon set.
ICON_FAMILY :: "icons"

families: map[string]^Font_Family
default_family_name: string

// Icons from every set share one namespace; each name carries the family it
// resolves in (e.g. "folder" vs. "devicon-c-plain").
@(private = "file")
Icon_Glyph :: struct {
    family:    string,
    codepoint: rune,
}

@(private = "file")
icon_map: map[string]Icon_Glyph

// Pack group name -> the family name currently backing its shared icon names
// (e.g. "primary" -> "icons" or "material"). Values point at Font_Family.name,
// which is font-arena owned, so entries stay valid without cloning.
@(private = "file")
active_pack: map[string]string

// Load ASCII, Latin-1 Supplement, and Latin Extended-A so characters
// like äöüéè render instead of falling back to '?'.
build_codepoint_list :: proc(allocator := context.temp_allocator) -> [dynamic]rune {
    codepoints := make([dynamic]rune, allocator)
    for c: rune = 0x0020; c <= 0x007E; c += 1 {
        append(&codepoints, c)
    }
    for c: rune = 0x00A0; c <= 0x017F; c += 1 {
        append(&codepoints, c)
    }
    extras := [?]rune{'€', '–', '—', '‘', '’', '“', '”', '…'}
    for c in extras {
        append(&codepoints, c)
    }
    return codepoints
}

// With read_data false the family registers without its TTF; the file is read
// on first use (family_ensure_loaded), so unused families cost no startup IO.
@(private = "file")
register_family :: proc(name, ttf_path: string, codepoints: []rune, preload_sizes: []i32, read_data := true) -> ^Font_Family {
    data: []u8
    if read_data {
        loaded, read_err := os.read_entire_file_from_path(ttf_path, context.allocator)
        if read_err != nil {
            log.warnf("Font family %q: cannot read %q: %v", name, ttf_path, read_err)
            return nil
        }
        data = loaded
    } else if !os.exists(ttf_path) {
        log.warnf("Font family %q: %q does not exist", name, ttf_path)
        return nil
    }

    family := new(Font_Family)
    family.name = strings.clone(name)
    family.path = strings.clone(ttf_path)
    family.file_data = data
    family.codepoints = slice.clone(codepoints)
    family.preload_sizes = slice.clone(preload_sizes)
    family.cache = make(map[i32]Glyph_Set)
    family.shaped = make(map[i32]map[u32]Shaped_Glyph)
    families[family.name] = family
    return family
}

// The manifest keys of a family's style faces.
@(private = "file")
VARIANT_KEYS := [?]struct {
    key:   string,
    style: Style,
}{{"bold", {.Bold}}, {"italic", {.Italic}}, {"bold_italic", {.Bold, .Italic}}}

// Registers the style faces a manifest entry names as families of their own,
// read on first use.
@(private = "file")
register_variants :: proc(family: ^Font_Family, entry: json.Object, dir: string, codepoints: []rune) {
    for v in VARIANT_KEYS {
        rel, ok := entry[v.key].(json.String)
        if !ok || rel == "" {
            continue
        }
        path := string(rel)
        if !filepath.is_abs(path) {
            path = strings.concatenate({dir, strings.trim_prefix(path, "./")}, context.temp_allocator)
        }
        if !os.exists(path) {
            log.warnf("Font family %q: %s face %q is missing", family.name, v.key, path)
            continue
        }
        name := strings.concatenate({family.name, ":", v.key}, context.temp_allocator)
        face := register_family(name, path, codepoints, nil, false)
        if face == nil {
            continue
        }
        face.variant = true
        slot := transmute(u8)v.style
        delete(family.variants[slot])
        family.variants[slot] = strings.clone(face.name)
    }
}

// The family and the synthetic style that draw `family` in `style`: the
// family's own face for the style when it has one, with no synthetic style left
// over, else the family itself in the synthetic style. A missing bold italic
// face uses the italic face drawn bold.
resolve_style :: proc(family: string, style: Style) -> (string, Style) {
    if style == {} {
        return family, style
    }
    name       := family != "" ? family : default_family_name
    fam, found := families[name]
    if !found {
        return family, style
    }
    if face := fam.variants[transmute(u8)style]; face != "" {
        return face, {}
    }
    if style == {.Bold, .Italic} {
        if face := fam.variants[transmute(u8)Style{.Italic}]; face != "" {
            return face, {.Bold}
        }
        if face := fam.variants[transmute(u8)Style{.Bold}]; face != "" {
            return face, {.Italic}
        }
    }
    return family, style
}

@(private = "file")
manifest_dir :: proc(path: string) -> string {
    index := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
    if index < 0 {
        return ""
    }
    return path[:index + 1]
}

@(private = "file")
manifest_parse :: proc(path: string) -> (json.Object, bool) {
    data, read_err := os.read_entire_file_from_path(path, context.temp_allocator)
    if read_err != nil {
        log.warnf("Cannot read manifest %q: %v", path, read_err)
        return nil, false
    }

    root, parse_err := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
    if parse_err != .None {
        log.warnf("Cannot parse manifest %q: %v", path, parse_err)
        return nil, false
    }

    obj, ok := root.(json.Object)
    if !ok {
        log.warnf("Manifest %q: root is not an object", path)
        return nil, false
    }
    return obj, true
}

// The pixel sizes of a manifest list, each once.
@(private = "file")
manifest_sizes :: proc(entry: json.Object, key: string) -> [dynamic]i32 {
    // A second bake of one size would replace the first and leak its texture.
    add :: proc(sizes: ^[dynamic]i32, size: i32) {
        if size > 0 && !slice.contains(sizes[:], size) {
            append(sizes, size)
        }
    }
    sizes     := make([dynamic]i32, context.temp_allocator)
    array, ok := entry[key].(json.Array)
    if !ok {
        return sizes
    }
    for value in array {
        #partial switch v in value {
        case json.Integer:
            add(&sizes, cast(i32)v)
        case json.Float:
            add(&sizes, cast(i32)v)
        }
    }
    return sizes
}

// Reads a family's TTF on first use: families outside the startup preload set
// register without their file data. Main thread only.
@(private)
family_ensure_loaded :: proc(family: ^Font_Family) -> bool {
    if len(family.file_data) > 0 {
        return true
    }
    data, read_err := os.read_entire_file_from_path(family.path, font_allocator)
    if read_err != nil {
        log.warnf("Font family %q: cannot read %q: %v", family.name, family.path, read_err)
        return false
    }
    family.file_data = data
    return true
}

// Registers every text font family in the manifest (paths relative to it).
// Safe before InitWindow; nothing here touches GL. A family outside `wanted`
// (nil or empty: all) registers with its TTF unread, deferred to first use;
// the manifest default is always read. An `optional` manifest that does not
// exist is not reported. A later manifest wins a family name and the default,
// but a default that does not register falls back (default_fallback).
load_font_manifest :: proc(manifest_path: string, wanted: []string = nil, optional := false) -> bool {
    if optional && !os.exists(manifest_path) {
        return false
    }
    root, root_ok := manifest_parse(manifest_path)
    if !root_ok {
        return false
    }
    dir := manifest_dir(manifest_path)

    previous_default := default_family_name
    if value, has_default := root["default"]; has_default {
        if name, ok := value.(json.String); ok {
            default_family_name = strings.clone(string(name))
        }
    }

    fonts, fonts_ok := root["fonts"].(json.Object)
    if !fonts_ok {
        log.warnf("Font manifest %q: missing \"fonts\" object", manifest_path)
        return false
    }

    text_codepoints := build_codepoint_list(context.temp_allocator)
    registered      := 0
    for name, value in fonts {
        entry, entry_ok := value.(json.Object)
        if !entry_ok {
            log.warnf("Font manifest %q: entry %q is not an object", manifest_path, name)
            continue
        }
        rel, rel_ok := entry["path"].(json.String)
        if !rel_ok {
            log.warnf("Font manifest %q: entry %q has no \"path\"", manifest_path, name)
            continue
        }

        sizes     := manifest_sizes(entry, "preload_sizes")
        full_path := string(rel)
        if !filepath.is_abs(full_path) {
            full_path = strings.concatenate({dir, strings.trim_prefix(full_path, "./")}, context.temp_allocator)
        }
        read_data := len(wanted) == 0 || name == default_family_name || slice.contains(wanted, name)
        family    := register_family(name, full_path, text_codepoints[:], sizes[:], read_data)
        if family == nil {
            continue
        }
        registered += 1
        register_variants(family, entry, dir, text_codepoints[:])
    }

    if default_family_name not_in families {
        fallback := default_fallback(previous_default)
        if default_family_name != "" {
            log.warnf("Font manifest %q: the default %q is not available, using %q", manifest_path, default_family_name, fallback)
        }
        default_family_name = fallback
    }
    return registered > 0
}

// The default when a manifest names none that registered: `previous`, else the
// first text family by name whose file can be read, else "".
@(private = "file")
default_fallback :: proc(previous: string) -> string {
    if previous in families {
        return previous
    }
    for name in family_names() {
        if family_ensure_loaded(families[name]) {
            return families[name].name
        }
    }
    return ""
}

// Registers one icon family per "fonts" entry plus the icon name ->
// (family, codepoint) map. Only "preload" icons are baked into startup atlases.
// A family outside `wanted` (nil or empty: all) defers its TTF to first use;
// the icon name map covers every family that registers.
load_icon_manifest :: proc(manifest_path: string, wanted: []string = nil) -> bool {
    root, root_ok := manifest_parse(manifest_path)
    if !root_ok {
        return false
    }
    dir := manifest_dir(manifest_path)

    fonts, fonts_ok := root["fonts"].(json.Object)
    if !fonts_ok {
        log.warnf("Icon manifest %q: missing \"fonts\" object", manifest_path)
        return false
    }

    sizes := manifest_sizes(root, "preload_sizes")
    icon_map = make(map[string]Icon_Glyph)
    active_pack = make(map[string]string)

    registered := 0
    for family_name, value in fonts {
        entry, entry_ok := value.(json.Object)
        if !entry_ok {
            log.warnf("Icon manifest %q: entry %q is not an object", manifest_path, family_name)
            continue
        }
        rel, rel_ok := entry["font"].(json.String)
        if !rel_ok {
            log.warnf("Icon manifest %q: entry %q has no \"font\"", manifest_path, family_name)
            continue
        }
        icons, icons_ok := entry["icons"].(json.Object)
        if !icons_ok {
            log.warnf("Icon manifest %q: entry %q has no \"icons\" object", manifest_path, family_name)
            continue
        }

        family_key := strings.clone(family_name)
        own_icons  := make(map[string]rune)
        for name, glyph_value in icons {
            glyph, glyph_ok := glyph_value.(json.String)
            if !glyph_ok || len(glyph) == 0 {
                continue
            }
            // A real U+FFFD decodes with size 3, so only a failed decode is skipped.
            codepoint, rune_size := utf8.decode_rune_in_string(string(glyph))
            if codepoint == utf8.RUNE_ERROR && rune_size <= 1 {
                log.warnf("Icon manifest %q: icon %q has an invalid glyph", manifest_path, name)
                continue
            }
            own_icons[strings.clone(name)] = codepoint
        }

        codepoints := make([dynamic]rune, context.temp_allocator)
        if preload, preload_ok := entry["preload"].(json.Array); preload_ok {
            for preload_value in preload {
                name, name_ok := preload_value.(json.String)
                if !name_ok {
                    continue
                }
                if codepoint, found := own_icons[string(name)]; found {
                    append(&codepoints, codepoint)
                } else {
                    log.warnf("Icon manifest %q: preload icon %q not in icon map", manifest_path, name)
                }
            }
        }

        full_path := strings.concatenate({dir, strings.trim_prefix(string(rel), "./")}, context.temp_allocator)
        read_data := len(wanted) == 0 || slice.contains(wanted, family_name)
        if family := register_family(family_key, full_path, codepoints[:], sizes[:], read_data); family != nil {
            family.icon_font = true
            family.own_icons = own_icons
            // Mapped only now: a name must not point at a family that did not register.
            // One key backs both maps; neither frees entries individually.
            for name, codepoint in own_icons {
                icon_map[name] = Icon_Glyph{family = family.name, codepoint = codepoint}
            }
            if label, ok := entry["label"].(json.String); ok {
                family.label = strings.clone(string(label))
            } else {
                family.label = strings.clone(family_key)
            }
            if group, ok := entry["pack_group"].(json.String); ok {
                family.pack_group = strings.clone(string(group))
            }
            registered += 1
        }
    }
    return registered > 0
}

icon_codepoint :: proc(name: string) -> (rune, bool) {
    glyph, ok := icon_map[name]
    return glyph.codepoint, ok
}

// Family and codepoint `name` resolves in. A caller that draws the glyph itself
// must ask for the family too: icon_set_active_pack moves a name between
// families, and the codepoint means nothing in the wrong one.
icon_glyph :: proc(name: string) -> (family: string, codepoint: rune, ok: bool) {
    glyph, found := icon_map[name]
    return glyph.family, glyph.codepoint, found
}

// Icon families sharing `pack_group` (e.g. "primary"), as parallel (display
// label, family name) slices sorted by family name. The family name is what
// icon_set_active_pack expects; the label is what a picker should display.
icon_pack_choices :: proc(pack_group: string, allocator := context.temp_allocator) -> (labels, names: []string) {
    names_dyn := make([dynamic]string, allocator)
    for name, family in families {
        if family.pack_group == pack_group {
            append(&names_dyn, name)
        }
    }
    slice.sort(names_dyn[:])

    labels_dyn := make([dynamic]string, allocator)
    for name in names_dyn {
        append(&labels_dyn, families[name].label)
    }
    return labels_dyn[:], names_dyn[:]
}

// The family currently backing `pack_group`'s shared icon names, or "" if
// icon_set_active_pack was never called for that group.
icon_active_pack :: proc(pack_group: string) -> string {
    return active_pack[pack_group]
}

// Repoints every icon name `family_name` defines to that family, so widgets
// drawing those (unprefixed) names switch glyphs immediately with no
// re-rasterization — both families' atlases are already preloaded. Fails
// (returns false) for an unknown family or one outside `pack_group`.
icon_set_active_pack :: proc(pack_group, family_name: string) -> bool {
    family, found := families[family_name]
    if !found || family.pack_group != pack_group {
        return false
    }
    for name, codepoint in family.own_icons {
        icon_map[name] = Icon_Glyph{family = family.name, codepoint = codepoint}
    }
    active_pack[pack_group] = family.name
    return true
}

// Names of every registered text (non-icon) font family, sorted, so the UI can
// offer them in a font picker. Allocated in `allocator`.
family_names :: proc(allocator := context.temp_allocator) -> []string {
    names := make([dynamic]string, allocator)
    for name, family in families {
        if !family.icon_font && !family.variant {
            append(&names, name)
        }
    }
    slice.sort(names[:])
    return names[:]
}

// The current default text family (used wherever draw/measure get no
// explicit family).
default_family :: proc() -> string {
    return default_family_name
}

// Switches the default text family to `name`. Fails (returns false, leaving the
// default untouched) for an unknown or icon-only family. The default points at
// the family's own owned name, so no allocation is made.
set_default_family :: proc(name: string) -> bool {
    family, found := families[name]
    if !found || family.icon_font || family.variant {
        return false
    }
    default_family_name = family.name
    return true
}

shutdown :: proc() {
    prebake_drain()
    fallback_shutdown()
    // A glyph set holds a GPU texture, so unload each one; all Odin-side
    // memory goes with the arena.
    for _, family in families {
        for _, set in family.cache {
            glyph_set_destroy(set)
        }
        shape_family_destroy(family)
    }
    shape_shutdown()

    builtin_reset()
    families = nil
    icon_map = nil
    active_pack = nil
    default_family_name = ""

    virtual.arena_destroy(&font_arena)
    font_allocator = {}
}
