--[[
Merge a fresh render into the note already on disk, region by region.

The generated blocks live between tomedown markers (see
tomedown_render.beginMarker): whatever sits outside them belongs to
the reader and is carried over untouched. Every export rebuilds the
block from the render — the notes belong above the marker now — while
the hash inside the begin marker (or, for markers from older builds,
the fingerprint stored at the last export) tells whether the reader
had written inside it: the file is then flagged so the caller can keep
it as .bak before it is rewritten.

Pure module: tomedown_render for the markers and digests, ffi/sha2 for
md5 (the test suite stubs it), nothing from KOReader.
]]

local render = require("tomedown_render")
local md5 = require("ffi/sha2").md5

local merge = {}

-- keys the exporter owns: always taken from the fresh render, even when
-- the file on disk says something else (Obsidian rewrites properties);
-- tags is the exception, merged as a union
local OWNED = {
    tomedown = true, title = true, author = true, cover = true,
    series = true, series_index = true, language = true, pages = true,
    exported = true, highlights = true, special = true, status = true,
    progress = true,
}
merge.OWNED = OWNED

-- Keys owned only while a book has been imported into Tomedown: they
-- come from the reader's KOReader data, so the exporter must be able to
-- take them out again when the reader stops managing the book. A book
-- that was never imported keeps those keys as the reader's own.
local BOOKINFO_OWNED = {
    published = true, rating = true, review = true,
    date_started = true, date_finished = true, collections = true,
    tomedown_book_tags = true,
}
merge.BOOKINFO_OWNED = BOOKINFO_OWNED

-- Patterns are tolerant on purpose: the suffix after the region name
-- (the human-readable hint) and the end marker's own name are ignored,
-- so files written by older builds keep parsing. The hash inside a
-- begin marker is optional: markers predating it parse as well.
local BEGIN_PATTERN_HASH = "<!%-%- tomedown:begin ([%w_]+)%s+hash=(%w+)[^\n]*%-%->\n"
local BEGIN_PATTERN = "<!%-%- tomedown:begin ([%w_]+)[^\n]*%-%->\n"
local END_PATTERN = "<!%-%- tomedown:end[^\n]*%-%->"

-- A file synced through Windows or an editor that writes a UTF-8 BOM or
-- CRLF line endings must parse like any other note: normalize once on
-- the way in so split, digest and frontmatter see plain LF lines.
local function normalizeText(s)
    if type(s) ~= "string" then
        return s
    end
    if s:sub(1, 3) == "\239\187\191" then
        s = s:sub(4)
    end
    return (s:gsub("\r\n", "\n"))
end

