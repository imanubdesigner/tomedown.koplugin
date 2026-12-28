--[[--
Tests for tomedown_konnotation.lua: preset loading, user overrides,
per-book/default/legacy/pre-install resolution, palette id mapping,
language selection, callable-table JSON decoders, and applyToAnnotations.
--]]
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")

local Konnotation = require("tomedown_konnotation")

local function fakeSettings(map)
    return {
        readSetting = function(_, key)
            return map and map[key] or nil
        end,
    }
end

local function makeTempDir(tag)
    local path = string.format("/tmp/td_kn_%s_%d", tag, os.time())
    os.execute('rm -rf "' .. path .. '" && mkdir -p "' .. path .. '"')
    return path
end

local function writeFile(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

-- Minimal JSON-to-Lua decoder for test fixtures (uses a table map by filename content key).
local fixtures = {}
local function fixtureDecode(str)
    if fixtures[str] == "ERROR" then
        error("bad json")
    end
    return fixtures[str]
end

local bundled_dir = makeTempDir("bundled")
local user_dir = makeTempDir("user")

local ks_json = "KS_SPECIAL_JSON"
fixtures[ks_json] = {
    format = 1,
    id = "ks-special",
    name = { en = "KS special" },
    types = {
        {
            slot = 1,
            name = { en = "quote", pt = "citação" },
            labels = {
                { color = "lilac", label = { en = "loved it", pt = "amei" } },
                { color = "pink", label = { en = "sweet", pt = "fofo" } },
                { color = "brown", label = { en = "warm", pt = "quente" } },
            },
        },
        {
            slot = 2,
            name = { en = "felt", pt = "senti" },
            labels = {
                { color = "red", label = { en = "ugh!" } },
            },
        },
    },
}

local vanilla_json = "VANILLA_JSON"
fixtures[vanilla_json] = {
    format = 1,
    id = "vanilla-plus",
    name = { en = "Vanilla+" },
    types = {
        {
            slot = 1,
            name = { en = "Highlight" },
            labels = {
                { color = "yellow", label = { en = "yellow" } },
            },
        },
    },
}

local user_override_json = "KS_USER_OVERRIDE"
fixtures[user_override_json] = {
    format = 1,
    id = "ks-special",
    name = { en = "My KS" },
    types = {
        {
            slot = 1,
            name = { en = "line" },
            labels = {
                { color = "brown", label = { en = "cozy" } },
            },
        },
    },
}

local bad_json = "BAD_JSON"
fixtures[bad_json] = "ERROR"

local legacy_reserved_json = "LEGACY_RESERVED"
fixtures[legacy_reserved_json] = {
    format = 1,
    id = "legacy",
    types = { { slot = 1, name = { en = "ShouldBeIgnored" } } },
}

writeFile(bundled_dir .. "/ks-special.json", "\239\187\191" .. ks_json)
writeFile(bundled_dir .. "/vanilla-plus.json", vanilla_json)
writeFile(bundled_dir .. "/broken.json", bad_json)
writeFile(bundled_dir .. "/legacy.json", legacy_reserved_json)

-- 1. Load bundled presets, handle UTF-8 BOM, skip broken JSON and reserved "legacy" id.
local store = Konnotation.load({
    dirs = { bundled_dir },
    decode = fixtureDecode,
})
T.check(store.presets["ks-special"] ~= nil, "loads ks-special preset (with UTF-8 BOM stripped)")
T.check(store.presets["vanilla-plus"] ~= nil, "loads vanilla-plus preset")
T.check(store.presets["legacy"] == nil, "ignores reserved legacy id")

-- 2. Palette mapping: purple<-lilac, olive<-pink, kn_brown<-brown; separator is U+203A.
local rs_en = fakeSettings({ konnotation_lang = "en", konnotation_default_preset = "ks-special" })
local ds_ks = fakeSettings({ konnotation_preset = "ks-special" })

T.check(Konnotation.resolveLabel(ds_ks, "lighten", "purple", "2026-06-01 10:00:00", rs_en, store)
        == "quote \226\128\186 loved it",
    "maps lighten + purple (lilac) -> quote › loved it")
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "olive", "2026-06-01 10:00:00", rs_en, store)
        == "quote \226\128\186 sweet",
    "maps lighten + olive (pink) -> quote › sweet")
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "kn_brown", "2026-06-01 10:00:00", rs_en, store)
        == "quote \226\128\186 warm",
    "maps lighten + kn_brown (brown) -> quote › warm")
T.check(Konnotation.resolveLabel(ds_ks, "underscore", "yellow", "2026-06-01 10:00:00", rs_en, store)
        == "felt",
    "returns category alone when color has no label in slot")
T.check(Konnotation.resolveLabel(ds_ks, "invert", "red", "2026-06-01 10:00:00", rs_en, store) == nil,
    "returns nil when drawer slot is missing from preset")
T.check(Konnotation.resolveLabel(ds_ks, "pencil", "red", "2026-06-01 10:00:00", rs_en, store) == nil,
    "returns nil for non-highlight drawers")

-- 3. Language selection follows konnotation_lang, falls back to English.
local rs_pt = fakeSettings({ konnotation_lang = "pt", konnotation_default_preset = "ks-special" })
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "kn_brown", "2026-06-01 10:00:00", rs_pt, store)
        == "citação \226\128\186 quente",
    "uses konnotation_lang=pt when available")
T.check(Konnotation.resolveLabel(ds_ks, "underscore", "red", "2026-06-01 10:00:00", rs_pt, store)
        == "senti \226\128\186 ugh!",
    "falls back to English label when requested language is missing")

-- 4. Legacy book and pre-install highlights return nil.
local ds_legacy = fakeSettings({ konnotation_preset = "legacy" })
T.check(Konnotation.resolveLabel(ds_legacy, "lighten", "purple", "2026-06-01 10:00:00", rs_en, store) == nil,
    "legacy book returns nil so ZenOS/TomeDown aliases apply")

local rs_inst = fakeSettings({
    konnotation_lang = "en",
    konnotation_default_preset = "ks-special",
    konnotation_installed_at = "2026-05-01 00:00:00",
})
local ds_none = fakeSettings({})
T.check(Konnotation.resolveLabel(ds_none, "lighten", "purple", "2026-04-30 23:59:59", rs_inst, store) == nil,
    "unassigned book pre-install highlight returns nil (Legacy)")
