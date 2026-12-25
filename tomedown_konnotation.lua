--[[
Read-only integration with konnotation.koplugin.

Reads bundled and user KOnnotation presets straight from disk as JSON
(without requiring konnotation/* modules), resolves the active preset
for a book following KOnnotation's own rules (per-book override,
global default, Legacy, and pre-install timestamp fallback), and maps
(drawer, color) to "category › label" (or "category" when the color
has no label in that type).
]]

local M = {}

M.KEY_BOOK = "konnotation_preset"
M.KEY_DEFAULT = "konnotation_default_preset"
M.KEY_INSTALLED = "konnotation_installed_at"
M.KEY_LANG = "konnotation_lang"
M.LEGACY_ID = "legacy"
M.FALLBACK_DEFAULT = "vanilla-plus"
M.SEPARATOR = " \226\128\186 " -- " › " (U+203A), matches av.lua/zenav.lua

local SLOT_OF_DRAWER = {
    lighten = 1,
    underscore = 2,
    strikeout = 3,
    invert = 4,
}

-- Preset JSON color keys -> KOReader highlight color ids (matches palette.lua).
local ID_OF_KEY = {
    red = "red",
    orange = "orange",
    lilac = "purple",
    yellow = "yellow",
    green = "green",
    pink = "olive",
    blue = "blue",
    turquoise = "cyan",
    brown = "kn_brown",
    gray = "gray",
}

local session_cache = nil

local function trim(s)
    if type(s) ~= "string" then
        return nil
    end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return s ~= "" and s or nil
end

local function isCallable(v)
    if type(v) == "function" then
        return true
    end
    local mt = type(v) == "table" and getmetatable(v)
    return mt ~= nil and type(mt.__call) == "function"
end

local function getJsonDecoder()
    for __, name in ipairs({ "rapidjson", "json", "dkjson" }) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" and isCallable(mod.decode) then
            return mod.decode
        end
    end
    return nil
end

local function decodeJson(str, decode)
    if type(str) ~= "string" or str == "" then
        return nil
    end
    if str:sub(1, 3) == "\239\187\191" then
        str = str:sub(4)
    end
    decode = decode or getJsonDecoder()
    if not decode then
        return nil
    end
    local ok, data = pcall(decode, str)
    if not ok or type(data) ~= "table" then
        return nil
    end
    return data
end

local function getLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and type(lfs) == "table" then
        return lfs
    end
    ok, lfs = pcall(require, "lfs")
    if ok and type(lfs) == "table" then
        return lfs
    end
    return nil
end

local function defaultPresetDirs()
    local dirs, seen = {}, {}
    local function add(dir)
        if type(dir) == "string" and dir ~= "" and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end

    -- Sibling plugin folder (covers symlinks and non-standard plugin roots).
    local info = debug and debug.getinfo and debug.getinfo(1, "S")
    local src = info and info.source or ""
    local self_path = src:match("^@(.*)$")
    if self_path then
        local self_dir = self_path:match("^(.*)/[^/]+$")
        local plugins_dir = self_dir and self_dir:match("^(.*)/[^/]+$")
        if plugins_dir and plugins_dir ~= "" then
            add(plugins_dir .. "/konnotation.koplugin/presets")
        end
    end

    -- Standard KOReader data/settings directories.
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds and type(DataStorage) == "table" then
        if type(DataStorage.getDataDir) == "function" then
            local data_dir = DataStorage:getDataDir()
            if type(data_dir) == "string" and data_dir ~= "" then
                add(data_dir .. "/plugins/konnotation.koplugin/presets")
            end
        end
        if type(DataStorage.getSettingsDir) == "function" then
            local settings_dir = DataStorage:getSettingsDir()
            if type(settings_dir) == "string" and settings_dir ~= "" then
                add(settings_dir .. "/plugins/konnotation.koplugin/presets")
            end
        end
        -- User presets must come last so matching ids override bundled presets.
        if type(DataStorage.getDataDir) == "function" then
            local data_dir = DataStorage:getDataDir()
            if type(data_dir) == "string" and data_dir ~= "" then
                add(data_dir .. "/konnotation/presets")
            end
        end
    end
    return dirs
end

local function normalizeLocalized(v)
    if type(v) == "string" then
        local s = trim(v)
        return s and { en = s } or nil
    end
    if type(v) ~= "table" then
        return nil
    end
    local out = nil
    for lang, val in pairs(v) do
        if type(lang) == "string" and type(val) == "string" then
            local s = trim(val)
            if s then
                out = out or {}
                out[lang:lower()] = s
            end
        end
    end
    return out
end

local function parsePreset(data)
    if type(data) ~= "table" or data.format ~= 1 then
        return nil
    end
    local id = trim(data.id)
    if not id or id == M.LEGACY_ID or type(data.types) ~= "table" then
        return nil
    end
    local types = {}
    for __, t in ipairs(data.types) do
        if type(t) == "table" and type(t.slot) == "number"
                and t.slot >= 1 and t.slot <= 4 and t.slot == math.floor(t.slot) then
            local name = normalizeLocalized(t.name)
            if name then
                local labels_by_id = {}
                if type(t.labels) == "table" then
                    for __, l in ipairs(t.labels) do
                        if type(l) == "table" and type(l.color) == "string" then
                            local color_id = ID_OF_KEY[l.color:lower()]
                            local label = color_id and normalizeLocalized(l.label)
                            if color_id and label then
                                labels_by_id[color_id] = label
                            end
                        end
                    end
                end
                types[t.slot] = {
                    name = name,
                    labels_by_id = labels_by_id,
                }
            end
        end
    end
    if next(types) == nil then
        return nil
    end
    return { id = id, types = types }
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local text = f:read("*a")
    f:close()
    return text
end

local function loadStore(opts)
    opts = opts or {}
    local dirs = opts.dirs or defaultPresetDirs()
    local lfs = opts.lfs or getLfs()
    local decode = opts.decode or getJsonDecoder()
    local presets, order = {}, {}
    if not lfs or not lfs.dir or not decode then
        return { presets = presets, order = order }
    end
    for __, dir in ipairs(dirs) do
        if lfs.attributes(dir, "mode") == "directory" then
            local names = {}
            local ok, iter, state = pcall(lfs.dir, dir)
            if ok and iter then
                for name in iter, state do
                    if type(name) == "string" and name:match("%.json$") then
                        names[#names + 1] = name
                    end
                end
            end
            table.sort(names)
            for __, name in ipairs(names) do
                local text = readFile(dir .. "/" .. name)
                local data = decodeJson(text, decode)
                local p = parsePreset(data)
                if p then
                    if not presets[p.id] then
                        order[#order + 1] = p.id
                    end
                    presets[p.id] = p
                end
            end
        end
    end
    return { presets = presets, order = order }
end

function M.setExportSession(active)
    if active then
        session_cache = { store = nil }
    else
        session_cache = nil
    end
end

function M.load(opts)
    if opts then
        return loadStore(opts)
    end
    if session_cache then
        if not session_cache.store then
            session_cache.store = loadStore()
        end
        return session_cache.store
    end
    return loadStore()
end

local function readSetting(obj, key)
    if obj and type(obj.readSetting) == "function" then
        local ok, val = pcall(obj.readSetting, obj, key)
        if ok then
            return val
        end
    end
    return nil
end

local function resolveLang(reader_settings)
    local rs = reader_settings or rawget(_G, "G_reader_settings")
    local l = readSetting(rs, M.KEY_LANG)
    if type(l) == "string" and l ~= "" and l ~= "auto" then
        local code = l:lower():match("^(%a%a)")
        if code then
            return code
        end
    end
    local ok, gt = pcall(require, "gettext")
    if ok and type(gt) == "table" and type(gt.current_lang) == "string" then
        local code = gt.current_lang:lower():match("^(%a%a)")
        if code and gt.current_lang ~= "C" then
            return code
        end
    end
    l = readSetting(rs, "language")
    if type(l) == "string" then
        local code = l:lower():match("^(%a%a)")
        if code then
            return code
        end
    end
    return "en"
end

local function pickText(localized, lang)
    if type(localized) ~= "table" then
        return nil
    end
    if lang and localized[lang] then
        return localized[lang]
    end
    if localized.en then
        return localized.en
    end
    -- Deterministic fallback across Lua runs when neither lang nor en exists.
    local first_key = nil
    for k in pairs(localized) do
        if first_key == nil or k < first_key then
            first_key = k
        end
    end
    return first_key and localized[first_key] or nil
end

local function resolveDefaultPreset(store, reader_settings)
    local default_id = readSetting(reader_settings, M.KEY_DEFAULT)
    if type(default_id) == "string" and store.presets[default_id] then
        return store.presets[default_id]
    end
    if store.presets[M.FALLBACK_DEFAULT] then
        return store.presets[M.FALLBACK_DEFAULT]
    end
    local first = store.order[1]
    return first and store.presets[first] or nil
end

--- Resolve "category › label" (or "category") for a single annotation.
-- Returns nil when KOnnotation is absent, the book is Legacy, the highlight
-- predates konnotation_installed_at (on an unassigned book), or the drawer
-- slot is missing from the active preset.
function M.resolveLabel(doc_settings, drawer, color, datetime, reader_settings, store)
    if type(drawer) ~= "string" then
        return nil
    end
    local slot = SLOT_OF_DRAWER[drawer:lower()]
    if not slot then
        return nil
    end
    store = store or M.load()
    if not store or next(store.presets) == nil then
        return nil
    end
    local rs = reader_settings or rawget(_G, "G_reader_settings")
    local book_id = readSetting(doc_settings, M.KEY_BOOK)
    if book_id == M.LEGACY_ID then
        return nil
    end
    local installed_at = readSetting(rs, M.KEY_INSTALLED)
    if book_id == nil and type(installed_at) == "string" and installed_at ~= "" then
        if type(datetime) ~= "string" or datetime < installed_at then
            return nil
        end
    end
    local preset = (type(book_id) == "string" and store.presets[book_id])
        or resolveDefaultPreset(store, rs)
    if not preset then
        return nil
    end
    local t = preset.types[slot]
    if not t then
        return nil
    end
    local lang = resolveLang(rs)
    local kind = pickText(t.name, lang)
    if not kind then
        return nil
    end
    local cid = type(color) == "string" and trim(color:lower()) or nil
    local label = cid and pickText(t.labels_by_id[cid], lang) or nil
    if label then
        return kind .. M.SEPARATOR .. label
    end
    return kind
end

--- Resolve color labels onto a cleaned annotation list in place.
-- Leaves annotations untouched when no KOnnotation presets are available.
function M.applyToAnnotations(annotations, doc_settings, reader_settings, opts)
    if type(annotations) ~= "table" or #annotations == 0 then
        return
    end
    local store = M.load(opts)
    if not store or next(store.presets) == nil then
        return
    end
    local rs = reader_settings or rawget(_G, "G_reader_settings")
    for __, a in ipairs(annotations) do
        if type(a) == "table" and not a.handwritten and a.drawer then
            local label = M.resolveLabel(doc_settings, a.drawer, a.color, a.id_seed, rs, store)
            if label then
                a.color_label = label
            end
        end
    end
end

return M
