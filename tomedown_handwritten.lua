--[[
Handwritten & stylus annotations support for tomedown.koplugin.

Supports freehand notes, margin sketches, and stylus drawings created on
e-readers (Kindle Scribe, Kobo Libra Colour, Kobo Sage, Kobo Elipsa, Onyx Boox,
Android) via KOReader stylus plugins such as `ink-away.koplugin` (`inkaway.lua`
sidecar strokes, shapes, text boxes, and linked `.inkaway` book/highlight
notebooks and the book's board, found again on another reader the way Ink
Away's own sync does), `pencil.koplugin` (raster PNG previews and bookmark entries inside
the book's `.sdr` sidecar directory), and `stylus-annotations.koplugin` (raw
vector stroke coordinates).

When an export runs:
1. `handwritten.collect` inspects the document settings and `.sdr` folder
   for freehand items (PNG previews or vector stroke tables).
2. `handwritten.ensureDrawings` copies the PNG previews or serializes vector
   strokes into lightweight, self-contained `.svg` files inside the vault's
   `drawings/` folder (or a custom folder chosen by the reader).
3. Uploaded drawing files follow the same transient rule as book covers:
   once uploaded to the cloud they are cleaned up from the local transfer
   buffer, while local-only setups keep them in the export folder.
]]

local DocSettings = require("docsettings")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local shared = require("tomedown_shared")
local util = require("util")

local handwritten = {}

local DEFAULT_FOLDER = "drawings"
local CLUSTER_GAP_Y = 180
local MAX_INKAWAY_CACHE_BOOKS = 32
local toc_cache = {}
local inkaway_cache = {}
local inkaway_cache_order = {}
local session_sidecars = nil
local session_boards = nil

-- Upper byte limit on a serialized Ink Away Lua file (`.sdr/inkaway.lua`,
-- `Book notes/*.inkaway`, `Boards/*.inkaway`) checked via `lfs.attributes`
-- before reading or compiling the chunk, so a huge or corrupt file cannot
-- spike LuaJIT's heap and freeze a 256-512 MB e-reader.
handwritten.MAX_INKAWAY_BYTES = 8 * 1024 * 1024

--- Enable or clear transient per-export memoization of sidecars and boards.
-- Within a single `runExport`, each book's `.sdr/inkaway.lua` and board file
-- are read and compiled at most once instead of up to 6x and 2x respectively;
-- outside an active export session every call reads fresh from disk.
function handwritten.setExportSession(active)
    if active then
        session_sidecars = {}
        session_boards = {}
    else
        session_sidecars = nil
        session_boards = nil
    end
end

local function isDocTocReady(doc)
    if type(doc) ~= "table" or doc.is_locked then
        return false
    end
    -- CreDocument (`doc.loadDocument` exists, `doc.info.has_pages == false`)
    -- creates an unloaded C++ LVDocView in `init()`. Calling `getToc()` or
    -- `getPageFromXPointer()` before `render()` (`been_rendered == true`)
    -- dereferences a NULL pointer in `libkoreader-cre.so`.
    if doc.loadDocument ~= nil and not doc.been_rendered then
        return false
    end
    if type(doc.info) == "table" and doc.info.has_pages == false and not doc.been_rendered then
        return false
    end
    return true
end

local function tocCacheKey(file)
    if type(file) ~= "string" or file == "" then
        return nil
    end
    local attr = lfs.attributes(file)
    if type(attr) == "table" and attr.mode == "file" then
        return string.format("%s\31%s\31%s", file, tostring(attr.modification or 0), tostring(attr.size or 0))
    end
    return file
end

local function trim(s)
    if type(s) ~= "string" then
        return nil
    end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then
        return nil
    end
    return s
end

--- Compute the sidecar `.sdr` directory path for `file`.
function handwritten.getSidecarDir(file)
    if type(file) ~= "string" or file == "" then
        return nil
    end
    if DocSettings and type(DocSettings.getSidecarDir) == "function" then
        local ok, sdr = pcall(DocSettings.getSidecarDir, DocSettings, file)
        if ok and type(sdr) == "string" and sdr ~= "" then
            if lfs.attributes(sdr, "mode") == "directory" then
                return sdr
            end
        end
    end
    local fallback = file .. ".sdr"
    if lfs.attributes(fallback, "mode") == "directory" then
        return fallback
    end
    local no_ext = file:gsub("%.[^%.%/]+$", "") .. ".sdr"
    if no_ext ~= fallback and lfs.attributes(no_ext, "mode") == "directory" then
        return no_ext
    end
    return nil
end

--- The relative path a drawing occupies inside the vault (POSIX "/").
-- @string book_leaf sanitized base filename of the book (without subdir)
-- @string drawing_id short identifier (e.g. "p42-1")
-- @string ext file extension ("png" or "svg")
-- @string folder target subfolder name (defaults to "drawings")
function handwritten.relPath(book_leaf, drawing_id, ext, folder)
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local clean_ext = (type(ext) == "string" and ext ~= "") and ext:gsub("^%.", "") or "png"
    local leaf = tostring(book_leaf or "book"):match("([^/]+)$") or "book"
    local id = tostring(drawing_id or "1"):gsub("[^%w_%-]", "-")
    return sub .. "/" .. leaf .. " - " .. id .. "." .. clean_ext
end

