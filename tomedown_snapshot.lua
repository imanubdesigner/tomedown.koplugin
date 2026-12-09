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
local PADDING_PT = 2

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

-- True when `s` contains isolated math Greek symbols (and no Greek prose words).
local function hasMathGreek(s)
    if not s:find("[\206\207]") then
        return false
    end
    -- Accented Modern Greek, Polytonic Greek, or 3+ consecutive Greek letters = prose.
    if s:find("\206[\134-\143]")
            or s:find("\206[\172-\175]")
            or s:find("\207[\140-\142]")
            or s:find("\225[\188-\191][\128-\191]")
            or s:find("[\206\207][\128-\191][\206\207][\128-\191][\206\207][\128-\191]") then
        return false
    end
    local count = 0
    local i = 1
    local len = #s
    while i < len do
        local b1, b2 = s:byte(i, i + 1)
        local is_sym = false
        if b1 == 206 then
            is_sym = (b2 >= 145 and b2 <= 169) or (b2 >= 177 and b2 <= 191)
        elseif b1 == 207 then
            is_sym = (b2 >= 128 and b2 <= 137)
                or (b2 >= 145 and b2 <= 150)
                or b2 == 176 or b2 == 177 or b2 == 181
        end
        if is_sym then
            count = count + 1
            local prev = i > 1 and s:sub(i - 1, i - 1) or ""
            local nxt = (i + 2 <= len) and s:sub(i + 2, i + 2) or ""
            -- Attached to digit/letter (`2π`, `Δx`), exponent/subscript (`θ^2`, `α_1`, `σ²`),
            -- or function argument (`f(θ)`, `cos(α)`, without space before `(`).
            if prev:find("%w") or nxt:find("[%w%^_]")
                    or (nxt == "\194" and s:sub(i + 2, i + 3):find("^\194[\178\179]"))
                    or (prev == "(" and i >= 3 and s:sub(i - 2, i - 2):find("%w")) then
                return true
            end
            i = i + 2
        else
            i = i + 1
        end
    end
    if count == 0 then
        return false
    end
    if count >= 2 and #s <= 80 then
        return true
    end
    local no_hyph = s:gsub("(%a)%-(%a)", "%1%2")
    return no_hyph:find("[%+%-%*%/%=%<%>%^]") ~= nil
        or no_hyph:find("\194\177", 1, true) ~= nil
        or no_hyph:find("\195\151", 1, true) ~= nil
end

-- True when an arrow (`→`, `←`, `↔`, `->`, `<->`) connects math tokens rather than prose words.
local function hasMathArrow(p)
    for lhs, rhs in p:gmatch("(%S+)%s*\226\134[\144\146\148]%s*(%S+)") do
        local l_var = lhs:find("^[%(%[]*%a[:%)%]]*$") ~= nil or lhs:find("[%)%]]$") ~= nil
        local l_num = lhs:find("^%-?%d+$") ~= nil
        local r_var = rhs:find("^[%(%[]*%a[,;%)%]]*$") ~= nil or rhs:find("^[%(%[]") ~= nil
        local r_num = rhs:find("^[%+%-]?%d+[,;%)%]]*$") ~= nil
        if (l_var and (r_var or r_num)) or (r_var and l_num) then
            return true
        end
    end
    for lhs, rhs in p:gmatch("(%S+)%s*<?%->%s*(%S+)") do
        local l_var = lhs:find("^[%(%[]*%a[:%)%]]*$") ~= nil or lhs:find("[%)%]]$") ~= nil
        local r_var = rhs:find("^[%(%[]*%a[,;%)%]]*$") ~= nil
        local r_num = rhs:find("^[%+%-]?%d+[,;%)%]]*$") ~= nil
        if l_var and (r_var or r_num) then
            return true
        end
    end
    return false
end