T.check(Konnotation.resolveLabel(ds_none, "lighten", "purple", nil, rs_inst, store) == nil,
    "unassigned book undated highlight returns nil (Legacy)")
T.check(Konnotation.resolveLabel(ds_none, "lighten", "purple", "2026-05-01 00:00:00", rs_inst, store)
        == "quote \226\128\186 loved it",
    "unassigned book post-install highlight uses global default preset")

-- 5. Fallback default is vanilla-plus when konnotation_default_preset is unset or missing.
local rs_no_default = fakeSettings({ konnotation_lang = "en", konnotation_default_preset = "deleted-preset" })
T.check(Konnotation.resolveLabel(ds_none, "lighten", "yellow", "2026-06-01 10:00:00", rs_no_default, store)
        == "Highlight \226\128\186 yellow",
    "falls back to vanilla-plus when default preset is unset or missing")

-- 6. User presets directory overrides bundled preset by id.
writeFile(user_dir .. "/ks-special.json", user_override_json)
local merged_store = Konnotation.load({
    dirs = { bundled_dir, user_dir },
    decode = fixtureDecode,
})
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "kn_brown", "2026-06-01 10:00:00", rs_en, merged_store)
        == "line \226\128\186 cozy",
    "user preset overrides bundled preset with matching id")

-- 7. Callable-table json.decode (KOReader LuaJSON 1.3.5) works cleanly.
local prev_json = package.loaded["json"]
local prev_rapidjson = package.loaded["rapidjson"]
package.loaded["rapidjson"] = false
package.loaded["json"] = {
    decode = setmetatable({}, {
        __call = function(_, str)
            return fixtureDecode(str)
        end,
    }),
}
local luajson_store = Konnotation.load({ dirs = { bundled_dir } })
package.loaded["json"] = prev_json
package.loaded["rapidjson"] = prev_rapidjson
T.check(luajson_store.presets["ks-special"] ~= nil,
    "accepts callable-table json.decode like KOReader LuaJSON 1.3.5")

-- 8. Missing directory leaves annotations untouched; applyToAnnotations uses id_seed (creation time).
local empty_anns = {
    { drawer = "lighten", color = "purple", id_seed = "2026-04-01 00:00:00", sort_time = "2026-06-01 00:00:00" },
    { drawer = "lighten", color = "purple", id_seed = "2026-06-01 00:00:00", sort_time = "2026-06-01 00:00:00" },
    { handwritten = true, drawer = "lighten", color = "purple", id_seed = "2026-06-01 00:00:00" },
}
Konnotation.applyToAnnotations(empty_anns, ds_none, rs_inst, { dirs = { "/tmp/td_kn_missing_dir" } })
T.check(empty_anns[1].color_label == nil and empty_anns[2].color_label == nil,
    "missing presets dir leaves annotations untouched")

Konnotation.applyToAnnotations(empty_anns, ds_none, rs_inst, {
    dirs = { bundled_dir },
    decode = fixtureDecode,
})
T.check(empty_anns[1].color_label == nil,
    "applyToAnnotations checks id_seed (creation time), not sort_time (updated time)")
T.check(empty_anns[2].color_label == "quote \226\128\186 loved it",
    "applyToAnnotations sets color_label on eligible highlight")
T.check(empty_anns[3].color_label == nil,
    "applyToAnnotations skips handwritten items")

-- 9. Sticker normalization, validation, extraction, and withoutToken rules.
T.check(Konnotation.normSticker("Ação_Feliz!") == "acao-feliz!",
    "normSticker folds accents, lowercases, and collapses separators")
T.check(Konnotation.normSticker("cafe\204\129") == "cafe",
    "normSticker strips combining diacritics")
T.check(Konnotation.validStickerName("reactions")
        and not Konnotation.validStickerName("../etc")
        and not Konnotation.validStickerName("a/b")
        and not Konnotation.validStickerName("a\\b")
        and not Konnotation.validStickerName("a[b]")
        and not Konnotation.validStickerName("..")
        and not Konnotation.validStickerName(""),
    "validStickerName rejects path traversal and delimiters")

local ex1 = Konnotation.extractStickers("Great line\n[sticker: reactions/crying]\nFollow up")
T.check(#ex1.tokens == 1 and ex1.tokens[1].pack == "reactions"
        and ex1.tokens[1].name == "crying" and ex1.tokens[1].rel_key == "reactions/crying",
    "extractStickers parses pack/name token")
T.check(ex1.clean_text == "Great line\nFollow up",
    "withoutToken removes standalone sticker line without blank gap")

local ex2 = Konnotation.extractStickers("  [FIGURINHA:  Minha Pasta / Café_Feliz ]  ")
T.check(#ex2.tokens == 1 and ex2.tokens[1].pack == "Minha Pasta"
        and ex2.tokens[1].name == "Café_Feliz"
        and ex2.tokens[1].rel_key == "minha-pasta/cafe-feliz"
        and ex2.clean_text == nil,
    "extractStickers handles case-insensitive figurinha and nil clean_text")

local ex3 = Konnotation.extractStickers("Keep [note: foo] here [sticker: happy]  ")
T.check(#ex3.tokens == 1 and ex3.tokens[1].pack == nil and ex3.tokens[1].name == "happy"
        and ex3.clean_text == "Keep [note: foo] here",
    "extractStickers ignores non-sticker brackets and trims trailing spaces")

-- 10. Sticker store discovery (user override, loose 'minhas', junk/ext filters, unique packless lookup).
local stk_bundled = makeTempDir("stk_bundled")
local stk_user = makeTempDir("stk_user")
local exp_dir = makeTempDir("stk_export")
os.execute('mkdir -p "' .. stk_bundled .. '/reactions" "' .. stk_bundled .. '/pack_a" "'
    .. stk_bundled .. '/pack_b" "' .. stk_user .. '/reactions"')
writeFile(stk_bundled .. "/reactions/happy.png", "BUNDLED_HAPPY")
writeFile(stk_bundled .. "/pack_a/crying.webp", "BUNDLED_CRYING")
writeFile(stk_bundled .. "/pack_a/dup.png", "PACK_A_DUP")
writeFile(stk_bundled .. "/pack_a/.hidden.png", "JUNK")
writeFile(stk_bundled .. "/pack_a/notes.txt", "NOT_IMAGE")
writeFile(stk_bundled .. "/pack_b/dup.png", "PACK_B_DUP")
writeFile(stk_user .. "/reactions/happy.png", "USER_HAPPY")
writeFile(stk_user .. "/loose-cat.svg", "<svg/>")

