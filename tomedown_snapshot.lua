--[[
Area and equation snapshot extraction for tomedown.koplugin.

Renders high-DPI PNG crops of PDF/DjVu/CBZ highlight regions (area
highlights, equations, or all highlights depending on `snapshot_mode`)
into the export `snapshots/` folder.

Ownership & safety:
- Never calls `Document:drawPagePart` or `Document:renderPage`, because
  those return a `TileCacheItem.bb` owned by `DocCache`. Instead,
  allocates its own `Blitbuffer`, renders via `page:draw`, writes PNG
  atomically, and frees its own `Blitbuffer` in guaranteed cleanup.
- Pure helpers at the top avoid FFI/KOReader UI dependencies at require
  time so unit tests run in plain Lua / LuaJIT.
]]

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local shared = require("tomedown_shared")
local util = require("util")

local snapshot = {}

local DEFAULT_FOLDER = "snapshots"
local MAX_WIDTH = 1200
local MAX_HEIGHT = 1200
local MIN_ZOOM = 2.0
local MAX_ZOOM = 4.0
local PADDING_PT = 6

snapshot.DEFAULT_FOLDER = DEFAULT_FOLDER
snapshot.MAX_WIDTH = MAX_WIDTH
snapshot.MAX_HEIGHT = MAX_HEIGHT
snapshot.MIN_ZOOM = MIN_ZOOM
snapshot.MAX_ZOOM = MAX_ZOOM
snapshot.PADDING_PT = PADDING_PT

--- Compute the union bounding box `{ x, y, w, h }` of an array of pboxes.
function snapshot.unionRect(pboxes)
    if type(pboxes) ~= "table" or #pboxes == 0 then
        return nil
    end
    local min_x, min_y, max_x, max_y
    for __, b in ipairs(pboxes) do
        if type(b) == "table" then
            local x = tonumber(b.x)
            local y = tonumber(b.y)
            local w = tonumber(b.w)
            local h = tonumber(b.h)
            if x and y and w and h and w > 0 and h > 0 then
                if not min_x or x < min_x then min_x = x end
                if not min_y or y < min_y then min_y = y end
                if not max_x or (x + w) > max_x then max_x = x + w end
                if not max_y or (y + h) > max_y then max_y = y + h end
            end
        end
    end
    if not min_x then
        return nil
    end
    return {
        x = min_x,
        y = min_y,
        w = max_x - min_x,
        h = max_y - min_y,
    }
end

--- Deterministic 8-char hex ID for a page number and union rect.
function snapshot.id(pageno, rect)
    local p = tonumber(pageno)
    if not p or type(rect) ~= "table" then
        return nil
    end
    local x = tonumber(rect.x)
    local y = tonumber(rect.y)
    local w = tonumber(rect.w)
    local h = tonumber(rect.h)
    if not (x and y and w and h and w > 0 and h > 0) then
        return nil
    end
    local raw = string.format("%d:%.1f:%.1f:%.1f:%.1f", math.floor(p), x, y, w, h)
    return md5(raw):sub(1, 8)
end