--- Is this absolute path an exported drawing inside `dir`?
function handwritten.isDrawingPath(path, dir, folder)
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local prefix = dir .. "/" .. sub .. "/"
    return type(path) == "string" and path:sub(1, #prefix) == prefix
end

--- Extract point coordinates `(x, y)` from either `{ x = 10, y = 20 }` or `{ 10, 20 }`.
local function pointXY(pt)
    if type(pt) ~= "table" then
        return nil, nil
    end
    local x = tonumber(pt.x or pt[1])
    local y = tonumber(pt.y or pt[2])
    if x and y then
        return x, y
    end
    return nil, nil
end

local function formatColor(c)
    if type(c) == "string" and c ~= "" then
        return c
    end
    if type(c) == "table" then
        local r, g, b = tonumber(c[1] or c.r), tonumber(c[2] or c.g), tonumber(c[3] or c.b)
        if r and g and b then
            r = math.max(0, math.min(255, math.floor(r + 0.5)))
            g = math.max(0, math.min(255, math.floor(g + 0.5)))
            b = math.max(0, math.min(255, math.floor(b + 0.5)))
            return string.format("#%02x%02x%02x", r, g, b)
        end
    end
    return "#1e1e1e"
end

--- Normalize a stroke entry into `{ points = { {x, y}, ... }, width = number, color = string, ... }`.
local function normalizeStroke(stroke)
    if type(stroke) ~= "table" then
        return nil
    end
    local raw_pts = type(stroke.points) == "table" and stroke.points
        or (type(stroke.path) == "table" and stroke.path)
        or stroke
    local pts = {}
    for __, pt in ipairs(raw_pts) do
        local x, y = pointXY(pt)
        if x and y then
            pts[#pts + 1] = { x = x, y = y }
        end
    end
    if #pts == 0 then
        return nil
    end
    local width = tonumber(stroke.width or stroke.size or stroke.stroke_width) or 2.5
    if width <= 0 then
        width = 2.5
    end
    local opacity = tonumber(stroke.opacity)
    if not opacity then
        local alpha = tonumber(stroke.alpha)
        if alpha and alpha > 0 and alpha < 255 then
            opacity = alpha / 255
        end
    end
    if opacity and (opacity <= 0 or opacity >= 0.995) then
        opacity = nil
    end
    return {
        points = pts,
        width = width,
        color = formatColor(stroke.color),
        opacity = opacity,
        closed = stroke.closed == true,
        fill = stroke.fill == true,
    }
end

local function fmtCoord(n)
    local rounded = math.floor(n * 10 + 0.5) / 10
    if rounded == math.floor(rounded) then
        return tostring(math.floor(rounded))
    end
    return string.format("%.1f", rounded)
end

local function adler32Hex(s)
    if type(s) ~= "string" or s == "" then
        return nil
    end
    local s1, s2 = 1, 0
    for i = 1, #s do
        s1 = (s1 + s:byte(i)) % 65521
        s2 = (s2 + s1) % 65521
    end
    return string.format("%04x%04x", s2, s1)
end

local function readFileBytes(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local bytes = f:read("*a")
    f:close()
    return bytes
end

--- Load a serialized Lua data table (`return { ... }`) in an empty-env sandbox
-- compatible with Lua 5.1, LuaJIT (including InkAway split-constant chunks), and Lua 5.4.
local function loadLuaData(str)
    if type(str) ~= "string" or str == "" or str:byte(1) == 27 then
        return nil
    end
    local chunk
    if setfenv and loadstring then
        chunk = loadstring(str, "inkaway")
        if chunk then
            setfenv(chunk, {})
        end
    else
        chunk = load(str, "inkaway", "t", {})
    end
    if not chunk then
        return nil
    end
    local ok, data = pcall(chunk)
    if ok and type(data) == "table" then
        return data
    end
    return nil
end

local function loadLuaDataFile(path, max_bytes)
    if type(path) ~= "string" or path == "" then
        return nil, "missing file"
    end
    local attr = lfs.attributes(path)
    if type(attr) ~= "table" or attr.mode ~= "file" then
        return nil, "missing file"
    end
    local limit = tonumber(max_bytes) or handwritten.MAX_INKAWAY_BYTES
    local size = tonumber(attr.size) or 0
    if limit and limit > 0 and size > limit then
        logger.warn("tomedown: Ink Away file exceeds size limit, skipped", path, size, limit)
        return nil, "file too large"
    end
    local data = loadLuaData(readFileBytes(path))
    if not data then
        return nil, "unreadable"
    end
    return data, nil
end

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local SNIPPET_OPACITY = 0.82
local SNIPPET_MAX_ZOOM = 2.0
local SNIPPET_MAX_DIM = 1000

local function fmtSnippetCoord(n)
    local rounded = math.floor(n * 100 + 0.5) / 100
    if rounded == math.floor(rounded) then
        return tostring(math.floor(rounded))
    end
    return (string.format("%.2f", rounded):gsub("0+$", ""):gsub("%.$", ""))
end

local function base64EncodeLua(data)
    local out = {}
    local len = #data
    local i = 1
    while i <= len do
        local b1 = data:byte(i)
        local b2 = (i + 1 <= len) and data:byte(i + 1) or nil
        local b3 = (i + 2 <= len) and data:byte(i + 2) or nil
        local n = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local c1 = math.floor(n / 262144) % 64
        local c2 = math.floor(n / 4096) % 64
        local c3 = math.floor(n / 64) % 64
        local c4 = n % 64
        out[#out + 1] = B64_CHARS:sub(c1 + 1, c1 + 1)
            .. B64_CHARS:sub(c2 + 1, c2 + 1)
            .. (b2 and B64_CHARS:sub(c3 + 1, c3 + 1) or "=")
            .. (b3 and B64_CHARS:sub(c4 + 1, c4 + 1) or "=")
        i = i + 3
    end
    return table.concat(out)
end

local function binToBase64(bytes)
    if type(bytes) ~= "string" then
        return nil
    end
    local ok, sha2 = pcall(require, "ffi/sha2")
    if ok and type(sha2) == "table" and type(sha2.bin_to_base64) == "function" then
        local ok_b, enc = pcall(sha2.bin_to_base64, bytes)
        if ok_b and type(enc) == "string" then
            return enc
        end
    end
    return base64EncodeLua(bytes)
end

local function computeStrokesViewBox(strokes, width, height)
    if type(strokes) ~= "table" or #strokes == 0 then
        return nil
    end
    local norm_strokes = {}
    local single = normalizeStroke(strokes)
    if single and type(strokes[1]) == "table" and (strokes[1].x ~= nil or type(strokes[1][1]) == "number") then
        -- `strokes` was passed as a single stroke's point array
        norm_strokes[1] = single
    else
        for __, s in ipairs(strokes) do
            local ns = normalizeStroke(s)
            if ns then
                norm_strokes[#norm_strokes + 1] = ns
            end
        end
    end
    if #norm_strokes == 0 then
        return nil
    end

    local min_x, min_y = math.huge, math.huge
    local max_x, max_y = -math.huge, -math.huge
    local max_w = 2.5
    for __, s in ipairs(norm_strokes) do
        if s.width > max_w then
            max_w = s.width
        end
        for __, pt in ipairs(s.points) do
            if pt.x < min_x then min_x = pt.x end
            if pt.y < min_y then min_y = pt.y end
            if pt.x > max_x then max_x = pt.x end
            if pt.y > max_y then max_y = pt.y end
        end
    end
    if min_x == math.huge then
        return nil
    end

    local pad = math.ceil(max_w * 2 + 12)
    local vx, vy, vw, vh
    if type(width) == "number" and width > 0 and type(height) == "number" and height > 0 then
        vx, vy = 0, 0
        vw, vh = math.ceil(width), math.ceil(height)
    else
        vx = math.floor(min_x - pad)
        vy = math.floor(min_y - pad)
        vw = math.max(32, math.ceil((max_x - min_x) + pad * 2))
        vh = math.max(32, math.ceil((max_y - min_y) + pad * 2))
    end
    return norm_strokes, vx, vy, vw, vh
end
handwritten.computeStrokesViewBox = computeStrokesViewBox

--- Serialize a list of vector strokes into a standalone SVG string.
-- Automatically computes a tight bounding box with padding when explicit
-- canvas dimensions (`width`, `height`) are not provided.
-- When `opts.bg` is supplied (`{ b64, x, y, w, h, opacity, marker }`), embeds
-- the cropped page snippet underneath the vector strokes on a white backdrop.
-- @tparam table strokes list of strokes
-- @tparam[opt] number width canvas width
-- @tparam[opt] number height canvas height
-- @tparam[opt] table opts optional rendering settings (`bg`)
-- @treturn string|nil SVG document string, or nil when no valid points exist
function handwritten.renderStrokesToSvg(strokes, width, height, opts)
    local norm_strokes, vx, vy, vw, vh = computeStrokesViewBox(strokes, width, height)
    if not norm_strokes then
        return nil
    end

    local bg = opts and opts.bg
    local has_bg = type(bg) == "table" and type(bg.b64) == "string" and bg.b64 ~= ""
    local lines = {
        has_bg
            and string.format(
                '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="%d %d %d %d" width="%d" height="%d">',
                vx, vy, vw, vh, vw, vh)
            or string.format(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="%d %d %d %d" width="%d" height="%d">',
                vx, vy, vw, vh, vw, vh),
    }
    if has_bg then
        if type(bg.marker) == "string" and bg.marker ~= "" then
            lines[#lines + 1] = "  " .. bg.marker
        end
        lines[#lines + 1] = string.format(
            '  <rect x="%d" y="%d" width="%d" height="%d" fill="#ffffff"/>',
            vx, vy, vw, vh)
        local op = tonumber(bg.opacity)
        local op_attr = (op and op >= 0 and op < 1) and string.format(' opacity="%.2f"', op) or ""
        lines[#lines + 1] = string.format(
            '  <image x="%s" y="%s" width="%s" height="%s" preserveAspectRatio="none"%s href="data:image/png;base64,%s" xlink:href="data:image/png;base64,%s"/>',
            fmtSnippetCoord(tonumber(bg.x) or vx),
            fmtSnippetCoord(tonumber(bg.y) or vy),
            fmtSnippetCoord(tonumber(bg.w) or vw),
            fmtSnippetCoord(tonumber(bg.h) or vh),
            op_attr,
            bg.b64,
            bg.b64)
    end
    for __, s in ipairs(norm_strokes) do
        local color = tostring(s.color):gsub('"', "")
        local w_str = fmtCoord(s.width)
        local op_attr = s.opacity and string.format(' opacity="%.2f"', s.opacity) or ""
        if #s.points == 1 then
            local p = s.points[1]
            lines[#lines + 1] = string.format(
                '  <circle cx="%s" cy="%s" r="%s" fill="%s"%s/>',
                fmtCoord(p.x), fmtCoord(p.y), fmtCoord(s.width / 2), color, op_attr)
        else
            local d = { "M " .. fmtCoord(s.points[1].x) .. " " .. fmtCoord(s.points[1].y) }
            for i = 2, #s.points do
                d[#d + 1] = "L " .. fmtCoord(s.points[i].x) .. " " .. fmtCoord(s.points[i].y)
            end
            if s.closed and #s.points >= 3 then
                d[#d + 1] = "Z"
            end
            if s.fill and s.closed then
                lines[#lines + 1] = string.format(
                    '  <path d="%s" fill="%s" stroke="none"%s/>',
                    table.concat(d, " "), color, op_attr)
            else
                lines[#lines + 1] = string.format(
                    '  <path d="%s" fill="none" stroke="%s" stroke-width="%s" stroke-linecap="round" stroke-linejoin="round"%s/>',
                    table.concat(d, " "), color, w_str, op_attr)
            end
        end
    end
    lines[#lines + 1] = "</svg>\n"
    return table.concat(lines, "\n")
end

--- Resolve an image path (absolute or relative to `sdr_dir`) if it exists on disk.
local function resolveImageFile(img_path, sdr_dir)
    if type(img_path) ~= "string" or img_path == "" then
        return nil
    end
    if lfs.attributes(img_path, "mode") == "file" then
        return img_path
    end
    if sdr_dir then
        local in_sdr = sdr_dir .. "/" .. img_path:gsub("^[/\\]+", "")
        if lfs.attributes(in_sdr, "mode") == "file" then
            return in_sdr
        end
        local in_pencil = sdr_dir .. "/pencil/" .. img_path:gsub("^[/\\]+", "")
        if lfs.attributes(in_pencil, "mode") == "file" then
            return in_pencil
        end
    end
    return nil
end

--- Scan `sdr_dir` (and `sdr_dir/pencil`) for raster/vector drawing files.
-- Returns a sorted list of `{ path = abs_path, name = filename, page = page_or_nil, ext = ext }`.
local function scanSdrDrawings(sdr_dir)
    local found = {}
    if not sdr_dir or lfs.attributes(sdr_dir, "mode") ~= "directory" then
        return found
    end
    local function scanFolder(folder, require_prefix)
        if lfs.attributes(folder, "mode") ~= "directory" then
            return
        end
        local ok_iter, iter, obj = pcall(lfs.dir, folder)
        if not ok_iter or not iter then
            return
        end
        for entry in iter, obj do
            if entry ~= "." and entry ~= ".." then
                local lower = entry:lower()
                local ext = lower:match("%.(png)$") or lower:match("%.(svg)$") or lower:match("%.(jpg)$")
                if ext then
                    local is_pencil = not require_prefix
                        or lower:match("^pencil")
                        or lower:match("^drawing")
                        or lower:match("^stylus")
                        or lower:match("^handwritten")
                        or lower:match("^ink")
                    if is_pencil then
                        local full = folder .. "/" .. entry
                        if lfs.attributes(full, "mode") == "file" then
                            local pnum = tonumber(
                                lower:match("page[_%-]?(%d+)")
                                or lower:match("p(%d+)")
                                or lower:match("[_%-](%d+)"))
                            found[#found + 1] = {
                                path = full,
                                name = entry,
                                page = pnum,
                                ext = ext,
                                mtime = lfs.attributes(full, "modification") or 0,
                            }
                        end
                    end
                end
            end
        end
    end
    scanFolder(sdr_dir, true)
    scanFolder(sdr_dir .. "/pencil", false)
    scanFolder(sdr_dir .. "/drawings", false)
    scanFolder(sdr_dir .. "/stylus", false)
    table.sort(found, function(a, b)
        if (a.page or 0) ~= (b.page or 0) then
            return (a.page or 0) < (b.page or 0)
        end
        return a.name < b.name
    end)
    return found
end

--- Check if a bookmark/annotation note matches `pencil.koplugin`'s marker
-- ("Pencil annotation on page X").
function handwritten.isPencilBookmarkNote(text)
    if type(text) ~= "string" then
        return false
    end
    local lower = text:lower()
    return lower:match("^pencil annotation") ~= nil
        or lower:match("^handwritten annotation") ~= nil
        or lower:match("^stylus annotation") ~= nil
end

--- Convert an InkAway `op` (`ink-away.koplugin`) at offset `(ox, oy)` into
-- vector strokes or extracted text paragraphs.
local function flatPtsToPoints(flat, ox, oy)
    local pts = {}
    if type(flat) ~= "table" then
        return pts
    end
    for i = 1, #flat - 1, 2 do
        local x, y = tonumber(flat[i]), tonumber(flat[i + 1])
        if x and y then
            pts[#pts + 1] = { x = x + ox, y = y + oy }
        end
    end
    return pts
end

local function inkAwayEffectiveOpacity(style, alpha)
    local a = tonumber(alpha) or 255
    if a <= 0 then
        return 0
    end
    if style == "highlighter" then
        return 0.42 * (a / 255)
    elseif style == "wash" then
        return 0.65 * (a / 255)
    elseif style == "felttip" then
        return 0.78 * (a / 255)
    end
    if a < 255 then
        return a / 255
    end
    return nil
end

local function splitPtsByBreaks(flat, breaks)
    if type(flat) ~= "table" or #flat < 2 then
        return {}
    end
    if type(breaks) ~= "table" or #breaks == 0 then
        return { flat }
    end
    local out = {}
    local start = 1
    local n = math.floor(#flat / 2)
    for k = 1, #breaks + 1 do
        local stop = (tonumber(breaks[k]) or (n + 1)) - 1
        if stop >= start then
            local p = {}
            for i = start, stop do
                p[#p + 1] = flat[2 * i - 1]
                p[#p + 1] = flat[2 * i]
            end
            if #p >= 2 then
                out[#out + 1] = p
            end
        end
        start = math.max(start, stop + 1)
    end
    return out
end

local function appendWithSymmetry(dst, generated, sym, cw, ch)
    for __, s in ipairs(generated) do
        dst[#dst + 1] = s
    end
    if not sym or sym == "off" or not cw or cw <= 0 or not ch or ch <= 0 then
        return
    end
    local flips
    if sym == "vert" then
        flips = { { true, false } }
    elseif sym == "horiz" then
        flips = { { false, true } }
    elseif sym == "quad" then
        flips = { { true, false }, { false, true }, { true, true } }
    else
        return
    end
    for __, fl in ipairs(flips) do
        local fx, fy = fl[1], fl[2]
        for ___, s in ipairs(generated) do
            local mpts = {}
            for i, pt in ipairs(s.points) do
                mpts[i] = {
                    x = fx and (cw - 1 - pt.x) or pt.x,
                    y = fy and (ch - 1 - pt.y) or pt.y,
                }
            end
            dst[#dst + 1] = {
                points = mpts,
                width = s.width,
                color = s.color,
                opacity = s.opacity,
                alpha = s.alpha,
                closed = s.closed,
                fill = s.fill,
            }
        end
    end
end

local function inkAwayShapeStrokes(op, ox, oy)
    local p = op.pts
    if type(p) ~= "table" or #p < 4 then
        return {}
    end
    local x0, y0, x1, y1 = tonumber(p[1]), tonumber(p[2]), tonumber(p[3]), tonumber(p[4])
    if not (x0 and y0 and x1 and y1) then
        return {}
    end
    local kind = op.shape
    local poly, closed = {}, true
    if kind == "line" then
        poly = { x0, y0, x1, y1 }
        closed = false
    elseif kind == "curve" then
        local cx = tonumber(p[5]) or (x0 + x1) / 2
        local cy = tonumber(p[6]) or (y0 + y1) / 2
        for i = 0, 24 do
            local t = i / 24
            local mt = 1 - t
            local a, b, c = mt * mt, 2 * mt * t, t * t
            poly[#poly + 1] = a * x0 + b * cx + c * x1
            poly[#poly + 1] = a * y0 + b * cy + c * y1
        end
        closed = false
    elseif kind == "rect" then
        local ax0, ay0 = math.min(x0, x1), math.min(y0, y1)
        local ax1, ay1 = math.max(x0, x1), math.max(y0, y1)
        poly = { ax0, ay0, ax1, ay0, ax1, ay1, ax0, ay1 }
    elseif kind == "triangle" then
        local ax0, ay0 = math.min(x0, x1), math.min(y0, y1)
        local ax1, ay1 = math.max(x0, x1), math.max(y0, y1)
        poly = { (ax0 + ax1) / 2, ay0, ax0, ay1, ax1, ay1 }
    elseif kind == "ellipse" then
        local cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
        local rx, ry = math.abs(x1 - x0) / 2, math.abs(y1 - y0) / 2
        local steps = math.max(24, math.min(64, math.floor(rx + ry)))
        for i = 0, steps - 1 do
            local a = (i / steps) * 2 * math.pi
            poly[#poly + 1] = cx + rx * math.cos(a)
            poly[#poly + 1] = cy + ry * math.sin(a)
        end
    elseif kind == "poly" then
        for i = 1, #p do
            poly[i] = tonumber(p[i]) or 0
        end
        closed = op.closed == true
    else
        return {}
    end

    local ang = tonumber(op.angle)
    if ang and ang ~= 0 and #poly >= 2 then
        local cx, cy
        if kind == "poly" then
            local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
            for i = 1, #poly - 1, 2 do
                if poly[i] < minx then minx = poly[i] end
                if poly[i] > maxx then maxx = poly[i] end
                if poly[i + 1] < miny then miny = poly[i + 1] end
                if poly[i + 1] > maxy then maxy = poly[i + 1] end
            end
            cx, cy = (minx + maxx) / 2, (miny + maxy) / 2
        else
            cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
        end
        local ca, sa = math.cos(ang), math.sin(ang)
        for i = 1, #poly - 1, 2 do
            local dx, dy = poly[i] - cx, poly[i + 1] - cy
            poly[i] = cx + dx * ca - dy * sa
            poly[i + 1] = cy + dx * sa + dy * ca
        end
    end

    local pts = flatPtsToPoints(poly, ox, oy)
    if #pts == 0 then
        return {}
    end
    local color = formatColor(op.color)
    local width = tonumber(op.width) or 2
    local op_opacity = inkAwayEffectiveOpacity(op.style, op.alpha)
    local filled = (op.fill == true and closed)
    local out = {}
    if not filled and closed and type(op.fill_color) == "table" then
        out[#out + 1] = {
            points = pts,
            width = width,
            color = formatColor(op.fill_color),
            opacity = inkAwayEffectiveOpacity(nil, op.fill_alpha or op.alpha),
            closed = true,
            fill = true,
        }
    end
    if filled or op.color ~= nil or type(op.fill_color) ~= "table" then
        out[#out + 1] = {
            points = pts,
            width = width,
            color = color,
            opacity = op_opacity,
            closed = closed,
            fill = filled,
        }
    end
    if not filled and (op.arrow == "end" or op.arrow == "both")
            and (kind == "line" or kind == "curve") and #poly >= 4 then
        local n = math.floor(#poly / 2)
        local head = tonumber(op.head) or math.max(12, width * 3)
        local ca, sa = math.cos(0.4887), math.sin(0.4887)
        local function addTip(txi, tyi, fxi, fyi)
            local tx, ty = poly[txi], poly[tyi]
            local dx, dy = tx - poly[fxi], ty - poly[fyi]
            local len = math.sqrt(dx * dx + dy * dy)
            if len < 1e-3 then
                return
            end
            dx, dy = dx / len, dy / len
            out[#out + 1] = {
                points = {
                    { x = tx + ox, y = ty + oy },
                    { x = tx - head * (dx * ca - dy * sa) + ox, y = ty - head * (dx * sa + dy * ca) + oy },
                },
                width = width,
                color = color,
                opacity = op_opacity,
            }
            out[#out + 1] = {
                points = {
                    { x = tx + ox, y = ty + oy },
                    { x = tx - head * (dx * ca + dy * sa) + ox, y = ty + head * (dx * sa - dy * ca) + oy },
                },
                width = width,
                color = color,
                opacity = op_opacity,
            }
        end
        addTip(2 * n - 1, 2 * n, 2 * n - 3, 2 * n - 2)
        if op.arrow == "both" then
            addTip(1, 2, 3, 4)
        end
    end
    return out
end

local function inkAwayFillStrokes(op, ox, oy)
    local runs = op.runs
    if type(runs) ~= "table" or #runs < 3 then
        return {}
    end
    local out = {}
    local color = formatColor(op.color)
    local op_opacity = inkAwayEffectiveOpacity(nil, op.alpha)
    local row_step = math.max(1, math.floor((#runs / 3) / 1000))
    local stride = 3 * row_step
    local stroke_w = math.max(1.2, row_step * 1.1)
    for i = 1, #runs - 2, stride do
        local rx, ry, rlen = tonumber(runs[i]), tonumber(runs[i + 1]), tonumber(runs[i + 2])
        if rx and ry and rlen and rlen > 0 then
            local pts
            if rlen <= 1 then
                pts = { { x = rx + ox, y = ry + oy } }
            else
                pts = {
                    { x = rx + ox, y = ry + oy },
                    { x = rx + rlen - 1 + ox, y = ry + oy },
                }
            end
            out[#out + 1] = {
                points = pts,
                width = stroke_w,
                color = color,
                opacity = op_opacity,
            }
        end
    end
    return out
end

local function inkAwayExtractText(op)
    if type(op.paras) ~= "table" then
        return nil
    end
    local lines = {}
    local num_idx = 0
    for __, para in ipairs(op.paras) do
        if type(para) == "table" and type(para.spans) == "table" then
            local parts = {}
            for ___, span in ipairs(para.spans) do
                if type(span) == "table" and type(span.t) == "string" then
                    parts[#parts + 1] = span.t
                end
            end
            local line = trim(table.concat(parts))
            if line then
                if para.bullet == "number" then
                    num_idx = num_idx + 1
                    line = tostring(num_idx) .. ". " .. line
                elseif para.bullet == "disc" then
                    num_idx = 0
                    line = "• " .. line
                elseif para.bullet == "check" then
                    num_idx = 0
                    line = (para.checked and "[x] " or "[ ] ") .. line
                else
                    num_idx = 0
                end
                lines[#lines + 1] = line
            end
        end
    end
    if #lines == 0 then
        return nil
    end
    return table.concat(lines, "\n")
end

local function ptToSegDist2(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local len2 = dx * dx + dy * dy
    if len2 <= 1e-6 then
        local ex, ey = px - ax, py - ay
        return ex * ex + ey * ey
    end
    local t = ((px - ax) * dx + (py - ay) * dy) / len2
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    local cx, cy = ax + t * dx, ay + t * dy
    local ex, ey = px - cx, py - cy
    return ex * ex + ey * ey
end

local function applyInkAwayErase(strokes, op, ox, oy)
    local epts = flatPtsToPoints(op.pts, ox, oy)
    if #epts == 0 or #strokes == 0 then
        return
    end
    local erase_r = (tonumber(op.width) or 20) / 2
    local next_strokes = {}
    for __, s in ipairs(strokes) do
        local pts = s.points
        if s.fill or type(pts) ~= "table" or #pts == 0 then
            next_strokes[#next_strokes + 1] = s
        else
            local reach = erase_r + ((tonumber(s.width) or 2.5) / 2)
            local reach2 = reach * reach
            local function isErased(pt)
                if #epts == 1 then
                    local ex, ey = pt.x - epts[1].x, pt.y - epts[1].y
                    return (ex * ex + ey * ey) <= reach2
                end
                for i = 1, #epts - 1 do
                    if ptToSegDist2(pt.x, pt.y, epts[i].x, epts[i].y, epts[i + 1].x, epts[i + 1].y) <= reach2 then
                        return true
                    end
                end
                return false
            end
            local any_erased = false
            local run = {}
            local runs = {}
            for ___, pt in ipairs(pts) do
                if isErased(pt) then
                    any_erased = true
                    if #run > 0 then
                        runs[#runs + 1] = run
                        run = {}
                    end
                else
                    run[#run + 1] = pt
                end
            end
            if #run > 0 then
                runs[#runs + 1] = run
            end
            if not any_erased then
                next_strokes[#next_strokes + 1] = s
            else
                for ___, rpts in ipairs(runs) do
                    next_strokes[#next_strokes + 1] = {
                        points = rpts,
                        width = s.width,
                        color = s.color,
                        opacity = s.opacity,
                        alpha = s.alpha,
                        closed = (#runs == 1) and s.closed or false,
                        fill = false,
                    }
                end
            end
        end
    end
    for i = 1, #strokes do
        strokes[i] = nil
    end
    for i, s in ipairs(next_strokes) do
        strokes[i] = s
    end
end

local function inkAwayAppendOp(strokes, texts, op, ox, oy, cw, ch)
    if type(op) ~= "table" or op.hidden then
        return
    end
    local kind = op.kind
    if kind == "erase" then
        if type(op.pts) == "table" and #op.pts >= 2 then
            applyInkAwayErase(strokes, op, ox, oy)
        end
        return
    end
    if kind == "smudge" or kind == "link" or kind == "image" then
        return
    end
    if kind == "text" then
        local txt = inkAwayExtractText(op)
        if txt then
            texts[#texts + 1] = txt
        end
        return
    end
    if kind == "fill" then
        appendWithSymmetry(strokes, inkAwayFillStrokes(op, ox, oy), op.sym, cw, ch)
        return
    end
    if kind == "shape" then
        appendWithSymmetry(strokes, inkAwayShapeStrokes(op, ox, oy), op.sym, cw, ch)
        return
    end
    if (kind == nil or kind == "ink") and type(op.pts) == "table" and #op.pts >= 2 then
        local generated = {}
        local color = formatColor(op.color)
        local width = tonumber(op.width) or 2.5
        local op_opacity = inkAwayEffectiveOpacity(op.style, op.alpha)
        for __, seg_pts in ipairs(splitPtsByBreaks(op.pts, op.breaks)) do
            local pts = flatPtsToPoints(seg_pts, ox, oy)
            if #pts > 0 then
                generated[#generated + 1] = {
                    points = pts,
                    width = width,
                    color = color,
                    opacity = op_opacity,
                }
            end
        end
        appendWithSymmetry(strokes, generated, op.sym, cw, ch)
    end
end

-- Ink Away library roots on this reader, in lookup order.
local function inkAwayLibraryRoots()
    local roots = {}
    if G_reader_settings and type(G_reader_settings.readSetting) == "function" then
        local custom = G_reader_settings:readSetting("inkaway_library_dir")
        if type(custom) == "string" and custom ~= "" then
            roots[#roots + 1] = custom
        end
    end
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds and DataStorage then
        if type(DataStorage.getDataDir) == "function" then
            roots[#roots + 1] = DataStorage:getDataDir() .. "/ink away"
        end
        if type(DataStorage.getSettingsDir) == "function" then
            roots[#roots + 1] = DataStorage:getSettingsDir() .. "/ink away"
        end
    end
    return roots
end

-- Portable path resolution: the same rules as `ink/sync/portable.lua` in Ink
-- Away. A notebook or board keeps the full path it had on the reader that
-- made it ("/mnt/us/koreader/ink away/Boards/x.inkaway"); on another reader
-- the file lives under another root, or was brought along by the cloud sync
-- into the library's ".attachments/<hash>/<name>" folder. Only a path that does
-- not exist is looked for again: by its end under the library root (longest
-- ending first, never the bare name alone), then among the attachments.
local INKAWAY_ATTACH_DIR = ".attachments"

local function inkAwayAttachRel(path)
    local ok, sha2 = pcall(require, "ffi/sha2")
    if not ok or type(sha2) ~= "table" or type(sha2.sha256) ~= "function" then
        return nil
    end
    local ok_h, hex = pcall(sha2.sha256, path)
    if not ok_h or type(hex) ~= "string" or #hex < 20 then
        return nil
    end
    return INKAWAY_ATTACH_DIR .. "/" .. hex:sub(1, 20) .. "/" .. (path:match("([^/]+)$") or "file")
end

local function portableResolve(path, root)
    local parts = {}
    for part in path:gmatch("[^/]+") do
        parts[#parts + 1] = part
    end
    for i = 2, #parts - 1 do
        local cand = root .. "/" .. table.concat(parts, "/", i)
        if lfs.attributes(cand, "mode") == "file" then
            return cand
        end
    end
    local rel = inkAwayAttachRel(path)
    if rel then
        local cand = root .. "/" .. rel
        if lfs.attributes(cand, "mode") == "file" then
            return cand
        end
    end
    return nil
end

--- Find a notebook / board file of Ink Away on this reader.
-- @tparam string path the path stored in `inkaway.lua`
-- @tparam[opt] string subdir library subfolder to also try by bare file name
--   ("Book notes" for notebooks, "Boards" for boards)
local function resolveInkAwayNotebookPath(path, subdir)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    if lfs.attributes(path, "mode") == "file" then
        return path
    end
    local roots = inkAwayLibraryRoots()
    for __, root in ipairs(roots) do
        local found = portableResolve(path, root)
        if found then
            return found
        end
    end
    local leaf = path:match("([^/\\]+)$")
    for __, root in ipairs(roots) do
        if leaf then
            local in_sub = root .. "/" .. (subdir or "Book notes") .. "/" .. leaf
            if lfs.attributes(in_sub, "mode") == "file" then
                return in_sub
            end
            local in_root = root .. "/" .. leaf
            if lfs.attributes(in_root, "mode") == "file" then
                return in_root
            end
        end
    end
    return nil
end

local function loadInkAwaySidecar(sdr_dir)
    if not sdr_dir then
        return nil, nil
    end
    if session_sidecars then
        local cached = session_sidecars[sdr_dir]
        if cached then
            return cached.data, cached.path
        end
    end
    for __, name in ipairs({ "inkaway.lua", "inkaway.lua.old" }) do
        local p = sdr_dir .. "/" .. name
        if lfs.attributes(p, "mode") == "file" then
            local data = loadLuaDataFile(p)
            if type(data) == "table" then
                if session_sidecars then
                    session_sidecars[sdr_dir] = { data = data, path = p }
                end
                return data, p
            end
        end
    end
    if session_sidecars then
        session_sidecars[sdr_dir] = { data = nil, path = nil }
    end
    return nil, nil
end

local function xpTokens(s)
    local out = {}
    local i = 1
    while i <= #s do
        local d0, d1 = s:find("%d+", i)
        if not d0 then
            out[#out + 1] = { text = s:sub(i) }
            break
        end
        if d0 > i then
            out[#out + 1] = { text = s:sub(i, d0 - 1) }
        end
        out[#out + 1] = { num = tonumber(s:sub(d0, d1)) }
        i = d1 + 1
    end
    return out
end

local function xpCompare(a, b)
    local n = math.min(#a, #b)
    for k = 1, n do
        local x, y = a[k], b[k]
        if x.num and y.num then
            if x.num ~= y.num then
                return x.num < y.num and -1 or 1
            end
        elseif x.num or y.num then
            return x.num and -1 or 1
        elseif x.text ~= y.text then
            return x.text < y.text and -1 or 1
        end
    end
    if #a == #b then
        return 0
    end
    return #a < #b and -1 or 1
end

local function parseXpBlock(xp)
    if type(xp) ~= "string" or xp == "" then
        return nil
    end
    local char_ofs = tonumber(xp:match("%.(%d+)$")) or 0
    local elem = xp:gsub("/text%(%).*$", ""):gsub("%.%d+$", "")
    local parent, leaf = elem:match("^(.*)/([^/]+)$")
    if not parent or not leaf then
        return { parent = elem, tag = "p", bidx = 1, is_heading = false, char_ofs = char_ofs }
    end
    local tag, idx_s = leaf:match("^([^%[]+)%[(%d+)%]$")
    tag = (tag or leaf):lower()
    local is_heading = tag:match("^h[1-6]$") ~= nil
    local bidx = idx_s and tonumber(idx_s) or (is_heading and 0 or 1)
    return {
        parent = parent,
        tag = tag,
        bidx = bidx,
        is_heading = is_heading,
        char_ofs = char_ofs,
    }
end

local function strokeListBoundsY(strokes)
    local min_y, max_y = math.huge, -math.huge
    for __, s in ipairs(strokes) do
        local hw = (tonumber(s.width) or 2) / 2
        for ___, pt in ipairs(s.points or {}) do
            if pt.y - hw < min_y then min_y = pt.y - hw end
            if pt.y + hw > max_y then max_y = pt.y + hw end
        end
    end
    if min_y == math.huge then
        return nil, nil
    end
    return min_y, max_y
end

local function clusterPlacedPieces(pieces)
    local clusters = {}
    for __, pc in ipairs(pieces) do
        local merged_idx = nil
        for ci, cl in ipairs(clusters) do
            if pc.min_y and cl.min_y then
                if pc.min_y <= cl.max_y + CLUSTER_GAP_Y and cl.min_y <= pc.max_y + CLUSTER_GAP_Y then
                    if not merged_idx then
                        merged_idx = ci
                        if pc.min_y < cl.min_y then cl.min_y = pc.min_y end
                        if pc.max_y > cl.max_y then cl.max_y = pc.max_y end
                        for ___, s in ipairs(pc.strokes) do cl.strokes[#cl.strokes + 1] = s end
                        for ___, t in ipairs(pc.texts) do cl.texts[#cl.texts + 1] = t end
                        if cl.pageno == 0 and pc.pageno > 0 then cl.pageno = pc.pageno end
                        if pc.pos0 then
                            if not cl.pos0 or xpCompare(xpTokens(pc.pos0), xpTokens(cl.pos0)) < 0 then
                                cl.pos0 = pc.pos0
                            end
                        end
                        if not cl.snippet_src and pc.snippet_src then
                            cl.snippet_src = pc.snippet_src
                        end
                    else
                        -- pc bridged two existing clusters: fold ci into merged_idx
                        local target = clusters[merged_idx]
                        if cl.min_y < target.min_y then target.min_y = cl.min_y end
                        if cl.max_y > target.max_y then target.max_y = cl.max_y end
                        for ___, s in ipairs(cl.strokes) do target.strokes[#target.strokes + 1] = s end
                        for ___, t in ipairs(cl.texts) do target.texts[#target.texts + 1] = t end
                        if target.pageno == 0 and cl.pageno > 0 then target.pageno = cl.pageno end
                        if cl.pos0 and (not target.pos0 or xpCompare(xpTokens(cl.pos0), xpTokens(target.pos0)) < 0) then
                            target.pos0 = cl.pos0
                        end
                        if not target.snippet_src and cl.snippet_src then
                            target.snippet_src = cl.snippet_src
                        end
                        cl.folded = true
                    end
                end
            elseif not pc.min_y and not cl.min_y then
                merged_idx = ci
                for ___, t in ipairs(pc.texts) do cl.texts[#cl.texts + 1] = t end
                break
            end
        end
        if not merged_idx then
            local st_copy, tx_copy = {}, {}
            for i, s in ipairs(pc.strokes) do st_copy[i] = s end
            for i, t in ipairs(pc.texts) do tx_copy[i] = t end
            clusters[#clusters + 1] = {
                pageno = pc.pageno or 0,
                pos0 = pc.pos0,
                is_fixed = pc.is_fixed,
                id_prefix = pc.id_prefix,
                snippet_src = pc.snippet_src,
                min_y = pc.min_y,
                max_y = pc.max_y,
                strokes = st_copy,
                texts = tx_copy,
            }
        end
    end
    local out = {}
    for __, cl in ipairs(clusters) do
        if not cl.folded then
            out[#out + 1] = cl
        end
    end
    table.sort(out, function(a, b)
        return (a.min_y or 0) < (b.min_y or 0)
    end)
    return out
end

local function detectScreenSize(doc, nb)
    local w, h
    if type(doc) == "table" then
        if type(doc.getScreenWidth) == "function" then
            local ok_w, rw = pcall(doc.getScreenWidth, doc)
            if ok_w and tonumber(rw) and tonumber(rw) > 0 then w = tonumber(rw) end
        end
        if type(doc.getScreenHeight) == "function" then
            local ok_h, rh = pcall(doc.getScreenHeight, doc)
            if ok_h and tonumber(rh) and tonumber(rh) > 0 then h = tonumber(rh) end
        end
    end
    if not w or not h then
        local ok_cc, CanvasContext = pcall(require, "document/canvascontext")
        if ok_cc and type(CanvasContext) == "table" then
            if not w and type(CanvasContext.getWidth) == "function" then
                local ok_w, rw = pcall(CanvasContext.getWidth, CanvasContext)
                if ok_w and tonumber(rw) and tonumber(rw) > 0 then w = tonumber(rw) end
            end
            if not h and type(CanvasContext.getHeight) == "function" then
                local ok_h, rh = pcall(CanvasContext.getHeight, CanvasContext)
                if ok_h and tonumber(rh) and tonumber(rh) > 0 then h = tonumber(rh) end
            end
        end
    end
    if type(nb) == "table" then
        if not w and tonumber(nb.w) and tonumber(nb.w) > 0 then w = tonumber(nb.w) end
        if not h and tonumber(nb.h) and tonumber(nb.h) > 0 then h = tonumber(nb.h) end
    end
    return w or 800, h or 1200
end

local function openRenderedReflowDoc(file, ds)
    if type(file) ~= "string" or file == "" or lfs.attributes(file, "mode") ~= "file" then
        return nil
    end
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if not (ok_dr and DocumentRegistry and type(DocumentRegistry.openDocument) == "function") then
        return nil
    end
    local ok_doc, temp_doc = pcall(DocumentRegistry.openDocument, DocumentRegistry, file)
    if not (ok_doc and temp_doc) then
        return nil
    end
    if temp_doc.is_locked then
        if type(temp_doc.close) == "function" then pcall(temp_doc.close, temp_doc) end
        return nil
    end
    if temp_doc.loadDocument ~= nil and not temp_doc.been_rendered then
        if type(temp_doc.setupDefaultView) == "function" then
            pcall(temp_doc.setupDefaultView, temp_doc)
        end
        -- Prevent offscreen rendering from overwriting ReaderUI's on-disk cr3cache
        if type(temp_doc._document) == "userdata" or type(temp_doc._document) == "table" then
            pcall(function()
                temp_doc._document:setIntProperty("crengine.cache.filesize.min", 0x7FFFFFFF)
            end)
        end
        local has_ds = ds and type(ds.readSetting) == "function"
        local has_gs = G_reader_settings and type(G_reader_settings.readSetting) == "function"
        local function readOpt(key, global_key)
            if has_ds then
                local v = ds:readSetting(key)
                if v ~= nil then
                    return v
                end
            end
            if has_gs then
                return G_reader_settings:readSetting(global_key or key)
            end
            return nil
        end
        local ok_dev, Device = pcall(require, "device")
        local screen = ok_dev and Device and Device.screen or nil
        local function scaleSize(val)
            if screen and type(screen.scaleBySize) == "function" then
                local ok_s, scaled = pcall(screen.scaleBySize, screen, val)
                if ok_s and tonumber(scaled) then
                    return tonumber(scaled)
                end
            end
            return val
        end
        local sw, sh = detectScreenSize(nil, nil)
        if sw and sh and type(temp_doc.setViewDimen) == "function" then
            pcall(temp_doc.setViewDimen, temp_doc, { w = sw, h = sh })
        end
        local dom_v = has_ds and ds:readSetting("cre_dom_version") or nil
        if dom_v and type(temp_doc.requestDomVersion) == "function" then
            pcall(temp_doc.requestDomVersion, temp_doc, dom_v)
        end
        local css_key = temp_doc.is_fb2 and "copt_fb2_css" or "copt_css"
        local css = readOpt("css", css_key)
        if type(css) ~= "string" or css == "" then
            css = temp_doc.default_css
        end
        if type(css) == "string" and css ~= "" and type(temp_doc.setStyleSheet) == "function" then
            pcall(temp_doc.setStyleSheet, temp_doc, css)
        end
        local fface = readOpt("font_face", "cre_font")
        if type(fface) == "string" and fface ~= "" and type(temp_doc.setFontFace) == "function" then
            pcall(temp_doc.setFontFace, temp_doc, fface)
        end
        local hfont = (has_gs and G_reader_settings:readSetting("header_font")) or temp_doc.header_font
        if type(hfont) == "string" and hfont ~= "" and type(temp_doc.setHeaderFont) == "function" then
            pcall(temp_doc.setHeaderFont, temp_doc, hfont)
        end
        local fsize = tonumber(readOpt("copt_font_size"))
        if fsize and fsize > 0 and type(temp_doc.setFontSize) == "function" then
            pcall(temp_doc.setFontSize, temp_doc, scaleSize(fsize))
        end
        local h_margins = readOpt("copt_h_page_margins")
        local t_margin = tonumber(readOpt("copt_t_page_margin"))
        local b_margin = tonumber(readOpt("copt_b_page_margin"))
        if type(h_margins) == "table" and tonumber(h_margins[1]) and tonumber(h_margins[2])
                and t_margin and b_margin and type(temp_doc.setPageMargins) == "function" then
            pcall(temp_doc.setPageMargins, temp_doc,
                scaleSize(tonumber(h_margins[1])), scaleSize(t_margin),
                scaleSize(tonumber(h_margins[2])), scaleSize(b_margin))
        end
        local lspace = tonumber(readOpt("copt_line_spacing"))
        if lspace and lspace > 0 and type(temp_doc.setInterlineSpacePercent) == "function" then
            pcall(temp_doc.setInterlineSpacePercent, temp_doc, lspace)
        end
        local emb_css = readOpt("copt_embedded_css")
        if emb_css ~= nil and type(temp_doc.setEmbeddedStyleSheet) == "function" then
            pcall(temp_doc.setEmbeddedStyleSheet, temp_doc, emb_css)
        end
        local emb_fonts = readOpt("copt_embedded_fonts")
        if emb_fonts ~= nil and type(temp_doc.setEmbeddedFonts) == "function" then
            pcall(temp_doc.setEmbeddedFonts, temp_doc, emb_fonts)
        end
        local vmode = readOpt("copt_view_mode")
        if vmode ~= nil and type(temp_doc.setViewMode) == "function" then
            -- creoptions: 0 = "page", 1 = "scroll"
            local mode_val = (vmode == 1 or vmode == "scroll") and "scroll" or "page"
            pcall(temp_doc.setViewMode, temp_doc, mode_val)
        end
        local vpages = tonumber(readOpt("copt_visible_pages"))
        if vpages and vpages > 0 and type(temp_doc.setVisiblePageCount) == "function" then
            pcall(temp_doc.setVisiblePageCount, temp_doc, vpages)
        end
        local render_dpi = tonumber(readOpt("copt_render_dpi"))
        if render_dpi and render_dpi > 0 and type(temp_doc.setRenderDPI) == "function" then
            pcall(temp_doc.setRenderDPI, temp_doc, render_dpi)
        end
        local blk_mode = tonumber(readOpt("copt_block_rendering_mode"))
        if blk_mode == nil and has_ds
                and ds:readSetting("last_xpointer") ~= nil
                and ds:readSetting("docsettings_reset_done") == nil then
            blk_mode = 0
        end
        if blk_mode ~= nil and type(temp_doc.setBlockRenderingFlags) == "function" then
            -- Matches ReaderTypeset BLOCK_RENDERING_FLAGS (0=legacy, 1=flat, 2=book, 3=web)
            local block_flags = {
                [0] = 0x00000000,
                [1] = 0x03030031,
                [2] = 0x03375131,
                [3] = 0x7FFFFFFF,
            }
            local idx = math.max(0, math.min(3, math.floor(blk_mode)))
            pcall(temp_doc.setBlockRenderingFlags, temp_doc, block_flags[idx])
        end
        local fweight = tonumber(readOpt("copt_font_base_weight"))
        if fweight ~= nil and type(temp_doc.setFontBaseWeight) == "function" then
            pcall(temp_doc.setFontBaseWeight, temp_doc, fweight)
        end
        local fhint = readOpt("copt_font_hinting")
        if fhint ~= nil and type(temp_doc.setFontHinting) == "function" then
            pcall(temp_doc.setFontHinting, temp_doc, fhint)
        end
        local fkern = readOpt("copt_font_kerning")
        if fkern ~= nil and type(temp_doc.setFontKerning) == "function" then
            pcall(temp_doc.setFontKerning, temp_doc, fkern)
        end
        if type(temp_doc.setFontFractionalPositioning) == "function" then
            local frac = has_gs and tonumber(G_reader_settings:readSetting("cre_font_fractional_positioning")) or nil
            pcall(temp_doc.setFontFractionalPositioning, temp_doc, frac or 2)
        end
        local wsp = readOpt("copt_word_spacing")
        if type(wsp) == "table" and tonumber(wsp[1]) and tonumber(wsp[2])
                and type(temp_doc.setWordSpacing) == "function" then
            pcall(temp_doc.setWordSpacing, temp_doc, { tonumber(wsp[1]), tonumber(wsp[2]) })
        end
        local wexp = tonumber(readOpt("copt_word_expansion"))
        if wexp ~= nil and type(temp_doc.setWordExpansion) == "function" then
            pcall(temp_doc.setWordExpansion, temp_doc, wexp)
        end
        local cjk_scale = tonumber(readOpt("copt_cjk_width_scaling"))
        if cjk_scale ~= nil and type(temp_doc.setCJKWidthScaling) == "function" then
            pcall(temp_doc.setCJKWidthScaling, temp_doc, cjk_scale)
        end
        if type(temp_doc.setStatusLineProp) == "function" then
            -- creoptions: 0 = header enabled, 1 = disabled (default 1)
            local status_line = tonumber(readOpt("copt_status_line"))
            pcall(temp_doc.setStatusLineProp, temp_doc, status_line ~= nil and status_line or 1)
        end
        local ok_ld, loaded = pcall(temp_doc.loadDocument, temp_doc, true)
        if not (ok_ld and loaded == true) then
            if type(temp_doc.close) == "function" then pcall(temp_doc.close, temp_doc) end
            return nil
        end
        if type(temp_doc.render) == "function" then
            pcall(temp_doc.render, temp_doc)
        end
    end
    if not isDocTocReady(temp_doc) then
        if type(temp_doc.close) == "function" then pcall(temp_doc.close, temp_doc) end
        return nil
    end
    if type(temp_doc.getToc) == "function" then
        local ok_t, t = pcall(temp_doc.getToc, temp_doc)
        local ckey = tocCacheKey(file)
        if ok_t and type(t) == "table" and #t > 0 and ckey then
            toc_cache[ckey] = t
        end
    end
    return temp_doc
end

-- A short, one-line name for a board card, for the "tied to" lines: its
-- text on one line, cut at 60 characters; nil when the card has no text
-- (the export names it by its kind, translated).
local function inkAwayCardLabel(it)
    local t
    if it.kind == "image" and type(it.path) == "string" then
        -- the file name is the stable name of an image card: a caption in
        -- `text` must not hide which image the card actually holds
        t = trim(it.path:match("([^/\\]+)$"))
    end
    if not t then
        t = trim(type(it.text) == "string" and (it.text:gsub("%s+", " ")) or nil)
    end
    if not t then
        return nil
    end
    if #t > 60 then
        local cut = 57
        while cut > 0 do
            local b = t:byte(cut + 1)
            if b and b >= 0x80 and b < 0xC0 then cut = cut - 1 else break end
        end
        t = t:sub(1, cut) .. "…"
    end
    return t
end

-- Board versions this export was written against. Another version is
-- still exported, best effort, with a warning in the log.
local KNOWN_BOARD_VERSIONS = { [1] = true }
-- Upper bounds that keep a huge board from exhausting a reader's memory.
local MAX_BOARD_ITEMS = 5000
local MAX_BOARD_STRINGS = 10000
local BOARD_KINDS = { quote = true, note = true, title = true, ink = true, image = true }
local DEFAULT_NOTE_COLOR = "#ffec80" -- Ink Away default sticky yellow {255, 236, 128}
local DEFAULT_STRING_COLOR = "#c82630" -- Ink Away exact default string red

local function parseBoardColor(c)
    if type(c) ~= "table" then
        return nil
    end
    local r, g, b = tonumber(c[1]), tonumber(c[2]), tonumber(c[3])
    if not r or not g or not b then
        return nil
    end
    r = math.max(0, math.min(255, math.floor(r + 0.5)))
    g = math.max(0, math.min(255, math.floor(g + 0.5)))
    b = math.max(0, math.min(255, math.floor(b + 0.5)))
    return string.format("#%02x%02x%02x", r, g, b)
end

--- Normalize a loaded board table (`kind = "board"`). Unknown fields are
-- ignored, unknown item kinds kept as "unknown", the first item wins over a
-- later one with the same id, strings tying a card to itself or to a
-- missing card are dropped and the same tie given twice is kept once.
-- Returns the board, or nil and an error.
local function normalizeBoard(bd)
    if type(bd) ~= "table" or bd.kind ~= "board" or type(bd.items) ~= "table" then
        return nil, "not a board"
    end
    local binfo = type(bd.book) == "table" and bd.book or {}
    local unit = type(bd.board) == "table" and tonumber(bd.board.u) or 1
    if not unit or unit <= 0 then
        unit = 1
    end
    local board = {
        version = tonumber(bd.v),
        u = unit,
        md5 = (type(binfo.md5) == "string" and binfo.md5 ~= "" and binfo.md5)
            or (type(bd.md5) == "string" and bd.md5 ~= "" and bd.md5) or nil,
        title = trim(binfo.title) or trim(bd.title),
        items = {},
        strings = {},
        warnings = {},
    }
    local function warn(msg)
        board.warnings[#board.warnings + 1] = msg
    end
    if not KNOWN_BOARD_VERSIONS[board.version] then
        warn("unknown board version " .. tostring(bd.v))
    end

    local by_id = {}
    for __, it in ipairs(bd.items) do
        if #board.items >= MAX_BOARD_ITEMS then
            warn("more than " .. MAX_BOARD_ITEMS .. " items, the rest is skipped")
            break
        end
        local id = type(it) == "table" and it.id or nil
        if type(id) == "number" or (type(id) == "string" and id ~= "") then
            if by_id[id] then
                warn("duplicate item id " .. tostring(id))
            else
                local kind = BOARD_KINDS[it.k] and it.k or "unknown"
                local item = {
                    id = id,
                    kind = kind,
                    x = tonumber(it.x), y = tonumber(it.y),
                    w = tonumber(it.w), h = tonumber(it.h),
                    text = type(it.t) == "string" and it.t or nil,
                    path = type(it.path) == "string" and it.path ~= "" and it.path or nil,
                    color = parseBoardColor(it.c) or (kind == "note" and DEFAULT_NOTE_COLOR or nil),
                    ops = type(it.ops) == "table" and it.ops or nil,
                    z = #board.items + 1,
                }
                if type(it.src) == "table" then
                    local src = it.src
                    item.src = {
                        md5 = type(src.md5) == "string" and src.md5 ~= "" and src.md5 or nil,
                        pos0 = type(src.pos0) == "string" and src.pos0 or nil,
                        page = tonumber(src.page) or (type(src.pos0) == "table" and tonumber(src.pos0.page)) or nil,
                        chapter = trim(src.chapter),
                        hl_dt = type(src.hl) == "table" and type(src.hl.dt) == "string" and src.hl.dt or nil,
                    }
                end
                by_id[id] = item
                board.items[#board.items + 1] = item
            end
        end
    end

    local raw_strings = type(bd.board) == "table" and type(bd.board.strings) == "table" and bd.board.strings or {}
    local seen_tie = {}
    for __, st in ipairs(raw_strings) do
        if #board.strings >= MAX_BOARD_STRINGS then
            warn("more than " .. MAX_BOARD_STRINGS .. " strings, the rest is skipped")
            break
        end
        local a = type(st) == "table" and st.a ~= nil and by_id[st.a] or nil
        local b = type(st) == "table" and st.b ~= nil and by_id[st.b] or nil
        if a and b and a ~= b then
            local label = trim(st.t)
            local ka, kb = tostring(a.id), tostring(b.id)
            if ka > kb then ka, kb = kb, ka end
            local key = ka .. "\31" .. kb .. "\31" .. (label or "")
            if not seen_tie[key] then
                seen_tie[key] = true
                board.strings[#board.strings + 1] = {
                    a = a.id, b = b.id, label = label,
                    color = parseBoardColor(st.c) or DEFAULT_STRING_COLOR,
                }
            end
        end
    end
    return board
end

--- Load and normalize an Ink Away board file (`Boards/*.inkaway`).
-- @treturn table|nil board `{ version, md5, title, items, strings, warnings }`
-- @treturn string|nil error when the file is missing or is not a board
function handwritten.loadBoard(path)
    if type(path) == "string" and session_boards then
        local cached = session_boards[path]
        if cached then
            return cached.board, cached.err
        end
    end
    local data, ferr = loadLuaDataFile(path)
    if not data then
        local err_msg = ferr == "file too large" and "board file too large" or "unreadable board"
        if type(path) == "string" and session_boards then
            session_boards[path] = { board = nil, err = err_msg }
        end
        return nil, err_msg
    end
    local board, err = normalizeBoard(data)
    if board then
        for __, w in ipairs(board.warnings) do
            logger.warn("tomedown: Ink Away board", path, w)
        end
    end
    if type(path) == "string" and session_boards then
        session_boards[path] = { board = board, err = err }
    end
    return board, err
end

-- Order of the cards that may show a string: the card that comes first
-- (passage, then title, then sticky note; the lower id on a draw) owns
-- the string and is the only one that shows it.
local TIE_RANK = { quote = 1, title = 2, note = 3, image = 4 }
local function ownsTie(a, b)
    local ra, rb = TIE_RANK[a.kind] or 9, TIE_RANK[b.kind] or 9
    if ra ~= rb then
        return ra < rb
    end
    if type(a.id) == "number" and type(b.id) == "number" then
        return a.id < b.id
    end
    return tostring(a.id) < tostring(b.id)
end

local function cardHasInk(it)
    for __, op in ipairs(it.ops or {}) do
        if type(op) == "table" and not op.hidden and op.kind ~= "text"
                and op.kind ~= "erase" and op.kind ~= "smudge" and op.kind ~= "link" then
            return true
        end
    end
    return false
end

--- Export a normalized Ink Away board (see normalizeBoard) as entries.
-- A passage card becomes a quote entry (its typed words as the note), the ink
-- written on it a drawing right after it; sticky notes and titles become
-- note entries; every loose stroke on the board is gathered in one drawing.
-- Sticky notes, titles and loose ink belong to the book the board was made
-- for (its md5); a book that only pins passages on it gets its passages.
-- A string between two cards exported here is given once, as `board_ties`
-- on the card that owns it (ownsTie).
-- A passage that is already one of the book's highlights is not repeated
-- (only what was added on its card is exported).
-- ctx = { book_md5, raw, document, datetime, emit(entry, strokes), uniqueId(base) }
local function collectInkAwayBoard(board, ctx)
    local by_id = {}
    for __, it in ipairs(board.items) do
        by_id[it.id] = it
    end

    local hl_dt, hl_pos = {}, {}
    for __, r in ipairs(type(ctx.raw) == "table" and ctx.raw or {}) do
        if type(r) == "table" and not r.deleted and r.drawer then
            if type(r.datetime) == "string" then hl_dt[r.datetime] = r end
            if type(r.pos0) == "string" then hl_pos[r.pos0] = r end
        end
    end

    local owns_free = not (ctx.book_md5 and board.md5 and ctx.book_md5 ~= board.md5)
    local function ofThisBook(it)
        local item_md5 = (it.src and it.src.md5) or board.md5
        return not (ctx.book_md5 and item_md5 and item_md5 ~= ctx.book_md5)
    end
    local exported = {}
    local image_resolved = {}
    local image_count = 0
    for __, it in ipairs(board.items) do
        if it.kind == "quote" then
            exported[it.id] = ofThisBook(it)
        elseif it.kind == "note" or it.kind == "title" then
            exported[it.id] = owns_free
        elseif it.kind == "image" and owns_free then
            local resolved = it.path and resolveInkAwayNotebookPath(it.path) or nil
            if resolved then
                image_resolved[it.id] = resolved
                exported[it.id] = true
            else
                image_count = image_count + 1
            end
        end
    end
    local board_images = image_count > 0 and image_count or nil

    local ties, tie_ids = {}, {}
    for __, st in ipairs(board.strings) do
        local a, b = by_id[st.a], by_id[st.b]
        tie_ids[a.id] = tie_ids[a.id] or {}
        tie_ids[a.id][#tie_ids[a.id] + 1] = b.id
        tie_ids[b.id] = tie_ids[b.id] or {}
        tie_ids[b.id][#tie_ids[b.id] + 1] = a.id
        if exported[a.id] and exported[b.id] then
            local from, to = a, b
            if ownsTie(b, a) then from, to = b, a end
            ties[from.id] = ties[from.id] or {}
            ties[from.id][#ties[from.id] + 1] = {
                from = from.id, to = to.id, label = st.label,
                from_text = inkAwayCardLabel(from), to_text = inkAwayCardLabel(to),
                from_kind = from.kind, to_kind = to.kind,
                to_handwritten = cardHasInk(to) or nil,
            }
        end
    end

    local card_loc = {}
    for __, it in ipairs(board.items) do
        if it.kind == "quote" and exported[it.id] then
            local src = it.src or {}
            local pos0 = src.pos0
            local matched_hl = (src.hl_dt and hl_dt[src.hl_dt]) or (pos0 and hl_pos[pos0]) or nil
            local pageno = src.page
                or (matched_hl and (tonumber(matched_hl.pageno) or (type(matched_hl.page) == "number" and matched_hl.page)))
                or 0
            if pageno == 0 and pos0 and isDocTocReady(ctx.document) and type(ctx.document.getPageFromXPointer) == "function" then
                local ok_p, rp = pcall(ctx.document.getPageFromXPointer, ctx.document, pos0)
                if ok_p and tonumber(rp) and tonumber(rp) > 0 then
                    pageno = tonumber(rp)
                end
            end
            local chapter = src.chapter or (matched_hl and trim(matched_hl.chapter)) or nil
            card_loc[it.id] = { pageno = pageno, pos0 = pos0, chapter = chapter }
        end
    end

    local function handleCard(it)
        local kind = it.kind
        if not exported[it.id] then
            return -- a passage of another book, or a free card of another book's board
        end
        local src = it.src or {}
        local strokes, texts = {}, {}
        for __, op in ipairs(it.ops or {}) do
            inkAwayAppendOp(strokes, texts, op, 0, 0, it.w, it.h)
        end
        local notes = {}
        if kind ~= "quote" then
            local typed = trim(it.text)
            if typed then notes[#notes + 1] = typed end
        end
        for __, txt in ipairs(texts) do notes[#notes + 1] = txt end
        local note = #notes > 0 and table.concat(notes, "\n") or nil
        local card_ties = ties[it.id]

        local pos0 = src.pos0
        local matched_hl = (src.hl_dt and hl_dt[src.hl_dt]) or (pos0 and hl_pos[pos0]) or nil
        local loc = card_loc[it.id]
        local pageno = loc and loc.pageno or 0
        local chapter = loc and loc.chapter or nil
        if not loc and kind ~= "quote" then
            local common_chap, mixed, first_loc = nil, false, nil
            for __, tid in ipairs(tie_ids[it.id] or {}) do
                local tl = card_loc[tid]
                if tl and (tl.chapter or (tl.pageno and tl.pageno > 0)) then
                    if not first_loc then
                        first_loc = tl
                    end
                    if tl.chapter then
                        if not common_chap then
                            common_chap = tl.chapter
                        elseif common_chap ~= tl.chapter then
                            mixed = true
                        end
                    end
                end
            end
            if first_loc and not mixed then
                pageno = first_loc.pageno or 0
                pos0 = first_loc.pos0
                chapter = common_chap
            end
        end
        local function base(id_base)
            return {
                pageno = pageno,
                pos0 = pos0,
                chapter = chapter,
                datetime = ctx.datetime,
                drawing_id = ctx.uniqueId(id_base .. tostring(it.id)),
                board = true,
                board_item_id = it.id,
                board_kind = kind,
                board_title = board.title,
                board_images = board_images,
                board_order = it.z,
            }
        end

        local quote = kind == "quote" and trim(it.text) or nil
        local is_dup = matched_hl ~= nil
        if quote and not is_dup then
            local e = base("board-q")
            e.quote, e.note, e.board_ties = quote, note, card_ties
            ctx.emit(e, nil)
            if #strokes > 0 then
                ctx.emit(base("board-"), strokes)
            end
        elseif is_dup then
            local e = base("board-")
            e.note, e.board_ties = note, card_ties
            e.merge_hl_dt = src.hl_dt or (matched_hl and matched_hl.datetime) or nil
            e.merge_hl_pos = pos0
            e.merge_quote = trim(matched_hl.text) or quote
            e.board_dup_only = (note == nil and card_ties == nil and #strokes == 0) or nil
            ctx.emit(e, nil)
            if #strokes > 0 then
                ctx.emit(base("board-"), strokes)
            end
        elseif note or card_ties or #strokes > 0 then
            local e = base("board-")
            e.note, e.board_ties = note, card_ties
            ctx.emit(e, #strokes > 0 and strokes or nil)
        end
    end

    local ink_entries = {}
    for __, it in ipairs(board.items) do
        if it.kind == "ink" then
            if owns_free then
                local item_strokes = {}
                for ___, op in ipairs(it.ops or {}) do
                    inkAwayAppendOp(item_strokes, {}, op, it.x or 0, it.y or 0, nil, nil)
                end
                if #item_strokes > 0 then
                    ink_entries[#ink_entries + 1] = { id = it.id, z = it.z, strokes = item_strokes }
                end
            end
        elseif it.kind == "image" then
            local resolved = image_resolved[it.id]
            if resolved then
                local ext = resolved:lower():match("%.([%w]+)$") or "png"
                ctx.emit({
                    drawing_id = ctx.uniqueId("board-img-" .. tostring(it.id)),
                    datetime = ctx.datetime,
                    board = true,
                    board_item_id = it.id,
                    board_kind = "image",
                    board_title = board.title,
                    board_images = board_images,
                    board_order = it.z,
                    board_ties = ties[it.id],
                    board_label = inkAwayCardLabel(it),
                }, nil, { path = resolved, ext = ext })
            end
        elseif it.kind == "quote" or it.kind == "note" or it.kind == "title" then
            handleCard(it)
        end
    end
    for __, ie in ipairs(ink_entries) do
        local did = #ink_entries == 1 and "board-ink" or ("board-ink-" .. tostring(ie.id))
        ctx.emit({
            drawing_id = ctx.uniqueId(did),
            datetime = ctx.datetime,
            board = true,
            board_item_id = ie.id,
            board_kind = "ink",
            board_title = board.title,
            board_images = board_images,
            board_order = ie.z,
        }, ie.strokes)
    end
end

local function collectInkAway(file, ds, sdr_dir, raw, document, addEntry)
    local data, ink_path = loadInkAwaySidecar(sdr_dir)
    if not data then
        return
    end
    local ink_attr = ink_path and lfs.attributes(ink_path) or nil
    local mtime = (type(ink_attr) == "table" and ink_attr.modification) or 0
    local ink_size = (type(ink_attr) == "table" and ink_attr.size) or 0
    local fallback_dt = (mtime and mtime > 0) and os.date("%Y-%m-%d %H:%M:%S", mtime) or nil

    local nb_path = resolveInkAwayNotebookPath(data.notes)
    local nb_attr = nb_path and lfs.attributes(nb_path) or nil
    local nb_mtime = (type(nb_attr) == "table" and nb_attr.modification) or 0
    local nb_size = (type(nb_attr) == "table" and nb_attr.size) or 0

    -- The book's board (`data.board`, a file of the library's "Boards" folder)
    local bd_path = resolveInkAwayNotebookPath(data.board, "Boards")
    local bd_attr = bd_path and lfs.attributes(bd_path) or nil
    local bd_mtime = (type(bd_attr) == "table" and bd_attr.modification) or 0
    local bd_size = (type(bd_attr) == "table" and bd_attr.size) or 0

    local has_reflow_items = false
    local items = type(data.items) == "table" and data.items or {}
    for __, item in ipairs(items) do
        local a = type(item) == "table" and item.a or nil
        if type(a) == "table" and (type(a.xp0) == "string" or type(a.pxp) == "string") then
            has_reflow_items = true
            break
        end
    end

    -- a board passage is matched against the book's highlights, so with a
    -- board the highlights are part of the key too
    local hl_sig = ""
    if bd_path and type(raw) == "table" then
        local parts = {}
        for __, r in ipairs(raw) do
            if type(r) == "table" and not r.deleted and r.drawer then
                parts[#parts + 1] = string.format("%s\30%s\30%s\30%s\30%s", tostring(r.datetime), tostring(r.pos0),
                    tostring(r.pageno or r.page), tostring(r.chapter), tostring(r.text))
            end
        end
        hl_sig = md5(table.concat(parts, "\31"))
    end
    local cache_key = (document == nil and ink_path)
        and string.format("%s\31%s\31%s\31%s\31%s\31%s\31%s\31%s\31%s", tostring(ink_path), tostring(mtime),
            tostring(ink_size), tostring(nb_mtime), tostring(nb_size), tostring(bd_path), tostring(bd_mtime),
            tostring(bd_size), hl_sig)
        or nil
    if cache_key and ink_path then
        local slot = inkaway_cache[ink_path]
        if type(slot) == "table" and slot.key == cache_key and type(slot.entries) == "table" then
            for __, cached in ipairs(slot.entries) do
                addEntry(cached.entry, cached.img_file, cached.strokes)
            end
            return
        end
    end

    local nb = nb_path and loadLuaDataFile(nb_path) or nil

    local work_doc = isDocTocReady(document) and document or nil
    local owns_doc = false
    if not work_doc and document == nil and has_reflow_items then
        work_doc = openRenderedReflowDoc(file, ds)
        owns_doc = work_doc ~= nil
    end

    local screen_w, screen_h = detectScreenSize(work_doc, nb)
    local has_box_api = work_doc ~= nil and type(work_doc.getScreenBoxesFromPositions) == "function"
    local doc_page_count
    if work_doc and type(work_doc.getPageCount) == "function" then
        local ok_pc, pc = pcall(work_doc.getPageCount, work_doc)
        if ok_pc and type(pc) == "number" and pc > 0 then
            doc_page_count = pc
        end
    end

    local saved_page, saved_xp
    if has_box_api and not owns_doc then
        if work_doc._view_mode == work_doc.SCROLL_VIEW_MODE and type(work_doc.getXPointer) == "function" then
            local ok_x, xp = pcall(work_doc.getXPointer, work_doc)
            if ok_x and type(xp) == "string" then saved_xp = xp end
        elseif type(work_doc.getCurrentPage) == "function" then
            local ok_cp, cp = pcall(work_doc.getCurrentPage, work_doc, true)
            if ok_cp and tonumber(cp) then saved_page = tonumber(cp) end
        end
    end

    -- First pass: resolve pageno & bucket for each item
    local raw_items = {}
    local pages_to_visit = {}
    local offline_blocks = {}
    for idx, item in ipairs(items) do
        if type(item) == "table" and type(item.op) == "table" and type(item.a) == "table" then
            local a = item.a
            local pos0
            if type(a.pxp) == "string" then
                pos0 = a.pxp
            elseif type(a.xp0) == "string" then
                pos0 = ((tonumber(a.seg) or 1) > 1 and type(a.xp1) == "string") and a.xp1 or a.xp0
            end
            local pageno = tonumber(a.page) or tonumber(a.pg) or 0
            if pageno == 0 and pos0 and work_doc and type(work_doc.getPageFromXPointer) == "function" then
                local ok_p, rp = pcall(work_doc.getPageFromXPointer, work_doc, pos0)
                if ok_p and tonumber(rp) and tonumber(rp) > 0 then
                    pageno = tonumber(rp)
                end
            end
            if has_box_api and pageno > 0 and (a.xp0 or a.pxp) then
                pages_to_visit[pageno] = pages_to_visit[pageno] or {}
                local list = pages_to_visit[pageno]
                list[#list + 1] = #raw_items + 1
            end
            local off_blk
            if not (has_box_api and pageno > 0) and pos0 then
                local pb = parseXpBlock(pos0)
                if pb then
                    local matched_b
                    for __, ob in ipairs(offline_blocks) do
                        if ob.parent == pb.parent
                                and pb.bidx >= ob.min_bidx - 1
                                and pb.bidx <= ob.max_bidx + 1 then
                            matched_b = ob
                            if pb.bidx < ob.min_bidx then ob.min_bidx = pb.bidx end
                            if pb.bidx > ob.max_bidx then ob.max_bidx = pb.bidx end
                            break
                        end
                    end
                    if not matched_b then
                        matched_b = {
                            id = "offblk:" .. tostring(#offline_blocks + 1),
                            parent = pb.parent,
                            base_bidx = pb.bidx,
                            base_line = math.floor(pb.char_ofs / 72),
                            min_bidx = pb.bidx,
                            max_bidx = pb.bidx,
                        }
                        offline_blocks[#offline_blocks + 1] = matched_b
                    end
                    off_blk = { grp = matched_b, pb = pb }
                end
            end
            raw_items[#raw_items + 1] = {
                idx = idx,
                item = item,
                a = a,
                pos0 = pos0,
                pageno = pageno,
                off_blk = off_blk,
            }
        end
    end

    -- Visit each active reflowable page once to read exact word boxes
    if has_box_api then
        local sorted_pages = {}
        for p in pairs(pages_to_visit) do sorted_pages[#sorted_pages + 1] = p end
        table.sort(sorted_pages)
        for __, p in ipairs(sorted_pages) do
            if type(work_doc.gotoPage) == "function" then
                pcall(work_doc.gotoPage, work_doc, p)
            end
            for ___, r_idx in ipairs(pages_to_visit[p]) do
                local ri = raw_items[r_idx]
                local a = ri.a
                if type(a.xp0) == "string" then
                    local ok_b, boxes = pcall(work_doc.getScreenBoxesFromPositions,
                        work_doc, a.xp0, a.xp1 or a.xp0, true)
                    if ok_b and type(boxes) == "table" and #boxes > 0 then
                        ri.box = boxes[math.min(tonumber(a.seg) or 1, #boxes)]
                    end
                end
            end
        end
        if not owns_doc then
            if saved_xp and type(work_doc.gotoXPointer) == "function" then
                pcall(work_doc.gotoXPointer, work_doc, saved_xp)
            elseif saved_page and type(work_doc.gotoPage) == "function" then
                pcall(work_doc.gotoPage, work_doc, saved_page, true)
            end
        end
    end

    if owns_doc and work_doc and type(work_doc.close) == "function" then
        pcall(work_doc.close, work_doc)
    end

    -- Second pass: place each item into its page/anchor bucket
    local bucket_order, buckets = {}, {}
    local function getBucket(bkey)
        local b = buckets[bkey]
        if not b then
            b = { key = bkey, pieces = {} }
            buckets[bkey] = b
            bucket_order[#bucket_order + 1] = b
        end
        return b
    end

    for __, ri in ipairs(raw_items) do
        local a = ri.a
        local bkey
        local ox, oy, is_fixed, id_prefix, snippet_src = 0, 0, false, nil, nil
        if type(a.page) == "number" then
            bkey = "page:" .. tostring(a.page)
            ox = tonumber(a.x) or 0
            oy = tonumber(a.y) or 0
            is_fixed = true
            if a.page >= 1 and (not doc_page_count or a.page <= doc_page_count) then
                snippet_src = { kind = "paged", page = math.floor(a.page) }
            end
        elseif type(a.pg) == "number" then
            bkey = "pg:" .. tostring(a.pg)
            ox = (tonumber(a.fx) or 0) * screen_w
            oy = (tonumber(a.fy) or 0) * screen_h
            id_prefix = "pg" .. tostring(a.pg)
            if a.pg >= 1 and (not doc_page_count or a.pg <= doc_page_count) then
                snippet_src = { kind = "cre", page = math.floor(a.pg), sw = screen_w, sh = screen_h }
            end
        elseif a.room and not a.xp0 then
            bkey = "room:" .. tostring(a.room)
            ox = tonumber(a.rx) or 0
            oy = tonumber(a.ry) or 0
            id_prefix = "room-" .. tostring(a.room)
        elseif ri.box then
            bkey = "epub_page:" .. tostring(ri.pageno)
            local box = ri.box
            if tonumber(a.mr) then
                ox = screen_w - tonumber(a.mr)
            elseif tonumber(a.ml) then
                ox = tonumber(a.ml)
            else
                ox = (tonumber(box.x) or 0) + (tonumber(a.dx) or tonumber(a.rx) or 0)
            end
            local bh = tonumber(box.h) or 24
            if tonumber(a.dyb) then
                oy = (tonumber(box.y) or 0) + bh + tonumber(a.dyb)
            else
                oy = (tonumber(box.y) or 0) + (tonumber(a.dy) or tonumber(a.ry) or 0)
            end
            if ri.pageno >= 1 and (not doc_page_count or ri.pageno <= doc_page_count) then
                snippet_src = { kind = "cre", page = math.floor(ri.pageno), sw = screen_w, sh = screen_h }
            end
        elseif type(a.pxp) == "string" and ri.pageno > 0 and has_box_api then
            bkey = "epub_page:" .. tostring(ri.pageno)
            ox = tonumber(a.dx) or 0
            oy = tonumber(a.dy) or 0
            if ri.pageno >= 1 and (not doc_page_count or ri.pageno <= doc_page_count) then
                snippet_src = { kind = "cre", page = math.floor(ri.pageno), sw = screen_w, sh = screen_h }
            end
        elseif ri.off_blk then
            local grp, pb = ri.off_blk.grp, ri.off_blk.pb
            bkey = grp.id
            local eff_w = math.max(screen_w, 1000)
            local col = pb.char_ofs % 72
            local line = math.floor(pb.char_ofs / 72)
            local est_x = 80 + col * 9.5
            local est_y
            if pb.bidx == grp.base_bidx then
                est_y = 200 + (line - grp.base_line) * 28
            elseif pb.bidx > grp.base_bidx then
                est_y = 200 + (pb.bidx - grp.base_bidx) * 28 + line * 28
            else
                est_y = 200 + (pb.bidx - grp.base_bidx) * 34 - (pb.is_heading and 38 or 0)
            end
            if tonumber(a.mr) then
                ox = eff_w - tonumber(a.mr)
            elseif tonumber(a.ml) then
                ox = tonumber(a.ml)
            else
                ox = est_x + (tonumber(a.dx) or tonumber(a.rx) or 0)
            end
            if tonumber(a.dyb) then
                oy = est_y + 26 + tonumber(a.dyb)
            else
                oy = est_y + (tonumber(a.dy) or tonumber(a.ry) or 0)
            end
        else
            bkey = "idx:" .. tostring(ri.idx)
        end

        local p_strokes, p_texts = {}, {}
        inkAwayAppendOp(p_strokes, p_texts, ri.item.op, ox, oy, nil, nil)
        if #p_strokes > 0 or #p_texts > 0 then
            local min_y, max_y = strokeListBoundsY(p_strokes)
            if not min_y then
                min_y = (tonumber(ri.item.op.y) or 0) + oy
                max_y = min_y + (tonumber(ri.item.op.h or ri.item.op.size) or 24)
            end
            local b = getBucket(bkey)
            b.pieces[#b.pieces + 1] = {
                pageno = ri.pageno,
                pos0 = ri.pos0,
                is_fixed = is_fixed,
                id_prefix = id_prefix,
                snippet_src = snippet_src,
                min_y = min_y,
                max_y = max_y,
                strokes = p_strokes,
                texts = p_texts,
            }
        end
    end

    local collected_for_cache = cache_key and {} or nil
    local function emitEntry(entry, strokes)
        if collected_for_cache then
            collected_for_cache[#collected_for_cache + 1] = { entry = entry, strokes = strokes }
        end
        addEntry(entry, nil, strokes)
    end

    local used_custom_ids = {}
    local function uniqueCustomId(base_id)
        if not base_id then
            return nil
        end
        if not used_custom_ids[base_id] then
            used_custom_ids[base_id] = 1
            return base_id
        end
        used_custom_ids[base_id] = used_custom_ids[base_id] + 1
        return base_id .. "-" .. tostring(used_custom_ids[base_id])
    end

    for __, b in ipairs(bucket_order) do
        for ___, cl in ipairs(clusterPlacedPieces(b.pieces)) do
            if #cl.strokes > 0 or #cl.texts > 0 then
                local custom_id = nil
                if not cl.is_fixed then
                    if cl.id_prefix then
                        custom_id = uniqueCustomId(cl.id_prefix)
                    elseif cl.pos0 then
                        custom_id = uniqueCustomId("ink-" .. tostring(adler32Hex(cl.pos0) or "1"))
                    end
                end
                local note = #cl.texts > 0 and table.concat(cl.texts, "\n") or nil
                emitEntry({
                    pageno = cl.pageno,
                    pos0 = cl.pos0,
                    drawing_id = custom_id,
                    snippet_src = cl.snippet_src,
                    datetime = fallback_dt,
                    note = note,
                }, #cl.strokes > 0 and cl.strokes or nil)
            end
        end
    end

    -- Linked `.inkaway` book notebook (`data.notes`: chapter pages + highlight handwritten notes)
    if nb then
        local pages = type(nb.pages) == "table" and nb.pages
            or (type(nb.ops) == "table" and { { ops = nb.ops } })
        if type(pages) == "table" then
            local nb_dt = (nb_mtime and nb_mtime > 0) and os.date("%Y-%m-%d %H:%M:%S", nb_mtime) or fallback_dt
            local nb_w, nb_h = tonumber(nb.w), tonumber(nb.h)
            local hl_by_dt, hl_by_pos = {}, {}
            if type(raw) == "table" then
                for __, r in ipairs(raw) do
                    if type(r) == "table" and not r.deleted then
                        if type(r.datetime) == "string" then
                            hl_by_dt[r.datetime] = r
                        end
                        if type(r.pos0) == "string" then
                            hl_by_pos[r.pos0] = r
                        end
                    end
                end
            end
            local prev_chap, prev_toc = nil, nil
            for pg_idx, pg in ipairs(pages) do
                if type(pg) == "table" and type(pg.ops) == "table" then
                    local tag = type(pg.book) == "table" and pg.book or nil
                    local hl_tag = tag and type(tag.hl) == "table" and tag.hl or nil
                    local explicit_title = not hl_tag and trim(pg.title) or nil
                    local explicit_toc = not hl_tag and tag and tonumber(tag.toc) or nil
                    if explicit_title then prev_chap = explicit_title end
                    if explicit_toc then prev_toc = explicit_toc end

                    local strokes, texts = {}, {}
                    for ___, op in ipairs(pg.ops) do
                        inkAwayAppendOp(strokes, texts, op, 0, 0, nb_w, nb_h)
                    end
                    if #strokes > 0 or #texts > 0 then
                        local matched_hl = hl_tag and ((hl_tag.dt and hl_by_dt[hl_tag.dt])
                            or (hl_tag.pos0 and hl_by_pos[hl_tag.pos0])) or nil
                        local pos0 = (matched_hl and matched_hl.pos0)
                            or (hl_tag and type(hl_tag.pos0) == "string" and hl_tag.pos0) or nil
                        local pageno = matched_hl and (tonumber(matched_hl.pageno)
                            or (type(matched_hl.page) == "number" and matched_hl.page)) or 0
                        if pageno == 0 and pos0 and isDocTocReady(document) and type(document.getPageFromXPointer) == "function" then
                            local ok_p, rp = pcall(document.getPageFromXPointer, document, pos0)
                            if ok_p and tonumber(rp) and tonumber(rp) > 0 then
                                pageno = tonumber(rp)
                            end
                        end
                        local is_continuation = (not tag and not explicit_title)
                        local chapter = (matched_hl and trim(matched_hl.chapter))
                            or explicit_title
                            or (is_continuation and prev_chap)
                            or nil
                        local toc_idx = explicit_toc or (is_continuation and prev_toc) or nil
                        local dt = (matched_hl and (matched_hl.datetime_updated or matched_hl.datetime))
                            or (hl_tag and type(hl_tag.dt) == "string" and hl_tag.dt)
                            or nb_dt
                        local nb_id = uniqueCustomId("nb-" .. tostring(pg.id or pg_idx))
                        local note = #texts > 0 and table.concat(texts, "\n") or nil
                        emitEntry({
                            pageno = pageno,
                            pos0 = pos0,
                            drawing_id = nb_id,
                            chapter = chapter,
                            toc_index = toc_idx,
                            datetime = dt,
                            note = note,
                        }, #strokes > 0 and strokes or nil)
                    end
                end
            end
        end
    end

    -- The book's board: passages, sticky notes, titles and the ink on them
    if bd_path then
        local bd, bd_err = handwritten.loadBoard(bd_path)
        if not bd then
            logger.warn("tomedown: Ink Away board unreadable", bd_path, bd_err)
        else
            local bd_dt = (bd_mtime and bd_mtime > 0) and os.date("%Y-%m-%d %H:%M:%S", bd_mtime) or fallback_dt
            -- a board this export cannot read is skipped whole, never half
            -- written, and never stops the book's export
            local pending = {}
            local ok, err = pcall(collectInkAwayBoard, bd, {
                book_md5 = ds and type(ds.readSetting) == "function" and ds:readSetting("partial_md5_checksum") or nil,
                raw = raw,
                document = document,
                datetime = bd_dt,
                emit = function(entry, strokes, img_file) pending[#pending + 1] = { entry, strokes, img_file } end,
                uniqueId = uniqueCustomId,
            })
            if ok then
                for __, p in ipairs(pending) do
                    if p[3] then
                        if collected_for_cache then
                            collected_for_cache[#collected_for_cache + 1] = { entry = p[1], img_file = p[3] }
                        end
                        addEntry(p[1], p[3], nil)
                    else
                        emitEntry(p[1], p[2])
                    end
                end
            else
                logger.warn("tomedown: Ink Away board skipped", bd_path, err)
            end
        end
    end

    if cache_key and ink_path and collected_for_cache then
        if inkaway_cache[ink_path] == nil then
            if #inkaway_cache_order >= MAX_INKAWAY_CACHE_BOOKS then
                local oldest = table.remove(inkaway_cache_order, 1)
                if oldest then
                    inkaway_cache[oldest] = nil
                end
            end
            inkaway_cache_order[#inkaway_cache_order + 1] = ink_path
        end
        inkaway_cache[ink_path] = { key = cache_key, entries = collected_for_cache }
    end
end

local function cleanTocTitle(title)
    if type(title) ~= "string" then
        return nil
    end
    return trim(title:gsub("\13", ""))
end

local function lookupChapterInTocList(toc_list, pageno)
    local p = tonumber(pageno)
    if type(toc_list) ~= "table" or #toc_list == 0 or not p or p <= 0 then
        return nil
    end
    local prev_idx = nil
    for i, entry in ipairs(toc_list) do
        local ep = type(entry) == "table" and tonumber(entry.page) or nil
        if ep then
            if ep == p then
                prev_idx = i
                break
            elseif ep > p then
                break
            end
            prev_idx = i
        end
    end
    if prev_idx and toc_list[prev_idx] then
        return cleanTocTitle(toc_list[prev_idx].title)
    end
    return nil
end

local function lookupChapterByXPointer(toc_list, pos0)
    if type(toc_list) ~= "table" or #toc_list == 0 or type(pos0) ~= "string" or pos0 == "" then
        return nil
    end
    local target_tok = xpTokens(pos0)
    local target_frag = tonumber(pos0:match("DocFragment%[(%d+)%]"))
    local prev_idx = nil
    local first_same_frag = nil
    local matched_same_frag = false
    for i, entry in ipairs(toc_list) do
        local xp = type(entry) == "table" and entry.xpointer or nil
        if type(xp) == "string" and xp ~= "" then
            local efrag = tonumber(xp:match("DocFragment%[(%d+)%]"))
            if target_frag and efrag then
                if efrag > target_frag then
                    break
                elseif efrag < target_frag then
                    prev_idx = i
                else
                    first_same_frag = first_same_frag or i
                    if xpCompare(xpTokens(xp), target_tok) <= 0 then
                        prev_idx = i
                        matched_same_frag = true
                    end
                end
            else
                if xpCompare(xpTokens(xp), target_tok) <= 0 then
                    prev_idx = i
                end
            end
        end
    end
    if target_frag and first_same_frag and not matched_same_frag then
        prev_idx = first_same_frag
    end
    if prev_idx and toc_list[prev_idx] then
        return cleanTocTitle(toc_list[prev_idx].title)
    end
    return nil
end

local function hasSidecarHandwrittenFiles(file)
    local sdr = handwritten.getSidecarDir(file)
    if not sdr then
        return false
    end
    if lfs.attributes(sdr .. "/inkaway.lua", "mode") == "file"
            or lfs.attributes(sdr .. "/inkaway.lua.old", "mode") == "file"
            or lfs.attributes(sdr .. "/pencil", "mode") == "directory"
            or lfs.attributes(sdr .. "/drawings", "mode") == "directory"
            or lfs.attributes(sdr .. "/stylus", "mode") == "directory" then
        return true
    end
    return #scanSdrDrawings(sdr) > 0
end

--- Cache a live book's Table of Contents in memory while its ReaderUI document
-- is still open and rendered, so delayed close-exports (`onCloseDocument`) or
-- FileManager batch exports can resolve EPUB xpointer chapters without ever
-- opening an unrendered `CreDocument` offscreen.
function handwritten.cacheBookToc(file, document, toc_module, opts)
    local key = tocCacheKey(file)
    if not key then
        return nil
    end
    if type(toc_module) == "table" and type(toc_module.toc) == "table" and #toc_module.toc > 0 then
        toc_cache[key] = toc_module.toc
        return toc_module.toc
    end
    if opts and opts.only_if_needed and not hasSidecarHandwrittenFiles(file) then
        return nil
    end
    local doc_ready = (document == nil) or isDocTocReady(document)
    if not doc_ready then
        return nil
    end
    if type(toc_module) == "table" and type(toc_module.fillToc) == "function" then
        pcall(toc_module.fillToc, toc_module)
        if type(toc_module.toc) == "table" and #toc_module.toc > 0 then
            toc_cache[key] = toc_module.toc
            return toc_module.toc
        end
    end
    if isDocTocReady(document) and type(document.getToc) == "function" then
        local ok_t, t = pcall(document.getToc, document)
        if ok_t and type(t) == "table" and #t > 0 then
            toc_cache[key] = t
            return t
        end
    end
    return nil
end

local function loadBookTocList(file, ds, document, toc_module)
    local cache_key = tocCacheKey(file)
    local toc_ready = (document == nil) or isDocTocReady(document)
    if toc_ready and type(toc_module) == "table" then
        if type(toc_module.fillToc) == "function" and type(toc_module.toc) ~= "table" then
            pcall(toc_module.fillToc, toc_module)
        end
        if type(toc_module.toc) == "table" and #toc_module.toc > 0 then
            if cache_key then
                toc_cache[cache_key] = toc_module.toc
            end
            return toc_module.toc
        end
    end
    if ds and type(ds.readSetting) == "function" then
        if ds:readSetting("handmade_toc_enabled") == true then
            local hm = ds:readSetting("handmade_toc")
            if type(hm) == "table" and #hm > 0 then
                return hm
            end
        end
    end
    if isDocTocReady(document) and type(document.getToc) == "function" then
        local ok_t, t = pcall(document.getToc, document)
        if ok_t and type(t) == "table" and #t > 0 then
            if cache_key then
                toc_cache[cache_key] = t
            end
            return t
        end
    end
    if cache_key and toc_cache[cache_key] ~= nil then
        return toc_cache[cache_key] or nil
    end
    if type(file) == "string" and file ~= "" and lfs.attributes(file, "mode") == "file" then
        local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
        if ok_dr and DocumentRegistry and type(DocumentRegistry.openDocument) == "function" then
            local can_open_offscreen = true
            if type(DocumentRegistry.getProvider) == "function" then
                local ok_prov, prov = pcall(DocumentRegistry.getProvider, DocumentRegistry, file)
                if not ok_prov or type(prov) ~= "table"
                        or prov.loadDocument ~= nil
                        or (type(prov.info) == "table" and prov.info.has_pages == false) then
                    can_open_offscreen = false
                end
            end
            if can_open_offscreen then
                local ok_doc, temp_doc = pcall(DocumentRegistry.openDocument, DocumentRegistry, file)
                if ok_doc and temp_doc then
                    local ok_t, t = nil, nil
                    if isDocTocReady(temp_doc) and type(temp_doc.getToc) == "function" then
                        ok_t, t = pcall(temp_doc.getToc, temp_doc)
                    end
                    if type(temp_doc.close) == "function" then
                        pcall(temp_doc.close, temp_doc)
                    end
                    if ok_t and type(t) == "table" then
                        if cache_key then
                            toc_cache[cache_key] = (#t > 0) and t or false
                        end
                        if #t > 0 then
                            return t
                        end
                    end
                end
            end
        end
    end
    return nil
end

--- Collect all handwritten/stylus annotations for `file`.
-- @string file book file path
-- @tparam table|nil ds DocSettings instance
-- @tparam table|nil raw raw `annotations` table from DocSettings
-- @tparam table|nil document open KOReader document instance (optional, for xpointer page/TOC lookup)
-- @tparam table|nil toc_module open KOReader ReaderToc instance (`ui.toc`, optional)
-- @treturn table list of raw handwritten descriptors
function handwritten.collect(file, ds, raw, document, toc_module)
    local out = {}
    if not file and not ds and not raw then
        return out
    end
    local sdr_dir = handwritten.getSidecarDir(file)
    local sdr_files = scanSdrDrawings(sdr_dir)
    local used_files = {}
    local seq_by_page = {}

    local function nextDrawingId(pageno)
        local p = tonumber(pageno) or 0
        seq_by_page[p] = (seq_by_page[p] or 0) + 1
        if p > 0 then
            return string.format("p%d-%d", p, seq_by_page[p])
        end
        return string.format("note-%d", seq_by_page[p])
    end

    local function findSdrFileForPage(pageno)
        local p = tonumber(pageno)
        for __, f in ipairs(sdr_files) do
            if not used_files[f.path] and p and f.page == p then
                used_files[f.path] = true
                return f
            end
        end
        return nil
    end

    local function addEntry(item, img_file, strokes)
        local pageno = tonumber(item.pageno)
            or (type(item.page) == "number" and item.page)
            or (img_file and img_file.page)
            or 0
        if pageno == 0 and type(item.text) == "string" then
            pageno = tonumber(item.text:match("page%s+(%d+)")) or 0
        end
        if pageno == 0 and type(item.note) == "string" then
            pageno = tonumber(item.note:match("page%s+(%d+)")) or 0
        end
        local datetime = item.datetime_updated or item.datetime
        if not datetime and img_file and img_file.mtime and img_file.mtime > 0 then
            datetime = os.date("%Y-%m-%d %H:%M:%S", img_file.mtime)
        end
        local raw_note = trim(item.note) or trim(item.notes)
        local raw_text = trim(item.text)
        if raw_note and handwritten.isPencilBookmarkNote(raw_note) then
            raw_note = nil
        end
        if raw_text and handwritten.isPencilBookmarkNote(raw_text) then
            raw_text = nil
        end
        -- If there is highlighted text alongside a note, keep both; if text is
        -- just a label and note is nil, treat text as user note only when it
        -- isn't the default placeholder.
        local user_note = raw_note or raw_text
        local ext = (img_file and img_file.ext) or "svg"
        local drawing_id = item.drawing_id or nextDrawingId(pageno)
        local w_num = tonumber(item.width or item.page_width or item.screen_width)
        local h_num = tonumber(item.height or item.page_height or item.screen_height)
        local digest
        if strokes then
            local preview_svg = handwritten.renderStrokesToSvg(strokes, w_num, h_num)
            digest = adler32Hex((preview_svg or "") .. "\31" .. tostring(user_note or ""))
        end
        out[#out + 1] = {
            pageno = pageno > 0 and pageno or nil,
            pageref = item.pageref or (pageno > 0 and tostring(pageno) or nil),
            page = item.page,
            pos0 = item.pos0,
            chapter = trim(item.chapter),
            toc_index = item.toc_index,
            datetime = datetime,
            datetime_updated = item.datetime_updated,
            note = user_note,
            quote = trim(item.quote),
            board = item.board,
            board_item_id = item.board_item_id,
            board_kind = item.board_kind,
            board_title = item.board_title,
            board_images = item.board_images,
            board_order = item.board_order,
            merge_hl_dt = item.merge_hl_dt,
            merge_hl_pos = item.merge_hl_pos,
            merge_quote = item.merge_quote,
            board_dup_only = item.board_dup_only,
            board_ties = item.board_ties,
            board_label = item.board_label,
            special = item.tomedown_special or nil,
            drawing_source = img_file and img_file.path or nil,
            drawing_strokes = strokes,
            drawing_width = w_num,
            drawing_height = h_num,
            drawing_ext = ext,
            drawing_id = drawing_id,
            drawing_digest = digest,
            snippet_src = item.snippet_src,
        }
    end

    -- 1. Inspect items in `raw` (`annotations` table)
    if type(raw) == "table" then
        for __, item in ipairs(raw) do
            if type(item) == "table" and not item.deleted then
                local img_path = item.pencil_image or item.drawing or item.image or item.image_path
                local resolved = resolveImageFile(img_path, sdr_dir)
                local has_strokes = type(item.strokes) == "table" and #item.strokes > 0
                local is_pencil_drawer = item.drawer == "pencil" or item.drawer == "stylus" or item.handwritten == true
                local is_pencil_bm = not item.drawer
                    and (handwritten.isPencilBookmarkNote(item.note) or handwritten.isPencilBookmarkNote(item.text))

                if resolved then
                    used_files[resolved] = true
                    local ext = resolved:lower():match("%.([%w]+)$") or "png"
                    addEntry(item, { path = resolved, ext = ext }, nil)
                elseif has_strokes then
                    addEntry(item, nil, item.strokes)
                elseif is_pencil_drawer or is_pencil_bm then
                    local p = tonumber(item.pageno) or tonumber(item.page)
                        or tonumber(tostring(item.note or item.text or ""):match("page%s+(%d+)"))
                    local matched = findSdrFileForPage(p)
                    if matched then
                        addEntry(item, matched, nil)
                    elseif is_pencil_drawer and type(item.points) == "table" and #item.points > 0 then
                        addEntry(item, nil, { item })
                    end
                end
            end
        end
    end

    -- 2. Inspect dedicated stylus/pencil settings keys in DocSettings
    if ds and type(ds.readSetting) == "function" then
        local keys = { "pencil_annotations", "stylus_annotations", "pencil", "handwritten_notes", "strokes" }
        for __, key in ipairs(keys) do
            local tbl = ds:readSetting(key)
            if type(tbl) == "table" then
                -- Can be an array of annotation entries or a map keyed by page number
                local handled_array = false
                if #tbl > 0 then
                    for __, entry in ipairs(tbl) do
                        if type(entry) == "table" and not entry.deleted then
                            local img_path = entry.pencil_image or entry.image or entry.file or entry.path
                            local resolved = resolveImageFile(img_path, sdr_dir)
                            if resolved and not used_files[resolved] then
                                used_files[resolved] = true
                                local ext = resolved:lower():match("%.([%w]+)$") or "png"
                                addEntry(entry, { path = resolved, ext = ext }, nil)
                                handled_array = true
                            elseif type(entry.strokes) == "table" and #entry.strokes > 0 then
                                addEntry(entry, nil, entry.strokes)
                                handled_array = true
                            elseif type(entry.points) == "table" and #entry.points > 0 then
                                addEntry(entry, nil, { entry })
                                handled_array = true
                            end
                        end
                    end
                end
                if not handled_array then
                    local pages = {}
                    for k, v in pairs(tbl) do
                        local pnum = tonumber(k)
                        if pnum and type(v) == "table" then
                            pages[#pages + 1] = { p = pnum, val = v }
                        end
                    end
                    table.sort(pages, function(a, b) return a.p < b.p end)
                    for __, pv in ipairs(pages) do
                        local v = pv.val
                        local img_path = type(v.image) == "string" and v.image
                            or (type(v.file) == "string" and v.file)
                        local resolved = resolveImageFile(img_path, sdr_dir)
                        if resolved and not used_files[resolved] then
                            used_files[resolved] = true
                            local ext = resolved:lower():match("%.([%w]+)$") or "png"
                            addEntry({
                                pageno = pv.p,
                                chapter = v.chapter,
                                datetime = v.datetime,
                                note = v.note,
                            }, { path = resolved, ext = ext, page = pv.p }, nil)
                        elseif type(v.strokes) == "table" and #v.strokes > 0 then
                            addEntry({
                                pageno = pv.p,
                                chapter = v.chapter,
                                datetime = v.datetime,
                                note = v.note,
                                width = v.width,
                                height = v.height,
                            }, nil, v.strokes)
                        elseif #v > 0 and normalizeStroke(v[1]) then
                            addEntry({ pageno = pv.p }, nil, v)
                        end
                    end
                end
            end
        end
    end

    -- 3. Any remaining unmatched image files in `<sdr>/pencil` or `pencil_*.png`
    for __, f in ipairs(sdr_files) do
        if not used_files[f.path] then
            used_files[f.path] = true
            addEntry({ pageno = f.page or 0 }, f, nil)
        end
    end

    -- 4. InkAway (`ink-away.koplugin`) sidecar `<sdr>/inkaway.lua` + linked `.inkaway` notebooks
    collectInkAway(file, ds, sdr_dir, raw, document, addEntry)

    -- 5. Resolve missing chapter titles (and TOC positions for chapter notebook pages)
    --    via live `toc_module:getTocTitleByPage`, `document:getToc()`, `handmade_toc`,
    --    cached TOC, or fixed-page `DocumentRegistry`
    local toc_ready = (document == nil) or isDocTocReady(document)
    local needs_toc_list = false
    for __, item in ipairs(out) do
        if not item.chapter and toc_ready and type(toc_module) == "table"
                and type(toc_module.getTocTitleByPage) == "function" then
            local target = (type(item.pos0) == "string" and item.pos0 ~= "") and item.pos0 or item.pageno
            if target then
                local ok_c, chap = pcall(toc_module.getTocTitleByPage, toc_module, target)
                local cleaned = ok_c and cleanTocTitle(chap) or nil
                if not cleaned and target ~= item.pageno and item.pageno then
                    ok_c, chap = pcall(toc_module.getTocTitleByPage, toc_module, item.pageno)
                    cleaned = ok_c and cleanTocTitle(chap) or nil
                end
                if cleaned then
                    item.chapter = cleaned
                end
            end
        end
        if (item.toc_index and (not item.chapter or (not item.pageno and not item.pos0)))
                or (not item.chapter and (item.pageno or (type(item.pos0) == "string" and item.pos0 ~= ""))) then
            needs_toc_list = true
        end
    end
    if needs_toc_list then
        local toc_list = loadBookTocList(file, ds, document, toc_module)
        if toc_list then
            for __, item in ipairs(out) do
                if item.toc_index and type(toc_list[item.toc_index]) == "table" then
                    local te = toc_list[item.toc_index]
                    if not item.chapter then
                        item.chapter = cleanTocTitle(te.title)
                    end
                    if not item.pageno and tonumber(te.page) and tonumber(te.page) > 0 then
                        item.pageno = tonumber(te.page)
                    end
                    if not item.pos0 and type(te.xpointer) == "string" and te.xpointer ~= "" then
                        item.pos0 = te.xpointer
                    end
                end
                if not item.chapter and type(item.pos0) == "string" and item.pos0 ~= "" then
                    item.chapter = lookupChapterByXPointer(toc_list, item.pos0)
                end
                if not item.chapter and item.pageno then
                    item.chapter = lookupChapterInTocList(toc_list, item.pageno)
                end
            end
        end
    end

    return out
end

local function copyBinaryFile(src, dst)
    local src_size = lfs.attributes(src, "size")
    if type(ffiUtil) == "table" and type(ffiUtil.copyFile) == "function" then
        local ok, res = pcall(ffiUtil.copyFile, src, dst)
        if ok and res == true and lfs.attributes(dst, "mode") == "file" then
            if lfs.attributes(dst, "size") == src_size then
                return true
            end
            os.remove(dst)
            return false
        end
        if lfs.attributes(dst, "mode") == "file" then
            os.remove(dst)
        end
    end
    local f_in = io.open(src, "rb")
    if not f_in then
        return false
    end
    local bytes = f_in:read("*a")
    f_in:close()
    if not bytes then
        return false
    end
    local f_out = io.open(dst, "wb")
    if not f_out then
        return false
    end
    local written = f_out:write(bytes)
    local closed = f_out:close()
    if not written or not closed
            or lfs.attributes(dst, "mode") ~= "file"
            or lfs.attributes(dst, "size") ~= src_size then
        os.remove(dst)
        return false
    end
    return true
end

local function isColorRender(doc)
    if type(doc) == "table" and doc.render_color ~= nil then
        return doc.render_color == true
    end
    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and Device.screen and type(Device.screen.isColorScreen) == "function" then
        local ok_c, is_c = pcall(Device.screen.isColorScreen, Device.screen)
        if ok_c then
            return is_c == true
        end
    end
    return false
end

local function encodeBlitbufferToBase64(bb, tmp_png)
    if not bb or type(bb.writeToFile) ~= "function" or type(tmp_png) ~= "string" then
        return nil
    end
    local parent = tmp_png:match("^(.*)/[^/]+$")
    if parent then
        util.makePath(parent)
    end
    local b64
    local ok, err = pcall(function()
        local ok_w = bb:writeToFile(tmp_png, "png")
        if not ok_w or lfs.attributes(tmp_png, "mode") ~= "file" then
            error("writeToFile failed")
        end
        local bytes = readFileBytes(tmp_png)
        if not bytes or bytes == "" then
            error("empty png output")
        end
        b64 = binToBase64(bytes)
    end)
    os.remove(tmp_png)
    if not ok then
        logger.warn("tomedown: page snippet PNG encode failed:", tmp_png, err)
        return nil
    end
    return b64
end

local function encodeCropWithCap(crop_bb, cw, ch, abs_target)
    local scaled_bb
    local out_bb = crop_bb
    if cw > SNIPPET_MAX_DIM or ch > SNIPPET_MAX_DIM then
        local scale = SNIPPET_MAX_DIM / math.max(cw, ch)
        local dw = math.max(1, math.floor(cw * scale + 0.5))
        local dh = math.max(1, math.floor(ch * scale + 0.5))
        local ok_ri, RenderImage = pcall(require, "ui/renderimage")
        if ok_ri and type(RenderImage) == "table" and type(RenderImage.scaleBlitBuffer) == "function" then
            local ok_s, res = pcall(RenderImage.scaleBlitBuffer, RenderImage, crop_bb, dw, dh, false)
            if ok_s and res then
                scaled_bb = res
                out_bb = scaled_bb
            end
        end
    end
    local b64 = encodeBlitbufferToBase64(out_bb, abs_target .. ".snip.tmp.png")
    if scaled_bb and type(scaled_bb.free) == "function" then
        pcall(scaled_bb.free, scaled_bb)
    end
    return b64
end

local function openDocSettingsSafe(file)
    if type(file) ~= "string" or file == "" then
        return nil
    end
    local ok_ds, ds = pcall(DocSettings.open, DocSettings, file)
    if ok_ds and type(ds) == "table" and type(ds.readSetting) == "function" then
        return ds
    end
    return nil
end

local function renderPagedSnippetJobs(jobs, file, doc_opt)
    if #jobs == 0 then
        return
    end
    local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
    local ok_dc, DrawContext = pcall(require, "ffi/drawcontext")
    if not (ok_bb and Blitbuffer and ok_dc and DrawContext) then
        return
    end

    local work_doc = (doc_opt and not doc_opt.is_locked and doc_opt._document
        and type(doc_opt._document.openPage) == "function") and doc_opt or nil
    local owns_doc = false
    if not work_doc and type(file) == "string" and file ~= "" and lfs.attributes(file, "mode") == "file" then
        local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
        if ok_dr and DocumentRegistry and type(DocumentRegistry.openDocument) == "function" then
            local ok_d, opened = pcall(DocumentRegistry.openDocument, DocumentRegistry, file)
            if ok_d and opened and not opened.is_locked and opened._document
                    and type(opened._document.openPage) == "function" then
                work_doc = opened
                owns_doc = true
            elseif ok_d and opened and type(opened.close) == "function" then
                pcall(opened.close, opened)
            end
        end
    end
    if not work_doc then
        return
    end

    local ok_outer, err_outer = pcall(function()
        local use_color = isColorRender(work_doc)
        local bb_type = use_color
            and (work_doc.color_bb_type or Blitbuffer.TYPE_BBRGB32)
            or (Blitbuffer.TYPE_BB8 or Blitbuffer.TYPE_BBRGB32)
        local page_count
        if type(work_doc.getPageCount) == "function" then
            local ok_pc, pc = pcall(work_doc.getPageCount, work_doc)
            if ok_pc and type(pc) == "number" and pc > 0 then
                page_count = pc
            end
        end

        local by_page = {}
        local sorted_pages = {}
        for __, job in ipairs(jobs) do
            local p = math.floor(tonumber(job.snippet_src.page) or 0)
            if p >= 1 and (not page_count or p <= page_count) then
                if not by_page[p] then
                    by_page[p] = {}
                    sorted_pages[#sorted_pages + 1] = p
                end
                local list = by_page[p]
                list[#list + 1] = job
            end
        end
        table.sort(sorted_pages)

        for __, p in ipairs(sorted_pages) do
            local page = work_doc._document:openPage(p)
            if page then
                local ok_p, err_p = pcall(function()
                    local dc_size = DrawContext.new()
                    local pw, ph = page:getSize(dc_size)
                    pw = tonumber(pw) or 0
                    ph = tonumber(ph) or 0
                    if pw <= 0 or ph <= 0 then
                        return
                    end
                    for ___, job in ipairs(by_page[p]) do
                        local rx0 = math.max(0, job.vx)
                        local ry0 = math.max(0, job.vy)
                        local rx1 = math.min(pw, job.vx + job.vw)
                        local ry1 = math.min(ph, job.vy + job.vh)
                        local rw = rx1 - rx0
                        local rh = ry1 - ry0
                        if rw > 0 and rh > 0 then
                            local zoom = SNIPPET_MAX_ZOOM
                            if rw * zoom > SNIPPET_MAX_DIM then
                                zoom = SNIPPET_MAX_DIM / rw
                            end
                            if rh * zoom > SNIPPET_MAX_DIM then
                                zoom = math.min(zoom, SNIPPET_MAX_DIM / rh)
                            end
                            zoom = math.max(0.1, math.min(SNIPPET_MAX_ZOOM, zoom))
                            local out_w = math.max(1, math.floor(rw * zoom + 0.5))
                            local out_h = math.max(1, math.floor(rh * zoom + 0.5))
                            local sx = math.floor(rx0 * zoom + 0.5)
                            local sy = math.floor(ry0 * zoom + 0.5)
                            local crop_bb = Blitbuffer.new(out_w, out_h, bb_type)
                            if crop_bb then
                                local b64
                                local ok_j, err_j = pcall(function()
                                    if crop_bb.fill and Blitbuffer.COLOR_WHITE then
                                        crop_bb:fill(Blitbuffer.COLOR_WHITE)
                                    end
                                    local dc = DrawContext.new()
                                    dc:setZoom(zoom)
                                    page:draw(dc, crop_bb, sx, sy, 0)
                                    b64 = encodeCropWithCap(crop_bb, out_w, out_h, job.abs_target)
                                end)
                                if type(crop_bb.free) == "function" then
                                    pcall(crop_bb.free, crop_bb)
                                end
                                if not ok_j then
                                    logger.warn("tomedown: paged snippet draw failed:", job.abs_target, err_j)
                                elseif b64 then
                                    job.bg = {
                                        b64 = b64,
                                        x = sx / zoom,
                                        y = sy / zoom,
                                        w = out_w / zoom,
                                        h = out_h / zoom,
                                        opacity = SNIPPET_OPACITY,
                                        marker = job.marker,
                                    }
                                end
                            end
                        end
                    end
                end)
                if type(page.close) == "function" then
                    pcall(page.close, page)
                end
                if not ok_p then
                    logger.warn("tomedown: paged snippet page failed:", p, err_p)
                end
            end
        end
    end)

    if owns_doc and type(work_doc.close) == "function" then
        pcall(work_doc.close, work_doc)
    end
    if not ok_outer then
        logger.warn("tomedown: paged snippet batch failed:", err_outer)
    end
end

local function renderCreSnippetJobs(jobs, file, doc_opt)
    if #jobs == 0 then
        return
    end
    local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
    if not (ok_bb and Blitbuffer) then
        return
    end

    local work_doc = (doc_opt and not doc_opt.is_locked and doc_opt._document
        and type(doc_opt._document.drawCurrentPage) == "function"
        and type(doc_opt.gotoPage) == "function") and doc_opt or nil
    local owns_doc = false
    if not work_doc and type(file) == "string" and file ~= "" and lfs.attributes(file, "mode") == "file" then
        local ds = openDocSettingsSafe(file)
        local opened = openRenderedReflowDoc(file, ds)
        if opened and opened._document and type(opened._document.drawCurrentPage) == "function"
                and type(opened.gotoPage) == "function" then
            work_doc = opened
            owns_doc = true
        elseif opened and type(opened.close) == "function" then
            pcall(opened.close, opened)
        end
    end
    if not work_doc then
        return
    end

    local saved_view_mode, saved_xp, saved_page
    local page_bb
    if not owns_doc then
        if work_doc._view_mode ~= nil and work_doc.SCROLL_VIEW_MODE ~= nil
                and work_doc._view_mode == work_doc.SCROLL_VIEW_MODE then
            saved_view_mode = work_doc._view_mode
            if type(work_doc.getXPointer) == "function" then
                local ok_x, xp = pcall(work_doc.getXPointer, work_doc)
                if ok_x and type(xp) == "string" then
                    saved_xp = xp
                end
            end
        elseif type(work_doc.getCurrentPage) == "function" then
            local ok_cp, cp = pcall(work_doc.getCurrentPage, work_doc, true)
            if ok_cp and tonumber(cp) then
                saved_page = tonumber(cp)
            end
        end
    end

    local ok_outer, err_outer = pcall(function()
        if saved_view_mode ~= nil and type(work_doc.setViewMode) == "function" then
            local pm = work_doc.PAGE_VIEW_MODE
            if pm ~= nil then
                pcall(work_doc.setViewMode, work_doc, pm)
            end
        end

        local page_count
        if type(work_doc.getPageCount) == "function" then
            local ok_pc, pc = pcall(work_doc.getPageCount, work_doc)
            if ok_pc and type(pc) == "number" and pc > 0 then
                page_count = pc
            end
        end

        local by_page = {}
        local sorted_pages = {}
        for __, job in ipairs(jobs) do
            local p = math.floor(tonumber(job.snippet_src.page) or 0)
            if p >= 1 and (not page_count or p <= page_count) then
                if not by_page[p] then
                    by_page[p] = {}
                    sorted_pages[#sorted_pages + 1] = p
                end
                local list = by_page[p]
                list[#list + 1] = job
            end
        end
        table.sort(sorted_pages)
        if #sorted_pages == 0 then
            return
        end

        local bw, bh
        if type(work_doc.getScreenWidth) == "function" then
            local ok_w, rw = pcall(work_doc.getScreenWidth, work_doc)
            if ok_w and tonumber(rw) and tonumber(rw) > 0 then bw = math.floor(tonumber(rw)) end
        end
        if type(work_doc.getScreenHeight) == "function" then
            local ok_h, rh = pcall(work_doc.getScreenHeight, work_doc)
            if ok_h and tonumber(rh) and tonumber(rh) > 0 then bh = math.floor(tonumber(rh)) end
        end
        if not bw or not bh then
            local first = jobs[1].snippet_src
            if not bw and tonumber(first.sw) and tonumber(first.sw) > 0 then bw = math.floor(tonumber(first.sw)) end
            if not bh and tonumber(first.sh) and tonumber(first.sh) > 0 then bh = math.floor(tonumber(first.sh)) end
        end
        if not bw or not bh then
            local dw, dh = detectScreenSize(work_doc, nil)
            bw = bw or math.floor(dw)
            bh = bh or math.floor(dh)
        end
        if bw <= 0 or bh <= 0 then
            return
        end

        local use_color = isColorRender(work_doc)
        local bb_type = use_color
            and (Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8)
            or (Blitbuffer.TYPE_BB8 or Blitbuffer.TYPE_BBRGB32)
        page_bb = Blitbuffer.new(bw, bh, bb_type)
        if not page_bb then
            return
        end
        local smooth = work_doc.smooth_scaling == true

        for __, p in ipairs(sorted_pages) do
            local ok_p, err_p = pcall(function()
                work_doc:gotoPage(p)
                if page_bb.fill and Blitbuffer.COLOR_WHITE then
                    page_bb:fill(Blitbuffer.COLOR_WHITE)
                end
                work_doc._document:drawCurrentPage(page_bb, use_color, false, smooth, false)
                for ___, job in ipairs(by_page[p]) do
                    local sw = (tonumber(job.snippet_src.sw) and tonumber(job.snippet_src.sw) > 0)
                        and tonumber(job.snippet_src.sw) or bw
                    local sh = (tonumber(job.snippet_src.sh) and tonumber(job.snippet_src.sh) > 0)
                        and tonumber(job.snippet_src.sh) or bh
                    local scale_x = bw / sw
                    local scale_y = bh / sh
                    local rx0 = math.max(0, math.floor(job.vx * scale_x))
                    local ry0 = math.max(0, math.floor(job.vy * scale_y))
                    local rx1 = math.min(bw, math.ceil((job.vx + job.vw) * scale_x))
                    local ry1 = math.min(bh, math.ceil((job.vy + job.vh) * scale_y))
                    local cw = rx1 - rx0
                    local ch = ry1 - ry0
                    if cw > 0 and ch > 0 then
                        local crop_bb = Blitbuffer.new(cw, ch, bb_type)
                        if crop_bb then
                            local b64
                            local ok_j, err_j = pcall(function()
                                crop_bb:blitFrom(page_bb, 0, 0, rx0, ry0, cw, ch)
                                b64 = encodeCropWithCap(crop_bb, cw, ch, job.abs_target)
                            end)
                            if type(crop_bb.free) == "function" then
                                pcall(crop_bb.free, crop_bb)
                            end
                            if not ok_j then
                                logger.warn("tomedown: reflow snippet crop failed:", job.abs_target, err_j)
                            elseif b64 then
                                job.bg = {
                                    b64 = b64,
                                    x = rx0 / scale_x,
                                    y = ry0 / scale_y,
                                    w = cw / scale_x,
                                    h = ch / scale_y,
                                    opacity = SNIPPET_OPACITY,
                                    marker = job.marker,
                                }
                            end
                        end
                    end
                end
            end)
            if not ok_p then
                logger.warn("tomedown: reflow snippet page failed:", p, err_p)
            end
        end
    end)

    if page_bb and type(page_bb.free) == "function" then
        pcall(page_bb.free, page_bb)
    end
    if owns_doc then
        if type(work_doc.close) == "function" then
            pcall(work_doc.close, work_doc)
        end
    else
        if saved_view_mode ~= nil and type(work_doc.setViewMode) == "function" then
            pcall(work_doc.setViewMode, work_doc, saved_view_mode)
        end
        if saved_xp and type(work_doc.gotoXPointer) == "function" then
            pcall(work_doc.gotoXPointer, work_doc, saved_xp)
        elseif saved_page and type(work_doc.gotoPage) == "function" then
            pcall(work_doc.gotoPage, work_doc, saved_page, true)
        end
    end
    if not ok_outer then
        logger.warn("tomedown: reflow snippet batch failed:", err_outer)
    end
end

local function renderPendingSnippets(jobs, file, doc_opt)
    if #jobs == 0 then
        return
    end
    local paged_jobs, cre_jobs = {}, {}
    for __, job in ipairs(jobs) do
        if job.snippet_src.kind == "paged" then
            paged_jobs[#paged_jobs + 1] = job
        elseif job.snippet_src.kind == "cre" then
            cre_jobs[#cre_jobs + 1] = job
        end
    end
    if #paged_jobs > 0 then
        renderPagedSnippetJobs(paged_jobs, file, doc_opt)
    end
    if #cre_jobs > 0 then
        renderCreSnippetJobs(cre_jobs, file, doc_opt)
    end
end

--- Copy or serialize all handwritten drawings of `book` into `<dir>/<folder>/`.
-- Updates each handwritten annotation's `drawing` (vault-relative for the book
-- note, accounting for subfolder layout) and `drawing_vault_rel` (root-relative
-- for the Reading Digest).
-- @tparam table book built book table
-- @string dir local export root directory
-- @string folder target subfolder name (e.g. "drawings")
-- @treturn table list of absolute file paths written/present for cloud sync
function handwritten.ensureDrawings(book, dir, folder, opts)
    local written = {}
    if type(book) ~= "table" or type(book.annotations) ~= "table" then
        return written
    end
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local base = tostring(book.base or "book")
    local leaf = base:match("([^/]+)$") or base
    local in_subdir = base:find("/", 1, true) ~= nil
    local active_files = {}
    local hw_assets = {}
    local pending_snippets = {}
    local has_vector = false
    local force = opts and opts.force == true
    local page_snippet = opts and opts.page_snippet == true
    local uploaded_assets = not force and opts and opts.uploaded_assets or nil
    local pending_uploads = opts and opts.pending_uploads or nil
    local prev_hw_assets = opts and opts.prev_hw_assets or nil

    local function finalizeDrawing(a, rel, abs_target, ok_file, already_remote)
        if already_remote then
            a.drawing_vault_rel = rel
            a.drawing = in_subdir and ("../" .. rel) or rel
        elseif ok_file then
            active_files[abs_target] = true
            a.drawing_vault_rel = rel
            a.drawing = in_subdir and ("../" .. rel) or rel
            written[#written + 1] = abs_target
        end
    end

    local function processDrawing(a)
        if a.handwritten and a.drawing_id then
            local rel = handwritten.relPath(leaf, a.drawing_id, a.drawing_ext, sub)
            local abs_target = dir .. "/" .. rel
            local ok_file = lfs.attributes(abs_target, "mode") == "file"
            local already_remote = false
            local target_dir = abs_target:match("^(.*)/[^/]+$")
            if a.drawing_source and lfs.attributes(a.drawing_source, "mode") == "file" then
                if not ok_file and uploaded_assets
                        and not (pending_uploads and pending_uploads[abs_target]) then
                    local src_bytes = readFileBytes(a.drawing_source)
                    if src_bytes and uploaded_assets[rel] == md5(src_bytes) then
                        already_remote = true
                    end
                end
                if not already_remote and (not ok_file or force) then
                    if target_dir then
                        util.makePath(target_dir)
                    end
                    ok_file = copyBinaryFile(a.drawing_source, abs_target)
                end
            elseif a.drawing_strokes then
                has_vector = true
                local plain_svg = handwritten.renderStrokesToSvg(
                    a.drawing_strokes, a.drawing_width, a.drawing_height)
                if plain_svg then
                    local strokes_sig = adler32Hex(plain_svg) or "0"
                    local want_snip = page_snippet and type(a.snippet_src) == "table"
                    if want_snip then
                        local want_tag = "s1:" .. strokes_sig
                        local marker = "<!-- td:" .. want_tag .. " -->"
                        if not force and not ok_file and uploaded_assets
                                and not (pending_uploads and pending_uploads[abs_target])
                                and prev_hw_assets and prev_hw_assets[rel] == want_tag
                                and uploaded_assets[rel] ~= nil then
                            already_remote = true
                            hw_assets[rel] = want_tag
                        else
                            local existing = (not force and ok_file) and readFileBytes(abs_target) or nil
                            if existing and existing:find(marker, 1, true) then
                                hw_assets[rel] = want_tag
                            else
                                local norm_s, vx, vy, vw, vh = computeStrokesViewBox(
                                    a.drawing_strokes, a.drawing_width, a.drawing_height)
                                if norm_s then
                                    pending_snippets[#pending_snippets + 1] = {
                                        a = a,
                                        rel = rel,
                                        abs_target = abs_target,
                                        target_dir = target_dir,
                                        plain_svg = plain_svg,
                                        strokes_sig = strokes_sig,
                                        want_tag = want_tag,
                                        marker = marker,
                                        existing = ok_file and (existing or readFileBytes(abs_target)) or nil,
                                        snippet_src = a.snippet_src,
                                        vx = vx, vy = vy, vw = vw, vh = vh,
                                    }
                                    return
                                end
                            end
                        end
                    else
                        local want_tag = "s0:" .. strokes_sig
                        if not ok_file and uploaded_assets
                                and not (pending_uploads and pending_uploads[abs_target])
                                and uploaded_assets[rel] == md5(plain_svg) then
                            already_remote = true
                            hw_assets[rel] = want_tag
                        else
                            local existing = ok_file and readFileBytes(abs_target) or nil
                            if existing ~= plain_svg then
                                if target_dir then
                                    util.makePath(target_dir)
                                end
                                local ok_w = util.writeToFile(plain_svg, abs_target, true, false, true)
                                ok_file = ok_w == true and lfs.attributes(abs_target, "mode") == "file"
                            end
                            if ok_file then
                                hw_assets[rel] = want_tag
                            end
                        end
                    end
                end
            end
            finalizeDrawing(a, rel, abs_target, ok_file, already_remote)
        end
    end

    for __, a in ipairs(book.annotations) do
        processDrawing(a)
    end
    if type(book.board) == "table" then
        for __, c in ipairs(book.board.cards or {}) do
            processDrawing(c)
        end
        for __, sk in ipairs(book.board.sketches or {}) do
            processDrawing(sk)
        end
    end

    if #pending_snippets > 0 then
        local target_file = (opts and opts.file) or book.file
        renderPendingSnippets(pending_snippets, target_file, opts and opts.document or nil)
        for __, job in ipairs(pending_snippets) do
            local svg = job.plain_svg
            local actual_tag = "s0:" .. job.strokes_sig
            if job.bg then
                local with_bg = handwritten.renderStrokesToSvg(
                    job.a.drawing_strokes, job.a.drawing_width, job.a.drawing_height,
                    { bg = job.bg })
                if with_bg then
                    svg = with_bg
                    actual_tag = job.want_tag
                end
            end
            local ok_file = lfs.attributes(job.abs_target, "mode") == "file"
            local already_remote = false
            if not force and not job.bg and not ok_file and uploaded_assets
                    and not (pending_uploads and pending_uploads[job.abs_target])
                    and uploaded_assets[job.rel] == md5(svg) then
                already_remote = true
                hw_assets[job.rel] = actual_tag
            else
                if job.existing ~= svg or not ok_file then
                    if job.target_dir then
                        util.makePath(job.target_dir)
                    end
                    local ok_w = util.writeToFile(svg, job.abs_target, true, false, true)
                    ok_file = ok_w == true and lfs.attributes(job.abs_target, "mode") == "file"
                end
                if ok_file then
                    hw_assets[job.rel] = actual_tag
                end
            end
            finalizeDrawing(job.a, job.rel, job.abs_target, ok_file, already_remote)
        end
    end

    if not (opts and opts.defer_prune) then
        handwritten.pruneDrawings(book, dir, folder, {
            prune = opts and opts.prune == true,
            keep_stale = opts and opts.keep_stale,
            has_vector = has_vector,
            active_files = active_files,
            queued_paths = opts and opts.queued_paths,
            keep_names = opts and opts.keep_names,
        })
    end

    return written, active_files, has_vector, hw_assets
end

--- Remove stale drawing files for `book` that are not active, queued, or
-- referenced by a preserved/parked `.canvas` (`opts.keep_names`).
function handwritten.pruneDrawings(book, dir, folder, opts)
    if type(book) ~= "table" or type(dir) ~= "string" or dir == "" then
        return
    end
    local prune_all = opts and opts.prune == true
    local has_vector = opts and opts.has_vector == true
    if not (has_vector or prune_all) or (opts and opts.keep_stale) then
        return
    end
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local base = tostring(book.base or "book")
    local leaf = base:match("([^/]+)$") or base
    local active_files = opts and opts.active_files or {}
    local queued = opts and opts.queued_paths or {}
    local keep_names = opts and opts.keep_names or nil
    local target_folder = dir .. "/" .. sub
    if lfs.attributes(target_folder, "mode") == "directory" then
        local prefix = leaf .. " - "
        local ok_iter, iter, obj = pcall(lfs.dir, target_folder)
        if ok_iter and iter then
            for entry in iter, obj do
                if entry ~= "." and entry ~= ".." and entry:sub(1, #prefix) == prefix then
                    local rest = entry:sub(#prefix + 1)
                    -- `drawing_id` never contains spaces (`relPath` sanitizes to `[%w_%-]`),
                    -- so `not rest:find(" ")` never touches another book like `"Title - Sequel - p1-1.svg"`
                    if not rest:find(" ", 1, true) then
                        local ext = rest:lower():match("%.([^%.]+)$")
                        local can_prune = (ext == "svg") or (prune_all and (ext == "png" or ext == "jpg" or ext == "jpeg"))
                        if can_prune and not (keep_names and keep_names[entry]) then
                            local full = target_folder .. "/" .. entry
                            if not active_files[full] and not queued[full]
                                    and lfs.attributes(full, "mode") == "file" then
                                os.remove(full)
                            end
                        end
                    end
                end
            end
        end
    end
end

--- Remove uploaded drawing files from the local transfer buffer (same rule as covers).
function handwritten.deleteUploaded(paths, dir, folder)
    local removed = 0
    for __, path in ipairs(paths or {}) do
        if handwritten.isDrawingPath(path, dir, folder) and os.remove(path) then
            removed = removed + 1
            logger.info("tomedown: uploaded drawing removed:", path)
        end
    end
    return removed
end

--- Move an old drawings folder to the new folder name and remove the old directory.
function handwritten.migrateFolder(dir, old_folder, new_folder)
    local shared_with_covers = (old_folder == shared.getCoversFolder())
    local ok = shared.migrateAssetFolder(dir, old_folder, new_folder,
        function(entry)
            local ext = entry:lower():match("%.([^%.]+)$")
            if ext == "png" or ext == "svg" then
                return true
            end
            if not shared_with_covers and (ext == "jpg" or ext == "jpeg") then
                return true
            end
            return false
        end,
        copyBinaryFile)
    if ok then
        logger.info("tomedown: migrated drawings folder from", old_folder, "to", new_folder)
    end
    return ok
end

--- Resolve the Ink Away board file path linked from a book's `.sdr/inkaway.lua`.
function handwritten.findBoardPath(file)
    local sdr_dir = handwritten.getSidecarDir(file)
    local data = loadInkAwaySidecar(sdr_dir)
    if not data or type(data.board) ~= "string" or data.board == "" then
        return nil
    end
    return resolveInkAwayNotebookPath(data.board, "Boards")
end

--- Whether the sidecar still links a board, found on this device or not
-- (SD card not mounted, library moved): an unreachable board is not an
-- unlinked one.
function handwritten.hasBoardLink(file)
    local data = loadInkAwaySidecar(handwritten.getSidecarDir(file))
    return data ~= nil and type(data.board) == "string" and data.board ~= ""
end

local function hasInkAwayWidget(list)
    if type(list) ~= "table" then
        return false
    end
    for __, child in ipairs(list) do
        if type(child) == "table" and child.name == "inkaway" then
            return true
        end
    end
    return false
end

--- Whether the Ink Away plugin is currently loaded in KOReader.
function handwritten.isInkAwayPresent(ui)
    if type(ui) ~= "table" then
        return false
    end
    return type(ui.inkaway) == "table"
        or type(ui["ink-away"]) == "table"
        or hasInkAwayWidget(ui)
        or hasInkAwayWidget(ui.active_widgets)
end

local function jsonEscape(s)
    return (tostring(s):gsub('[\\"%c]', function(c)
        if c == "\\" then return "\\\\" end
        if c == '"' then return '\\"' end
        if c == "\b" then return "\\b" end
        if c == "\f" then return "\\f" end
        if c == "\n" then return "\\n" end
        if c == "\r" then return "\\r" end
        if c == "\t" then return "\\t" end
        return string.format("\\u%04x", c:byte())
    end))
end

local function jsonVal(v)
    local tv = type(v)
    if tv == "string" then
        return '"' .. jsonEscape(v) .. '"'
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            return "0"
        end
        return tostring(v)
    elseif tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "table" then
        local keys = {}
        for k in pairs(v) do
            if type(k) == "string" then keys[#keys + 1] = k end
        end
        if #keys == 0 and (#v > 0 or getmetatable(v) ~= nil) then
            local arr = {}
            for i = 1, #v do
                arr[#arr + 1] = jsonVal(v[i])
            end
            return "[" .. table.concat(arr, ",") .. "]"
        end
        table.sort(keys)
        local parts = {}
        for __, k in ipairs(keys) do
            parts[#parts + 1] = '"' .. jsonEscape(k) .. '":' .. jsonVal(v[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

local NODE_KEY_ORDER = { "id", "type", "x", "y", "width", "height", "color", "text", "file", "subpath" }
local EDGE_KEY_ORDER = { "id", "fromNode", "fromSide", "fromEnd", "toNode", "toSide", "toEnd", "color", "label" }

local function encodeCanvasObj(obj, order)
    local seen, parts = {}, {}
    for __, k in ipairs(order) do
        if obj[k] ~= nil then
            seen[k] = true
            parts[#parts + 1] = '"' .. k .. '":' .. jsonVal(obj[k])
        end
    end
    local extra = {}
    for k in pairs(obj) do
        if type(k) == "string" and not seen[k] then
            extra[#extra + 1] = k
        end
    end
    table.sort(extra)
    for __, k in ipairs(extra) do
        parts[#parts + 1] = '"' .. jsonEscape(k) .. '":' .. jsonVal(obj[k])
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

--- Deterministically encode a JSON Canvas 1.0 table (`{ nodes, edges }`).
function handwritten.encodeCanvas(canvas)
    local nodes_out, edges_out = {}, {}
    for __, n in ipairs(type(canvas) == "table" and canvas.nodes or {}) do
        nodes_out[#nodes_out + 1] = "    " .. encodeCanvasObj(n, NODE_KEY_ORDER)
    end
    for __, e in ipairs(type(canvas) == "table" and canvas.edges or {}) do
        edges_out[#edges_out + 1] = "    " .. encodeCanvasObj(e, EDGE_KEY_ORDER)
    end
    local nodes_str = #nodes_out > 0 and ("[\n" .. table.concat(nodes_out, ",\n") .. "\n  ]") or "[]"
    local edges_str = #edges_out > 0 and ("[\n" .. table.concat(edges_out, ",\n") .. "\n  ]") or "[]"
    return "{\n  \"nodes\": " .. nodes_str .. ",\n  \"edges\": " .. edges_str .. "\n}\n"
end

local function roundCoord(v)
    return math.floor(v + 0.5)
end

local function itemStrokeBbox(it)
    if type(it.ops) ~= "table" then
        return nil
    end
    local strokes = {}
    for __, op in ipairs(it.ops) do
        inkAwayAppendOp(strokes, {}, op, it.x or 0, it.y or 0, nil, nil)
    end
    local min_x, min_y, max_x, max_y
    for __, s in ipairs(strokes) do
        for ___, pt in ipairs(s.points or {}) do
            local px, py = tonumber(pt.x), tonumber(pt.y)
            if px and py then
                if not min_x or px < min_x then min_x = px end
                if not min_y or py < min_y then min_y = py end
                if not max_x or px > max_x then max_x = px end
                if not max_y or py > max_y then max_y = py end
            end
        end
    end
    if not min_x then
        return nil
    end
    return min_x, min_y, max_x, max_y
end

local function facingEdgeSides(a, b)
    local ax, ay = a.x + a.width * 0.5, a.y + a.height * 0.5
    local bx, by = b.x + b.width * 0.5, b.y + b.height * 0.5
    local dx, dy = bx - ax, by - ay
    if math.abs(dx) >= math.abs(dy) then
        if dx >= 0 then
            return "right", "left"
        end
        return "left", "right"
    end
    if dy >= 0 then
        return "bottom", "top"
    end
    return "top", "bottom"
end

--- Build a JSON Canvas 1.0 table from a normalized Ink Away board.
-- Coordinates are divided by `board.u` (screen-independent units) and then
-- multiplied by `ctx.scale` (default 1). Unknown item kinds are skipped.
-- ctx = { book_md_rel, vault_prefix, block_ids, scale, drawing_rel_by_id, hl_id_by_seed, hl_id_by_pos }
function handwritten.buildCanvas(board, ctx)
    ctx = type(ctx) == "table" and ctx or {}
    local scale = tonumber(ctx.scale) or 1
    if scale <= 0 then scale = 1 end
    local unit = (type(board) == "table" and tonumber(board.u)) or 1
    if unit <= 0 then unit = 1 end
    local factor = scale / unit
    local hl_seed = type(ctx.hl_id_by_seed) == "table" and ctx.hl_id_by_seed or {}
    local hl_pos = type(ctx.hl_id_by_pos) == "table" and ctx.hl_id_by_pos or {}
    local draw_rel = type(ctx.drawing_rel_by_id) == "table" and ctx.drawing_rel_by_id or {}
    local vault_prefix = ""
    if type(ctx.vault_prefix) == "string" then
        vault_prefix = ctx.vault_prefix:gsub("\\", "/"):gsub("^%s+", ""):gsub("%s+$", "")
            :gsub("^/+", ""):gsub("/+$", "")
    end
    local function withVaultPrefix(rel)
        if type(rel) ~= "string" or rel == "" or vault_prefix == "" then
            return rel
        end
        return vault_prefix .. "/" .. rel:gsub("^/+", "")
    end
    -- Obsidian renders a canvas text node as Markdown too, so a note line that
    -- starts with "#" would become a heading there as well: escape it the same
    -- way the Markdown export does. Titles keep their intentional "# " prefix.
    local function escapeCanvasLines(text)
        local out = {}
        local body = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
        for line in (body .. "\n"):gmatch("(.-)\n") do
            out[#out + 1] = line:gsub("^(%s*)(#+)(%s)", "%1\\%2%3")
                :gsub("^(%s*)(#+)$", "%1\\%2")
        end
        return table.concat(out, "\n")
    end

    local single_ink_used = false
    local nodes, edges = {}, {}
    local node_id_by_item, node_by_id = {}, {}
    local function pushNode(n, item_id)
        nodes[#nodes + 1] = n
        node_by_id[n.id] = n
        if item_id ~= nil then
            node_id_by_item[item_id] = n.id
        end
    end

    for __, it in ipairs(type(board) == "table" and board.items or {}) do
        local x = roundCoord((it.x or 0) * factor)
        local y = roundCoord((it.y or 0) * factor)
        local def_w = it.kind == "title" and 400 or 300
        local def_h = it.kind == "title" and 60 or 200
        local w = math.max(40, roundCoord(it.w and (it.w * factor) or (def_w * scale)))
        local h = math.max(40, roundCoord(it.h and (it.h * factor) or (def_h * scale)))
        local nid = "td-" .. tostring(it.kind) .. "-" .. tostring(it.id)
        -- duplicate-highlight passages emit text as `board-<id>` and ink as `board-<id>-2`
        local card_svg = draw_rel["board-" .. tostring(it.id)]
            or draw_rel["board-" .. tostring(it.id) .. "-2"]

        if it.kind == "title" then
            local raw_title = (it.text and it.text ~= "") and it.text or "Title"
            local _, nchars = raw_title:gsub("[^\128-\191]", "")
            local min_w = roundCoord(math.min(1200, math.max(120, nchars * 18 + 64)) * scale)
            if w < min_w then w = min_w end
            local t = "# " .. raw_title
            if card_svg then
                t = t .. "\n\n![[" .. withVaultPrefix(card_svg) .. "]]"
            end
            pushNode({
                id = nid, type = "text", text = t,
                x = x, y = y, width = w, height = h,
                color = it.color,
            }, it.id)
        elseif it.kind == "note" then
            local t = escapeCanvasLines(it.text or "")
            if card_svg then
                local img_md = "![[" .. withVaultPrefix(card_svg) .. "]]"
                t = t ~= "" and (t .. "\n\n" .. img_md) or img_md
            end
            pushNode({
                id = nid, type = "text", text = t,
                x = x, y = y, width = w, height = h,
                color = it.color,
            }, it.id)
        elseif it.kind == "quote" then
            local src = it.src or {}
            local hid = (src.hl_dt and hl_seed[src.hl_dt])
                or (src.pos0 and hl_pos[src.pos0]) or nil
            if ctx.block_ids and hid and type(ctx.book_md_rel) == "string" and ctx.book_md_rel ~= "" then
                pushNode({
                    id = nid, type = "file",
                    file = withVaultPrefix(ctx.book_md_rel),
                    subpath = "#^" .. hid,
                    x = x, y = y, width = w, height = h,
                    color = it.color,
                }, it.id)
                if card_svg then
                    -- the drawing was written on the card, so keep it in the
                    -- card's lower band: a companion node under the card would
                    -- overlap the next stacked card and cross its strings
                    local ih = math.min(h, math.max(60, roundCoord(h * 0.45)))
                    pushNode({
                        id = "td-cardink-" .. tostring(it.id),
                        type = "file",
                        file = withVaultPrefix(card_svg),
                        x = x, y = y + h - ih,
                        width = w, height = ih,
                    }, nil)
                end
            else
                local q = escapeCanvasLines(it.text or "")
                local quoted = q ~= "" and ("> " .. q:gsub("\n", "\n> ")) or ""
                if type(it.ops) == "table" then
                    local op_texts = {}
                    for ___, op in ipairs(it.ops) do
                        if type(op) == "table" and not op.hidden and op.kind == "text" then
                            local txt = inkAwayExtractText(op)
                            if txt then op_texts[#op_texts + 1] = escapeCanvasLines(txt) end
                        end
                    end
                    if #op_texts > 0 then
                        local gloss = table.concat(op_texts, "\n")
                        quoted = quoted ~= "" and (quoted .. "\n\n" .. gloss) or gloss
                    end
                end
                if card_svg then
                    local img_md = "![[" .. withVaultPrefix(card_svg) .. "]]"
                    quoted = quoted ~= "" and (quoted .. "\n\n" .. img_md) or img_md
                end
                -- Distinct "-t" id for text-mode quotes so switching file <-> text
                -- replaces the node cleanly in Obsidian (which does not recreate an
                -- in-memory CanvasFileNode when only `type` changes under the same id).
                pushNode({
                    id = nid .. "-t", type = "text", text = quoted,
                    x = x, y = y, width = w, height = h,
                    color = it.color,
                }, it.id)
            end
        elseif it.kind == "ink" then
            local ink_rel = draw_rel["board-ink-" .. tostring(it.id)]
            local ink_id = "td-ink-" .. tostring(it.id)
            if not ink_rel and not single_ink_used and draw_rel["board-ink"] then
                ink_rel = draw_rel["board-ink"]
                ink_id = "td-ink-board"
                single_ink_used = true
            end
            if ink_rel then
                local bx0, by0, bx1, by1 = itemStrokeBbox(it)
                local ix = bx0 and roundCoord(bx0 * factor) or x
                local iy = by0 and roundCoord(by0 * factor) or y
                local iw = (bx0 and bx1) and math.max(40, roundCoord((bx1 - bx0) * factor)) or w
                local ih = (by0 and by1) and math.max(40, roundCoord((by1 - by0) * factor)) or h
                pushNode({
                    id = ink_id, type = "file",
                    file = withVaultPrefix(ink_rel),
                    x = ix, y = iy, width = iw, height = ih,
                }, it.id)
            end
        elseif it.kind == "image" then
            local img_rel = draw_rel["board-img-" .. tostring(it.id)]
            if img_rel then
                pushNode({
                    id = nid, type = "file",
                    file = withVaultPrefix(img_rel),
                    x = x, y = y, width = w, height = h,
                    color = it.color,
                }, it.id)
            else
                local img_name = type(it.path) == "string" and trim(it.path:match("([^/\\]+)$")) or nil
                local caption = type(it.text) == "string" and trim(it.text) or nil
                local img_text
                if img_name then
                    img_text = "🖼 " .. img_name
                    if caption and caption ~= img_name then
                        img_text = img_text .. "\n\n" .. escapeCanvasLines(caption)
                    end
                elseif caption then
                    img_text = "🖼 " .. escapeCanvasLines(caption)
                else
                    img_text = "🖼 image"
                end
                pushNode({
                    id = nid .. "-t", type = "text",
                    text = img_text,
                    x = x, y = y, width = w, height = h,
                    color = it.color,
                }, it.id)
            end
        end
        -- unknown kinds are skipped
    end

    local pair_count = {}
    for __, st in ipairs(type(board) == "table" and board.strings or {}) do
        local fn = node_id_by_item[st.a]
        local tn = node_id_by_item[st.b]
        local na, nb = fn and node_by_id[fn], tn and node_by_id[tn]
        if na and nb and fn ~= tn then
            local ka, kb = tostring(st.a), tostring(st.b)
            local pk = ka .. "\31" .. kb
            pair_count[pk] = (pair_count[pk] or 0) + 1
            local fside, tside
            if ctx.edge_anchor == "top" then
                fside, tside = "top", "top"
            else
                fside, tside = facingEdgeSides(na, nb)
            end
            edges[#edges + 1] = {
                id = "td-e-" .. ka .. "-" .. kb .. "-" .. tostring(pair_count[pk]),
                fromNode = fn,
                fromSide = fside,
                fromEnd = "none",
                toNode = tn,
                toSide = tside,
                toEnd = "none",
                color = st.color,
                label = st.label,
            }
        end
    end

    return { nodes = nodes, edges = edges }
end

local function isTdCanvasId(id)
    return type(id) == "string" and id:sub(1, 3) == "td-"
end

local function twinCanvasId(id)
    if type(id) ~= "string" then return nil end
    if id:sub(-2) == "-t" then
        return id:sub(1, -3)
    end
    if id:match("^td%-quote%-") or id:match("^td%-image%-") then
        return id .. "-t"
    end
    return nil
end

local function canvasNodeDigest(n)
    return md5(table.concat({
        tostring(n.type or ""),
        tostring(n.x or 0), tostring(n.y or 0),
        tostring(n.width or 0), tostring(n.height or 0),
        tostring(n.color or ""),
        tostring(n.text or ""),
        tostring(n.file or ""),
        tostring(n.subpath or ""),
    }, "\31"))
end

local function canvasEdgeDigest(e)
    return md5(table.concat({
        tostring(e.fromNode or ""), tostring(e.toNode or ""),
        tostring(e.fromSide or ""), tostring(e.toSide or ""),
        -- JSON Canvas 1.0 defaults: fromEnd "none", toEnd "arrow".
        -- Obsidian omits a default it rewrites, so compare the canonical
        -- value, not the presence of the key.
        tostring(e.fromEnd or "none"), tostring(e.toEnd or "arrow"),
        tostring(e.color or ""), tostring(e.label or ""),
    }, "\31"))
end

local function canvasNodeGeom(n)
    return tostring(n.x or 0) .. "," .. tostring(n.y or 0)
        .. "," .. tostring(n.width or 0) .. "," .. tostring(n.height or 0)
end

local function canvasNodeSnap(n, user_moved, user_recolored, kept, user_text)
    return {
        d = canvasNodeDigest(n),
        g = canvasNodeGeom(n),
        c = tostring(n.color or ""),
        ug = user_moved and true or nil,
        uc = user_recolored and true or nil,
        t = md5(tostring(n.text or "")),
        ut = user_text and true or nil,
        kept = kept and true or nil,
    }
end

local function canvasEdgeSides(e)
    return tostring(e.fromSide or "") .. ":" .. tostring(e.toSide or "")
end

local function canvasEdgeEnds(e)
    return tostring(e.fromEnd or "none") .. ":" .. tostring(e.toEnd or "arrow")
end

local function canvasEdgeSnap(e, user_recolored, user_sided, kept, user_labeled, user_ended)
    return {
        d = canvasEdgeDigest(e),
        c = tostring(e.color or ""),
        s = canvasEdgeSides(e),
        e = canvasEdgeEnds(e),
        uc = user_recolored and true or nil,
        us = user_sided and true or nil,
        l = tostring(e.label or ""),
        ul = user_labeled and true or nil,
        ue = user_ended and true or nil,
        kept = kept and true or nil,
    }
end

local function snapDigest(entry)
    return type(entry) == "table" and entry.d or entry
end

local function shallowCopy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function isCallable(fn)
    if type(fn) == "function" then
        return true
    end
    local mt = (type(fn) == "table" or type(fn) == "userdata") and getmetatable(fn) or nil
    return type(mt) == "table" and mt.__call ~= nil
end

local function stripJsonNulls(t, null_val, depth)
    if type(t) ~= "table" or (depth or 0) > 16 then
        return t
    end
    for k, v in pairs(t) do
        if v == null_val or type(v) == "function" or type(v) == "userdata" then
            t[k] = nil
        elseif type(v) == "table" then
            stripJsonNulls(v, null_val, (depth or 0) + 1)
        end
    end
    return t
end

local function decodeCanvas(str)
    if type(str) ~= "string" or str == "" then
        return nil
    end
    if str:sub(1, 3) == "\239\187\191" then
        str = str:sub(4)
    end
    local ok_j, json = pcall(require, "json")
    if not ok_j or type(json) ~= "table" or not isCallable(json.decode) then
        return nil
    end
    local ok_d, dec = pcall(json.decode, str)
    if not ok_d or type(dec) ~= "table"
            or (dec.nodes ~= nil and type(dec.nodes) ~= "table")
            or (dec.edges ~= nil and type(dec.edges) ~= "table") then
        return nil
    end
    local null_val = type(json.util) == "table" and json.util.null or nil
    return stripJsonNulls(dec, null_val, 0)
end
handwritten.decodeCanvas = decodeCanvas

--- Merge a fresh JSON Canvas into an existing `.canvas` string, preserving user
-- positions, sizes, colors, custom nodes/edges, and deletions.
-- `opts` may carry `local_canvas`, `local_snap` and `cloud_snap`: on a merge
-- against a copy pulled from the cloud, it keeps the local-only nodes and edges
-- that were never uploaded (see the extra-node loops below).
-- `keep_unsynced_local` also stops a node or edge missing from a cloud base
-- this device never uploaded from being read as a deletion.
-- Returns `merged_canvas, new_snapshot, info`. On invalid JSON returns `nil, prev_snap, { invalid_json = true }`.
local function urlDecodeHex(s)
    return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

--- Collect basenames of drawing/image files referenced by a `.canvas` JSON
-- string (both `type="file"` nodes and `![[...]]` / `![...](...)` embeds).
function handwritten.canvasReferencedNames(canvas_str, out)
    local names = type(out) == "table" and out or {}
    local dec = decodeCanvas(canvas_str)
    if not dec then
        return names
    end
    local function addTarget(raw)
        if type(raw) ~= "string" or raw == "" then return end
        local clean = raw:gsub("[#|].*$", "")
        local leaf = clean:match("([^/\\]+)$") or clean
        if leaf ~= "" then
            names[leaf] = true
            local decoded = urlDecodeHex(leaf)
            if decoded ~= "" then
                names[decoded] = true
            end
        end
    end
    for __, n in ipairs(type(dec.nodes) == "table" and dec.nodes or {}) do
        if type(n) == "table" then
            if n.type == "file" and type(n.file) == "string" then
                addTarget(n.file)
            elseif n.type == "text" and type(n.text) == "string" then
                for target in n.text:gmatch("!%[%[([^%]]+)%]%]") do
                    addTarget(target)
                end
                for target in n.text:gmatch("!%[[^%]]*%]%(([^%)]+)%)") do
                    addTarget(target)
                end
            end
        end
    end
    return names
end

function handwritten.mergeCanvas(existing_str, fresh, prev_snap, opts)
    local snap_nodes = type(prev_snap) == "table" and type(prev_snap.nodes) == "table" and prev_snap.nodes or {}
    local snap_edges = type(prev_snap) == "table" and type(prev_snap.edges) == "table" and prev_snap.edges or {}
    local fresh_nodes = type(fresh) == "table" and type(fresh.nodes) == "table" and fresh.nodes or {}
    local fresh_edges = type(fresh) == "table" and type(fresh.edges) == "table" and fresh.edges or {}
    local local_canvas = type(opts) == "table" and opts.local_canvas or nil
    local local_snap = type(opts) == "table" and type(opts.local_snap) == "table" and opts.local_snap or nil
    local cloud_snap = type(opts) == "table" and type(opts.cloud_snap) == "table" and opts.cloud_snap or nil
    -- The base is a copy pulled from the cloud but this device never uploaded:
    -- a node missing from it may simply be pending, not deleted elsewhere.
    local keep_unsynced_local = type(opts) == "table" and opts.keep_unsynced_local == true
    local valid_block_ids = type(opts) == "table" and type(opts.valid_block_ids) == "table" and opts.valid_block_ids or nil
    local fallback_quotes = type(opts) == "table" and type(opts.fallback_quotes) == "table" and opts.fallback_quotes or nil

    local parsed
    if type(existing_str) == "string" and existing_str ~= "" then
        parsed = decodeCanvas(existing_str)
        if not parsed then
            return nil, prev_snap, { invalid_json = true }
        end
    end
    local local_dec = decodeCanvas(local_canvas)

    local new_snap = { nodes = {}, edges = {} }
    if not parsed then
        for __, n in ipairs(fresh_nodes) do
            if isTdCanvasId(n.id) then new_snap.nodes[n.id] = canvasNodeSnap(n) end
        end
        for __, e in ipairs(fresh_edges) do
            if isTdCanvasId(e.id) then new_snap.edges[e.id] = canvasEdgeSnap(e) end
        end
        return { nodes = fresh_nodes, edges = fresh_edges }, new_snap, { invalid_json = false }
    end

    local fresh_node_by_id = {}
    for __, n in ipairs(fresh_nodes) do
        if n.id then fresh_node_by_id[n.id] = n end
    end
    local fresh_edge_by_id = {}
    for __, e in ipairs(fresh_edges) do
        if e.id then fresh_edge_by_id[e.id] = e end
    end
    local cloud_node_ids, cloud_edge_ids = {}, {}
    for __, ex in ipairs(parsed.nodes or {}) do
        if type(ex) == "table" and ex.id then cloud_node_ids[ex.id] = true end
    end
    for __, ex in ipairs(parsed.edges or {}) do
        if type(ex) == "table" and ex.id then cloud_edge_ids[ex.id] = true end
    end
    local local_node_ids, local_edge_ids
    if local_dec then
        local_node_ids, local_edge_ids = {}, {}
        for __, ln in ipairs(type(local_dec.nodes) == "table" and local_dec.nodes or {}) do
            if type(ln) == "table" and ln.id then local_node_ids[ln.id] = true end
        end
        for __, le in ipairs(type(local_dec.edges) == "table" and local_dec.edges or {}) do
            if type(le) == "table" and le.id then local_edge_ids[le.id] = true end
        end
    end

    local merged_nodes, placed_nodes, kept_node_ids, id_remap = {}, {}, {}, {}
    for __, ex in ipairs(parsed.nodes or {}) do
        if type(ex) == "table" and ex.id then
            if not isTdCanvasId(ex.id) then
                merged_nodes[#merged_nodes + 1] = ex
                kept_node_ids[ex.id] = true
            else
                local fn = fresh_node_by_id[ex.id]
                if not fn then
                    local twin = twinCanvasId(ex.id)
                    if twin and not placed_nodes[twin] then
                        fn = fresh_node_by_id[twin]
                    end
                end
                if fn then
                    -- 3-way merge: once the user edits geometry/color in Obsidian,
                    -- keep their choice across all future exports; otherwise apply
                    -- fresh geometry/color from Ink Away on every export
                    local prev = snap_nodes[ex.id] or snap_nodes[fn.id]
                    local user_moved = type(prev) == "table" and (prev.ug == true
                        or (prev.g ~= nil and canvasNodeGeom(ex) ~= prev.g))
                    local user_recolored = type(prev) == "table" and (prev.uc == true
                        or (prev.c ~= nil and tostring(ex.color or "") ~= prev.c))
                    -- same rule for the text of stickies and titles
                    local user_text = type(prev) == "table"
                        and ex.type == "text" and fn.type == "text"
                        and (prev.ut == true or (prev.t ~= nil
                            and md5(tostring(ex.text or "")) ~= prev.t))
                        and ex.text ~= fn.text
                    local m = shallowCopy(ex)
                    m.id = fn.id
                    m.type = fn.type
                    if not user_text then
                        m.text = fn.text
                    end
                    m.file = fn.file
                    m.subpath = fn.subpath
                    if not user_moved then
                        m.x, m.y, m.width, m.height = fn.x, fn.y, fn.width, fn.height
                    end
                    if not user_recolored then
                        m.color = fn.color
                    end
                    if fn.id ~= ex.id then
                        id_remap[ex.id] = fn.id
                    end
                    merged_nodes[#merged_nodes + 1] = m
                    placed_nodes[fn.id] = true
                    kept_node_ids[fn.id] = true
                    new_snap.nodes[fn.id] = canvasNodeSnap(m, user_moved, user_recolored, false, user_text)
                else
                    -- removed from board: keep permanently if the user ever modified it
                    local prev = snap_nodes[ex.id]
                    local prev_d = snapDigest(prev)
                    local user_touched = (type(prev) == "table" and (prev.ug or prev.uc or prev.ut or prev.kept))
                        or (prev_d and canvasNodeDigest(ex) ~= prev_d)
                    if user_touched then
                        local m = shallowCopy(ex)
                        local dead_hid = m.type == "file" and type(m.subpath) == "string"
                            and m.subpath:match("^#%^(hl%-[%w%-]+)$") or nil
                        if dead_hid and valid_block_ids and not valid_block_ids[dead_hid] then
                            if m.id:sub(-2) ~= "-t" then
                                m.id = m.id .. "-t"
                                id_remap[ex.id] = m.id
                            end
                            m.type = "text"
                            m.file = nil
                            m.subpath = nil
                            local q = fallback_quotes and fallback_quotes[dead_hid] or nil
                            m.text = "⚠ " .. (q or "Removed highlight")
                        elseif m.type == "text" and type(m.text) == "string" and m.text:sub(1, 4) ~= "⚠ " then
                            m.text = "⚠ " .. m.text
                        end
                        merged_nodes[#merged_nodes + 1] = m
                        kept_node_ids[m.id] = true
                        new_snap.nodes[m.id] = canvasNodeSnap(m,
                            type(prev) == "table" and prev.ug,
                            type(prev) == "table" and prev.uc,
                            true, type(prev) == "table" and prev.ut)
                    end
                end
            end
        end
    end

    for __, fn in ipairs(fresh_nodes) do
        if fn.id and not placed_nodes[fn.id] then
            local twin = twinCanvasId(fn.id)
            local prev = snap_nodes[fn.id] or (twin and snap_nodes[twin])
            -- A missing cloud anchor cannot prove a node was deleted
            -- elsewhere, but the local canvas still can: a node this device
            -- already dropped stays deleted. Only unsynced work survives.
            -- (When the caller passes no local canvas, `fresh` IS the local
            -- canvas, so everything in it is still present by definition.)
            local in_local = not local_node_ids or local_node_ids[fn.id] or (twin and local_node_ids[twin])
            if prev and not (keep_unsynced_local and in_local) then
                -- previously exported and deleted by the user: keep deleted
                new_snap.nodes[fn.id] = prev
            else
                merged_nodes[#merged_nodes + 1] = shallowCopy(fn)
                kept_node_ids[fn.id] = true
                new_snap.nodes[fn.id] = canvasNodeSnap(fn,
                    type(prev) == "table" and prev.ug,
                    type(prev) == "table" and prev.uc,
                    type(prev) == "table" and prev.kept,
                    type(prev) == "table" and prev.ut)
            end
        end
    end

    -- A cloud copy pulled from another device cannot know about local-only
    -- nodes (or a local ⚠ card) that were never uploaded: keep them instead
    -- of dropping them. A node that WAS uploaded and is now gone from the
    -- cloud copy was deleted elsewhere, and stays deleted.
    if local_dec then
        for __, ln in ipairs(type(local_dec.nodes) == "table" and local_dec.nodes or {}) do
            local id = type(ln) == "table" and ln.id
            local twin = id and twinCanvasId(id) or nil
            if id and not id_remap[id] and not fresh_node_by_id[id]
                    and not (twin and fresh_node_by_id[twin])
                    and not cloud_node_ids[id] and not (twin and cloud_node_ids[twin]) then
                local in_cloud_snap = type(cloud_snap) == "table"
                    and type(cloud_snap.nodes) == "table"
                    and (cloud_snap.nodes[id] ~= nil or (twin and cloud_snap.nodes[twin] ~= nil))
                if not in_cloud_snap then
                    merged_nodes[#merged_nodes + 1] = ln
                    kept_node_ids[id] = true
                    local prev = type(local_snap) == "table" and type(local_snap.nodes) == "table"
                        and local_snap.nodes[id] or nil
                    if type(prev) == "table" then
                        -- flags and the ⚠ marker are the local device's, not fresh ones
                        new_snap.nodes[id] = shallowCopy(prev)
                    else
                        new_snap.nodes[id] = canvasNodeSnap(ln)
                    end
                end
            end
        end
    end

    local merged_edges, placed_edges = {}, {}
    for __, ex in ipairs(parsed.edges or {}) do
        local fn_id = type(ex) == "table" and (id_remap[ex.fromNode] or ex.fromNode) or nil
        local tn_id = type(ex) == "table" and (id_remap[ex.toNode] or ex.toNode) or nil
        if type(ex) == "table" and ex.id and kept_node_ids[fn_id] and kept_node_ids[tn_id] then
            if not isTdCanvasId(ex.id) then
                if fn_id ~= ex.fromNode or tn_id ~= ex.toNode then
                    local me = shallowCopy(ex)
                    me.fromNode, me.toNode = fn_id, tn_id
                    merged_edges[#merged_edges + 1] = me
                else
                    merged_edges[#merged_edges + 1] = ex
                end
            else
                local fe = fresh_edge_by_id[ex.id]
                if fe then
                    local prev = snap_edges[ex.id]
                    local user_recolored = type(prev) == "table" and (prev.uc == true
                        or (prev.c ~= nil and tostring(ex.color or "") ~= prev.c))
                    local user_sided = type(prev) == "table" and (prev.us == true
                        or (prev.s ~= nil and canvasEdgeSides(ex) ~= prev.s))
                    -- same rule for arrowheads: a key Obsidian omits is the
                    -- JSON Canvas default, not an absent value
                    local user_ended = type(prev) == "table" and (prev.ue == true
                        or (prev.e ~= nil and canvasEdgeEnds(ex) ~= prev.e))
                    local user_labeled = type(prev) == "table" and (prev.ul == true
                        or (prev.l ~= nil and tostring(ex.label or "") ~= prev.l))
                        and tostring(ex.label or "") ~= tostring(fe.label or "")
                    local m = shallowCopy(ex)
                    m.fromNode = fe.fromNode
                    m.toNode = fe.toNode
                    if not user_ended then
                        m.fromEnd = fe.fromEnd
                        m.toEnd = fe.toEnd
                    end
                    if not user_labeled then
                        m.label = fe.label
                    end
                    if not user_recolored then
                        m.color = fe.color
                    end
                    if not user_sided then
                        m.fromSide = fe.fromSide
                        m.toSide = fe.toSide
                    end
                    merged_edges[#merged_edges + 1] = m
                    placed_edges[ex.id] = true
                    new_snap.edges[ex.id] = canvasEdgeSnap(m, user_recolored, user_sided, false, user_labeled, user_ended)
                else
                    local prev = snap_edges[ex.id]
                    local prev_d = snapDigest(prev)
                    local user_touched = (type(prev) == "table" and (prev.uc or prev.us or prev.ul or prev.ue or prev.kept))
                        or (prev_d and canvasEdgeDigest(ex) ~= prev_d)
                    if user_touched then
                        local me = (fn_id ~= ex.fromNode or tn_id ~= ex.toNode) and shallowCopy(ex) or ex
                        if me ~= ex then me.fromNode, me.toNode = fn_id, tn_id end
                        merged_edges[#merged_edges + 1] = me
                        new_snap.edges[ex.id] = canvasEdgeSnap(me,
                            type(prev) == "table" and prev.uc,
                            type(prev) == "table" and prev.us,
                            true, type(prev) == "table" and prev.ul,
                            type(prev) == "table" and prev.ue)
                    end
                end
            end
        end
    end

    for __, fe in ipairs(fresh_edges) do
        if fe.id and not placed_edges[fe.id] and kept_node_ids[fe.fromNode] and kept_node_ids[fe.toNode] then
            local prev = snap_edges[fe.id]
            -- same rule as the nodes above: without a cloud anchor, only an
            -- edge still present in the local canvas counts as unsynced
            if prev and not (keep_unsynced_local and (not local_edge_ids or local_edge_ids[fe.id])) then
                new_snap.edges[fe.id] = prev
            else
                merged_edges[#merged_edges + 1] = fe
                new_snap.edges[fe.id] = canvasEdgeSnap(fe,
                    type(prev) == "table" and prev.uc,
                    type(prev) == "table" and prev.us,
                    type(prev) == "table" and prev.kept,
                    type(prev) == "table" and prev.ul,
                    type(prev) == "table" and prev.ue)
            end
        end
    end

    -- same rule for local-only edges: keep them only while both endpoints
    -- are still in the merged canvas
    if local_dec then
        for __, le in ipairs(type(local_dec.edges) == "table" and local_dec.edges or {}) do
            local id = type(le) == "table" and le.id
            local lfn = type(le) == "table" and (id_remap[le.fromNode] or le.fromNode) or nil
            local ltn = type(le) == "table" and (id_remap[le.toNode] or le.toNode) or nil
            if id and not fresh_edge_by_id[id] and not cloud_edge_ids[id]
                    and kept_node_ids[lfn] and kept_node_ids[ltn] then
                local in_cloud_snap = type(cloud_snap) == "table"
                    and type(cloud_snap.edges) == "table" and cloud_snap.edges[id] ~= nil
                if not in_cloud_snap then
                    local mle = (lfn ~= le.fromNode or ltn ~= le.toNode) and shallowCopy(le) or le
                    if mle ~= le then mle.fromNode, mle.toNode = lfn, ltn end
                    merged_edges[#merged_edges + 1] = mle
                    local prev = type(local_snap) == "table" and type(local_snap.edges) == "table"
                        and local_snap.edges[id] or nil
                    if type(prev) == "table" then
                        new_snap.edges[id] = shallowCopy(prev)
                    else
                        new_snap.edges[id] = canvasEdgeSnap(mle)
                    end
                end
            end
        end
    end

    -- A passage card's handwriting is a companion node (`td-cardink-<id>`)
    -- sitting inside the card (`td-quote-<id>`): when the user drags the card
    -- in Obsidian, move the handwriting by the same amount. A card ink the
    -- user positioned by hand keeps its own place.
    local merged_node_by_id = {}
    for __, n in ipairs(merged_nodes) do
        if type(n) == "table" and n.id then merged_node_by_id[n.id] = n end
    end
    for __, n in ipairs(merged_nodes) do
        local item_id = type(n) == "table" and type(n.id) == "string"
            and n.id:match("^td%-cardink%-(.+)$")
        if item_id then
            local fn_ink = fresh_node_by_id[n.id]
            local fn_owner = fresh_node_by_id["td-quote-" .. item_id]
            local m_owner = merged_node_by_id["td-quote-" .. item_id]
            local cur_snap = new_snap.nodes[n.id]
            local user_moved_ink = type(cur_snap) == "table" and cur_snap.ug == true
            if fn_ink and fn_owner and m_owner and not user_moved_ink then
                local dx = (tonumber(m_owner.x) or 0) - (tonumber(fn_owner.x) or 0)
                local dy = (tonumber(m_owner.y) or 0) - (tonumber(fn_owner.y) or 0)
                if dx ~= 0 or dy ~= 0 then
                    n.x = (tonumber(n.x) or 0) + dx
                    n.y = (tonumber(n.y) or 0) + dy
                    if type(cur_snap) == "table" then
                        -- store the shifted geometry, or the next merge reads
                        -- it as a manual move and stops following the card
                        cur_snap.d = canvasNodeDigest(n)
                        cur_snap.g = canvasNodeGeom(n)
                    end
                end
            end
        end
    end

    return { nodes = merged_nodes, edges = merged_edges }, new_snap, { invalid_json = false }
end

--- After a merge based on the last uploaded snapshot, keep the "edited by
-- the user" flags this device already knew about.
function handwritten.carryCanvasFlags(snap, local_snap)
    if type(snap) ~= "table" or type(local_snap) ~= "table" then return snap end
    for section, flags in pairs({ nodes = { "ug", "uc", "ut" }, edges = { "uc", "us", "ul", "ue" } }) do
        local from = type(local_snap[section]) == "table" and local_snap[section] or {}
        for id, entry in pairs(type(snap[section]) == "table" and snap[section] or {}) do
            local old = from[id]
            if type(entry) == "table" and type(old) == "table" then
                for __, k in ipairs(flags) do
                    entry[k] = entry[k] or old[k]
                end
            end
        end
    end
    return snap
end

--- Whether an on-disk `.canvas` or its snapshot carries user edits (custom
-- nodes/edges, modified flags, or deleted board nodes/edges). Used to migrate
-- legacy beta records written before `canvas_preserved` existed.
function handwritten.canvasHasUserEdits(canvas_str, snap)
    local sn = type(snap) == "table" and type(snap.nodes) == "table" and snap.nodes or nil
    local se = type(snap) == "table" and type(snap.edges) == "table" and snap.edges or nil
    if sn then
        for __, v in pairs(sn) do
            if type(v) == "table" and (v.ug or v.uc or v.ut or v.kept) then
                return true
            end
        end
    end
    if se then
        for __, v in pairs(se) do
            if type(v) == "table" and (v.uc or v.us or v.ul or v.ue or v.kept) then
                return true
            end
        end
    end
    local dec = decodeCanvas(canvas_str)
    if not dec then
        return false
    end
    local seen_n, seen_e = {}, {}
    for __, n in ipairs(type(dec.nodes) == "table" and dec.nodes or {}) do
        if type(n) == "table" and n.id then
            if not isTdCanvasId(n.id) then return true end
            seen_n[n.id] = true
        end
    end
    for __, e in ipairs(type(dec.edges) == "table" and dec.edges or {}) do
        if type(e) == "table" and e.id then
            if not isTdCanvasId(e.id) then return true end
            seen_e[e.id] = true
        end
    end
    if sn then
        for id in pairs(sn) do
            if not seen_n[id] then return true end
        end
    end
    if se then
        for id in pairs(se) do
            if not seen_e[id] then return true end
        end
    end
    return false
end

--- Merge and atomically write a `.canvas` file. On invalid existing JSON, backs
-- it up to `.bak.1` (safety copy, never touching parked `.bak`) and refuses to
-- overwrite. `opts` is forwarded to mergeCanvas.
function handwritten.writeCanvas(path, existing_str, fresh, prev_snap, opts)
    local merged, new_snap, info = handwritten.mergeCanvas(existing_str, fresh, prev_snap, opts)
    if not merged then
        if type(existing_str) == "string" and existing_str ~= "" then
            shared.keepSafety(path, existing_str)
        end
        logger.warn("tomedown: invalid canvas JSON, backed up to .bak.1:", path)
        return false, prev_snap, nil, info
    end
    local encoded = handwritten.encodeCanvas(merged)
    local on_disk = readFileBytes(path)
    if on_disk == encoded then
        return true, new_snap, encoded, { invalid_json = false, unchanged = true }
    end
    local target_dir = path:match("^(.*)/[^/]+$")
    if target_dir then
        util.makePath(target_dir)
    end
    local ok = shared.replaceFile(path, encoded)
    return ok, new_snap, encoded, { invalid_json = false, unchanged = false }
end

return handwritten