local stk_plugin = makeTempDir("stk_plugin")
local stk_empty_plugin = makeTempDir("stk_empty_plugin")
writeFile(stk_plugin .. "/_meta.lua", 'return { fullname = "KOnnotation" }\n')

T.check(Konnotation.isAvailable({
    plugin_dirs = { stk_plugin },
    reader_settings = fakeSettings({}),
}) == true, "isAvailable returns true when konnotation.koplugin is installed and active")
T.check(Konnotation.isAvailable({
    plugin_dirs = { stk_plugin },
    reader_settings = fakeSettings({ plugins_disabled = { konnotation = true } }),
}) == false, "isAvailable returns false when konnotation is disabled in plugins_disabled")
T.check(Konnotation.isAvailable({
    plugin_dirs = { stk_plugin },
    reader_settings = fakeSettings({ plugins_disabled = { ["konnotation.koplugin"] = true } }),
}) == false, "isAvailable returns false when konnotation.koplugin is disabled in plugins_disabled")
T.check(Konnotation.isAvailable({
    plugin_dirs = { stk_plugin },
    reader_settings = fakeSettings({ plugins_disabled = { konnotation = false } }),
}) == true, "isAvailable returns true when plugins_disabled.konnotation is false")
T.check(Konnotation.isAvailable({
    plugin_dirs = { stk_empty_plugin, "/tmp/td_kn_no_such_plugin" },
    bundled_dirs = { stk_bundled },
    user_dir = stk_user,
    preset_dirs = { bundled_dir, user_dir },
    decode = fixtureDecode,
    reader_settings = fakeSettings({}),
}) == false, "isAvailable returns false when plugin entry files are absent even if presets/stickers remain")

