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
M.KEY_STICKERS = "konnotation_stickers"
M.LEGACY_ID = "legacy"
M.FALLBACK_DEFAULT = "vanilla-plus"
M.SEPARATOR = " \226\128\186 " -- " › " (U+203A), matches av.lua/zenav.lua
M.LOOSE_PACK = "minhas"
M.STICKER_MAX_BYTES = 2 * 1024 * 1024
M.STICKER_MAX_IMAGES = 200

local STICKER_WORDS = {
    sticker = true,
    figurinha = true,
}

local STICKER_EXT = {
    png = true,
    webp = true,
    svg = true,
    jpg = true,
    jpeg = true,
}

local FOLD = {}
for base, list in pairs({
    a = "áàâãäåāÁÀÂÃÄÅĀ", c = "çćčÇĆČ", e = "éèêëēęÉÈÊËĒĘ", i = "íìîïīÍÌÎÏĪ",
    n = "ñńÑŃ", o = "óòôõöøōÓÒÔÕÖØŌ", u = "úùûüūÚÙÛÜŪ", y = "ýÿÝ",
    s = "śšŚŠ", z = "źżžŹŻŽ", l = "łŁ",
}) do
    for ch in list:gmatch("[\194-\244][\128-\191]*") do
        FOLD[ch] = base
    end
end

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

local function defaultSubdirs(subdir)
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
            add(plugins_dir .. "/konnotation.koplugin/" .. subdir)
        end
    end

    -- Standard KOReader data/settings directories.
    local user_dir = nil
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds and type(DataStorage) == "table" then
        if type(DataStorage.getDataDir) == "function" then
            local data_dir = DataStorage:getDataDir()
            if type(data_dir) == "string" and data_dir ~= "" then
                add(data_dir .. "/plugins/konnotation.koplugin/" .. subdir)
                user_dir = data_dir .. "/konnotation/" .. subdir
            end
        end
        if type(DataStorage.getSettingsDir) == "function" then
            local settings_dir = DataStorage:getSettingsDir()
            if type(settings_dir) == "string" and settings_dir ~= "" then
                add(settings_dir .. "/plugins/konnotation.koplugin/" .. subdir)
            end
        end
    end
    return dirs, user_dir
end

