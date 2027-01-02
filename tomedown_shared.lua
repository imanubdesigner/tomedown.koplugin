--[[
Settings and file helpers shared by main.lua and the menu, export and
upload modules.

Everything here used to sit at the top of main.lua. The three modules
read the same settings and the same write zone, so the helpers moved
here once instead of being copied into each one. The bodies are
unchanged.
]]

local _ = require("tomedown_i18n")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local util = require("util")

local SETTINGS_KEY = "tomedown"
local M = {}
M.DEFAULT_LOCAL_SUBDIR = "clipboard/tomedown"
local DEFAULT_COVERS_FOLDER = "covers"
local DEFAULT_DRAWINGS_FOLDER = "drawings"
local DEFAULT_SNAPSHOTS_FOLDER = "snapshots"
local DEFAULT_STICKERS_FOLDER = "stickers"
M.INDEX_FILENAME = "00 - Index.md"
M.DIGEST_FILENAME = "00 - Reading Digest.md"
local FILENAME_TEMPLATE = "%A - %T"

-- settings (everything in G_reader_settings under a single key)

local function getSetting(key, default)
    local value = G_reader_settings:readSetting(SETTINGS_KEY, {})[key]
    if value == nil then
        return default
    end
    return value
end

local function setSetting(key, value)
    local settings = G_reader_settings:readSetting(SETTINGS_KEY, {})
    settings[key] = value
    G_reader_settings:saveSetting(SETTINGS_KEY, settings)
end

-- Title of the heading that names the writable zone in an exported
-- file: the file's own title when it asked for one, the global one
-- otherwise (translated default until the reader renames it from the
-- Markdown menu, "" when they asked for no heading at all). Books are
-- keyed the same way as "preserve_books" (the book file path), the
-- index by its filename. The global switch, while it is on, names
-- every zone itself: the per file titles stay where they are, dormant
-- until it is off again.
function M.getNotesTitle(file)
    if file and not getSetting("preserve", false) then
        local titles = getSetting("notes_titles", {})
        if titles[file] ~= nil then
            return titles[file]
        end
    end
    local value = getSetting("notes_title", nil)
    if value == nil then
        return _("My notes...")
    end
    return value
end

function M.setBookNotesTitle(file, title)
    local titles = getSetting("notes_titles", {})
    titles[file] = title
    setSetting("notes_titles", titles)
end

-- preserve per file: while the global switch is on it alone governs
-- every file, and the per book rows stay out of the way; with it off,
-- a book's own choice wins over the default, which stays for books
-- that never chose anything (whoever turned it on under 1.0 keeps it
-- on for every one of them). The map is keyed the same way as
-- "exports", the book file path, and no choice is ever dropped.
function M.getBookPreserve(file)
    local global = getSetting("preserve", false)
    if global then
        return true
    end
    local choice = getSetting("preserve_books", {})[file]
    if choice ~= nil then
        return choice
    end
    return global
end

function M.setBookPreserve(file, on)
    local choices = getSetting("preserve_books", {})
    choices[file] = on and true or false
    setSetting("preserve_books", choices)
end

-- Tags the reader added to a book from its own menu. The map is keyed
-- like "exports" (the book file path). A missing entry means the book
-- never chose anything; an empty table means the tags were cleared on
-- purpose. The difference matters: only an explicit choice lets the
-- export drop the tags it managed before.
function M.getBookTags(file)
    if not file then
        return nil
    end
    local tags = getSetting("book_tags", {})[file]
    if type(tags) ~= "table" then
        return nil
    end
    return tags
end

function M.setBookTags(file, tags)
    local all = getSetting("book_tags", {})
    all[file] = tags or {}
    setSetting("book_tags", all)
end

function M.clearBookTags(file)
    if not file then
        return
    end
    local all = getSetting("book_tags", {})
    all[file] = nil
    setSetting("book_tags", all)
end

-- Imported book info: the explicit, per-book switch that lets Tomedown
-- read rating, review, publication date, reading dates, collections and
-- the shared keywords into the note. A book stays exactly as 1.2.0 left
-- it until it is imported; once imported, the flag also gates ownership
-- of the new frontmatter keys and the automatic updates. Keyed like
-- "exports" (the book file path).
function M.getBookImported(file)
    if not file then
        return false
    end
    return getSetting("bookinfo_imported", {})[file] == true
end

function M.setBookImported(file, on)
    if not file then
        return
    end
    local all = getSetting("bookinfo_imported", {})
    if on then
        all[file] = true
    else
        all[file] = nil
    end
    setSetting("bookinfo_imported", all)
end

-- Automatic updates of imported books. On by default, but it only ever
-- applies to imported books: a normal book is never touched by it.
function M.getAutoBookInfo()
    return getSetting("bookinfo_auto", true) ~= false
end

function M.setAutoBookInfo(on)
    setSetting("bookinfo_auto", on and true or false)
end

-- Global opt-in for auto-importing book info whenever a non-imported,
-- non-opted-out book is exported. Off by default for backward compatibility.
function M.getAutoImportBookInfo()
    return getSetting("bookinfo_auto_import", false) == true
end

function M.setAutoImportBookInfo(on)
    setSetting("bookinfo_auto_import", on and true or false)
end

-- Per-book opt-out recorded when the reader runs "Remove imported book info…".
-- Prevents global auto-import and bulk import from re-importing the book.
function M.getBookInfoOptOut(file)
    return file ~= nil and getSetting("bookinfo_opt_out", {})[file] == true
end

function M.setBookInfoOptOut(file, on)
    if not file then
        return
    end
    local all = getSetting("bookinfo_opt_out", {})
    all[file] = on and true or nil
    setSetting("bookinfo_opt_out", all)
end

-- Per-field date overrides for an imported book. A nil value means
-- "use the automatic date"; an empty string is never stored. The map is
-- keyed by the book file path, then by field name.
local DATE_OVERRIDE_FIELDS = {
    published = true, date_started = true, date_finished = true,
}

function M.getBookOverride(file, field)
    if not file or not DATE_OVERRIDE_FIELDS[field] then
        return nil
    end
    local value = getSetting("bookinfo_dates", {})[file]
    value = type(value) == "table" and value[field] or nil
    return type(value) == "string" and value ~= "" and value or nil
end

function M.setBookOverride(file, field, value)
    if not file or not DATE_OVERRIDE_FIELDS[field] then
        return
    end
    local all = getSetting("bookinfo_dates", {})
    local book = type(all[file]) == "table" and all[file] or {}
    book[field] = type(value) == "string" and value ~= "" and value or nil
    if next(book) then
        all[file] = book
    else
        all[file] = nil
    end
    setSetting("bookinfo_dates", all)
end

function M.clearBookOverrides(file)
    if not file then
        return
    end
    local all = getSetting("bookinfo_dates", {})
    all[file] = nil
    setSetting("bookinfo_dates", all)
end

-- What the auto-update hooks compare against: the summary fields and
-- the shared keywords as they were at the last export. Saved only by a
-- successful export, so a modification made while the feature is off is
-- still seen when it comes back on.
function M.getBookInfoSnapshot(file)
    if not file then
        return nil
    end
    local snapshot = getSetting("bookinfo_snapshot", {})[file]
    return type(snapshot) == "table" and snapshot or nil
end

function M.setBookInfoSnapshot(file, snapshot)
    if not file then
        return
    end
    local all = getSetting("bookinfo_snapshot", {})
    all[file] = snapshot
    setSetting("bookinfo_snapshot", all)
end

function M.clearBookInfoSnapshot(file)
    if not file then
        return
    end
    local all = getSetting("bookinfo_snapshot", {})
    all[file] = nil
    setSetting("bookinfo_snapshot", all)
end

-- A one-shot marker: the note has to lose the imported fields before
-- the import flag goes away. Used only by "Remove imported book info".
function M.getBookInfoRemoval(file)
    return file ~= nil and getSetting("bookinfo_removal", {})[file] == true
end

function M.setBookInfoRemoval(file, on)
    if not file then
        return
    end
    local all = getSetting("bookinfo_removal", {})
    all[file] = on and true or nil
    setSetting("bookinfo_removal", all)
end

-- Where a book goes: nil is the normal state (exported and shown in
-- the index), "index" keeps it out of the index only, "none" stops the
-- export too. The note already written is never deleted: both states
-- only decide what the next runs do. The map is keyed like "exports"
-- (the book file path).
function M.getBookExclusion(file)
    if not file then
        return nil
    end
    local value = getSetting("book_exclusions", {})[file]
    if value == "index" or value == "none" then
        return value
    end
    return nil
end

function M.setBookExclusion(file, value)
    if not file then
        return
    end
    local all = getSetting("book_exclusions", {})
    if value == "index" or value == "none" then
        all[file] = value
    else
        all[file] = nil
    end
    setSetting("book_exclusions", all)
