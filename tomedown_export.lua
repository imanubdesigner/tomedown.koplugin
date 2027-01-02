--[[
Reading the books and writing their Markdown files.

The data model built from KOReader's annotations and the export run
that renders, merges and writes the files. Everything was moved out of
main.lua unchanged; the upload methods it calls (fetchRemote,
markPendingUploads, uploadPaths, clearPendingUploads, cloudBase) and
the folder/server getters stay on the same plugin class.
]]

local BookInfo = require("apps/filemanager/filemanagerbookinfo")
local BookList = require("ui/widget/booklist")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")
local util = require("util")
local ffiUtil = require("ffi/util")
local md5 = require("ffi/sha2").md5
local readhistory = require("readhistory")
local lfs = require("libs/libkoreader-lfs")
local T = ffiUtil.template
local _ = require("tomedown_i18n")
local render = require("tomedown_render")
local merge = require("tomedown_merge")
local Cover = require("tomedown_cover")
local Handwritten = require("tomedown_handwritten")
local Konnotation = require("tomedown_konnotation")
local Snapshot = require("tomedown_snapshot")
local shared = require("tomedown_shared")
local metadata = require("tomedown_metadata")

local INDEX_FILENAME = shared.INDEX_FILENAME
local DIGEST_FILENAME = shared.DIGEST_FILENAME
local FILENAME_TEMPLATE = shared.FILENAME_TEMPLATE
local getSetting = shared.getSetting
local setSetting = shared.setSetting
local getNotesTitle = shared.getNotesTitle
local getCoversFolder = shared.getCoversFolder
local getIncludeHandwritten = shared.getIncludeHandwritten
local getMarkdownStyle = shared.getMarkdownStyle

local function effectiveIndexLinks(file)
    if getMarkdownStyle(file) ~= "obsidian" then
        return "markdown"
    end
    return shared.getIndexLinks()
end
local readIfExists = shared.readIfExists
local ownCopy = shared.ownCopy
local isZoned = shared.isZoned
local keepSafety = shared.keepSafety

local M = {}

-- helpers

local function pageLabel(item)
    local p = item.pageref
    if type(p) == "table" then
        p = nil
    end
    if p == nil or p == "" then
        p = item.pageno
    end
    -- item.page is an xpointer, we use it only when it is a page number
    if p == nil or p == "" then
        if type(item.page) == "number" or tostring(item.page or ""):match("^%d+$") then
            p = item.page
        end
    end
    if p == nil or p == "" then
        return nil
    end
    return tostring(p)
end

local function trim(s)
    if type(s) ~= "string" then
        return nil
    end
    s = s:match("^%s*(.-)%s*$")
    if s == "" then
        return nil
    end
    return s
end

-- xpointer positions ("/body/DocFragment[16]/body/p[8]/text().0"):
-- split into text/number chunks so p[2] sorts before p[10]. The order
-- of the text never changes; pageno does with every layout change.
local function posTokens(s)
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

local function posCompare(a, b)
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

-- paged documents (PDF, DjVu, CBZ): pos0/pos1 are tables {page, x, y, ...},
-- not xpointers. They give no sort_pos, but they do give a reading order
-- inside the page: top to bottom, then left to right. The first pbox is the
-- fallback when pos0 is absent or carries no coordinates.
local function pagedXY(item)
    local p = type(item.pos0) == "table" and item.pos0 or nil
    local box = type(item.pboxes) == "table" and type(item.pboxes[1]) == "table" and item.pboxes[1] or nil
    if not p and not box then
        return nil
    end
    local y = (p and tonumber(p.y)) or (box and tonumber(box.y)) or 0
    local x = (p and tonumber(p.x)) or (box and tonumber(box.x)) or 0
    return { y, x }
end

-- reading the annotations

-- when a book was last opened: the reading history carries the time of
-- every entry, newest first — the index shows it as "Last read", "—"
-- for a book the reader has not touched yet
local function lastReadTime(file)
    for __, item in ipairs(readhistory.hist) do
        if item.file == file and type(item.time) == "number" then
            return item.time
        end
    end
    return nil
end