--- Heuristic detector for garbled or equation-like PDF text extractions.
function snapshot.isSuspectMath(text)
    if type(text) ~= "string" or text == "" then
        return false
    end

    -- Rule 1: U+FFFD replacement char, Private Use Area (U+E000..U+F8FF),
    -- math Unicode blocks (arrows U+2190..U+21FF, math ops U+2200..U+22FF,
    -- super/subscripts U+2070..U+209F, Greek U+0391..U+03C9,
    -- math alphanumerics U+1D400..U+1D7FF), or ± × ÷.
    if text:find("\239\191\189", 1, true)
            or text:find("\239[\128-\163][\128-\191]")
            or text:find("\226[\134-\139][\128-\191]")
            or text:find("\226\129[\176-\191]")
            or text:find("\226\130[\128-\159]")
            or text:find("\206[\145-\191]")
            or text:find("\207[\128-\137]")
            or text:find("\240\157[\144-\159][\128-\191]")
            or text:find("\194\177", 1, true)
            or text:find("\195\151", 1, true)
            or text:find("\195\183", 1, true) then
        return true
    end

    -- Rule 2: TeX commands or explicit formula superscript/subscript notation.
    if text:find("\\[A-Za-z]+") or text:find("[%w%)%]][%^_][%{%w%-%+]") then
        return true
    end

    local is_url = text:find("://", 1, true) ~= nil or text:find("%?%w+=") ~= nil

    -- Rule 3: High math-operator density (excluding URLs and ISO dates/times).
    if not is_url
            and not text:find("^%d%d%d%d%-%d%d%-%d%d")
            and not text:find("^%d%d:%d%d") then
        local ops = 0
        for __ in text:gmatch("[%+%-%*%/%=%<%>%^%|%~%(%)%[%]%{%}]") do
            ops = ops + 1
        end
        if ops >= 3 then
            local non_space = 0
            for __ in text:gmatch("%S") do
                non_space = non_space + 1
            end
            if non_space > 0 and (ops / non_space) >= 0.25 then
                return true
            end
        end
    end

    -- Rule 4: Short `=` equations (e.g. `E = mc2`, `a + b = c`, `y = mx + b`).
    if #text <= 80 and not is_url and text:find("[%w%)%]]%s*=%s*[%w%(%[%-+]") then
        local lhs = text:match("^(.-)%s*=")
        if lhs and #lhs <= 25 and not lhs:find("[%.%!%?]") then
            return true
        end
    end

    return false
end

--- Whether annotation `a` needs a snapshot under `mode` ("off"|"auto"|"all").
function snapshot.wanted(a, mode)
    if mode ~= "auto" and mode ~= "all" then
        return false
    end
    if type(a) ~= "table" or a.handwritten then
        return false
    end
    if not (a.snap_src and tonumber(a.snap_src.page) and snapshot.unionRect(a.snap_src.pboxes)) then
        return false
    end
    if mode == "all" then
        return true
    end
    return a.area == true or snapshot.isSuspectMath(a.text)
end

--- Vault-relative POSIX path of a snapshot PNG.
function snapshot.relPath(leaf, pageno, snap_id, folder)
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local safe_id = tostring(snap_id or ""):gsub("[^%w_%-]", "")
    return sub .. "/" .. tostring(leaf or "book") .. "-p" .. tostring(math.floor(pageno)) .. "-" .. safe_id .. ".png"
end