--- Heuristic detector for garbled or equation-like PDF text extractions.
function snapshot.isSuspectMath(text)
    if type(text) ~= "string" or text == "" then
        return false
    end

    -- Rule 1: Unambiguous garbled glyphs or dedicated Unicode math blocks:
    -- U+FFFD, full Private Use Area (U+E000..U+F8FF), unmapped TeX control bytes,
    -- Math Operators (U+2200..U+22FF), math arrows (U+21A0..U+21FF),
    -- multi-piece integrals/brackets (U+2320..U+2321, U+239B..U+23B3),
    -- Misc/Supplemental Math (U+27C0..U+27FF, U+2900..U+2AFF),
    -- sub/superscripts (U+2070..U+209F), blackboard bold (ℂ ℍ ℕ ℙ ℚ ℝ ℤ),
    -- Math Alphanumerics (U+1D400..U+1D7FF), or ÷.
    if text:find("\239\191\189", 1, true)
            or text:find("\238[\128-\191][\128-\191]")
            or text:find("\239[\128-\163][\128-\191]")
            or text:find("[\1-\8\11\12\14-\31]")
            or text:find("\226[\136-\139][\128-\191]")
            or text:find("\226\134[\160-\191]")
            or text:find("\226\135[\128-\191]")
            or text:find("\226\140[\160-\161]")
            or text:find("\226\142[\155-\179]")
            or text:find("\226\159[\128-\191]")
            or text:find("\226[\164-\171][\128-\191]")
            or text:find("\226\129[\176-\191]")
            or text:find("\226\130[\128-\159]")
            or text:find("\226\132[\130\141\149\153\154\157\164]")
            or text:find("\240\157[\144-\159][\128-\191]")
            or text:find("\195\183", 1, true) then
        return true
    end

    -- Strip URLs and Windows drive/UNC paths so they never trigger ASCII rules.
    local clean = text
        :gsub("%a[%w%+%-%.]*://%S+", " ")
        :gsub("www%.%S+", " ")
        :gsub("%a:\\%S+", " ")
        :gsub("\\\\%S+", " ")
    if not clean:find("%S") then
        return false
    end
    local p = " " .. clean .. " "

    -- Rule 1b: Contextual Unicode symbols (Greek variables, ²/³, ×, ±, simple arrows).
    if hasMathGreek(clean) or hasMathArrow(p) then
        return true
    end
    if clean:find("\194[\178\179]") then
        if clean:find("[%d%)%]]\194[\178\179]")
                or (#clean <= 16 and clean:find("%a\194[\178\179]")) then
            return true
        end
        local no_units = p:gsub("%d%s+[mM]\194[\178\179]", " ")
        if no_units:find("[^%a]%a\194[\178\179]") then
            return true
        end
    end
    if clean:find("\195\151", 1, true) then
        if p:find("[^%a]%a%s*\195\151%s*%a[^%a]")
                or clean:find("[%)%]]%s*\195\151")
                or clean:find("\195\151%s*[%(%[]")
                or (#clean <= 30 and not clean:find("%d%s*\195\151%s*%a%a")) then
            return true
        end
    end
    if clean:find("\194\177", 1, true) then
        if p:find("[^%a]%a%s*\194\177")
                or p:find("\194\177%s*%d*%a[^%a]")
                or clean:find("[%)%]]%s*\194\177")
                or (#clean <= 20 and not clean:find("\194\177%d+%%")) then
            return true
        end
    end

    -- Rule 2: TeX commands (`\frac`, `2\pi`), caret exponents (`x^2`), or math subscripts
    -- (`x_{i}`, `(a)_1`, `y_1`, `a_n`), excluding Windows relative paths and `snake_case`.
    if p:find("[^%a\\]\\[A-Za-z][A-Za-z]+")
            or clean:find("[%w%)%]]%^[%{%(%-%+%w]")
            or clean:find("[%w%)%]]_%b{}")
            or clean:find("[%)%]]_[%w]")
            or p:find("[^%w_]%a_%d+[^%w_]")
            or p:find("[^%w_]%a_%l[^%w_%.%/]") then
        return true
    end

    -- Rule 3: High math-operator density (requiring real operators, not just brackets/dates/hyphens).
    local d = clean
        :gsub("</?%a%a[%w_%-]*>", " ")
        :gsub("%d%d%d%d[%-%/]%d%d?[%-%/]%d%d?", " ")
        :gsub("%d%d?/%d%d?/%d%d+", " ")
        :gsub("%d%d?:%d%d:?%d*", " ")
        :gsub("[Cc]%+%+", "C")
        :gsub("%-%-+", " ")
        :gsub("(%a%a)%-(%a%a)", "%1%2")
        :gsub("(%a%a+)/(%a%a+)", "%1%2")
    if not d:find("=", 1, true) then
        d = d:gsub("%d+%-%d+[%-%d]*", "0")
    end
    if d:find("%w") then
        local core_ops = 0
        for __ in d:gmatch("[%+%-%*%/%=%<%>%^%~]") do
            core_ops = core_ops + 1
        end
        if core_ops >= 1 then
            local all_ops = core_ops
            for __ in d:gmatch("[%(%)%[%]%{%}%|]") do
                all_ops = all_ops + 1
            end
            local min_all = (core_ops >= 2) and 2 or 3
            if all_ops >= min_all and (#d <= 80 or core_ops >= 2) then
                local non_space = 0
                for __ in d:gmatch("%S") do
                    non_space = non_space + 1
                end
                if non_space > 0 and (all_ops / non_space) >= 0.25 then
                    return true
                end
            end
        end
    end

    -- Rule 4: Short `=` equations (`E = mc2`, `y = mx + b`) or multi-step `=` derivations,
    -- excluding unspaced `word=word` CLI/attribute flags.
    local eq_clean = clean:gsub("%-*%a%a+=%a%a+", " ")
    if eq_clean:find("[%w%)%]]%s*=%s*[%w%(%[%-+]") then
        if #eq_clean <= 80 then
            local lhs = eq_clean:match("^%s*(.-)%s*=")
            if lhs and #lhs <= 25 and not lhs:find("[%.%!%?]") then
                return true
            end
        elseif #eq_clean <= 200 and not eq_clean:find("[%.%!%?]%s") then
            local _, eq_cnt = eq_clean:gsub("=", "")
            if eq_cnt >= 2 then
                return true
            end
        end
    end

    -- Rule 5: Compiled-PDF math patterns where MuPDF flattens exponents/subscripts (`x2 + y2`,
    -- `2x + 3y`), drops vector fraction bars (`dy\ndx`), or extracts calculus/function calls.
    if #clean <= 120 then
        if p:find("[^%w_]d%d?%a%s*[%/\n]%s*d%a%d?[^%w_]") then
            return true
        end
        for fn in p:gmatch("[^%w_%.](%a+%d*)%s*%(") do
            if fn == "sin" or fn == "cos" or fn == "tan" or fn == "cot"
                    or fn == "sec" or fn == "csc"
                    or fn == "arcsin" or fn == "arccos" or fn == "arctan"
                    or fn == "sinh" or fn == "cosh" or fn == "tanh"
                    or fn == "ln" or fn == "det" or fn == "lim"
                    or fn:find("^log%d+$") then
                return true
            end
        end
        if p:find("[^%w_]O%(%s*[nNkKmMV]%s*[%+%-%*%/^%dlogLOG]") then
            return true
        end
    end
    if #clean <= 80 and not clean:find("[vV]%d+%s*%-%s*[vV]%d+") then
        if p:find("[^%w_]%a%d+%s*[%+%-%*%/%=%<%>]%s*%a%d+[^%w_]")
                or p:find("[^%w_]%d+%a%s*[%+%-%*%/%=%<%>]%s*%d+%a[^%w_]") then
            return true
        end
    end

    return false
end

--- Whether annotation `a` needs a snapshot under `mode` ("manual"|"auto"|"all").
function snapshot.wanted(a, mode)
    if mode == nil or mode == "off" then
        mode = "manual"
    end
    if mode ~= "manual" and mode ~= "auto" and mode ~= "all" then
        return false
    end
    if type(a) ~= "table" or a.handwritten then
        return false
    end
    local has_paged = a.snap_src and tonumber(a.snap_src.page) and snapshot.unionRect(a.snap_src.pboxes) ~= nil
    local has_file = type(a.snap_file) == "string" and a.snap_file ~= ""
    if not has_paged and not has_file then
        return false
    end
    if a.manual_snapshot == true then
        return true
    end
    if mode == "manual" then
        return false
    end
    if mode == "all" then
        return true
    end
    return a.area == true or snapshot.isSuspectMath(a.text)
end

--- Deterministic 8-char hex ID from a pre-captured snapshot filename/path.
function snapshot.fileId(snap_file)
    if type(snap_file) ~= "string" or snap_file == "" then
        return nil
    end
    local hex = snap_file:match("snap%-([0-9a-f]+)%.png$")
    if hex and #hex >= 8 then
        return hex:sub(1, 8)
    end
    return md5(snap_file):sub(1, 8)
end

--- Copy a file atomically using pure Lua binary I/O.
function snapshot.copyFileAtomic(src, dst)
    if type(src) ~= "string" or src == "" or type(dst) ~= "string" or dst == "" then
        return false
    end
    local in_f = io.open(src, "rb")
    if not in_f then
        return false
    end
    local data = in_f:read("*a")
    in_f:close()
    if not data then
        return false
    end
    local target_dir = dst:match("^(.*)/[^/]+$")
    if target_dir then
        util.makePath(target_dir)
    end
    local tmp = dst .. ".tmp"
    local out_f = io.open(tmp, "wb")
    if not out_f then
        return false
    end
    local ok_w = out_f:write(data)
    local ok_c = out_f:close()
    if not ok_w or ok_c == false then
        os.remove(tmp)
        return false
    end
    os.remove(dst)
    local ok_ren = os.rename(tmp, dst)
    if not ok_ren then
        os.remove(tmp)
        return false
    end
    return lfs.attributes(dst, "mode") == "file"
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

--- Trim excess top/bottom whitespace and thin edge-bleed slivers from `row_has_ink`.
-- `row_has_ink` is a 1-indexed array of booleans for pixel rows `0..h-1`.
-- @return y0 (0-indexed), crop_h; or nil when no crop is needed.
function snapshot.computeVerticalTrim(row_has_ink, zoom)
    if type(row_has_ink) ~= "table" or #row_has_ink == 0 then
        return nil
    end
    local h = #row_has_ink
    local z = tonumber(zoom) or 1.0
    if z <= 0 then
        z = 1.0
    end

    local first_ink, last_ink
    for y = 1, h do
        if row_has_ink[y] then
            if not first_ink then
                first_ink = y
            end
            last_ink = y
        end
    end
    if not first_ink then
        return nil
    end

    local max_bleed = math.max(2, math.floor(5.5 * z + 0.5))
    local min_gap = math.max(3, math.floor(3.0 * z + 0.5))
    local keep_pad = math.max(2, math.floor(PADDING_PT * z + 0.5))
    local edge_tol = 2

    local bleed_cut_bottom
    if (h - last_ink) <= edge_tol then
        local band_start = last_ink
        while band_start > first_ink and row_has_ink[band_start - 1] do
            band_start = band_start - 1
        end
        local band_h = last_ink - band_start + 1
        if band_h <= max_bleed then
            local gap = 0
            local y = band_start - 1
            while y >= first_ink and not row_has_ink[y] do
                gap = gap + 1
                y = y - 1
            end
            if gap >= min_gap and (band_start - 1 - gap) >= first_ink then
                bleed_cut_bottom = band_start - 1
                last_ink = band_start - 1 - gap
            end
        end
    end

    local bleed_cut_top
    if (first_ink - 1) <= edge_tol then
        local band_end = first_ink
        while band_end < last_ink and row_has_ink[band_end + 1] do
            band_end = band_end + 1
        end
        local band_h = band_end - first_ink + 1
        if band_h <= max_bleed then
            local gap = 0
            local y = band_end + 1
            while y <= last_ink and not row_has_ink[y] do
                gap = gap + 1
                y = y + 1
            end
            if gap >= min_gap and (band_end + 1 + gap) <= last_ink then
                bleed_cut_top = band_end
                first_ink = band_end + 1 + gap
            end
        end
    end

    local y0 = math.max(0, (first_ink - 1) - keep_pad)
    if bleed_cut_top then
        y0 = math.max(y0, bleed_cut_top)
    end
    local y1 = math.min(h - 1, (last_ink - 1) + keep_pad)
    if bleed_cut_bottom then
        y1 = math.min(y1, bleed_cut_bottom - 1)
    end

    if y1 < y0 or (y0 == 0 and y1 == h - 1) then
        return nil
    end
    return y0, (y1 - y0 + 1)
end

local function trimBlitbufferVertical(bb, zoom, Blitbuffer, bb_type)
    if type(bb.getPixel) ~= "function" or type(bb.blitFrom) ~= "function" then
        return nil
    end
    local w = bb.getWidth and bb:getWidth() or bb.w
    local h = bb.getHeight and bb:getHeight() or bb.h
    if not w or not h or w <= 0 or h <= 0 then
        return nil
    end
    local row_has_ink = {}
    for y = 0, h - 1 do
        local has_ink = false
        for x = 0, w - 1 do
            local c = bb:getPixel(x, y)
            if c and type(c.getColor8) == "function" and c:getColor8().a < 245 then
                has_ink = true
                break
            end
        end
        row_has_ink[y + 1] = has_ink
    end
    local crop_y, crop_h = snapshot.computeVerticalTrim(row_has_ink, zoom)
    if not crop_y or not crop_h or crop_h <= 0 or crop_h >= h then
        return nil
    end
    local trimmed = Blitbuffer.new(w, crop_h, bb_type)
    if not trimmed then
        return nil
    end
    trimmed:blitFrom(bb, 0, 0, 0, crop_y, w, crop_h)
    return trimmed
end

--- Render a rectangular region of `pageno` from `doc` to `abs_target` (PNG).
-- Allocates and frees its own Blitbuffer; never borrows from DocCache.
function snapshot.renderRegion(doc, pageno, rect, abs_target, padding, trim)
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
    local page, bb, trimmed_bb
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

        local pad = (padding ~= nil) and tonumber(padding) or PADDING_PT
        local rx0 = math.max(0, rect.x - pad)
        local ry0 = math.max(0, rect.y)
        local rx1 = math.min(pw, rect.x + rect.w + pad)
        local ry1 = math.min(ph, rect.y + rect.h)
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

        local out_bb = bb
        if trim == true then
            local ok_t, res_t = pcall(trimBlitbufferVertical, bb, zoom, Blitbuffer, bb_type)
            if ok_t and res_t then
                trimmed_bb = res_t
                out_bb = trimmed_bb
            end
        end

        local target_dir = abs_target:match("^(.*)/[^/]+$")
        if target_dir then
            util.makePath(target_dir)
        end
        local ok_w = out_bb:writeToFile(tmp_path, "png")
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
    if trimmed_bb then
        pcall(trimmed_bb.free, trimmed_bb)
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

--- Capture a rectangular region `{ x, y, w, h }` in screen pixels to `abs_target` (PNG).
function snapshot.captureScreenRegion(rect, abs_target, source_bb)
    if type(rect) ~= "table" or type(abs_target) ~= "string" or abs_target == "" then
        return false
    end
    local x = math.floor(tonumber(rect.x) or 0)
    local y = math.floor(tonumber(rect.y) or 0)
    local w = math.floor(tonumber(rect.w) or 0)
    local h = math.floor(tonumber(rect.h) or 0)
    if w <= 0 or h <= 0 then
        return false
    end

    local screen_bb = source_bb
    if not screen_bb then
        local ok_dev, Device = pcall(require, "device")
        local Screen = ok_dev and Device and Device.screen
        screen_bb = Screen and Screen.bb
    end
    if not screen_bb then
        return false
    end

    local sw, sh = screen_bb:getWidth(), screen_bb:getHeight()
    if x < 0 then
        w = w + x
        x = 0
    end
    if y < 0 then
        h = h + y
        y = 0
    end
    if x + w > sw then
        w = sw - x
    end
    if y + h > sh then
        h = sh - y
    end
    if w <= 0 or h <= 0 then
        return false
    end

    local Blitbuffer = require("ffi/blitbuffer")
    local bb
    local tmp_path = abs_target .. ".tmp"
    local ok, err = pcall(function()
        bb = Blitbuffer.new(w, h, screen_bb:getType())
        if not bb then
            error("Blitbuffer.new failed")
        end
        bb:blitFrom(screen_bb, 0, 0, x, y, w, h)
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

    if bb then
        pcall(bb.free, bb)
    end
    if not ok then
        os.remove(tmp_path)
        logger.warn("tomedown: screen region capture failed:", abs_target, err)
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

local function resolveSidecarDir(file, opts_sdr_dir)
    if type(opts_sdr_dir) == "string" and opts_sdr_dir ~= "" then
        return opts_sdr_dir
    end
    if type(file) ~= "string" or file == "" then
        return nil
    end
    local ok_hw, hw = pcall(require, "tomedown_handwritten")
    if ok_hw and hw and type(hw.getSidecarDir) == "function" then
        return hw.getSidecarDir(file)
    end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and type(DocSettings.getSidecarDir) == "function" then
        local ok_s, sdr = pcall(DocSettings.getSidecarDir, DocSettings, file)
        if ok_s then
            return sdr
        end
    end
    return nil
end

--- Ensure PNG snapshots exist for wanted annotations in `book`.
-- @return written (table of abs paths), had_failure (boolean)
function snapshot.ensure(book, dir, folder, opts)
    opts = opts or {}
    local mode = opts.mode
    if mode == nil or mode == "off" then
        mode = "manual"
    end
    if mode ~= "manual" and mode ~= "auto" and mode ~= "all" then
        return {}, false
    end
    if type(book) ~= "table" or type(book.annotations) ~= "table" then
        return {}, false
    end

    local any_wanted = false
    for __, a in ipairs(book.annotations) do
        if snapshot.wanted(a, mode) then
            any_wanted = true
            break
        end
    end
    if not any_wanted and opts.prune ~= true then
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
    local uploaded_assets = opts.force ~= true and opts.uploaded_assets or nil
    local pending_uploads = opts.pending_uploads

    for __, a in ipairs(book.annotations) do
        if snapshot.wanted(a, mode) then
            if type(a.snap_file) == "string" and a.snap_file ~= "" then
                local pageno = math.max(0, math.floor(tonumber(a.sort_page) or tonumber(a.page) or 0))
                local sid = a.snap_id or snapshot.fileId(a.snap_file)
                if sid then
                    local rel = snapshot.relPath(leaf, pageno, sid, sub)
                    local abs_target = dir .. "/" .. rel
                    local ok_file = lfs.attributes(abs_target, "mode") == "file"
                    local already_remote = not ok_file
                        and uploaded_assets and uploaded_assets[rel] ~= nil
                        and not (pending_uploads and pending_uploads[abs_target])
                    if not already_remote and (not ok_file or opts.force == true) then
                        local src_abs = a.snap_file
                        if src_abs:sub(1, 1) ~= "/" then
                            local sdr_dir = resolveSidecarDir(book.file, opts.sdr_dir)
                            src_abs = sdr_dir and (sdr_dir .. "/" .. src_abs) or nil
                        end
                        if src_abs and lfs.attributes(src_abs, "mode") == "file" then
                            ok_file = snapshot.copyFileAtomic(src_abs, abs_target)
                        end
                    end
                    if already_remote then
                        a.snapshot_vault_rel = rel
                        a.snapshot = in_subdir and ("../" .. rel) or rel
                    elseif ok_file then
                        active_files[abs_target] = true
                        a.snapshot_vault_rel = rel
                        a.snapshot = in_subdir and ("../" .. rel) or rel
                        written[#written + 1] = abs_target
                    else
                        had_failure = true
                    end
                end
            else
                local rect = snapshot.unionRect(a.snap_src.pboxes)
                local pageno = a.snap_src.page
                local sid = a.snap_id or snapshot.id(pageno, rect)
                if sid then
                    local rel = snapshot.relPath(leaf, pageno, sid, sub)
                    local abs_target = dir .. "/" .. rel
                    local ok_file = lfs.attributes(abs_target, "mode") == "file"
                    local already_remote = not ok_file
                        and uploaded_assets and uploaded_assets[rel] ~= nil
                        and not (pending_uploads and pending_uploads[abs_target])
                    if not already_remote and (not ok_file or opts.force == true) then
                        if not doc and not open_tried and book.file then
                            open_tried = true
                            opened_doc = open_fn(book.file)
                            doc = opened_doc
                        end
                        if doc and not doc.is_locked then
                            local is_area = (a.area == true)
                            local pad = is_area and 0 or PADDING_PT
                            local trim = not is_area
                            local ok_r, res = pcall(render_fn, doc, pageno, rect, abs_target, pad, trim)
                            ok_file = (ok_r == true) and (res == true)
                                and (lfs.attributes(abs_target, "mode") == "file")
                        end
                    end
                    if already_remote then
                        a.snapshot_vault_rel = rel
                        a.snapshot = in_subdir and ("../" .. rel) or rel
                    elseif ok_file then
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