local stk_store = Konnotation.loadStickers({
    bundled_dirs = { stk_bundled },
    user_dir = stk_user,
})
local book = {
    base = "Author/Book",
    annotations = {
        { note = "[sticker: reactions/happy]" },
        { note = "Love it\n[figurinha: crying]" },
        { note = "[sticker: dup]" }, -- ambiguous across packs
        { note = "[sticker: minhas/loose-cat]" },
        { note = "[sticker: ../evil/secret]" },
    },
}
local written = Konnotation.ensureStickers(book, exp_dir, "stickers", {
    mode = "image",
    book_base = book.base,
    store = stk_store,
    md5 = function(s) return "md5:" .. tostring(#s) .. ":" .. s:sub(1, 4) end,
})
T.check(#written == 3, "ensureStickers copies only 3 unique resolved sticker files")
local fh = assert(io.open(exp_dir .. "/stickers/reactions/happy.png", "rb"))
T.check(fh:read("*a") == "USER_HAPPY", "user pack overrides bundled pack on key collision")
fh:close()
T.check(book.annotations[1].stickers and book.annotations[1].stickers[1].rel_path == "../stickers/reactions/happy.png",
    "ensureStickers prefixes ../ for books inside subfolders")
T.check(book.annotations[2].stickers and book.annotations[2].stickers[1].export_rel == "stickers/pack_a/crying.webp",
    "ensureStickers resolves unique packless sticker reference")
T.check(book.annotations[3].stickers == nil,
    "ensureStickers skips ambiguous packless reference")
T.check(book.annotations[4].stickers and book.annotations[4].stickers[1].export_rel == "stickers/minhas/loose-cat.svg",
    "ensureStickers exposes loose user images under minhas pack")
T.check(book.annotations[5].stickers == nil,
    "ensureStickers rejects path traversal token")

-- Idempotent second run writes nothing new.
local written2 = Konnotation.ensureStickers(book, exp_dir, "stickers", {
    mode = "image",
    book_base = book.base,
    store = stk_store,
})
T.check(#written2 == 0, "ensureStickers skips re-copying identical files")

-- Cloud skip via uploaded_assets avoids copying when digest matches.
local exp_cloud = makeTempDir("stk_cloud")
local written_cloud = Konnotation.ensureStickers({
    base = "Book",
    annotations = { { note = "[sticker: reactions/happy]" } },
}, exp_cloud, "stickers", {
    mode = "image",
    store = stk_store,
    md5 = function(s) return "md5:" .. tostring(#s) .. ":" .. s:sub(1, 4) end,
    uploaded_assets = { ["stickers/reactions/happy.png"] = "md5:10:USER" },
})
T.check(#written_cloud == 0, "ensureStickers skips file already uploaded to cloud")

-- strip/raw modes clear resolved stickers and copy nothing.
Konnotation.ensureStickers(book, exp_dir, "stickers", { mode = "strip", store = stk_store })
T.check(book.annotations[1].stickers == nil, "strip mode clears a.stickers")

-- 11. Recursive migrateFolder, listExportedStickers, isStickerPath, deleteUploaded.
T.check(Konnotation.migrateFolder(exp_dir, "stickers", "assets/fig"),
    "migrateFolder moves nested pack/file sticker directories")
local listed = Konnotation.listExportedStickers(exp_dir, "assets/fig")
T.check(#listed == 3, "listExportedStickers finds all 3 migrated sticker files")
T.check(Konnotation.isStickerPath(listed[1], exp_dir, "assets/fig")
        and not Konnotation.isStickerPath(exp_dir .. "/assets/fig/../x.png", exp_dir, "assets/fig"),
    "isStickerPath validates paths and rejects traversal")
T.check(Konnotation.deleteUploaded({ listed[1] }, exp_dir, "assets/fig") == 1,
    "deleteUploaded removes matching sticker file")

-- 12. encodeRelPath encodes spaces, reserved CommonMark/HTML chars, and UTF-8 without double-encoding.
T.check(Konnotation.encodeRelPath("stickers/my pack/cat (1)#2?3%4&5\"6.png")
        == "stickers/my%20pack/cat%20%281%29%232%3F3%254%265%226.png",
    "encodeRelPath percent-encodes space, (), #, ?, %, &, and quote")
T.check(Konnotation.encodeRelPath("stickers/p/café.png") == "stickers/p/caf%C3%A9.png",
    "encodeRelPath percent-encodes non-ASCII UTF-8 bytes")
T.check(Konnotation.encodeRelPath("stickers/my%20pack/cat%20%281%29.png")
        == "stickers/my%20pack/cat%20%281%29.png",
    "encodeRelPath does not double-encode existing %XX sequences")
local enc_once = Konnotation.encodeRelPath("../stickers/a b/c(d)#e?f%g/café.png")
T.check(Konnotation.encodeRelPath(enc_once) == enc_once,
    "encodeRelPath is idempotent")
T.check(Konnotation.encodeRelPath("stickers/A-Z_a-z.0~9/ok.png") == "stickers/A-Z_a-z.0~9/ok.png",
    "encodeRelPath preserves unreserved characters and slashes")

local stk_special = makeTempDir("stk_special")
local exp_special = makeTempDir("stk_exp_special")
os.execute('mkdir -p "' .. stk_special .. '/pack (1)"')
writeFile(stk_special .. "/pack (1)/café#1?2%3.png", "SPECIAL")
local sp_store = Konnotation.loadStickers({
    bundled_dirs = { stk_special },
    user_dir = "/tmp/td_kn_no_such_user",
})
local sp_book = {
    base = "Book",
    annotations = { { note = "[sticker: pack (1)/café#1?2%3]" } },
}
Konnotation.ensureStickers(sp_book, exp_special, "stickers", {
    mode = "image",
    store = sp_store,
})
T.check(sp_book.annotations[1].stickers
        and sp_book.annotations[1].stickers[1].rel_path
            == "stickers/pack%20%281%29/caf%C3%A9%231%3F2%253.png",
    "ensureStickers encodes special filename characters in rel_path")

-- 13. isAvailable() caches default session lookups until setExportSession(false).
Konnotation.setExportSession(false)
local prev_lfs = package.loaded["libs/libkoreader-lfs"]
local prev_plugins_disabled = rawget(_G, "G_reader_settings")
local attr_calls = 0
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function(p, mode)
        attr_calls = attr_calls + 1
        if mode == "mode" and p:match("konnotation%.koplugin$") then
            return "directory"
        end
        if mode == "mode" and p:match("konnotation%.koplugin/_meta%.lua$") then
            return "file"
        end
        return nil
    end,
}
_G.G_reader_settings = fakeSettings({})
local av1 = Konnotation.isAvailable()
local calls_after_first = attr_calls
local av2 = Konnotation.isAvailable()
local av3 = Konnotation.isAvailable({})
T.check(av1 == true and av2 == true and av3 == true and calls_after_first > 0
        and attr_calls == calls_after_first,
    "isAvailable caches session result across repeated menu checks")
Konnotation.setExportSession(false)
_G.G_reader_settings = fakeSettings({ plugins_disabled = { konnotation = true } })
local av4 = Konnotation.isAvailable()
T.check(av4 == false,
    "setExportSession(false) clears isAvailable session cache and picks up plugins_disabled")
package.loaded["libs/libkoreader-lfs"] = prev_lfs
_G.G_reader_settings = prev_plugins_disabled
Konnotation.setExportSession(false)

-- 14. Regression: color alias fallbacks (brown/lilac/grey/turquoise), ISO-8601 installed_at,
-- and end-to-end render with sticker + preset label.
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "brown", "2026-06-01 10:00:00", rs_en, store)
        == "quote \226\128\186 warm",
    "resolveLabel maps raw preset key brown -> kn_brown")
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "lilac", "2026-06-01 10:00:00", rs_en, store)
        == "quote \226\128\186 loved it",
    "resolveLabel maps raw preset key lilac -> purple")
T.check(Konnotation.resolveLabel(ds_ks, "lighten", "pink", "2026-06-01 10:00:00", rs_en, store)
        == "quote",
    "resolveLabel does not conflate native KOReader pink with KOnnotation pink (olive)")
local rs_iso = fakeSettings({
    konnotation_lang = "en",
    konnotation_default_preset = "ks-special",
    konnotation_installed_at = "2026-05-01T00:00:00Z",
})
T.check(Konnotation.resolveLabel(ds_none, "lighten", "kn_brown", "2026-05-01 12:00:00", rs_iso, store)
        == "quote \226\128\186 warm",
    "resolveLabel handles ISO-8601 konnotation_installed_at against KOReader space-separated datetime")

local render = require("tomedown_render")
local e2e_book = {
    title = "E2E",
    author = "Tester",
    annotations = {
        {
            text = "Passaggio importante",
            drawer = "lighten",
            color = "kn_brown",
            id_seed = "2026-06-01 10:00:00",
            note = "Ottima riga\n[sticker: reactions/happy]",
            sort_page = 12,
            page = "12",
        },
    },
}
Konnotation.applyToAnnotations(e2e_book.annotations, ds_ks, rs_en, {
    dirs = { bundled_dir },
    decode = fixtureDecode,
})
local e2e_exp = makeTempDir("stk_e2e")
Konnotation.ensureStickers(e2e_book, e2e_exp, "stickers", {
    mode = "image",
    store = stk_store,
})
local e2e_md_color_on = render.buildBookMd(e2e_book, {
    markdown_style = "obsidian",
    konnotation_stickers = "image",
    highlight_color = true,
    color_aliases = { kn_brown = "Custom Alias" },
})
T.check(T.contains(e2e_md_color_on, '<img src="stickers/reactions/happy.png" width="48" alt="happy">')
        and T.contains(e2e_md_color_on, "quote \226\128\186 warm")
        and not T.contains(e2e_md_color_on, "Custom Alias")
        and T.contains(e2e_md_color_on, "Ottima riga"),
    "e2e sticker + kn_brown with highlight_color=true renders both sticker and KOnnotation label")
local e2e_md_color_off = render.buildBookMd(e2e_book, {
    markdown_style = "obsidian",
    konnotation_stickers = "image",
    highlight_color = false,
})
T.check(T.contains(e2e_md_color_off, '<img src="stickers/reactions/happy.png" width="48" alt="happy">')
        and not T.contains(e2e_md_color_off, "quote \226\128\186 warm")
        and not T.contains(e2e_md_color_off, "Brown"),
    "e2e sticker with highlight_color=false omits color label while keeping sticker")

os.execute('rm -rf "' .. bundled_dir .. '" "' .. user_dir .. '" "'
    .. stk_bundled .. '" "' .. stk_user .. '" "' .. exp_dir .. '" "' .. exp_cloud .. '" "'
    .. stk_special .. '" "' .. exp_special .. '" "' .. stk_plugin .. '" "' .. stk_empty_plugin .. '" "'
    .. e2e_exp .. '"')

-- 15. KOnnotation memoria.lua parsing, sandbox safety, transform suffixes,
-- derived .png export via opts.transform_fn, and stickerHashKey transform sensitivity.
local mem_dir = makeTempDir("memoria")
local mem_exp = makeTempDir("memoria_exp")
local mem_src = makeTempDir("memoria_src")
os.execute('mkdir -p "' .. mem_src .. '/reactions"')
writeFile(mem_src .. "/reactions/happy.png", "ORIG_HAPPY")
writeFile(mem_src .. "/reactions/crying.webp", "ORIG_CRYING")

local mem_path = mem_dir .. "/memoria.lua"
writeFile(mem_path, [[return {
    ["books"] = {
        ["book-md5-1"] = {
            ["items"] = {
                {
                    ["dt"] = "2026-12-25 07:57:12",
                    ["pos"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[2]/span[1]/text()[1].0",
                    ["sticker"] = {
                        ["dx"] = 1.5,
                        ["dy"] = -2.0,
                        ["pos0"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[2]/text()[1].2",
                        ["pos1"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[2]/text()[1].9",
                        ["size"] = 2,
                        ["flip"] = true,
                        ["rot"] = 90,
                    },
                },
                {
                    ["dt"] = "2026-12-25 08:00:00",
                    ["sticker"] = { ["flip"] = true, ["rot"] = 180 },
                },
                {
                    ["dt"] = "2026-12-25 08:05:00",
                    ["pos"] = "/p/same",
                    ["sticker"] = { ["flip"] = false, ["rot"] = 360 },
                },
            },
        },
        ["other-book"] = {
            ["items"] = {
                {
                    ["dt"] = "2026-12-25 09:00:00",
                    ["pos"] = "/p/same",
                    ["sticker"] = { ["rot"] = -90 },
                },
            },
        },
    },
}
]])
local memoria = Konnotation.loadMemoria({ path = mem_path })
T.check(memoria ~= nil and type(memoria.books) == "table",
    "loadMemoria parses real KOnnotation memoria.lua table")

-- Sandbox rejects bytecode and malicious global execution.
local evil_path = mem_dir .. "/evil.lua"
local pwn_marker = mem_dir .. "/pwned"
writeFile(evil_path, 'os.execute("touch ' .. pwn_marker .. '")\nreturn { books = {} }\n')
T.check(Konnotation.loadMemoria({ path = evil_path }) == nil,
    "loadMemoria sandbox blocks global calls")
local f_pwn = io.open(pwn_marker, "rb")
T.check(f_pwn == nil, "loadMemoria sandbox never executes os.execute")
if f_pwn then f_pwn:close() end
local bc_path = mem_dir .. "/bc.lua"
writeFile(bc_path, "\27LuaQfake")
T.check(Konnotation.loadMemoria({ path = bc_path }) == nil,
    "loadMemoria rejects Lua bytecode")

-- Transform lookup: book_hints match, vertical flip (fh+r180), untransformed dt beats fallback pos,
-- and cross-book fallback with negative rotation wrapping (-90 -> 270).
local tr1 = Konnotation.findStickerTransform(memoria, {
    id_seed = "2026-12-25 07:57:12",
    id_pos = "/body[1]/DocFragment[6]/body[1]/div[1]/p[2]/text()[1].2",
}, { md5 = "book-md5-1" })
T.check(tr1 and tr1.flip == true and tr1.rot == 90,
    "findStickerTransform matches by book md5 + dt + sticker.pos0")
local tr2 = Konnotation.findStickerTransform(memoria, {
    id_seed = "2026-12-25T08:00:00Z",
}, { md5 = "book-md5-1" })
T.check(tr2 and tr2.flip == true and tr2.rot == 180,
    "findStickerTransform normalizes ISO dt and preserves vertical flip (fh + r180)")
local tr3 = Konnotation.findStickerTransform(memoria, {
    id_seed = "2026-12-25 08:05:00",
    id_pos = "/p/same",
}, { md5 = "book-md5-1" })
T.check(tr3 == nil,
    "findStickerTransform returns nil for exact untransformed match (flip=false, rot=360)")
local tr4 = Konnotation.findStickerTransform(memoria, {
    id_seed = "2026-12-25 09:00:00",
}, {})
T.check(tr4 and tr4.flip == false and tr4.rot == 270,
    "findStickerTransform wraps negative rotation (-90 -> 270) via fallback scan")

-- Derived filenames: original extension kept if untransformed, always .png when transformed.
T.check(Konnotation.transformedFileName("happy.png", nil) == "happy.png"
        and Konnotation.transformedFileName("crying.webp", nil) == "crying.webp"
        and Konnotation.transformedFileName("happy.png", { flip = true, rot = 0 }) == "happy-fh.png"
        and Konnotation.transformedFileName("happy.png", { flip = false, rot = 90 }) == "happy-r90.png"
        and Konnotation.transformedFileName("happy.png", { flip = true, rot = 90 }) == "happy-fh-r90.png"
        and Konnotation.transformedFileName("crying.webp", { flip = true, rot = 180 }) == "crying-fh-r180.png"
        and Konnotation.transformedFileName("cat.svg", { flip = false, rot = 22.5 }) == "cat-r22.5.png",
    "transformedFileName builds unique .png suffixes for flip and rotation")

-- ensureStickers writes both original and derived variants without overwriting each other.
local mem_store = Konnotation.loadStickers({
    bundled_dirs = { mem_src },
    user_dir = "/tmp/td_kn_no_such_user",
})
local mem_book = {
    base = "Book",
    annotations = {
        { note = "[sticker: reactions/happy]" },
        { note = "[sticker: reactions/happy]", id_seed = "2026-12-25 07:57:12" },
        { note = "[sticker: reactions/crying]", id_seed = "2026-12-25 08:00:00" },
    },
}
local tr_calls = {}
local mem_written = Konnotation.ensureStickers(mem_book, mem_exp, "stickers", {
    mode = "image",
    store = mem_store,
    memoria = memoria,
    book_hints = { md5 = "book-md5-1" },
    transform_fn = function(src, dst, ext, tr)
        tr_calls[#tr_calls + 1] = { src = src, dst = dst, ext = ext, tr = tr }
        writeFile(dst, "PNG:" .. ext .. ":" .. tostring(tr.flip) .. ":" .. tostring(tr.rot))
        return true
    end,
})
T.check(#mem_written == 3 and #tr_calls == 2,
    "ensureStickers writes original plus 2 transformed PNG variants")
T.check(mem_book.annotations[1].stickers[1].rel_path == "stickers/reactions/happy.png"
        and mem_book.annotations[2].stickers[1].rel_path == "stickers/reactions/happy-fh-r90.png"
        and mem_book.annotations[3].stickers[1].rel_path == "stickers/reactions/crying-fh-r180.png",
    "ensureStickers emits distinct rel_path for untransformed and transformed variants")
T.check(tr_calls[1].ext == "png" and tr_calls[1].tr.flip == true and tr_calls[1].tr.rot == 90
        and tr_calls[2].ext == "webp" and tr_calls[2].tr.flip == true and tr_calls[2].tr.rot == 180,
    "transform_fn receives exact source ext, flip, and rot")

-- Second run skips re-transforming fresh derived PNG files.
local tr_calls_before = #tr_calls
local mem_written2 = Konnotation.ensureStickers(mem_book, mem_exp, "stickers", {
    mode = "image",
    store = mem_store,
    memoria = memoria,
    book_hints = { md5 = "book-md5-1" },
    transform_fn = function(_, dst)
        tr_calls[#tr_calls + 1] = dst
        return true
    end,
})
T.check(#mem_written2 == 0 and #tr_calls == tr_calls_before,
    "ensureStickers skips re-transforming when derived PNG is up to date")

-- Fallback to original untransformed asset when transform_fn fails.
local fb_book = {
    base = "Book",
    annotations = {
        { note = "[sticker: reactions/crying]", sticker_transform = { flip = false, rot = 90 } },
    },
}
Konnotation.ensureStickers(fb_book, mem_exp, "stickers", {
    mode = "image",
    store = mem_store,
    transform_fn = function() return false end,
})
T.check(fb_book.annotations[1].stickers
        and fb_book.annotations[1].stickers[1].rel_path == "stickers/reactions/crying.webp",
    "ensureStickers falls back to original sticker when transform_fn fails")

-- stickerHashKey changes when flip/rotation changes.
local h0 = Konnotation.stickerHashKey("[sticker: reactions/happy]", mem_store, nil)
local h1 = Konnotation.stickerHashKey("[sticker: reactions/happy]", mem_store, { flip = true, rot = 0 })
local h2 = Konnotation.stickerHashKey("[sticker: reactions/happy]", mem_store, { flip = false, rot = 90 })
local h3 = Konnotation.stickerHashKey("[sticker: reactions/happy]", mem_store, { flip = true, rot = 90 })
T.check(h0 ~= h1 and h1 ~= h2 and h2 ~= h3 and h0 ~= h3,
    "stickerHashKey produces distinct hashes for untransformed, flip, rot, and flip+rot")

-- End-to-end: memoria.lua (flip=true) -> ensureStickers -> render.buildBookMd emits -fh.png link,
-- and pre-existing 0-byte derived PNG is regenerated instead of treated as fresh.
local flip_mem_path = mem_dir .. "/memoria_flip.lua"
writeFile(flip_mem_path, [[return {
    ["books"] = {
        ["flip-book"] = {
            ["items"] = {
                {
                    ["dt"] = "2026-12-28 21:00:00",
                    ["sticker"] = { ["flip"] = true },
                },
            },
        },
    },
}
]])
local flip_memoria = Konnotation.loadMemoria({ path = flip_mem_path })
os.execute('mkdir -p "' .. mem_exp .. '/stickers/reactions"')
writeFile(mem_exp .. "/stickers/reactions/happy-fh.png", "") -- 0-byte stale file
local flip_book = {
    title = "Flip",
    author = "Tester",
    annotations = {
        {
            text = "Flipped quote",
            note = "Nice\n[sticker: reactions/happy]",
            id_seed = "2026-12-28 21:00:00",
            sort_page = 1,
        },
    },
}
local regen_called = false
Konnotation.ensureStickers(flip_book, mem_exp, "stickers", {
    mode = "image",
    store = mem_store,
    memoria = flip_memoria,
    book_hints = { md5 = "flip-book" },
    transform_fn = function(_, dst, _, tr)
        regen_called = tr and tr.flip == true and tr.rot == 0
        writeFile(dst, "VALID_PNG_BYTES")
        return true
    end,
})
T.check(regen_called == true,
    "ensureStickers regenerates stale 0-byte derived PNG")
local flip_md_obs = render.buildBookMd(flip_book, {
    markdown_style = "obsidian",
    konnotation_stickers = "image",
    highlight_details = "none",
})
local flip_md_cm = render.buildBookMd(flip_book, {
    markdown_style = "commonmark",
    konnotation_stickers = "image",
    highlight_details = "none",
})
T.check(T.contains(flip_md_obs, '<img src="stickers/reactions/happy-fh.png" width="48" alt="happy">')
        and not T.contains(flip_md_obs, 'src="stickers/reactions/happy.png"')
        and T.contains(flip_md_obs, "Nice"),
    "e2e memoria flip=true -> ensureStickers -> Obsidian Markdown links happy-fh.png")
T.check(T.contains(flip_md_cm, "![happy](stickers/reactions/happy-fh.png)"),
    "e2e memoria flip=true -> ensureStickers -> CommonMark Markdown links happy-fh.png")

-- 16. Pixel orientation checks on a 2x3 RGBA grid for mirrorBB and rotateBB (no Y inversion).
do
    local function makeBB(w, h, rows)
        local data = {}
        local stride = w * 4
        if rows then
            for y = 0, h - 1 do
                for x = 0, w - 1 do
                    local px = rows[y + 1][x + 1]
                    for c = 0, 3 do
                        data[y * stride + x * 4 + c] = px[c + 1]
                    end
                end
            end
        else
            for i = 0, w * h * 4 - 1 do
                data[i] = 0
            end
        end
        return {
            w = w,
            h = h,
            stride = stride,
            data = data,
            bb_type = 5,
            getWidth = function(self) return self.w end,
            getHeight = function(self) return self.h end,
            getType = function(self) return self.bb_type end,
            free = function() end,
        }
    end
    local function readGrid(bb)
        local out = {}
        for y = 0, bb:getHeight() - 1 do
            local r = {}
            for x = 0, bb:getWidth() - 1 do
                r[#r + 1] = bb.data[y * bb.stride + x * 4]
            end
            out[#out + 1] = r
        end
        return out
    end
    local function sameGrid(a, b)
        if #a ~= #b then return false end
        for y = 1, #a do
            if #a[y] ~= #b[y] then return false end
            for x = 1, #a[y] do
                if a[y][x] ~= b[y][x] then return false end
            end
        end
        return true
    end
    local function ptrView(base, offset)
        return setmetatable({}, {
            __index = function(_, idx) return base[offset + idx] end,
            __newindex = function(_, idx, val) base[offset + idx] = val end,
            __add = function(_, delta) return ptrView(base, offset + delta) end,
        })
    end
    local fake_ffi = {
        cast = function(_, ptr) return ptrView(ptr, 0) end,
    }
    local fake_bb_mod = {
        new = function(w, h) return makeBB(w, h) end,
    }
    local function src2x3()
        -- Top row: 10 (TL), 20 (TR); Middle: 30 (ML), 40 (MR); Bottom: 50 (BL), 60 (BR).
        return makeBB(2, 3, {
            { { 10, 1, 2, 255 }, { 20, 3, 4, 255 } },
            { { 30, 5, 6, 255 }, { 40, 7, 8, 255 } },
            { { 50, 9, 10, 200 }, { 60, 11, 12, 128 } },
        })
    end

    local b_fh = src2x3()
    Konnotation._mirrorBB(fake_ffi, b_fh)
    T.check(sameGrid(readGrid(b_fh), {
        { 20, 10 },
        { 40, 30 },
        { 60, 50 },
    }) and b_fh.data[2 * b_fh.stride + 0 * 4 + 3] == 128,
        "mirrorBB swaps X only, keeps top-to-bottom Y order and preserves alpha")

    local b_r90 = Konnotation._rotateBB(fake_ffi, fake_bb_mod, src2x3(), 90)
    T.check(b_r90:getWidth() == 3 and b_r90:getHeight() == 2
            and sameGrid(readGrid(b_r90), {
                { 50, 30, 10 },
                { 60, 40, 20 },
            }),
        "rotateBB 90 rotates clockwise without Y inversion (2x3 -> 3x2)")

    local b_r180 = Konnotation._rotateBB(fake_ffi, fake_bb_mod, src2x3(), 180)
    T.check(sameGrid(readGrid(b_r180), {
        { 60, 50 },
        { 40, 30 },
        { 20, 10 },
    }), "rotateBB 180 rotates upright-to-inverted correctly")

    local b_r270 = Konnotation._rotateBB(fake_ffi, fake_bb_mod, src2x3(), 270)
    T.check(b_r270:getWidth() == 3 and b_r270:getHeight() == 2
            and sameGrid(readGrid(b_r270), {
                { 20, 40, 60 },
                { 10, 30, 50 },
            }),
        "rotateBB 270 rotates counter-clockwise 90 deg")

    local b_fv = src2x3()
    Konnotation._mirrorBB(fake_ffi, b_fv)
    b_fv = Konnotation._rotateBB(fake_ffi, fake_bb_mod, b_fv, 180)
    T.check(sameGrid(readGrid(b_fv), {
        { 50, 60 },
        { 30, 40 },
        { 10, 20 },
    }), "mirrorBB + rotateBB 180 produces exact vertical flip")

    local b_fhr90 = src2x3()
    Konnotation._mirrorBB(fake_ffi, b_fhr90)
    b_fhr90 = Konnotation._rotateBB(fake_ffi, fake_bb_mod, b_fhr90, 90)
    T.check(sameGrid(readGrid(b_fhr90), {
        { 60, 40, 20 },
        { 50, 30, 10 },
    }), "mirrorBB + rotateBB 90 applies flip before clockwise rotation")
end

-- 17. Regression: match sticker.pos0/pos1 with different anchor item.pos, [1]-normalized XPointers,
-- 30s dt delta (puzzled-fh-r180.png), and automatic session_cache.memoria invalidation on mtime/size change.
do
    local reg_dir = makeTempDir("mem_reg")
    local reg_data = reg_dir .. "/data"
    local reg_kn = reg_data .. "/konnotation"
    local reg_mem = reg_kn .. "/memoria.lua"
    local reg_src = reg_dir .. "/src"
    local reg_exp = reg_dir .. "/exp"
    os.execute('mkdir -p "' .. reg_kn .. '" "' .. reg_src .. '/reactions"')
    writeFile(reg_src .. "/reactions/puzzled.png", "PUZZLED_PNG")

    -- Exact real-world entry where item.pos is p[19] (page anchor),
    -- sticker.pos0/pos1 are p[21] (highlight range), and dt is 30s after highlight creation.
    writeFile(reg_mem, [[return {
    ["books"] = {
        ["real-book"] = {
            ["items"] = {
                {
                    ["dt"] = "2026-12-28 21:27:38",
                    ["pos"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[19]/text()[1].0",
                    ["sticker"] = {
                        ["dx"] = 2.6737967914439,
                        ["dy"] = 0.35093582887701,
                        ["flip"] = true,
                        ["pos0"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].51",
                        ["pos1"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].59",
                        ["rot"] = 180,
                        ["size"] = 2,
                    },
                },
            },
        },
    },
}
]])
    local reg_m = Konnotation.loadMemoria({ path = reg_mem })
    -- Highlight omits [1] indices and has id_seed 30 seconds earlier than memoria dt.
    local tr_real = Konnotation.findStickerTransform(reg_m, {
        id_seed = "2026-12-28 21:27:08",
        pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
        pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
    }, { md5 = "real-book" })
    T.check(tr_real and tr_real.flip == true and tr_real.rot == 180,
        "findStickerTransform matches sticker.pos0/pos1 despite different item.pos, [1] diffs, and 30s dt delta")

    local reg_store = Konnotation.loadStickers({
        bundled_dirs = { reg_src },
        user_dir = "/tmp/td_kn_no_such_user",
    })
    local reg_book = {
        title = "Real",
        author = "Tester",
        annotations = {
            {
                text = "Highlight",
                note = "[sticker: reactions/puzzled]",
                id_seed = "2026-12-28 21:27:08",
                pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
                pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
                sort_page = 1,
            },
        },
    }
    Konnotation.ensureStickers(reg_book, reg_exp, "stickers", {
        mode = "image",
        store = reg_store,
        memoria = reg_m,
        book_hints = { md5 = "real-book" },
        transform_fn = function(_, dst)
            writeFile(dst, "FLIPPED_180_PNG")
            return true
        end,
    })
    T.check(reg_book.annotations[1].stickers
            and reg_book.annotations[1].stickers[1].rel_path == "stickers/reactions/puzzled-fh-r180.png",
        "ensureStickers generates puzzled-fh-r180.png for real-world memoria match")

    -- Session cache invalidates automatically when memoria.lua mtime/size changes.
    local DataStorage = require("datastorage")
    local orig_data_dir = DataStorage.data_dir
    local prev_lfs = package.loaded["libs/libkoreader-lfs"]
    local fake_mtime, fake_size = 1000, 120
    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(p, field)
            if p == reg_mem then
                local attr = { mode = "file", modification = fake_mtime, size = fake_size }
                return field and attr[field] or attr
            end
            return prev_lfs and prev_lfs.attributes(p, field) or nil
        end,
    }
    DataStorage.data_dir = reg_data
    Konnotation.setExportSession(true)
    local m1 = Konnotation.loadMemoria()
    local tr_m1 = Konnotation.findStickerTransform(m1, {
        id_seed = "2026-12-28 21:27:08",
        pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
        pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
    }, { md5 = "real-book" })
    T.check(tr_m1 and tr_m1.flip == true and tr_m1.rot == 180,
        "loadMemoria caches initial memoria.lua inside active session")

    -- Update file on disk and bump mtime/size without closing export session.
    writeFile(reg_mem, [[return {
    ["books"] = {
        ["real-book"] = {
            ["items"] = {
                {
                    ["dt"] = "2026-12-28 21:28:10",
                    ["pos"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[19]/text()[1].0",
                    ["sticker"] = {
                        ["flip"] = false,
                        ["pos0"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].51",
                        ["pos1"] = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].59",
                        ["rot"] = 90,
                    },
                },
            },
        },
    },
}
]])
    fake_mtime, fake_size = 1005, 160
    local m2 = Konnotation.loadMemoria()
    local tr_m2 = Konnotation.findStickerTransform(m2, {
        id_seed = "2026-12-28 21:27:08",
        pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
        pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
    }, { md5 = "real-book" })
    T.check(tr_m2 and tr_m2.flip == false and tr_m2.rot == 90,
        "loadMemoria reloads automatically when memoria.lua mtime/size changes")

    -- Live in-RAM KOnnotation._memory overrides stale on-disk memoria.lua without closing the book.
    local prev_readerui = package.loaded["apps/reader/readerui"]
    local live_books = {
        ["real-book"] = {
            items = {
                {
                    dt = "2026-12-28 21:29:00",
                    pos = "/body[1]/DocFragment[6]/body[1]/div[1]/p[19]/text()[1].0",
                    sticker = {
                        flip = true,
                        pos0 = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].51",
                        pos1 = "/body[1]/DocFragment[6]/body[1]/div[1]/p[21]/text()[1].59",
                        rot = 270,
                    },
                },
            },
        },
    }
    package.loaded["apps/reader/readerui"] = {
        instance = {
            konnotation = {
                _memory = {
                    settings = {
                        data = { books = live_books },
                    },
                },
            },
        },
    }
    local m_live = Konnotation.loadMemoria()
    local tr_live = Konnotation.findStickerTransform(m_live, {
        id_seed = "2026-12-28 21:27:08",
        pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
        pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
    }, { md5 = "real-book" })
    T.check(tr_live and tr_live.flip == true and tr_live.rot == 270,
        "loadMemoria prefers live ReaderUI.instance.konnotation._memory over disk")

    -- Mutate live RAM state inside the same active export session (no cache staleness).
    live_books["real-book"].items[1].sticker.flip = false
    live_books["real-book"].items[1].sticker.rot = 180
    local live_book_exp = {
        title = "Live",
        author = "Tester",
        annotations = {
            {
                text = "Live highlight",
                note = "[sticker: reactions/puzzled]",
                id_seed = "2026-12-28 21:27:08",
                pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
                pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
                sort_page = 1,
            },
        },
    }
    Konnotation.ensureStickers(live_book_exp, reg_exp, "stickers", {
        mode = "image",
        store = reg_store,
        memoria = Konnotation.loadMemoria(),
        book_hints = { md5 = "real-book" },
        transform_fn = function(_, dst)
            writeFile(dst, "LIVE_R180_PNG")
            return true
        end,
    })
    T.check(live_book_exp.annotations[1].stickers
            and live_book_exp.annotations[1].stickers[1].rel_path == "stickers/reactions/puzzled-r180.png",
        "ensureStickers uses live in-RAM transform immediately without stale session cache")

    -- Also works via explicit ui with :readSetting("books") and widget array fallback.
    local ui_read = {
        {
            name = "konnotation",
            _memory = {
                settings = {
                    readSetting = function(_, key)
                        if key == "books" then return live_books end
                        return nil
                    end,
                },
            },
        },
    }
    local m_ui = Konnotation.loadMemoria({ ui = ui_read })
    local tr_ui = Konnotation.findStickerTransform(m_ui, {
        pos0 = "/body/DocFragment[6]/body/div/p[21]/text().51",
        pos1 = "/body/DocFragment[6]/body/div/p[21]/text().59",
    }, { md5 = "real-book" })
    T.check(tr_ui and tr_ui.flip == false and tr_ui.rot == 180,
        "loadMemoria supports explicit ui widget array and settings:readSetting('books')")

    package.loaded["apps/reader/readerui"] = prev_readerui
    Konnotation.setExportSession(false)
    DataStorage.data_dir = orig_data_dir
    package.loaded["libs/libkoreader-lfs"] = prev_lfs
    os.execute('rm -rf "' .. reg_dir .. '"')
end

os.execute('rm -rf "' .. mem_dir .. '" "' .. mem_exp .. '" "' .. mem_src .. '"')

T.finish("test_konnotation")