end

-- Tags seen while exporting, for the suggestions in the tag menu: a
-- map keyed by the lowercase tag, each entry { name = <tag>, count =
-- <books> }. The count is the largest number of books one run has seen
-- carrying that tag, not a running total: a single-book export (auto
-- close) must not make one tag look more common than the whole library.
local function getKnownTags()
    local known = getSetting("known_tags", {})
    if type(known) ~= "table" then
        return {}
    end
    return known
end

function M.mergeKnownTags(counts)
    if type(counts) ~= "table" then
        return
    end
    local known = getKnownTags()
    local deleted = getSetting("deleted_tags", {})
    if type(deleted) ~= "table" then
        deleted = {}
    end
    local changed = false
    for key, entry in pairs(counts) do
        if type(entry) == "table" and type(entry.name) == "string"
                and not deleted[key] then
            local previous = known[key]
            local count = tonumber(entry.count) or 0
            if type(previous) ~= "table"
                    or (tonumber(previous.count) or 0) < count then
                known[key] = { name = entry.name, count = count }
                changed = true
            end
        end
    end
    if changed then
        setSetting("known_tags", known)
    end
end

-- Drop one tag from the suggestion cache and remember the deletion so
-- future exports do not re-add it from book metadata. The menu passes
-- the sanitized spelling; the key is case-insensitive.
function M.forgetKnownTag(tag)
    if type(tag) ~= "string" or tag == "" then
        return false
    end
    local key = tag:lower()
    local known = getKnownTags()
    local had = known[key] ~= nil
    if had then
        known[key] = nil
        setSetting("known_tags", known)
    end
    local deleted = getSetting("deleted_tags", {})
    if type(deleted) ~= "table" then
        deleted = {}
    end
    if not deleted[key] then
        deleted[key] = true
        setSetting("deleted_tags", deleted)
    end
    return had
end

function M.allowKnownTag(tag)
    if type(tag) ~= "string" or tag == "" then
        return
    end
    local deleted = getSetting("deleted_tags", {})
    if type(deleted) ~= "table" then
        return
    end
    local key = tag:lower()
    if deleted[key] then
        deleted[key] = nil
        setSetting("deleted_tags", deleted)
    end
end

-- The index is a file like the others, and since 1.1 it carries its
-- own switch: it keeps its zone when the reader asks for it, and
-- otherwise follows the global default. It used to ride along with
-- whatever any book had chosen, which switched the index on behind
-- the reader's back; now nothing turns it on but the global switch or
-- this choice, and with the global switch on it is covered like every
-- other file (the row below it in Settings then goes away).
function M.getIndexPreserve()
    local global = getSetting("preserve", false)
    if global then
        return true
    end
    local choice = getSetting("preserve_index", nil)
    if choice ~= nil then
        return choice
    end
    return global
end

function M.getFilenameTemplate()
    local tpl = getSetting("filename_template", FILENAME_TEMPLATE)
    if type(tpl) ~= "string" or tpl == "" then
        return FILENAME_TEMPLATE
    end
    return tpl
end

function M.setFilenameTemplate(tpl)
    if type(tpl) ~= "string" then
        tpl = ""
    end
    tpl = tpl:gsub("^%s+", ""):gsub("%s+$", "")
    if tpl == "" or tpl == FILENAME_TEMPLATE then
        setSetting("filename_template", nil)
    else
        setSetting("filename_template", tpl)
    end
end

function M.getFolderLayout()
    local layout = getSetting("folder_layout", "flat")
    if layout == "author" or layout == "series" or layout == "status" then
        return layout
    end
    return "flat"
end

function M.setFolderLayout(layout)
    if layout == "author" or layout == "series" or layout == "status" then
        setSetting("folder_layout", layout)
    else
        setSetting("folder_layout", nil)
    end
end

function M.getIndexLinks()
    local fmt = getSetting("index_links", "wikilink")
    if fmt == "markdown" then
        return "markdown"
    end
    return "wikilink"
end

function M.setIndexLinks(fmt)
    if fmt == "markdown" then
        setSetting("index_links", "markdown")
    else
        setSetting("index_links", nil)
    end
end

local function getBookStyleOverride(file, key)
    if not file or not key then
        return nil
    end
    local all = getSetting("book_style", nil)
    if type(all) ~= "table" or type(all[file]) ~= "table" then
        return nil
    end
    return all[file][key]
end

local function setBookStyleOverride(file, key, val)
    if not file or not key then
        return
    end
    local all = getSetting("book_style", {})
    if type(all) ~= "table" then
        all = {}
    end
    local entry = type(all[file]) == "table" and all[file] or {}
    entry[key] = val
    if next(entry) == nil then
        all[file] = nil
    else
        all[file] = entry
    end
    setSetting("book_style", next(all) and all or nil)
end

function M.hasBookStyleOverrides(file)
    if not file then
        return false
    end
    local all = getSetting("book_style", nil)
    return type(all) == "table" and type(all[file]) == "table" and next(all[file]) ~= nil
end

function M.clearBookStyleOverrides(file)
    if not file then
        return
    end
    local all = getSetting("book_style", nil)
    if type(all) ~= "table" or all[file] == nil then
        return
    end
    all[file] = nil
    setSetting("book_style", next(all) and all or nil)
end

function M.getNoteStyle(file)
    local override = file and getBookStyleOverride(file, "note_style")
    local style = override or getSetting("note_style", "inline")
    if style == "footnote" or style == "callout" then
        return style
    end
    return "inline"
end

function M.setNoteStyle(style)
    if style == "footnote" or style == "callout" then
        setSetting("note_style", style)
    else
        setSetting("note_style", nil)
    end
end

local VALID_HIGHLIGHT_SEPARATORS = {
    none = true,
    line = true,
    dots = true,
    editorial_dots = true,
    editorial_line = true,
}

function M.getHighlightSeparator(file)
    local override = file and getBookStyleOverride(file, "highlight_separator")
    local sep = override or getSetting("highlight_separator", "none")
    if VALID_HIGHLIGHT_SEPARATORS[sep] then
        return sep
    end
    return "none"
end

function M.setHighlightSeparator(sep)
    if VALID_HIGHLIGHT_SEPARATORS[sep] and sep ~= "none" then
        setSetting("highlight_separator", sep)
    else
        setSetting("highlight_separator", nil)
    end
end