--- Split a note into its frontmatter and its alternating zone/region
-- blocks. Zones are the text between markers (the reader's), regions
-- the generated content inside them. Returns nil when the file has no
-- complete marker pairs (a legacy export, an export written with
-- preserve off, or a mangled file): the caller then decides between
-- rebuilding it and adopting its text.
function merge.split(md)
    if type(md) ~= "string" then
        return nil
    end
    md = normalizeText(md)
    if md:sub(-1) ~= "\n" then
        md = md .. "\n"
    end
    local fm, rest = md:match("^%-%-%-\n(.-)\n%-%-%-\n(.*)$")
    if not fm then
        return nil
    end
    local blocks = {}
    local pos = 1
    local found = false
    while true do
        local s, e, name, hash = rest:find(BEGIN_PATTERN_HASH, pos)
        if not s then
            s, e, name = rest:find(BEGIN_PATTERN, pos)
        end
        if not s then
            blocks[#blocks + 1] = { kind = "zone", text = rest:sub(pos) }
            break
        end
        blocks[#blocks + 1] = { kind = "zone", text = rest:sub(pos, s - 1) }
        local cs, ce = rest:find(END_PATTERN, e + 1)
        if not cs then
            return nil
        end
        blocks[#blocks + 1] = { kind = "region", name = name, hash = hash,
            text = rest:sub(e + 1, cs - 1) }
        found = true
        pos = ce + 1
    end
    if not found then
        return nil
    end
    return { fm = fm, blocks = blocks }
end

--- Rebuild a note from its parts, byte for byte.
function merge.join(doc)
    local s = "---\n" .. doc.fm .. "\n---\n"
    for __, b in ipairs(doc.blocks) do
        if b.kind == "zone" then
            s = s .. b.text
        else
            s = s .. render.beginMarker(b.name, b.hash) .. "\n" .. b.text
                .. render.endMarker(b.name)
        end
    end
    if s:sub(-1) ~= "\n" then
        s = s .. "\n"
    end
    return s
end

-- ------------------------------------------------------- joined zones

-- The paragraphs the reader wrote in one zone: blank lines separate
-- them, the plugin's heading and the invitation seeded by older builds
-- are not the reader's writing and come out first.
local function zoneParagraphs(zone)
    local keep = {}
    for line in (zone .. "\n"):gmatch("(.-)\n") do
        if not line:find("<!-- tomedown:notes -->", 1, true)
                and line ~= render.notesInvite() then
            keep[#keep + 1] = line
        end
    end
    local out = {}
    for para in (table.concat(keep, "\n") .. "\n\n"):gmatch("(.-)\n%s*\n") do
        local trimmed = para:gsub("^%s+", ""):gsub("%s+$", "")
        if trimmed ~= "" then
            out[#out + 1] = trimmed
        end
    end
    return out
end

-- The first line tells a note from another: a paragraph rewritten in
-- the cloud keeps its opening line, so it is not copied twice.
local function firstLine(para)
    return para:match("^([^\n]*)") or ""
end

--- Fold the reader's zones of a parked copy into the base of a merge.
-- When the base of an export is the cloud copy (it moved on while this
-- device held the notes parked in .bak), taking one of the two would
-- lose the other. The base keeps its text and its order, and every
-- paragraph that exists only in the parked copy is appended after it.
-- The heading, the invitation and paragraphs already present (whole or
-- by their first line) are not repeated, so a run of the merge cannot
-- grow the file. Returns nil when either document has no complete
-- markers: the caller then holds the export instead of choosing a side.
function merge.uniteZones(base_md, parked_md)
    local base, parked = merge.split(base_md), merge.split(parked_md)
    if not base or not parked then
        return nil
    end
    local blocks = {}
    for i, b in ipairs(base.blocks) do
        local other = parked.blocks[i]
        if b.kind ~= "zone" or not other or other.kind ~= "zone" then
            blocks[i] = b
        else
            local seen = { text = {}, line = {} }
            for __, p in ipairs(zoneParagraphs(b.text)) do
                seen.text[p] = true
                seen.line[firstLine(p)] = true
            end
            local text = b.text
            for __, p in ipairs(zoneParagraphs(other.text)) do
                local first = firstLine(p)
                if not seen.text[p] and not seen.line[first] then
                    text = text:gsub("%s+$", "") .. "\n\n" .. p .. "\n"
                    seen.text[p] = true
                    seen.line[first] = true
                end
            end
            blocks[i] = { kind = "zone", text = text }
        end
    end
    return merge.join({ fm = base.fm, blocks = blocks })
end

-- ------------------------------------------------------ fingerprints

--- md5 of every region of a rendered note: the reference the next
-- export compares the file on disk against.
function merge.fingerprints(doc)
    local fps = {}
    if not doc then
        return fps
    end
    for __, b in ipairs(doc.blocks) do
        if b.kind == "region" then
            fps[b.name] = md5(b.text)
        end
    end
    return fps
end

-- ---------------------------------------------------------------- frontmatter

-- { order = { keys }, blocks = { key = { lines } }, loose = { lines } }:
-- a line that fits neither a key nor a continuation (Obsidian can
-- produce odd YAML) is kept verbatim in `loose` instead of failing the
-- whole parse, so one odd line never costs the reader their front matter
local function parseFm(fm)
    local order, blocks, loose = {}, {}, {}
    local current
    for line in (fm .. "\n"):gmatch("(.-)\n") do
        local key = line:match("^([%w_-]+):")
        if key then
            current = key
            order[#order + 1] = key
            blocks[key] = { line }
        elseif current and (line == "" or line:match("^[ \t]")) then
            blocks[current][#blocks[current] + 1] = line
        else
            loose[#loose + 1] = line
        end
    end
    return { order = order, blocks = blocks, loose = loose }
end

--- Merge the frontmatter: the exporter's keys win, tags are the union
-- of both sides, any key only the user knows about is kept verbatim.
-- `tomedown_book_tags` is the ledger of the tags chosen from the book's
-- own menu: an old managed tag that is gone from the new ledger is
-- dropped from the union, while tags written by hand stay. When the
-- rendered file carries no ledger at all, nothing is managed (a book
-- that never chose, or settings that were reset) and the file's own
-- ledger and tags are left alone.
local function itemValue(line)
    return line:match("^%s*-%s+(.*)$")
end

-- comparison form of a tag: surrounding quotes stripped, lower case
local function tagKey(value)
    if not value then
        return nil
    end
    value = tostring(value):gsub("%s+$", "")
    local quoted = value:match('^"(.*)"$') or value:match("^'(.*)'$")
    if quoted then
        value = quoted
    end
    return value:lower()
end

-- Obsidian does not accept a tag made only of digits: an old export
-- may still carry one, and the union should clean it out.
local function validTagKey(value)
    local key = tagKey(value)
    if not key or key == "" or key:match("^%d+$") then
        return nil
    end
    return key
end

local function tagSet(block)
    local set = {}
    if not block then
        return set
    end
    for i = 2, #block do
        local key = validTagKey(itemValue(block[i]))
        if key then
            set[key] = true
        end
    end
    return set
end

function merge.mergeFrontmatter(disk_fm, rendered_fm, extra_owned)
    disk_fm = normalizeText(disk_fm)
    rendered_fm = normalizeText(rendered_fm)
    local disk = parseFm(disk_fm)
    local rendered = parseFm(rendered_fm)
    local function owned(key)
        local lk = type(key) == "string" and key:lower() or key
        return OWNED[key] or OWNED[lk]
            or (extra_owned and (extra_owned[key] or extra_owned[lk]))
    end
    local old_managed = tagSet(disk.blocks.tomedown_book_tags)
    local new_managed = tagSet(rendered.blocks.tomedown_book_tags)
    local manages_tags = rendered.blocks.tomedown_book_tags ~= nil
    local out = {}
    for __, key in ipairs(rendered.order) do
        local lines = rendered.blocks[key]
        if key == "tags" then
            local seen = {}
            local merged = { lines[1] }
            for i = 2, #lines do
                local tag = validTagKey(itemValue(lines[i]))
                if tag then
                    seen[tag] = true
                end
                merged[#merged + 1] = lines[i]
            end
            local disk_tags = disk.blocks.tags or {}
            for i = 2, #disk_tags do
                local tag = validTagKey(itemValue(disk_tags[i]))
                if tag and not seen[tag] then
                    local drop = manages_tags
                        and old_managed[tag] and not new_managed[tag]
                    if not drop then
                        seen[tag] = true
                        merged[#merged + 1] = disk_tags[i]
                    end
                end
            end
            for __, line in ipairs(merged) do
                out[#out + 1] = line
            end
        elseif key == "tomedown_book_tags" then
            -- an empty ledger is the signal "the reader cleared the
            -- tags": it has done its job above and is not written back
            if next(new_managed) ~= nil then
                for __, line in ipairs(lines) do
                    out[#out + 1] = line
                end
            end
        else
            for __, line in ipairs(lines) do
                out[#out + 1] = line
            end
        end
    end
    -- keys the exporter dropped or never knew: the user's, kept as is
    for __, key in ipairs(disk.order) do
        if not owned(key) and key ~= "tags" and not rendered.blocks[key] then
            for __, line in ipairs(disk.blocks[key]) do
                out[#out + 1] = line
            end
        end
    end
    -- lines the parse could not place: kept verbatim at the end
    for __, line in ipairs(disk.loose) do
        if line:find("%S") then
            out[#out + 1] = line
        end
    end
    return table.concat(out, "\n")
end

-- --------------------------------------------------------------------- apply

local function regionNames(doc)
    local names = {}
    for __, b in ipairs(doc.blocks) do
        if b.kind == "region" then
            names[#names + 1] = b.name
        end
    end
    return table.concat(names, ",")
end

-- The zones are framed on the way out, whatever shape they had on
-- disk: the head zone keeps two blank lines between the front matter
-- and the begin marker, the tail zone (below the end marker) starts
-- with one and never glues to the marker. Both are idempotent, so a
-- file that already looks right passes through a merge unchanged.
local function frameHead(zone)
    if not zone:find("%S") then
        return "\n\n"
    end
    local body = {}
    for line in (zone .. "\n"):gmatch("(.-)\n") do
        body[#body + 1] = line
    end
    while #body > 0 and body[1]:match("^%s*$") do
        table.remove(body, 1)
    end
    while #body > 0 and body[#body]:match("^%s*$") do
        table.remove(body)
    end
    return "\n\n" .. table.concat(body, "\n") .. "\n\n\n"
end

local function frameTail(zone)
    if not zone:find("%S") then
        return ""
    end
    if zone:sub(1, 2) ~= "\n\n" then
        zone = (zone:sub(1, 1) == "\n") and ("\n" .. zone)
            or ("\n\n" .. zone)
    end
    if zone:sub(-1) ~= "\n" then
        zone = zone .. "\n"
    end
    return zone
end

-- The head zone of a preserve merge, with the plugin's heading on top:
-- the old heading line is dropped first (wherever the reader moved it,
-- so a renamed title lands at once and a file from before the heading
-- gets it added), and the invitation seeded by older builds goes with
-- it, wherever it sits. The zone is framed for writing: two blank lines
-- below the heading and two above the marker. Both shapes are
-- idempotent, so a file that already looks right passes through a
-- merge unchanged.
-- title == "" exports the zone without a heading, title == nil (a
-- caller that does not pass the option) leaves the zone untouched.
local function frameHeadWithHeading(zone, title)
    if title == nil then
        return frameHead(zone)
    end
    zone = (zone:gsub("#[^\n]*<!%-%- tomedown:notes %-%->\n?", "", 1))
    -- what the reader wrote: blank lines at the edge and the seeded
    -- invitation never count as writing
    local invite_line = render.notesInvite()
    local body = {}
    for line in (zone .. "\n"):gmatch("(.-)\n") do
        if line ~= invite_line then
            body[#body + 1] = line
        end
    end
    while #body > 0 and body[1]:match("^%s*$") do
        table.remove(body, 1)
    end
    while #body > 0 and body[#body]:match("^%s*$") do
        table.remove(body)
    end
    -- a plain export wrote its heading without the tag: the line the
    -- current setting titles goes too, the framed zone gets a fresh
    -- tagged one (a heading the reader wrote differently stays theirs)
    if title ~= "" and #body > 0 and body[1] == "## " .. title then
        table.remove(body, 1)
    end
    local out = {}
    if title ~= "" then
        out[#out + 1] = render.notesHeading(title)
    end
    out[#out + 1] = ""
    out[#out + 1] = ""
    if #body > 0 then
        for __, line in ipairs(body) do
            out[#out + 1] = line
        end
        out[#out + 1] = ""
        out[#out + 1] = ""
    end
    return table.concat(out, "\n") .. "\n"
end

-- did the reader write inside this block? With a hash in the marker the
-- block itself answers; markers from older builds fall back to the
-- fingerprint stored at the last export, and with none we cannot prove
-- an edit (the block counts as ours)
local function regionEdited(db, stored_fp, alt_text)
    if db.hash then
        if render.digest(db.text) == db.hash then
            return false
        end
        if alt_text and render.digest(alt_text) == db.hash then
            return false
        end
        return true
    end
    if stored_fp then
        if md5(db.text) == stored_fp then
            return false
        end
        if alt_text and md5(alt_text) == stored_fp then
            return false
        end
        return true
    end
    return false
end

local function isEditorialAttrLine(line)
    local s = (line or ""):gsub("^>%s?", ""):gsub("%s+$", "")
    return s:find("^—%s+[*_].*[*_]") ~= nil
        or s:find("^—%s+%[%^%d+%]$") ~= nil
end

local function isListItemQuote(quote_lines)
    for __, raw in ipairs(quote_lines) do
        local s = raw:gsub("^>%s?", "")
        if s ~= "[!highlight]" and s ~= "[!IMPORTANT]" then
            return s:find("^%- ") ~= nil
        end
    end
    return false
end

local COLOR_EMOJI_PREFIXES = {
    "🟡", "🔴", "🔵", "🟢", "🟠", "🟣", "⚪", "⚫", "🟤",
}

local function isListItemMetaLine(s)
    local t = (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then
        return false
    end
    local core = t:gsub("%s+%^hl%-[%w%-]+$", ""):gsub("%s+%[%^%d+%]$", "")
    if core == "" then
        return t:find("^%[%^%d+%]") ~= nil
    end
    if core:find("^—%s+[*_].*[*_]$") or core:find("%s+—%s+[*_].*[*_]$") then
        return true
    end
    if core:find("^✍️%s+") or core:find("^#[%w_%-%/]+$") then
        return true
    end
    for __, emj in ipairs(COLOR_EMOJI_PREFIXES) do
        if core:sub(1, #emj) == emj then
            return true
        end
    end
    return false
end

local function stripListItemInlineSuffix(s)
    s = s:gsub("%s+%^hl%-[%w%-]+$", "")
    s = s:gsub("%s+%[%^%d+%]$", "")
    s = s:gsub("%s+—%s+[*_].*[*_]$", "")
    s = s:gsub("%s+✍️%s+.*$", "")
    s = s:gsub("%s+#[%w_%-%/]+$", "")
    for __, emj in ipairs(COLOR_EMOJI_PREFIXES) do
        local pos = s:find(" " .. emj .. " ", 1, true)
        if pos then
            s = s:sub(1, pos - 1)
            break
        end
    end
    return s
end

local function canonicalQuoteKey(quote_lines)
    if #quote_lines > 0 then
        local first = quote_lines[1]:gsub("^>%s?", ""):gsub("%s+$", "")
        if first:find("^%[![%w_%-]+%]") and first ~= "[!highlight]" and first ~= "[!IMPORTANT]" then
            return nil
        end
    end
    local is_list_item = isListItemQuote(quote_lines)
    local raw_content = {}
    local img_alt
    for idx, raw in ipairs(quote_lines) do
        -- skip editorial attribution line at end of quote
        if is_list_item or idx ~= #quote_lines or not isEditorialAttrLine(raw) then
            if is_list_item and raw:find("^>%s%s+%- %*%*[^*\n]+:%*%*") then
                break
            end
            local s = raw:gsub("^>%s?", "")
            if s ~= "[!highlight]" and s ~= "[!IMPORTANT]" then
                if is_list_item and #raw_content == 0 and not img_alt then
                    s = s:gsub("^%- ", "")
                end
                local s_no_id = s:gsub("%s+%^hl%-[%w%-]+$", "")
                if s_no_id:match("^!%[.-%]%(.-%)$") then
                    img_alt = img_alt or s_no_id:match("^!%[(.-)%]%(.-%)$")
                else
                    raw_content[#raw_content + 1] = s
                end
            end
        end
    end
    if is_list_item and #raw_content > 1 and isListItemMetaLine(raw_content[#raw_content]) then
        table.remove(raw_content)
    elseif is_list_item and #raw_content > 0 then
        raw_content[#raw_content] = stripListItemInlineSuffix(raw_content[#raw_content])
    end
    local norm = {}
    for __, s in ipairs(raw_content) do
        s = s:gsub("%s+%^hl%-[%w%-]+$", "")
        s = s:gsub("^⭐%s*", "")
        s = s:gsub("^==%*%*(.*)%*%*==$", "%1")
        s = s:gsub("^%*%*(.*)%*%*$", "%1")
        s = s:gsub("^==(.*)==$", "%1")
        norm[#norm + 1] = s:gsub("^%s+", ""):gsub("%s+$", "")
    end
    local key = table.concat(norm, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    if key ~= "" then
        return key
    end
    return (img_alt and img_alt ~= "") and img_alt or nil
end

local function isStructuralLine(line)
    return line:find("^>") ~= nil
        or line:find("^#") ~= nil
        or line:find("^%-%-%-+%s*$") ~= nil
        or line:find("^· · ·%s*$") ~= nil
        or line:find("^!%[") ~= nil
        or line:find("^%[%^%d+%]:") ~= nil
end

local function isGeneratedBulletLine(lines, idx)
    local line = lines[idx]
    if not line then
        return false
    end
    if line:find("^%- ") or line:find("^  %S") or line:find("^    %S") then
        return true
    end
    if line:match("^%s*$") and lines[idx + 1]
            and (lines[idx + 1]:find("^  %S") or lines[idx + 1]:find("^    %S")) then
        return true
    end
    return false
end

-- Extract personal comments written below individual quotes inside a
-- generated region on disk, and re-attach them under the matching quotes
-- in the freshly rendered region. Returns:
--   new_rendered_text, stripped_disk_text, all_attached
local function preserveQuoteComments(disk_text, rendered_text)
    if type(disk_text) ~= "string" or type(rendered_text) ~= "string" then
        return rendered_text, nil, true
    end
    local dlines = {}
    for line in (disk_text):gmatch("(.-)\n") do
        dlines[#dlines + 1] = line
    end
    local comments = {}
    local stripped = {}
    local seen_counts = {}
    local has_comments = false
    local idx = 1
    while idx <= #dlines do
        if dlines[idx]:find("^>") then
            local qlines = {}
            while idx <= #dlines and dlines[idx]:find("^>") do
                qlines[#qlines + 1] = dlines[idx]
                stripped[#stripped + 1] = dlines[idx]
                idx = idx + 1
            end
            local qkey = canonicalQuoteKey(qlines)
            local had_editorial_attr = #qlines > 1 and isEditorialAttrLine(qlines[#qlines])
            local had_list_item = isListItemQuote(qlines)
            -- copy optional blank line + generated metadata bullets or editorial lines
            local probe = idx
            while probe <= #dlines and dlines[probe]:match("^%s*$") do
                probe = probe + 1
            end
            local has_bullet = probe <= #dlines and dlines[probe]:find("^%- ") ~= nil
            if has_bullet or had_editorial_attr or had_list_item then
                if qkey then
                    seen_counts[qkey] = (seen_counts[qkey] or 0) + 1
                    qkey = qkey .. "#" .. tostring(seen_counts[qkey])
                end
                if has_bullet then
                    while idx < probe do
                        stripped[#stripped + 1] = dlines[idx]
                        idx = idx + 1
                    end
                    while idx <= #dlines and isGeneratedBulletLine(dlines, idx) do
                        stripped[#stripped + 1] = dlines[idx]
                        idx = idx + 1
                    end
                elseif had_editorial_attr then
                    while true do
                        local ep = idx
                        while ep <= #dlines and dlines[ep]:match("^%s*$") do
                            ep = ep + 1
                        end
                        if ep <= #dlines and dlines[ep]:find("^%*%*[^*\n]+:%*%*") then
                            while idx <= ep do
                                stripped[#stripped + 1] = dlines[idx]
                                idx = idx + 1
                            end
                        else
                            break
                        end
                    end
                end
                local np = idx
                while np <= #dlines and dlines[np]:match("^%s*$") do
                    np = np + 1
                end
                if np <= #dlines and dlines[np]:find("^>%s*%[!note%]") then
                    while idx < np do
                        stripped[#stripped + 1] = dlines[idx]
                        idx = idx + 1
                    end
                    while idx <= #dlines and dlines[idx]:find("^>") do
                        stripped[#stripped + 1] = dlines[idx]
                        idx = idx + 1
                    end
                end
            else
                qkey = nil
            end
            -- anything before the next structural boundary that has non-blank
            -- text is a personal comment attached to this quote
            local gap_start = idx
            while idx <= #dlines and not isStructuralLine(dlines[idx]) do
                idx = idx + 1
            end
            local gap = {}
            for g = gap_start, idx - 1 do
                gap[#gap + 1] = dlines[g]
            end
            local has_text = false
            for __, gl in ipairs(gap) do
                if gl:find("%S") then
                    has_text = true
                    break
                end
            end
            if has_text and qkey then
                while #gap > 0 and gap[1]:match("^%s*$") do
                    table.remove(gap, 1)
                end
                while #gap > 0 and gap[#gap]:match("^%s*$") do
                    table.remove(gap)
                end
                comments[#comments + 1] = {
                    key = qkey,
                    lines = gap,
                    attached = false,
                }
                has_comments = true
                stripped[#stripped + 1] = ""
            else
                for g = gap_start, idx - 1 do
                    stripped[#stripped + 1] = dlines[g]
                end
            end
        else
            stripped[#stripped + 1] = dlines[idx]
            idx = idx + 1
        end
    end
    if not has_comments then
        return rendered_text, nil, true
    end

    local by_key = {}
    for __, c in ipairs(comments) do
        by_key[c.key] = c
    end

    local rlines = {}
    for line in (rendered_text):gmatch("(.-)\n") do
        rlines[#rlines + 1] = line
    end
    local out = {}
    local rseen = {}
    local ridx = 1
    while ridx <= #rlines do
        if rlines[ridx]:find("^>") then
            local qlines = {}
            while ridx <= #rlines and rlines[ridx]:find("^>") do
                qlines[#qlines + 1] = rlines[ridx]
                out[#out + 1] = rlines[ridx]
                ridx = ridx + 1
            end
            local qkey = canonicalQuoteKey(qlines)
            local had_editorial_attr = #qlines > 1 and isEditorialAttrLine(qlines[#qlines])
            local had_list_item = isListItemQuote(qlines)
            local probe = ridx
            while probe <= #rlines and rlines[probe]:match("^%s*$") do
                probe = probe + 1
            end
            local has_bullet = probe <= #rlines and rlines[probe]:find("^%- ") ~= nil
            if has_bullet or had_editorial_attr or had_list_item then
                if qkey then
                    rseen[qkey] = (rseen[qkey] or 0) + 1
                    qkey = qkey .. "#" .. tostring(rseen[qkey])
                end
                if has_bullet then
                    while ridx < probe do
                        out[#out + 1] = rlines[ridx]
                        ridx = ridx + 1
                    end
                    while ridx <= #rlines and isGeneratedBulletLine(rlines, ridx) do
                        out[#out + 1] = rlines[ridx]
                        ridx = ridx + 1
                    end
                elseif had_editorial_attr then
                    while true do
                        local ep = ridx
                        while ep <= #rlines and rlines[ep]:match("^%s*$") do
                            ep = ep + 1
                        end
                        if ep <= #rlines and rlines[ep]:find("^%*%*[^*\n]+:%*%*") then
                            while ridx <= ep do
                                out[#out + 1] = rlines[ridx]
                                ridx = ridx + 1
                            end
                        else
                            break
                        end
                    end
                end
                local np = ridx
                while np <= #rlines and rlines[np]:match("^%s*$") do
                    np = np + 1
                end
                if np <= #rlines and rlines[np]:find("^>%s*%[!note%]") then
                    while ridx < np do
                        out[#out + 1] = rlines[ridx]
                        ridx = ridx + 1
                    end
                    while ridx <= #rlines and rlines[ridx]:find("^>") do
                        out[#out + 1] = rlines[ridx]
                        ridx = ridx + 1
                    end
                end
            else
                qkey = nil
            end
            local entry = qkey and by_key[qkey]
            if entry then
                out[#out + 1] = ""
                for __, cl in ipairs(entry.lines) do
                    out[#out + 1] = cl
                end
                entry.attached = true
            end
        else
            out[#out + 1] = rlines[ridx]
            ridx = ridx + 1
        end
    end

    local all_attached = true
    for __, c in ipairs(comments) do
        if not c.attached then
            all_attached = false
            break
        end
    end
    local stripped_text = table.concat(stripped, "\n") .. "\n"
    local merged_rendered = table.concat(out, "\n") .. "\n"
    return merged_rendered, stripped_text, all_attached
end

-- a file we cannot merge but do generate ourselves: markers we cannot
-- parse, or a v0.8 export (our front matter, no markers at all)
local function rebuildable(disk_md)
    if disk_md:find("tomedown:", 1, true) then
        return true
    end
    local fm = disk_md:match("^%-%-%-\n(.-)\n%-%-%-\n")
    if not fm then
        return false
    end
    return fm:find("exported:", 1, true) ~= nil
        and fm:find("  - ebook", 1, true) ~= nil
end

-- a file without markers of its own: its text becomes the zone above
-- the generated block, nothing of it is lost (and the current heading
-- of the write zone joins on top, when one is given)
local function adopt(disk_md, rendered, title, extra_owned)
    local disk_fm, disk_body = disk_md:match("^%-%-%-\n(.-)\n%-%-%-\n(.*)$")
    if not disk_fm then
        disk_body = disk_md
    end
    local out = {
        fm = disk_fm and merge.mergeFrontmatter(disk_fm, rendered.fm, extra_owned)
            or rendered.fm,
        blocks = {},
    }
    out.blocks[1] = { kind = "zone",
        text = frameHeadWithHeading("\n" .. disk_body, title) }
    out.blocks[2] = rendered.blocks[2]
    out.blocks[3] = { kind = "zone", text = frameTail("") }
    return merge.join(out)
end

-- one-time conversion from the old three-region layout (preamble,
-- highlights, bookmarks): the zone above the preamble stays above, the
-- zones between and below the old regions join below the end marker,
-- and the old generated content is dropped (the render has it again).
-- Regions the reader had edited survive only in the .bak the caller
-- writes: flagged through info.backup.
local function migrate(disk, rendered, stored_fps, title, extra_owned, reason_name)
    stored_fps = stored_fps or {}
    reason_name = reason_name or "restructured"
    local edited, tail_chunks = {}, {}
    for i, b in ipairs(disk.blocks) do
        if b.kind == "region" then
            if regionEdited(b, stored_fps[b.name]) then
                edited[#edited + 1] = b.name
            end
        elseif i > 1 and b.text:find("%S") then
            tail_chunks[#tail_chunks + 1] =
                b.text:gsub("^%s+", ""):gsub("%s+$", "")
        end
    end
    local out = {
        fm = merge.mergeFrontmatter(disk.fm, rendered.fm, extra_owned),
        blocks = {},
    }
    out.blocks[1] = { kind = "zone",
        text = frameHeadWithHeading(disk.blocks[1].text, title) }
    out.blocks[2] = rendered.blocks[2]
    out.blocks[3] = { kind = "zone",
        text = frameTail(table.concat(tail_chunks, "\n\n")) }
    return merge.join(out), {
        reason = reason_name,
        edited = edited,
        backup = #edited > 0 or reason_name == "shape",
    }
end

-- the reader's zones folded into the render's blocks: the head zone
-- gains the current heading, the tail keeps its blank line; the other
-- zones pass through as they sit on disk
local function withZones(disk, rendered, title)
    local blocks = {}
    for i, rb in ipairs(rendered.blocks) do
        if rb.kind == "zone" then
            local text = (disk.blocks[i] and disk.blocks[i].text) or rb.text
            if i == 1 then
                text = frameHeadWithHeading(text, title)
            elseif i == #rendered.blocks then
                text = frameTail(text)
            end
            blocks[i] = { kind = "zone", text = text }
        else
            blocks[i] = rb
        end
    end
    return blocks
end

-- markers damaged beyond parsing (a line deleted or rewritten while
-- the reader was writing): a begin line, even a damaged one, fixes the
-- boundary exactly; without one the render's first stable region line
-- marks where the zone ends, and the file is then also flagged for a
-- .bak. nil when no boundary can be found: the caller rebuilds with a
-- .bak. Returns the document and whether it needs that backup.
local function recoverSplit(disk_md, rendered)
    if not rendered or #rendered.blocks ~= 3 then
        return nil
    end
    local fm, body = disk_md:match("^%-%-%-\n(.-)\n%-%-%-\n(.*)$")
    if not fm then
        return nil
    end
    local region
    for __, b in ipairs(rendered.blocks) do
        if b.kind == "region" then
            region = b
        end
    end
    if not region then
        return nil
    end
    local after
    local risky = false
    local bs = body:find("tomedown:begin", 1, true)
    if bs then
        local nl = body:find("\n", bs, true)
        after = nl and (nl + 1) or (#body + 1)
    else
        local function findLine(text)
            local s = body:find("\n" .. text .. "\n", 1, true)
            if s then
                return s + 1
            end
            if body:sub(1, #text) == text
                and body:sub(#text + 1, #text + 1) == "\n" then
                return 1
            end
            return nil
        end
        -- skip the furniture (rules, the highlights title): those
        -- lines sit in the region at every export and in no note
        local pos
        for line in (region.text .. "\n"):gmatch("(.-)\n") do
            if line:find("%S") and not line:find("^[-*_]+$")
                and not line:find("^# %*%*") then
                pos = findLine(line)
                if pos then
                    break
                end
            end
        end
        if not pos then
            return nil
        end
        after, risky = pos, true
    end
    local epos, eend = body:find(END_PATTERN, after)
    if not epos then
        if bs then
            -- a begin line without its end: damaged beyond the boundary
            return nil
        end
        -- no markers at all: the file was written with preserve off.
        -- Its generated tail goes in favour of the render, the zone
        -- above comes across whole when that tail is still byte
        -- identical to this render (nothing moved since that export),
        -- otherwise up to the first line of the old region found below
        -- (the render has every line of it again) — the furniture in
        -- between is stripped, it is regenerated either way. The file
        -- is flagged for a .bak.
        local s = body:find(region.text, 1, true)
        local zone
        if s then
            zone = body:sub(1, s - 1)
        elseif risky then
            zone = body:sub(1, after - 1)
                :gsub("[^\n]*tomedown:[^\n]*\n?", "")
            while true do
                local stripped = zone:gsub("\n[-*_]+%s*\n?%s*$", "\n")
                    :gsub("\n#[^\n]*%*%*[^\n]*\n?%s*$", "\n")
                    :gsub("\n<p align=\"center\">[^\n]*</p>%s*\n?%s*$",
                        "\n")
                if stripped == zone then
                    break
                end
                zone = stripped
            end
        else
            return nil
        end
        -- the plain export wrote no tag on its heading: the framed zone
        -- drops the line (the current setting titles it again)
        return { fm = fm, blocks = {
            { kind = "zone", text = zone },
            { kind = "region", name = region.name, text = region.text,
                hash = render.digest(region.text) },
            { kind = "zone", text = "" },
        } }, true
    end
    local zone = body:sub(1, after - 1)
        :gsub("[^\n]*tomedown:[^\n]*\n?", "")
    if risky then
        -- region furniture captured above the boundary is dropped:
        -- the render has it again, and the .bak holds it as it was
        while true do
            local stripped = zone:gsub("\n[-*_]+%s*\n?%s*$", "\n")
                :gsub("\n#[^\n]*%*%*[^\n]*\n?%s*$", "\n")
            if stripped == zone then
                break
            end
            zone = stripped
        end
    end
    return { fm = fm, blocks = {
        { kind = "zone", text = zone },
        { kind = "region", name = region.name, text = region.text,
            hash = render.digest(region.text) },
        { kind = "zone", text = body:sub(eend + 1) },
    } }, risky
end

--- Merge rendered_md into disk_md.
--
-- opts.mode: "overwrite" (write the render as generated — neither
--             file is parsed, the export behind preserve off writes
--             no markers into the render anyway)
--            "preserve" (keep the file's front matter and zones, rebuild
--             every generated region from the render)
-- opts.notes_title: title of the heading that names the write zone
--             (current with render.notesHeading); "" exports the zone
--             without a heading, nil leaves the zone's heading alone
-- opts.bookinfo: the book's information is imported, so the keys in
--             BOOKINFO_OWNED belong to the exporter: a key it no
--             longer renders is deleted from the front matter
-- opts.last_read_owned: the optional last_read key is managed by
--             Tomedown, so turning it off drops it on preserve merges
--             while leaving untouched installs' manual keys alone
--
-- Returns the text to write and info = { reason, edited, backup }:
-- "overwrite" | "legacy" | "adopt" | "format" | "shape" |
-- "restructured" | "merged". info.edited lists the regions the reader
-- had written in; info.backup is true when the file on disk held such
-- edits, so the caller can keep it as .bak before overwriting.
function merge.apply(disk_md, rendered_md, stored_fps, opts)
    opts = opts or {}
    if opts.mode ~= "preserve" then
        return rendered_md, { reason = "overwrite", edited = {} }
    end
    if type(disk_md) == "string" then
        disk_md = normalizeText(disk_md)
    end
    local extra_owned
    if opts.bookinfo or opts.last_read_owned or type(opts.custom_owned) == "table" then
        extra_owned = {}
        if opts.bookinfo then
            for k, v in pairs(BOOKINFO_OWNED) do
                extra_owned[k] = v
            end
        end
        if opts.last_read_owned then
            extra_owned.last_read = true
        end
        if type(opts.custom_owned) == "table" then
            for k, v in pairs(opts.custom_owned) do
                if v then
                    extra_owned[tostring(k):lower()] = true
                end
            end
        end
    end
    local rendered = merge.split(rendered_md)
    if not rendered then
        -- preserve folds the render into the file on disk: with no
        -- markers in it there is nothing to fold around, which would
        -- be a bug in tomedown_render (it renders them for this mode)
        return rendered_md, { reason = "shape", edited = {} }
    end
    local disk = merge.split(disk_md)
    local risky
    if not disk then
        disk, risky = recoverSplit(disk_md, rendered)
    end
    if not disk then
        if rebuildable(disk_md) then
            -- rebuilt from the render: the front matter still comes
            -- across, and the file as it was is kept whole as .bak
            local disk_fm = disk_md:match("^%-%-%-\n(.-)\n%-%-%-\n")
            local content = disk_fm and merge.join({
                fm = merge.mergeFrontmatter(disk_fm, rendered.fm, extra_owned),
                blocks = rendered.blocks,
            }) or rendered_md
            return content, { reason = "legacy", edited = {},
                backup = true }
        end
        return adopt(disk_md, rendered, opts.notes_title, extra_owned),
            { reason = "adopt", edited = {} }
    end
    local disk_names = regionNames(disk)
    if disk_names ~= regionNames(rendered) then
        if disk_names == "preamble,highlights,bookmarks" then
            return migrate(disk, rendered, stored_fps, opts.notes_title,
                extra_owned, "restructured")
        end
        return migrate(disk, rendered, stored_fps, opts.notes_title,
            extra_owned, "shape")
    end
    stored_fps = stored_fps or {}

    local edited = {}
    for i, rb in ipairs(rendered.blocks) do
        if rb.kind == "region" then
            local db = disk.blocks[i]
            local new_rtext, stripped_dtext, all_attached =
                preserveQuoteComments(db and db.text, rb.text)
            rb.text = new_rtext
            if not all_attached
                or regionEdited(db, stored_fps[rb.name], stripped_dtext) then
                edited[#edited + 1] = rb.name
            end
        end
    end
    local stamp = disk.fm:match('tomedown:%s*"([^"]*)"')
    local reason = (stamp and stamp ~= render.FORMAT_VERSION)
        and "format" or "merged"
    return merge.join({
        fm = merge.mergeFrontmatter(disk.fm, rendered.fm, extra_owned),
        blocks = withZones(disk, rendered, opts.notes_title),
    }), {
        reason = reason,
        edited = edited,
        backup = #edited > 0 or risky == true,
    }
end

return merge
