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

os.execute('rm -rf "' .. bundled_dir .. '" "' .. user_dir .. '"')

T.finish("test_konnotation")