-- Folder settings (covers, drawings) accept a nested vault-relative path
-- such as "assets/covers": every segment is made filesystem-safe on its own
-- ("/" is the only separator, "\" is accepted too), "." and ".." segments
-- and empty ones are dropped so the path can never leave the export folder,
-- and the depth is capped. Nothing usable left: the default.
local MAX_FOLDER_DEPTH = 3

local function sanitizeFolderPath(name, default)
    if type(name) ~= "string" then
        return default
    end
    local segments = {}
    for part in name:gmatch("[^/\\]+") do
        local seg = part:gsub("^%s+", ""):gsub("%s+$", "")
        if seg ~= "" and seg ~= "." and seg ~= ".." then
            local safe = util.getSafeFilename(seg, nil, nil, -1) or ""
            safe = safe:gsub("^%s+", ""):gsub("%s+$", "")
            if safe ~= "" and safe ~= "." and safe ~= ".." then
                segments[#segments + 1] = safe
                if #segments >= MAX_FOLDER_DEPTH then
                    break
                end
            end
        end
    end
    if #segments == 0 then
        return default
    end
    return table.concat(segments, "/")
end

--- First segment of a folder path: the top-level directory it lives in.
function M.folderRoot(path)
    return (tostring(path or ""):match("^([^/]+)")) or ""
end

local function pruneEmptyParents(dir, old_folder, keep_folder)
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

--- Move matching asset files from `dir/old_folder` to `dir/new_folder`,
-- safely handling flat<->nested, parent<->child, and shared asset directories,
-- then remove `old_folder` and any now-empty ancestor directories.
function M.migrateAssetFolder(dir, old_folder, new_folder, is_match, copy_fallback)
    if not dir or not old_folder or not new_folder or old_folder == new_folder then
        return false
    end
    local old_path = dir .. "/" .. old_folder
    local new_path = dir .. "/" .. new_folder
    if lfs.attributes(old_path, "mode") ~= "directory" then
        return false
    end
    local entries = {}
    local ok_iter, iter, obj = pcall(lfs.dir, old_path)
    if ok_iter and iter then
        for entry in iter, obj do
            if entry ~= "." and entry ~= ".." then
                local src = old_path .. "/" .. entry
                if lfs.attributes(src, "mode") == "file"
                        and (not is_match or is_match(entry)) then
                    entries[#entries + 1] = entry
                end
            end
        end
    end
    util.makePath(new_path)
    for __, entry in ipairs(entries) do
        local src = old_path .. "/" .. entry
        local dst = new_path .. "/" .. entry
        if not os.rename(src, dst) and copy_fallback then
            if copy_fallback(src, dst) then
                os.remove(src)
            end
        end
    end
    if new_folder:sub(1, #old_folder + 1) ~= old_folder .. "/" then
        pcall(lfs.rmdir, old_path)
    end
    pcall(pruneEmptyParents, dir, old_folder, new_folder)
    return lfs.attributes(new_path, "mode") == "directory"
end

--- Update queued offline upload paths when an asset folder is migrated.
function M.remapPendingFolder(dir, old_folder, new_folder)
    if not dir or not old_folder or not new_folder or old_folder == new_folder then
        return
    end
    local pending = getSetting("pending_uploads", nil)
    if type(pending) ~= "table" or next(pending) == nil then
        return
    end
    local old_prefix = dir .. "/" .. old_folder .. "/"
    local new_prefix = dir .. "/" .. new_folder .. "/"
    local remapped = {}
    local changed = false
    for path, flag in pairs(pending) do
        if flag and type(path) == "string" and path:sub(1, #old_prefix) == old_prefix then
            local candidate = new_prefix .. path:sub(#old_prefix + 1)
            if lfs.attributes(candidate, "mode") == "file" then
                remapped[candidate] = true
                changed = true
            else
                remapped[path] = flag
            end
        else
            remapped[path] = flag
        end
    end
    if changed then
        setSetting("pending_uploads", remapped)
    end
end

local function sanitizeCoversFolder(name)
    return sanitizeFolderPath(name, DEFAULT_COVERS_FOLDER)
end

function M.getCoversFolder()
    local folder = getSetting("covers_folder", DEFAULT_COVERS_FOLDER)
    return sanitizeCoversFolder(folder)
end

function M.setCoversFolder(folder)
    local clean = sanitizeCoversFolder(folder)
    if clean == DEFAULT_COVERS_FOLDER then
        setSetting("covers_folder", nil)
    else
        setSetting("covers_folder", clean)
    end
end

local function sanitizeDrawingsFolder(name)
    return sanitizeFolderPath(name, DEFAULT_DRAWINGS_FOLDER)
end

function M.getDrawingsFolder()
    local folder = getSetting("drawings_folder", DEFAULT_DRAWINGS_FOLDER)
    return sanitizeDrawingsFolder(folder)
end

function M.setDrawingsFolder(folder)
    local clean = sanitizeDrawingsFolder(folder)
    if clean == DEFAULT_DRAWINGS_FOLDER then
        setSetting("drawings_folder", nil)
    else
        setSetting("drawings_folder", clean)
    end
end

local function sanitizeSnapshotsFolder(name)
    return sanitizeFolderPath(name, DEFAULT_SNAPSHOTS_FOLDER)
end

function M.getSnapshotsFolder()
    local folder = getSetting("snapshots_folder", DEFAULT_SNAPSHOTS_FOLDER)
    return sanitizeSnapshotsFolder(folder)
end

function M.setSnapshotsFolder(folder)
    local clean = sanitizeSnapshotsFolder(folder)
    if clean == DEFAULT_SNAPSHOTS_FOLDER then
        setSetting("snapshots_folder", nil)
    else
        setSetting("snapshots_folder", clean)
    end
end

function M.sanitizeStickersFolder(name)
    return sanitizeFolderPath(name, DEFAULT_STICKERS_FOLDER)
end

function M.getStickersFolder()
    local folder = getSetting("stickers_folder", DEFAULT_STICKERS_FOLDER)
    return M.sanitizeStickersFolder(folder)
end

function M.setStickersFolder(folder)
    local clean = M.sanitizeStickersFolder(folder)
    if clean == DEFAULT_STICKERS_FOLDER then
        setSetting("stickers_folder", nil)
    else
        setSetting("stickers_folder", clean)
    end
end

local function readIfExists(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local data = f:read("*a")
    f:close()
    return data
end

-- whether the file to replace is byte for byte what the last export
-- wrote: nothing of the reader's sits in it, the next run rebuilds it
-- anyway, so there is no point in a copy of it (and no point in letting
-- it take the slot of a copy worth keeping). A record from before this
-- was remembered answers false, which keeps the backup.
function M.ownCopy(stored, content)
    return stored ~= nil and stored == md5(content)
end

-- A file with a write zone carries this marker in its comments.
local ZONE_MARK = "tomedown:begin"

local function isZoned(text)
    return type(text) == "string" and text:find(ZONE_MARK, 1, true) ~= nil
end

-- writes `content` to `path` through a temporary file and a rename, so
-- the file that is already there is either replaced whole or left
-- exactly as it was: never truncated halfway. rename() replaces its
-- target in one step (KOReader runs on POSIX systems). Should a
-- filesystem refuse the rename, the copy is complete in the temporary
-- file by then and is written in place instead, with a warning in the
-- log: a quirk of the card must not stop the export for good. Returns
-- whether `path` holds `content` when the call ends.
local function replaceFile(path, content)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then
        return false
    end
    local written = f:write(content)
    local closed = f:close()
    if not written or not closed then
        os.remove(tmp)
        return false
    end
    if os.rename(tmp, path) then
        return true
    end
    logger.warn("tomedown: rename refused for", path, "- writing it in place")
    local direct = io.open(path, "wb")
    local ok = direct and direct:write(content)
    local direct_closed = direct and direct:close()
    os.remove(tmp)
    return ok ~= nil and ok ~= false and direct_closed ~= nil and direct_closed ~= false
end

-- The two copies that can sit beside an exported file, each with ONE
-- job, so that turning preserve on and off any number of times finds
-- the reader's notes where they were left:
--
--   <n>.md.bak    the parked file: the zoned file as it was when
--                 preserve went off. It is the reader's file, kept
--                 aside while the plain export takes its place, and it
--                 comes back into the file when preserve is on again.
--                 There is only this one and it is always the latest:
--                 whatever it held was folded back into the file when
--                 it came back, so parking the next version over it
--                 loses nothing (a note deleted in between stays
--                 deleted, a note added in between is in the new copy).
--
--   <n>.md.bak.1  a safety copy: text of the reader's that the rewrite
--                 is about to replace and that does NOT come back by
--                 itself (a plain file edited by hand while preserve
--                 was off, a block edited inside its comments, a cloud
--                 copy that moved on). One slot, overwritten by the
--                 next one; it never takes the place of the parked file.

-- The beta.1 rotated every copy from .bak into .bak.1, so on a card
-- that has run it the file with the notes can sit in .bak.1 behind a
-- newer copy without a zone. The slots now have fixed jobs: when .bak
-- holds no zone and .bak.1 does, the two trade places (once: afterwards
-- .bak is the zoned one and the swap no longer applies). Three renames,
-- undone if one of them is refused, so nothing is ever lost halfway.
function M.normalizeBackups(path)
    local bak, bak1, tmp = path .. ".bak", path .. ".bak.1", path .. ".bak.swap"
    -- a swap cut short between its renames: the copy waiting in .bak.swap
    -- goes back to the slot it came from, so the swap below sees both
    local waiting = readIfExists(tmp)
    if waiting then
        if not readIfExists(bak) then
            os.rename(tmp, bak)
        elseif not readIfExists(bak1) then
            os.rename(tmp, bak1)
        elseif waiting == readIfExists(bak) or waiting == readIfExists(bak1) then
            -- a duplicate left by a swap that did finish: no information
            -- in it, the slot already has the same bytes
            os.remove(tmp)
        else
            logger.warn("tomedown: a temporary copy is left beside", path,
                "(.bak.swap), both slots are taken")
        end
    end
    local first, second = readIfExists(bak), readIfExists(bak1)
    if not first or not second or isZoned(first) or not isZoned(second) then
        return
    end
    if not os.rename(bak, tmp) then
        return
    end
    if not os.rename(bak1, bak) then
        os.rename(tmp, bak)
        return
    end
    if not os.rename(tmp, bak1) then
        -- .bak.1 is gone from its place and the old .bak waits in tmp:
        -- put the notes copy back where it was and the other beside it
        os.rename(bak, bak1)
        os.rename(tmp, bak)
        return
    end
    logger.info("tomedown: swapped the slots of", path, "(beta.1 layout)")
end

-- Parks the zoned file `content` in .bak. Returns whether the copy is
-- there when the call ends. An older .bak that holds no zone (written
-- before this rule) is moved to .bak.1 first rather than overwritten.
function M.parkZone(path, content)
    local bak_path = path .. ".bak"
    local current = readIfExists(bak_path)
    if current == content then
        return true
    end
    if current and not isZoned(current)
            and readIfExists(bak_path .. ".1") ~= current
            and not replaceFile(bak_path .. ".1", current) then
        return false
    end
    return replaceFile(bak_path, content)
end

local BACKUP_SLOTS = { ".bak", ".bak.1", ".bak.2", ".bak.3" }

-- Keeps `content` as the safety copy (.bak.1), unless the same bytes
-- are already kept in any slot. An existing .bak.1 is rotated back to
-- .bak.2 (and .bak.2 to .bak.3) first so consecutive rewrites never
-- bury an earlier safety copy. Returns whether the copy is there.
function M.keepSafety(path, content)
    for __, slot in ipairs(BACKUP_SLOTS) do
        if readIfExists(path .. slot) == content then
            return true
        end
    end
    local had1 = readIfExists(path .. ".bak.1") ~= nil
    local had2 = had1 and readIfExists(path .. ".bak.2") ~= nil
    if had2 then
        os.rename(path .. ".bak.2", path .. ".bak.3")
    end
    if had1 then
        os.rename(path .. ".bak.1", path .. ".bak.2")
    end
    if replaceFile(path .. ".bak.1", content) then
        return true
    end
    if had1 then
        os.rename(path .. ".bak.2", path .. ".bak.1")
    end
    if had2 then
        os.rename(path .. ".bak.3", path .. ".bak.2")
    end
    return false
end

-- Frontmatter customization: optional keys that can be hidden, and key
-- ordering. `tomedown` is the format stamp and can never be hidden or
-- moved away from the top of the front matter.
local FRONTMATTER_HIDEABLE_KEYS = {
    "cover", "series", "language", "pages", "exported",
    "highlights", "special", "status", "progress",
    "published", "rating", "review", "date_started", "date_finished",
    "collections",
}

M.DEFAULT_FRONTMATTER_ORDER = {
    "title", "author", "cover", "series", "series_index",
    "language", "pages", "exported", "highlights", "special",
    "status", "progress", "custom",
    "published", "rating", "review", "date_started", "date_finished",
    "last_read", "collections", "tags",
}

local VALID_HIDEABLE_KEY = {}
for __, k in ipairs(FRONTMATTER_HIDEABLE_KEYS) do
    VALID_HIDEABLE_KEY[k] = true
end

local NON_HIDEABLE_CORE_KEY = {
    tomedown = true,
    title = true,
    author = true,
    tags = true,
    tomedown_book_tags = true,
}

local function isValidHideableKey(k)
    if type(k) ~= "string" then
        return false
    end
    local lk = k:lower()
    if NON_HIDEABLE_CORE_KEY[lk] then
        return false
    end
    return VALID_HIDEABLE_KEY[lk] == true or lk:match("^[%w_%-]+$") ~= nil
end

local function getFrontmatterHidden(file)
    if file then
        local override = getBookStyleOverride(file, "fm_hidden")
        if type(override) == "table" then
            local out = {}
            local any = false
            for k, v in pairs(override) do
                if v == true and isValidHideableKey(k) then
                    out[k:lower()] = true
                    any = true
                end
            end
            return any and out or nil
        end
    end
    local raw = getSetting("fm_hidden", nil)
    if type(raw) ~= "table" then
        return nil
    end
    local out = {}
    local any = false
    for k, v in pairs(raw) do
        if v == true and isValidHideableKey(k) then
            out[k:lower()] = true
            any = true
        end
    end
    return any and out or nil
end

local function isFrontmatterKeyEnabled(key, file)
    if not isValidHideableKey(key) then
        return true
    end
    local lk = key:lower()
    local hidden = getFrontmatterHidden(file)
    return not (type(hidden) == "table" and hidden[lk] == true)
end

function M.setFrontmatterKeyEnabled(key, enabled, file)
    if not isValidHideableKey(key) then
        return
    end
    local lk = key:lower()
    if file then
        local override = getBookStyleOverride(file, "fm_hidden")
        local next_map = {}
        if type(override) == "table" then
            for k, v in pairs(override) do
                if v == true and isValidHideableKey(k) then
                    next_map[k:lower()] = true
                end
            end
        else
            local global_hidden = getFrontmatterHidden()
            if type(global_hidden) == "table" then
                for k, v in pairs(global_hidden) do
                    if v == true and isValidHideableKey(k) then
                        next_map[k:lower()] = true
                    end
                end
            end
        end
        if enabled then
            next_map[lk] = nil
        else
            next_map[lk] = true
        end
        local store_val = next(next_map) and next_map
            or (getFrontmatterHidden(nil) ~= nil and {} or nil)
        setBookStyleOverride(file, "fm_hidden", store_val)
        return
    end
    local current = getSetting("fm_hidden", nil)
    local next_map = {}
    if type(current) == "table" then
        for k, v in pairs(current) do
            if v == true and isValidHideableKey(k) then
                next_map[k:lower()] = true
            end
        end
    end
    if enabled then
        next_map[lk] = nil
    else
        next_map[lk] = true
    end
    setSetting("fm_hidden", next(next_map) and next_map or nil)
end

local function sanitizeFrontmatterOrder(raw)
    local tokens = {}
    if type(raw) == "string" then
        for tok in raw:gmatch("[%w_%-]+") do
            tokens[#tokens + 1] = tok:lower()
        end
    elseif type(raw) == "table" then
        for __, tok in ipairs(raw) do
            if type(tok) == "string" then
                tokens[#tokens + 1] = tok:lower():gsub("^%s+", ""):gsub("%s+$", "")
            end
        end
    end
    local out, seen = {}, {}
    for __, k in ipairs(tokens) do
        if k ~= "" and k ~= "tomedown" and not seen[k] then
            seen[k] = true
            out[#out + 1] = k
        end
    end
    return #out > 0 and out or nil
end

local function isDefaultFrontmatterOrder(order)
    if type(order) ~= "table" or #order ~= #M.DEFAULT_FRONTMATTER_ORDER then
        return false
    end
    for i, key in ipairs(M.DEFAULT_FRONTMATTER_ORDER) do
        if order[i] ~= key then
            return false
        end
    end
    return true
end

local function normalizeFrontmatterOrder(raw)
    local sanitized = sanitizeFrontmatterOrder(raw) or {}
    local out, seen = {}, {}
    for __, k in ipairs(sanitized) do
        if not seen[k] then
            seen[k] = true
            out[#out + 1] = k
        end
    end
    for __, k in ipairs(M.DEFAULT_FRONTMATTER_ORDER) do
        if not seen[k] then
            seen[k] = true
            out[#out + 1] = k
        end
    end
    return out
end

function M.getFrontmatterOrder(file)
    if file then
        local override = getBookStyleOverride(file, "fm_order")
        if override ~= nil then
            return sanitizeFrontmatterOrder(override)
        end
    end
    return sanitizeFrontmatterOrder(getSetting("fm_order", nil))
end

function M.setFrontmatterOrder(raw, file)
    local clean = sanitizeFrontmatterOrder(raw)
    if file then
        setBookStyleOverride(file, "fm_order", clean)
        return clean
    end
    if clean and isDefaultFrontmatterOrder(clean) then
        setSetting("fm_order", nil)
        return nil
    end
    setSetting("fm_order", clean)
    return clean
end

function M.moveFrontmatterKey(key, direction, file)
    local order = normalizeFrontmatterOrder(M.getFrontmatterOrder(file))
    if type(key) ~= "string" then
        return order, nil
    end
    local lk = key:lower()
    local pos
    for i, k in ipairs(order) do
        if k == lk then
            pos = i
            break
        end
    end
    if not pos then
        return order, nil
    end
    local target = math.floor(pos + (tonumber(direction) or 0))
    if target < 1 or target > #order or target == pos then
        return order, pos
    end
    table.remove(order, pos)
    table.insert(order, target, lk)
    M.setFrontmatterOrder(order, file)
    return order, target
end

local function splitCustomPairs(line)
    local pairs_out = {}
    local start_idx = 1
    local in_dq, in_sq = false, false
    local bracket_depth = 0
    local len = #line
    local i = 1
    while i <= len do
        local ch = line:sub(i, i)
        if ch == "\\" and (in_dq or in_sq) then
            i = i + 1
        elseif ch == '"' and not in_sq then
            in_dq = not in_dq
        elseif ch == "'" and not in_dq then
            in_sq = not in_sq
        elseif not in_dq and not in_sq then
            if ch == "[" then
                bracket_depth = bracket_depth + 1
            elseif ch == "]" and bracket_depth > 0 then
                bracket_depth = bracket_depth - 1
            elseif ch == "," and bracket_depth == 0 then
                if line:sub(i + 1):match("^%s*[%w_%-]+%s*:") then
                    pairs_out[#pairs_out + 1] = line:sub(start_idx, i - 1)
                    start_idx = i + 1
                end
            end
        end
        i = i + 1
    end
    pairs_out[#pairs_out + 1] = line:sub(start_idx)
    return pairs_out
end

local function parseCustomFields(raw)
    if type(raw) ~= "string" or raw:match("^%s*$") then
        return nil
    end
    local fields = {}
    local seen = {}
    -- Support both newline-separated lines and comma-separated pairs
    -- e.g. "genre: sci-fi, project: thesis" without breaking commas inside values
    local normalized = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    for line in normalized:gmatch("[^\n]+") do
        lines[#lines + 1] = line
    end
    for __, line in ipairs(lines) do
        for __, pair in ipairs(splitCustomPairs(line)) do
            local k, v = pair:match("^%s*([%w_%-]+)%s*:%s*(.-)%s*$")
            if k and k ~= "" then
                local lk = k:lower()
                if not NON_HIDEABLE_CORE_KEY[lk] and not seen[lk] then
                    seen[lk] = true
                    fields[#fields + 1] = { key = k, val = v or "" }
                end
            end
        end
    end
    return #fields > 0 and fields or nil
end

local function serializeCustomFields(fields)
    if type(fields) ~= "table" or #fields == 0 then
        return ""
    end
    local lines = {}
    for __, f in ipairs(fields) do
        if type(f) == "table" and f.key then
            lines[#lines + 1] = f.key .. ": " .. tostring(f.val or "")
        end
    end
    return table.concat(lines, "\n")
end

local function getCustomFrontmatterEnabled(file)
    if file then
        return getBookStyleOverride(file, "fm_custom_enabled") == true
    end
    return getSetting("fm_custom_enabled", false) == true
end

function M.setCustomFrontmatterEnabled(enabled, file)
    if file then
        setBookStyleOverride(file, "fm_custom_enabled", enabled and true or nil)
        return
    end
    setSetting("fm_custom_enabled", enabled and true or nil)
end

local function getRawCustomFrontmatterFields(file)
    if file then
        local book_raw = getBookStyleOverride(file, "fm_custom_fields")
        return type(book_raw) == "string" and parseCustomFields(book_raw) or nil
    end
    local global_raw = getSetting("fm_custom_fields", nil)
    return type(global_raw) == "string" and parseCustomFields(global_raw) or nil
end

local function getDefinedCustomFrontmatterFields(file)
    local combined = {}
    local idx_by_key = {}
    if getCustomFrontmatterEnabled(nil) then
        local global_fields = getRawCustomFrontmatterFields(nil)
        if global_fields then
            for __, f in ipairs(global_fields) do
                local lk = f.key:lower()
                combined[#combined + 1] = {
                    key = f.key,
                    val = f.val,
                    scope = "global",
                }
                idx_by_key[lk] = #combined
            end
        end
    end
    if file and getCustomFrontmatterEnabled(file) then
        local book_fields = getRawCustomFrontmatterFields(file)
        if book_fields then
            for __, f in ipairs(book_fields) do
                local lk = f.key:lower()
                local existing = idx_by_key[lk]
                if existing then
                    combined[existing] = {
                        key = f.key,
                        val = f.val,
                        scope = "book",
                    }
                else
                    combined[#combined + 1] = {
                        key = f.key,
                        val = f.val,
                        scope = "book",
                    }
                    idx_by_key[lk] = #combined
                end
            end
        end
    end
    return #combined > 0 and combined or nil
end

function M.getCustomFrontmatterFields(file)
    local defined = getDefinedCustomFrontmatterFields(file)
    if not defined then
        return nil
    end
    local active = {}
    for __, f in ipairs(defined) do
        if isFrontmatterKeyEnabled(f.key, file) then
            active[#active + 1] = { key = f.key, val = f.val, scope = f.scope }
        end
    end
    return #active > 0 and active or nil
end

function M.setCustomFrontmatterFields(raw, file)
    local parsed = parseCustomFields(raw)
    local serialized = parsed and serializeCustomFields(parsed) or nil
    if file then
        setBookStyleOverride(file, "fm_custom_fields", serialized)
        if serialized ~= nil then
            setBookStyleOverride(file, "fm_custom_enabled", true)
        elseif raw == nil then
            setBookStyleOverride(file, "fm_custom_enabled", nil)
        end
        return serialized
    end
    setSetting("fm_custom_fields", serialized)
    if serialized ~= nil then
        setSetting("fm_custom_enabled", true)
    elseif raw == nil then
        setSetting("fm_custom_enabled", nil)
    end
    return serialized
end

function M.getFrontmatterEnabled(file)
    if file then
        local override = getBookStyleOverride(file, "fm_enabled")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("fm_enabled", true) ~= false
end

function M.setFrontmatterEnabled(enabled)
    if enabled == false then
        setSetting("fm_enabled", false)
    else
        setSetting("fm_enabled", nil)
    end
end

-- Optional last_read YAML frontmatter property. Off by default for backward
-- compatibility; stores explicit true/false once toggled so preserve merges
-- can remove it cleanly on ON -> OFF without touching untouched installs.
function M.getFrontmatterLastRead(file)
    if file then
        local override = getBookStyleOverride(file, "fm_last_read")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("fm_last_read", false) == true
end

function M.setFrontmatterLastRead(enabled, file)
    local val = enabled and true or false
    if file then
        setBookStyleOverride(file, "fm_last_read", val)
        return
    end
    setSetting("fm_last_read", val)
end

function M.isFrontmatterLastReadManaged(file)
    if file and getBookStyleOverride(file, "fm_last_read") ~= nil then
        return true
    end
    return getSetting("fm_last_read", nil) ~= nil
end

function M.getBookCovers(file)
    if file then
        local override = getBookStyleOverride(file, "covers")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("covers", false) == true
end

function M.getIncludeBookmarks(file)
    if file then
        local override = getBookStyleOverride(file, "include_bookmarks")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("include_bookmarks", false) == true
end

function M.getIncludeHandwritten(file)
    if file then
        local override = getBookStyleOverride(file, "include_handwritten")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("include_handwritten", true) ~= false
end

function M.getHandwrittenPageSnippet(file)
    if file then
        local override = getBookStyleOverride(file, "handwritten_page_snippet")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("handwritten_page_snippet", false) == true
end

function M.setHandwrittenPageSnippet(enabled, file)
    if file then
        if enabled == nil then
            setBookStyleOverride(file, "handwritten_page_snippet", nil)
        else
            setBookStyleOverride(file, "handwritten_page_snippet", enabled == true)
        end
        return
    end
    setSetting("handwritten_page_snippet", enabled == true and true or nil)
end

local function getBoardCanvas(file)
    if file then
        local override = getBookStyleOverride(file, "board_canvas")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("board_canvas", false) == true
end

function M.getBoardExport(file)
    local override = file and getBookStyleOverride(file, "board_export")
    local mode = override or getSetting("board_export", "section")
    if mode == "inline" then
        return mode
    end
    -- Off only exists while the .canvas is on: the board leaving the note
    -- only makes sense when the canvas still carries it.
    if mode == "off" and getBoardCanvas(file) then
        return "off"
    end
    return "section"
end

function M.setBoardExport(mode)
    if mode == "inline" or mode == "off" then
        setSetting("board_export", mode)
    else
        setSetting("board_export", nil)
    end
end

-- enabled: on/off. file set: write the per-book override instead.
-- A stored Off never survives a canvas toggle: Off reappearing already
-- selected after ticking the box is the bug this prevents.
function M.setBoardCanvas(enabled, file)
    local raw = file and getBookStyleOverride(file, "board_export")
    raw = raw or getSetting("board_export", "section")
    if raw == "off" then
        if file then
            setBookStyleOverride(file, "board_export", "section")
        else
            setSetting("board_export", "section")
        end
    end
    if file then
        setBookStyleOverride(file, "board_canvas", enabled == true)
    else
        setSetting("board_canvas", enabled == true and true or nil)
    end
end

function M.getBoardCanvasScale(file)
    local override = file and getBookStyleOverride(file, "board_canvas_scale")
    local s = tonumber(override or getSetting("board_canvas_scale", 1))
    if not s or s <= 0 then
        return 1
    end
    return s
end

function M.setBoardCanvasScale(scale)
    local s = tonumber(scale)
    setSetting("board_canvas_scale", s and s > 0 and s ~= 1 and s or nil)
end

function M.getBoardCanvasEdges(file)
    local override = file and getBookStyleOverride(file, "board_canvas_edges")
    local mode = override or getSetting("board_canvas_edges", "facing")
    if mode == "top" then
        return "top"
    end
    return "facing"
end

function M.setBoardCanvasEdges(mode)
    if mode == "top" then
        setSetting("board_canvas_edges", "top")
    else
        setSetting("board_canvas_edges", nil)
    end
end

local function normalizeVaultFolder(value)
    if type(value) ~= "string" then
        return ""
    end
    local s = value:gsub("\\", "/"):gsub("^%s+", ""):gsub("%s+$", "")
    s = s:gsub("^/+", ""):gsub("/+$", "")
    return s
end

local function getBoardCanvasVaultFolder(file)
    local override = file and getBookStyleOverride(file, "board_canvas_vault_folder")
    if override ~= nil then
        return normalizeVaultFolder(override)
    end
    return normalizeVaultFolder(getSetting("board_canvas_vault_folder", ""))
end

function M.setBoardCanvasVaultFolder(value, file)
    local clean = normalizeVaultFolder(value)
    if file then
        setBookStyleOverride(file, "board_canvas_vault_folder", clean ~= "" and clean or nil)
    else
        setSetting("board_canvas_vault_folder", clean ~= "" and clean or nil)
    end
end

--- Walk up from `dir` looking for a parent containing `.obsidian`.
-- Returns the relative folder path from the vault root to `dir` ("" when
-- `dir` is the vault root or no `.obsidian` directory is found).
local function detectVaultFolder(dir)
    if type(dir) ~= "string" or dir == "" then
        return ""
    end
    local cur = dir:gsub("\\", "/"):gsub("/+$", "")
    if cur == "" then
        return ""
    end
    local parts = {}
    for __ = 1, 64 do
        if lfs.attributes(cur .. "/.obsidian", "mode") == "directory" then
            if #parts == 0 then
                return ""
            end
            local rev = {}
            for i = #parts, 1, -1 do
                rev[#rev + 1] = parts[i]
            end
            return table.concat(rev, "/")
        end
        local parent, leaf = cur:match("^(.*)/([^/]+)$")
        if not leaf then
            break
        end
        parts[#parts + 1] = leaf
        if parent == "" then
            if lfs.attributes("/.obsidian", "mode") == "directory" then
                local rev = {}
                for i = #parts, 1, -1 do
                    rev[#rev + 1] = parts[i]
                end
                return table.concat(rev, "/")
            end
            break
        end
        cur = parent
    end
    return ""
end

function M.resolveBoardCanvasVaultFolder(dir, file)
    local manual = getBoardCanvasVaultFolder(file)
    if manual ~= "" then
        return manual
    end
    return detectVaultFolder(dir)
end

function M.getSnapshotMode(file)
    local override = file and getBookStyleOverride(file, "snapshot_mode")
    local mode = override or getSetting("snapshot_mode", "manual")
    if mode == "auto" or mode == "all" then
        return mode
    end
    return "manual"
end

function M.setSnapshotMode(mode)
    if mode == "auto" or mode == "all" then
        setSetting("snapshot_mode", mode)
    else
        setSetting("snapshot_mode", nil)
    end
end

function M.getKonnotationStickers(file)
    local override = file and getBookStyleOverride(file, "konnotation_stickers")
    local mode = override or getSetting("konnotation_stickers", "image")
    if mode == "strip" or mode == "raw" then
        return mode
    end
    return "image"
end

function M.setKonnotationStickers(mode)
    if mode == "strip" or mode == "raw" then
        setSetting("konnotation_stickers", mode)
    else
        setSetting("konnotation_stickers", nil)
    end
end

function M.getHighlightDetails(file)
    local override = file and getBookStyleOverride(file, "highlight_details")
    local mode = override or getSetting("highlight_details", "page_date")
    if mode == "page_only" or mode == "date_only" or mode == "none" then
        return mode
    end
    return "page_date"
end

function M.setHighlightDetails(mode)
    if mode == "page_only" or mode == "date_only" or mode == "none" then
        setSetting("highlight_details", mode)
    else
        setSetting("highlight_details", nil)
    end
end

function M.getChapterHeadings(file)
    local override = file and getBookStyleOverride(file, "chapter_headings")
    local level = override or getSetting("chapter_headings", "h1")
    if level == "h2" or level == "h3" or level == "none" then
        return level
    end
    return "h1"
end

function M.setChapterHeadings(level)
    if level == "h2" or level == "h3" or level == "none" then
        setSetting("chapter_headings", level)
    else
        setSetting("chapter_headings", nil)
    end
end

function M.getHighlightContext(file)
    if file then
        local override = getBookStyleOverride(file, "highlight_context")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("highlight_context", false) == true
end

function M.setHighlightContext(enabled)
    if enabled then
        setSetting("highlight_context", true)
    else
        setSetting("highlight_context", nil)
    end
end

local HIGHLIGHT_COLORS = {
    "yellow", "red", "orange", "green", "blue", "purple", "pink", "gray", "olive", "cyan",
}

function M.getHighlightColor(file)
    if file then
        local override = getBookStyleOverride(file, "highlight_color")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("highlight_color", false) == true
end

function M.setHighlightColor(on)
    if on then
        setSetting("highlight_color", true)
    else
        setSetting("highlight_color", nil)
    end
end

local function getHighlightColorAliases()
    local raw = getSetting("highlight_color_aliases", nil)
    if type(raw) ~= "table" then
        return {}
    end
    local out = {}
    for k, v in pairs(raw) do
        if type(k) == "string" and type(v) == "string" then
            local ck = k:gsub("^%s+", ""):gsub("%s+$", ""):lower()
            local cv = v:gsub("^%s+", ""):gsub("%s+$", "")
            if ck ~= "" and cv ~= "" then
                out[ck] = cv
            end
        end
    end
    return out
end

function M.setHighlightColorAlias(color, label)
    if type(color) ~= "string" then
        return
    end
    local ck = color:gsub("^%s+", ""):gsub("%s+$", ""):lower()
    if ck == "" then
        return
    end
    local aliases = getHighlightColorAliases()
    local cv = type(label) == "string" and label:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if cv == "" then
        aliases[ck] = nil
    else
        aliases[ck] = cv
    end
    if next(aliases) == nil then
        setSetting("highlight_color_aliases", nil)
    else
        setSetting("highlight_color_aliases", aliases)
    end
end

function M.resetHighlightColorAliases()
    setSetting("highlight_color_aliases", nil)
end

-- Reads any highlight colour names customized in KOReader (e.g. via a user
-- patch overriding ReaderHighlight.highlight_colors or getHighlightColorString).
-- Compares against KOReader's own gettext default so stock localized colour
-- names are left to Tomedown's normal labels.
local function getKOReaderHighlightColorNames(reader_highlight, ko_gettext)
    local out = {}
    local rh = reader_highlight
    if rh == nil then
        local ok, mod = pcall(require, "apps/reader/modules/readerhighlight")
        if ok and type(mod) == "table" then
            rh = mod
        end
    end
    if type(rh) ~= "table" then
        return out
    end
    local ko_t = ko_gettext
    if ko_t == nil then
        local ok, mod = pcall(require, "gettext")
        if ok and type(mod) == "function" then
            ko_t = mod
        end
    end
    local seen = {}
    local keys = {}
    for __, key in ipairs(HIGHLIGHT_COLORS) do
        seen[key] = true
        keys[#keys + 1] = key
    end
    if type(rh.highlight_colors) == "table" then
        for __, pair in ipairs(rh.highlight_colors) do
            if type(pair) == "table" and type(pair[2]) == "string" then
                local k = pair[2]:gsub("^%s+", ""):gsub("%s+$", ""):lower()
                if k ~= "" and not seen[k] then
                    seen[k] = true
                    keys[#keys + 1] = k
                end
            end
        end
    end
    local function lookup(key)
        if type(rh.getHighlightColorString) == "function" then
            local ok, label = pcall(rh.getHighlightColorString, rh, key)
            if ok and type(label) == "string" then
                return label
            end
        end
        if type(rh.highlight_colors) == "table" then
            for __, pair in ipairs(rh.highlight_colors) do
                if type(pair) == "table" and type(pair[2]) == "string"
                        and pair[2]:lower() == key and type(pair[1]) == "string" then
                    return pair[1]
                end
            end
        end
        return nil
    end
    for __, key in ipairs(keys) do
        local label = lookup(key)
        if type(label) == "string" then
            label = label:gsub("^%s+", ""):gsub("%s+$", "")
            if label ~= "" and label:lower() ~= key then
                local default_en = key:sub(1, 1):upper() .. key:sub(2)
                local default_loc = ko_t and ko_t(default_en) or default_en
                if label ~= default_en and label ~= default_loc then
                    out[key] = label
                end
            end
        end
    end
    return out
end

--- Effective highlight colour aliases for export: starts from any custom names
-- renamed in KOReader, then overlays Tomedown's explicit Color aliases so
-- Tomedown aliases always take precedence.
function M.getEffectiveHighlightColorAliases(reader_highlight, ko_gettext)
    local out = getKOReaderHighlightColorNames(reader_highlight, ko_gettext)
    for k, v in pairs(getHighlightColorAliases()) do
        out[k] = v
    end
    return out
end

function M.getSpecialMarker(file)
    local override = file and getBookStyleOverride(file, "special_marker")
    local marker = override or getSetting("special_marker", "callout")
    if marker == "alert" or marker == "highlight" or marker == "highlight_bold"
            or marker == "star_bold" or marker == "bold" then
        return marker
    end
    return "callout"
end

function M.getBlockIds(file)
    if file then
        local override = getBookStyleOverride(file, "block_ids")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("block_ids", false) == true
end

function M.getListItemHighlights(file)
    if file then
        local override = getBookStyleOverride(file, "list_item_highlights")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("list_item_highlights", false) == true
end

function M.getEveryHighlightSpecial(file)
    if file then
        local override = getBookStyleOverride(file, "callout")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("callout", false) == true
end

function M.getExportFormat(file)
    local override = file and getBookStyleOverride(file, "export_format")
    local fmt = override or getSetting("export_format", "md")
    if fmt == "txt" or fmt == "both" then
        return fmt
    end
    return "md"
end

function M.setExportFormat(fmt)
    if fmt == "txt" or fmt == "both" then
        setSetting("export_format", fmt)
    else
        setSetting("export_format", nil)
    end
end

local function getMarkdownStyle(file)
    local override = file and getBookStyleOverride(file, "markdown_style")
    local style = override or getSetting("markdown_style", "obsidian")
    if style == "standard" or style == "commonmark" then
        return style
    end
    return "obsidian"
end

function M.isObsidianStyle(file)
    return getMarkdownStyle(file) == "obsidian"
end

function M.setMarkdownStyle(style)
    if style == "standard" or style == "commonmark" then
        setSetting("markdown_style", style)
    else
        setSetting("markdown_style", nil)
    end
end

local function getIndexStyle()
    local style = getSetting("index_style", "minimal")
    if style == "emoji" or style == "badges" or style == "editorial" then
        return style
    end
    return "minimal"
end

function M.setIndexStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("index_style", style)
    else
        setSetting("index_style", nil)
    end
end

local function validVisualStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        return style
    end
    return "minimal"
end

-- Index owns a visual style. By default it follows the Book style (so one
-- choice themes the library); switching "Follow book style" off in Index style
-- lets 00 - Index.md keep its own style, independent from the books.
local function getIndexFollowBook()
    return getSetting("index_follow_book", true) ~= false
end

function M.setIndexFollowBook(follow)
    if follow then
        setSetting("index_follow_book", nil)
    else
        setSetting("index_follow_book", false)
    end
end

function M.getHarmonizeBookStyle(file)
    if file then
        local override = getBookStyleOverride(file, "harmonize_book_style")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("harmonize_book_style", true) ~= false
end

function M.setHarmonizeBookStyle(enabled)
    if enabled == false then
        setSetting("harmonize_book_style", false)
    else
        setSetting("harmonize_book_style", nil)
    end
end

local function getBookVisualStyle(file)
    local override = file and getBookStyleOverride(file, "book_visual_style")
    return validVisualStyle(override or getSetting("book_visual_style", "minimal"))
end

function M.setBookVisualStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("book_visual_style", style)
    else
        setSetting("book_visual_style", nil)
    end
end

function M.getEffectiveIndexStyle()
    if getIndexFollowBook() then
        return getBookVisualStyle()
    end
    return getIndexStyle()
end

local function getDigestStyle()
    return validVisualStyle(getSetting("digest_style", "minimal"))
end

function M.setDigestStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("digest_style", style)
    else
        setSetting("digest_style", nil)
    end
end

local function getDigestFollowBook()
    return getSetting("digest_follow_book", true) ~= false
end

function M.setDigestFollowBook(follow)
    if follow then
        setSetting("digest_follow_book", nil)
    else
        setSetting("digest_follow_book", false)
    end
end

function M.getEffectiveDigestStyle()
    if getDigestFollowBook() then
        return getBookVisualStyle()
    end
    return getDigestStyle()
end

function M.getDashboardStyle(file)
    local override = file and getBookStyleOverride(file, "dashboard_style")
    return validVisualStyle(override or getSetting("dashboard_style", "minimal"))
end

function M.setDashboardStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("dashboard_style", style)
    else
        setSetting("dashboard_style", nil)
    end
end

function M.getSynopsisStyle(file)
    local override = file and getBookStyleOverride(file, "synopsis_style")
    return validVisualStyle(override or getSetting("synopsis_style", "minimal"))
end

function M.setSynopsisStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("synopsis_style", style)
    else
        setSetting("synopsis_style", nil)
    end
end

function M.getBodyTagsStyle(file)
    local override = file and getBookStyleOverride(file, "body_tags_style")
    return validVisualStyle(override or getSetting("body_tags_style", "minimal"))
end

function M.setBodyTagsStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("body_tags_style", style)
    else
        setSetting("body_tags_style", nil)
    end
end

function M.getShowcaseStyle(file)
    local override = file and getBookStyleOverride(file, "showcase_style")
    return validVisualStyle(override or getSetting("showcase_style", "minimal"))
end

function M.setShowcaseStyle(style)
    if style == "emoji" or style == "badges" or style == "editorial" then
        setSetting("showcase_style", style)
    else
        setSetting("showcase_style", nil)
    end
end

function M.getSynopsisMode(file)
    local override = file and getBookStyleOverride(file, "synopsis_mode")
    local mode = override or getSetting("synopsis_mode", "collapsed")
    if mode == "short" or mode == "collapsed_short" or mode == "expanded" then
        return mode
    end
    return "collapsed"
end

function M.setSynopsisMode(mode)
    if mode == "short" or mode == "collapsed_short" or mode == "expanded" then
        setSetting("synopsis_mode", mode)
    else
        setSetting("synopsis_mode", nil)
    end
end

function M.getTopbarIcon()
    return getSetting("topbar_icon", false) == true
end

function M.setTopbarIcon(on)
    setSetting("topbar_icon", on and true or nil)
end

function M.getBookHeading(file)
    if file then
        local override = getBookStyleOverride(file, "book_heading")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("book_heading", true) ~= false
end

function M.setBookHeading(enabled)
    if enabled == false then
        setSetting("book_heading", false)
    else
        setSetting("book_heading", nil)
    end
end

function M.getOverviewStyle(file)
    local override = file and getBookStyleOverride(file, "overview_style")
    local style = override or getSetting("overview_style", "inline")
    if style == "blockquote" or style == "callout" or style == "table" then
        return style
    end
    return "inline"
end

function M.setOverviewStyle(style)
    if style == "blockquote" or style == "callout" or style == "table" then
        setSetting("overview_style", style)
    else
        setSetting("overview_style", nil)
    end
end

function M.getIndexTagsMode()
    local mode = getSetting("index_tags_mode", "all")
    if mode == "first_3" or mode == "collapsible" then
        return mode
    end
    return "all"
end

function M.setIndexTagsMode(mode)
    if mode == "first_3" or mode == "collapsible" then
        setSetting("index_tags_mode", mode)
    else
        setSetting("index_tags_mode", nil)
    end
end

function M.getReadingDashboard(file)
    if file then
        local override = getBookStyleOverride(file, "reading_dashboard")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("reading_dashboard", false) == true
end

function M.setReadingDashboard(enabled)
    setSetting("reading_dashboard", enabled and true or nil)
end

function M.getBookSynopsis(file)
    if file then
        local override = getBookStyleOverride(file, "book_synopsis")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("book_synopsis", false) == true
end

function M.setBookSynopsis(enabled)
    setSetting("book_synopsis", enabled and true or nil)
end

function M.getBodyTags(file)
    if file then
        local override = getBookStyleOverride(file, "body_tags")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("body_tags", false) == true
end

function M.setBodyTags(enabled)
    setSetting("body_tags", enabled and true or nil)
end

function M.getSpecialShowcase(file)
    if file then
        local override = getBookStyleOverride(file, "special_showcase")
        if override ~= nil then
            return override == true
        end
    end
    return getSetting("special_showcase", false) == true
end

function M.setSpecialShowcase(enabled)
    setSetting("special_showcase", enabled and true or nil)
end

function M.getReadingNow()
    return getSetting("reading_now", true) ~= false
end

function M.setReadingNow(enabled)
    setSetting("reading_now", enabled and true or false)
end

function M.getCompletedBooks()
    return getSetting("completed_books", false) == true
end

function M.setCompletedBooks(enabled)
    setSetting("completed_books", enabled and true or nil)
end

function M.getIndexDashboard()
    return getSetting("index_dashboard", false) == true
end

function M.setIndexDashboard(enabled)
    setSetting("index_dashboard", enabled and true or nil)
end

function M.getIndexTagCloud()
    return getSetting("index_tag_cloud", false) == true
end

function M.setIndexTagCloud(enabled)
    setSetting("index_tag_cloud", enabled and true or nil)
end

local DEFAULT_INDEX_SECTIONS_ORDER = {
    "dashboard",
    "tag_cloud",
    "completed",
    "reading_now",
    "books",
}
local VALID_INDEX_SECTIONS = {}
for __, id in ipairs(DEFAULT_INDEX_SECTIONS_ORDER) do
    VALID_INDEX_SECTIONS[id] = true
end

local function normalizeIndexSectionsOrder(raw)
    local out, seen = {}, {}
    if type(raw) == "table" then
        for __, id in ipairs(raw) do
            if type(id) == "string" and VALID_INDEX_SECTIONS[id] and not seen[id] then
                seen[id] = true
                out[#out + 1] = id
            end
        end
    end
    for __, id in ipairs(DEFAULT_INDEX_SECTIONS_ORDER) do
        if not seen[id] then
            seen[id] = true
            out[#out + 1] = id
        end
    end
    return out
end

local function isDefaultIndexSectionsOrder(order)
    if type(order) ~= "table" or #order ~= #DEFAULT_INDEX_SECTIONS_ORDER then
        return false
    end
    for i, id in ipairs(DEFAULT_INDEX_SECTIONS_ORDER) do
        if order[i] ~= id then
            return false
        end
    end
    return true
end

function M.getIndexSectionsOrder()
    return normalizeIndexSectionsOrder(getSetting("index_sections_order", nil))
end

function M.setIndexSectionsOrder(raw)
    local clean = normalizeIndexSectionsOrder(raw)
    if isDefaultIndexSectionsOrder(clean) then
        setSetting("index_sections_order", nil)
    else
        setSetting("index_sections_order", clean)
    end
    return clean
end

function M.moveIndexSection(section_id, direction)
    local order = M.getIndexSectionsOrder()
    local pos
    for i, id in ipairs(order) do
        if id == section_id then
            pos = i
            break
        end
    end
    if not pos then
        return order
    end
    local target = math.floor(pos + (tonumber(direction) or 0))
    if target < 1 or target > #order or target == pos then
        return order
    end
    table.remove(order, pos)
    table.insert(order, target, section_id)
    return M.setIndexSectionsOrder(order)
end

M.SETTINGS_BACKUP_FILENAME = "tomedown_settings_backup.lua"

local function serializeLuaValue(val, indent)
    indent = indent or ""
    local t = type(val)
    if t == "string" then
        return string.format("%q", val)
    elseif t == "number" or t == "boolean" then
        return tostring(val)
    elseif t == "table" then
        local keys = {}
        for k in pairs(val) do
            if type(k) == "string" or type(k) == "number" then
                keys[#keys + 1] = k
            end
        end
        if #keys == 0 then
            return "{}"
        end
        table.sort(keys, function(a, b)
            if type(a) ~= type(b) then
                return type(a) == "number"
            end
            return a < b
        end)
        local next_indent = indent .. "  "
        local lines = { "{" }
        for __, k in ipairs(keys) do
            local sv = serializeLuaValue(val[k], next_indent)
            if sv ~= nil then
                local sk = type(k) == "number"
                    and ("[" .. tostring(k) .. "]")
                    or ("[" .. string.format("%q", k) .. "]")
                lines[#lines + 1] = next_indent .. sk .. " = " .. sv .. ","
            end
        end
        lines[#lines + 1] = indent .. "}"
        return table.concat(lines, "\n")
    end
    return nil
end

function M.exportSettingsToFile(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local target_dir = path:match("^(.*)/[^/]+$")
    if target_dir then
        util.makePath(target_dir)
    end
    local current = G_reader_settings:readSetting(SETTINGS_KEY, {})
    if type(current) ~= "table" then
        current = {}
    end
    local body = "-- Tomedown settings backup\nreturn " .. serializeLuaValue(current, "") .. "\n"
    return replaceFile(path, body)
end

local function sanitizeSettingsTable(tbl, depth, seen)
    if depth > 8 or seen[tbl] then
        return false
    end
    seen[tbl] = true
    for k, v in pairs(tbl) do
        local kt = type(k)
        if kt == "function" or kt == "userdata" or kt == "thread" or kt == "table" then
            tbl[k] = nil
        else
            local vt = type(v)
            if vt == "function" or vt == "userdata" or vt == "thread" then
                tbl[k] = nil
            elseif vt == "table" then
                if not sanitizeSettingsTable(v, depth + 1, seen) then
                    return false
                end
            end
        end
    end
    seen[tbl] = nil
    return true
end

function M.restoreSettingsFromFile(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local raw = readIfExists(path)
    if not raw or raw == "" or raw:byte(1) == 27 or raw:find("\0", 1, true) then
        return false
    end
    local chunk
    if setfenv and loadstring then
        chunk = loadstring(raw)
        if chunk then
            setfenv(chunk, {})
        end
    else
        chunk = load(raw, "tomedown_settings_backup", "t", {})
    end
    if not chunk then
        return false
    end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" then
        return false
    end
    if not sanitizeSettingsTable(data, 1, {}) then
        return false
    end
    G_reader_settings:saveSetting(SETTINGS_KEY, data)
    if type(G_reader_settings.flush) == "function" then
        pcall(G_reader_settings.flush, G_reader_settings)
    end
    return true
end


M.SETTINGS_KEY = SETTINGS_KEY
M.DEFAULT_COVERS_FOLDER = DEFAULT_COVERS_FOLDER
M.DEFAULT_DRAWINGS_FOLDER = DEFAULT_DRAWINGS_FOLDER
M.DEFAULT_SNAPSHOTS_FOLDER = DEFAULT_SNAPSHOTS_FOLDER
M.DEFAULT_STICKERS_FOLDER = DEFAULT_STICKERS_FOLDER
M.sanitizeCoversFolder = sanitizeCoversFolder
M.sanitizeDrawingsFolder = sanitizeDrawingsFolder
M.sanitizeSnapshotsFolder = sanitizeSnapshotsFolder
M.FRONTMATTER_HIDEABLE_KEYS = FRONTMATTER_HIDEABLE_KEYS
M.getFrontmatterHidden = getFrontmatterHidden
M.isFrontmatterKeyEnabled = isFrontmatterKeyEnabled
M.sanitizeFrontmatterOrder = sanitizeFrontmatterOrder
M.isDefaultFrontmatterOrder = isDefaultFrontmatterOrder
M.normalizeFrontmatterOrder = normalizeFrontmatterOrder
M.DEFAULT_INDEX_SECTIONS_ORDER = DEFAULT_INDEX_SECTIONS_ORDER
M.normalizeIndexSectionsOrder = normalizeIndexSectionsOrder
M.parseCustomFields = parseCustomFields
M.serializeCustomFields = serializeCustomFields
M.getCustomFrontmatterEnabled = getCustomFrontmatterEnabled
M.getRawCustomFrontmatterFields = getRawCustomFrontmatterFields
M.getDefinedCustomFrontmatterFields = getDefinedCustomFrontmatterFields
M.getBoardCanvas = getBoardCanvas
M.normalizeVaultFolder = normalizeVaultFolder
M.getBoardCanvasVaultFolder = getBoardCanvasVaultFolder
M.detectVaultFolder = detectVaultFolder
M.HIGHLIGHT_COLORS = HIGHLIGHT_COLORS
M.getHighlightColorAliases = getHighlightColorAliases
M.getKOReaderHighlightColorNames = getKOReaderHighlightColorNames
M.getMarkdownStyle = getMarkdownStyle
M.getIndexStyle = getIndexStyle
M.getIndexFollowBook = getIndexFollowBook
M.getDigestStyle = getDigestStyle
M.getDigestFollowBook = getDigestFollowBook
M.getBookVisualStyle = getBookVisualStyle
M.getBookStyleOverride = getBookStyleOverride
M.setBookStyleOverride = setBookStyleOverride
M.BACKUP_SLOTS = BACKUP_SLOTS
M.FILENAME_TEMPLATE = FILENAME_TEMPLATE
M.getSetting = getSetting
M.setSetting = setSetting
M.getKnownTags = getKnownTags
M.readIfExists = readIfExists
M.isZoned = isZoned
M.replaceFile = replaceFile

return M