--- Whether `path` sits inside `dir .. "/" .. folder .. "/"`.
function snapshot.isSnapshotPath(path, dir, folder)
    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local prefix = dir .. "/" .. sub .. "/"
    return type(path) == "string" and path:sub(1, #prefix) == prefix
end

--- Strict filename match for pruning: `<leaf>-p<page>-<hex>.png`.
function snapshot.matchesBookFile(entry, leaf)
    if type(entry) ~= "string" or type(leaf) ~= "string" or leaf == "" then
        return false
    end
    local esc = leaf:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    return entry:match("^" .. esc .. "%-p%d+%-[0-9a-f]+%.png$") ~= nil
end

--- Render a rectangular region of `pageno` from `doc` to `abs_target` (PNG).
-- Allocates and frees its own Blitbuffer; never borrows from DocCache.
function snapshot.renderRegion(doc, pageno, rect, abs_target)
    if not doc or doc.is_locked or not doc._document
            or type(doc._document.openPage) ~= "function" then
        return false
    end
    local p = math.floor(tonumber(pageno) or 0)
    if p < 1 then
        return false
    end
    if type(doc.getPageCount) == "function" then
        local ok_cnt, cnt = pcall(doc.getPageCount, doc)
        if ok_cnt and type(cnt) == "number" and p > cnt then
            return false
        end
    end
    if type(rect) ~= "table" then
        return false
    end

    local Blitbuffer = require("ffi/blitbuffer")
    local DrawContext = require("ffi/drawcontext")

    local prev_color = doc.render_color
    local page, bb
    local tmp_path = abs_target .. ".tmp"

    local ok, err = pcall(function()
        doc.render_color = true
        if doc._document.setColorRendering then
            pcall(doc._document.setColorRendering, doc._document, true)
        end

        page = doc._document:openPage(p)
        if not page then
            error("openPage returned nil")
        end

        local dc_null = doc.dc_null or DrawContext.new()
        local pw, ph = page:getSize(dc_null)
        pw = tonumber(pw) or 0
        ph = tonumber(ph) or 0
        if pw <= 0 or ph <= 0 then
            error("invalid page size")
        end

        local rx0 = math.max(0, rect.x - PADDING_PT)
        local ry0 = math.max(0, rect.y - PADDING_PT)
        local rx1 = math.min(pw, rect.x + rect.w + PADDING_PT)
        local ry1 = math.min(ph, rect.y + rect.h + PADDING_PT)
        local rw = rx1 - rx0
        local rh = ry1 - ry0
        if rw <= 0 or rh <= 0 then
            error("empty padded rect")
        end

        local zoom = MAX_ZOOM
        if rw * zoom > MAX_WIDTH then
            zoom = MAX_WIDTH / rw
        end
        if rh * zoom > MAX_HEIGHT then
            zoom = math.min(zoom, MAX_HEIGHT / rh)
        end
        zoom = math.max(1.0, math.min(MAX_ZOOM, zoom))
        if rw * MIN_ZOOM <= MAX_WIDTH and rh * MIN_ZOOM <= MAX_HEIGHT then
            zoom = math.max(MIN_ZOOM, zoom)
        end

        local out_w = math.max(1, math.floor(rw * zoom + 0.5))
        local out_h = math.max(1, math.floor(rh * zoom + 0.5))
        local sx = math.floor(rx0 * zoom + 0.5)
        local sy = math.floor(ry0 * zoom + 0.5)

        local bb_type = doc.color_bb_type or Blitbuffer.TYPE_BBRGB32
        bb = Blitbuffer.new(out_w, out_h, bb_type)
        if not bb then
            error("Blitbuffer.new failed")
        end
        if bb.fill and Blitbuffer.COLOR_WHITE then
            bb:fill(Blitbuffer.COLOR_WHITE)
        end

        local dc = DrawContext.new()
        dc:setZoom(zoom)
        page:draw(dc, bb, sx, sy, 0)

        local target_dir = abs_target:match("^(.*)/[^/]+$")
        if target_dir then
            util.makePath(target_dir)
        end
        local ok_w = bb:writeToFile(tmp_path, "png")
        if not ok_w or lfs.attributes(tmp_path, "mode") ~= "file" then
            error("writeToFile failed")
        end
        os.remove(abs_target)
        local ok_ren, ren_err = os.rename(tmp_path, abs_target)
        if not ok_ren then
            error("rename failed: " .. tostring(ren_err))
        end
    end)

    if page then
        pcall(page.close, page)
    end
    if bb then
        pcall(bb.free, bb)
    end
    doc.render_color = prev_color
    if doc._document and doc._document.setColorRendering then
        pcall(doc._document.setColorRendering, doc._document, prev_color)
    end
    if not ok then
        os.remove(tmp_path)
        logger.warn("tomedown: snapshot render failed:", abs_target, err)
        return false
    end
    return lfs.attributes(abs_target, "mode") == "file"
end

local function defaultOpenDocument(file)
    local ok_dr, DocumentRegistry = pcall(require, "document/documentregistry")
    if not (ok_dr and DocumentRegistry and type(DocumentRegistry.openDocument) == "function") then
        return nil
    end
    local ok_doc, doc = pcall(DocumentRegistry.openDocument, DocumentRegistry, file)
    if not ok_doc or not doc then
        return nil
    end
    if doc.is_locked then
        pcall(doc.close, doc)
        return nil
    end
    return doc
end

--- Ensure PNG snapshots exist for wanted annotations in `book`.
-- @return written (table of abs paths), had_failure (boolean)
function snapshot.ensure(book, dir, folder, opts)
    opts = opts or {}
    local mode = opts.mode or "off"
    if mode ~= "auto" and mode ~= "all" then
        return {}, false
    end
    if type(book) ~= "table" or type(book.annotations) ~= "table" then
        return {}, false
    end

    local sub = (type(folder) == "string" and folder ~= "") and folder or DEFAULT_FOLDER
    local base = tostring(book.base or "book")
    local leaf = base:match("([^/]+)$") or base
    local in_subdir = base:find("/", 1, true) ~= nil

    local written = {}
    local active_files = {}
    local had_failure = false

    local doc = (opts.document and opts.document.file == book.file) and opts.document or nil
    local opened_doc
    local open_tried = false
    local render_fn = opts.render_fn or snapshot.renderRegion
    local open_fn = opts.open_document or defaultOpenDocument

    for __, a in ipairs(book.annotations) do
        if snapshot.wanted(a, mode) then
            local rect = snapshot.unionRect(a.snap_src.pboxes)
            local pageno = a.snap_src.page
            local sid = a.snap_id or snapshot.id(pageno, rect)
            if sid then
                local rel = snapshot.relPath(leaf, pageno, sid, sub)
                local abs_target = dir .. "/" .. rel
                local ok_file = lfs.attributes(abs_target, "mode") == "file"
                if not ok_file then
                    if not doc and not open_tried and book.file then
                        open_tried = true
                        opened_doc = open_fn(book.file)
                        doc = opened_doc
                    end
                    if doc and not doc.is_locked then
                        local ok_r, res = pcall(render_fn, doc, pageno, rect, abs_target)
                        ok_file = (ok_r == true) and (res == true)
                            and (lfs.attributes(abs_target, "mode") == "file")
                    end
                end
                if ok_file then
                    active_files[abs_target] = true
                    a.snapshot_vault_rel = rel
                    a.snapshot = in_subdir and ("../" .. rel) or rel
                    written[#written + 1] = abs_target
                else
                    had_failure = true
                end
            end
        end
    end

    if opened_doc then
        pcall(opened_doc.close, opened_doc)
    end

    local prune_all = (opts.prune == true) and not had_failure
    if prune_all then
        local queued = opts.queued_paths or {}
        local target_folder = dir .. "/" .. sub
        if lfs.attributes(target_folder, "mode") == "directory" then
            local ok_iter, iter, obj = pcall(lfs.dir, target_folder)
            if ok_iter and iter then
                for entry in iter, obj do
                    if snapshot.matchesBookFile(entry, leaf) then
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

    return written, had_failure
end

--- Remove uploaded snapshot files from the local transfer buffer.
function snapshot.deleteUploaded(paths, dir, folder)
    local removed = 0
    for __, path in ipairs(paths or {}) do
        if snapshot.isSnapshotPath(path, dir, folder) and os.remove(path) then
            removed = removed + 1
            logger.info("tomedown: uploaded snapshot removed:", path)
        end
    end
    return removed
end

--- Move an old snapshots folder to the new folder name and remove the old directory.
function snapshot.migrateFolder(dir, old_folder, new_folder)
    local ok = shared.migrateAssetFolder(dir, old_folder, new_folder,
        function(entry)
            return entry:lower():sub(-4) == ".png"
        end,
        function(src, dst)
            local ffiUtil = require("ffi/util")
            return ffiUtil.copyFile(src, dst)
        end)
    if ok then
        logger.info("tomedown: migrated snapshots folder from", old_folder, "to", new_folder)
    end
    return ok
end

return snapshot