function M:listBookFiles()
    local files = {}
    for __, item in ipairs(readhistory.hist) do
        if not item.dim and item.file and item.file ~= ""
            and BookList.hasBookBeenOpened(item.file) then
            files[#files + 1] = item.file
        end
    end
    return files
end

-- fallback for .sdr files written by old KOReader versions
-- (before annotations were saved in the "annotations" table)
function M:legacyAnnotations(ds)
    local highlights = ds:readSetting("highlight")
    if type(highlights) ~= "table" then
        return nil
    end
    local bookmarks = ds:readSetting("bookmarks")
    if type(bookmarks) ~= "table" then
        bookmarks = {}
    end
    local items = {}
    for page, list in pairs(highlights) do
        if type(list) == "table" then
            for __, hl in ipairs(list) do
                if type(hl) == "table" and hl.drawer then
                    local note
                    for __, bm in pairs(bookmarks) do
                        if type(bm) == "table" and bm.datetime == hl.datetime
                            and bm.text and bm.text ~= hl.text
                            and not bm.text:match("@ %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$") then
                            note = bm.text
                            break
                        end
                    end
                    local pageno = tonumber(page)
                    items[#items + 1] = {
                        drawer = hl.drawer,
                        color = hl.color,
                        text = hl.text,
                        note = note,
                        chapter = hl.chapter,
                        datetime = hl.datetime,
                        datetime_updated = hl.datetime_updated,
                        pageno = pageno or 0,
                        pageref = pageno or page,
                        pos0 = (type(hl.pos0) == "string" or type(hl.pos0) == "table") and hl.pos0 or nil,
                        pboxes = type(hl.pboxes) == "table" and hl.pboxes or nil,
                    }
                end
            end
        end
    end
    if #items == 0 then
        return nil
    end
    return items
end

local function compareFallback(a, b)
    local ap, bp = a.sort_page or 0, b.sort_page or 0
    if ap ~= bp then
        return ap < bp
    end
    -- same page of a paged document: reading order by coordinates;
    -- entries without coordinates (handwritten) follow the ones
    -- with them, which keeps the order total (no cycles)
    local axy, bxy = a.sort_xy, b.sort_xy
    if axy and bxy then
        if axy[1] ~= bxy[1] then
            return axy[1] < bxy[1]
        end
        if axy[2] ~= bxy[2] then
            return axy[2] < bxy[2]
        end
    elseif axy or bxy then
        return axy ~= nil
    end
    local at, bt = tostring(a.sort_time or ""), tostring(b.sort_time or "")
    if at ~= bt then
        return at < bt
    end
    if (a.handwritten == true) ~= (b.handwritten == true) then
        return not a.handwritten
    end
    return tostring(a.text or "") < tostring(b.text or "")
end

local function compareWithPos(a, b)
    local d = posCompare(a.sort_pos, b.sort_pos)
    if d ~= 0 then
        return d < 0
    end
    return compareFallback(a, b)
end

-- Strict weak order even when items with and without sort_pos coexist:
-- sort each partition with its own total comparator, then merge by page
-- so unpositioned items on a page follow positioned highlights on that page.
local function sortAnnotationItems(out)
    local with_pos, without_pos = {}, {}
    for __, item in ipairs(out) do
        if item.sort_pos then
            with_pos[#with_pos + 1] = item
        else
            without_pos[#without_pos + 1] = item
        end
    end
    if #without_pos == 0 then
        table.sort(out, compareWithPos)
        return out
    end
    if #with_pos == 0 then
        table.sort(out, compareFallback)
        return out
    end
    table.sort(with_pos, compareWithPos)
    table.sort(without_pos, compareFallback)
    local i, j, k = 1, 1, 1
    while i <= #with_pos and j <= #without_pos do
        if (with_pos[i].sort_page or 0) <= (without_pos[j].sort_page or 0) then
            out[k] = with_pos[i]
            i = i + 1
        else
            out[k] = without_pos[j]
            j = j + 1
        end
        k = k + 1
    end
    while i <= #with_pos do
        out[k] = with_pos[i]
        i = i + 1
        k = k + 1
    end
    while j <= #without_pos do
        out[k] = without_pos[j]
        j = j + 1
        k = k + 1
    end
    return out
end

-- keeps only the highlights (drawer), drops page bookmarks
-- and deleted entries, then sorts them by page
function M:cleanAnnotations(raw, snap_mode)
    local out = {}
    if type(raw) ~= "table" then
        return out
    end
    for __, item in ipairs(raw) do
        if type(item) == "table" and not item.deleted and item.drawer
                and item.drawer ~= "pencil" and item.drawer ~= "stylus"
                and not item.handwritten then
            local text = trim(item.text)
            local xy = pagedXY(item)
            local manual_snap = item.tomedown_snapshot == true or nil
            local snap_file = (type(item.tomedown_snapshot_file) == "string"
                and item.tomedown_snapshot_file ~= "") and item.tomedown_snapshot_file or nil
            -- no text on a paged document (or a manual EPUB area snapshot):
            -- keep it as a marker instead of dropping the entry without a trace.
            local area = false
            if not text and (xy or (manual_snap and snap_file)) then
                text = "*" .. _("Area highlight") .. "*"
                area = true
            end
            if text then
                local datetime = item.datetime_updated or item.datetime
                local pos = type(item.pos0) == "string" and item.pos0 or nil
                if not pos and type(item.page) == "string"
                    and item.page:sub(1, 1) == "/" then
                    pos = item.page
                end
                local pageno = tonumber(item.pageno) or (type(item.page) == "number" and item.page) or nil
                local pboxes = type(item.pboxes) == "table" and #item.pboxes > 0 and item.pboxes or nil
                local snap_src = (pageno and pboxes) and { page = pageno, pboxes = pboxes } or nil
                local entry = {
                    text = text,
                    note = trim(item.note),
                    chapter = trim(item.chapter),
                    drawer = trim(item.drawer),
                    color = trim(item.color),
                    page = pageLabel(item),
                    date = render.fmtDateTime(datetime),
                    sort_pos = pos and posTokens(pos) or nil,
                    sort_xy = xy,
                    sort_page = tonumber(item.pageno) or 0,
                    sort_time = tostring(datetime or ""),
                    area = area or nil,
                    manual_snapshot = manual_snap,
                    snap_file = snap_file,
                    snap_src = snap_src,
                    special = item.tomedown_special or nil,
                    context = trim(item.tomedown_context or item.context),
                    context_prev = trim(item.tomedown_context_prev or item.context_prev),
                    context_next = trim(item.tomedown_context_next or item.context_next),
                    -- block ID seed: the CREATION time never changes (an
                    -- edited note or a resized highlight only moves
                    -- datetime_updated), so the ID outlives every edit
                    id_seed = item.datetime,
                    id_pos = pos or (xy and string.format("p%s:%d:%d",
                        tostring(item.pageno or ""), math.floor(xy[1]), math.floor(xy[2]))),
                    pos0 = pos,
                    pos1 = type(item.pos1) == "string" and item.pos1 or nil,
                    id_text = area and "area" or text,
                }
                if Snapshot.wanted(entry, snap_mode or "manual") then
                    if snap_src then
                        entry.snap_id = Snapshot.id(snap_src.page, Snapshot.unionRect(snap_src.pboxes))
                    elseif snap_file then
                        entry.snap_id = Snapshot.fileId(snap_file)
                    end
                end
                out[#out + 1] = entry
            end
        end
    end
    return sortAnnotationItems(out)
end

function M:sortAnnotations(out)
    return sortAnnotationItems(out)
end

-- Associate handwritten items with book chapters and align unpositioned
-- chapter notebook pages (`sort_page == 0`, no `sort_pos`) with the start
-- of their chapter in `annotations` so they never float to page 0.
function M:assignHandwrittenChapters(hw, annotations)
    if type(hw) ~= "table" or #hw == 0 or type(annotations) ~= "table" or #annotations == 0 then
        return
    end
    for __, h in ipairs(hw) do
        if not h.chapter then
            local best_chap
            if h.sort_pos then
                for ___, a in ipairs(annotations) do
                    if a.chapter and a.sort_pos and posCompare(a.sort_pos, h.sort_pos) <= 0 then
                        best_chap = a.chapter
                    end
                end
                if not best_chap and h.sort_pos[1] and h.sort_pos[2]
                        and type(h.sort_pos[1].text) == "string"
                        and h.sort_pos[1].text:find("DocFragment", 1, true) then
                    local frag_num = h.sort_pos[2].num
                    for ___, a in ipairs(annotations) do
                        if a.chapter and a.sort_pos and a.sort_pos[1] and a.sort_pos[2]
                                and a.sort_pos[1].text == h.sort_pos[1].text
                                and a.sort_pos[2].num == frag_num then
                            best_chap = a.chapter
                            break
                        end
                    end
                end
            end
            if not best_chap and (tonumber(h.sort_page) or 0) > 0 then
                for ___, a in ipairs(annotations) do
                    if a.chapter and (tonumber(a.sort_page) or 0) <= (tonumber(h.sort_page) or 0) then
                        best_chap = a.chapter
                    end
                end
            end
            h.chapter = best_chap
        end
        if h.chapter and (tonumber(h.sort_page) or 0) == 0 and not h.sort_pos then
            for ___, a in ipairs(annotations) do
                if a.chapter == h.chapter then
                    h.sort_page = tonumber(a.sort_page) or 0
                    h.sort_pos = a.sort_pos
                    break
                end
            end
        end
    end
    sortAnnotationItems(hw)
end

-- collects handwritten/stylus annotations from .sdr and DocSettings
local function boardKindLabel(kind)
    if kind == "title" then return _("Title") end
    if kind == "note" then return _("Sticky note") end
    return _("Card")
end

local function formatBoardTies(ties)
    if type(ties) ~= "table" or #ties == 0 then
        return nil
    end
    local lines = {}
    for __, tie in ipairs(ties) do
        local target = tie.to_text
            or (tie.to_kind == "ink" and _("Sketch"))
            or (tie.to_handwritten and _("Handwritten note"))
            or boardKindLabel(tie.to_kind)
        local suffix = tie.label and (": " .. tie.label) or ""
        lines[#lines + 1] = "↔ “" .. target .. "”" .. suffix
    end
    return table.concat(lines, "\n")
end

-- "Handwritten notes" off: the drawings go, the Ink Away board stays.
-- Image cards are kept whole; a card with ink keeps its typed text, quote
-- and strings; loose handwriting and ink-only entries are dropped. The
-- items are copied because Handwritten.collect may serve them from a cache.
local function withoutInk(items)
    local out = {}
    for __, item in ipairs(items) do
        if item.board and item.board_kind == "image" then
            out[#out + 1] = item
        elseif item.board and item.board_kind ~= "ink" then
            if not (item.drawing_strokes or item.drawing_source) then
                out[#out + 1] = item
            else
                local has_text = trim(item.quote) or trim(item.note)
                    or (item.board_ties and #item.board_ties > 0)
                local is_merge = item.merge_hl_dt or item.merge_hl_pos
                if has_text or is_merge then
                    local copy = {}
                    for k, v in pairs(item) do copy[k] = v end
                    copy.drawing_strokes, copy.drawing_source, copy.drawing_digest = nil, nil, nil
                    if is_merge and not has_text then
                        copy.board_dup_only = true
                    end
                    out[#out + 1] = copy
                end
            end
        end
    end
    return out
end

function M:cleanHandwritten(file, ds, raw, document, toc_module, opts)
    local out = {}
    local items = Handwritten.collect(file, ds, raw, document, toc_module)
    if opts and opts.no_ink and type(items) == "table" then
        items = withoutInk(items)
    end
    if type(items) ~= "table" or #items == 0 then
        return out
    end
    for idx, item in ipairs(items) do
        local datetime = item.datetime_updated or item.datetime
        local pos = type(item.pos0) == "string" and item.pos0 or nil
        if not pos and type(item.page) == "string"
                and item.page:sub(1, 1) == "/" then
            pos = item.page
        end
        local pageno = tonumber(item.pageno) or 0
        local drawing_id = item.drawing_id or ("note-" .. tostring(idx))
        -- a board passage is a quote, not a drawing: it reads like a highlight;
        -- text-only board sticky notes/titles also render as text with a pin
        local quote = trim(item.quote)
        local item_note = trim(item.note)
        local tie_text = formatBoardTies(item.board_ties)
        local combined_note
        if item_note and tie_text then
            combined_note = item_note .. "\n" .. tie_text
        else
            combined_note = item_note or tie_text
        end
        local is_board_text = item.board and not quote
            and not item.drawing_source and not item.drawing_strokes
            and not item.merge_hl_dt and not item.merge_hl_pos
        local is_board_merge = item.board and not quote
            and not item.drawing_source and not item.drawing_strokes
            and (item.merge_hl_dt ~= nil or item.merge_hl_pos ~= nil)
        local out_text = quote
        local out_note = combined_note
        if is_board_text then
            if item_note then
                out_text = "📌 " .. item_note
                out_note = tie_text
            else
                out_text = "📌 " .. (item.board_kind == "title" and _("Title") or _("Sticky note"))
                out_note = tie_text
            end
        elseif is_board_merge then
            out_text = trim(item.merge_quote) or ("📌 " .. _("Sticky note"))
            out_note = combined_note
        end
        out[#out + 1] = {
            text = out_text or (item.board_kind == "ink" and _("Sketch") or _("Handwritten note")),
            note = out_note,
            chapter = trim(item.chapter),
            page = pageLabel(item),
            date = render.fmtDateTime(datetime),
            sort_pos = pos and posTokens(pos) or nil,
            sort_page = pageno,
            sort_time = tostring(datetime or ""),
            special = item.special or nil,
            handwritten = (quote == nil and not is_board_text and not is_board_merge),
            board = item.board,
            board_item_id = item.board_item_id,
            board_kind = item.board_kind,
            board_body = item_note,
            board_quote = quote or trim(item.merge_quote),
            board_dup_only = item.board_dup_only,
            board_title = item.board_title,
            board_images = item.board_images,
            board_order = item.board_order,
            board_ties = item.board_ties,
            board_label = item.board_label,
            merge_hl_dt = item.merge_hl_dt,
            merge_hl_pos = item.merge_hl_pos,
            drawing_source = item.drawing_source,
            drawing_strokes = item.drawing_strokes,
            drawing_width = item.drawing_width,
            drawing_height = item.drawing_height,
            drawing_ext = item.drawing_ext or "png",
            drawing_id = drawing_id,
            drawing_digest = item.drawing_digest,
            snippet_src = item.snippet_src,
            id_seed = item.board and ("board:" .. tostring(drawing_id))
                or item.datetime or ("hw:" .. tostring(drawing_id)),
            id_pos = pos or ("p:" .. tostring(pageno)),
            id_text = "handwritten:" .. tostring(drawing_id),
        }
    end
    return sortAnnotationItems(out)
end

-- keeps the page bookmarks (page, without pos0/pos1), drops deleted
-- entries and auto-generated notes, then sorts them by page
function M:cleanBookmarks(raw, skip_pencil_notes)
    local out = {}
    if type(raw) ~= "table" then
        return out
    end
    for __, item in ipairs(raw) do
        if type(item) == "table" and not item.deleted
            and item.page ~= nil and not (item.pos0 and item.pos1) then
            local note = trim(item.note) or trim(item.text)
            -- skip pencil bookmark notes already exported as visual handwritten annotations
            if not (skip_pencil_notes and note and Handwritten.isPencilBookmarkNote(note)) then
                if note and note:match("^@ %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$") then
                    note = nil
                end
                local datetime = item.datetime_updated or item.datetime
                out[#out + 1] = {
                    text = note,
                    page = pageLabel(item),
                    date = render.fmtDateTime(datetime),
                    sort_page = tonumber(item.pageno) or 0,
                    sort_time = tostring(datetime or ""),
                }
            end
        end
    end
    table.sort(out, function(a, b)
        if a.sort_page ~= b.sort_page then
            return a.sort_page < b.sort_page
        end
        if a.sort_time ~= b.sort_time then
            return a.sort_time < b.sort_time
        end
        if (a.handwritten == true) ~= (b.handwritten == true) then
            return not a.handwritten
        end
        return tostring(a.text or "") < tostring(b.text or "")
    end)
    return out
end

-- keywords may be a string ("horror, gothic"), a table, or absent;
-- each keyword is normalised into a valid Obsidian tag (the sanitized
-- form is what both the hash and the exported frontmatter see)
local function parseKeywords(keywords)
    local out = {}
    if type(keywords) == "table" then
        for __, v in ipairs(keywords) do
            local sub_tags = render.parseTagList(tostring(v))
            for __, s in ipairs(sub_tags) do
                out[#out + 1] = s
            end
        end
    elseif type(keywords) == "string" then
        local sub_tags = render.parseTagList(keywords)
        for __, s in ipairs(sub_tags) do
            out[#out + 1] = s
        end
    end
    local seen, deduped = {}, {}
    for __, s in ipairs(out) do
        local key = s:lower()
        if not seen[key] then
            seen[key] = true
            deduped[#deduped + 1] = s
        end
    end
    return deduped
end

local function bookinfoMeta(fields, tags, fm_hidden)
    if not fields then
        return nil
    end
    local function hidden(k)
        return fm_hidden and fm_hidden[k] == true
    end
    local parts = {
        tostring(not hidden("rating") and fields.rating or ""),
        tostring(not hidden("review") and fields.review or ""),
        tostring(not hidden("published") and fields.published or ""),
        tostring(not hidden("date_started") and fields.date_started or ""),
        tostring(not hidden("date_finished") and fields.date_finished or ""),
        hidden("collections") and "" or table.concat(fields.collections or {}, "\30"),
        -- the shared keyword list belongs here too: clearing every tag
        -- has to change the hash even when the managed ledger was empty
        table.concat(tags or {}, "\30"),
    }
    return table.concat(parts, "\31")
end

local function hashBook(title, author, annotations, meta, bookmarks, board, sticker_mode, stickers_folder)
    local parts = {
        -- render format version: bumping it makes every stored hash stale,
        -- so the next export rewrites all the .md files with the new layout
        -- (render options stay out of here on purpose, see
        -- invalidateExportHashes)
        "fmt:12",
        "title:" .. tostring(title or ""),
        "author:" .. tostring(author or ""),
        "count:" .. tostring(#annotations),
    }
    if sticker_mode then
        local sm = tostring(sticker_mode)
        if sm == "image" and stickers_folder then
            sm = sm .. ":" .. tostring(stickers_folder)
        end
        parts[#parts + 1] = "kn_stickers:" .. sm
    end
    if meta and meta ~= "" then
        parts[#parts + 1] = "meta:" .. meta
    end
    for __, a in ipairs(annotations) do
        local entry = table.concat({
            tostring(a.sort_page or 0),
            tostring(a.sort_time or ""),
            tostring(a.page or ""),
            tostring(a.chapter or ""),
            tostring(a.drawer or ""),
            tostring(a.color or ""),
            tostring(a.color_label or ""),
            a.text,
            tostring(a.note or ""),
            -- the Special Highlight mark changes the rendering, the hash
            -- must catch up with it
            tostring(a.special or ""),
        }, "\31")
        if a.handwritten then
            entry = entry .. "\31hw:" .. tostring(a.drawing_id or "")
            if a.drawing_digest then
                entry = entry .. ":" .. tostring(a.drawing_digest)
            end
        end
        if a.snap_id then
            entry = entry .. "\31snap:" .. tostring(a.snap_id)
        end
        if a.sticker_hash then
            entry = entry .. "\31stk:" .. tostring(a.sticker_hash)
        end
        parts[#parts + 1] = entry
    end
    for __, b in ipairs(bookmarks or {}) do
        parts[#parts + 1] = "bm:" .. table.concat({
            tostring(b.sort_page or 0),
            tostring(b.sort_time or ""),
            tostring(b.page or ""),
            tostring(b.text or ""),
        }, "\31")
    end
    if type(board) == "table" then
        parts[#parts + 1] = "bd:" .. tostring(board.title or "") .. "\31" .. tostring(board.images or 0)
        if board.hidden then
            parts[#parts + 1] = "bdh"
        end
        for __, c in ipairs(board.cards or {}) do
            local tie_parts = {}
            for ___, t in ipairs(c.ties or {}) do
                tie_parts[#tie_parts + 1] = tostring(t.to or "") .. ":"
                    .. tostring(t.to_text or t.to_kind or "") .. ":" .. tostring(t.label or "")
            end
            parts[#parts + 1] = "bdc:" .. table.concat({
                tostring(c.kind or ""),
                tostring(c.quote or ""),
                tostring(c.text or ""),
                tostring(c.hl_id_seed or ""),
                table.concat(tie_parts, "\30"),
                tostring(c.drawing_id or ""),
                tostring(c.drawing_digest or ""),
                -- the image card's name is its Markdown alt text
                tostring(c.label or ""),
            }, "\31")
        end
        for __, sk in ipairs(board.sketches or {}) do
            parts[#parts + 1] = "bds:" .. tostring(sk.drawing_id or "") .. ":" .. tostring(sk.drawing_digest or "")
        end
    end
    return md5(table.concat(parts, "\n"))
end

local function expandTemplateFallback(tpl, file, props)
    local title = tostring(props and props.display_title or file or "")
    local author = tostring(props and props.authors or "N/A")
    local series = tostring(props and props.series or "")
    local series_index = tostring(props and props.series_index or "")
    local expanded = tostring(tpl or FILENAME_TEMPLATE):gsub("%%([%a])", function(code)
        if code == "A" or code == "a" then
            return author
        elseif code == "T" or code == "t" then
            return title
        elseif code == "S" or code == "s" then
            return series
        elseif code == "i" then
            return series_index
        end
        return "%" .. code
    end)
    return expanded
end

function M:computeFileBase(file, props, template)
    local tpl = template or shared.getFilenameTemplate()
    local name
    local bookinfo = self.ui and self.ui.bookinfo
    if bookinfo and bookinfo.expandString then
        local ok, result = pcall(bookinfo.expandString, bookinfo, tpl, file, os.time())
        if ok and type(result) == "string" and result ~= "" then
            name = result
        end
    end
    if not name then
        name = expandTemplateFallback(tpl, file, props)
    end
    name = name:gsub("\r?\n", "; ")
    local safe = util.getSafeFilename(name, nil, nil, -1)
    if safe == "" then
        local fallback = expandTemplateFallback(FILENAME_TEMPLATE, file, props):gsub("\r?\n", "; ")
        safe = util.getSafeFilename(fallback, nil, nil, -1)
    end
    local taken = {}
    for other_file, rec in pairs(getSetting("exports", {})) do
        if other_file ~= file and type(rec) == "table"
                and type(rec.base) == "string" and rec.base ~= "" then
            local leaf = rec.base:match("([^/]+)$") or rec.base
            taken[leaf:lower()] = true
        end
    end
    local candidate = safe
    if taken[candidate:lower()] then
        local n = 2
        while taken[(safe .. "_" .. n):lower()] do
            n = n + 1
        end
        candidate = safe .. "_" .. n
    end
    return candidate
end

function M:bookSubdir(props, status)
    local layout = shared.getFolderLayout()
    if layout == "flat" then
        return nil
    end
    local raw
    if layout == "author" then
        raw = props and props.authors
        if type(raw) ~= "string" or raw:match("^%s*$") then
            raw = _("Unknown author")
        end
    elseif layout == "series" then
        raw = props and props.series
        if type(raw) ~= "string" or raw:match("^%s*$") then
            return nil
        end
    elseif layout == "status" then
        local labels = {
            reading = _("Reading"),
            complete = _("Complete"),
            abandoned = _("Abandoned"),
        }
        raw = status and labels[status] or _("Reading")
    end
    if not raw or raw == "" then
        return nil
    end
    raw = tostring(raw):gsub("\r?\n", "; ")
    local safe = util.getSafeFilename(raw, nil, nil, -1)
    -- a nested folder ("assets/covers") occupies its first segment
    local covers_root = shared.folderRoot(getCoversFolder()):lower()
    local drawings_root = shared.folderRoot(shared.getDrawingsFolder()):lower()
    local snapshots_root = shared.folderRoot(shared.getSnapshotsFolder()):lower()
    local stickers_root = shared.folderRoot(shared.getStickersFolder()):lower()
    local low = safe:lower()
    if safe == "" or low == "covers" or low == covers_root
            or low == "drawings" or low == drawings_root
            or low == "snapshots" or low == snapshots_root
            or low == "stickers" or low == stickers_root then
        return nil
    end
    return safe
end

-- file name identical to the standard exporter's ("%A - %T") by default,
-- or the active filename_template; once exported, a book keeps its base
-- across metadata or template changes so existing notes are never orphaned
function M:fileBase(file, props, status)
    local record = file and getSetting("exports", {})[file]
    local leaf
    if type(record) == "table" and type(record.base) == "string"
            and record.base ~= "" then
        leaf = record.base:match("([^/]+)$") or record.base
    else
        leaf = self:computeFileBase(file, props)
    end
    local subdir = self:bookSubdir(props, status)
    if subdir then
        return subdir .. "/" .. leaf
    end
    return leaf
end

--- The vault-relative path of a book's cover, extracting the image the
-- first time it is needed. nil when "Include book covers" is off or the
-- book has no cover at all; the markdown then simply omits it.
function M:ensureCover(file, base, dir, opts)
    if not shared.getBookCovers(file) then
        return nil, false
    end
    local leaf = tostring(base or ""):match("([^/]+)$") or tostring(base or "")
    local rel = Cover.relPath(leaf, getCoversFolder())
    local abs = dir .. "/" .. rel
    local is_cm = (getMarkdownStyle(file) == "commonmark")
    local rec = file and getSetting("exports", {})[file]
    local prev_cm = type(rec) == "table" and (rec.cover_cm == true) or false
    local force = (opts and opts.force) or (is_cm ~= prev_cm)
    if not force and lfs.attributes(abs, "mode") ~= "file" then
        local uploaded_assets = opts and opts.uploaded_assets
        local pending = opts and opts.pending_uploads
        if uploaded_assets and uploaded_assets[rel] ~= nil
                and not (pending and pending[abs]) then
            return rel, false
        end
    end
    local document
    if self.ui and self.ui.document and self.ui.document.file == file then
        document = self.ui.document
    end
    if Cover.extract(document, file, abs, { compact = is_cm, force = force }) then
        return rel, true
    end
    return nil, false
end

--- The reader UI when `file` is the book currently open, else nil.
-- While a book is open KOReader keeps its data (props, annotations,
-- progress) in memory and writes the .sdr only on close, on suspend or
-- with the periodic autosave: an export made mid-reading has to see what
-- the reader itself sees, or the series column of the index comes from a
-- flush older than the book (and the row lands in "My books").
function M:openReader(file)
    if self.ui and self.ui.document and self.ui.document.file == file then
        return self.ui
    end
    return nil
end

function M:buildBook(file, live_annotations, build_opts)
    if self.book_cache and self.book_cache[file] ~= nil then
        return self.book_cache[file]
    end

    local book
    if BookList.hasBookBeenOpened(file) then
        local open = self:openReader(file)
        local ds = BookList.getDocSettings(file)
        if ds then
            local raw = live_annotations or ds:readSetting("annotations")
            if raw == nil then
                raw = self:legacyAnnotations(ds)
            end
            if open and open.document
                    and type(open.document.getSelectedWordContext) == "function"
                    and type(raw) == "table" then
                local ctx_saved = false
                for __, item in ipairs(raw) do
                    if type(item) == "table" and not item.deleted and item.drawer
                            and item.tomedown_context_prev == nil
                            and item.tomedown_context_next == nil
                            and type(item.pos0) == "string"
                            and type(item.pos1) == "string" then
                        local ok_c, prev, nxt = pcall(
                            open.document.getSelectedWordContext, open.document,
                            item.text or "", 12, item.pos0, item.pos1, false)
                        if ok_c then
                            item.tomedown_context_prev = trim(prev) or ""
                            item.tomedown_context_next = trim(nxt) or ""
                            ctx_saved = true
                        end
                    end
                end
                if ctx_saved and open.doc_settings then
                    pcall(open.doc_settings.saveSetting, open.doc_settings, "annotations", raw)
                end
            end
            local annotations = self:cleanAnnotations(raw, shared.getSnapshotMode(file))
            local kn_ds = (open and open.doc_settings
                and type(open.doc_settings.readSetting) == "function")
                and open.doc_settings or ds
            Konnotation.applyToAnnotations(annotations, kn_ds)
            local sticker_mode = shared.getKonnotationStickers(file)
            local stickers_folder = shared.getStickersFolder()
            local include_hw = getIncludeHandwritten(file)
            -- the board does not depend on "Handwritten notes": a linked
            -- board is collected even with the ink switched off
            local hw = (include_hw or Handwritten.findBoardPath(file))
                and self:cleanHandwritten(file, ds, raw, open and open.document, open and open.toc,
                    { no_ink = not include_hw })
                or {}
            local board
            if #hw > 0 then
                self:assignHandwrittenChapters(hw, annotations)
                local board_mode = shared.getBoardExport(file)
                -- "off" keeps the board out of the note; its cards are still
                -- gathered for the .canvas and its drawings
                local board_section = board_mode ~= "inline"
                local board_wanted = board_mode ~= "off" or shared.getBoardCanvas(file)
                local board_raw, board_title, board_images = {}, nil, nil
                local remaining_hw = {}
                for __, h in ipairs(hw) do
                    if h.board then
                        if not board_title and h.board_title then board_title = h.board_title end
                        if not board_images and h.board_images then board_images = h.board_images end
                    end
                    if board_section and h.board then
                        if (h.merge_hl_dt or h.merge_hl_pos) and not h.drawing_strokes and not h.drawing_source then
                            for ___, a in ipairs(annotations) do
                                if (h.merge_hl_dt and a.id_seed == h.merge_hl_dt)
                                        or (h.merge_hl_pos and a.id_pos == h.merge_hl_pos) then
                                    h.hl_id_seed = a.id_seed
                                    break
                                end
                            end
                        end
                        board_raw[#board_raw + 1] = h
                    elseif not h.board_dup_only then
                        local merged = false
                        if (h.merge_hl_dt or h.merge_hl_pos) and not h.drawing_strokes and not h.drawing_source and h.note then
                            for ___, a in ipairs(annotations) do
                                if (h.merge_hl_dt and a.id_seed == h.merge_hl_dt)
                                        or (h.merge_hl_pos and a.id_pos == h.merge_hl_pos) then
                                    a.note = a.note and (a.note .. "\n" .. h.note) or h.note
                                    merged = true
                                    break
                                end
                            end
                        end
                        if not merged then
                            remaining_hw[#remaining_hw + 1] = h
                        end
                    end
                end
                if board_section and board_wanted
                        and (#board_raw > 0 or (board_images and board_images > 0)) then
                    table.sort(board_raw, function(a, b)
                        local oa, ob = a.board_order or 1e9, b.board_order or 1e9
                        if oa ~= ob then return oa < ob end
                        -- keep a card's text entry before its attached ink drawing
                        return (not a.handwritten) and b.handwritten
                    end)
                    local cards, sketches = {}, {}
                    for __, h in ipairs(board_raw) do
                        if h.board_kind == "ink" then
                            sketches[#sketches + 1] = h
                        else
                            cards[#cards + 1] = {
                                item_id = h.board_item_id,
                                kind = h.board_kind,
                                quote = h.board_quote,
                                text = h.board_body,
                                label = h.board_label,
                                ties = h.board_ties,
                                hl_id_seed = h.hl_id_seed,
                                handwritten = h.handwritten,
                                drawing_id = h.drawing_id,
                                drawing_strokes = h.drawing_strokes,
                                drawing_source = h.drawing_source,
                                drawing_width = h.drawing_width,
                                drawing_height = h.drawing_height,
                                drawing_ext = h.drawing_ext,
                                drawing_digest = h.drawing_digest,
                                id_seed = h.id_seed,
                            }
                        end
                    end
                    board = {
                        title = board_title,
                        cards = cards,
                        sketches = sketches,
                        images = board_images,
                        hidden = board_mode == "off" or nil,
                    }
                end
                for __, h in ipairs(remaining_hw) do
                    annotations[#annotations + 1] = h
                end
                sortAnnotationItems(annotations)
            end
            if sticker_mode == "image" then
                local memoria = Konnotation.loadMemoria(open and { ui = open } or nil)
                local book_hints = {
                    file = file,
                    md5 = (kn_ds and type(kn_ds.readSetting) == "function")
                        and kn_ds:readSetting("partial_md5_checksum") or nil,
                }
                for __, a in ipairs(annotations) do
                    if type(a) == "table" and not a.handwritten and a.note then
                        local tr = Konnotation.findStickerTransform(memoria, a, book_hints)
                        a.sticker_transform = tr
                        a.sticker_hash = Konnotation.stickerHashKey(a.note, nil, tr)
                    end
                end
            end
            local bookmarks = shared.getIncludeBookmarks(file)
                and self:cleanBookmarks(raw, include_hw and #hw > 0) or {}
            local prev_rec = getSetting("exports", {})[file]
            local had_export = type(prev_rec) == "table"
                and type(prev_rec.base) == "string" and prev_rec.base ~= ""
            if #annotations > 0 or #bookmarks > 0 or board ~= nil or had_export then
                -- the open book's props are the ones KOReader read from
                -- the file; the .sdr copy is the last flush and may not
                -- know the series yet
                local doc_props = (open and open.doc_props)
                    or ds:readSetting("doc_props")
                local props = BookInfo.extendProps(doc_props, file)
                local title = props.display_title or file
                local author = props.authors
                local info = BookList.getBookInfo(file)
                local status = info and info.status
                if status ~= "reading" and status ~= "abandoned" and status ~= "complete" then
                    status = nil
                end
                local base = self:fileBase(file, props, status)
                local progress = ds:readSetting("percent_finished")
                if type(progress) == "number" then
                    if progress > 1 then
                        progress = progress / 100
                    end
                    progress = math.floor(progress * 100 + 0.5) .. "%"
                else
                    progress = nil
                end
                -- when the book was last opened, from the reading
                -- history (there is no such key in the doc settings)
                local lr = lastReadTime(file)
                local last_read = lr and os.date("%Y-%m-%d", lr) or nil
                local pages = info and info.pages
                if type(pages) ~= "number" or pages <= 0 then
                    pages = nil
                end
                local series = props.series
                if type(series) ~= "string" or series == "" then
                    series = nil
                end
                local series_index = props.series_index
                if series_index ~= nil and tostring(series_index) == "" then
                    series_index = nil
                end
                local language = props.language
                if type(language) ~= "string" or language == "" then
                    language = nil
                end
                local description = props.description
                if type(description) ~= "string" or description == "" then
                    description = nil
                end
                local keywords = parseKeywords(props.keywords)
                -- tags chosen from the book's own menu; nil means the
                -- book never chose, an empty list means it cleared them.
                -- The stored list is sanitized again: an older build let
                -- a number alone through, and filtering it here keeps it
                -- out of the hash too, so the next export rewrites the
                -- old file instead of taking it for unchanged.
                --
                -- An imported book uses the shared keyword list instead:
                -- KOReader, Bookshelf and Tomedown all read and write
                -- the same custom_props.keywords, so a tag removed in
                -- either place stays removed. The ledger is always on
                -- for these books, an empty list included, because the
                -- empty ledger is what tells the merge to drop them.
                local imported = shared.getBookImported(file)
                local removing = imported and shared.getBookInfoRemoval(file)
                if build_opts and build_opts.allow_auto_import
                        and not imported
                        and not shared.getBookInfoOptOut(file)
                        and shared.getAutoImportBookInfo() then
                    if metadata.import(file) then
                        imported = true
                    end
                end
                local tags, tags_managed
                if imported then
                    tags = metadata.tags(file, props)
                    tags_managed = not removing
                else
                    local stored_tags = shared.getBookTags(file)
                    tags = stored_tags and render.parseTagList(
                        table.concat(stored_tags, ", ")) or nil
                    tags_managed = tags ~= nil
                end
                local bookinfo
                if imported and not removing then
                    bookinfo = metadata.collect(file, status,
                        ds:readSetting("summary"), props)
                end
                local fm_hidden = shared.getFrontmatterHidden(file)
                local meta_parts = {
                    tostring((not (fm_hidden and fm_hidden.series) and series) or ""),
                    tostring((not (fm_hidden and fm_hidden.series) and series_index) or ""),
                    tostring((not (fm_hidden and fm_hidden.language) and language) or ""),
                    tostring((not (fm_hidden and fm_hidden.pages) and pages) or ""),
                    tostring((not (fm_hidden and fm_hidden.status) and status) or ""),
                    tostring((not (fm_hidden and fm_hidden.progress) and progress) or ""),
                    table.concat(keywords, "\31"),
                }
                -- only a book that actually carries tags changes its
                -- hash: an upgrade must not rewrite the whole library,
                -- and an explicit clear still differs from the tags it
                -- replaces, so the next export removes them
                if tags_managed and #tags > 0 then
                    meta_parts[#meta_parts + 1] = "booktags:"
                        .. table.concat(tags, "\31")
                end
                -- the imported fields join the hash only for imported
                -- books: a normal book keeps the 1.2.0 fingerprint, so
                -- installing 1.3.0 rewrites nothing
                local bookinfo_meta = imported
                    and (bookinfoMeta(bookinfo, tags, fm_hidden) or "removed") or nil
                if bookinfo_meta then
                    meta_parts[#meta_parts + 1] = "bookinfo:" .. bookinfo_meta
                end
                if shared.getFrontmatterLastRead(file) then
                    meta_parts[#meta_parts + 1] = "last_read:" .. tostring(last_read or "")
                end
                local custom_f = shared.getCustomFrontmatterFields(file)
                if custom_f and #custom_f > 0 then
                    local cf_parts = {}
                    for __, f in ipairs(custom_f) do
                        cf_parts[#cf_parts + 1] = tostring(f.key) .. "=" .. tostring(f.val)
                    end
                    meta_parts[#meta_parts + 1] = "custom:" .. table.concat(cf_parts, "\31")
                end
                local meta = table.concat(meta_parts, "\31")
                book = {
                    file = file,
                    title = title,
                    author = author,
                    base = base,
                    series = series,
                    series_index = series_index,
                    language = language,
                    description = description,
                    pages = pages,
                    status = status,
                    progress = progress,
                    last_read = last_read,
                    last_read_sort = lr,
                    keywords = keywords,
                    tags = tags or {},
                    tags_managed = tags_managed,
                    imported = imported,
                    published = bookinfo and bookinfo.published,
                    rating = bookinfo and bookinfo.rating,
                    review = bookinfo and bookinfo.review,
                    date_started = bookinfo and bookinfo.date_started,
                    date_finished = bookinfo and bookinfo.date_finished,
                    collections = bookinfo and bookinfo.collections,
                    count = #annotations,
                    annotations = annotations,
                    bookmarks = bookmarks,
                    board = board,
                    exported = os.date("%Y-%m-%d"),
                    hash = hashBook(title, author, annotations, meta, bookmarks, board,
                        sticker_mode, stickers_folder),
                }
            end
        end
    end

    if self.book_cache then
        self.book_cache[file] = book
    end
    return book
end

function M:buildBooks(files)
    local books = {}
    for __, file in ipairs(files) do
        local open = self:openReader(file)
        local live = open and open.annotation and open.annotation.annotations
        local ok, book = pcall(self.buildBook, self, file, live)
        if ok then
            if book then
                books[#books + 1] = book
            end
        else
            logger.err("tomedown: cannot read annotations of", file, book)
        end
    end
    return books
end

-- index

function M:buildIndexEntries(dir, export_records, opts)
    local entries = {}
    local new_covers = {}
    local hidden = 0
    local with_covers = getSetting("covers", false)
    local uploaded_assets = opts and opts.uploaded_assets or nil
    local pending_uploads = opts and opts.pending_uploads or nil
    local forced_files = opts and opts.forced_files or nil
    for __, file in ipairs(self:listBookFiles()) do
        -- same live data the export above writes into the book file:
        -- the .sdr still holds the previous flush while the book is open
        local open = self:openReader(file)
        local live = open and open.annotation and open.annotation.annotations
        local ok, book = pcall(self.buildBook, self, file, live)
        if not ok then
            logger.err("tomedown: cannot read annotations of", file, book)
            book = nil
        end
        if book and lfs.attributes(dir .. "/" .. book.base .. ".md") then
            if shared.getBookExclusion(file) then
                -- the file stays where it is: only the index forgets it
                hidden = hidden + 1
            else
                local cover_leaf = book.base:match("([^/]+)$") or book.base
                local cover_rel = Cover.relPath(cover_leaf, getCoversFolder())
                local wants_cover = shared.getBookCovers(file)
                local is_cm_book = (getMarkdownStyle(file) == "commonmark")
                local rec_entry = export_records and export_records[file]
                local prev_cm_entry = type(rec_entry) == "table" and (rec_entry.cover_cm == true) or false
                local stale_cover_size = wants_cover and (is_cm_book ~= prev_cm_entry)
                local has_cover = wants_cover and not stale_cover_size
                    and (lfs.attributes(dir .. "/" .. cover_rel, "mode") == "file")
                if not has_cover and with_covers and wants_cover then
                    -- backfill (or resize when switching CommonMark <-> Standard/Obsidian)
                    local force_this = stale_cover_size or (forced_files and forced_files[file] == true) or false
                    local ens_rel, on_disk = self:ensureCover(file, book.base, dir, {
                        force = force_this,
                        uploaded_assets = not force_this and uploaded_assets or nil,
                        pending_uploads = pending_uploads,
                    })
                    has_cover = ens_rel ~= nil
                    if has_cover then
                        if type(rec_entry) == "table" then
                            rec_entry.cover_cm = is_cm_book or nil
                        end
                        if on_disk then
                            new_covers[#new_covers + 1] = dir .. "/" .. cover_rel
                        end
                    end
                end
                local special = 0
                for __, a in ipairs(book.annotations or {}) do
                    if a.special then
                        special = special + 1
                    end
                end
                local index_tags = {}
                local seen_itags = {}
                local function add_itag(t)
                    local s = render.sanitizeTag(t)
                    if s ~= "" and not seen_itags[s:lower()] then
                        seen_itags[s:lower()] = true
                        index_tags[#index_tags + 1] = s
                    end
                end
                for __, t in ipairs(book.tags or {}) do
                    local sub_tags = render.parseTagList(t)
                    for __, st in ipairs(sub_tags) do
                        add_itag(st)
                    end
                end
                for __, t in ipairs(book.keywords or {}) do
                    local sub_tags = render.parseTagList(t)
                    for __, st in ipairs(sub_tags) do
                        add_itag(st)
                    end
                end
                entries[#entries + 1] = {
                    link = book.base,
                    title = book.title,
                    author = book.author,
                    series = book.series,
                    series_index = book.series_index,
                    tags = index_tags,
                    status = book.status,
                    rating = book.rating,
                    count = book.count,
                    special = special,
                    progress = book.progress,
                    last_read = book.last_read and render.fmtDate(book.last_read)
                        or "",
                    last_read_sort = book.last_read_sort,
                    cover = has_cover and cover_rel or nil,
                }
            end
        end
    end
    table.sort(entries, function(a, b)
        local author_a = tostring(a.author or ""):lower()
        local author_b = tostring(b.author or ""):lower()
        if author_a ~= author_b then
            return author_a < author_b
        end
        return tostring(a.title or ""):lower() < tostring(b.title or ""):lower()
    end)
    return entries, new_covers, hidden
end

function M:buildDigestBooks(opts)
    local list = {}
    local drawings = {}
    local seen_drawings = {}
    local dir = self:getLocalDir()
    local drawings_folder = shared.getDrawingsFolder()
    local snapshots_folder = shared.getSnapshotsFolder()
    local queued_paths = self.queuedUploadPaths and self:queuedUploadPaths() or nil
    local uploaded_assets = opts and opts.uploaded_assets or nil
    local pending_uploads = opts and opts.pending_uploads or nil
    local export_records = (opts and opts.export_records) or getSetting("exports", {})
    for __, file in ipairs(self:listBookFiles()) do
        if shared.getBookExclusion(file) == nil then
            local open = self:openReader(file)
            local live = open and open.annotation and open.annotation.annotations
            local ok, book = pcall(self.buildBook, self, file, live)
            if not ok then
                logger.err("tomedown: cannot read annotations of", file, book)
                book = nil
            end
            if book and book.annotations and #book.annotations > 0 then
                -- board images are not ink, so they are written either way;
                -- with "Handwritten notes" off nothing old is pruned
                local digest_cpath = dir .. "/" .. book.base .. ".canvas"
                local digest_keep_names = Handwritten.canvasReferencedNames(
                    readIfExists(digest_cpath))
                Handwritten.canvasReferencedNames(
                    readIfExists(digest_cpath .. ".bak"), digest_keep_names)
                local rec = export_records and export_records[file] or nil
                local hw = Handwritten.ensureDrawings(book, dir, drawings_folder, {
                    prune = getIncludeHandwritten(file),
                    page_snippet = shared.getHandwrittenPageSnippet(file),
                    document = open and open.document or nil,
                    file = file,
                    prev_hw_assets = rec and rec.hw_assets or nil,
                    keep_stale = Handwritten.hasBoardLink(file)
                        and not Handwritten.findBoardPath(file),
                    keep_names = digest_keep_names,
                    queued_paths = queued_paths,
                    uploaded_assets = uploaded_assets,
                    pending_uploads = pending_uploads,
                })
                for __, p in ipairs(hw or {}) do
                    if not seen_drawings[p] then
                        seen_drawings[p] = true
                        drawings[#drawings + 1] = p
                    end
                end
                local snap_mode = shared.getSnapshotMode(file)
                local snaps = Snapshot.ensure(book, dir, snapshots_folder, {
                    mode = snap_mode,
                    document = open and open.document or nil,
                    sdr_dir = Handwritten.getSidecarDir(file),
                    prune = true,
                    queued_paths = queued_paths,
                    uploaded_assets = uploaded_assets,
                    pending_uploads = pending_uploads,
                })
                for __, p in ipairs(snaps or {}) do
                    if not seen_drawings[p] then
                        seen_drawings[p] = true
                        drawings[#drawings + 1] = p
                    end
                end
                list[#list + 1] = {
                    link = book.base,
                    title = book.title,
                    author = book.author,
                    has_block_ids = shared.getBlockIds(file)
                        and getMarkdownStyle(file) == "obsidian",
                    highlight_color = shared.getHighlightColor(file),
                    annotations = book.annotations,
                }
            end
        end
    end
    return list, drawings
end

function M:exportDigest(touchmenu)
    if touchmenu and touchmenu.closeMenu then
        touchmenu:closeMenu()
    end
    self.book_cache = {}
    local dir = self:getLocalDir()
    util.makePath(dir)
    local digest_path = dir .. "/" .. DIGEST_FILENAME
    local traceback = (debug and debug.traceback) or tostring
    Konnotation.setExportSession(true)
    local ok_digest, digest_books, digest_drawings = xpcall(function()
        return self:buildDigestBooks()
    end, traceback)
    Konnotation.setExportSession(false)
    if not ok_digest then
        error(digest_books, 0)
    end
    local digest_is_std = (getMarkdownStyle() ~= "obsidian")
    local digest_raw_marker = getSetting("special_marker", "callout")
    local digest_md = render.buildDigestMd(digest_books, {
        title = _("Reading digest"),
        exported = os.date("%Y-%m-%d"),
        index_links = effectiveIndexLinks(),
        markdown_style = getMarkdownStyle(),
        visual_style = shared.getEffectiveDigestStyle(),
        with_index = getSetting("with_index", true),
        block_ids = not digest_is_std and getSetting("block_ids", false) or false,
        callout = not digest_is_std and getSetting("callout", false) or false,
        special_marker = (digest_is_std and (digest_raw_marker == "callout"
            or digest_raw_marker == "alert" or digest_raw_marker == "highlight"
            or digest_raw_marker == "highlight_bold")) and "bold" or digest_raw_marker,
        note_style = shared.getNoteStyle(),
        overview_style = shared.getOverviewStyle(),
        highlight_color = shared.getHighlightColor(),
        color_aliases = shared.getEffectiveHighlightColorAliases(),
    })
    local ok, err = util.writeToFile(digest_md, digest_path, true, false, true)
    if not ok then
        UIManager:show(InfoMessage:new{
            text = _("Errors:") .. "\n" .. DIGEST_FILENAME .. ": " .. tostring(err),
        })
        return false
    end
    setSetting("digest_dirty", false)
    local upload_files = { digest_path }
    for __, p in ipairs(digest_drawings or {}) do
        upload_files[#upload_files + 1] = p
    end
    local server = self:getServer()
    local has_upload = getSetting("upload", false) and server ~= nil
    if has_upload and not NetworkMgr:isConnected() then
        self:markPendingUploads(upload_files)
        UIManager:show(Notification:new{
            text = T(_("%1 files exported — upload when online"), #upload_files),
            timeout = 3,
        })
        return true
    end
    UIManager:show(Notification:new{
        text = T(_("%1 files exported locally"), 1),
        timeout = 3,
    })
    if has_upload then
        local upload_info = self:showProgress(T(_("Uploading %1 files to the cloud…"), #upload_files))
        self:uploadPaths(server, upload_files, function(ok_count, fail_count, failed)
            UIManager:close(upload_info)
            local failed_set = {}
            for __, fpath in ipairs(failed) do
                failed_set[fpath] = true
            end
            local ok_paths = {}
            for __, fpath in ipairs(upload_files) do
                if not failed_set[fpath] then
                    ok_paths[#ok_paths + 1] = fpath
                end
            end
            self:clearPendingUploads(ok_paths)
            self:cleanupUploadedAssets(ok_paths, dir, false)
            if #failed > 0 then
                self:markPendingUploads(failed)
                UIManager:show(InfoMessage:new{
                    text = T(_("Cloud: %1 uploaded, %2 errors"), ok_count, fail_count),
                })
            else
                UIManager:show(Notification:new{
                    text = T(_("Cloud: %1 files uploaded"), ok_count),
                    timeout = 3,
                })
            end
        end)
    end
    return true
end


local runExportBody

function M:runExport(files, opts)
    opts = opts or {}
    if opts.auto then
        -- close and suspend only export what changed since last time
        opts.only_updated = true
    end
    -- suspend: write locally and stay completely silent (no widgets, no
    -- network: the device is about to sleep)
    local silent = opts.auto == "suspend"
    self.book_cache = {}
    local state = {}
    local traceback = (debug and debug.traceback) or tostring
    Handwritten.setExportSession(true)
    Konnotation.setExportSession(true)
    local ok_run, run_err = xpcall(function()
        runExportBody(self, files, opts, silent, state)
    end, traceback)
    Handwritten.setExportSession(false)
    Konnotation.setExportSession(false)
    if not ok_run then
        if state.info then
            UIManager:close(state.info)
        end
        error(run_err, 0)
    end
end

runExportBody = function(self, files, opts, silent, state)
    local t0 = time.now()

    local dir = self:getLocalDir()
    util.makePath(dir)
    local current_covers = getCoversFolder()
    if current_covers ~= "covers" and lfs.attributes(dir .. "/covers", "mode") == "directory" then
        if Cover.migrateFolder(dir, "covers", current_covers) then
            shared.remapPendingFolder(dir, "covers", current_covers)
        end
    end
    local current_drawings = shared.getDrawingsFolder()
    if current_drawings ~= "drawings" and lfs.attributes(dir .. "/drawings", "mode") == "directory" then
        if Handwritten.migrateFolder(dir, "drawings", current_drawings) then
            shared.remapPendingFolder(dir, "drawings", current_drawings)
        end
    end
    local current_snapshots = shared.getSnapshotsFolder()
    if current_snapshots ~= "snapshots" and lfs.attributes(dir .. "/snapshots", "mode") == "directory" then
        if Snapshot.migrateFolder(dir, "snapshots", current_snapshots) then
            shared.remapPendingFolder(dir, "snapshots", current_snapshots)
        end
    end
    local current_stickers = shared.getStickersFolder()
    if current_stickers ~= "stickers" and lfs.attributes(dir .. "/stickers", "mode") == "directory" then
        if Konnotation.migrateFolder(dir, "stickers", current_stickers) then
            shared.remapPendingFolder(dir, "stickers", current_stickers)
        end
    end
    local queued_paths = self.queuedUploadPaths and self:queuedUploadPaths() or nil
    local active_server = getSetting("upload", false) and self:getServer() or nil
    local all_uploaded_assets = (active_server and self.cloudAssets)
        and self:cloudAssets(active_server) or nil
    local pending_uploads = getSetting("pending_uploads", {})
    local book_uploaded_assets = (opts.only_updated and not opts.force)
        and all_uploaded_assets or nil
    local forced_files = {}
    if not opts.only_updated or opts.force then
        for __, f in ipairs(files or {}) do
            forced_files[f] = true
        end
    end
    local with_index = getSetting("with_index", true)

    local info
    if not silent and opts.auto ~= "close" and opts.auto ~= "bookinfo" then
        -- auto close: one book straight from the .sdr, the export is
        -- milliseconds - the widget would only flash one more e-ink
        -- refresh between the close and the result notification
        info = self:showProgress(opts.progress_text or _("Export in progress…"))
        state.info = info
    end

    local export_records = getSetting("exports", {})
    local written, errors = {}, {}
    local skipped, exported, excluded = 0, 0, 0
    -- tags met in this run, one count per book: the suggestion cache is
    -- merged once at the end, so a full export writes the setting once
    local known_counts = {}
    local function rememberTags(book)
        local seen = {}
        local function add(tag)
            tag = render.sanitizeTag(tag)
            if tag == "" then
                return
            end
            local key = tag:lower()
            if seen[key] then
                return
            end
            seen[key] = true
            local entry = known_counts[key]
            if entry then
                entry.count = entry.count + 1
            else
                known_counts[key] = { name = tag, count = 1 }
            end
        end
        for __, tag in ipairs(book.keywords or {}) do
            local sub_tags = render.parseTagList(tag)
            for __, st in ipairs(sub_tags) do
                add(st)
            end
        end
        for __, tag in ipairs(book.tags or {}) do
            local sub_tags = render.parseTagList(tag)
            for __, st in ipairs(sub_tags) do
                add(st)
            end
        end
    end
    -- manual edits: "preserve" merges the render into the file on disk
    -- (the reader's zones and front matter stay, the generated block is
    -- rebuilt), "overwrite" writes what was generated; a file whose
    -- block held hand edits is kept as .bak before it is rewritten.
    -- Off by default: tomedown ≤ 0.8 always overwrote every file, and
    -- an upgrade must not change that under the reader's feet. Since
    -- 1.1 every file may hold its own choice and its own heading, and
    -- both stay dormant while the global switch is on: with it on the
    -- switch alone governs every file and names every zone itself,
    -- with it off each file follows what it stored (books:
    -- getBookPreserve and getNotesTitle with the book's file, the
    -- index: getIndexPreserve and its own title)
    local index_title = getNotesTitle(INDEX_FILENAME)
    local backups = 0
    -- the copies in .bak / .bak.1 are what keeps the reader's text when a
    -- file is rewritten: when one cannot be written the file is left as
    -- it is and the export says so, rather than losing the text
    local hold_msg = _("the backup copy could not be written, file left as it is")

    -- a reader who edits the exported file somewhere else (Obsidian on
    -- the desktop, synced through the same cloud folder) must not lose
    -- that text: before the merge, the cloud copy is fetched and used
    -- as the base when it moved on from the last upload. Everything
    -- else (upload off, offline, silent suspend export, the option
    -- turned off) keeps the local file as the base, as before. Since
    -- 1.1 preserve is per book, so the fetch runs per file, only for
    -- the ones that keep a write zone (the `pull` flag below)
    local cloud_pull = getSetting("upload", false)
        and getSetting("cloud_merge", true) and not silent
        and NetworkMgr:isConnected()
    local pull_server = cloud_pull and self:getServer() or nil
    -- a cloud copy that could not be read during this run must not be
    -- pushed over: those files stay out of the upload below and are
    -- queued for the flush, which fetches them again and folds them in
    -- (or keeps them back) before anything goes up
    local unread = {}
    local function mergeBase(rel, md_path, local_old, pull)
        if not pull_server or not pull then
            return local_old, false
        end
        local remote, status = self:fetchRemote(pull_server, md_path, dir)
        if status == "failed" then
            logger.warn("tomedown:", rel,
                "(cloud copy not fetched, holding the upload back)")
            unread[md_path] = true
        end
        if not remote or remote == local_old then
            return local_old, false
        end
        local stored = self:cloudBase(pull_server)
        if stored and stored[rel] and md5(remote) == stored[rel] then
            -- still the copy we uploaded: ours is the newer file
            return local_old, false
        end
        logger.info("tomedown:", rel,
            "was edited elsewhere: folding the cloud copy into the merge")
        return remote, true
    end

    local exported_titles = {}
    for __, file in ipairs(files) do
        local open = self:openReader(file)
        local live = open and open.annotation and open.annotation.annotations
        local allow_auto_import = (shared.getBookExclusion(file) ~= "none" or opts.force == true)
            and shared.getAutoImportBookInfo()
        local ok, book = pcall(self.buildBook, self, file, live,
            allow_auto_import and { allow_auto_import = true } or nil)
        if not ok then
            logger.err("tomedown: cannot read annotations of", file, book)
            errors[#errors + 1] = ffiUtil.basename(tostring(file))
        elseif book then
            local exclusion = shared.getBookExclusion(file)
            if exclusion == "none" and not opts.force then
                -- "Do not export" wins over every automatic run; the
                -- manual "Export this book" asks for this one on purpose
                excluded = excluded + 1
            else
                rememberTags(book)
                local md_path = dir .. "/" .. book.base .. ".md"
                local record = export_records[file]
                -- what this book chose (or the global default): its file is
                -- folded or rewritten on its own, never on its neighbours'
                local preserve = shared.getBookPreserve(file)
                local mode = preserve and "preserve" or "overwrite"
                local export_fmt = shared.getExportFormat(file)
                local write_md = export_fmt ~= "txt"
                local write_txt = export_fmt == "txt" or export_fmt == "both"
                local txt_path = dir .. "/" .. book.base .. ".txt"
                local canvas_wanted = write_md and shared.getBoardCanvas(file)
                local canvas_bd_path = canvas_wanted and Handwritten.findBoardPath(file) or nil
                local canvas_bd_sig
                if canvas_bd_path then
                    local attr = lfs.attributes(canvas_bd_path)
                    if type(attr) == "table" then
                        canvas_bd_sig = tostring(attr.modification or 0) .. ":" .. tostring(attr.size or 0)
                    end
                end
                local old_cpath = record and record.base and record.base ~= book.base
                    and (dir .. "/" .. record.base .. ".canvas") or nil
                local canvas_clear_stale = canvas_wanted and not canvas_bd_path
                    and record and record.canvas_src ~= nil
                    and not Handwritten.hasBoardLink(file)
                    and (lfs.attributes(dir .. "/" .. book.base .. ".canvas", "mode") == "file"
                        or (old_cpath and lfs.attributes(old_cpath, "mode") == "file"))
                local want_canvas_path = canvas_bd_path and (dir .. "/" .. book.base .. ".canvas") or nil
                if opts.only_updated and record and record.hash == book.hash
                    and not canvas_clear_stale
                    and (not write_md or lfs.attributes(md_path))
                    and (not write_txt or lfs.attributes(txt_path))
                    and (not want_canvas_path
                        or (lfs.attributes(want_canvas_path) and record.canvas_src == canvas_bd_sig)) then
                    skipped = skipped + 1
                else
                    local md_dir = md_path:match("^(.*)/[^/]+$")
                    if md_dir and md_dir ~= dir then
                        util.makePath(md_dir)
                    end
                    local cover_rel, cover_on_disk = nil, false
                    if write_md then
                        cover_rel, cover_on_disk = self:ensureCover(file, book.base, dir, {
                            force = opts.force,
                            uploaded_assets = book_uploaded_assets,
                            pending_uploads = pending_uploads,
                        })
                    end
                    local book_cover = cover_rel
                    if book_cover and book.base:find("/", 1, true) then
                        book_cover = "../" .. book_cover
                    end
                    local hw_written, hw_active, hw_has_vector, hw_assets = {}, nil, false, nil
                    if write_md then
                        local linked_bd = Handwritten.findBoardPath(file)
                        hw_written, hw_active, hw_has_vector, hw_assets = Handwritten.ensureDrawings(
                            book, dir, current_drawings, {
                                prune = getIncludeHandwritten(file),
                                page_snippet = shared.getHandwrittenPageSnippet(file),
                                document = open and open.document or nil,
                                file = file,
                                prev_hw_assets = record and record.hw_assets or nil,
                                keep_stale = Handwritten.hasBoardLink(file)
                                    and (not linked_bd or Handwritten.loadBoard(linked_bd) == nil),
                                defer_prune = true,
                                force = opts.force,
                                queued_paths = queued_paths,
                                uploaded_assets = book_uploaded_assets,
                                pending_uploads = pending_uploads,
                            })
                    end
                    local snap_mode = shared.getSnapshotMode(file)
                    local snap_written, snap_failed = {}, false
                    if write_md then
                        local snap_open = self:openReader(file)
                        snap_written, snap_failed = Snapshot.ensure(book, dir, current_snapshots, {
                            mode = snap_mode,
                            document = snap_open and snap_open.document or nil,
                            sdr_dir = Handwritten.getSidecarDir(file),
                            prune = true,
                            force = opts.force,
                            queued_paths = queued_paths,
                            uploaded_assets = book_uploaded_assets,
                            pending_uploads = pending_uploads,
                        })
                    end
                    local sticker_mode = shared.getKonnotationStickers(file)
                    local stickers_written = {}
                    if write_md then
                        stickers_written = Konnotation.ensureStickers(book, dir, current_stickers, {
                            mode = sticker_mode,
                            book_base = book.base,
                            force = opts.force,
                            queued_paths = queued_paths,
                            uploaded_assets = book_uploaded_assets,
                            pending_uploads = pending_uploads,
                        })
                    end
                    local is_std_book = (getMarkdownStyle(file) ~= "obsidian")
                    local raw_marker = shared.getSpecialMarker(file)
                    local render_opts = {
                        no_chapter_label = _("No chapter"),
                        cover = book_cover,
                        callout = not is_std_book and shared.getEveryHighlightSpecial(file) or false,
                        block_ids = not is_std_book and shared.getBlockIds(file) or false,
                        special_marker = (is_std_book and (raw_marker == "callout"
                            or raw_marker == "alert" or raw_marker == "highlight"
                            or raw_marker == "highlight_bold")) and "bold" or raw_marker,
                        note_style = shared.getNoteStyle(file),
                        notes_title = getNotesTitle(file),
                        markers = preserve,
                        fm_enabled = shared.getFrontmatterEnabled(file),
                        fm_hidden = shared.getFrontmatterHidden(file),
                        fm_order = shared.getFrontmatterOrder(file),
                        fm_last_read = shared.getFrontmatterLastRead(file),
                        custom_fields = shared.getCustomFrontmatterFields(file),
                        highlight_details = shared.getHighlightDetails(file),
                        chapter_headings = shared.getChapterHeadings(file),
                        highlight_context = shared.getHighlightContext(file),
                        highlight_color = shared.getHighlightColor(file),
                        color_aliases = shared.getEffectiveHighlightColorAliases(),
                        highlight_separator = shared.getHighlightSeparator(file),
                        list_item_highlights = shared.getListItemHighlights(file),
                        book_heading = shared.getBookHeading(file),
                        overview_style = shared.getOverviewStyle(file),
                        reading_dashboard = shared.getReadingDashboard(file),
                        with_index = with_index,
                        with_digest = getSetting("with_digest", false),
                        book_visual_style = shared.getBookVisualStyle(file),
                        dashboard_style = shared.getHarmonizeBookStyle(file)
                            and shared.getBookVisualStyle(file) or shared.getDashboardStyle(file),
                        synopsis_style = shared.getHarmonizeBookStyle(file)
                            and shared.getBookVisualStyle(file) or shared.getSynopsisStyle(file),
                        body_tags_style = shared.getHarmonizeBookStyle(file)
                            and shared.getBookVisualStyle(file) or shared.getBodyTagsStyle(file),
                        showcase_style = shared.getHarmonizeBookStyle(file)
                            and shared.getBookVisualStyle(file) or shared.getShowcaseStyle(file),
                        synopsis_mode = shared.getSynopsisMode(file),
                        book_synopsis = shared.getBookSynopsis(file),
                        body_tags = shared.getBodyTags(file),
                        special_showcase = shared.getSpecialShowcase(file),
                        index_links = effectiveIndexLinks(file),
                        markdown_style = getMarkdownStyle(file),
                        konnotation_stickers = sticker_mode,
                    }
                    local md = render.buildBookMd(book, render_opts)
                    -- fold the file on disk into the render: the reader's
                    -- zones and front matter come across, the block is rebuilt
                    local content = md
                    local local_existing = readIfExists(md_path)
                    if not local_existing and record and record.base
                            and record.base ~= book.base then
                        local_existing = readIfExists(dir .. "/" .. record.base .. ".md")
                    end
                    if not local_existing and write_md then
                        local snapshot = readIfExists(md_path .. ".bak")
                        if snapshot then
                            local_existing = snapshot
                        end
                    end
                    local old, from_cloud = mergeBase(book.base .. ".md", md_path,
                        local_existing, preserve)
                    -- Preserve coming back on brings the parked file back:
                    -- the file on disk is plain (no zone) while the .bak
                    -- holds the zoned file from the moment preserve went
                    -- off, so that file is the base of this export and the
                    -- reader's notes are in the file again. If the plain
                    -- file is not the one this plugin wrote (the reader
                    -- typed into it while preserve was off) its text cannot
                    -- come across by itself: it is kept as the safety copy.
                    local restored = false
                    local hold
                    if write_md then
                        shared.normalizeBackups(md_path)
                        if old and preserve and not isZoned(old) then
                            local snapshot = readIfExists(md_path .. ".bak")
                            if isZoned(snapshot) then
                                if not ownCopy(record and record.disk, old) then
                                    if keepSafety(md_path, old) then
                                        backups = backups + 1
                                    else
                                        hold = hold_msg
                                    end
                                end
                                old = snapshot
                                restored = true
                            end
                        end
                        -- The cloud copy moved on and has a zone while this
                        -- device holds a parked .bak with notes it never got (a
                        -- second Tomedown with cloud merge off, a sync conflict):
                        -- taking one of the two would lose the other. The copy
                        -- the rewrite replaces is kept as the safety copy, and
                        -- the cloud text becomes the base with the parked notes
                        -- folded in.
                        local recovered = false
                        if old and preserve and from_cloud and isZoned(old) then
                            local disk_now = readIfExists(md_path)
                            local snapshot = readIfExists(md_path .. ".bak")
                            if (not disk_now or not isZoned(disk_now))
                                    and isZoned(snapshot) then
                                -- keep what the rewrite replaces: the plain file
                                -- when it holds the reader's own text, the cloud
                                -- copy otherwise
                                local safety = old
                                if disk_now
                                        and not ownCopy(record and record.disk, disk_now) then
                                    safety = disk_now
                                end
                                local union = merge.uniteZones(old, snapshot)
                                if union and keepSafety(md_path, safety) then
                                    old = union
                                    recovered = true
                                    backups = backups + 1
                                else
                                    hold = hold_msg
                                end
                            end
                        end
                        if old then
                            local custom_owned
                            local g_raw_cf = shared.getRawCustomFrontmatterFields(nil)
                            local b_raw_cf = shared.getRawCustomFrontmatterFields(file)
                            if g_raw_cf or b_raw_cf then
                                custom_owned = {}
                                for __, f in ipairs(g_raw_cf or {}) do
                                    custom_owned[f.key:lower()] = true
                                end
                                for __, f in ipairs(b_raw_cf or {}) do
                                    custom_owned[f.key:lower()] = true
                                end
                            end
                            local merged, merge_info = merge.apply(old, md,
                                record and record.regions,
                                { mode = mode, notes_title = getNotesTitle(file),
                                  bookinfo = book.imported,
                                  last_read_owned = shared.isFrontmatterLastReadManaged(file),
                                  custom_owned = custom_owned })
                            content = merged
                            -- when restored or recovered, the parked file stays in .bak as it is:
                            -- it is replaced only when preserve goes off again
                            if not restored and not recovered then
                                if merge_info.backup
                                        and not ownCopy(record and record.disk, old) then
                                    -- the reader had written inside the block (or
                                    -- the file has to be rebuilt from scratch): the
                                    -- previous file is kept whole, as the safety
                                    -- copy, before the rebuilt one replaces it
                                    if keepSafety(md_path, old) then
                                        backups = backups + 1
                                    else
                                        hold = hold_msg
                                    end
                                elseif not preserve and isZoned(old) then
                                    -- the book goes from zoned to plain, which is
                                    -- what turning preserve off does: the file is
                                    -- parked in .bak until preserve comes back
                                    if shared.parkZone(md_path, old) then
                                        backups = backups + 1
                                    else
                                        hold = hold_msg
                                    end
                                elseif not preserve and (book.board == nil or book.board.hidden)
                                        and #book.annotations == 0
                                        and #book.bookmarks == 0
                                        and not ownCopy(record and record.disk, old) then
                                    -- nothing left to export: the empty note must
                                    -- not take the reader's text with it
                                    if keepSafety(md_path, old) then
                                        backups = backups + 1
                                    else
                                        hold = hold_msg
                                    end
                                end
                            end
                        end
                    end
                    local written_ok, err = true, nil
                    if hold then
                        written_ok, err = false, hold
                    else
                        if write_md then
                            written_ok, err =
                                util.writeToFile(content, md_path, true, false, true)
                        elseif write_txt and lfs.attributes(md_path, "mode") == "file" then
                            local old_md = readIfExists(md_path)
                            if old_md then
                                shared.parkZone(md_path, old_md)
                                os.remove(md_path)
                            end
                        end
                        if written_ok and write_txt then
                            local txt_head, txt_tail
                            local split_doc = merge.split(write_md and content or (local_existing or ""))
                            if split_doc and split_doc.blocks then
                                local h = split_doc.blocks[1] and split_doc.blocks[1].text or ""
                                h = h:gsub("#[^\n]*<!%-%- tomedown:notes %-%->\n?", "", 1)
                                if h:find("%S") then
                                    txt_head = h
                                end
                                local t = split_doc.blocks[3] and split_doc.blocks[3].text or ""
                                if t:find("%S") then
                                    txt_tail = t
                                end
                            end
                            local txt_content = render.buildBookTxt(book, {
                                no_chapter_label = _("No chapter"),
                                notes_title = getNotesTitle(file),
                                user_notes_head = txt_head,
                                user_notes_tail = txt_tail,
                                highlight_details = shared.getHighlightDetails(file),
                                chapter_headings = shared.getChapterHeadings(file),
                                highlight_context = shared.getHighlightContext(file),
                            })
                            local tok, terr = util.writeToFile(txt_content, txt_path, true, false, true)
                            if not tok then
                                written_ok, err = false, terr
                            end
                        elseif written_ok and write_md and not write_txt then
                            if lfs.attributes(txt_path, "mode") == "file" then
                                os.remove(txt_path)
                            end
                        end
                    end
                    local canvas_path
                    local canvas_queue = false
                    local canvas_snap = record and record.canvas_snap or nil
                    local canvas_disk = record and record.canvas_disk or nil
                    local canvas_src = record and record.canvas_src or nil
                    local canvas_preserved = record and record.canvas_preserved
                    local canvas_parked = record and record.canvas_parked or nil
                    local cpath = dir .. "/" .. book.base .. ".canvas"
                    if written_ok and old_cpath then
                        local function moveIfMissing(src, dst)
                            if lfs.attributes(src, "mode") ~= "file"
                                    or lfs.attributes(dst, "mode") then
                                return
                            end
                            if os.rename(src, dst) then
                                return
                            end
                            local data = readIfExists(src)
                            if data and shared.replaceFile(dst, data) then
                                os.remove(src)
                            end
                        end
                        moveIfMissing(old_cpath, cpath)
                        for __, slot in ipairs(shared.BACKUP_SLOTS) do
                            moveIfMissing(old_cpath .. slot, cpath .. slot)
                        end
                    end
                    if written_ok and (canvas_bd_path or canvas_clear_stale) then
                        local bd = canvas_bd_path and Handwritten.loadBoard(canvas_bd_path)
                            or (canvas_clear_stale and { items = {}, strings = {} } or nil)
                        if bd then
                            local valid_block_ids = {}
                            if type(content) == "string" then
                                for hid in (content .. "\n"):gmatch("[ \t]%^(hl%-[%w%-]+)[ \t]*\r?\n") do
                                    valid_block_ids[hid] = true
                                end
                            end
                            local fallback_quotes = {}
                            if type(old) == "string" then
                                local buf = {}
                                for line in (old .. "\n"):gmatch("(.-)\n") do
                                    local q = line:match("^>%s?(.*)$")
                                    if q then
                                        if not q:match("^%[!%w+%]") then
                                            local clean, hid = q:match("^(.-)%s+%^(hl%-[%w%-]+)%s*$")
                                            if hid then
                                                if clean ~= "" then buf[#buf + 1] = clean end
                                                if #buf > 0 and not fallback_quotes[hid] then
                                                    fallback_quotes[hid] = table.concat(buf, "\n")
                                                end
                                                buf = {}
                                            else
                                                buf[#buf + 1] = q
                                            end
                                        end
                                    else
                                        buf = {}
                                    end
                                end
                            end
                            local hl_id_by_seed, hl_id_by_pos, draw_rel_by_id = {}, {}, {}
                            for __, a in ipairs(book.annotations or {}) do
                                if a.id and valid_block_ids[a.id] then
                                    if a.id_seed and not hl_id_by_seed[a.id_seed] then
                                        hl_id_by_seed[a.id_seed] = a.id
                                    end
                                    if a.id_pos and not hl_id_by_pos[a.id_pos] then
                                        hl_id_by_pos[a.id_pos] = a.id
                                    end
                                end
                                if a.drawing_id and (a.drawing_vault_rel or a.drawing) then
                                    draw_rel_by_id[a.drawing_id] = a.drawing_vault_rel or a.drawing
                                end
                            end
                            if type(book.board) == "table" then
                                for __, c in ipairs(book.board.cards or {}) do
                                    if c.drawing_id and (c.drawing_vault_rel or c.drawing) then
                                        draw_rel_by_id[c.drawing_id] = c.drawing_vault_rel or c.drawing
                                    end
                                end
                                for __, sk in ipairs(book.board.sketches or {}) do
                                    if sk.drawing_id and (sk.drawing_vault_rel or sk.drawing) then
                                        draw_rel_by_id[sk.drawing_id] = sk.drawing_vault_rel or sk.drawing
                                    end
                                end
                            end
                            local fresh_canvas = Handwritten.buildCanvas(bd, {
                                book_md_rel = book.base .. ".md",
                                vault_prefix = shared.resolveBoardCanvasVaultFolder(dir, file),
                                block_ids = render_opts.block_ids,
                                scale = shared.getBoardCanvasScale(file),
                                edge_anchor = shared.getBoardCanvasEdges(file),
                                drawing_rel_by_id = draw_rel_by_id,
                                hl_id_by_seed = hl_id_by_seed,
                                hl_id_by_pos = hl_id_by_pos,
                            })
                            local existing_canvas, local_canvas, snap_in, pulled = nil, nil, nil, false
                            -- same two copies as the note: .bak is the canvas
                            -- parked while preserve is off, .bak.1 a safety copy
                            local base_snap, safe = canvas_snap, true
                            if preserve then
                                local_canvas = readIfExists(cpath)
                                local parked = canvas_parked and readIfExists(cpath .. ".bak")
                                if parked then
                                    if local_canvas and not ownCopy(canvas_disk, local_canvas) then
                                        safe = keepSafety(cpath, local_canvas)
                                        if safe then backups = backups + 1 end
                                    end
                                    local_canvas, base_snap = parked, canvas_parked.snap
                                end
                                existing_canvas, pulled = mergeBase(book.base .. ".canvas", cpath, local_canvas, true)
                                -- a cloud copy descends from the last upload,
                                -- not from what was written here since
                                snap_in = pulled and record and record.canvas_cloud_snap
                                    or base_snap
                            else
                                local on_disk = readIfExists(cpath)
                                local was_preserved = canvas_preserved
                                if on_disk and was_preserved == nil then
                                    was_preserved = (old and isZoned(old))
                                        or (canvas_snap ~= nil and ownCopy(canvas_disk, on_disk)
                                            and Handwritten.canvasHasUserEdits(on_disk, canvas_snap))
                                end
                                if on_disk and was_preserved then
                                    local older = readIfExists(cpath .. ".bak")
                                    if older and not canvas_parked then
                                        safe = keepSafety(cpath, older)
                                    end
                                    safe = safe and shared.replaceFile(cpath .. ".bak", on_disk)
                                    if safe then
                                        canvas_parked = { snap = canvas_snap }
                                        canvas_preserved = false
                                        backups = backups + 1
                                    end
                                elseif on_disk and not ownCopy(canvas_disk, on_disk) then
                                    safe = keepSafety(cpath, on_disk)
                                    if safe then backups = backups + 1 end
                                end
                            end
                            if not safe then
                                logger.warn("tomedown: no backup, canvas left as it is:", cpath)
                            elseif not unread[cpath] then
                                local merge_opts = {
                                    valid_block_ids = valid_block_ids,
                                    fallback_quotes = fallback_quotes,
                                }
                                if pulled then
                                    -- never-uploaded local nodes must survive
                                    -- a cloud copy pulled from another device
                                    merge_opts.local_canvas = local_canvas
                                    merge_opts.local_snap = base_snap
                                    merge_opts.cloud_snap = record and record.canvas_cloud_snap
                                    merge_opts.keep_unsynced_local = not (record and record.canvas_cloud_snap)
                                end
                                local cok, new_snap, encoded, cinfo = Handwritten.writeCanvas(
                                    cpath, existing_canvas, fresh_canvas, snap_in, merge_opts)
                                if cinfo and cinfo.invalid_json then
                                    backups = backups + 1
                                elseif cok and encoded then
                                    local new_digest = md5(encoded)
                                    if pulled then
                                        Handwritten.carryCanvasFlags(new_snap, base_snap)
                                    end
                                    local prev_preserved = record and record.canvas_preserved
                                    local want_preserved = preserve and true or false
                                    local preserve_flipped = prev_preserved ~= nil
                                        and prev_preserved ~= want_preserved
                                    canvas_snap = new_snap
                                    canvas_preserved = want_preserved
                                    if preserve then canvas_parked = nil end
                                    canvas_src = canvas_bd_sig
                                    if opts.force or preserve_flipped
                                            or old_cpath or not canvas_disk or canvas_disk ~= new_digest then
                                        canvas_path = cpath
                                        canvas_queue = true
                                    end
                                    canvas_disk = new_digest
                                end
                            end
                        end
                    end
                    if written_ok and write_md then
                        local keep_names = Handwritten.canvasReferencedNames(
                            readIfExists(cpath))
                        Handwritten.canvasReferencedNames(
                            readIfExists(cpath .. ".bak"), keep_names)
                        Handwritten.pruneDrawings(book, dir, current_drawings, {
                            prune = getIncludeHandwritten(file),
                            keep_stale = Handwritten.hasBoardLink(file)
                                and not Handwritten.findBoardPath(file),
                            has_vector = hw_has_vector,
                            active_files = hw_active,
                            queued_paths = queued_paths,
                            keep_names = keep_names,
                        })
                    end
                    if written_ok then
                        exported = exported + 1
                        if #exported_titles < 10 and book.title and tostring(book.title) ~= "" then
                            exported_titles[#exported_titles + 1] = tostring(book.title)
                        end
                        if write_md then
                            written[#written + 1] = md_path
                        end
                        if canvas_queue and canvas_path then
                            written[#written + 1] = canvas_path
                        end
                        if write_txt then
                            written[#written + 1] = txt_path
                        end
                        if cover_rel and cover_on_disk and write_md then
                            written[#written + 1] = dir .. "/" .. cover_rel
                        end
                        for __, hw_path in ipairs(hw_written) do
                            written[#written + 1] = hw_path
                        end
                        for __, snap_path in ipairs(snap_written) do
                            written[#written + 1] = snap_path
                        end
                        for __, stk_path in ipairs(stickers_written) do
                            written[#written + 1] = stk_path
                        end
                        export_records[file] = {
                            hash = snap_failed and nil or book.hash,
                            base = book.base,
                            date = os.date("%Y-%m-%d"),
                            cover_cm = (cover_rel and getMarkdownStyle(file) == "commonmark") or nil,
                            -- what we would have generated: the proof the
                            -- next export compares the regions against
                            regions = merge.fingerprints(merge.split(md)),
                            -- the file as it left our hands: proof that the
                            -- next run needs no copy of it (ownCopy above)
                            disk = md5(content),
                            canvas_snap = canvas_snap,
                            canvas_cloud_snap = record and record.canvas_cloud_snap or nil,
                            canvas_disk = canvas_disk,
                            canvas_src = canvas_src,
                            canvas_preserved = canvas_preserved,
                            canvas_parked = canvas_parked,
                            hw_assets = (write_md and hw_assets and next(hw_assets)) and hw_assets
                                or (not write_md and record and record.hw_assets or nil),
                        }
                        if shared.getBookInfoRemoval(file) then
                            -- the fields are gone from the note: the book
                            -- stops being managed, tags stay editable in
                            -- the shared keyword list
                            metadata.forget(file)
                        elseif book.imported then
                            -- what the next automatic update compares to
                            metadata.saveSnapshot(file)
                        end
                    else
                        errors[#errors + 1] = book.base .. ": " .. tostring(err)
                    end
                end
            end -- exclusion
        end
    end
    shared.mergeKnownTags(known_counts)
    local ms_books = time.to_ms(time.since(t0))
    local t1 = time.now()

    if with_index then
        local index_path = dir .. "/" .. INDEX_FILENAME
        -- index_dirty: the order changed (or the file is missing) but
        -- no book did, so the index alone has to be rebuilt
        if exported > 0 or not lfs.attributes(index_path)
                or getSetting("index_dirty", false) then
            -- the index keeps its zone when its own switch says so, or
            -- when the global switch covers it: no book choice turns it
            -- on behind the reader's back any more
            local index_preserve = shared.getIndexPreserve()
            -- what the last export left in the file, to tell our own
            -- output from anything the reader wrote in it
            local index_disk = getSetting("index_disk")
            local entries, new_covers, hidden = self:buildIndexEntries(dir, export_records, {
                uploaded_assets = all_uploaded_assets,
                pending_uploads = pending_uploads,
                forced_files = forced_files,
            })
            local index_md = render.buildIndexMd(entries, {
                title = _("Book index"),
                exported = os.date("%Y-%m-%d"),
                show_covers = getSetting("covers", false),
                notes_title = index_title,
                markers = index_preserve,
                index_order = getSetting("index_order", "author"),
                index_layout = getSetting("index_layout", "tags_below"),
                index_links = effectiveIndexLinks(),
                markdown_style = getMarkdownStyle(),
                index_style = shared.getEffectiveIndexStyle(),
                index_tags_mode = shared.getIndexTagsMode(),
                hidden_books = hidden,
                reading_now = shared.getReadingNow(),
                completed_books = shared.getCompletedBooks(),
                index_dashboard = shared.getIndexDashboard(),
                index_tag_cloud = shared.getIndexTagCloud(),
                index_sections_order = shared.getIndexSectionsOrder(),
                with_digest = getSetting("with_digest", false),
            })
            -- the index is a region too: the reader may have annotated it
            local content = index_md
            local old_index, index_from_cloud = mergeBase(INDEX_FILENAME,
                index_path, readIfExists(index_path), index_preserve)
            -- the same road as the books: the index comes back from its
            -- parked file when preserve returns
            local restored_index = false
            local hold_index
            shared.normalizeBackups(index_path)
            if old_index and index_preserve and not isZoned(old_index) then
                local snapshot = readIfExists(index_path .. ".bak")
                if isZoned(snapshot) then
                    if not ownCopy(index_disk, old_index) then
                        if keepSafety(index_path, old_index) then
                            backups = backups + 1
                        else
                            hold_index = hold_msg
                        end
                    end
                    old_index = snapshot
                    restored_index = true
                end
            end
            -- the same recovery as the books: the cloud copy is the base
            -- and the parked index goes with it, not under it
            local recovered_index = false
            if old_index and index_preserve and index_from_cloud
                    and isZoned(old_index) then
                local disk_now = readIfExists(index_path)
                local snapshot = readIfExists(index_path .. ".bak")
                if (not disk_now or not isZoned(disk_now))
                        and isZoned(snapshot) then
                    local safety = old_index
                    if disk_now and not ownCopy(index_disk, disk_now) then
                        safety = disk_now
                    end
                    local union = merge.uniteZones(old_index, snapshot)
                    if union and keepSafety(index_path, safety) then
                        old_index = union
                        recovered_index = true
                        backups = backups + 1
                    else
                        hold_index = hold_msg
                    end
                end
            end
            if old_index then
                local merged, merge_info = merge.apply(old_index, index_md,
                    getSetting("index_regions"),
                    { mode = index_preserve and "preserve" or "overwrite",
                      notes_title = index_title })
                content = merged
                -- when restored or recovered, the parked index stays in .bak as it is
                if not restored_index and not recovered_index then
                    if merge_info.backup
                            and not ownCopy(index_disk, old_index) then
                        if keepSafety(index_path, old_index) then
                            backups = backups + 1
                        else
                            hold_index = hold_msg
                        end
                    elseif not index_preserve and isZoned(old_index) then
                        -- the index goes from zoned to plain: it is parked
                        -- in .bak until preserve comes back
                        if shared.parkZone(index_path, old_index) then
                            backups = backups + 1
                        else
                            hold_index = hold_msg
                        end
                    end
                end
            end
            local index_ok, index_err
            if hold_index then
                index_ok, index_err = false, hold_index
            else
                index_ok, index_err =
                    util.writeToFile(content, index_path, true, false, true)
            end
            if index_ok then
                written[#written + 1] = index_path
                setSetting("index_regions",
                    merge.fingerprints(merge.split(index_md)))
                setSetting("index_disk", md5(content))
                -- the order the index was built with is now on disk
                setSetting("index_dirty", false)
                -- covers pulled in by the backfill above join the upload
                for __, path in ipairs(new_covers) do
                    written[#written + 1] = path
                end
            else
                -- a silent failure here leaves the old index in place
                -- while the export reports success (a file held open by
                -- another app: Obsidian on Windows, an editor anywhere)
                errors[#errors + 1] = INDEX_FILENAME .. ": "
                    .. tostring(index_err)
            end
        end
    end
    if getSetting("with_digest", false) then
        local digest_path = dir .. "/" .. DIGEST_FILENAME
        if exported > 0 or not lfs.attributes(digest_path)
                or getSetting("digest_dirty", false) then
            local digest_books, digest_drawings = self:buildDigestBooks({
                uploaded_assets = book_uploaded_assets,
                pending_uploads = pending_uploads,
                export_records = export_records,
            })
            local digest_is_std = (getMarkdownStyle() ~= "obsidian")
            local digest_raw_marker = getSetting("special_marker", "callout")
            local digest_md = render.buildDigestMd(digest_books, {
                title = _("Reading digest"),
                exported = os.date("%Y-%m-%d"),
                index_links = effectiveIndexLinks(),
                markdown_style = getMarkdownStyle(),
                visual_style = shared.getEffectiveDigestStyle(),
                with_index = with_index,
                block_ids = not digest_is_std and getSetting("block_ids", false) or false,
                callout = not digest_is_std and getSetting("callout", false) or false,
                special_marker = (digest_is_std and (digest_raw_marker == "callout"
                    or digest_raw_marker == "alert" or digest_raw_marker == "highlight"
                    or digest_raw_marker == "highlight_bold")) and "bold" or digest_raw_marker,
                note_style = shared.getNoteStyle(),
                overview_style = shared.getOverviewStyle(),
                highlight_color = shared.getHighlightColor(),
                color_aliases = shared.getEffectiveHighlightColorAliases(),
            })
            local digest_ok, digest_err =
                util.writeToFile(digest_md, digest_path, true, false, true)
            if digest_ok then
                setSetting("digest_dirty", false)
                written[#written + 1] = digest_path
                if digest_drawings and #digest_drawings > 0 then
                    local seen_written = {}
                    for __, wp in ipairs(written) do
                        seen_written[wp] = true
                    end
                    for __, dp in ipairs(digest_drawings) do
                        if not seen_written[dp] then
                            seen_written[dp] = true
                            written[#written + 1] = dp
                        end
                    end
                end
            else
                errors[#errors + 1] = DIGEST_FILENAME .. ": "
                    .. tostring(digest_err)
            end
        end
    end
    local ms_index = time.to_ms(time.since(t1))
    Handwritten.setExportSession(false)
    Konnotation.setExportSession(false)

    setSetting("exports", export_records)
    -- remembered for the Status panel (also for silent suspend exports)
    setSetting("last_export", {
        at = os.time(),
        exported = exported,
        skipped = skipped,
        errors = #errors,
        backups = backups,
        titles = exported_titles,
    })
    if info then
        UIManager:close(info)
        state.info = nil
    end
    local ms_total = time.to_ms(time.since(t0))
    logger.info(string.format(
        "tomedown: export done: exported=%d skipped=%d errors=%d"
        .. " books=%dms index=%dms rest=%dms total=%dms",
        exported, skipped, #errors, ms_books, ms_index,
        ms_total - ms_books - ms_index, ms_total))

    -- two separate results: the local export is reported right away,
    -- so a reader who never enables the cloud does not wait for an
    -- upload phase that does not exist for them
    local function reportExport(offline_pending)
        if silent then
            return
        end
        -- auto close of a book without new highlights: no message at all
        if opts.auto == "close" and exported == 0 and #errors == 0 then
            return
        end
        -- book info update: silent when it worked, the error window
        -- below is the only thing the reader ever sees from it
        if opts.auto == "bookinfo" and #errors == 0 then
            return
        end
        self:showResult(exported, skipped, errors, offline_pending,
            opts.auto, backups, excluded)
    end
    local function reportUpload(uploaded, upload_failed)
        if upload_failed > 0 then
            UIManager:show(InfoMessage:new{
                text = T(_("Cloud: %1 uploaded, %2 errors"), uploaded, upload_failed),
            })
            return
        end
        if opts.auto == "bookinfo" then
            return
        end
        UIManager:show(Notification:new{
            text = T(_("Cloud: %1 files uploaded"), uploaded),
            timeout = 3,
        })
    end

    local server = self:getServer()
    local has_upload = getSetting("upload", false) and server and #written > 0
    local queued = has_upload and (silent or not NetworkMgr:isConnected())
    if queued then
        -- no network work now: queue for the next connection
        self:markPendingUploads(written)
    end
    reportExport(queued)

    if has_upload and not queued then
        -- a file whose cloud copy could not be read stays out of this
        -- push and is queued: the flush fetches it again and folds it
        -- in, instead of the export overwriting a copy it never saw
        local push, held = {}, {}
        for __, path in ipairs(written) do
            if unread[path] then
                held[#held + 1] = path
            else
                push[#push + 1] = path
            end
        end
        if #held > 0 then
            self:markPendingUploads(held)
        end
        if #push == 0 then
            -- every file was held back: say it out loud instead of
            -- looking like a clean export
            UIManager:show(InfoMessage:new{
                text = T(_("Cloud: %1 files kept back, will retry"), #held),
            })
            self:finishDeferredFlush()
            return
        end
        -- stays open for the whole upload phase, retries included
        -- with backoff: without this the screen stays silent for minutes
        local upload_info = self:showProgress(T(_("Uploading %1 files to the cloud…"), #push))
        self:uploadPaths(server, push, function(ok_count, fail_count, failed)
            UIManager:close(upload_info)
            if #failed > 0 then
                self:markPendingUploads(failed)
            end
            local failed_set = {}
            for __, path in ipairs(failed) do
                failed_set[path] = true
            end
            local ok_paths = {}
            for __, path in ipairs(push) do
                if not failed_set[path] then
                    ok_paths[#ok_paths + 1] = path
                end
            end
            self:clearPendingUploads(ok_paths)
            -- the vault copy is now the master one: drop the transferred
            -- covers from the device (the .md files stay local, they are
            -- the library this plugin reads its history from)
            self:cleanupUploadedAssets(ok_paths, dir, true)
            reportUpload(ok_count, fail_count)
        end)
    elseif not silent then
        self:finishDeferredFlush()
    end
end

-- What started an automatic export, for the notification prefix.
-- Manual runs stay unlabelled in the toast — the reader just tapped
-- the menu entry — but the error window, which stays on screen after
-- a background close, always names its trigger.
local function autoTriggerLabel(auto)
    if auto == "close" then
        return _("Closing")
    end
    if auto == "bookinfo" then
        return _("Book info")
    end
    return nil
end

--- The local outcome: a toast right after the export finishes, an
-- InfoMessage (stays on screen) when something went wrong. The cloud
-- reports separately, in reportUpload's own notification. `auto` is
-- opts.auto of the run: automatic toasts carry their trigger, manual
-- ones do not; the error window is always labelled. `backups` counts
-- the files kept as .bak because the reader had written inside their
-- generated block.
function M:showResult(exported, skipped, errors, offline_pending,
        auto, backups, excluded)
    local lines = {}
    if exported > 0 then
        if offline_pending then
            lines[#lines + 1] = T(_("%1 files exported — upload when online"), exported)
        else
            lines[#lines + 1] = T(_("%1 files exported locally"), exported)
        end
    else
        lines[#lines + 1] = _("No files exported")
    end
    if skipped > 0 then
        lines[#lines + 1] = T(_("%1 files unchanged, skipped"), skipped)
    end
    if excluded and excluded > 0 then
        lines[#lines + 1] = T(_("%1 files excluded from the export"), excluded)
    end
    if backups and backups > 0 then
        lines[#lines + 1] = T(_("%1 files backed up (.bak)"), backups)
    end
    if #errors > 0 then
        lines[#lines + 1] = _("Errors:") .. "\n" .. table.concat(errors, "\n")
        local trigger = autoTriggerLabel(auto) or _("Manual")
        UIManager:show(InfoMessage:new{
            text = trigger .. " · " .. table.concat(lines, "\n"),
        })
        return
    end
    local prefix = ""
    local auto_label = autoTriggerLabel(auto)
    if auto_label then
        prefix = auto_label .. " · "
    end
    UIManager:show(Notification:new{
        text = prefix .. table.concat(lines, " · "),
        timeout = 3,
    })
end

return M