local function defaultPresetDirs()
    local dirs, user_dir = defaultSubdirs("presets")
    -- User presets must come last so matching ids override bundled presets.
    if user_dir then
        dirs[#dirs + 1] = user_dir
    end
    return dirs
end

local function defaultStickerDirs()
    return defaultSubdirs("figurinhas")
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
        session_cache = { store = nil, stickers = nil }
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

-- Sticker discovery, token extraction, copying, and migration -------------------------

--- Normalize a sticker or pack name (matches konnotation/stickers.lua:norm).
function M.normSticker(s)
    if type(s) ~= "string" then
        return ""
    end
    s = s:gsub("[\194-\244][\128-\191]*", function(ch)
        if ch:match("^\204[\128-\191]$") or ch:match("^\205[\128-\175]$") then
            return ""
        end
        return FOLD[ch] or ch
    end)
    s = s:lower():gsub("[%s%-_]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
    return s
end

--- Validate a sticker or pack name against path traversal and token delimiters.
function M.validStickerName(s)
    return type(s) == "string" and s ~= ""
        and not s:find("[%[%]/\\\n\r]")
        and s ~= "." and s ~= ".."
        and M.normSticker(s) ~= ""
end

local function isJunk(name)
    if type(name) ~= "string" then
        return true
    end
    local low = name:lower()
    return name:sub(1, 1) == "." or name == "__MACOSX"
        or low == "thumbs.db" or low == "desktop.ini"
end

local function stickerImageName(file)
    if type(file) ~= "string" then
        return nil
    end
    local name, ext = file:match("^(.+)%.([^%.]+)$")
    if not name or not ext then
        return nil
    end
    ext = ext:lower()
    if not STICKER_EXT[ext] then
        return nil
    end
    return name, ext
end

local function getMd5()
    local ok, mod = pcall(require, "ffi/sha2")
    if ok and type(mod) == "table" and type(mod.md5) == "function" then
        return mod.md5
    end
    return nil
end

local function makePath(dir, lfs)
    if not dir or dir == "" then
        return false
    end
    if lfs.attributes(dir, "mode") == "directory" then
        return true
    end
    local ok_util, util = pcall(require, "util")
    if ok_util and type(util) == "table" and type(util.makePath) == "function" then
        local ok = pcall(util.makePath, dir)
        if ok and lfs.attributes(dir, "mode") == "directory" then
            return true
        end
    end
    local prefix = dir:sub(1, 1) == "/" and "/" or ""
    local cur = prefix
    for seg in dir:gmatch("[^/]+") do
        cur = (cur == "" or cur == "/") and (cur .. seg) or (cur .. "/" .. seg)
        if lfs.attributes(cur, "mode") ~= "directory" then
            pcall(lfs.mkdir, cur)
        end
    end
    return lfs.attributes(dir, "mode") == "directory"
end

local function listStickerImages(lfs, dir)
    local files = {}
    local ok, iter, obj = pcall(lfs.dir, dir)
    if not ok or not iter then
        return files
    end
    for f in iter, obj do
        if not isJunk(f) and stickerImageName(f) then
            local a = lfs.attributes(dir .. "/" .. f)
            if a and a.mode == "file" then
                files[#files + 1] = {
                    file = f,
                    size = a.size,
                    path = dir .. "/" .. f,
                }
            end
        end
    end
    return files
end

local function buildStickerPack(id, files)
    local pack = {
        id = id,
        key = M.normSticker(id),
        items = {},
        by_key = {},
    }
    local list = {}
    for __, f in ipairs(files) do
        local name = stickerImageName(f.file)
        if name and M.validStickerName(name)
                and (not f.size or f.size <= M.STICKER_MAX_BYTES) then
            list[#list + 1] = {
                name = name,
                key = M.normSticker(name),
                file = f.file,
                path = f.path,
                size = f.size,
            }
        end
    end
    table.sort(list, function(a, b)
        if a.key ~= b.key then
            return a.key < b.key
        end
        return a.file < b.file
    end)
    for __, it in ipairs(list) do
        if not pack.by_key[it.key] then
            if #pack.items >= M.STICKER_MAX_IMAGES then
                break
            end
            pack.items[#pack.items + 1] = it
            pack.by_key[it.key] = it
        end
    end
    return pack
end

local function loadStickerStore(opts)
    opts = opts or {}
    local lfs = opts.lfs or getLfs()
    local packs, seen = {}, {}
    if not lfs or not lfs.dir then
        return { packs = packs }
    end
    local bundled_dirs, user_dir
    if opts.bundled_dirs ~= nil or opts.user_dir ~= nil then
        bundled_dirs = opts.bundled_dirs or {}
        user_dir = opts.user_dir
    else
        bundled_dirs, user_dir = defaultStickerDirs()
    end

    local function readRoot(root, builtin)
        if type(root) ~= "string" or root == "" or lfs.attributes(root, "mode") ~= "directory" then
            return
        end
        local dirs = {}
        local ok, iter, obj = pcall(lfs.dir, root)
        if ok and iter then
            for d in iter, obj do
                if d ~= "." and d ~= ".." and not isJunk(d)
                        and lfs.attributes(root .. "/" .. d, "mode") == "directory" then
                    dirs[#dirs + 1] = d
                end
            end
        end
        table.sort(dirs, function(a, b)
            local na, nb = M.normSticker(a), M.normSticker(b)
            if na ~= nb then
                return na < nb
            end
            return a < b
        end)
        local loose = not builtin and listStickerImages(lfs, root) or {}
        local function addPack(id, files)
            local pack = buildStickerPack(id, files)
            if seen[pack.key] or #pack.items == 0 then
                return
            end
            seen[pack.key] = true
            packs[#packs + 1] = pack
        end
        for __, d in ipairs(dirs) do
            if M.validStickerName(d) then
                local files = listStickerImages(lfs, root .. "/" .. d)
                if M.normSticker(d) == M.LOOSE_PACK then
                    for ___, f in ipairs(loose) do
                        files[#files + 1] = f
                    end
                    loose = {}
                end
                if #files > 0 then
                    addPack(d, files)
                end
            end
        end
        if #loose > 0 then
            addPack(M.LOOSE_PACK, loose)
        end
    end

    -- User packs come first so matching keys override bundled packs.
    readRoot(user_dir, false)
    for __, dir in ipairs(bundled_dirs) do
        readRoot(dir, true)
    end
    return { packs = packs }
end

function M.loadStickers(opts)
    if opts then
        return loadStickerStore(opts)
    end
    if session_cache then
        if not session_cache.stickers then
            session_cache.stickers = loadStickerStore()
        end
        return session_cache.stickers
    end
    return loadStickerStore()
end

--- Return true when KOnnotation sticker dirs or presets are present on disk.
function M.isAvailable(opts)
    opts = opts or {}
    local lfs = opts.lfs or getLfs()
    if lfs and type(lfs.attributes) == "function" then
        local bundled_dirs, user_dir
        if opts.bundled_dirs ~= nil or opts.user_dir ~= nil then
            bundled_dirs = opts.bundled_dirs or {}
            user_dir = opts.user_dir
        else
            bundled_dirs, user_dir = defaultStickerDirs()
        end
        if type(user_dir) == "string" and lfs.attributes(user_dir, "mode") == "directory" then
            return true
        end
        for __, dir in ipairs(bundled_dirs) do
            if type(dir) == "string" and lfs.attributes(dir, "mode") == "directory" then
                return true
            end
        end
    end
    local store = M.load(opts.preset_dirs and {
        dirs = opts.preset_dirs,
        lfs = opts.lfs,
        decode = opts.decode,
    } or (next(opts) ~= nil and opts or nil))
    return store ~= nil and next(store.presets) ~= nil
end

local function findSticker(store, pack_name, name)
    if not store or type(store.packs) ~= "table" then
        return nil
    end
    local key = M.normSticker(name)
    if key == "" then
        return nil
    end
    if pack_name and pack_name ~= "" then
        local pk = M.normSticker(pack_name)
        for __, p in ipairs(store.packs) do
            if p.key == pk then
                return p.by_key[key] and p or nil, p.by_key[key]
            end
        end
        return nil
    end
    -- Packless token is valid only when unique across all packs.
    local fp, fi
    for __, p in ipairs(store.packs) do
        if p.by_key[key] then
            if fi then
                return nil
            end
            fp, fi = p, p.by_key[key]
        end
    end
    return fp, fi
end

--- Parse the first [sticker: ...] / [figurinha: ...] token in `note`.
function M.parseSticker(note)
    if type(note) ~= "string" then
        return nil
    end
    local from = 1
    while true do
        local a, b, word, ref = note:find("%[%s*(%a+)%s*:%s*([^%[%]\n]+)%]", from)
        if not a then
            return nil
        end
        if STICKER_WORDS[word:lower()] then
            local pack, name = ref:match("^([^/]+)/(.+)$")
            pack = pack and trim(pack) or nil
            name = trim(name or ref)
            if name then
                return a, b, pack, name, word
            end
        end
        from = b + 1
    end
end

local function removeSpan(note, a, b)
    local before, after = note:sub(1, a - 1), note:sub(b + 1)
    -- Token alone on its line: drop the entire line.
    if (before == "" or before:match("\n[ \t]*$")) and after:match("^[ \t]*\n") then
        after = after:gsub("^[ \t]*\n", "", 1)
    elseif after:match("^%s*$") then
        before, after = before:gsub("%s+$", ""), ""
    end
    local out = before .. after
    return out:match("%S") and out or nil
end

--- Remove sticker token(s) from `note` following KOnnotation's withoutToken rules.
function M.withoutStickerToken(note)
    if type(note) ~= "string" then
        return note
    end
    local cur = note
    while type(cur) == "string" do
        local a, b = M.parseSticker(cur)
        if not a then
            break
        end
        cur = removeSpan(cur, a, b)
    end
    return cur
end

--- Extract all sticker tokens and stripped text from `note`.
-- Returns { tokens = { { raw, pack, name, rel_key } }, clean_text = string|nil }.
function M.extractStickers(note)
    if type(note) ~= "string" then
        return { tokens = {}, clean_text = note }
    end
    local tokens = {}
    local cur = note
    while type(cur) == "string" do
        local a, b, pack, name = M.parseSticker(cur)
        if not a then
            break
        end
        local norm_name = M.normSticker(name)
        local rel_key = (pack and pack ~= "")
            and (M.normSticker(pack) .. "/" .. norm_name)
            or norm_name
        tokens[#tokens + 1] = {
            raw = cur:sub(a, b),
            pack = pack,
            name = name,
            rel_key = rel_key,
        }
        cur = removeSpan(cur, a, b)
    end
    return {
        tokens = tokens,
        clean_text = cur,
    }
end

local function encodeRelPath(rel)
    return (tostring(rel):gsub(" ", "%%20"))
end

local function writeFileAtomic(path, bytes)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then
        return false
    end
    local ok_w = f:write(bytes)
    local ok_c = f:close()
    if not ok_w or not ok_c then
        os.remove(tmp)
        return false
    end
    local ok_r = os.rename(tmp, path)
    if not ok_r then
        os.remove(tmp)
        local f2 = io.open(path, "wb")
        if not f2 then
            return false
        end
        ok_w = f2:write(bytes)
        ok_c = f2:close()
        return ok_w and ok_c
    end
    return true
end

--- Return true if `path` lies inside `<dir>/<folder>` and has a sticker image extension.
function M.isStickerPath(path, dir, folder)
    if type(path) ~= "string" or type(dir) ~= "string" or type(folder) ~= "string" then
        return false
    end
    local prefix = dir .. "/" .. folder .. "/"
    if path:sub(1, #prefix) ~= prefix then
        return false
    end
    local rel = path:sub(#prefix + 1)
    if rel == "" or rel:find("..", 1, true) or rel:find("\\", 1, true) then
        return false
    end
    local file = rel:match("([^/]+)$")
    return file ~= nil and stickerImageName(file) ~= nil
end

--- List exported sticker files under `<dir>/<folder>/<pack>/<file>` (and flat files).
function M.listExportedStickers(dir, folder, lfs_mod)
    local lfs = lfs_mod or getLfs()
    local out = {}
    if not lfs or not lfs.dir or type(dir) ~= "string" or type(folder) ~= "string" then
        return out
    end
    local root = dir .. "/" .. folder
    if lfs.attributes(root, "mode") ~= "directory" then
        return out
    end
    local ok, iter, obj = pcall(lfs.dir, root)
    if not ok or not iter then
        return out
    end
    for entry in iter, obj do
        if entry ~= "." and entry ~= ".." and not isJunk(entry) then
            local p = root .. "/" .. entry
            local mode = lfs.attributes(p, "mode")
            if mode == "file" and stickerImageName(entry) then
                out[#out + 1] = p
            elseif mode == "directory" then
                local ok2, iter2, obj2 = pcall(lfs.dir, p)
                if ok2 and iter2 then
                    for sub in iter2, obj2 do
                        if sub ~= "." and sub ~= ".." and not isJunk(sub) then
                            local sp = p .. "/" .. sub
                            if lfs.attributes(sp, "mode") == "file" and stickerImageName(sub) then
                                out[#out + 1] = sp
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(out)
    return out
end

--- Copy referenced stickers into `<export_dir>/<stickers_folder>/<pack>/<file>`.
-- Attaches `a.stickers` = { { rel_path, export_rel, name, md5 } } for resolved images
-- when `opts.mode == "image"`. Returns list of local paths to upload.
function M.ensureStickers(book, export_dir, stickers_folder, opts)
    opts = opts or {}
    local annotations = type(book) == "table" and book.annotations or nil
    if type(annotations) ~= "table" or #annotations == 0 then
        return {}
    end
    if opts.mode ~= "image" then
        for __, a in ipairs(annotations) do
            if type(a) == "table" then
                a.stickers = nil
            end
        end
        return {}
    end
    local lfs = opts.lfs or getLfs()
    if not lfs then
        return {}
    end
    local store = opts.store or M.loadStickers()
    local md5_fn = opts.md5 or getMd5()
    local force = opts.force == true
    local uploaded_assets = (not force) and opts.uploaded_assets or nil
    local pending_uploads = opts.pending_uploads
    local queued_paths = opts.queued_paths
    local book_base = tostring(opts.book_base or (book and book.base) or "")
    local rel_prefix = book_base:find("/", 1, true) and "../" or ""

    local written, seen_written, file_info = {}, {}, {}
    for __, a in ipairs(annotations) do
        if type(a) == "table" then
            a.stickers = nil
            if not a.handwritten and type(a.note) == "string" and a.note:find("[", 1, true) then
                local extracted = M.extractStickers(a.note)
                if #extracted.tokens > 0 then
                    local resolved = {}
                    for ___, tok in ipairs(extracted.tokens) do
                        local pack, item = findSticker(store, tok.pack, tok.name)
                        if pack and item and M.validStickerName(pack.id) and M.validStickerName(item.name) then
                            local export_rel = stickers_folder .. "/" .. pack.id .. "/" .. item.file
                            local info = file_info[export_rel]
                            if info == nil then
                                info = false
                                local src_bytes = readFile(item.path)
                                if src_bytes and #src_bytes <= M.STICKER_MAX_BYTES then
                                    local digest = md5_fn and md5_fn(src_bytes) or nil
                                    local abs_target = export_dir .. "/" .. export_rel
                                    local skip_cloud = uploaded_assets and digest
                                        and uploaded_assets[export_rel] == digest
                                        and not (pending_uploads and pending_uploads[abs_target])
                                    if skip_cloud then
                                        info = { export_rel = export_rel, digest = digest, ok = true }
                                    else
                                        local dst_attr = lfs.attributes(abs_target)
                                        local same = false
                                        if not force and dst_attr and dst_attr.mode == "file"
                                                and dst_attr.size == #src_bytes then
                                            local dst_bytes = readFile(abs_target)
                                            same = (dst_bytes == src_bytes)
                                        end
                                        local copied = same
                                        if not same then
                                            local target_dir = export_dir .. "/" .. stickers_folder .. "/" .. pack.id
                                            if makePath(target_dir, lfs) then
                                                copied = writeFileAtomic(abs_target, src_bytes)
                                            end
                                        end
                                        if copied then
                                            info = { export_rel = export_rel, digest = digest, ok = true }
                                            if (not same or (queued_paths and queued_paths[abs_target]))
                                                    and not seen_written[abs_target] then
                                                seen_written[abs_target] = true
                                                written[#written + 1] = abs_target
                                            end
                                        end
                                    end
                                end
                                file_info[export_rel] = info
                            end
                            if info and info.ok then
                                resolved[#resolved + 1] = {
                                    rel_path = encodeRelPath(rel_prefix .. export_rel),
                                    export_rel = export_rel,
                                    name = item.name,
                                    md5 = info.digest,
                                }
                            end
                        end
                    end
                    if #resolved > 0 then
                        a.stickers = resolved
                    end
                end
            end
        end
    end
    return written
end

--- Return a deterministic signature for sticker tokens resolved in `note`.
function M.stickerHashKey(note, store)
    if type(note) ~= "string" or not note:find("[", 1, true) then
        return nil
    end
    local extracted = M.extractStickers(note)
    if #extracted.tokens == 0 then
        return nil
    end
    store = store or M.loadStickers()
    local parts = {}
    for __, tok in ipairs(extracted.tokens) do
        local pack, item = findSticker(store, tok.pack, tok.name)
        if pack and item then
            parts[#parts + 1] = pack.id .. "/" .. item.file .. ":" .. tostring(item.size or 0)
        else
            parts[#parts + 1] = "missing:" .. tok.rel_key
        end
    end
    return table.concat(parts, ",")
end

--- Remove uploaded sticker files from the local transfer buffer.
function M.deleteUploaded(paths, dir, folder)
    local removed = 0
    for __, path in ipairs(paths or {}) do
        if M.isStickerPath(path, dir, folder) and os.remove(path) then
            removed = removed + 1
        end
    end
    return removed
end

local function pruneEmptyParents(dir, old_folder, keep_folder, lfs)
    local rel = tostring(old_folder or ""):match("^(.*)/[^/]+$")
    while rel and rel ~= "" do
        if keep_folder and (rel == keep_folder
                or keep_folder:sub(1, #rel + 1) == rel .. "/") then
            break
        end
        if not lfs.rmdir(dir .. "/" .. rel) then
            break
        end
        rel = rel:match("^(.*)/[^/]+$")
    end
end

local function moveStickerFile(src, dst)
    if os.rename(src, dst) then
        return true
    end
    local bytes = readFile(src)
    if bytes and writeFileAtomic(dst, bytes) then
        os.remove(src)
        return true
    end
    return false
end

--- Move `<dir>/<old_folder>/<pack>/<file>` into `<dir>/<new_folder>/<pack>/<file>`.
function M.migrateFolder(dir, old_folder, new_folder, lfs_mod)
    local lfs = lfs_mod or getLfs()
    if not lfs or not dir or not old_folder or not new_folder or old_folder == new_folder then
        return false
    end
    local old_path = dir .. "/" .. old_folder
    local new_path = dir .. "/" .. new_folder
    if lfs.attributes(old_path, "mode") ~= "directory" then
        return false
    end
    local files = {}
    local pack_dirs = {}
    local ok, iter, obj = pcall(lfs.dir, old_path)
    if ok and iter then
        for entry in iter, obj do
            if entry ~= "." and entry ~= ".." and not isJunk(entry) then
                local src = old_path .. "/" .. entry
                local mode = lfs.attributes(src, "mode")
                if mode == "file" and stickerImageName(entry) then
                    files[#files + 1] = { rel = entry, src = src }
                elseif mode == "directory" then
                    pack_dirs[#pack_dirs + 1] = src
                    local ok2, iter2, obj2 = pcall(lfs.dir, src)
                    if ok2 and iter2 then
                        for sub in iter2, obj2 do
                            if sub ~= "." and sub ~= ".." and not isJunk(sub) then
                                local sub_src = src .. "/" .. sub
                                if lfs.attributes(sub_src, "mode") == "file"
                                        and stickerImageName(sub) then
                                    files[#files + 1] = { rel = entry .. "/" .. sub, src = sub_src }
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    makePath(new_path, lfs)
    for __, item in ipairs(files) do
        local dst = new_path .. "/" .. item.rel
        local dst_dir = dst:match("^(.*)/[^/]+$")
        if dst_dir and makePath(dst_dir, lfs) then
            moveStickerFile(item.src, dst)
        end
    end
    for __, pd in ipairs(pack_dirs) do
        pcall(lfs.rmdir, pd)
    end
    if new_folder:sub(1, #old_folder + 1) ~= old_folder .. "/" then
        pcall(lfs.rmdir, old_path)
    end
    pcall(pruneEmptyParents, dir, old_folder, new_folder, lfs)
    return lfs.attributes(new_path, "mode") == "directory"
end

return M
