--[[--
Tests for main.lua with a fake KOReader environment.

Covers: md5 hash, export, index, legacy .sdr format, menu, dialogs,
fallback servers, Koofr upload and above all the backoff patch
(UPLOAD_MAX_ATTEMPTS = 3, 2s/4s delays, transient errors only).

Everything below is one script, so every local shares the same function,
and Lua caps a function at 200 local variables: Lua 5.4 (the one CI
runs) refuses to compile past that, the versions before and after it do
not complain. A section that grows wraps itself in `do ... end`, whose
variables are freed the moment the block closes, which is what keeps the
count down here.
--]]
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")

-- --------------------------------------------------------------- environment

local store = {}
-- how many times the settings reached the disk: the local folder
-- picker must flush on its own, KOReader only saves every 15 minutes
local flushes = 0
G_reader_settings = {
    readSetting = function(_, key, default)
        if store[key] == nil then
            return default
        end
        return store[key]
    end,
    saveSetting = function(_, key, value)
        store[key] = value
    end,
    flush = function()
        flushes = flushes + 1
    end,
    isTrue = function()
        return false
    end,
}

local GetText = require("gettext")
local DataStorage = require("datastorage")
local BookList = require("ui/widget/booklist")
local ConfirmBox = require("ui/widget/confirmbox")
local readhistory = require("readhistory")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local InputDialog = require("ui/widget/inputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local PathChooser = require("ui/widget/pathchooser")
local NetworkMgr = require("ui/network/manager")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local Button = require("ui/widget/button")
local ImageWidget = require("ui/widget/imagewidget")
local Update = require("tomedown_update")
local lfs = require("libs/libkoreader-lfs")
local json = require("json")
local md5 = require("ffi/sha2").md5
local logger = require("logger")

GetText.current_lang = nil

local SERVER = { name = "Koofr", type = "webdav", url = "/Bookshelf/Kindle" }

local uploads, attempt_count, upload_script = {}, {}, {}
local created_folders = {}
local cloud_list_callback

local provider = {}
function provider.run(callback)
    -- KOReader: checks the connection, then runs the step
    callback()
end
function provider.createFolder(url, folder_name)
    created_folders[#created_folders + 1] = { url = url, name = folder_name }
    return true
end
function provider.uploadFile(url, local_path, etag, overwrite)
    local n = (attempt_count[local_path] or 0) + 1
    attempt_count[local_path] = n
    uploads[#uploads + 1] = { url = url, path = local_path, attempt = n }
    local script = upload_script[local_path]
    if type(script) == "function" then
        return script(n, url, local_path)
    end
    if type(script) == "table" then
        return script[math.min(n, #script)]
    end
    return 200
end

-- what the cloud holds right now, per file name: the tests write the
-- "remote copy" here to play an edit made in Obsidian and synced back
local remote_files, download_fails, downloads = {}, {}, {}
function provider.downloadFile(url, local_path)
    downloads[#downloads + 1] = url
    local name = url:match("([^/]+)$")
    if download_fails[name] then
        return 500
    end
    local content = remote_files[name]
    if not content then
        return 404
    end
    local f = io.open(local_path, "wb")
    if not f then
        return 404
    end
    f:write(content)
    f:close()
    return 200
end

local cloud = {
    providers = { webdav = provider },
    getServerNameType = function(_, server)
        return tostring(server.name or "?") .. " (" .. tostring(server.type) .. ")"
    end,
    onShowCloudStorageList = function(_, callback)
        cloud_list_callback = callback
    end,
}

local ui = {
    cloudstorage = cloud,
    menu = { registerToMainMenu = function() end },
    bookinfo = {},
    document = { file = nil },
    annotation = nil,
}
-- what init registers on the FileManager instance: Bookshelf reads the
-- same table to build its long-press rows
ui.file_dialog_rows = {}
function ui:addFileDialogButtons(id, func)
    self.file_dialog_rows[id] = func
end

-- ------------------------------------------------------------- fixture

local DATA = DataStorage:getFullDataDir()
local DIR = DATA .. "/clipboard/tomedown"
local FILE = "/mnt/us/Bookshelf/The Three Impostors.epub"
local FILE2 = "/mnt/us/Bookshelf/LibroVecchio.epub"
local FILE3 = "/mnt/us/Bookshelf/Senza Meta.epub"
local FILE_DIM = "/mnt/us/Bookshelf/Dim.epub"
local FILE4 = "/mnt/us/Bookshelf/SoloBookmark.epub"
local BASE = "Arthur Machen - The Three Impostors"
local MD_PATH = DIR .. "/" .. BASE .. ".md"
local INDEX_PATH = DIR .. "/00 - Index.md"

local function modernAnnotations()
    return {
        {
            drawer = "underline",
            text = "Prima frase.",
            pageno = 10,
            datetime = "2026-09-02 10:00:00",
            chapter = "Capitolo I",
            note = "nota utente",
        },
        {
            drawer = "underline",
            text = "Seconda riga.",
            pageno = 38,
            datetime = "2026-09-03 11:30:00",
            chapter = "Capitolo II",
        },
        -- page bookmark (page, no pos0/pos1): excluded from the highlights
        {
            page = "epubxfi(000000000000000500000)",
            pageno = 5,
            datetime = "2026-09-01 09:00:00",
            note = "Segnalibro di pagina",
        },
        -- deleted highlight: excluded
        {
            drawer = "underline",
            text = "Cancellato",
            pageno = 7,
            datetime = "2026-09-01 09:30:00",
            deleted = true,
        },
    }
end

-- the same highlights plus a new one: what the reader marks while the
-- device is away from the network
local function modernAnnotationsWithExtra()
    local list = modernAnnotations()
    list[#list + 1] = {
        drawer = "underline",
        text = "Una frase letta offline.",
        pageno = 12,
        datetime = "2026-09-04 08:00:00",
        chapter = "Capitolo I",
    }
    return list
end

BookList.setRegistry({
    [FILE] = {
        annotations = modernAnnotations(),
        doc_props = { title = "The Three Impostors", authors = "Arthur Machen" },
    },
    [FILE2] = {
        highlight = {
            [3] = {
                { drawer = "underline", text = "Vecchio evidenziato", datetime = "2026-08-01 10:00:00" },
            },
        },
        bookmarks = {
            { datetime = "2026-08-01 10:00:00", text = "nota vecchia" },
        },
    },
    [FILE3] = {
        annotations = {
            { drawer = "underline", text = "Senza metadati", pageno = 4, datetime = "2026-07-01 08:00:00" },
        },
        doc_props = { authors = "Autore X" },
    },
    [FILE_DIM] = {
        annotations = {
            { drawer = "underline", text = "Da ignorare", pageno = 1, datetime = "2026-07-02 08:00:00" },
        },
        doc_props = { title = "Ignorato", authors = "Y" },
    },
})
readhistory.hist = {
    { file = FILE, time = os.time() },
    { file = FILE2 },
    { file = FILE3 },
    { file = FILE_DIM, dim = true },
}

local Tomedown = require("main")
local plugin = Tomedown:new { ui = ui }

-- KOReader runs init() inside createPluginInstance and only afterwards
-- calls registerModule, which inserts the instance into the ui children
-- itself. init() must not pre-insert: doing so left the plugin in the
-- chain twice and every event (CloseDocument, Suspend, ...) reached it
-- twice — on close two exports ran back to back, and the silent second
-- one (nothing changed) overwrote the recorded outcome shown by Status.
local pre_inserted = 0
for __, child in ipairs(ui) do
    if child == plugin then
        pre_inserted = pre_inserted + 1
    end
end
T.check(pre_inserted == 0,
    "init does not pre-insert into the ui chain: " .. pre_inserted)
table.insert(ui, plugin) -- what ReaderUI/FileManager registerModule does

-- the export follows the order of the text, like a paper book:
-- positions beat page numbers, which only describe one layout
local sorted = plugin:cleanAnnotations({
    { drawer = "underline", text = "B", pageno = 37,
        datetime = "2026-10-04 19:00:00",
        pos0 = "/body/DocFragment[16]/body/p[10]/text().0" },
    { drawer = "underline", text = "A", pageno = 39,
        datetime = "2026-10-04 20:00:00",
        pos0 = "/body/DocFragment[8]/body/p[2]/text().0" },
    { drawer = "underline", text = "C", pageno = 38,
        datetime = "2026-10-04 21:00:00",
        pos0 = "/body/DocFragment[16]/body/p[8]/text().0" },
})
T.check(sorted[1].text == "A" and sorted[2].text == "C" and sorted[3].text == "B",
    "positions in the text sort the highlights, not the page numbers: "
    .. sorted[1].text .. sorted[2].text .. sorted[3].text)

-- ------------------------------------------------------------- helpers

local function resetUpload()
    uploads, attempt_count, upload_script = {}, {}, {}
    created_folders = {}
    UIManager:reset()
    Notification.last_text = nil
    Notification.log = {}
    InfoMessage.last_text = nil
    logger.reset()
end

local function uploadSetup()
    store = {}
    store.tomedown = { server = SERVER, upload = true }
    resetUpload()
end

local function positives()
    local out = {}
    for __, d in ipairs(UIManager.delay_log) do
        if d > 0 then
            out[#out + 1] = d
        end
    end
    return out
end

local function sameList(a, b)
    if #a ~= #b then
        return false
    end
    for i = 1, #a do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

local function listStr(t)
    return "{" .. table.concat(t, ",") .. "}"
end

local function cleanDir()
    T.rmrf(DIR)
end

local function onlyWidget()
    if #UIManager.shown ~= 1 then
        return nil
    end
    return UIManager.shown[1]
end

-- ------------------------------------------------- 1. the stub's md5

T.check(md5("") == "d41d8cd98f00b204e9800998ecf8427e", "md5 of the empty string")
T.check(md5("abc") == "900150983cd24fb0d6963f7d28e17f72", "md5 of 'abc'")
T.check(md5("The quick brown fox jumps over the lazy dog")
    == "9e107d9d372bb6826bd81d3542a419d6", "md5 of a sentence")
T.check(md5(string.rep("1234567890", 10))
    == "49cb3608e2b33fad6b65df8cb8f49668", "md5 across multiple blocks")
T.check(#md5("x") == 32, "md5 esadecimale su 32 caratteri")

-- ------------------------------------------- 2. current export

cleanDir()
resetUpload()
store = {}
store.tomedown = {}

plugin:runExport({ FILE }, {})
UIManager:runPending()

local md = T.readFile(MD_PATH)
T.check(md ~= nil, "book md written to " .. MD_PATH)
if md then
    T.check(T.contains(md, 'title: "The Three Impostors"'), "frontmatter title")
    T.check(T.contains(md, 'author: "Arthur Machen"'), "frontmatter author")
    T.check(T.contains(md, "highlights: 2"), "only the valid highlights")
    T.check(T.contains(md, "  - ebook"), "tag ebook")
    T.check(T.contains(md, "# The Three Impostors"), "book title h1 in the body")
    T.check(T.contains(md, "### by Arthur Machen"), "book author h3 in the body")
    T.check(T.contains(md, "### **2 highlights**"), "count")
    T.check(T.contains(md, "\n# Capitolo I"), "chapter 1")
    T.check(T.contains(md, "\n# Capitolo II"), "chapter 2")
    T.check(T.contains(md, "> Prima frase."), "quote")
    T.check(T.contains(md, "- **p. 10** · 2 Sep 2026 | 10:00\n  - **Note** — *nota utente*"), "meta with note")
    T.check(T.contains(md, "nota utente"), "note present")
    T.check(not T.contains(md, "Segnalibro"), "page bookmark excluded")
    T.check(not T.contains(md, "Cancellato"), "deleted highlight excluded")
    T.check(not T.contains(md, "cover"), "no cover")
    T.check(not T.contains(md, "![]("), "nessuna immagine")
end

T.check(Notification.last_text == "1 files exported locally",
    "export notification: " .. tostring(Notification.last_text))
T.check(lfs.attributes(DIR .. "/covers", "mode") ~= "directory",
    "covers folder not created")

local index = T.readFile(INDEX_PATH)
T.check(index ~= nil, "index written")
if index then
    T.check(T.contains(index, "[[Arthur Machen - The Three Impostors\\|The Three Impostors]]"),
        "wikilink in the index")
    T.check(T.contains(index, "| 2 |"), "index columns (count)")
    T.check(T.contains(index, os.date("%d/%m/%Y")),
        "today's date in the index (last read)")
    T.check(not T.contains(index, "Last export"),
        "the export date column is gone from the index")
end

-- index with more rows after exporting every book
plugin:runExport(plugin:listBookFiles(), {})
UIManager:runPending()
T.check(#plugin:listBookFiles() == 3, "three books listed (dim excluded)")
T.check(Notification.last_text == "3 files exported locally",
    "multi export: " .. tostring(Notification.last_text))

index = T.readFile(INDEX_PATH)
if index then
    T.check(T.contains(index, "[[N_A - LibroVecchio\\|LibroVecchio]]"),
        "old .sdr book in the index")
    T.check(T.contains(index, "[[Autore X - Senza Meta\\|Senza Meta]]"),
        "title from the file name when title is missing")
end

-- the index order setting rebuilds the index alone: no book is
-- rewritten, but index_dirty makes the next export refresh the table
do
    -- the Reading now section duplicates a row, so the order assertions
    -- below look at the full table alone
    store.tomedown.reading_now = false
    store.tomedown.index_order = "title"
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local by_title = T.readFile(INDEX_PATH) or ""
    local l = by_title:find("\\|LibroVecchio]]", 1, true)
    local s = by_title:find("\\|Senza Meta]]", 1, true)
    local t = by_title:find("\\|The Three Impostors]]", 1, true)
    T.check(l and s and t and l < s and s < t,
        "title order: LibroVecchio, Senza Meta, The Three Impostors")
    T.check(store.tomedown.index_dirty == false,
        "the flag is cleared once the index is written")
    T.check(T.contains(Notification.last_text or "", "No files exported"),
        "no book was exported for the new order: "
            .. tostring(Notification.last_text))
    store.tomedown.index_order = "author"
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local by_author = T.readFile(INDEX_PATH) or ""
    local na = by_author:find("\\|LibroVecchio]]", 1, true)
    local am = by_author:find("\\|The Three Impostors]]", 1, true)
    local ax = by_author:find("\\|Senza Meta]]", 1, true)
    T.check(na and am and ax and na < am and am < ax,
        "author order is the default again: N/A (empty), Arthur Machen, Autore X")
    T.check(store.tomedown.index_dirty == false,
        "the flag is cleared again")
    store.tomedown.reading_now = nil
end

-- --------------------------------- 2b. excluding a book (v1.3.0)
do
    local shared = require("tomedown_shared")
    local legacy_path = DIR .. "/N_A - LibroVecchio.md"
    local legacy_before = T.readFile(legacy_path)
    local entries, __, hidden = plugin:buildIndexEntries(DIR, {})
    T.check(#entries == 3 and hidden == 0,
        "every exported book starts in the index: " .. #entries)

    -- an unknown value is not a state: it clears whatever was stored
    shared.setBookExclusion(FILE, "bogus")
    T.check(shared.getBookExclusion(FILE) == nil,
        "an invalid exclusion value leaves the book normal")

    -- "none": no export, but the note already on disk is never deleted.
    -- The stored hash is dropped first: without the exclusion this run
    -- would rewrite the file, so the check is not vacuous.
    shared.setBookExclusion(FILE2, "none")
    store.tomedown.exports[FILE2].hash = nil
    plugin:runExport({ FILE2 }, {})
    UIManager:runPending()
    T.check(T.readFile(legacy_path) == legacy_before,
        "a book set to Do not export keeps its note untouched")
    T.check(store.tomedown.exports[FILE2].hash == nil,
        "and is not recorded as exported")
    T.check(T.contains(Notification.last_text or "",
            "1 files excluded from the export"),
        "the result names the book left out: " .. tostring(Notification.last_text))

    -- asked for by name, the same book is exported anyway
    plugin:runExport({ FILE2 }, { force = true })
    UIManager:runPending()
    T.check(store.tomedown.exports[FILE2].hash ~= nil,
        "Export this book overrides Do not export")
    T.check(T.contains(Notification.last_text or "", "1 files exported locally"),
        "the forced export reports the file: " .. tostring(Notification.last_text))

    -- "index": exported as usual, missing from the index
    shared.setBookExclusion(FILE2, nil)
    shared.setBookExclusion(FILE3, "index")
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local filtered = T.readFile(INDEX_PATH) or ""
    T.check(not T.contains(filtered, "Senza Meta"),
        "a book hidden from the index leaves the table")
    T.check(T.fileExists(DIR .. "/Autore X - Senza Meta.md"),
        "but its note stays where it is")
    entries, __, hidden = plugin:buildIndexEntries(DIR, {})
    T.check(#entries == 2 and hidden == 1,
        "the index builder reports the hidden count: "
            .. #entries .. "/" .. hidden)

    -- every exported book hidden: the index says why it is empty
    shared.setBookExclusion(FILE, "index")
    shared.setBookExclusion(FILE2, "index")
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local all_hidden = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(all_hidden, "Every exported book is hidden from the index."),
        "the empty index names the hidden books")
    T.check(not T.contains(all_hidden, "No exported books with highlights."),
        "and does not claim there are no books")

    -- back to normal: the table returns with every row
    shared.setBookExclusion(FILE, nil)
    shared.setBookExclusion(FILE2, nil)
    shared.setBookExclusion(FILE3, nil)
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local restored = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(restored, "\\|The Three Impostors]]")
            and T.contains(restored, "\\|LibroVecchio]]")
            and T.contains(restored, "\\|Senza Meta]]"),
        "clearing the exclusions brings every row back")
end

local legacy_md = T.readFile(DIR .. "/N_A - LibroVecchio.md")
T.check(legacy_md ~= nil, "export of the book with the old .sdr")
if legacy_md then
    T.check(T.contains(legacy_md, "> Vecchio evidenziato"), "highlight from a legacy .sdr")
    T.check(T.contains(legacy_md, "**Note** — *nota vecchia*"), "note from legacy bookmarks")
    T.check(T.contains(legacy_md, "**p. 3**"), "legacy page")
end

local no_props_md = T.readFile(DIR .. "/Autore X - Senza Meta.md")
T.check(no_props_md ~= nil, "export without doc_props.title")
if no_props_md then
    T.check(T.contains(no_props_md, "title: \"Senza Meta\""),
        "display_title derived from the file name")
end

-- ------------------------------------------------ 3. only_updated/hash

resetUpload()
T.check(store.tomedown.exports ~= nil and store.tomedown.exports[FILE] ~= nil,
    "export record saved")
local saved_hash = store.tomedown.exports and store.tomedown.exports[FILE]
    and store.tomedown.exports[FILE].hash
T.check(saved_hash and #saved_hash == 32, "book hash (32 hex)")

plugin:runExport({ FILE }, { only_updated = true })
UIManager:runPending()
T.check(T.contains(Notification.last_text or "", "1 files unchanged, skipped"),
    "nothing changed: " .. tostring(Notification.last_text))

local annotations = modernAnnotations()
annotations[1].text = "Prima frase modificata."
BookList.registry[FILE].annotations = annotations

plugin:runExport({ FILE }, { only_updated = true })
UIManager:runPending()
local updated = T.readFile(MD_PATH)
T.check(updated ~= nil and T.contains(updated, "Prima frase modificata."),
    "content re-exported after the change")
T.check(T.contains(Notification.last_text or "", "1 files exported"),
    "re-export: " .. tostring(Notification.last_text))
local new_hash = store.tomedown.exports[FILE].hash
T.check(new_hash ~= saved_hash, "hash changes with the new annotations")

BookList.registry[FILE].annotations = modernAnnotations()
plugin:runExport({ FILE }, { only_updated = true })
UIManager:runPending()
T.check(T.contains(Notification.last_text or "", "1 files exported"),
    "the restored version re-exported")

-- ------------------------------------------------------- 4. md5 on disk

T.check(store.tomedown.exports[FILE].hash == saved_hash,
    "hash back to the previous value")

-- ------------------------------------- 4a. tags for one book (v1.2.0)
do
    resetUpload()
    store.tomedown.book_tags = nil
    store.tomedown.preserve = nil
    store.tomedown.index_layout = "tags_column"
    ui.document = { file = FILE }
    local current_book = plugin:genCurrentBookMenu()
    T.check(#current_book == 5,
        "the open book has summary, book info, visibility, keep and format & layout rows: " .. #current_book)
    T.check(current_book[1].text == "Book summary",
        "Book summary row sits first in Current book")
    local before_summary = #UIManager.shown
    plugin:showBookSummaryCard(FILE)
    T.check(#UIManager.shown == before_summary + 1
            and UIManager.shown[#UIManager.shown].__widget == "InputContainer",
        "showBookSummaryCard renders custom rounded card")
    T.check(current_book[2].text == "Book info",
        "the Book info submenu sits second in Current book")
    local book_info = current_book[2].sub_item_table_func()
    T.check(#book_info == 2 and book_info[1].text_func() == "Tags: none",
        "the tags row starts empty inside Book info")
    local refreshed = 0
    local menu = { item_table = book_info,
        updateItems = function() refreshed = refreshed + 1 end }
    local function tagDialogButton(label)
        local opts = ButtonDialog.last_opts
        for __, row in ipairs(opts and opts.buttons or {}) do
            for ___, button in ipairs(row) do
                if button.text == label then
                    return button
                end
            end
        end
    end
    book_info[1].callback(menu)
    T.check(ButtonDialog.last_opts ~= nil
            and ButtonDialog.last_opts.title == "Tags for this book",
        "the tags menu opened")
    tagDialogButton("Other tags…").callback()
    T.check(InputDialog.last ~= nil
            and InputDialog.last.title == "Tags for this book",
        "the free-text tags dialog opened")
    T.check(InputDialog.last ~= nil and InputDialog.last.input_text == "",
        "the field starts empty on a book that never chose")
    T.check(InputDialog.last ~= nil
            and InputDialog.last.hint
                == "separate tags with commas; applied at the next export",
        "the dialog says when the tags are applied")
    InputDialog.last.input_text = " Horror, 1500, Psicologico, Horror, !!! "
    Notification.last_text = nil
    InputDialog.last:simulateSave()
    local chosen = store.tomedown.book_tags and store.tomedown.book_tags[FILE]
    T.check(chosen and #chosen == 2 and chosen[1] == "Horror"
            and chosen[2] == "Psicologico",
        "tags stored sanitized and deduplicated")
    T.check(Notification.last_text
            == "Tags made only of numbers are ignored: 1500",
        "the numeric tag is reported: " .. tostring(Notification.last_text))
    T.check(store.tomedown.exports[FILE].hash == nil,
        "a tag change invalidates only this book's hash")
    T.check(book_info[1].text_func() == "Tags: Horror, Psicologico",
        "the row shows the new tags: " .. book_info[1].text_func())
    T.check(refreshed > 0, "the menu is redrawn after saving")
    -- a numeric tag stored by an older build is hidden right away
    store.tomedown.book_tags[FILE] = { "Horror", "1500", "Psicologico" }
    T.check(book_info[1].text_func() == "Tags: Horror, Psicologico",
        "the row hides tags Obsidian cannot use")
    store.tomedown.book_tags[FILE] = chosen

    -- the ledger records ownership even in a plain file, so turning
    -- Keep my notes on later still knows which tags the menu manages
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local tagged = T.readFile(MD_PATH) or ""
    T.check(T.contains(tagged, "  - Horror")
            and T.contains(tagged, "  - Psicologico"),
        "the book tags reach the frontmatter")
    T.check(T.contains(tagged,
            "tomedown_book_tags:\n  - Horror\n  - Psicologico"),
        "the ledger records the managed tags in a plain file too")
    local tagged_index = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(tagged_index, "| Tags |"),
        "the index grows a Tags column in the column layout")
    T.check(T.contains(tagged_index, '<span style="white-space:nowrap">#Horror</span> <span style="white-space:nowrap">#Psicologico</span>'),
        "the book tags reach the index as unbreakable pills")

    -- the default layout keeps the same tags under the title, after the
    -- thin rule, and drops the column that used to widen the table
    store.tomedown.index_layout = "tags_below"
    store.tomedown.index_dirty = true
    plugin:runExport({}, {})
    UIManager:runPending()
    local below_index = T.readFile(INDEX_PATH) or ""
    T.check(not T.contains(below_index, "| Tags |"),
        "the default layout has no Tags column")
    T.check(T.contains(below_index,
            "[[Arthur Machen - The Three Impostors\\|The Three Impostors]]<hr style="),
        "the default layout puts the tags under the title")
    T.check(T.contains(below_index, '<span style="white-space:nowrap">#Horror</span> <span style="white-space:nowrap">#Psicologico</span>'),
        "the tags still reach the index as unbreakable pills")

    -- with markers the ledger is what the merge keeps in step
    store.tomedown.preserve = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    tagged = T.readFile(MD_PATH) or ""
    T.check(T.contains(tagged,
            "tomedown_book_tags:\n  - Horror\n  - Psicologico"),
        "the ledger survives the merge with markers")

    -- a tag the reader wrote by hand sits in the same list
    tagged = tagged:gsub("(  %- Psicologico\n)(tomedown_book_tags:)",
        "%1  - my-own-tag\n%2", 1)
    local fh = assert(io.open(MD_PATH, "wb"))
    fh:write(tagged)
    fh:close()

    -- clearing the field removes exactly the managed tags
    book_info = plugin:genBookInfoMenu(FILE)
    book_info[1].callback(menu)
    tagDialogButton("Other tags…").callback()
    InputDialog.last.input_text = ""
    InputDialog.last:simulateSave()
    T.check(store.tomedown.book_tags and store.tomedown.book_tags[FILE]
            and #store.tomedown.book_tags[FILE] == 0,
        "an explicit empty list is stored")
    T.check(store.tomedown.exports[FILE].hash == nil,
        "clearing the tags invalidates the hash too")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local cleared = T.readFile(MD_PATH) or ""
    T.check(not T.contains(cleared, "  - Horror")
            and not T.contains(cleared, "  - Psicologico"),
        "the managed tags leave the file")
    T.check(T.contains(cleared, "  - my-own-tag"),
        "the tag written by hand stays")
    T.check(not T.contains(cleared, "tomedown_book_tags"),
        "the empty ledger is not written back")
    local cleared_index = T.readFile(INDEX_PATH) or ""
    T.check(not T.contains(cleared_index, "| Tags |"),
        "the Tags column leaves the index when no book carries tags")

    -- a numeric-only field on a book that never chose stores nothing
    store.tomedown.book_tags = nil
    book_info = plugin:genBookInfoMenu(FILE)
    book_info[1].callback(menu)
    tagDialogButton("Other tags…").callback()
    InputDialog.last.input_text = "1500"
    Notification.last_text = nil
    InputDialog.last:simulateSave()
    T.check(store.tomedown.book_tags == nil,
        "a numeric tag on a book that never chose stores nothing")
    T.check(Notification.last_text
            == "Tags made only of numbers are ignored: 1500",
        "and the menu says why")

    -- an export made by the old build carries the numeric tag, and its
    -- hash counts it: the next only_updated run has to notice the old
    -- file and rewrite it even though the reader changed nothing
    local render = require("tomedown_render")
    local new_sanitize, new_parse = render.sanitizeTag, render.parseTagList
    render.sanitizeTag = function(s)
        if s == nil then
            return ""
        end
        s = tostring(s):gsub("%s+", "-"):gsub("[^%w%-_/]", "")
        s = s:gsub("%-+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
        return s
    end
    render.parseTagList = function(text)
        local out = {}
        for part in tostring(text):gmatch("[^,\n]+") do
            local tag = render.sanitizeTag(part)
            if tag ~= "" then
                out[#out + 1] = tag
            end
        end
        return out, {}
    end
    store.tomedown.book_tags = { [FILE] = { "Horror", "1500" } }
    store.tomedown.preserve = nil
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.contains(T.readFile(MD_PATH) or "", '  - "1500"'),
        "the old build wrote the numeric tag")
    render.sanitizeTag, render.parseTagList = new_sanitize, new_parse
    Notification.last_text = nil
    plugin:runExport({ FILE }, { only_updated = true })
    UIManager:runPending()
    T.check(T.contains(Notification.last_text or "", "1 files exported"),
        "the old file is re-exported: " .. tostring(Notification.last_text))
    local cleaned = T.readFile(MD_PATH) or ""
    T.check(not T.contains(cleaned, "1500"),
        "the numeric tag leaves the old file")

    -- back to the state the sections below expect
    store.tomedown.book_tags = nil
    store.tomedown.preserve = nil
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(store.tomedown.exports[FILE].hash == saved_hash,
        "with the tags gone the hash is the one from before")
    ui.document = { file = nil }
    os.remove(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak.1")
end

-- ------------------------- 4a2. tag suggestions (v1.3.0)
do
    local shared = require("tomedown_shared")
    store.tomedown.known_tags = nil
    shared.mergeKnownTags({
        horror = { name = "Horror", count = 3 },
        ["sci-fi"] = { name = "Sci-Fi", count = 1 },
    })
    T.check(shared.getKnownTags()["horror"].count == 3
            and shared.getKnownTags()["sci-fi"].name == "Sci-Fi",
        "the cache keeps the tags met during an export")
    shared.mergeKnownTags({ horror = { name = "Horror", count = 1 } })
    T.check(shared.getKnownTags()["horror"].count == 3,
        "a smaller count seen later never lowers the cache")
    shared.mergeKnownTags({ horror = { name = "Horror", count = 7 } })
    T.check(shared.getKnownTags()["horror"].count == 7,
        "the largest count seen in one run wins")

    -- menu selections count once per book and join the same list
    store.tomedown.book_tags = {
        [FILE2] = { "Psicologico", "Horror" },
        [FILE3] = { "psicologico" },
    }
    shared.setBookTags(FILE, { "Horror" })
    local suggestions = plugin:tagSuggestions(FILE)
    T.check(#suggestions == 3, "three distinct suggestions: " .. #suggestions)
    T.check(suggestions[1].tag == "Horror" and suggestions[1].count == 7,
        "the most used tag comes first: " .. suggestions[1].tag)
    T.check(suggestions[2].tag:lower() == "psicologico"
            and suggestions[2].count == 2,
        "a tag chosen for two books follows: " .. suggestions[2].tag)
    T.check(suggestions[3].tag == "Sci-Fi", "the export cache fills the rest")
    local horror_copies = 0
    for __, entry in ipairs(suggestions) do
        if entry.tag:lower() == "horror" then
            horror_copies = horror_copies + 1
        end
    end
    T.check(horror_copies == 1, "the same tag in different cases is one row")
    T.check(#plugin:tagSuggestions(FILE, 1) == 1,
        "the caller can cap the list")

    -- the dialog: a tap toggles a suggestion, Clear all empties the list
    local menu = { updateItems = function() end }
    local function dialogButton(label, prefix)
        for __, row in ipairs(ButtonDialog.last_opts.buttons) do
            for ___, button in ipairs(row) do
                if (label and button.text:lower() == label:lower())
                        or (prefix
                            and button.text:sub(1, #prefix):lower()
                                == prefix:lower()) then
                    return button
                end
            end
        end
    end
    plugin:editBookTags(menu, FILE)
    T.check(ButtonDialog.last_opts.title == "Tags for this book",
        "the suggestion dialog opened")
    T.check(dialogButton(nil, "✓ Horror") ~= nil
            and dialogButton("Psicologico") ~= nil
            and dialogButton("Other tags…") ~= nil,
        "suggestions and the free-text row are offered")
    T.check(dialogButton("Delete tags…") ~= nil,
        "the tag dialog reaches the manager")
    T.check(dialogButton("Clear all tags") ~= nil,
        "Clear all tags appears while a tag is chosen")
    dialogButton("Psicologico").callback()
    local now = store.tomedown.book_tags[FILE]
    T.check(now and #now == 2 and now[1] == "Horror"
            and now[2]:lower() == "psicologico",
        "a tap adds the suggested tag")
    T.check(ButtonDialog.last_opts.title == "Tags for this book",
        "the dialog reopens with the new state")
    local checked = dialogButton(nil, "✓ Psicologico")
    T.check(checked ~= nil, "the chosen tag carries the check mark")
    checked.callback()
    now = store.tomedown.book_tags[FILE]
    T.check(now and #now == 1 and now[1] == "Horror",
        "a second tap removes it again")
    dialogButton("Clear all tags").callback()
    T.check(store.tomedown.book_tags[FILE] ~= nil
            and #store.tomedown.book_tags[FILE] == 0,
        "Clear all tags stores the explicit empty list")
    T.check(dialogButton("Clear all tags") == nil,
        "and the row leaves the dialog")

    -- back to the state the sections below expect
    store.tomedown.book_tags = nil
    store.tomedown.known_tags = nil
    store.tomedown.index_dirty = nil
end
-- ------------------------------------ 4b. rich frontmatter from doc settings
local rec = BookList.registry[FILE]
rec.doc_props = {
    title = "The Three Impostors",
    authors = "Arthur Machen",
    series = "The Three Impostors",
    series_index = 4,
    language = "it",
    keywords = "horror, gothic-fiction, Occult & Supernatural, "
        .. "American Horror tales, Horror tales; American, !!!",
}
rec.doc_pages = 300
rec.percent_finished = 0.956
rec.summary = { status = "complete" }

plugin:runExport({ FILE }, {})
UIManager:runPending()
local richMd = T.readFile(MD_PATH)
T.check(richMd ~= nil, "re-export with the new metadata")
if richMd then
    T.check(T.contains(richMd, 'series: "The Three Impostors"'), "series from doc_props")
    T.check(T.contains(richMd, "series_index: 4"), "series_index as a number")
    T.check(T.contains(richMd, 'language: "it"'), "language from doc_props")
    T.check(T.contains(richMd, "pages: 300"), "pages from doc settings")
    T.check(T.contains(richMd, 'status: "complete"'), "status from summary")
    T.check(T.contains(richMd, 'progress: "96%"'), "progress rounded from percent_finished")
    T.check(T.contains(richMd, "  - horror"), "keyword tag")
    T.check(T.contains(richMd, "  - gothic-fiction"), "second keyword tag")
    T.check(T.contains(richMd, "  - Occult\n  - Supernatural"),
        "conjunction & splits compound keyword into separate tags")
    T.check(T.contains(richMd, "  - American-Horror-tales"),
        "keyword with spaces becomes a dash tag")
    T.check(T.contains(richMd, "  - Horror-tales-American"),
        "keyword with a semicolon sanitized")
    T.check(not T.contains(richMd, "Occult &"),
        "the raw keyword never reaches the frontmatter")
    T.check(not T.contains(richMd, "!!!"),
        "a keyword that sanitizes to nothing is dropped")
    local iSeries = richMd:find("series:", 1, true)
    local iIndex = richMd:find("series_index:", 1, true)
    local iLang = richMd:find('language:', 1, true)
    T.check(iSeries and iIndex and iLang and iSeries < iIndex and iIndex < iLang,
        "series, series_index, language in order")
end
-- the index reads what the book record carries: series, status,
-- progress and when it was last opened
local rich_index = T.readFile(INDEX_PATH)
T.check(T.contains(rich_index or "", "| The Three Impostors #4 | ● Complete<br>"),
    "the index row carries the series and the status")
T.check(T.contains(rich_index or "", "▰▰▰▰▰&nbsp;96% |"),
    "the reading bar with the percent glued to it")
T.check(T.contains(rich_index or "", "| Status | Last read | Highlights |"),
    "the date sits in a column of its own")
T.check(T.contains(rich_index or "", os.date("%d/%m/%Y")),
    "the index row carries the last read date")
T.check(T.contains(rich_index or "", "### § Series books (")
        and T.contains(rich_index or "", "### ▪ My books ("),
    "the series books and the rest sit under their own headings")
T.check(not T.contains(rich_index or "", "Last export"),
    "no export date column in the rich index either")
T.check(store.tomedown.exports[FILE].hash ~= saved_hash,
    "hash changes with the new metadata")

-- a progress change alone re-exports the book (only updated)
rec.percent_finished = 0.5
plugin:runExport({ FILE }, { only_updated = true })
UIManager:runPending()
T.check(T.contains(Notification.last_text or "", "1 files exported"),
    "progress change picked up by only updated: " .. tostring(Notification.last_text))
local newProgressMd = T.readFile(MD_PATH)
T.check(newProgressMd and T.contains(newProgressMd, 'progress: "50%"'),
    "new progress value in the frontmatter")

-- the export teaches the suggestion cache: one count per book, never a
-- running total, so a single-book run cannot inflate a tag
do
    local shared = require("tomedown_shared")
    store.tomedown.known_tags = nil
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local known = shared.getKnownTags()
    T.check(known["horror"] and known["horror"].count == 1,
        "the exported keywords reach the known tags: "
            .. tostring(known["horror"] and known["horror"].count))
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    known = shared.getKnownTags()
    T.check(known["horror"].count == 1,
        "a second run does not double the count: " .. known["horror"].count)
    store.tomedown.known_tags = nil
end

-- ------------------------------------------------------------ 5. menu

local menu_items = {}
plugin:addToMainMenu(menu_items)
T.check(menu_items.tomedown ~= nil, "menu entry registered")
-- the rows are fixed (v1.1): everything that names the open book lives
-- in the Current book submenu, so only that row and the export come and
-- go with the document
T.check(type(menu_items.tomedown.sub_item_table_func) == "function",
    "the book menu builds its rows on open")
local sub = menu_items.tomedown.sub_item_table_func()
T.check(#sub == 7, "main menu entries: " .. #sub)
T.check(sub[1].text == "\xEE\x89\xBC  Export this book", "menu item 1")
T.check(sub[2].text == "\xEF\x84\xA5  Capture area snapshot", "menu item 2: Capture area snapshot")
T.check(sub[3].text == "\xEE\xA4\xB5  All books" and sub[3].separator == true, "menu item 3: All books submenu")
local all_books = sub[3].sub_item_table
T.check(#all_books == 4, "All books submenu entries: " .. #all_books)
T.check(all_books[1].text == "\xEE\xA4\xB5  Export changed books", "all_books 1")
T.check(all_books[2].text == "\xEE\xA7\x99  Export all books again…", "all_books 2")
T.check(all_books[3].text == "\xEE\xB9\x94  Select books…", "all_books 3")
T.check(all_books[4].text == "\xEF\x87\xAA  Export reading digest", "all_books 4")
T.check(sub[4].text == "\xEF\x81\x80  Current book",
    "menu item 4, the per book submenu")
T.check(sub[4].separator == true, "separator after Current book")
T.check(sub[5].text == "\xEF\x83\xA4  Last export", "menu item 5")
T.check(sub[5].separator == true, "separator before Settings")
T.check(sub[6].text == "\xEF\x80\x93  Settings", "menu item 6 with the cog")
T.check(sub[6].separator ~= true, "no separator before About")
T.check(sub[7].text == "\xEE\xA7\xBC  About", "menu item 7")

local cover_entry = false
local function scanCover(items)
    for __, item in ipairs(items) do
        local text = item.text
        if type(text) == "string" and text:lower():find("cover", 1, true) then
            cover_entry = true
        end
        if item.sub_item_table then
            scanCover(item.sub_item_table)
        end
    end
end
scanCover(menu_items)
T.check(not cover_entry, "no menu entry about covers")

ui.document = { file = FILE }
T.check(sub[1].enabled_func() == true, "export this book enabled with the book open")
ui.document = nil
-- the two rows that name a book need the document: "lastfile" names the
-- last one read, and must not bring either row back onto the dashboard
store.lastfile = FILE
local dashboard = menu_items.tomedown.sub_item_table_func()
T.check(#dashboard == 4,
    "no book rows on the dashboard: " .. #dashboard)
T.check(dashboard[1].text == "\xEE\xA4\xB5  All books"
        and dashboard[1].separator == true,
    "the dashboard menu starts on All books")
T.check(dashboard[2].text == "\xEF\x83\xA4  Last export"
        and dashboard[2].separator == true,
    "Last export sits where the book rows were")
T.check(dashboard[3].text == "\xEF\x80\x93  Settings", "settings follows")
T.check(dashboard[4].text == "\xEE\xA7\xBC  About", "about closes the dashboard menu")
local offered_current = false
for __, item in ipairs(dashboard) do
    if item.text and item.text:find("Current book", 1, true) then
        offered_current = true
    end
end
T.check(not offered_current,
    "the Current book row is not offered without a book open")
store.lastfile = nil
ui.document = { file = nil }
T.check(sub[1].enabled_func() == false, "export this book disabled without a file")
ui.document = { file = nil }
T.check(all_books[2].enabled_func() == true, "export all books enabled")

-- Current book: the keep row is always there while a book is open, so
-- the stored per book choice stays reachable when the global switch in
-- Settings goes off again. Off with the global switch on, with the
-- reason on the right, since the switch is disabled but not hidden.
do
    ui.document = { file = FILE }
    local current = sub[4].sub_item_table_func()
    T.check(#current == 5, "Current book starts with summary, Book info, visibility, keep and format & layout: "
        .. #current)
    T.check(current[4].text == "Keep my notes in this book",
        "the per book keep row")
    T.check(current[4].enabled_func() == true, "keep row enabled with the book open")
    T.check(current[4].checked_func() == false,
        "the row shows the global default until the book chooses")
    T.check(current[4].mandatory_func() == nil,
        "no reason on the right while the row is in charge")
    T.check(current[4].keep_menu_open == true,
        "the keep row keeps the menu open for its tick")
    T.check(current[2].text == "Book info",
        "the Book info submenu row")
    local book_info = current[2].sub_item_table_func()
    T.check(book_info[1].text_func() == "Tags: none",
        "the tags row starts empty: " .. book_info[1].text_func())

    -- The visibility row opens the three radio states and stores the choice.
    local shared = require("tomedown_shared")
    T.check(current[3].text_func() == "Book visibility: Normal",
        "the visibility row starts normal: " .. current[3].text_func())
    local visibility_rows = current[3].sub_item_table_func()
    T.check(#visibility_rows == 3, "three radio states in visibility submenu: "
        .. #visibility_rows)
    T.check(visibility_rows[1].radio == true and visibility_rows[1].checked_func() == true,
        "normal radio checked by default")
    visibility_rows[2].callback()
    T.check(shared.getBookExclusion(FILE) == "index",
        "hide from the index stored for this book")
    T.check(store.tomedown.index_dirty == true,
        "only the index has to be rebuilt")
    T.check(current[3].text_func() == "Book visibility: Hidden from index",
        "the row names the new state: " .. current[3].text_func())
    T.check(visibility_rows[2].checked_func() == true,
        "the chosen state carries the radio check")
    visibility_rows[3].callback()
    T.check(shared.getBookExclusion(FILE) == "none",
        "Do not export stored for this book")
    T.check(current[3].text_func() == "Book visibility: Not exported",
        "the row names the state: " .. current[3].text_func())
    visibility_rows[1].callback()
    T.check(shared.getBookExclusion(FILE) == nil,
        "normal clears the stored state")
    T.check(current[3].text_func() == "Book visibility: Normal",
        "and the row comes back to normal")
    store.tomedown.index_dirty = nil

    -- The long-press row registered on the FileManager, the same one
    -- Bookshelf reads. A folder gets nothing; a file gets the three
    -- actions, and Export asks for the book by name.
    T.check(type(ui.file_dialog_rows.tomedown) == "function",
        "init registers the file dialog row")
    T.check(plugin:genFileDialogButtons(FILE, false) == nil,
        "a folder gets no Tomedown row")
    local file_rows = ui.file_dialog_rows.tomedown(FILE, true)
    T.check(file_rows and #file_rows == 4,
        "the file dialog has export, tags, visibility and import: "
            .. tostring(file_rows and #file_rows))
    local saved_run = plugin.runExport
    local forced
    plugin.runExport = function(_, files, opts)
        forced = { files = files, opts = opts }
    end
    file_rows[1].callback()
    plugin.runExport = saved_run
    T.check(forced and forced.files[1] == FILE and forced.opts.force == true,
        "Export this book forces the export of the file")
    file_rows[3].callback()
    T.check(ButtonDialog.last_opts ~= nil
            and ButtonDialog.last_opts.title == "Book visibility",
        "the file dialog opens the visibility menu")

    -- While a book is open or hot-parked under Bookshelf, FileManager.instance
    -- is nil and Bookshelf falls back to FileManager.file_dialog_added_buttons
    -- on the class; the callback also follows the latest plugin instance.
    local fake_fm_class = {}
    function fake_fm_class:addFileDialogButtons(row_id, row_func)
        self.file_dialog_added_buttons = self.file_dialog_added_buttons
            or { index = {} }
        if self.file_dialog_added_buttons.index[row_id] == nil then
            table.insert(self.file_dialog_added_buttons, row_func)
            self.file_dialog_added_buttons.index[row_id] =
                #self.file_dialog_added_buttons
        end
    end
    package.loaded["apps/filemanager/filemanager"] = fake_fm_class
    local reader_plugin = Tomedown:new {
        ui = {
            menu = { registerToMainMenu = function() end },
            document = { file = FILE },
        },
    }
    local added = fake_fm_class.file_dialog_added_buttons
    local td_idx = added and added.index and added.index.tomedown
    T.check(td_idx ~= nil and type(added[td_idx]) == "function",
        "reader init registers on the FileManager class for Bookshelf")
    local class_rows = added[td_idx](FILE, true)
    T.check(class_rows and #class_rows == 4,
        "Bookshelf gets all four buttons while FileManager.instance is nil")
    local seen_self
    reader_plugin.runExport = function(self_p)
        seen_self = self_p
    end
    class_rows[1].callback()
    T.check(seen_self == reader_plugin,
        "the file dialog button delegates to the active reader instance")
    package.loaded["apps/filemanager/filemanager"] = nil
    plugin:init()

    ui.document = nil
    store.lastfile = FILE
    T.check(#menu_items.tomedown.sub_item_table_func() == 4,
        "the keep row stays off the dashboard")
    store.lastfile = nil
    ui.document = { file = nil }
end

local settings = plugin:genSettingsMenu()
T.check(#settings == 7, "settings groups: " .. #settings)
T.check(settings[1].text == "\xEF\x83\xB6  Export", "export group with icon")
T.check(settings[1].sub_item_table ~= nil, "Export is a static group")
T.check(settings[2].text == "\xEE\xBC\xB4  Index & library", "index & library group with icon")
T.check(settings[2].sub_item_table ~= nil, "Index & library is a static group")
T.check(settings[3].text == "\xEE\x9F\xA2  Notes & highlights", "notes & highlights group with icon")
T.check(settings[3].sub_item_table ~= nil, "Notes & highlights is a static group")
T.check(settings[4].text == "\xEF\x81\x9A  Book info", "book info group with icon")
T.check(settings[5].text == "\xEE\xB4\xBE  Cloud upload", "cloud upload group with icon")
T.check(settings[6].text == "\xEF\x89\x89  My notes", "my notes group with icon")
T.check(settings[7].text == "\xEE\xB6\xAE  App & updates", "app & updates group with icon")
-- Cloud upload: four fixed rows (Upload to cloud, Destination, Setup via QR, Re-upload all files…).
local cloud = settings[5].sub_item_table
local updates = settings[7].sub_item_table
T.check(#cloud == 4, "cloud rows without a server: " .. #cloud)
T.check(#updates == 5, "app & updates rows: " .. #updates)
T.check(cloud[1].text == "Upload to cloud", "upload entry")
T.check(cloud[2].text_func() == "Destination: Not set", "destination not set")
T.check(cloud[3].text == "Setup cloud via phone (QR)…", "qr pairing setup entry")
T.check(cloud[4].text == "\xEE\xB4\xBE  Re-upload all files…", "re-upload entry")
-- Export: 10 rows when Reading digest is off; 11 when Reading digest is checked
local files = settings[1].sub_item_table
T.check(#files == 10, "export rows when digest off: " .. #files)
T.check(files[1].text_func() == "Export format: Markdown (.md)", "export format entry")
T.check(files[2].text_func() == "Markdown style: Obsidian", "markdown style entry")
T.check(T.contains(files[3].text_func(), "clipboard/tomedown"), "default local folder")
T.check(files[4].text == "File names & folders", "file names & folders submenu")
local fn_folders = files[4].sub_item_table
T.check(#fn_folders == 5, "file names & folders rows: " .. #fn_folders)
T.check(fn_folders[1].text_func() == "File name template: Author - Title", "filename template entry")
T.check(fn_folders[2].text_func() == "Folder organization: Single folder", "folder organization entry")
T.check(fn_folders[3].text_func() == "Covers folder: covers", "covers folder entry")
T.check(fn_folders[3].enabled_func() == false, "covers folder disabled when covers off")
store.tomedown.covers = true
T.check(fn_folders[3].enabled_func() == true, "covers folder enabled when covers on")
store.tomedown.covers = nil
T.check(fn_folders[4].text_func() == "Drawings folder: drawings", "drawings folder entry")
T.check(fn_folders[5].text_func() == "Snapshots folder: snapshots", "snapshots folder entry")
T.check(files[5].text == "Frontmatter fields", "frontmatter fields entry")
T.check(files[6].text == "Export when I close a book", "auto-export entry")
T.check(files[6].checked_func() == false, "auto-export off by default")
T.check(files[7].text == "Reading digest (00 - Reading Digest.md)", "reading digest entry")
files[7].callback()
T.check(#files == 11 and files[8].text_func() == "Digest style: Follow book style",
    "Digest style appears dynamically right below Reading digest when checked")
files[7].callback()
T.check(#files == 10, "Digest style hides again when Reading digest is unchecked")

-- Index & library: seven static rows (4 section checkboxes moved into Index sections…)
do
    local index_group = settings[2].sub_item_table
    T.check(#index_group == 7, "index rows: " .. #index_group)
    T.check(index_group[1].text == "Index note (00 - Index.md)",
        "index entry with the file name")
    T.check(index_group[2].text_func() == "Index order: Author",
        "index order entry: " .. index_group[2].text_func())
    local order_rows = index_group[2].sub_item_table
    T.check(order_rows and #order_rows == 4,
        "four index orders: " .. tostring(order_rows and #order_rows))
    T.check(order_rows[1].text == "Author" and order_rows[1].radio == true
            and order_rows[1].checked_func() == true,
        "author is the default index order")
    T.check(order_rows[2].text == "Title" and order_rows[2].checked_func() == false,
        "title order is offered")
    T.check(order_rows[3].text == "Last read", "last read order is offered")
    T.check(order_rows[4].text == "Highlights", "highlights order is offered")
    order_rows[2].callback()
    T.check(store.tomedown.index_order == "title", "title order chosen")
    T.check(store.tomedown.index_dirty == true,
        "choosing another order asks for an index rebuild")
    T.check(index_group[2].text_func() == "Index order: Title",
        "the row names the chosen order: " .. index_group[2].text_func())
    T.check(order_rows[2].checked_func() == true
            and order_rows[1].checked_func() == false,
        "the radio follows the choice")
    store.tomedown.index_dirty = nil
    order_rows[2].callback()
    T.check(store.tomedown.index_dirty == nil,
        "choosing the order already set asks for nothing")
    order_rows[1].callback()
    T.check(store.tomedown.index_order == "author", "author chosen back")
    T.check(store.tomedown.index_dirty == true,
        "and the index is asked to rebuild again")
    store.tomedown.index_dirty = nil
    T.check(index_group[3].text_func() == "Index layout: Tags under the title",
        "the layout row names the default: " .. index_group[3].text_func())
    do
        local layout_rows = index_group[3].sub_item_table
        T.check(layout_rows and #layout_rows == 3,
            "three index layouts: " .. tostring(layout_rows and #layout_rows))
        T.check(layout_rows[1].text == "Tags under the title"
                and layout_rows[1].radio == true
                and layout_rows[1].checked_func() == true,
            "tags under the title is the default layout")
        T.check(layout_rows[2].text == "Tags column", "the tags column is offered")
        T.check(layout_rows[3].text == "Tags column, compact",
            "the compact tags column is offered")
        layout_rows[2].callback()
        T.check(store.tomedown.index_layout == "tags_column",
            "the tags column chosen")
        T.check(store.tomedown.index_dirty == true,
            "a layout change asks for an index rebuild")
        T.check(index_group[3].text_func() == "Index layout: Tags column",
            "the row names the chosen layout: " .. index_group[3].text_func())
        T.check(layout_rows[2].checked_func() == true
                and layout_rows[1].checked_func() == false,
            "the layout radio follows the choice")
        store.tomedown.index_dirty = nil
        layout_rows[2].callback()
        T.check(store.tomedown.index_dirty == nil,
            "choosing the layout already set asks for nothing")
        layout_rows[3].callback()
        T.check(store.tomedown.index_layout == "tags_column_compact"
                and store.tomedown.index_dirty == true,
            "the compact layout chosen, the index asked to rebuild")
        store.tomedown.index_dirty = nil
        layout_rows[1].callback()
        T.check(store.tomedown.index_layout == "tags_below"
                and store.tomedown.index_dirty == true,
            "the default layout chosen back")
        store.tomedown.index_dirty = nil
    end
    T.check(index_group[4].text_func() == "Index links: Obsidian wikilink",
        "index links entry")
    T.check(index_group[7].text == "Index sections…",
        "Index sections entry replaces the 4 section checkboxes")
    local shared = require("tomedown_shared")
    T.check(shared.getReadingNow() == true, "Reading now on by default")
    T.check(#index_group == 7, "Index & library has 7 rows after replacing 4 checkboxes")

    -- Index section order helpers: default, normalize, move, roundtrip, backup
    store.tomedown.index_sections_order = nil
    local def_ord = shared.getIndexSectionsOrder()
    T.check(table.concat(def_ord, ",") == "dashboard,tag_cloud,completed,reading_now,books",
        "default index section order preserves backward compatibility")
    local norm = shared.normalizeIndexSectionsOrder({
        "reading_now", "bogus", 42, "reading_now", "books",
    })
    T.check(table.concat(norm, ",") == "reading_now,books,dashboard,tag_cloud,completed",
        "normalize drops unknown/non-string/duplicate entries and appends missing in default order")
    shared.setIndexSectionsOrder({ "dashboard", "tag_cloud", "completed", "reading_now", "books" })
    T.check(store.tomedown.index_sections_order == nil,
        "saving default order stores nil")
    shared.moveIndexSection("reading_now", -1)
    T.check(table.concat(shared.getIndexSectionsOrder(), ",")
        == "dashboard,tag_cloud,reading_now,completed,books",
        "moveIndexSection swaps up")
    shared.moveIndexSection("dashboard", -1)
    T.check(shared.getIndexSectionsOrder()[1] == "dashboard",
        "moveIndexSection is no-op at start")
    shared.moveIndexSection("books", 1)
    T.check(shared.getIndexSectionsOrder()[5] == "books",
        "moveIndexSection is no-op at end")
    shared.setReadingNow(false)
    T.check(shared.getReadingNow() == false and store.tomedown.reading_now == false,
        "setReadingNow(false) persists explicit false")
    shared.setReadingNow(true)
    T.check(shared.getReadingNow() == true, "setReadingNow(true) re-enables section")
    -- Backup/restore preserves index_sections_order list
    local bak_file = DataStorage:getSettingsDir() .. "/test_idx_order_backup.lua"
    T.check(shared.exportSettingsToFile(bak_file), "exportSettingsToFile with index_sections_order")
    store.tomedown.index_sections_order = nil
    T.check(shared.restoreSettingsFromFile(bak_file), "restoreSettingsFromFile succeeds")
    T.check(table.concat(shared.getIndexSectionsOrder(), ",")
        == "dashboard,tag_cloud,reading_now,completed,books",
        "restored index_sections_order matches exported order")
    shared.setIndexSectionsOrder(nil)
    T.check(store.tomedown.index_sections_order == nil, "setIndexSectionsOrder(nil) resets to default")
    os.remove(bak_file)
end

-- Notes & highlights: 16 rows by default (Board in note hidden without Ink Away)
do
    local style_group = settings[3].sub_item_table
    T.check(#style_group == 16, "notes & highlights rows without Ink Away: " .. #style_group)
    T.check(type(style_group[1].text_func) == "function", "special marker row present")
    T.check(T.contains(style_group[1].text_func(), "Callout"),
        "special marker default Callout")
    T.check(style_group[2].text_func() == "Highlight details: Page and date", "highlight details entry")
    T.check(style_group[3].text == "Highlight context", "highlight context entry")
    T.check(style_group[4].text == "Highlight color", "highlight color entry")
    T.check(style_group[5].text == "Color aliases", "color aliases entry")
    T.check(style_group[6].text == "Link IDs on highlights", "block ids entry")
    T.check(style_group[6].checked_func() == false, "block ids off by default")
    T.check(style_group[7].text == "Every highlight is special", "callout entry")
    T.check(style_group[7].checked_func() == false, "callout off by default")
    T.check(style_group[8].text_func() == "Personal notes format: Inline", "note style entry")
    T.check(style_group[10].text == "List-item highlights", "list-item highlights entry")
    T.check(style_group[10].checked_func() == false, "list-item highlights off by default")
    T.check(style_group[12].text == "Page bookmarks", "page bookmarks entry")
    T.check(style_group[12].checked_func() == false, "page bookmarks off by default")
    T.check(style_group[13].text == "Handwritten notes", "handwritten notes stays visible without Ink Away")
    T.check(style_group[13].separator ~= true, "separator moved below page snippet row")
    T.check(style_group[14].text == "Page snippet behind handwritten notes"
            and style_group[14].separator == true
            and style_group[14].checked_func() == false,
        "page snippet row sits below handwritten notes, grouped by separator, off by default")
    T.check(style_group[15].text_func() == "Area snapshots: Manual only", "area snapshots entry")
    T.check(style_group[16].text == "Book page", "book page submenu")
    local book_page = style_group[16].sub_item_table
    T.check(book_page[2].text == "Book cover image" and book_page[2].checked_func() == false,
        "book cover image sits in Book page and starts off")

    -- With Ink Away loaded, Board in note appears between Page snippet and Area snapshots
    ui[#ui + 1] = { name = "inkaway" }
    local ia_group = settings[3].sub_item_table_func()
    T.check(#ia_group == 17 and ia_group[15].text_func() == "Board in note: Board section",
        "board export entry appears when Ink Away is present")
    local board_rows = ia_group[15].sub_item_table_func()
    T.check(#board_rows == 6 and board_rows[3].text == "Export Obsidian .canvas",
        "board menu hides Off while the .canvas is off")
    board_rows[3].callback() -- Export Obsidian .canvas on
    board_rows = ia_group[15].sub_item_table_func()
    T.check(#board_rows == 7 and board_rows[3].text_func() == "Off (Canvas only)"
            and board_rows[4].text == "Export Obsidian .canvas",
        "Off appears with the .canvas and sits next to the toggle")
    T.check(board_rows[3].checked_func() == false,
        "ticking the .canvas does not select Off on its own")
    T.check(ia_group[15].text_func() == "Board in note: Board section + .canvas",
        "board export entry reflects active .canvas toggle")
    board_rows[4].callback() -- Export Obsidian .canvas off
    T.check(ia_group[15].text_func() == "Board in note: Board section"
            and #ia_group[15].sub_item_table_func() == 6,
        "turning the .canvas off hides Off again")
    ui[#ui] = nil
    settings[3].sub_item_table = settings[3].sub_item_table_func()
end

-- ------------------------------- 5a3. deleting tags from every book
--
-- The manager lists every tag offered in the tag menu: the suggestion
-- cache, the per-book choices and the shared keywords of imported books.
-- Removal keeps an empty list on a book so the next export knows to
-- clear the old tags, and remembers the deletion so a later export does
-- not re-add the tag from book metadata.
do
    local DocSettings = require("docsettings")
    local metadata = require("tomedown_metadata")
    local shared = require("tomedown_shared")

    store.tomedown.book_tags = {
        [FILE] = { "Strega", "Paranormale", "football" },
        [FILE3] = { "football", "1500s" },
    }
    store.tomedown.known_tags = nil
    store.tomedown.deleted_tags = nil
    store.tomedown.index_dirty = nil
    shared.mergeKnownTags({
        football = { name = "football", count = 4 },
        horror = { name = "Horror", count = 2 },
        strega = { name = "Strega", count = 1 },
        vecchie = { name = "Vecchie", count = 1 },
    })
    DocSettings.setCustomProps(FILE2, { keywords = "Horror, Gotico" })
    shared.setBookImported(FILE2, true)
    DocSettings.setCustomProps(FILE3, { keywords = "FileOnly" })
    shared.setBookImported(FILE3, false)
    store.tomedown.exports[FILE] = { hash = "tag-manager-file" }
    store.tomedown.exports[FILE3] = { hash = "tag-manager-file3" }

    local function managed()
        local out, count = {}, 0
        for __, entry in ipairs(plugin:managedTags()) do
            out[entry.tag:lower()] = entry.count
            count = count + 1
        end
        out.count = count
        return out
    end

    local list = managed()
    T.check(list.count == 7, "seven managed tags: " .. list.count)
    T.check(list.football == 2,
        "a tag chosen on two books counts twice")
    T.check(list.strega == 1 and list["1500s"] == 1,
        "the per-book choices are managed tags")
    T.check(list.horror == 1 and list.gotico == 1,
        "the shared keywords of an imported book are managed tags")
    T.check(list.vecchie == 0,
        "a cached suggestion with no current book still appears")
    T.check(list.fileonly == nil,
        "a tag that only lives in a book file is not managed")

    local failed = plugin:deleteManagedTag("football")
    T.check(#failed == 0, "football deleted everywhere")
    T.check(store.tomedown.book_tags[FILE][1] == "Strega"
            and #store.tomedown.book_tags[FILE] == 2,
        "the tag left the first book")
    T.check(store.tomedown.book_tags[FILE3][1] == "1500s"
            and #store.tomedown.book_tags[FILE3] == 1,
        "the tag left the second book")
    T.check(shared.getKnownTags()["football"] == nil,
        "the deleted tag leaves the suggestion cache")
    shared.mergeKnownTags({
        football = { name = "football", count = 2 },
    })
    T.check(shared.getKnownTags()["football"] == nil,
        "a deleted tag is not re-added by a later export")
    T.check(store.tomedown.index_dirty == true,
        "the index is asked to drop the tag")
    T.check(store.tomedown.exports[FILE].hash == nil
            and store.tomedown.exports[FILE3].hash == nil,
        "every affected book is marked for a rewrite")

    store.tomedown.index_dirty = nil
    failed = plugin:deleteManagedTag("Horror")
    T.check(#failed == 0, "the imported keyword is deleted")
    T.check(metadata.keywordsText(FILE2) == "Gotico",
        "the shared keyword list is rewritten without the tag")
    T.check(shared.getKnownTags()["horror"] == nil,
        "the imported tag leaves the suggestion cache too")

    -- a write that fails leaves the keyword in the book and names it
    local write_keywords = metadata.writeKeywords
    metadata.writeKeywords = function()
        return false
    end
    store.tomedown.index_dirty = nil
    failed = plugin:deleteManagedTag("Gotico")
    metadata.writeKeywords = write_keywords
    T.check(#failed == 1 and failed[1] == FILE2,
        "a failed keyword write is reported per book")
    T.check(metadata.keywordsText(FILE2) == "Gotico",
        "the failed tag stays in the imported keywords")

    -- the last tag of a book leaves an empty list, never a missing entry
    plugin:deleteManagedTag("Strega")
    plugin:deleteManagedTag("Paranormale")
    T.check(store.tomedown.book_tags[FILE] ~= nil
            and #store.tomedown.book_tags[FILE] == 0,
        "the empty list is kept as the signal to clear the old tags")

    local function managerButton(label)
        for __, row in ipairs(ButtonDialog.last_opts.buttons or {}) do
            for ___, button in ipairs(row) do
                if button.text == label then
                    return button
                end
            end
        end
    end

    plugin:showTagManager()
    T.check(ButtonDialog.last_opts.title == "Delete a tag from every book",
        "the manager opens with its own title")
    T.check(managerButton("1500s (1)") ~= nil
            and managerButton("Gotico (1)") ~= nil
            and managerButton("Vecchie") ~= nil,
        "each managed tag is a button, with its book count when assigned")
    T.check(managerButton("football (2)") == nil
            and managerButton("football") == nil,
        "the deleted tag is gone from the manager")
    store.tomedown.index_dirty = nil
    managerButton("Vecchie").callback()
    ConfirmBox.last.ok_callback()
    T.check(managerButton("Vecchie") == nil,
        "a cached-only suggestion is deleted too")
    managerButton("1500s (1)").callback()
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "", "#1500s")
            and ConfirmBox.last.ok_text == "Delete",
        "a tap asks before deleting the tag")
    ConfirmBox.last.ok_callback()
    T.check(store.tomedown.book_tags[FILE3] ~= nil
            and #store.tomedown.book_tags[FILE3] == 0,
        "the last tag on the book leaves the empty list")
    T.check(managerButton("1500s (1)") == nil
            and managerButton("Gotico (1)") ~= nil,
        "the manager rebuilds without the deleted tag")
    managerButton("Close").callback()

    -- choosing a deleted tag again from the book menu re-allows it
    plugin:saveBookTags(FILE, { "football" })
    shared.mergeKnownTags({
        football = { name = "football", count = 1 },
    })
    T.check(shared.getKnownTags()["football"] ~= nil,
        "saving a tag manually allows it back into the cache")

    -- the same manager from the per-book dialog, which comes back on close
    plugin:editBookTags(nil, FILE)
    T.check(ButtonDialog.last_opts.title == "Tags for this book",
        "the tag dialog opens")
    local function tagDialogButton(label)
        for __, row in ipairs(ButtonDialog.last_opts.buttons or {}) do
            for ___, button in ipairs(row) do
                if button.text == label then
                    return button
                end
            end
        end
    end
    tagDialogButton("Delete tags…").callback()
    T.check(ButtonDialog.last_opts.title == "Delete a tag from every book",
        "Delete tags opens the manager from the tag dialog")
    managerButton("Close").callback()
    T.check(ButtonDialog.last_opts.title == "Tags for this book",
        "closing the manager returns to the tag dialog")
    tagDialogButton("Close").callback()

    -- leave the store the way the sections below expect it
    store.tomedown.book_tags = nil
    store.tomedown.known_tags = nil
    store.tomedown.deleted_tags = nil
    store.tomedown.index_dirty = nil
    shared.setBookImported(FILE2, false)
    DocSettings.reset()
end
-- My notes: the global switch, the index switch while the global one is
-- off, the headings of the zones, and the cloud merge. Rebuilt on open
-- and in place when a switch in it flips.
local notes = settings[6].sub_item_table_func()
T.check(#notes == 2, "notes rows with preserve off: " .. #notes)
T.check(notes[1].text == "Keep my notes for all books", "global switch entry")
T.check(notes[1].checked_func() == false,
    "manual edits off by default (the tomedown <= 0.8 behaviour)")
T.check(notes[2].text == "Keep my notes in the index",
    "the index keep entry")
T.check(notes[2].checked_func() == false,
    "the index follows the global switch by default")
T.check(notes[3] == nil,
    "no heading row while preserve is off and the index is plain")

-- Notes & highlights: note formatting and highlights
local highlights = settings[3].sub_item_table
T.check(#highlights == 16, "notes & highlights rows: " .. #highlights)
T.check(highlights[7].text == "Every highlight is special",
    "callout entry")
T.check(highlights[7].checked_func() == false, "callout off by default")
T.check(type(highlights[1].text_func) == "function", "special marker row present")
T.check(T.contains(highlights[1].text_func(), "Callout"),
    "special marker default Callout")
T.check(highlights[1].enabled_func() == true,
    "special marker enabled while every highlight is not a callout yet")
T.check(highlights[1].sub_item_table
        and #highlights[1].sub_item_table == 6,
    "special marker submenu has 6 items")
local marker_items = highlights[1].sub_item_table
T.check(marker_items[1].text == "Callout ([!highlight])" and marker_items[1].checked_func(),
    "the callout choice is the one on")
T.check(marker_items[6].text == "Bold (**text**)" and marker_items[6].checked_func() == false,
    "the bold choice starts off")
T.check(highlights[6].text == "Link IDs on highlights", "block ids entry")
T.check(highlights[6].checked_func() == false, "block ids off by default")
-- with every highlight becoming a callout the marker row has nothing
-- left to choose, and graying it out is the only way to say so
highlights[7].callback()
T.check(highlights[1].enabled_func() == false,
    "special marker row disabled while every highlight is a callout")
highlights[7].callback()
T.check(highlights[1].enabled_func() == true,
    "special marker row back once the callout option is off")

-- flipping preserve shows the heading row in the open group, without
-- leaving it, and takes the index rows away: with the switch on it
-- alone governs every file, so nothing else is on show
local live = settings[6].sub_item_table_func()
local open_menu = { item_table = live }
live[1].callback(open_menu)
T.check(store.tomedown.preserve == true, "preserve toggled on")
T.check(#live == 2, "heading row appears with preserve on: " .. #live)
local notes_row = live[2]
T.check(notes_row.text_func() == "Notes heading: My notes...",
    "notes heading entry: " .. notes_row.text_func())
T.check(live[2] == notes_row and live[3] == nil,
    "the heading row sits right under the switch: the index rows are hidden")

-- rename dialog
plugin:editNotesTitle(nil)
T.check(InputDialog.last ~= nil
        and InputDialog.last.title == "Notes heading",
    "notes heading dialog opened")
InputDialog.last.input_text = "  Appunti miei  "
InputDialog.last:simulateSave()
T.check(store.tomedown.notes_title == "Appunti miei",
    "heading saved and trimmed")
T.check(notes_row.text_func() == "Notes heading: Appunti miei",
    "menu entry updated")
plugin:editNotesTitle(nil)
InputDialog.last.input_text = ""
InputDialog.last:simulateSave()
T.check(store.tomedown.notes_title == "", "an empty title clears the heading")
store.tomedown.notes_title = nil
T.check(notes_row.text_func() == "Notes heading: My notes...",
    "back to the default heading")

-- back off: the heading row leaves the open group again and the index
-- switch comes back to take its place
live[1].callback(open_menu)
T.check(store.tomedown.preserve == false, "preserve toggled back off")
T.check(#live == 2, "heading row disappears with preserve off: " .. #live)
T.check(live[2].text == "Keep my notes in the index",
    "the index switch is back, with no heading row under it")
T.check(notes[1].checked_func() == false, "the toggle reflects the setting")
store.tomedown.preserve = nil

-- Generate off takes the index keep row away too, and back on brings it
-- (v1.1): there is no index to keep edits in without it
settings[2].sub_item_table[1].callback()
T.check(store.tomedown.with_index == false, "index generation toggled off")
live = plugin:genSettingsMenu()[6].sub_item_table_func()
T.check(#live == 1, "the index row leaves with the index: " .. #live)
settings[2].sub_item_table[1].callback()
T.check(store.tomedown.with_index == true, "index generation back on")
live = plugin:genSettingsMenu()[6].sub_item_table_func()
T.check(#live == 2, "the index row comes back with the index: " .. #live)
T.check(live[2].checked_func() == false,
    "the index switch still follows the global one")

-- ------------- 16b. the Merge row needs the full cloud setup
-- server + upload + preserve: without all three it is not shown at all,
-- and My notes rebuilds in place when its own switch flips (so the
-- reader never has to leave and re-enter the group to see it appear or
-- vanish)
do
uploadSetup()
store.tomedown.preserve = false
local notes_live = settings[6].sub_item_table_func()
T.check(#notes_live == 2,
    "no Merge row with preserve off: " .. #notes_live)

-- the settings speak about the global switch only: a book's own choice
-- lives in its own menu, so a preserved book brings no Merge row here
-- (the choice is cleared again below)
store.tomedown.preserve_books = { [FILE] = true }
notes_live = settings[6].sub_item_table_func()
T.check(#notes_live == 2,
    "no Merge row for a preserved book while the global is off: "
        .. #notes_live)
store.tomedown.preserve_books = nil
notes_live = settings[6].sub_item_table_func()
T.check(#notes_live == 2,
    "no Merge row once the book's choice is cleared: " .. #notes_live)

-- flip the global switch while My notes is open: the row appears in
-- place, without leaving the menu
local notes_menu = { item_table = notes_live }
notes_live[1].callback(notes_menu)
T.check(store.tomedown.preserve == true, "preserve on from My notes")
T.check(#notes_live == 3,
    "Merge row appears with preserve on: " .. #notes_live)
T.check(notes_live[3].text == "Bring in edits made in Obsidian",
    "the Merge row itself")

-- flip Upload off and reopen the group: there is no cloud copy to bring
-- back without it, so the row leaves
cloud[1].callback()
T.check(store.tomedown.upload == false, "upload toggled off")
notes_live = settings[6].sub_item_table_func()
T.check(#notes_live == 2,
    "Merge row leaves when upload goes off: " .. #notes_live)

-- flip the global switch off again with upload on: same rebuild
cloud[1].callback() -- upload back on
notes_live = settings[6].sub_item_table_func()
notes_menu = { item_table = notes_live }
notes_live[1].callback(notes_menu) -- preserve off
T.check(store.tomedown.preserve == false, "preserve off again")
T.check(#notes_live == 2,
    "Merge row leaves the open group when preserve goes off: "
        .. #notes_live)

-- put the shared store back the way the sections below expect it: a
-- server, upload not chosen yet, preserve off (nothing above leaks)
uploadSetup()
store.tomedown.upload = nil
store.tomedown.preserve = nil
end

-- the rows that used to sit in the Style and Behaviour submenus, kept
-- under the names the sections below toggle: auto-export in Export and
-- the global switch in My notes
local behaviour = { [1] = files[6], [2] = notes[1] }
T.check(updates[1].text == "Top bar icon" and updates[1].separator == true,
    "top bar icon sits first in App & updates")
T.check(updates[2].text_func() == "Check for updates (v"
        .. Update.getInstalledVersion() .. ")",
    "check row carries the installed version: " .. updates[2].text_func())
T.check(updates[3].text_func() == "Release channel: Stable",
    "release channel row")
T.check(updates[4].text == "Check for updates in background", "background entry")
T.check(updates[5].text == "View changelog", "changelog entry")
local developer = updates[3].sub_item_table_func()
T.check(#developer == 4, "beta check hidden by default: " .. #developer)
T.check(developer[1].text == "Stable" and developer[1].radio == true and developer[1].checked_func() == true, "stable channel entry")
T.check(developer[2].text == "Beta" and developer[2].radio == true and developer[2].checked_func() == false, "beta channel entry")
T.check(developer[2].separator == true, "separator under the beta radio")
T.check(developer[3].text == "\xEE\xB6\x8F  Go back to the stable version…",
    "reset entry with the bomb icon")
local installed_version = Update.getInstalledVersion()
T.check(developer[4].text_func() == "Installed: v" .. installed_version
        .. (installed_version:find("-", 1, true) and " (Beta)" or " (Release)"),
    "installed row: " .. developer[4].text_func())
T.check(developer[4].enabled == false, "installed row is a plain label")

-- switching to Beta channel reveals the check in the open submenu at
-- once (the callback receives the TouchMenu, whose item_table is this
-- very table; it is rebuilt in place and redrawn by KOReader)
local fake_menu = { item_table = developer }
developer[2].callback(fake_menu)
T.check(store.tomedown.beta_releases == true, "beta versions toggled on")
T.check(#developer == 5, "beta check shown after ticking: " .. #developer)
T.check(developer[3].text == "Check for beta updates", "beta check entry")
T.check(developer[3].separator == true,
    "separator between the beta check and the reset")
T.check(developer[3].callback ~= nil, "beta check row is tappable")
-- switching back to Stable hides it again, in the same open menu
developer[1].callback(fake_menu)
T.check(store.tomedown.beta_releases == false, "beta releases off again")
T.check(#developer == 4, "beta check hidden again: " .. #developer)
T.check(developer[2].separator == true, "separator under the Beta radio")

-- checkable rows must keep the menu open so KOReader refreshes them
for _, group in ipairs({ sub, cloud, files, notes, highlights,
        updates, developer }) do
    for i, row in ipairs(group) do
        if row.checked_func then
            T.check(row.keep_menu_open == true,
                "checkable settings row " .. i .. " keeps the menu open")
        end
    end
end
-- the About row opens the Bookshelf-style popup
local shown_before = #UIManager.shown
TextWidget.all = {}
sub[7].callback()
T.check(#UIManager.shown == shown_before + 1, "about popup shown")
local dialog = UIManager.shown[#UIManager.shown]
T.check(dialog ~= nil and dialog.__widget == "InputContainer",
    "about is a framed popup: " .. tostring(dialog and dialog.__widget))
T.check(#TextWidget.all > 0
        and TextWidget.all[1].text == "v" .. installed_version,
    "about shows the version")
T.check(T.contains(TextBoxWidget.last and TextBoxWidget.last.text or "",
    "Tomedown extracts your KOReader highlights"), "about shows the description")
T.check(Button.last ~= nil
        and Button.last.text == "github.com/imanubdesigner/tomedown.koplugin",
    "about shows the GitHub URL")
T.check(type(Button.last.callback) == "function",
    "repository URL is tappable")
-- the logo ships with the plugin and keeps the ratio of the file itself:
-- expected width and height come from the PNG's own IHDR chunk, so
-- re-exporting the artwork never needs a test edit
local function pngSize(path)
    local data = T.readFile(path)
    if not data or data:sub(1, 4) ~= "\137PNG" or data:sub(13, 16) ~= "IHDR" then
        return nil
    end
    local function be32(at)
        local a, b, c, d = data:byte(at, at + 3)
        if not d then
            return nil
        end
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return be32(17), be32(21)
end
local logo_w, logo_h = pngSize(T.plugin .. "/assets/logo.png")
T.check(ImageWidget.last ~= nil
        and (ImageWidget.last.file or ""):find("assets/logo.png", 1, true) ~= nil,
    "about shows the logo: " .. tostring(ImageWidget.last and ImageWidget.last.file))
T.check(logo_w ~= nil and logo_h ~= nil and logo_w > 0 and logo_h > 0,
    "logo.png has a readable PNG header")
T.check(ImageWidget.last ~= nil and logo_w ~= nil and logo_h ~= nil
        and math.abs(ImageWidget.last.height
            - ImageWidget.last.width * logo_h / logo_w) <= 1,
    "logo box reads the PNG size: "
        .. tostring(ImageWidget.last and ImageWidget.last.width)
        .. "x" .. tostring(ImageWidget.last and ImageWidget.last.height))
T.check(ImageWidget.last ~= nil and ImageWidget.last.is_icon == true,
    "logo follows the UI in night mode")
T.check(#TextWidget.all >= 2
        and TextWidget.all[#TextWidget.all - 1].text == "© 2026 Manuel B."
        and TextWidget.all[#TextWidget.all].text
            == "GNU Affero General Public License v3.0",
    "about shows the copyright and the licence")
UIManager:close(dialog)

local main_src = T.readFile(T.plugin .. "/main.lua") or ""
T.check(not main_src:find("check_callback_updates_menu", 1, true),
    "no check_callback_updates_menu (it opts out of the menu refresh)")

cloud[1].callback()
T.check(store.tomedown.upload == true, "upload enabled from the default off")
cloud[1].callback()
T.check(store.tomedown.upload == false, "upload disabled again")
settings[2].sub_item_table[1].callback()
T.check(store.tomedown.with_index == false, "index disabled")
settings[2].sub_item_table[1].callback()
T.check(store.tomedown.with_index == true, "index re-enabled")
settings[3].sub_item_table[10].callback()
T.check(store.tomedown.list_item_highlights == true, "list-item highlights enabled")
settings[3].sub_item_table[10].callback()
T.check(store.tomedown.list_item_highlights == false, "list-item highlights disabled")
settings[3].sub_item_table[12].callback()
T.check(store.tomedown.include_bookmarks == true, "page bookmarks enabled")
settings[3].sub_item_table[12].callback()
T.check(store.tomedown.include_bookmarks == false, "page bookmarks disabled")
developer[2].callback()
T.check(store.tomedown.beta_releases == true, "beta releases enabled")
developer[1].callback()
T.check(store.tomedown.beta_releases == false, "beta releases disabled")

-- server picked from the Cloud storage list via Destination submenu
do
    local dest_rows = cloud[2].sub_item_table_func()
    T.check(#dest_rows == 2
            and dest_rows[1].text == "Choose in cloud storage…"
            and dest_rows[2].text == "Enter remote path…",
        "destination submenu starts with 2 rows")
    dest_rows[1].callback(nil)
    T.check(cloud_list_callback ~= nil, "cloud list opened")
    cloud_list_callback({ name = "Koofr", type = "webdav", url = "/Bookshelf/Kindle" })
    T.check(store.tomedown.server and store.tomedown.server.name == "Koofr", "server saved")
    T.check(cloud[2].text_func() == "Destination: Koofr (webdav) → /Bookshelf/Kindle",
        "destination text updated: " .. cloud[2].text_func())
    T.check(plugin:hasServer() == true, "hasServer true with server and cloud")

    -- remote folder dialog
    dest_rows[2].callback(nil)
    local dialog = InputDialog.last
    T.check(dialog ~= nil and dialog.title == "Remote folder on the server", "remote dialog opened")
    dialog.input_text = "  /Cartella mia  "
    dialog:simulateSave()
    T.check(store.tomedown.remote_folder == "/Cartella mia", "remote folder saved and trimmed")
    T.check(T.contains(cloud[2].text_func(), "/Cartella mia"), "destination entry updated")
    dest_rows = cloud[2].sub_item_table_func()
    T.check(#dest_rows == 3 and dest_rows[3].text == "Clear remote path…",
        "Clear remote path… appears when remote_folder is set")
    plugin:editRemoteFolder(nil)
    InputDialog.last.input_text = ""
    InputDialog.last:simulateSave()
    T.check(store.tomedown.remote_folder == "", "remote folder cleared")
end

-- local folder picker (KOReader PathChooser: long-press a folder to choose it)
plugin:editLocalDir(nil)
local chooser = PathChooser.last
T.check(chooser ~= nil, "path chooser opened")
T.check(chooser.title == "Local folder for exports",
    "chooser title: " .. tostring(chooser and chooser.title))
T.check(chooser.select_directory == true and chooser.select_file == false
    and chooser.show_files == false, "folder-only chooser")
T.check(T.contains(chooser.path, "clipboard/tomedown"),
    "default path as start: " .. tostring(chooser and chooser.path))
plugin:editLocalDir(nil)
T.check(plugin:getLocalDir() == DIR, "unchanged when closed without choosing")
local flushes_before_choice = flushes
PathChooser.last.onConfirm(DATA .. "/out-customi/")
T.check(plugin:getLocalDir() == DATA .. "/out-customi", "local folder changed")
T.check(flushes == flushes_before_choice + 1, "the folder choice is written to disk at once")
plugin:editLocalDir(nil)
T.check(plugin:getLocalDir() == DATA .. "/out-customi", "reopen without choosing keeps the value")
T.check(flushes == flushes_before_choice + 1, "closing the picker without choosing flushes nothing")
PathChooser.last.onConfirm("/")
T.check(plugin:getLocalDir() == "/", "root folder kept as-is")
T.check(flushes == flushes_before_choice + 2, "every confirmed choice flushes once")
-- a KOReader exposing no flush() must not break the choice itself
local saved_flush = G_reader_settings.flush
G_reader_settings.flush = nil
PathChooser.last.onConfirm(DATA .. "/out-nofush")
T.check(plugin:getLocalDir() == DATA .. "/out-nofush",
    "the folder is stored even without flush()")
T.check(flushes == flushes_before_choice + 2, "nothing to flush when flush() is absent")
G_reader_settings.flush = saved_flush
store.tomedown.local_dir = nil
T.check(plugin:getLocalDir() == DIR, "local folder back to default")

-- book picker menu
local picker = plugin:genPickerMenu()
T.check(#picker == 5, "picker: 2 commands + 3 books (" .. #picker .. ")")
T.check(T.contains(picker[1].text_func(), "Export selected (0)"), "no book selected")
T.check(picker[1].enabled_func() == false, "export selected disabled")
for i = 3, #picker do
    local text = picker[i].text_func()
    T.check(text:match("%(%d+%)$") ~= nil, "book row with count: " .. text)
    local checked = picker[i].checked_func()
    T.check(checked == nil or checked == true, "selection state: " .. tostring(checked))
end

store.tomedown.selected = { [FILE] = true }
store.tomedown.upload = false
picker = plugin:genPickerMenu()
T.check(T.contains(picker[1].text_func(), "Export selected (1)"), "one book selected")
T.check(picker[1].enabled_func() == true, "export selected enabled")
picker[1].callback(nil)
UIManager:runPending()
T.check(Notification.last_text == "1 files exported locally",
    "export of the selected: " .. tostring(Notification.last_text))

picker = plugin:genPickerMenu()
picker[2].callback(nil)
T.check(store.tomedown.selected[FILE] == nil, "deselect all")

store = {}
store.tomedown = {}
T.check(plugin:genPickerMenu()[1].text_func() == "Export selected (0)",
    "no selection after the reset")

-- MenuSorter appends the items it cannot place in the cached order
-- tables at the bottom of the first tab, prefixed with "NEW: ";
-- pinToTop() references them from the order tables instead, so the
-- row lands on top of the right tab and loses the orphan handling.
store.tomedown.import_prompt_done = true -- keep the menu rebuild quiet
local reader_order = { navi = { "table_of_contents", "bookmarks" } }
local fm_order = { filemanager_settings = { "filemanager_display_mode" } }
package.loaded["ui/elements/reader_menu_order"] = reader_order
package.loaded["ui/elements/filemanager_menu_order"] = fm_order
plugin:addToMainMenu(menu_items)
T.check(reader_order.navi[1] == "tomedown",
    "reader: row pinned first in the Navigation tab")
T.check(reader_order.navi[2] == "table_of_contents",
    "reader: Table of Contents follows")
T.check(fm_order.filemanager_settings[1] == "tomedown",
    "file browser: row pinned first in the first tab")
T.check(fm_order.filemanager_settings[2] == "filemanager_display_mode",
    "file browser: Display mode follows")
-- menu rebuilds re-run addToMainMenu: one entry, still first
plugin:addToMainMenu(menu_items)
T.check(#reader_order.navi == 3 and reader_order.navi[1] == "tomedown",
    "reader placement is idempotent: " .. #reader_order.navi)
T.check(#fm_order.filemanager_settings == 2
        and fm_order.filemanager_settings[1] == "tomedown",
    "file browser placement is idempotent: " .. #fm_order.filemanager_settings)
-- no order tables at all (bare test/host environment): no failure
package.loaded["ui/elements/reader_menu_order"] = nil
package.loaded["ui/elements/filemanager_menu_order"] = nil
T.check(pcall(plugin.addToMainMenu, plugin, menu_items),
    "addToMainMenu without order tables does not fail")

-- Status panel: the settings read back into a few lines of text
NetworkMgr.connected = false
store.tomedown.upload = false
local lines = plugin:statusLines()
local status_text = table.concat(lines, "\n")
T.check(lines[1] == "Network: offline", "status: offline line: " .. lines[1])
T.check(lines[2] == "Server: not set", "status: no server line: " .. lines[2])
T.check(T.contains(status_text, "Last export: never"), "status: no export yet")
T.check(T.contains(status_text, "Last upload: never"), "status: no upload yet")
T.check(#lines == 4, "status without pending: " .. #lines)

NetworkMgr.connected = true
store.tomedown.server = { name = "Koofr", type = "webdav", url = "/Bookshelf/Kindle" }
store.tomedown.remote_folder = "/Cartella"
store.tomedown.last_export = {
    at = os.time({ year = 2026, month = 10, day = 1, hour = 14, min = 32, sec = 0 }),
    exported = 3, skipped = 1, errors = 0,
}
store.tomedown.last_upload = {
    at = os.time({ year = 2026, month = 10, day = 1, hour = 14, min = 35, sec = 0 }),
    uploaded = 2, errors = 1,
}
store.tomedown.pending_uploads = { ["/a.md"] = true, ["/b.md"] = true }
store.tomedown.upload = true
lines = plugin:statusLines()
status_text = table.concat(lines, "\n")
T.check(lines[1] == "Network: connected",
    "status: connected line: " .. lines[1])
T.check(T.contains(status_text, "Koofr") and T.contains(status_text, "/Cartella"),
    "status: server and folder: " .. lines[2])
T.check(T.contains(status_text, "Upload pending: 2 files"),
    "status: pending count")
T.check(T.contains(status_text, "01/10/2026 14:32 — 3 exported, 1 skipped"),
    "status: last export line: " .. tostring(lines[4]))
T.check(T.contains(status_text, "01/10/2026 14:35 — 2 uploaded · 1 errors"),
    "status: last upload line: " .. tostring(lines[5]))
T.check(T.contains(status_text, "Next upload: any moment now"),
    "status: next upload queued while online")
T.check(#lines == 6, "status with pending: " .. #lines)

NetworkMgr.connected = false
T.check(T.contains(table.concat(plugin:statusLines(), "\n"),
        "Next upload: at the next connection"),
    "status: next upload waits for the connection")
NetworkMgr.connected = true
store.tomedown.upload = false
T.check(T.contains(table.concat(plugin:statusLines(), "\n"),
        "Next upload: disabled in settings"),
    "status: next upload honours the setting")

-- the panel is shown as a custom FrameContainer dashboard card with KPI stats and action buttons
local shown_before_status = #UIManager.shown
plugin:showStatus()
T.check(#UIManager.shown == shown_before_status + 1, "status panel shown")
local status_dialog = UIManager.shown[#UIManager.shown]
T.check(status_dialog ~= nil and status_dialog.__widget == "InputContainer",
    "status panel renders custom centered card container")

-- runExport records its outcome (including exported book titles) for the panel
store.tomedown.upload = false
plugin:runExport({ FILE }, {})
UIManager:runPending()
local recorded = store.tomedown.last_export
T.check(recorded ~= nil and recorded.at ~= nil and recorded.exported == 1
        and recorded.skipped == 0
        and type(recorded.titles) == "table" and #recorded.titles == 1,
    "runExport records last_export: " .. tostring(recorded and recorded.exported))
T.check(T.contains(table.concat(plugin:statusLines(), "\n"),
        "Last export: "),
    "status reads the recorded export")

-- export notifications: automatic runs carry their trigger, manual
-- ones stay untouched; the error window always names its trigger
plugin:showResult(3, 0, {}, false, "close")
T.check(Notification.last_text == "Closing · 3 files exported locally",
    "automatic toast carries the trigger: " .. tostring(Notification.last_text))
plugin:showResult(3, 0, {}, false, nil)
T.check(Notification.last_text == "3 files exported locally",
    "manual toast is untouched: " .. tostring(Notification.last_text))
plugin:showResult(2, 0, { "book.md: broken" }, false, nil)
T.check(T.contains(InfoMessage.last_text or "", "Manual · 2 files exported locally")
        and T.contains(InfoMessage.last_text or "", "Errors:"),
    "error window always says what started it: " .. tostring(InfoMessage.last_text))
plugin:showResult(2, 0, { "book.md: broken" }, false, "close")
T.check(T.contains(InfoMessage.last_text or "", "Closing · 2 files exported locally"),
    "error window labels a background close: " .. tostring(InfoMessage.last_text))
InfoMessage.last_text = nil
Notification.last_text = nil

-- leave the store the way the sections after this one expect it
store = {}
store.tomedown = { import_prompt_done = true }

-- ----------------------------------------------- 5b. page bookmarks

settings[3].sub_item_table[12].callback() -- enable "Page bookmarks"
T.check(store.tomedown.include_bookmarks == true, "page bookmarks enabled for the export")
plugin:runExport({ FILE }, {})
UIManager:runPending()
local bmMd = T.readFile(MD_PATH)
T.check(bmMd ~= nil, "export with page bookmarks")
if bmMd then
    T.check(T.contains(bmMd, "\n# Page bookmarks"), "bookmarks section")
    T.check(T.contains(bmMd, "> Segnalibro di pagina"), "bookmark note quoted")
    T.check(T.contains(bmMd, "- **p. 5** · 1 Sep 2026 | 09:00"), "bookmark meta row")
    T.check(T.contains(bmMd, "highlights: 2"), "highlight count unchanged")
    local iBm = bmMd:find("\n# Page bookmarks", 1, true)
    local iLast = bmMd:find("> Seconda riga.", 1, true)
    T.check(iBm and iLast and iLast < iBm, "the section comes after the highlights")
end

-- a book with only a bookmark is exported too
BookList.registry[FILE4] = {
    annotations = {
        { page = "epubxfi(000000000000000300000)", pageno = 3,
            datetime = "2026-09-02 08:00:00", note = "Solo un segnalibro" },
    },
    doc_props = { title = "SoloBookmark", authors = "Autore B" },
}
plugin:runExport({ FILE4 }, {})
UIManager:runPending()
local onlyBmMd = T.readFile(DIR .. "/Autore B - SoloBookmark.md")
T.check(onlyBmMd ~= nil, "bookmark-only book exported")
if onlyBmMd then
    T.check(T.contains(onlyBmMd, "highlights: 0"), "frontmatter count zero")
    T.check(not T.contains(onlyBmMd, "# **0 highlight"), "no zero count line in the body")
    T.check(T.contains(onlyBmMd, "\n# Page bookmarks"), "bookmark-only section")
    T.check(T.contains(onlyBmMd, "> Solo un segnalibro"), "bookmark-only quote")
end

-- disabled again: the section disappears
settings[3].sub_item_table[12].callback()
T.check(store.tomedown.include_bookmarks == false, "page bookmarks disabled again")
plugin:runExport({ FILE }, {})
UIManager:runPending()
local bmOffMd = T.readFile(MD_PATH)
T.check(bmOffMd ~= nil and not T.contains(bmOffMd, "# Page bookmarks"),
    "bookmarks section removed when disabled")

-- ------------------------------------------------- 6. fallback servers

local srv = plugin:getServer()
T.check(srv == nil, "no server configured")

store.cloud_server_object = json.encode({
    name = "Legacy",
    type = "webdav",
    address = "https://legacy.example/dav",
})
srv = plugin:getServer()
T.check(srv ~= nil and srv.name == "Legacy" and srv.type == "webdav",
    "server from cloud_server_object (JSON)")

store.cloud_server_object = "{ not json"
T.check(plugin:getServer() == nil, "broken JSON does not break getServer")

store.cloud_server_object = nil
store.annotation_sync = { sync_server = { name = "Sync", type = "webdav", address = "https://sync.example/dav" } }
srv = plugin:getServer()
T.check(srv ~= nil and srv.name == "Sync", "server from annotation_sync.sync_server")

store.annotation_sync_plugin = { sync_server = { name = "Plugin", type = "webdav", address = "https://p.example" } }
T.check(plugin:getServer().name == "Plugin", "annotation_sync_plugin takes precedence")

-- --------------------------------------------------------- 7. upload

uploadSetup()
plugin:runExport({ FILE }, {})
T.check(#uploads == 1, "first upload started right away: " .. #uploads)
T.check(uploads[1].path == MD_PATH, "first file = book md")
T.check(InfoMessage.last_text == "Uploading 2 files to the cloud…",
    "progress window: " .. tostring(InfoMessage.last_text))
T.check(#UIManager.shown == 2
        and UIManager.shown[#UIManager.shown].text == InfoMessage.last_text,
    "export toast + upload progress during the upload phase")
UIManager:runPending()
T.check(#uploads == 2, "uploaded md and index: " .. #uploads)
T.check(uploads[2].path == INDEX_PATH, "second file = index")
T.check(uploads[1].url == "/Bookshelf/Kindle" and uploads[2].url == "/Bookshelf/Kindle",
    "Koofr folder url")
T.check(attempt_count[MD_PATH] == 1 and attempt_count[INDEX_PATH] == 1,
    "one attempt per file in normal conditions")
T.check(T.contains(Notification.last_text or "", "Cloud: 2 files uploaded"),
    "upload notification: " .. tostring(Notification.last_text))
local final = UIManager.shown[#UIManager.shown]
T.check(final and final.__widget == "Notification"
        and T.contains(final.text or "", "Cloud: 2 files uploaded"),
    "the upload result is the last notification: "
        .. tostring(final and final.text))

-- upload disabled
uploadSetup()
store.tomedown.upload = false
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 0, "no upload with upload=false")
T.check(Notification.last_text == "1 files exported locally",
    "export-only notification: " .. tostring(Notification.last_text))

-- explicit remote folder
uploadSetup()
store.tomedown.remote_folder = "/Cartella mia"
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 2 and uploads[1].url == "/Cartella mia",
    "upload into the chosen folder: " .. tostring(uploads[1] and uploads[1].url))

-- server without "url" but with "address" (like AnnotationSync's)
store = {}
store.tomedown = { upload = true }
store.annotation_sync = {
    sync_server = { name = "Sync", type = "webdav", address = "https://app.koofr.net/dav/Koofr/Bookshelf" },
}
resetUpload()
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 2, "upload with an address-only server: " .. #uploads)
T.check(uploads[1] and uploads[1].url == "https://app.koofr.net/dav/Koofr/Bookshelf",
    "address used when url is missing: " .. tostring(uploads[1] and uploads[1].url))

-- ------------------------------------------------------- 8. backoff

-- transient failure (500) on the first attempt, then ok
uploadSetup()
upload_script[MD_PATH] = { 500, 200 }
plugin:runExport({ FILE }, {})
T.check(#uploads == 1, "first failed attempt recorded: " .. #uploads)
T.check(sameList(positives(), { 2 }),
    "retry delay scheduled at 2s: " .. listStr(positives()))
T.check(UIManager:pendingCount() == 1, "one retry queued")
UIManager:runPending()
T.check(attempt_count[MD_PATH] == 2, "md retried once: " .. attempt_count[MD_PATH])
T.check(attempt_count[INDEX_PATH] == 1, "index untouched by the md failure")
T.check(sameList(positives(), { 2 }), "backoff iniziale 2s, ottenuto " .. listStr(positives()))
T.check(T.contains(Notification.last_text or "", "Cloud: 2 files uploaded"),
    "full recovery: " .. tostring(Notification.last_text))
local up = store.tomedown.last_upload
T.check(up ~= nil and up.at ~= nil and up.uploaded == 2 and up.errors == 0,
    "uploadPaths records last_upload: " .. tostring(up and up.uploaded))
local logged = table.concat(logger.history, "\n")
T.check(T.contains(logged, "tomedown: upload start: 2 files"),
    "upload start logged to crash.log")
T.check(T.contains(logged, "tomedown: upload done: ok=2 errors=0"),
    "upload result logged to crash.log")
T.check(T.contains(table.concat(logger.history, "\n"), "retrying in"),
    "retry logged")

-- permanent failure: 3 attempts and it gives up
uploadSetup()
upload_script[MD_PATH] = { 500, 500, 500, 500 }
upload_script[INDEX_PATH] = { 500, 500, 500, 500 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 6, "3 attempts for each of the 2 files: " .. #uploads)
T.check(attempt_count[MD_PATH] == 3 and attempt_count[INDEX_PATH] == 3,
    "maximum 3 attempts per file")
T.check(sameList(positives(), { 2, 4, 2, 4 }),
    "backoff 2s/4s for every file, got " .. listStr(positives()))
T.check(Notification.last_text == "1 files exported locally",
    "the export is reported on its own: " .. tostring(Notification.last_text))
local err_widget = UIManager.shown[#UIManager.shown]
T.check(err_widget and err_widget.__widget == "InfoMessage", "error window shown")
T.check(err_widget and T.contains(err_widget.text, "Cloud: 0 uploaded, 2 errors"),
    "upload failures in their own window: " .. tostring(err_widget and err_widget.text))

-- 4xx (missing folder): no retry
uploadSetup()
upload_script[MD_PATH] = { 404 }
upload_script[INDEX_PATH] = { 404 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 2, "404: one attempt per file only: " .. #uploads)
T.check(#positives() == 0, "no delay on 4xx errors: " .. listStr(positives()))
err_widget = UIManager.shown[#UIManager.shown]
T.check(err_widget and T.contains(err_widget.text, "Cloud: 0 uploaded, 2 errors"),
    "404 reported as a definitive failure")

-- non-numeric network error: retried
uploadSetup()
upload_script[MD_PATH] = function(n)
    if n < 3 then
        return "connection reset"
    end
    return 200
end
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(attempt_count[MD_PATH] == 3, "network error retried: " .. tostring(attempt_count[MD_PATH]))
T.check(sameList(positives(), { 2, 4 }),
    "backoff without a numeric code too: " .. listStr(positives()))
T.check(T.contains(Notification.last_text or "", "Cloud: 2 files uploaded"),
    "recovery after network errors: " .. tostring(Notification.last_text))

-- 429 (too many requests): transient
uploadSetup()
upload_script[MD_PATH] = { 429, 200 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(attempt_count[MD_PATH] == 2, "429 retried: " .. tostring(attempt_count[MD_PATH]))
T.check(sameList(positives(), { 2 }), "backoff on 429: " .. listStr(positives()))

-- 423 (WebDAV Locked, e.g. after a timed-out PUT): transient
uploadSetup()
upload_script[MD_PATH] = { 423, 200 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(attempt_count[MD_PATH] == 2, "423 retried: " .. tostring(attempt_count[MD_PATH]))
T.check(sameList(positives(), { 2 }), "backoff on 423: " .. listStr(positives()))

-- success code outside the 2xx range
uploadSetup()
upload_script[INDEX_PATH] = { 301, 301, 301, 301 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(attempt_count[INDEX_PATH] == 1, "301 is not a success, but not transient either: "
    .. tostring(attempt_count[INDEX_PATH]))
T.check(#positives() == 0, "no delay on 301: " .. listStr(positives()))

-- ------------------------------------------------- 9. Upload everything

uploadSetup()
store.tomedown.upload = false
cleanDir()
plugin:runExport({ FILE }, {})
T.check(#uploads == 0, "first phase: export only")
T.check(T.fileExists(MD_PATH) and T.fileExists(INDEX_PATH), "local files present")

-- a leftover cover rides along with "Upload everything"
os.execute('mkdir -p "' .. DIR .. '/covers" && printf x > "' .. DIR .. '/covers/copertina.jpg"')

resetUpload()
store.tomedown.upload = true
plugin:reuploadAll(nil)
UIManager:runPending()
T.check(#uploads == 3, "md files plus the leftover cover re-uploaded: " .. #uploads)
T.check(uploads[1].path == INDEX_PATH, "ordered: index first")
T.check(uploads[2].path == MD_PATH, "ordered: book md second")
T.check(uploads[3].path == DIR .. "/covers/copertina.jpg", "ordered: cover last")
T.check(uploads[1].url == "/Bookshelf/Kindle"
        and uploads[3].url == "/Bookshelf/Kindle/covers",
    "reupload keeps root files and covers apart: "
        .. tostring(uploads[3] and uploads[3].url))
T.check(#created_folders == 1 and created_folders[1].name == "covers",
    "reupload creates the remote covers folder too")
T.check(Notification.last_text == "Cloud: 3 files uploaded",
    "reload notification: " .. tostring(Notification.last_text))
T.check(T.fileExists(DIR .. "/covers/copertina.jpg"),
    "covers option off: the uploaded cover stays local")
T.rmrf(DIR .. "/covers")

store = {}
resetUpload()
plugin:reuploadAll(nil)
T.check(T.contains(InfoMessage.last_text or "", "Choose a cloud server"),
    "without server: " .. tostring(InfoMessage.last_text))

-- empty local folder
store = {}
store.tomedown = { server = SERVER, upload = true }
resetUpload()
cleanDir()
plugin:reuploadAll(nil)
UIManager:runPending()
T.check(#uploads == 0, "no file to re-upload")
T.check(Notification.last_text == "Nothing to upload, export something first.",
    "empty folder notification: " .. tostring(Notification.last_text))

-- ------------------------------------ 10. the cover support is wired in

local render_src = T.readFile(T.plugin .. "/tomedown_render.lua")
T.check(render_src and render_src:find("coverImg", 1, true),
    "render embeds the cover")
local cover_src = T.readFile(T.plugin .. "/tomedown_cover.lua")
T.check(cover_src ~= nil, "tomedown_cover.lua exists")
local export_src = T.readFile(T.plugin .. "/tomedown_export.lua")
T.check(export_src and export_src:find("tomedown_cover", 1, true),
    "tomedown_export.lua requires the cover module")

-- --------------------------------------- 11. first-run import prompt

local hist = readhistory.hist
local nbooks = #plugin:listBookFiles()
T.check(nbooks == 3, "history books for the prompt: " .. nbooks)

store.tomedown.upload = false
store.tomedown.exports = nil
store.tomedown.import_prompt_done = nil
ConfirmBox.last = nil

-- fresh install: first menu build offers the import
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last ~= nil, "first-run prompt shown")
T.check(ConfirmBox.last and T.contains(ConfirmBox.last.text or "",
    "Found " .. nbooks .. " books in your KOReader reading history"),
    "prompt counts the history: " .. tostring(ConfirmBox.last and ConfirmBox.last.text))
T.check(ConfirmBox.last.ok_text == "Export", "ok button")
T.check(ConfirmBox.last.cancel_text == "Not now", "cancel button")

-- "Not now": nothing exported, never asked again
ConfirmBox.last.cancel_callback()
T.check(store.tomedown.exports == nil, "cancel exports nothing")
T.check(store.tomedown.import_prompt_done == true, "cancel sets the flag")
ConfirmBox.last = nil
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last == nil, "prompt not repeated after cancel")

-- "Export": writes every book of the history in one tap
store.tomedown.import_prompt_done = nil
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last ~= nil, "prompt returns while still unanswered")
ConfirmBox.last.ok_callback()
UIManager:runPending()
T.check(store.tomedown.exports ~= nil
    and store.tomedown.exports[FILE] ~= nil
    and store.tomedown.exports[FILE2] ~= nil
    and store.tomedown.exports[FILE3] ~= nil,
    "all history books exported")
T.check(T.contains(Notification.last_text or "", nbooks .. " files exported"),
    "export notification: " .. tostring(Notification.last_text))
T.check(store.tomedown.import_prompt_done == true, "flag set after export")
T.check(T.fileExists(MD_PATH), "book md written by the prompt")
ConfirmBox.last = nil
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last == nil, "prompt gone once exported")

-- flag lost but the library is already exported: still no prompt
store.tomedown.import_prompt_done = nil
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last == nil, "no prompt for an already exported library")

-- empty history: nothing to offer
store.tomedown.import_prompt_done = nil
store.tomedown.exports = nil
readhistory.hist = {}
ConfirmBox.last = nil
plugin:addToMainMenu({})
UIManager:runPending()
T.check(ConfirmBox.last == nil, "no prompt without history")
readhistory.hist = hist
store.tomedown.import_prompt_done = nil

-- ------------------------------------- 12. auto-export and pending uploads

NetworkMgr.connected = true

-- toggle off (default): the close does nothing at all
uploadSetup()
ui.document = { file = FILE }
plugin:onCloseDocument()
T.check(UIManager:pendingCount() == 0, "toggle off: close schedules nothing")
T.check(#uploads == 0 and Notification.last_text == nil,
    "toggle off: nothing exported or notified")
ui.document = nil

-- toggle on: the close exports after 1s and uploads right away
behaviour[1].callback()
T.check(behaviour[1].checked_func() == true, "auto-export toggled on")
uploadSetup()
behaviour[1].callback() -- uploadSetup wiped the setting
ui.document = { file = FILE }
plugin:onCloseDocument()
T.check(UIManager:pendingCount() == 1, "toggle on: close schedules the export")
T.check(UIManager.delay_log[1] == 1, "export runs 1s after the close: "
    .. tostring(UIManager.delay_log[1]))
UIManager:runPending()
T.check(#uploads == 2, "online close: book and index uploaded: " .. #uploads)
T.check(T.contains(Notification.last_text or "", "Cloud: 2 files uploaded"),
    "online close notification: " .. tostring(Notification.last_text))
T.check(#Notification.log == 2,
    "online close: two separate notifications: " .. #Notification.log)
T.check(Notification.log[1] ~= nil
        and Notification.log[1]:find("1 files exported", 1, true) ~= nil
        and Notification.log[1]:find("Cloud", 1, true) == nil,
    "online close: the export never waits for the cloud: "
        .. tostring(Notification.log[1]))
T.check(Notification.log[2] ~= nil
        and Notification.log[2]:find("Cloud: 2 files uploaded", 1, true) ~= nil,
    "online close: the upload reported after: " .. tostring(Notification.log[2]))
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "online close: nothing left pending")
ui.document = nil

-- without the cloud at all: one notification, right after the export
uploadSetup()
store.tomedown.upload = false
behaviour[1].callback() -- uploadSetup wiped the auto-export setting too
ui.document = { file = FILE }
plugin:onCloseDocument()
UIManager:runPending()
T.check(#uploads == 0, "cloud off: no upload attempted")
T.check(#Notification.log == 1, "cloud off: one notification: " .. #Notification.log)
T.check(Notification.log[1] ~= nil
        and Notification.log[1]:find("1 files exported", 1, true) ~= nil,
    "cloud off: the export result on its own: " .. tostring(Notification.log[1]))
ui.document = nil

-- same book, no new highlights: no message, no upload
resetUpload()
plugin:onCloseDocument()
UIManager:runPending()
T.check(Notification.last_text == nil, "unchanged book: no notification")
T.check(#uploads == 0, "unchanged book: no upload")
ui.document = nil

-- offline close: exported locally, queued, the network is not touched
uploadSetup()
behaviour[1].callback()
NetworkMgr.connected = false
ui.document = { file = FILE }
plugin:onCloseDocument()
UIManager:runPending()
T.check(#uploads == 0, "offline close: no upload attempted")
T.check(store.tomedown.pending_uploads[MD_PATH] == true
    and store.tomedown.pending_uploads[INDEX_PATH] == true,
    "offline close: book and index pending")
T.check(T.contains(Notification.last_text or "", "upload when online"),
    "offline close notification: " .. tostring(Notification.last_text))
ui.document = nil

-- the connection comes back: only the pending files go up
NetworkMgr.connected = true
plugin:onNetworkConnected()
T.check(UIManager:pendingCount() == 1, "reconnect schedules the flush")
T.check(UIManager.delay_log[#UIManager.delay_log] == 1,
    "flush runs 1s after the connection")
UIManager:runPending()
T.check(#uploads == 2, "reconnect: pending files uploaded: " .. #uploads)
T.check(T.contains(Notification.last_text or "", "Cloud: 2 files uploaded"),
    "reconnect notification: " .. tostring(Notification.last_text))
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "reconnect: pending list cleared")
T.check(T.contains(table.concat(logger.history, "\n"),
        "tomedown: flushing 2 pending uploads"),
    "flush logged to crash.log")

-- reconnect with nothing to do: no flush at all
plugin:onNetworkConnected()
T.check(UIManager:pendingCount() == 0, "reconnect without pending: nothing scheduled")

-- a failed upload stays pending, the next connection retries it
uploadSetup()
upload_script[MD_PATH] = { 500, 500, 500, 500 }
upload_script[INDEX_PATH] = { 500, 500, 500, 500 }
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(store.tomedown.pending_uploads[MD_PATH] == true,
    "failed upload stays pending (book)")
T.check(store.tomedown.pending_uploads[INDEX_PATH] == true,
    "failed upload stays pending (index)")
resetUpload()
plugin:onNetworkConnected()
UIManager:runPending()
T.check(#uploads == 2, "retry after reconnect: uploaded once each: " .. #uploads)
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "retry clears the pending list")

-- suspend: local only and totally silent, even with the network up
uploadSetup()
behaviour[1].callback()
ui.document = { file = FILE }
plugin:onSuspend()
T.check(UIManager:pendingCount() == 0, "suspend schedules nothing")
T.check(#uploads == 0, "suspend does not upload")
T.check(Notification.last_text == nil and #UIManager.shown == 0,
    "suspend export is silent")
T.check(store.tomedown.pending_uploads[MD_PATH] == true,
    "suspend export queued for the next connection")
ui.document = nil

-- toggle off again: suspend does not fire
uploadSetup()
ui.document = { file = FILE }
plugin:onSuspend()
T.check(#uploads == 0 and Notification.last_text == nil
    and store.tomedown.pending_uploads == nil, "toggle off: suspend does nothing")
ui.document = nil

-- wake up with pending uploads and the network already on
uploadSetup()
store.tomedown.pending_uploads = { [MD_PATH] = true }
plugin:onResume()
T.check(UIManager:pendingCount() == 1, "resume schedules the pending flush")
UIManager:runPending()
T.check(#uploads == 1, "resume flush uploads the pending file: " .. #uploads)
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "resume flush clears pending")

-- pending file deleted locally: dropped, nothing to upload
uploadSetup()
store.tomedown.pending_uploads = { [DIR .. "/ghost.md"] = true }
plugin:flushPendingUploads()
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "missing file dropped from pending")
T.check(#uploads == 0, "no upload for missing files")

-- the plugin sits in the UI event chain exactly once (events must
-- reach it once, not twice)
local in_chain = 0
for __, child in ipairs(ui) do
    if child == plugin then
        in_chain = in_chain + 1
    end
end
T.check(in_chain == 1, "plugin in the UI event chain exactly once: " .. in_chain)

-- --------------------------------------- 13. upload default and migration

store.tomedown = { exports = { ["/x.md"] = "h" } }
plugin:migrateDefaults()
T.check(store.tomedown.upload == true,
    "install that already exported keeps upload on")
T.check(store.tomedown.index_layout == "tags_below",
    "existing installs move to the default index layout")
T.check(store.tomedown.index_dirty == true,
    "and ask for a one-time index rebuild")

store.tomedown = { exports = { ["/x.md"] = "h" }, upload = false }
plugin:migrateDefaults()
T.check(store.tomedown.upload == false, "explicit upload off is respected")
T.check(store.tomedown.index_layout == "tags_below"
        and store.tomedown.index_dirty == true,
    "the index rebuild happens even when upload is off")

store.tomedown = { exports = { ["/x.md"] = "h" }, upload = false,
    index_layout = "tags_column" }
plugin:migrateDefaults()
T.check(store.tomedown.index_layout == "tags_column"
        and store.tomedown.index_dirty == nil,
    "an explicit index layout is never overwritten")

store.tomedown = { server = SERVER }
plugin:migrateDefaults()
T.check(store.tomedown.upload == nil, "fresh install starts with upload off")
T.check(store.tomedown.index_layout == nil,
    "fresh install keeps no layout until the first export")

-- ------------------------------- 14. covers, callout, special (v0.8.0)

local BookInfo = require("apps/filemanager/filemanagerbookinfo")
local Cover = require("tomedown_cover")
local Device = require("device")
local CanvasContext = require("document/canvascontext")
local saved_screen_flag = Device.hasColorScreen

-- a fake BlitBuffer like the stubs': getWidth/getHeight/free plus a
-- writeToFile that leaves the parameters it received in the file
local function fakeBB(w, h)
    return {
        getWidth = function() return w end,
        getHeight = function() return h end,
        free = function() end,
        writeToFile = function(_, path, format, quality)
            local f = io.open(path, "wb")
            if not f then
                return false
            end
            f:write(string.format("JPG:%dx%d:%s:%d",
                w, h, tostring(format), tonumber(quality) or 0))
            f:close()
            return true
        end,
    }
end

local COVER_PATH = DIR .. "/covers/" .. BASE .. ".jpg"
local COVER_REL = "covers/" .. BASE .. ".jpg"

NetworkMgr.connected = true

-- the two new checkboxes flip their setting and invalidate the hashes
-- (covers/callout are not part of hashBook: without the invalidation
-- the already exported books would never be rewritten)
uploadSetup()
plugin:runExport({ FILE }, {})
T.check(store.tomedown.exports[FILE].hash ~= nil, "hash stored by the export")
settings[3].sub_item_table[16].sub_item_table[2].callback()
T.check(store.tomedown.covers == true, "covers toggled on")
T.check(store.tomedown.exports[FILE].hash == nil,
    "the covers toggle invalidates the stored hash")
settings[3].sub_item_table[16].sub_item_table[2].callback()
T.check(store.tomedown.covers == false, "covers toggled off again")
plugin:runExport({ FILE }, {})
T.check(store.tomedown.exports[FILE].hash ~= nil, "hash back after the export")
highlights[7].callback()
T.check(store.tomedown.callout == true, "callout toggled on")
T.check(store.tomedown.exports[FILE].hash == nil,
    "the callout toggle invalidates the stored hash too")
highlights[7].callback()

-- the same for the two rows the Highlights group took over: neither
-- special_marker nor block_ids is part of hashBook, so choosing one has
-- to wipe the stored hashes or the book would never be rewritten
plugin:runExport({ FILE }, {})
T.check(store.tomedown.exports[FILE].hash ~= nil, "hash back before the next flip")
highlights[6].callback()
T.check(store.tomedown.block_ids == true, "block ids toggled on")
T.check(store.tomedown.exports[FILE].hash == nil,
    "the block ids toggle invalidates the stored hash too")
highlights[6].callback()
plugin:runExport({ FILE }, {})
T.check(store.tomedown.exports[FILE].hash ~= nil, "hash back once again")
marker_items[6].callback()
T.check(store.tomedown.special_marker == "bold",
    "the bold marker sticks")
T.check(store.tomedown.exports[FILE].hash == nil,
    "the special marker choice invalidates the stored hash too")
marker_items[1].callback()
T.check(store.tomedown.special_marker == "callout",
    "back to the default callout marker")
T.check(highlights[1].text_func() == "Special highlight style: Callout ([!highlight])",
    "the row label follows the choice: " .. highlights[1].text_func())

-- extraction: capped to the 800x1200 box, quality 50, colours kept
uploadSetup()
store.tomedown.covers = true
BookInfo.cover_bb = fakeBB(1600, 2400)
cleanDir()
plugin:runExport({ FILE }, {})
local md_content = T.readFile(MD_PATH)
T.check(T.fileExists(COVER_PATH), "cover extracted next to the md files")
T.check(T.readFile(COVER_PATH) == "JPG:800x1200:jpg:50",
    "scaled into the box at quality 50: " .. tostring(T.readFile(COVER_PATH)))
T.check(T.contains(md_content or "", 'cover: "' .. COVER_REL .. '"'),
    "frontmatter carries the cover")
T.check(T.contains(md_content or "", '<img src="' .. COVER_REL .. '"'),
    "the body embeds the cover")
T.check(T.contains(md_content or "", '<p align="center"><img src="' .. COVER_REL .. '"'),
    "the body embeds the cover centered")
local index_content = T.readFile(INDEX_PATH)
T.check(T.contains(index_content or "", COVER_REL), "the index row shows the cover")
T.check(T.contains(index_content or "", "width:90px;height:120px"),
    "the index cover is sized 90x120")
T.check((index_content or ""):match(
    "%*%*%d+ books?%*%* · %*%*%d+ highlights?%*%*") ~= nil,
    "the exported index carries the stats line")

-- extraction always forces colour rendering on, and puts the flags
-- back right after the call
T.check(BookInfo.cover_seen and BookInfo.cover_seen.color_screen == true,
    "colour forced on the screen flag while extracting: "
        .. tostring(BookInfo.cover_seen and BookInfo.cover_seen.color_screen))
T.check(BookInfo.cover_seen and BookInfo.cover_seen.canvas_color == true,
    "colour forced on the canvas flag while extracting: "
        .. tostring(BookInfo.cover_seen and BookInfo.cover_seen.canvas_color))
T.check(Device.hasColorScreen == saved_screen_flag,
    "the screen flag is restored once the cover is written")
T.check(CanvasContext.is_color_rendering_enabled == false,
    "the canvas flag is restored once the cover is written")

-- a failed extraction restores the flags too
BookInfo.cover_bb = nil
T.check(Cover.extract(nil, FILE, DIR .. "/covers/no-cover-here.jpg") == false,
    "extraction fails when the book has no cover image")
T.check(Device.hasColorScreen == saved_screen_flag,
    "the screen flag is restored after a failed extraction")
T.check(CanvasContext.is_color_rendering_enabled == false,
    "the canvas flag is restored after a failed extraction")
BookInfo.cover_bb = fakeBB(1600, 2400)

-- upload succeeds: the vault copy is the master one, the cover is
-- dropped from the device while the md files stay local
resetUpload()
cleanDir()
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 3, "book, index and cover uploaded: " .. #uploads)
local cover_up, root_url = nil, true
for __, u in ipairs(uploads) do
    if u.path == COVER_PATH then
        cover_up = u
    elseif u.url ~= "/Bookshelf/Kindle" then
        root_url = false
    end
end
T.check(cover_up and cover_up.url == "/Bookshelf/Kindle/covers",
    "the cover joins the remote covers folder: "
        .. tostring(cover_up and cover_up.url))
T.check(root_url, "md and index stay in the remote root")
T.check(#created_folders == 1 and created_folders[1].url == "/Bookshelf/Kindle"
        and created_folders[1].name == "covers",
    "the remote covers folder is created once: " .. #created_folders)
T.check(not T.fileExists(COVER_PATH), "the uploaded cover is removed")
T.check(T.fileExists(MD_PATH), "the md files stay local")
T.check(next(store.tomedown.pending_uploads or {}) == nil, "nothing pending")

-- a server that refuses the folder creation does not block the upload
local realCreateFolder = provider.createFolder
provider.createFolder = function() error("MKCOL refused") end
resetUpload()
cleanDir()
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 3, "upload proceeds when createFolder throws: " .. #uploads)
provider.createFolder = realCreateFolder

-- offline: the cover is queued with everything else and goes up at the
-- next connection
resetUpload()
cleanDir()
NetworkMgr.connected = false
plugin:runExport({ FILE }, {})
T.check(#uploads == 0, "offline: nothing uploaded")
T.check(store.tomedown.pending_uploads[COVER_PATH] == true, "cover queued offline")
T.check(T.fileExists(COVER_PATH), "cover kept while offline")
NetworkMgr.connected = true
plugin:onNetworkConnected()
UIManager:runPending()
T.check(#uploads == 3, "the flush uploads the cover too: " .. #uploads)
T.check(not T.fileExists(COVER_PATH), "the flushed cover is removed too")

-- the index backfills a cover that is missing while the option is on
local entries, new_covers = plugin:buildIndexEntries(DIR, store.tomedown.exports)
T.check(entries[1] and entries[1].cover == COVER_REL,
    "the entry got the backfilled cover")
T.check(#new_covers == 1 and new_covers[1] == COVER_PATH,
    "the backfilled cover is listed for the upload")

-- --------------------------------- custom covers folder (v1.4.1)
do
    local shared = require("tomedown_shared")
    -- sanitization
    T.check(shared.sanitizeCoversFolder("covers") == "covers", "sanitize default covers")
    T.check(shared.sanitizeCoversFolder("_covers") == "_covers", "sanitize _covers")
    T.check(shared.sanitizeCoversFolder("Topolino") == "Topolino", "sanitize Topolino")
    T.check(shared.sanitizeCoversFolder("Topo-Lino") == "Topo-Lino", "sanitize Topo-Lino")
    T.check(shared.sanitizeCoversFolder("  _assets/  ") == "_assets", "sanitize whitespace and trailing slash")
    T.check(shared.sanitizeCoversFolder("///") == "covers", "sanitize slashes only falls back to covers")
    T.check(shared.sanitizeCoversFolder("") == "covers", "sanitize empty falls back to covers")
    T.check(shared.sanitizeCoversFolder("..") == "covers", "sanitize .. falls back to covers")
    T.check(shared.sanitizeCoversFolder(nil) == "covers", "sanitize nil falls back to covers")

    -- export with custom covers folder
    uploadSetup()
    cleanDir()
    shared.setCoversFolder("_covers")
    plugin:invalidateExportHashes()
    T.check(shared.getCoversFolder() == "_covers", "getCoversFolder returns custom folder")
    T.check(store.tomedown.covers_folder == "_covers", "store holds custom covers_folder")

    BookInfo.cover_bb = fakeBB(1600, 2400)
    store.tomedown.covers = true
    plugin:runExport({ FILE }, {})
    local custom_cover_path = DIR .. "/_covers/" .. BASE .. ".jpg"
    local custom_cover_rel = "_covers/" .. BASE .. ".jpg"
    T.check(T.fileExists(custom_cover_path), "cover extracted into custom _covers/ directory")
    UIManager:runPending()
    local custom_md = T.readFile(MD_PATH)
    T.check(T.contains(custom_md or "", 'cover: "' .. custom_cover_rel .. '"'),
        "frontmatter carries custom _covers path")
    T.check(T.contains(custom_md or "", '<img src="' .. custom_cover_rel .. '"'),
        "body carries custom _covers path")
    local custom_idx = T.readFile(INDEX_PATH)
    T.check(T.contains(custom_idx or "", custom_cover_rel),
        "index carries custom _covers path")

    -- remote upload targets custom covers folder
    local custom_cover_up = nil
    for __, u in ipairs(uploads) do
        if u.path == custom_cover_path then
            custom_cover_up = u
        end
    end
    T.check(custom_cover_up and custom_cover_up.url == "/Bookshelf/Kindle/_covers",
        "remote upload targets /Bookshelf/Kindle/_covers")
    T.check(not T.fileExists(custom_cover_path),
        "custom uploaded cover deleted from device")

    -- folder migration test
    local Cover = require("tomedown_cover")
    os.execute('mkdir -p "' .. DIR .. '/covers" && printf test > "' .. DIR .. '/covers/old.jpg"')
    T.check(T.fileExists(DIR .. "/covers/old.jpg"), "old cover created in covers/")
    shared.setCoversFolder("_covers")
    Cover.migrateFolder(DIR, "covers", "_covers")
    T.check(not T.fileExists(DIR .. "/covers"), "old covers/ folder removed")
    T.check(T.fileExists(DIR .. "/_covers/old.jpg"), "cover migrated to _covers/old.jpg")

    -- reset to default
    shared.setCoversFolder("covers")
    T.check(shared.getCoversFolder() == "covers", "getCoversFolder back to default")
    T.check(store.tomedown.covers_folder == nil, "store clears default setting key")
end

-- the callout option rewrites every highlight of the book
resetUpload()
store.tomedown.callout = true
plugin:runExport({ FILE }, {})
local callout_md = T.readFile(MD_PATH) or ""
local expected = tonumber(callout_md:match("highlights: (%d+)")) or 0
local n_callouts = select(2, callout_md:gsub("%[!highlight%]", ""))
T.check(expected > 0 and n_callouts == expected,
    "every highlight becomes a callout: " .. n_callouts .. "/" .. expected)
store.tomedown.callout = false

-- Special Highlight: registered when the reader is ready. The button
-- sorts right under KOReader's Highlight button (the menu is ordered
-- alphabetically by key), creates+marks on a fresh selection, toggles on
-- an existing highlight with a dynamic label, and gets a twin row
-- appended at the bottom of the compact edit menu through the
-- showHighlightDialog hook. The mark lives on the annotation itself.
local fake_highlight = {
    dialogs = {},
    ui = ui,
    onClose = function() end,
}
function fake_highlight:addToHighlightDialog(idx, fn)
    self.dialogs[idx] = fn
end
-- like ReaderHighlight:saveHighlight — a new annotation is appended and
-- its index handed back to the callback (color prompt aside)
function fake_highlight:showHighlightPrompt(caller_callback)
    table.insert(ui.annotation.annotations, {
        drawer = "underline", text = "Seconda frase.", pageno = 11,
        datetime = "2026-09-03 10:00:00",
    })
    caller_callback(#ui.annotation.annotations)
end
ui.highlight = fake_highlight
ui.annotation = { annotations = {
    { drawer = "underline", text = "Prima frase.", pageno = 10,
        datetime = "2026-09-02 10:00:00" },
} }
local saved_annotations
ui.doc_settings = {
    saveSetting = function(_, key, value)
        if key == "annotations" then
            saved_annotations = value
        end
    end,
}
plugin:onReaderReady()
local special_key = "03b_special"
local special_fn = fake_highlight.dialogs[special_key]
T.check(special_fn ~= nil, "the button is registered on ReaderReady")
T.check(special_key > "03_copy" and special_key < "04_add_note",
    "the key sorts between Copy and Add note, i.e. right under Highlight: "
        .. special_key)
local plain_button = special_fn(fake_highlight, 1)
T.check(plain_button.show_in_highlight_dialog_func == nil,
    "no visibility filter: the button is always in the menu")
T.check(plain_button.text == "Special Highlight", "plain label when not marked")
plain_button.callback()
T.check(ui.annotation.annotations[1].tomedown_special == true, "marked")
T.check(saved_annotations == ui.annotation.annotations,
    "the mark is written back to the doc settings")
T.check(Notification.last_text == "Highlight marked as special",
    "mark notification: " .. tostring(Notification.last_text))
local marked_button = special_fn(fake_highlight, 1)
T.check(marked_button.text == "Remove Special Highlight",
    "dynamic label once marked: " .. tostring(marked_button.text))
marked_button.callback()
T.check(ui.annotation.annotations[1].tomedown_special == nil, "unmarked again")
T.check(Notification.last_text == "Special mark removed",
    "unmark notification: " .. tostring(Notification.last_text))

-- on a fresh text selection the button creates the highlight first
local fresh_button = special_fn(fake_highlight, nil)
T.check(fresh_button.text == "Special Highlight", "fresh label is plain")
fresh_button.callback()
T.check(#ui.annotation.annotations == 2, "the highlight was created")
T.check(ui.annotation.annotations[2].tomedown_special == true,
    "the created highlight is marked as special")
T.check(Notification.last_text == "Highlight marked as special",
    "creation notification: " .. tostring(Notification.last_text))
table.remove(ui.annotation.annotations, 2)

-- the compact edit menu (tap on an existing highlight): the hook appends
-- a dynamic-label row after the arrows, and wraps showHighlightDialog
-- exactly once even when the reader is reopened
plugin:onReaderReady()
local ReaderHighlight = require("apps/reader/modules/readerhighlight")
local fake_reader = { ui = ui }
ReaderHighlight.showHighlightDialog(fake_reader, 1)
local edit_opts = require("ui/widget/buttondialog").last_opts
T.check(edit_opts ~= nil and edit_opts.name == "edit_highlight_dialog",
    "the compact edit menu was built")
T.check(edit_opts ~= nil and #edit_opts.buttons == 3,
    "our row appended at the bottom, after the arrows: "
        .. tostring(edit_opts and #edit_opts.buttons))
local edit_button = edit_opts.buttons[3][1]
T.check(edit_button.text == "Special Highlight",
    "plain label on an unmarked highlight")
edit_button.callback()
T.check(ui.annotation.annotations[1].tomedown_special == true,
    "one tap in the edit menu marks it")
T.check(Notification.last_text == "Highlight marked as special",
    "edit menu mark notification: " .. tostring(Notification.last_text))
-- reopen: the label tells what the next tap will do, row not duplicated
ReaderHighlight.showHighlightDialog(fake_reader, 1)
edit_opts = require("ui/widget/buttondialog").last_opts
T.check(#edit_opts.buttons == 3, "still a single row on re-open")
T.check(edit_opts.buttons[3][1].text == "Remove Special Highlight",
    "dynamic label once marked: " .. tostring(edit_opts.buttons[3][1].text))
edit_opts.buttons[3][1].callback()
T.check(ui.annotation.annotations[1].tomedown_special == nil,
    "one tap unmarks it")
T.check(Notification.last_text == "Special mark removed",
    "edit menu unmark notification: " .. tostring(Notification.last_text))

-- and the mark reaches the markdown as a callout
ui.annotation.annotations[1].tomedown_special = true
ui.document = { file = FILE }
store.tomedown.upload = false
cleanDir()
plugin:runExport({ FILE }, {})
local special_md = T.readFile(MD_PATH) or ""
T.check(T.contains(special_md, "> [!highlight]\n> Prima frase."),
    "the special highlight is rendered as a callout")
ui.document = nil
ui.annotation = nil
ui.highlight = nil
ui.doc_settings = nil
BookInfo.cover_bb = nil

-- ------------------------------- 15. preserve manual edits (v1.0)

-- The book file names are needed again by the sections under this
-- block, while everything the block declares should not outlive it:
-- one script, one function, and Lua caps those at 200 variables,
-- which Lua 5.4 (what CI runs) enforces.
local MD_NAME, INDEX_NAME = BASE .. ".md", "00 - Index.md"
do
    store.tomedown.upload = false
    -- with preserve off (the default, and every export so far) the file
    -- on disk is plain markdown: no heading, no marker, nothing the next
    -- run could not replace wholesale
    T.check(not T.contains(special_md, "## My notes...")
            and not T.contains(special_md, "tomedown:begin"),
        "preserve off: no heading and no marker in the plain export")
    T.check(not T.contains(special_md, "Write your thoughts"),
        "preserve off: no invitation either")
    -- preserve is opt-in since 1.0: switch it on the way a reader would
    behaviour[2].callback()
    T.check(behaviour[2].checked_func() == true, "preserve switched on for this section")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local clean_md = T.readFile(MD_PATH)
    T.check(clean_md ~= nil and T.contains(clean_md, "<!-- tomedown:begin body"),
        "baseline export with the region markers before the edit: "
            .. tostring(clean_md ~= nil))
    T.check(clean_md ~= nil
            and T.contains(clean_md, "## My notes... <!-- tomedown:notes -->"),
        "baseline export opens the zone with the default heading")
    T.check(clean_md ~= nil
            and clean_md:find("## My notes... <!-- tomedown:notes -->\n\n\n"
                .. "<!-- tomedown:begin body", 1, true) ~= nil,
        "the zone opens with the heading and two blank lines of room")
    T.check(clean_md ~= nil
            and not T.contains(clean_md,
                "Write your thoughts, your emotions, your questions."),
        "preserve on seeds the room, never the invitation")

    -- the reader writes a line inside the generated body region
    local user_line = "Riga scritta a mano in Obsidian.\n"
    local edited_md = (clean_md or ""):gsub(
        "(<!%-%- tomedown:begin body[^\n]*%-%->\n)", "%1" .. user_line)
    local edit_file = io.open(MD_PATH, "wb")
    edit_file:write(edited_md)
    edit_file:close()

    -- a new annotation changes the render: the block is rebuilt and the
    -- previous file is kept whole, as .bak
    BookList.registry[FILE].annotations = modernAnnotations()
    table.insert(BookList.registry[FILE].annotations, {
        drawer = "underline", text = "Aggiunta in seguito.", pageno = 12,
        datetime = "2026-09-04 10:00:00",
    })
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local rebuilt_md = T.readFile(MD_PATH)
    T.check(rebuilt_md ~= nil and not T.contains(rebuilt_md, user_line),
        "the rebuilt block drops the line written inside it")
    T.check(rebuilt_md ~= nil and T.contains(rebuilt_md, "Aggiunta in seguito."),
        "the rebuilt block takes the new annotation")
    T.check(rebuilt_md ~= nil
            and T.contains(rebuilt_md, "## My notes... <!-- tomedown:notes -->"),
        "the rebuild keeps the heading")
    T.check(T.contains(Notification.last_text or "", "1 files backed up (.bak)"),
        "the toast reports the backup: " .. tostring(Notification.last_text))
    local bak_md = T.readFile(MD_PATH .. ".bak.1")
    T.check(bak_md ~= nil and T.contains(bak_md, user_line),
        "the previous file is kept as the safety copy (.bak.1) with the hand-written line")
    T.check(not T.fileExists(MD_PATH .. ".bak"),
        "and .bak stays free for the parked zone: nothing was parked here")
    local kept_record = store.tomedown.exports[FILE]
    T.check(kept_record and kept_record.regions and kept_record.regions.body,
        "fingerprints stored for the next export")

    -- a clean export of the same file needs no second backup
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(not T.contains(Notification.last_text or "", ".bak"),
        "a clean file is not backed up again: " .. tostring(Notification.last_text))

    -- text in the write zone (above the marker) survives while preserving
    local zone_line = "Appunto nella zona note.\n"
    local zoned_md = (T.readFile(MD_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin body)", zone_line .. "%1")
    local zone_file = io.open(MD_PATH, "wb")
    zone_file:write(zoned_md)
    zone_file:close()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) ~= nil
            and T.contains(T.readFile(MD_PATH), zone_line),
        "the zone above the marker survives the export")

    -- preservation off: the next export regenerates everything
    behaviour[2].callback()
    T.check(behaviour[2].checked_func() == false, "preservation toggled off")
    T.check(store.tomedown.exports[FILE].hash == nil,
        "switching modes invalidates the hashes")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local regen_md = T.readFile(MD_PATH)
    T.check(regen_md ~= nil and not T.contains(regen_md, zone_line),
        "overwrite mode drops the write zone too")
    behaviour[2].callback()
    T.check(behaviour[2].checked_func() == true, "preservation back on for the next runs")

    -- the status panel reports the backups of the last run
    store.tomedown.last_export = {
        at = os.time(), exported = 2, skipped = 1, errors = 0, backups = 3,
    }
    local status = table.concat(plugin:statusLines(), "\n")
    T.check(T.contains(status, "3 files backed up (.bak)"),
        "status shows the backups: " .. tostring(status))

    BookList.registry[FILE].annotations = modernAnnotations()

    -- --------------- 15b. preserve for one book (v1.1)
    -- The global switch stays the default, but one book may keep its own
    -- choice: tapping the row in the book menu stores it for that book
    -- alone, and it outlives any later flip of the global switch. The
    -- index follows its own switch (v1.1): no book turns it on behind
    -- the reader's back any more.
    do
    ui.document = { file = FILE }
    behaviour[2].callback() -- global preserve off, the tomedown 0.8 way
    T.check(store.tomedown.preserve == false, "15b: the global switch is off")
    sub = menu_items.tomedown.sub_item_table_func()
    local current_book = sub[4].sub_item_table_func()
    current_book[4].callback() -- the open book asks for its own zone
    T.check(store.tomedown.preserve_books
            and store.tomedown.preserve_books[FILE] == true,
        "15b: the choice is stored for this book")
    T.check(current_book[4].checked_func() == true,
        "15b: the row shows the book's own choice")
    T.check(store.tomedown.preserve == false,
        "15b: the global default is untouched")
    -- the Current book submenu is built on open: a book that keeps a
    -- zone gets its own heading row, right under the switch that keeps
    -- it, and the copies left by the sections above sit under that
    current_book = sub[4].sub_item_table_func()
    T.check(#current_book == 7,
        "15b: the heading and the copies join the submenu: "
            .. #current_book)
    T.check(current_book[5].text_func()
            == "Notes heading: My notes...",
        "15b: the heading row names this book's zone: "
            .. current_book[5].text_func())
    T.check(current_book[6].text == "\xEF\x83\x87  Backup copies",
        "15b: the copies row follows the heading")
    plugin:runExport({ FILE, FILE2 }, {})
    UIManager:runPending()
    local per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and T.contains(per_book_md, "## My notes... <!-- tomedown:notes -->"),
        "15b: with the global off the book exports its own zone")
    T.check(per_book_md ~= nil
            and T.contains(per_book_md, "<!-- tomedown:begin body"),
        "15b: and the markers with it")
    local other_path = DIR .. "/"
        .. (store.tomedown.exports[FILE2] or {}).base .. ".md"
    local other_md = T.readFile(other_path)
    T.check(other_md ~= nil
            and not T.contains(other_md, "tomedown:begin"),
        "15b: the other book never chose anything and stays plain")
    -- the export above brought its file back into the folder, and the
    -- sections from 19 on count the files of the upload: leave the
    -- folder the way this block found it
    os.remove(other_path)
    -- the index follows its own switch, not the books: with the global
    -- off and no choice of its own it exports plain, even while the
    -- book above keeps its zone
    local per_book_index = T.readFile(INDEX_PATH)
    T.check(per_book_index ~= nil
            and not T.contains(per_book_index, "tomedown:begin"),
        "15b: the index no longer rides along with the books")

    -- the global switch comes back on: while it is on it alone is in
    -- charge of every file, so the keep row goes off with the reason on
    -- the right and the heading leaves (the choice this book stored
    -- stays where it is, and comes back when the switch goes off again)
    behaviour[2].callback()
    T.check(store.tomedown.preserve == true, "15b: the global switch is on")
    current_book = sub[4].sub_item_table_func()
    T.check(current_book[4].enabled_func() == false,
        "15b: the keep row is off while the global switch covers every book")
    T.check(current_book[4].checked_func() == false,
        "15b: and it shows no book's choice")
    T.check(current_book[4].mandatory_func() == "On for all books",
        "15b: the reason sits on the right")
    T.check(current_book[5].text == "\xEF\x83\x87  Backup copies",
        "15b: the heading leaves with the global switch, the copies stay")
    behaviour[2].callback()
    T.check(store.tomedown.preserve == false, "15b: and off again")
    current_book = sub[4].sub_item_table_func()
    T.check(#current_book == 7,
        "15b: the heading is back with the switch off: " .. #current_book)
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) ~= nil
            and T.contains(T.readFile(MD_PATH), "## My notes..."),
        "15b: the book's own choice survives the flips of the global")

    -- --------------- 15c. the heading of one book (v1.1)
    -- A book that keeps a zone names it itself: the row under the
    -- switch opens the dialog, and the title is stored for that book
    -- alone. The index, when it has a zone, keeps the global heading.
    current_book = sub[4].sub_item_table_func()
    current_book[5].callback()
    T.check(InputDialog.last ~= nil
            and InputDialog.last.title == "Notes heading",
        "15c: the heading dialog opened")
    InputDialog.last.input_text = "  The Witch theory  "
    InputDialog.last:simulateSave()
    T.check(store.tomedown.notes_titles
            and store.tomedown.notes_titles[FILE] == "The Witch theory",
        "15c: the title is stored for this book, trimmed")
    T.check(store.tomedown.notes_title == nil,
        "15c: the global heading is left alone")
    T.check(store.tomedown.exports[FILE].hash == nil,
        "15c: the book's hash goes: its file has to be rewritten")
    T.check(current_book[5].text_func()
            == "Notes heading: The Witch theory",
        "15c: the row shows the new name: " .. current_book[5].text_func())
    -- a book that never named its zone, saved back with the global title
    -- still in the field, keeps following the global one: a copy of it
    -- would freeze the book on today's heading, and a later rename in
    -- Settings would leave it behind for good
    ui.document = { file = FILE2 }
    sub = menu_items.tomedown.sub_item_table_func()
    current_book = sub[4].sub_item_table_func()
    current_book[4].callback({ item_table = current_book })
    current_book = sub[4].sub_item_table_func()
    current_book[5].callback()
    T.check(InputDialog.last ~= nil
            and InputDialog.last.input_text == "My notes...",
        "15c: the field starts on the heading the book exports today: "
            .. tostring(InputDialog.last and InputDialog.last.input_text))
    InputDialog.last:simulateSave()
    T.check(store.tomedown.notes_titles == nil
            or store.tomedown.notes_titles[FILE2] == nil,
        "15c: saving it back untouched stores no choice of its own")
    ui.document = { file = FILE }
    sub = menu_items.tomedown.sub_item_table_func()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and T.contains(per_book_md,
                "## The Witch theory <!-- tomedown:notes -->"),
        "15c: the book's zone carries its own heading")
    T.check(per_book_md ~= nil
            and not T.contains(per_book_md, "## My notes..."),
        "15c: and not the global one")
    -- another book keeps the global heading: the title belongs to the
    -- book that asked for it, and to no other file. FILE2 keeps a zone
    -- already (the toggle above that brought its heading row up)
    ui.document = { file = FILE2 }
    plugin:runExport({ FILE2 }, {})
    UIManager:runPending()
    other_path = DIR .. "/"
        .. (store.tomedown.exports[FILE2] or {}).base .. ".md"
    other_md = T.readFile(other_path)
    T.check(other_md ~= nil
            and T.contains(other_md, "## My notes... <!-- tomedown:notes -->"),
        "15c: the other book still names its zone the global way")
    os.remove(other_path)
    ui.document = { file = FILE }

    -- --------------- 15d. the index has its own switch (v1.1)
    -- It follows the global switch until the reader flips its own, and
    -- once switched off it stays off: no book turns it back on. When it
    -- goes from zoned to plain the file is kept whole as .bak, because
    -- the notes in it do not survive the rewrite.
    local index_row
    for __, row in ipairs(plugin:genSettingsMenu()[6].sub_item_table_func()) do
        if row.text == "Keep my notes in the index" then
            index_row = row
            break
        end
    end
    T.check(index_row ~= nil, "15d: the index keep row exists")
    T.check(index_row.checked_func() == false,
        "15d: it follows the global switch, which is off")
    index_row.callback() -- the index asks for its own zone
    T.check(store.tomedown.preserve_index == true,
        "15d: the choice is stored for the index")
    T.check(index_row.checked_func() == true,
        "15d: the row shows the index's own choice")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_index = T.readFile(INDEX_PATH)
    T.check(per_book_index ~= nil
            and T.contains(per_book_index, "<!-- tomedown:begin index"),
        "15d: the index keeps its zone with the global switch off")
    T.check(per_book_index ~= nil
            and T.contains(per_book_index,
                "## My notes... <!-- tomedown:notes -->"),
        "15d: and names it with the global heading, not the book's")
    -- The index, while it keeps a zone, names it itself: its own row
    -- sits right under its switch and stores the title for the index
    -- alone, and every export hash goes with it (the index is only
    -- rebuilt along with the books, so the new heading needs every
    -- file to be written again).
    live = plugin:genSettingsMenu()[6].sub_item_table_func()
    T.check(#live == 3
            and live[3].text_func() == "Index notes heading: My notes...",
        "15d: the index heading row sits under its switch: "
            .. tostring(live[3] and live[3].text_func
                and live[3].text_func()))
    live[3].callback()
    T.check(InputDialog.last ~= nil
            and InputDialog.last.title == "Notes heading",
        "15d: the index heading dialog opened")
    InputDialog.last.input_text = "  Appunti dell'indice  "
    InputDialog.last:simulateSave()
    T.check(store.tomedown.notes_titles
            and store.tomedown.notes_titles[INDEX_NAME]
                == "Appunti dell'indice",
        "15d: the title is stored for the index, trimmed")
    T.check(store.tomedown.notes_title == nil,
        "15d: the global heading is left alone")
    T.check(store.tomedown.exports[FILE] == nil
            or store.tomedown.exports[FILE].hash == nil,
        "15d: every export hash goes: the index rides along with the books")
    live = plugin:genSettingsMenu()[6].sub_item_table_func()
    T.check(live[#live].text_func() == "Index notes heading: Appunti dell'indice",
        "15d: the row shows the new name: "
            .. tostring(live[#live].text_func and live[#live].text_func()))
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_index = T.readFile(INDEX_PATH)
    T.check(per_book_index ~= nil
            and T.contains(per_book_index,
                "## Appunti dell'indice <!-- tomedown:notes -->"),
        "15d: the index carries its own heading")
    T.check(per_book_index ~= nil
            and not T.contains(per_book_index, "## My notes..."),
        "15d: and not the global one")
    -- a note written in the index survives the next export of a book
    local index_file = io.open(INDEX_PATH, "wb")
    if index_file then
        index_file:write(per_book_index .. "\nA note of mine\n")
        index_file:close()
    end
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.contains(T.readFile(INDEX_PATH) or "", "A note of mine"),
        "15d: the note in the index survives an export")
    -- switched off again: the file goes back to plain, and the version
    -- that held the notes is kept whole as .bak
    index_row.callback()
    T.check(store.tomedown.preserve_index == false,
        "15d: an explicit off is stored for the index")
    -- with the index written plain there is no zone left to name: the
    -- row under its switch goes away with it
    live = plugin:genSettingsMenu()[6].sub_item_table_func()
    T.check(#live == 2 and live[2].text == "Keep my notes in the index",
        "15d: the heading row leaves when the index is plain: " .. #live)
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_index = T.readFile(INDEX_PATH)
    T.check(per_book_index ~= nil
            and not T.contains(per_book_index, "tomedown:begin"),
        "15d: the index comes out plain again")
    other_md = T.readFile(INDEX_PATH .. ".bak")
    T.check(other_md ~= nil
            and T.contains(other_md, "A note of mine"),
        "15d: the zoned index is kept whole as .bak before it is rewritten")
    os.remove(INDEX_PATH .. ".bak")
    -- the book's own choice is off too, and everything goes the way the
    -- sections below expect it. Turning preserve off replaces a file
    -- the reader may have written in, so it is asked first (v1.1)
    UIManager:runPending() -- anything left queued by the sections above
    -- whatever earlier exports left behind goes: what follows has to
    -- find the copy the confirmation itself writes
    os.remove(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak.1")
    ConfirmBox.last = nil
    current_book = sub[4].sub_item_table_func()
    current_book[4].callback()
    UIManager:runPending()
    T.check(ConfirmBox.last ~= nil,
        "15b: turning preserve off asks for confirmation first")
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "", "The Three Impostors.epub"),
        "15b: the box names the book: "
            .. tostring(ConfirmBox.last and ConfirmBox.last.text))
    T.check(ConfirmBox.last ~= nil and ConfirmBox.last.ok_text == "Turn off",
        "15b: the ok button says what it will do")
    T.check(ConfirmBox.last ~= nil
            and ConfirmBox.last.cancel_text == "Keep it on",
        "15b: and the cancel button offers the other way")
    T.check(store.tomedown.preserve_books[FILE] == true,
        "15b: nothing changes until the reader confirms")
    -- cancelling leaves the book alone, and its file stays zoned
    ConfirmBox.last.cancel_callback()
    T.check(store.tomedown.preserve_books[FILE] == true,
        "15b: cancelling keeps the book preserved")
    T.check(T.readFile(MD_PATH) ~= nil
            and T.contains(T.readFile(MD_PATH), "tomedown:begin"),
        "15b: and leaves the file zoned")
    -- confirming stores the off, rewrites the file plain there and then,
    -- and keeps what it held as .bak
    ConfirmBox.last = nil
    current_book = sub[4].sub_item_table_func()
    current_book[4].callback()
    UIManager:runPending()
    T.check(ConfirmBox.last ~= nil, "15b: the box comes back")
    ConfirmBox.last.ok_callback()
    UIManager:runPending()
    T.check(store.tomedown.preserve_books[FILE] == false,
        "15b: an explicit off is stored for the book")
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and not T.contains(per_book_md, "## The Witch theory")
            and not T.contains(per_book_md, "tomedown:begin"),
        "15b: the file comes out plain again, right away")
    other_md = T.readFile(MD_PATH .. ".bak")
    T.check(other_md ~= nil
            and T.contains(other_md, "## The Witch theory")
            and T.contains(other_md, "tomedown:begin"),
        "15b: the zoned file is kept whole as .bak: "
            .. tostring(other_md ~= nil))
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and not T.contains(per_book_md, "tomedown:begin"),
        "15b: the plain file survives the next export too")
    T.check(T.readFile(INDEX_PATH) ~= nil
            and not T.contains(T.readFile(INDEX_PATH), "tomedown:begin"),
        "15b: the index stays plain with every switch off")

    -- With the global switch on it alone decides, whatever a file
    -- stored: this book and the index both asked to go plain, and both
    -- get a zone back, named with the global heading while the book's
    -- own heading stays stored, dormant. Switching it off again sends
    -- every file back to the choice it made.
    behaviour[2].callback()
    T.check(store.tomedown.preserve == true,
        "15b: the global switch is on and decides for every file")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    -- The file on disk is the plain export this very plugin wrote a
    -- moment ago: there is nothing in it worth copying, and above all
    -- the copy the confirmation wrote must stay where it is, since it
    -- is the one holding the reader's notes (the whole reason the box
    -- promises they will not be lost)
    other_md = T.readFile(MD_PATH .. ".bak")
    T.check(other_md ~= nil
            and T.contains(other_md, "## The Witch theory")
            and T.contains(other_md, "tomedown:begin"),
        "15b: our own plain file takes no copy of itself: "
            .. tostring(other_md ~= nil))
    T.check(not T.fileExists(MD_PATH .. ".bak.1"),
        "15b: and no second slot is opened for it")
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and T.contains(per_book_md,
                "## My notes... <!-- tomedown:notes -->")
            and T.contains(per_book_md, "<!-- tomedown:begin body"),
        "15b: the book keeps a zone with the global switch on")
    T.check(per_book_md ~= nil
            and not T.contains(per_book_md, "## The Witch theory"),
        "15b: it is named with the global heading, not the book's own")
    T.check(store.tomedown.notes_titles
            and store.tomedown.notes_titles[FILE] == "The Witch theory",
        "15b: the book's own heading is still stored, dormant")
    T.check(T.readFile(INDEX_PATH) ~= nil
            and T.contains(T.readFile(INDEX_PATH), "tomedown:begin"),
        "15b: the index keeps its zone too, stored off as it is")

    -- A second backup that is worth taking rotates instead of
    -- replacing: the reader writes a line in the zone, the file is no
    -- longer our own output, so it is copied and the copy from the
    -- confirmation moves one slot back rather than into the bin. The
    -- locals of the zone test above are reused: the file has hit the
    -- 200 local limit of the interpreter that runs the tests
    zone_line = "Riga scritta a mano nella zona.\n"
    zoned_md = (T.readFile(MD_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin body[^\n]*%-%->\n)", "%1" .. zone_line)
    zone_file = io.open(MD_PATH, "wb")
    zone_file:write(zoned_md)
    zone_file:close()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    -- a block edited inside its comments is a different kind of copy:
    -- it goes to the safety slot and never takes the parked file's place
    other_md = T.readFile(MD_PATH .. ".bak")
    T.check(other_md ~= nil
            and T.contains(other_md, "## The Witch theory")
            and T.contains(other_md, "tomedown:begin"),
        "15b: the parked file survives a later backup: "
            .. tostring(other_md ~= nil))
    other_md = T.readFile(MD_PATH .. ".bak.1")
    T.check(other_md ~= nil
            and T.contains(other_md, zone_line)
            and not T.contains(other_md, "## The Witch theory"),
        "15b: and the copy of the edited block takes the safety slot: "
            .. tostring(other_md ~= nil))

    -- a filesystem that refuses the rename must not stop the export: the
    -- copy is written in place instead, the parked file is not touched
    -- and no temporary file is left behind
    zone_line = "Terza riga a mano, con il rename rifiutato.\n"
    zoned_md = (T.readFile(MD_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin body[^\n]*%-%->\n)", "%1" .. zone_line)
    zone_file = io.open(MD_PATH, "wb")
    zone_file:write(zoned_md)
    zone_file:close()
    other_md = T.readFile(MD_PATH .. ".bak")
    _G.__td_rename = os.rename
    os.rename = function() return nil, "refused" end
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    os.rename = _G.__td_rename
    _G.__td_rename = nil
    T.check(T.contains(T.readFile(MD_PATH .. ".bak.1") or "", zone_line),
        "15b: a refused rename falls back to writing the copy in place")
    T.check(other_md ~= nil and T.readFile(MD_PATH .. ".bak") == other_md,
        "15b: and the parked file is exactly as it was")
    T.check(not T.fileExists(MD_PATH .. ".bak.tmp")
            and not T.fileExists(MD_PATH .. ".bak.1.tmp"),
        "15b: and no temporary file is left behind")

    -- the reader's note sits in the zone, above the marker, the way the
    -- guide tells them to write: this is the line that has to come back
    -- when preserve returns, so it is written before it goes off
    zone_line = "Appunto nella zona, quello che deve tornare.\n"
    zoned_md = (T.readFile(MD_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin body)", zone_line .. "%1")
    zone_file = io.open(MD_PATH, "wb")
    zone_file:write(zoned_md)
    zone_file:close()

    behaviour[2].callback()
    T.check(store.tomedown.preserve == false,
        "15b: off again, and every file back to what it chose")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) ~= nil
            and not T.contains(T.readFile(MD_PATH), "tomedown:begin"),
        "15b: the book goes plain again, its own off waiting")
    T.check(T.readFile(INDEX_PATH) ~= nil
            and not T.contains(T.readFile(INDEX_PATH), "tomedown:begin"),
        "15b: the index goes plain again too")

    -- Preserve back on, the case from the first test on the device: the
    -- file on disk is the plain export this plugin wrote itself and the
    -- copy beside it is zoned, so what the reader had in it comes back
    -- into the file instead of waiting in the .bak
    behaviour[2].callback()
    T.check(store.tomedown.preserve == true,
        "15b: preserve back on, ready to bring the copy back")
    -- nothing may be written by what follows: the copy it reads is the
    -- one already there, so no rotation can happen and no second slot
    -- may show up (the case he reported while testing)
    os.remove(MD_PATH .. ".bak.1")
    os.remove(INDEX_PATH .. ".bak.1")
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil and T.contains(per_book_md, zone_line),
        "15b: the note from the .bak is back in the file: "
            .. tostring(per_book_md ~= nil))
    T.check(per_book_md ~= nil
            and T.contains(per_book_md, "tomedown:begin"),
        "15b: and the file is zoned again")
    T.check(per_book_md ~= nil
            and T.contains(per_book_md,
                "## My notes... <!-- tomedown:notes -->"),
        "15b: under the heading the global switch names")
    other_md = T.readFile(MD_PATH .. ".bak")
    T.check(other_md ~= nil and T.contains(other_md, zone_line),
        "15b: the backup it came from is left where it was: "
            .. tostring(other_md ~= nil))
    T.check(not T.fileExists(MD_PATH .. ".bak.1")
            and not T.fileExists(INDEX_PATH .. ".bak.1"),
        "15b: and the restore writes no copy of its own")
    T.check(T.readFile(INDEX_PATH) ~= nil
            and T.contains(T.readFile(INDEX_PATH), "tomedown:begin"),
        "15b: the index comes back from its own copy too")
    behaviour[2].callback()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) ~= nil
            and not T.contains(T.readFile(MD_PATH), "tomedown:begin"),
        "15b: off again, the way the sections below want it")

    -- the settings rows speak about the global switch only: a book's
    -- own choice lives in the book's own menu, so a preserved book
    -- brings no heading row while the global toggle is off
    current_book = sub[4].sub_item_table_func()
    current_book[4].callback() -- the book keeps its zone again
    live = plugin:genSettingsMenu()[6].sub_item_table_func()
    T.check(#live == 2,
        "15b: a preserved book brings no heading row: "
            .. #live)
    behaviour[2].callback() -- the global switch on: the row appears
    live = plugin:genSettingsMenu()[6].sub_item_table_func()
    T.check(#live == 2,
        "15b: the heading row appears with preserve on: "
            .. #live)
    T.check(live[2].text_func() == "Notes heading: My notes...",
        "15b: and it renames the heading of the zone")
    T.check(live[3] == nil,
        "15b: the index rows are hidden while the switch is on")
    behaviour[2].callback() -- and off again, the way the sections below want it

    -- His sequence from the device: the global switch goes off with no
    -- export in between, the book's own switch is on again (it was set
    -- at the start of this section), and one export follows. The book
    -- keeps its zone and takes no new copy at all: the copy that shows
    -- up belongs to 00 - Index.md, which follows the global switch and
    -- goes plain here, so its previous version rotates one slot back.
    -- There is no "copy of the global switch" for a book: the pair
    -- beside a book's .md is always that book's own.
    behaviour[2].callback() -- global on: every file preserved again
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    os.remove(MD_PATH .. ".bak.1")
    os.remove(INDEX_PATH .. ".bak.1")
    behaviour[2].callback() -- global off, still no export, as he did it
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    per_book_md = T.readFile(MD_PATH)
    T.check(per_book_md ~= nil
            and T.contains(per_book_md, "tomedown:begin"),
        "15b: the book keeps its zone while its own switch is on")
    T.check(per_book_md ~= nil and T.contains(per_book_md, zone_line),
        "15b: and its note comes back with it")
    T.check(not T.fileExists(MD_PATH .. ".bak.1"),
        "15b: and no new copy is taken for the book")
    T.check(T.readFile(INDEX_PATH) ~= nil
            and not T.contains(T.readFile(INDEX_PATH), "tomedown:begin"),
        "15b: the index goes plain with the global switch off")
    -- the index copy about to be taken is byte for byte the one already
    -- sitting in .bak: it takes no second slot (these twins used to
    -- fill .bak and .bak.1 with the same file, leaving no room for an
    -- older copy)
    T.check(T.readFile(INDEX_PATH .. ".bak") ~= nil
            and T.contains(T.readFile(INDEX_PATH .. ".bak"), "tomedown:begin"),
        "15b: the index's zoned copy stays in .bak")
    T.check(not T.fileExists(INDEX_PATH .. ".bak.1"),
        "15b: an identical copy takes no second slot")

    -- everything back the way the sections below expect it
    store.tomedown.preserve_books = nil
    store.tomedown.preserve_index = nil
    store.tomedown.notes_titles = nil
    store.tomedown.preserve = nil
    ui.document = { file = nil }
    end

    -- --------------- 16. the open book reads the reader's live data (v1.0)
    -- While a book is open KOReader keeps its props in memory and writes the
    -- .sdr only on close/suspend/periodic autosave: an export made in
    -- between used to read the stale flush, lose the series (the index row
    -- fell into "My books") and count highlights the flush never saw.

    store.tomedown.upload = false
    local rec16 = BookList.registry[FILE]
    local disk_props16, disk_annotations16 = rec16.doc_props, rec16.annotations

    -- the .sdr on disk: the last flush, without the series
    rec16.doc_props = { title = "The Three Impostors", authors = "Arthur Machen" }

    -- the book is open: KOReader has already read the metadata from the epub
    ui.document = { file = FILE }
    ui.doc_props = {
        title = "The Three Impostors",
        authors = "Arthur Machen",
        series = "The Four Just Men",
        series_index = 1,
    }
    -- and two highlights that never reached the disk
    local live16 = {}
    for __, a in ipairs(disk_annotations16) do
        live16[#live16 + 1] = a
    end
    live16[#live16 + 1] = {
        drawer = "underline", text = "Appena evidenziata.", pageno = 12,
        datetime = "2026-10-13 09:00:00",
    }
    live16[#live16 + 1] = {
        drawer = "underline", text = "L'altra appena evidenziata.", pageno = 13,
        datetime = "2026-10-13 09:01:00",
    }
    ui.annotation = { annotations = live16 }

    -- the book file without the live annotations: the series still has to
    -- come from the live props (it is missing on disk)
    plugin.book_cache = nil
    local stale_book16 = plugin:buildBook(FILE)
    T.check(stale_book16 ~= nil and stale_book16.series == "The Four Just Men",
        "buildBook: series from the live props of the open book: "
            .. tostring(stale_book16 and stale_book16.series))
    local disk_count16 = stale_book16 and stale_book16.count or 0

    plugin.book_cache = nil
    local live_book16 = plugin:buildBook(FILE, live16)
    T.check(live_book16 ~= nil and live_book16.count == disk_count16 + 2,
        "buildBook with the live annotations: "
            .. tostring(live_book16 and live_book16.count)
            .. " highlights, " .. (disk_count16 + 2) .. " expected")

    -- the index entry is built from the same live data as the book file
    local entries16 = plugin:buildIndexEntries(DIR, store.tomedown.exports)
    local entry16
    for __, e in ipairs(entries16) do
        if e.link == BASE then
            entry16 = e
        end
    end
    T.check(entry16 ~= nil, "the open book is in the index entries")
    T.check(entry16 ~= nil and entry16.series == "The Four Just Men",
        "index entry: series from the live props: "
            .. tostring(entry16 and entry16.series))
    T.check(entry16 ~= nil and entry16.count == disk_count16 + 2,
        "index entry counts the highlights still in memory: "
            .. tostring(entry16 and entry16.count)
            .. ", " .. (disk_count16 + 2) .. " expected")

    -- the full export puts the row in the series table, not in "My books"
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local md16 = T.readFile(MD_PATH) or ""
    T.check(T.contains(md16, 'series: "The Four Just Men"'),
        "book file: series from the live props")
    local index16 = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(index16, "The Four Just Men #1"),
        "index: the row lands in the series table")

    -- a failed index write is reported instead of passing silently (a file
    -- held open by another app: Obsidian on Windows, an editor anywhere)
    local util16 = require("util")
    local real_write16 = util16.writeToFile
    util16.writeToFile = function(data, filepath, ...)
        if filepath == INDEX_PATH then
            return nil, "Simulated failure"
        end
        return real_write16(data, filepath, ...)
    end
    plugin:runExport({ FILE }, {})
    util16.writeToFile = real_write16
    T.check(store.tomedown.last_export ~= nil
            and store.tomedown.last_export.errors == 1,
        "the failed index write is counted as an error: "
            .. tostring(store.tomedown.last_export
                and store.tomedown.last_export.errors))
    T.check(T.contains(InfoMessage.last_text or "", "Errors:")
            and T.contains(InfoMessage.last_text or "", INDEX_PATH:match("[^/]+$")
                .. ": Simulated failure"),
        "the error names the index file: "
            .. tostring(InfoMessage.last_text))

    -- back to the state the other tests expect
    rec16.doc_props = disk_props16
    rec16.annotations = disk_annotations16
    ui.document = nil
    ui.doc_props = nil
    ui.annotation = nil
    plugin.book_cache = nil

    -- ------------- 17. the cloud copy edited elsewhere (v1.0)
    do
    -- The reader edits an exported file in Obsidian, synced back through
    -- the same cloud folder: the next export has to fold that text in,
    -- instead of overwriting the cloud copy with a merge made against the
    -- older file on the device.

    uploadSetup() -- fresh store: server set, upload on
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    store.tomedown.covers = false
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}
    BookList.registry[FILE].annotations = modernAnnotations()

    -- first export: the file reaches the cloud and its hash is remembered
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local md1 = T.readFile(MD_PATH)
    T.check(md1 ~= nil and #uploads > 0, "first export uploaded the book file")
    local stored1 = plugin:cloudBase(SERVER)
    T.check(stored1 ~= nil and stored1[MD_NAME] == md5(md1),
        "the uploaded content is remembered: "
            .. tostring(stored1 and stored1[MD_NAME]))

    -- a thought typed in Obsidian has reached the cloud copy
    remote_files[MD_NAME] = md1 .. "\nA thought typed in Obsidian.\n"
    downloads = {}
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local md2 = T.readFile(MD_PATH) or ""
    local fetched_book, fetched_index = false, false
    for __, url in ipairs(downloads) do
        if url:sub(-#MD_NAME) == MD_NAME then fetched_book = true end
        if url:sub(-#INDEX_NAME) == INDEX_NAME then fetched_index = true end
    end
    T.check(fetched_book and fetched_index,
        "book and index copies are both fetched before the merge: "
            .. table.concat(downloads, ", "))
    T.check(T.contains(md2, "A thought typed in Obsidian."),
        "the thought from Obsidian survives the export")
    T.check(T.contains(md2, "series:"), "the fresh render is in the file too")
    T.check(plugin:cloudBase(SERVER)[MD_NAME] == md5(md2),
        "the new upload is remembered")

    -- the same story for the index: the edit exists only in the cloud
    -- (typed in Obsidian on the desktop), never on the device
    local index_cloud = (T.readFile(INDEX_PATH) or "")
        .. "\nUna riga scritta nell'indice.\n"
    T.check(index_cloud ~= "", "the cloud index really differs")
    remote_files[INDEX_NAME] = index_cloud
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.contains(T.readFile(INDEX_PATH) or "", "Una riga scritta nell'indice."),
        "an index edited only in the cloud survives the export")

    -- an untouched cloud copy adds nothing: the file on the device stays
    -- the base and the export comes out byte-identical
    local md3 = T.readFile(MD_PATH)
    remote_files[MD_NAME] = md3
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) == md3, "untouched cloud copy: stable export")

    -- a failed fetch falls back to the file on the device, quietly
    download_fails[MD_NAME] = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(store.tomedown.last_export and store.tomedown.last_export.errors == 0,
        "a failed fetch is not an export error: "
            .. tostring(store.tomedown.last_export
                and store.tomedown.last_export.errors))
    T.check(T.contains(T.readFile(MD_PATH) or "", "A thought typed in Obsidian."),
        "the note is still there, from the file on the device")
    download_fails[MD_NAME] = nil

    -- the reader can switch the whole thing off
    store.tomedown.cloud_merge = false
    remote_files[MD_NAME] = (T.readFile(MD_PATH) or "")
        .. "\nUn pensiero soltanto sul cloud.\n"
    downloads = {}
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(#downloads == 0, "cloud_merge off: nothing is fetched: " .. #downloads)
    T.check(not T.contains(T.readFile(MD_PATH) or "", "Un pensiero soltanto sul cloud."),
        "cloud_merge off: the file on the device stays the only base")
    store.tomedown.cloud_merge = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.contains(T.readFile(MD_PATH) or "", "Un pensiero soltanto sul cloud."),
        "cloud_merge back on: the cloud text is folded in")

    -- the hashes follow the destination: another server or folder starts
    -- from a clean slate instead of trusting the old ones
    T.check(plugin:cloudBase({ name = "Koofr", type = "webdav",
            url = "/Bookshelf/Kindle" }) == plugin:cloudBase(SERVER),
        "the same destination keeps the hashes")
    T.check(plugin:cloudBase({ name = "Other", type = "webdav",
            url = "/Other/Folder" }) == nil, "another folder starts clean")
    end

    -- ------------- 18. pending uploads folded at the flush (v1.0)
    do
    -- The reader exports with no connection: the new highlights land in the
    -- local file, the copy in the cloud still holds whatever was typed in
    -- Obsidian. When the connection comes back the flush must not push the
    -- device copy over the cloud one blindly — it fetches it, and when it
    -- moved on from the last upload it folds it in first.

    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    store.tomedown.covers = false
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}
    BookList.registry[FILE].annotations = modernAnnotations()

    -- an export that reached the cloud: the hash is remembered
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local base_md = T.readFile(MD_PATH)
    T.check(base_md ~= nil and plugin:cloudBase(SERVER)[MD_NAME] == md5(base_md),
        "18: seed export uploaded and remembered")

    -- meanwhile a thought is typed in Obsidian and synced to the cloud copy
    remote_files[MD_NAME] = base_md .. "\nA thought from Obsidian, offline.\n"

    -- the reader adds a highlight and exports with the network down: the
    -- file is written locally and queued, the cloud copy is never fetched
    NetworkMgr.connected = false
    BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
    downloads = {}
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(#downloads == 0, "18: offline export fetches nothing: " .. #downloads)
    T.check(store.tomedown.pending_uploads
            and store.tomedown.pending_uploads[MD_PATH] == true,
        "18: the offline export is queued as pending")

    -- connection back: the flush folds the cloud copy before pushing
    NetworkMgr.connected = true
    remote_files[MD_NAME] = base_md .. "\nA thought from Obsidian, offline.\n"
    plugin:flushPendingUploads()
    UIManager:runPending()
    local folded = T.readFile(MD_PATH) or ""
    T.check(T.contains(folded, "A thought from Obsidian, offline."),
        "18: the note typed offline in Obsidian survives the flush")
    T.check(next(store.tomedown.pending_uploads or {}) == nil,
        "18: flush clears pending after the fold")

    -- the cloud copy that could not be fetched is never overwritten: the
    -- file stays pending, so nothing is lost
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    NetworkMgr.connected = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local md_before = T.readFile(MD_PATH)
    remote_files[MD_NAME] = md_before .. "\nUn pensiero non ancora visto.\n"
    NetworkMgr.connected = false
    BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    NetworkMgr.connected = true
    download_fails[MD_NAME] = true
    uploads = {}
    plugin:flushPendingUploads()
    UIManager:runPending()
    local pushed_book = false
    for __, u in ipairs(uploads) do
        if u.path and u.path:sub(-#MD_NAME) == MD_NAME then pushed_book = true end
    end
    T.check(not pushed_book,
        "18: a failed fetch never pushes the book ("
            .. #uploads .. " other uploads are fine)")
    T.check(store.tomedown.pending_uploads
            and store.tomedown.pending_uploads[MD_PATH] == true,
        "18: the file is held back as pending when the copy cannot be fetched")
    download_fails[MD_NAME] = nil
    plugin:flushPendingUploads()
    UIManager:runPending()
    T.check(T.contains(T.readFile(MD_PATH) or "", "Un pensiero non ancora visto."),
        "18: once the fetch works the note is folded in")

    -- a server that cannot download keeps the old behaviour: the local copy
    -- is pushed as it is (nothing to compare against)
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    NetworkMgr.connected = true
    local dl = provider.downloadFile
    provider.downloadFile = nil
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    NetworkMgr.connected = false
    BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    NetworkMgr.connected = true
    uploads = {}
    plugin:flushPendingUploads()
    UIManager:runPending()
    local pushed_book = false
    for __, u in ipairs(uploads) do
        if u.path and u.path:sub(-#MD_NAME) == MD_NAME then pushed_book = true end
    end
    T.check(pushed_book,
        "18: no download support still pushes the book as it is: "
            .. #uploads .. " uploads")
    provider.downloadFile = dl

    -- with the merge option off the flush pushes blind, as before
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = false
    NetworkMgr.connected = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local md_off = T.readFile(MD_PATH)
    remote_files[MD_NAME] = md_off .. "\nSolo sul cloud.\n"
    NetworkMgr.connected = false
    BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    NetworkMgr.connected = true
    plugin:flushPendingUploads()
    UIManager:runPending()
    T.check(not T.contains(T.readFile(MD_PATH) or "", "Solo sul cloud."),
        "18: cloud_merge off: the flush does not fold, the local copy wins")

    -- the cloud still holds the very file this plugin uploaded last: no
    -- note of the reader's can sit in it, so folding it into the offline
    -- export takes no copy (it would only fill a slot of the two that
    -- exist for copies worth keeping)
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}
    BookList.registry[FILE].annotations = modernAnnotations()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    -- the cloud holds exactly the bytes just uploaded (the fake server
    -- keeps no content of its own)
    remote_files[MD_NAME] = T.readFile(MD_PATH)
    T.check(plugin:cloudBase(SERVER)[MD_NAME] == md5(remote_files[MD_NAME]),
        "18: the upload is remembered for the file the cloud holds")
    os.remove(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak.1")
    NetworkMgr.connected = false
    BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    NetworkMgr.connected = true
    downloads = {}
    plugin:flushPendingUploads()
    UIManager:runPending()
    T.check(#downloads > 0,
        "18: the flush fetched the cloud copy it had to fold: " .. #downloads)
    T.check(not T.fileExists(MD_PATH .. ".bak"),
        "18: a cloud copy that is our own upload takes no .bak")

    -- ---------------------- 18b. the flush stays busy while it fetches
    --
    -- the reconcile costs one network GET per file: a reconnect or a resume
    -- landing in the middle of that stretch has to find _flushing already
    -- up. With the flag down, schedulePendingFlush sees a free slot, queues
    -- a second flush over the same paths and both push them at once
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    store.tomedown.pending_uploads = { [MD_PATH] = true }
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}

    local orig_reconcile = plugin.reconcilePending
    local reached, seen_busy, seen_rescheduled = false, nil, nil
    plugin.reconcilePending = function(self_plugin, server, paths, dir)
        reached = true
        seen_busy = self_plugin._flushing
        -- exactly what onResume or onNetworkConnected would do right here
        self_plugin._flush_scheduled = false
        self_plugin:schedulePendingFlush()
        seen_rescheduled = self_plugin._flush_scheduled
        return orig_reconcile(self_plugin, server, paths, dir)
    end
    plugin:flushPendingUploads()
    plugin.reconcilePending = nil
    plugin._flush_scheduled = false
    UIManager:runPending()

    T.check(reached, "18b: the flush reaches the reconcile")
    T.check(seen_busy == true,
        "18b: _flushing is up for the whole reconcile: " .. tostring(seen_busy))
    T.check(seen_rescheduled == false,
        "18b: a schedule during the reconcile finds the flush busy: "
            .. tostring(seen_rescheduled))
    T.check(next(store.tomedown.pending_uploads or {}) == nil,
        "18b: the flush still pushes what it reconciled")
    end
end

-- --------------------------------- 19. "Upload everything" reconciles

-- a note typed in Obsidian and synced to the cloud: pressing the button
-- folds it into the push instead of overwriting it
uploadSetup()
store.tomedown.preserve = true
store.tomedown.cloud_merge = true
store.tomedown.covers = false
NetworkMgr.connected = true
remote_files, download_fails, downloads = {}, {}, {}
BookList.registry[FILE].annotations = modernAnnotations()
plugin:runExport({ FILE }, {})
UIManager:runPending()
local seed_md = T.readFile(MD_PATH)
T.check(seed_md ~= nil and plugin:cloudBase(SERVER)[MD_NAME] == md5(seed_md),
    "19: seed export uploaded and remembered")
remote_files[MD_NAME] = seed_md .. "\nA thought from Obsidian.\n"
resetUpload()
downloads = {}
plugin:reuploadAll(nil)
UIManager:runPending()
local pushed_book = false
for __, u in ipairs(uploads) do
    if u.path == MD_PATH then
        pushed_book = true
    end
end
T.check(pushed_book, "19: the book goes up after the fold")
T.check(T.contains(T.readFile(MD_PATH) or "", "A thought from Obsidian."),
    "19: the cloud copy is folded into the local file before the push")
T.check(T.fileExists(MD_PATH .. ".bak.1"),
    "19: the cloud copy is kept whole as the safety copy (.bak.1)")
T.check(#downloads == 2, "19: both markdown copies are fetched first: " .. #downloads)

-- a cloud copy that cannot be fetched: the file stays out of the push
-- and is queued for the automatic retry
remote_files[MD_NAME] = (T.readFile(MD_PATH) or "") .. "\nAppunto mai visto prima d'ora.\n"
download_fails[MD_NAME] = true
resetUpload()
plugin:reuploadAll(nil)
UIManager:runPending()
pushed_book = false
for __, u in ipairs(uploads) do
    if u.path == MD_PATH then
        pushed_book = true
    end
end
T.check(not pushed_book, "19: an unfetchable cloud copy is never pushed blind")
T.check(store.tomedown.pending_uploads
        and store.tomedown.pending_uploads[MD_PATH] == true,
    "19: the held file is queued for the automatic flush")
T.check(not T.contains(T.readFile(MD_PATH) or "", "Appunto mai visto prima d'ora."),
    "19: the local file is left alone while it is held back")

-- with every copy unreadable the button pushes nothing and says so
download_fails[INDEX_NAME] = true
resetUpload()
plugin:reuploadAll(nil)
UIManager:runPending()
T.check(#uploads == 0, "19: nothing goes up while every copy is unreadable")
T.check(InfoMessage.last_text
        and T.contains(InfoMessage.last_text, "files kept back"),
    "19: the kept-back message is shown: " .. tostring(InfoMessage.last_text))
T.check(store.tomedown.pending_uploads[MD_PATH] == true
        and store.tomedown.pending_uploads[INDEX_PATH] == true,
    "19: both held files are queued")

-- offline the button queues everything for the flush instead of
-- failing attempt by attempt
NetworkMgr.connected = false
resetUpload()
plugin:reuploadAll(nil)
UIManager:runPending()
T.check(#uploads == 0, "19: offline: nothing is attempted")
T.check(InfoMessage.last_text
        and T.contains(InfoMessage.last_text, "files kept back"),
    "19: offline: the button says the files are kept back")
NetworkMgr.connected = true

-- with the merge option off the button pushes as it is: the reader has
-- chosen the copy on the device to win
store.tomedown.cloud_merge = false
remote_files[MD_NAME] = (T.readFile(MD_PATH) or "") .. "\nA thought from Obsidian, again.\n"
download_fails = {}
resetUpload()
downloads = {}
plugin:reuploadAll(nil)
UIManager:runPending()
T.check(#downloads == 0, "19: merge off: no fetch happens")
pushed_book = false
for __, u in ipairs(uploads) do
    if u.path == MD_PATH then
        pushed_book = true
    end
end
T.check(pushed_book, "19: merge off: the device copy goes up untouched")
T.check(not T.contains(T.readFile(MD_PATH) or "", "Obsidian, again."),
    "19: merge off: the note in the cloud is not folded in")
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "19: everything that went up leaves the queue")
store.tomedown.cloud_merge = true

-- ------------------------------ 20. an export with an unreadable copy

-- the note reached the cloud but its download fails this time: the
-- export writes the highlight locally and keeps the book out of the
-- upload instead of pushing over the copy it could not read
uploadSetup()
store.tomedown.preserve = true
store.tomedown.cloud_merge = true
store.tomedown.covers = false
NetworkMgr.connected = true
remote_files, download_fails, downloads = {}, {}, {}
BookList.registry[FILE].annotations = modernAnnotations()
plugin:runExport({ FILE }, {})
UIManager:runPending()
local seed20 = T.readFile(MD_PATH)
T.check(seed20 ~= nil and plugin:cloudBase(SERVER)[MD_NAME] == md5(seed20),
    "20: seed export uploaded and remembered")
remote_files[MD_NAME] = seed20 .. "\nNota sincronizzata sul cloud adesso.\n"
download_fails[MD_NAME] = true
BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
resetUpload()
plugin:runExport({ FILE }, {})
UIManager:runPending()
local book_pushed, index_pushed = false, false
for __, u in ipairs(uploads) do
    if u.path == MD_PATH then
        book_pushed = true
    end
    if u.path == INDEX_PATH then
        index_pushed = true
    end
end
T.check(not book_pushed, "20: the export does not push a cloud copy it could not read")
T.check(index_pushed, "20: the rest of the export still goes up")
T.check(store.tomedown.pending_uploads
        and store.tomedown.pending_uploads[MD_PATH] == true,
    "20: the book is queued for the flush")
T.check(not T.contains(T.readFile(MD_PATH) or "", "Nota sincronizzata sul cloud adesso."),
    "20: the local file comes from its own base, without the note")

-- the fetch works again: the flush folds the note in and pushes the book
download_fails = {}
resetUpload()
plugin:flushPendingUploads()
UIManager:runPending()
book_pushed = false
for __, u in ipairs(uploads) do
    if u.path == MD_PATH then
        book_pushed = true
    end
end
T.check(book_pushed, "20: the queued book reaches the cloud after the fold")
T.check(T.contains(T.readFile(MD_PATH) or "", "Nota sincronizzata sul cloud adesso."),
    "20: the flush folds the note into the queued file")
T.check(next(store.tomedown.pending_uploads or {}) == nil,
    "20: the queue is empty after the flush")

-- with every cloud copy unreadable the export pushes nothing at all
-- and says the files are kept back
download_fails[MD_NAME] = true
download_fails[INDEX_NAME] = true
resetUpload()
plugin:runExport({ FILE }, {})
UIManager:runPending()
T.check(#uploads == 0, "20: nothing goes up while every copy is unreadable")
T.check(InfoMessage.last_text
        and T.contains(InfoMessage.last_text, "files kept back"),
    "20: the export says the files are kept back: "
        .. tostring(InfoMessage.last_text))
T.check(store.tomedown.pending_uploads[MD_PATH] == true
        and store.tomedown.pending_uploads[INDEX_PATH] == true,
    "20: both held files are queued")

store.tomedown.preserve = false
store.tomedown.upload = false


-- ---------------------------- 21. preserve on / off / on / off / on
--
-- The promise behind the .bak: the file is the reader's, and switching
-- preserve any number of times never loses a note nor brings back one
-- that was deleted. While preserve is off the zoned file is parked in
-- .bak; when it is on again that one file is the base of the export, and
-- the next time it goes off the file as it stands then is parked over it
-- (everything the old copy held was folded back in when it returned).
do
    local function wr(path, data)
        local f = io.open(path, "wb"); f:write(data); f:close()
    end
    local function exportNow()
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
    end
    local function addNote(txt)
        local md = T.readFile(MD_PATH) or ""
        wr(MD_PATH, (md:gsub("(<!%-%- tomedown:begin body)", txt .. "\n\n%1", 1)))
    end
    local function dropNote(txt)
        local md = T.readFile(MD_PATH) or ""
        local a, b = md:find(txt .. "\n\n", 1, true)
        wr(MD_PATH, md:sub(1, a - 1) .. md:sub(b + 1))
    end
    local function has(s, path)
        return T.contains(T.readFile(path or MD_PATH) or "", s)
    end
    for __, p in ipairs({ MD_PATH, MD_PATH .. ".bak", MD_PATH .. ".bak.1",
            INDEX_PATH, INDEX_PATH .. ".bak", INDEX_PATH .. ".bak.1" }) do
        os.remove(p)
    end
    store.tomedown.preserve_books = nil
    store.tomedown.preserve_index = nil
    store.tomedown.upload = false
    store.tomedown.exports = nil
    BookList.registry[FILE].annotations = modernAnnotations()

    store.tomedown.preserve = true;  exportNow()
    addNote("NOTE-A")
    store.tomedown.preserve = false; exportNow()
    T.check(not has("NOTE-A") and has("NOTE-A", MD_PATH .. ".bak"),
        "21: off: the file is plain and the note waits in the one .bak")
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-A"), "21: on: the note is back in the file")

    addNote("NOTE-B"); dropNote("NOTE-A")
    store.tomedown.preserve = false; exportNow()
    T.check(has("NOTE-B", MD_PATH .. ".bak")
            and not has("NOTE-A", MD_PATH .. ".bak"),
        "21: off again: the .bak is the file as it stood, B in, deleted A out")
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-B") and not has("NOTE-A"),
        "21: on again: B is back and the deleted A stays deleted")

    addNote("NOTE-C")
    store.tomedown.preserve = false; exportNow()
    store.tomedown.preserve = true;  exportNow()
    store.tomedown.preserve = false; exportNow()
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-B") and has("NOTE-C") and not has("NOTE-A"),
        "21: off/on twice more with no edit in between: B and C, still no A")
    T.check(not T.fileExists(MD_PATH .. ".bak.1"),
        "21: and a single .bak is all that ever exists beside the file")

    -- the reader types into the PLAIN file while preserve is off (it is
    -- rewritten by the next export, so the text cannot join the zone by
    -- itself): the notes of the zone must come back all the same, and
    -- the typed text must be kept somewhere instead of vanishing
    store.tomedown.preserve = false; exportNow()
    wr(MD_PATH, (T.readFile(MD_PATH) or "") .. "\nNOTE-P typed while off\n")
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-B") and has("NOTE-C") and not has("NOTE-A"),
        "21: a plain file edited while off does not stop the zone coming back")
    T.check(has("NOTE-P", MD_PATH .. ".bak.1"),
        "21: the text typed into the plain file is kept as the safety copy")
    T.check(has("NOTE-B", MD_PATH .. ".bak")
            and has("NOTE-C", MD_PATH .. ".bak"),
        "21: and the parked file is still the zoned one")

    -- one more full round after that, edits on both sides
    addNote("NOTE-D"); dropNote("NOTE-B")
    store.tomedown.preserve = false; exportNow()
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-C") and has("NOTE-D")
            and not has("NOTE-B") and not has("NOTE-A"),
        "21: after the typed-while-off round: C and D, B and A stay deleted")
    -- the index is a file like the others: same road, same promise
    store.tomedown.preserve = true;  exportNow()
    wr(INDEX_PATH, ((T.readFile(INDEX_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin)", "NOTE-IDX\n\n%1", 1)))
    store.tomedown.preserve = false; exportNow()
    T.check(not has("NOTE-IDX", INDEX_PATH) and has("NOTE-IDX", INDEX_PATH .. ".bak"),
        "21: the index is parked in its own .bak while preserve is off")
    store.tomedown.preserve = true;  exportNow()
    store.tomedown.preserve = false; exportNow()
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-IDX", INDEX_PATH),
        "21: and its note is back after on / off / on")
    T.check(not T.fileExists(MD_PATH .. ".tmp")
            and not T.fileExists(INDEX_PATH .. ".tmp"),
        "21: no temporary file is left behind")
    -- the copy that keeps the notes cannot be written (a full card, a
    -- read-only folder: here, a directory sits where the .bak goes): the
    -- zoned file must not be replaced, and the export has to say so
    store.tomedown.preserve = true;  exportNow()
    addNote("NOTE-H")
    os.remove(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak.1")
    os.execute('mkdir "' .. MD_PATH .. '.bak"')
    store.tomedown.preserve = false; exportNow()
    T.check(has("NOTE-H") and has("tomedown:begin"),
        "21: when the .bak cannot be written the zoned file is left as it is")
    T.check((store.tomedown.last_export.errors or 0) >= 1,
        "21: and the export reports an error: "
            .. tostring(store.tomedown.last_export.errors))
    os.remove(MD_PATH .. ".bak") -- the directory goes away
    exportNow()
    T.check(not has("NOTE-H") and has("NOTE-H", MD_PATH .. ".bak"),
        "21: next export, with the obstacle gone, the file is parked and plain")
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-H"), "21: and the note comes back")
    -- the other slot can fail as well: the text typed into the plain file
    -- is kept as .bak.1 before the parked file takes its place, so when
    -- that copy cannot be written the file must not be replaced either
    store.tomedown.preserve = false; exportNow()
    wr(MD_PATH, (T.readFile(MD_PATH) or "") .. "\nNOTE-Q typed while off\n")
    os.execute('mkdir "' .. MD_PATH .. '.bak.1"')
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-Q") and not has("NOTE-H"),
        "21: when the safety copy cannot be written the plain file is left as it is")
    T.check(has("NOTE-H", MD_PATH .. ".bak"),
        "21: and the parked file still holds the notes")
    T.check((store.tomedown.last_export.errors or 0) >= 1,
        "21: and the export reports the error: "
            .. tostring(store.tomedown.last_export.errors))
    os.remove(MD_PATH .. ".bak.1") -- the directory goes away
    exportNow()
    T.check(has("NOTE-H") and not has("NOTE-Q"),
        "21: next export the parked notes come back")
    T.check(has("NOTE-Q", MD_PATH .. ".bak.1"),
        "21: and the typed text is kept as the safety copy")
    store.tomedown.preserve = false
end


-- ---------------------------- 22. a card that has run the beta.1
--
-- The beta.1 rotated .bak into .bak.1, so the file with the notes can sit
-- in .bak.1 behind a newer copy with no zone: the slots trade places once,
-- the notes come back and a later park does not destroy them.
do
    local function wr(path, data)
        local f = io.open(path, "wb"); f:write(data); f:close()
    end
    local function exportNow()
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
    end
    local function has(s, path)
        return T.contains(T.readFile(path or MD_PATH) or "", s)
    end
    for __, p in ipairs({ MD_PATH, MD_PATH .. ".bak", MD_PATH .. ".bak.1", MD_PATH .. ".bak.2", MD_PATH .. ".bak.3" }) do
        os.remove(p)
    end
    store.tomedown.preserve_books = nil
    store.tomedown.upload = false
    store.tomedown.exports = nil
    BookList.registry[FILE].annotations = modernAnnotations()
    store.tomedown.preserve = true;  exportNow()
    local zoned = (T.readFile(MD_PATH) or ""):gsub(
        "(<!%-%- tomedown:begin body)", "NOTE-L\n\n%1", 1)
    store.tomedown.preserve = false; exportNow()
    os.remove(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak.1")
    wr(MD_PATH .. ".bak", "PLAIN-LEGACY copy\n")
    wr(MD_PATH .. ".bak.1", zoned)
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-L"),
        "22: the note kept in .bak.1 by the beta.1 comes back into the file")
    T.check(has("NOTE-L", MD_PATH .. ".bak"),
        "22: and the slots traded places: the zoned copy is the .bak")
    T.check(has("PLAIN-LEGACY", MD_PATH .. ".bak.1"),
        "22: while the newer copy without a zone is kept as .bak.1")
    store.tomedown.preserve = false; exportNow()
    T.check(has("NOTE-L", MD_PATH .. ".bak")
            and has("PLAIN-LEGACY", MD_PATH .. ".bak.1"),
        "22: parking afterwards loses neither of the two")
    T.check(not T.fileExists(MD_PATH .. ".bak.swap"),
        "22: no temporary file is left behind")
    -- a swap cut short between its renames leaves the parked copy in
    -- .bak.swap with no .bak beside it: the next export puts it back
    -- before reading the slots
    os.rename(MD_PATH .. ".bak", MD_PATH .. ".bak.swap")
    store.tomedown.preserve = true;  exportNow()
    T.check(has("NOTE-L"), "22: a copy left in .bak.swap comes back")
    T.check(not T.fileExists(MD_PATH .. ".bak.swap"),
        "22: and the temporary name is gone")
    store.tomedown.preserve = false
end

-- ------------------ 23. the cloud moved on while the notes were parked
--
-- Two devices on one cloud folder, the case that used to lose notes:
-- this device holds a parked .bak with notes the cloud copy never got
-- (a second Tomedown with cloud merge off, a conflict from the sync
-- app). The cloud copy is the base of the export, and taking it alone
-- would leave the parked notes behind. They are folded in instead, and
-- the cloud copy is kept whole as the safety copy.
do
    local INDEX_NAME = "00 - Index.md"
    local function put(path, text)
        local f = io.open(path, "wb"); f:write(text); f:close()
    end
    local function addNote(path, txt)
        local text = T.readFile(path) or ""
        put(path, (text:gsub("(<!%-%- tomedown:begin)", txt .. "\n\n%1", 1)))
    end
    local function exportNow()
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
    end
    local function has(s, path)
        return T.contains(T.readFile(path or MD_PATH) or "", s)
    end
    local function times(text, needle)
        local n, pos = 0, 1
        while true do
            local s = text:find(needle, pos, true)
            if not s then
                return n
            end
            n, pos = n + 1, s + #needle
        end
    end
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    store.tomedown.covers = false
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}
    BookList.registry[FILE].annotations = modernAnnotations()
    store.tomedown.exports = nil
    for __, p in ipairs({ MD_PATH, MD_PATH .. ".bak", MD_PATH .. ".bak.1",
            INDEX_PATH, INDEX_PATH .. ".bak", INDEX_PATH .. ".bak.1" }) do
        os.remove(p)
    end

    -- seed: both files export with their zone and reach the cloud
    exportNow()
    local seed, seed_idx = T.readFile(MD_PATH), T.readFile(INDEX_PATH)
    T.check(seed ~= nil and seed_idx ~= nil
            and T.contains(seed, "tomedown:begin")
            and T.contains(seed_idx, "tomedown:begin"),
        "23: the seed export wrote both files with their zones")
    remote_files[MD_NAME], remote_files[INDEX_NAME] = seed, seed_idx

    -- a note the cloud had, now on this device alone
    addNote(MD_PATH, "NOTA-KINDLE")
    addNote(INDEX_PATH, "NOTA-INDICE-KINDLE")

    -- preserve off: the zoned files are parked and the files on disk are
    -- plain. The upload of the plain copies does not reach the cloud in
    -- this story: the two zoned copies stay there.
    store.tomedown.preserve = false
    exportNow()
    T.check(not has("tomedown:begin") and not has("tomedown:begin", INDEX_PATH),
        "23: with preserve off both files are plain")
    T.check(has("NOTA-KINDLE", MD_PATH .. ".bak")
            and has("NOTA-INDICE-KINDLE", INDEX_PATH .. ".bak"),
        "23: and the zoned copies wait in their .bak")

    -- meanwhile the cloud copies are replaced by divergent ones: a note
    -- added on the other device, the parked notes never uploaded
    remote_files[MD_NAME] = seed:gsub(
        "(<!%-%- tomedown:begin body)", "NOTA-CLOUD\n\n%1", 1)
    remote_files[INDEX_NAME] = seed_idx:gsub(
        "(<!%-%- tomedown:begin)", "NOTA-INDICE-CLOUD\n\n%1", 1)

    -- preserve on, online: the cloud is the base, the parked notes ride
    -- along and the cloud copy is kept whole
    store.tomedown.preserve = true
    exportNow()
    T.check(has("NOTA-CLOUD") and has("NOTA-KINDLE"),
        "23: the book holds the cloud note and the parked one")
    T.check(times(T.readFile(MD_PATH), "NOTA-KINDLE") == 1
            and times(T.readFile(MD_PATH), "NOTA-CLOUD") == 1,
        "23: each note is written once")
    T.check(has("NOTA-CLOUD", MD_PATH .. ".bak.1"),
        "23: the cloud copy is kept whole as the safety copy")
    T.check(has("NOTA-KINDLE", MD_PATH .. ".bak"),
        "23: the parked copy is still there")
    T.check(has("NOTA-INDICE-CLOUD", INDEX_PATH)
            and has("NOTA-INDICE-KINDLE", INDEX_PATH),
        "23: the index keeps both notes too")
    T.check(has("NOTA-INDICE-CLOUD", INDEX_PATH .. ".bak.1"),
        "23: and its cloud copy is the safety copy")
    T.check((store.tomedown.last_export.errors or 0) == 0,
        "23: the export reports no error")

    -- the upload lands: the next export sees its own copy in the cloud
    -- and adds nothing
    remote_files[MD_NAME] = T.readFile(MD_PATH)
    remote_files[INDEX_NAME] = T.readFile(INDEX_PATH)
    exportNow()
    T.check(times(T.readFile(MD_PATH), "NOTA-KINDLE") == 1
            and times(T.readFile(MD_PATH), "NOTA-CLOUD") == 1,
        "23: a second export against the uploaded file adds nothing")
    store.tomedown.preserve = false
end

-- ------------ 24. the flush folds the notes before it fills the slot
--
-- The queued upload can run before any export. It repairs the beta.1
-- layout first (the notes in .bak.1, a plain copy in .bak), then folds
-- the parked notes into the divergent cloud copy: keepSafety writes
-- .bak.1, and without the repair it would overwrite the only copy with
-- the notes.
do
    local function put(path, text)
        local f = io.open(path, "wb"); f:write(text); f:close()
    end
    local function addNote(path, txt)
        local text = T.readFile(path) or ""
        put(path, (text:gsub("(<!%-%- tomedown:begin)", txt .. "\n\n%1", 1)))
    end
    local function exportNow()
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
    end
    local function has(s, path)
        return T.contains(T.readFile(path or MD_PATH) or "", s)
    end
    local function times(text, needle)
        local n, pos = 0, 1
        while true do
            local s = text:find(needle, pos, true)
            if not s then
                return n
            end
            n, pos = n + 1, s + #needle
        end
    end
    uploadSetup()
    store.tomedown.preserve = true
    store.tomedown.cloud_merge = true
    store.tomedown.covers = false
    NetworkMgr.connected = true
    remote_files, download_fails, downloads = {}, {}, {}
    BookList.registry[FILE].annotations = modernAnnotations()
    store.tomedown.exports = nil
    for __, p in ipairs({ MD_PATH, MD_PATH .. ".bak", MD_PATH .. ".bak.1", MD_PATH .. ".bak.2", MD_PATH .. ".bak.3" }) do
        os.remove(p)
    end
    exportNow()
    local seed = T.readFile(MD_PATH)
    remote_files[MD_NAME] = seed
    addNote(MD_PATH, "NOTA-KINDLE-24")

    -- offline: the zoned file is parked, the plain one goes in the queue
    NetworkMgr.connected = false
    store.tomedown.preserve = false
    exportNow()
    T.check(store.tomedown.pending_uploads
            and store.tomedown.pending_uploads[MD_PATH] == true,
        "24: the plain export waits in the upload queue")

    -- the beta.1 layout: the notes sit in .bak.1 behind a plain .bak
    local zoned = T.readFile(MD_PATH .. ".bak")
    os.remove(MD_PATH .. ".bak")
    put(MD_PATH .. ".bak", "PLAIN-LEGACY-24\n")
    put(MD_PATH .. ".bak.1", zoned)

    -- the cloud moved on and this device is back online: the flush runs
    -- before any export
    remote_files[MD_NAME] = seed:gsub(
        "(<!%-%- tomedown:begin body)", "NOTA-CLOUD-24\n\n%1", 1)
    NetworkMgr.connected = true
    store.tomedown.preserve = true
    resetUpload()
    plugin:reuploadAll(nil)
    UIManager:runPending()
    T.check(has("NOTA-CLOUD-24") and has("NOTA-KINDLE-24"),
        "24: the flush keeps the cloud note and the parked one")
    T.check(times(T.readFile(MD_PATH), "NOTA-KINDLE-24") == 1
            and times(T.readFile(MD_PATH), "NOTA-CLOUD-24") == 1,
        "24: each note is written once")
    T.check(has("NOTA-CLOUD-24", MD_PATH .. ".bak.1"),
        "24: the cloud copy is the safety copy")
    T.check(has("NOTA-KINDLE-24", MD_PATH .. ".bak"),
        "24: the notes found in .bak.1 came back into .bak")
    local pushed = false
    for __, u in ipairs(uploads) do
        if u.path == MD_PATH then
            pushed = true
        end
    end
    T.check(pushed, "24: the folded file goes up")
    store.tomedown.preserve = false
end


-- ---------------------------- 25. the copies kept beside a book, in its menu
--
-- A book that has copies beside its file gets a row that lists them, one
-- by one, and deletes one only after a question that says what it holds.
do
    local function wr(path, data)
        local f = io.open(path, "wb"); f:write(data); f:close()
    end
    local function exportNow()
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
    end
    local function backupRow()
        for __, group in ipairs(menu_items.tomedown.sub_item_table_func()) do
            if group.text and group.text:find("Current book", 1, true) then
                for __, row in ipairs(group.sub_item_table_func()) do
                    if row.text and row.text:find("Backup copies", 1, true) then
                        return row
                    end
                end
            end
        end
    end
    local function tap(item)
        item.callback(nil)
        UIManager:runPending()
        return ConfirmBox.last
    end
    for __, p in ipairs({ MD_PATH, MD_PATH .. ".bak", MD_PATH .. ".bak.1", MD_PATH .. ".bak.2", MD_PATH .. ".bak.3" }) do
        os.remove(p)
    end
    store.tomedown.preserve_books = nil
    store.tomedown.upload = false
    store.tomedown.exports = nil
    BookList.registry[FILE].annotations = modernAnnotations()

    store.tomedown.preserve = true;  exportNow()
    ui.document = { file = FILE }
    T.check(backupRow() == nil, "25: a book with no copy has no row for them")
    local md = T.readFile(MD_PATH) or ""
    wr(MD_PATH, (md:gsub("(<!%-%- tomedown:begin body)", "NOTE-Z\n\n%1", 1)))
    store.tomedown.preserve = false; exportNow()   -- parked in .bak, file plain
    wr(MD_PATH .. ".bak.1", "SAFETY-TEXT\n")

    local row = backupRow()
    T.check(row ~= nil, "25: the row is there once the book has copies")
    ui.document = nil
    store.lastfile = FILE
    T.check(backupRow() == nil,
        "25: and it needs an open book: not on the dashboard")
    store.lastfile = nil
    ui.document = { file = FILE }
    local items = row.sub_item_table_func()
    T.check(#items == 2 and T.contains(items[1].text, "Saved notes · ")
            and T.contains(items[2].text, "Latest snapshot · "),
        "25: the saved notes come first, the safety copy after it")
    T.check(type(items[1].mandatory) == "string"
            and items[1].mandatory:match("^%d%d%d%d%-%d%d%-%d%d$"),
        "25: each copy shows the day it was saved")

    -- the parked file is where the notes are while the book has no zone
    local box = tap(items[1])
    T.check(box and T.contains(box.text, "Saved notes · ")
            and T.contains(box.text, "when you turned Keep my notes off")
            and T.contains(box.text, "deletes those notes for good"),
        "25: the question names the copy and warns that the notes are in it")
    box.cancel_callback()
    T.check(T.fileExists(MD_PATH .. ".bak"),
        "25: keeping it leaves the copy where it is")

    -- the safety copy: other words, no warning, and nothing else goes
    box = tap(items[2])
    T.check(box and T.contains(box.text, "Latest snapshot · ")
            and not T.contains(box.text, "deletes those notes for good"),
        "25: the safety copy has its own question and no warning")
    local plain_before = T.readFile(MD_PATH)
    box.ok_callback()
    T.check(not T.fileExists(MD_PATH .. ".bak.1"),
        "25: deleting removes the copy")
    T.check(T.fileExists(MD_PATH .. ".bak")
            and T.readFile(MD_PATH) == plain_before,
        "25: and nothing else: the parked file and the book's file stay")

    -- with the zone back in the book, the parked file is no longer the
    -- only place the notes are: no warning
    store.tomedown.preserve = true;  exportNow()
    items = backupRow().sub_item_table_func()
    box = tap(items[1])
    T.check(box and not T.contains(box.text, "deletes those notes for good"),
        "25: with the notes back in the file the warning is not shown")
    box.ok_callback()
    T.check(not T.fileExists(MD_PATH .. ".bak"), "25: the last copy goes")
    T.check(T.contains(T.readFile(MD_PATH) or "", "NOTE-Z"),
        "25: and the notes in the book's file are untouched")
    T.check(backupRow() == nil,
        "25: with no copy left the row is gone")
    -- a plain .bak, left by a version before the markers, is an older
    -- copy: it says so and carries no warning about the notes
    wr(MD_PATH .. ".bak", "OLD-TEXT\n")
    local older = backupRow()
    T.check(older ~= nil, "25: a plain .bak brings the row back")
    items = older.sub_item_table_func()
    T.check(#items == 1 and T.contains(items[1].text, "Older copy · "),
        "25: a plain .bak is listed as an older copy")
    box = tap(items[1])
    T.check(box and T.contains(box.text, "A copy kept by an earlier version")
            and not T.contains(box.text, "deletes those notes for good"),
        "25: the older copy says what it is and carries no warning")
    box.ok_callback()
    T.check(not T.fileExists(MD_PATH .. ".bak") and backupRow() == nil,
        "25: deleting the older copy leaves no row")
    ui.document = nil
    store.tomedown.preserve = false
end

-- ----------------- 26. imported book info, end to end
--
-- The metadata a book carries in KOReader is opt-in: a normal export
-- must stay byte for byte the 1.2.0 file. Once imported, the fields are
-- written and owned; removing them takes them out again without
-- touching the note, the reader's zone or the tags.
do
    local DataStorage = require("datastorage")
    local DocSettings = require("docsettings")
    local SQ3 = require("lua-ljsqlite3/init")
    local shared = require("tomedown_shared")
    local DATA = DataStorage:getSettingsDir()
    local COLLECTION = DATA .. "/collection.lua"

    local function wr(path, content)
        local f = assert(io.open(path, "wb"))
        f:write(content)
        f:close()
    end

    -- a clean slate for this section: no import flags, no tag choices,
    -- no stored hashes and no sidecar cache from the earlier tests
    DocSettings.reset()
    SQ3.reset()
    store.tomedown.book_tags = nil
    store.tomedown.bookinfo_imported = nil
    store.tomedown.bookinfo_auto = nil
    store.tomedown.bookinfo_dates = nil
    store.tomedown.bookinfo_snapshot = nil
    store.tomedown.bookinfo_removal = nil
    store.tomedown.exports = nil
    store.tomedown.preserve = true
    shared.setBookExclusion(FILE2, nil)

    local START = os.time({ year = 2026, month = 9, day = 10, hour = 12 })
    local START_DATE = os.date("%Y-%m-%d", START)
    BookList.registry[FILE].doc_props = {
        title = "The Three Impostors",
        authors = "Arthur Machen",
        keywords = "Horror, Gotico",
    }
    BookList.registry[FILE].summary = {
        rating = 4,
        note = "Bello\n\ne davvero intenso.",
        status = "complete",
        modified = "2026-10-01",
    }
    BookList.registry[FILE].partial_md5_checksum = "abc123"
    SQ3.books = { ["abc123"] = { id = 7, start = START } }
    wr(DATA .. "/statistics.sqlite3", "")
    DocSettings.setCustomProps(FILE, { keywords = "Horror, Gotico" })
    wr(COLLECTION, "return {\n"
        .. '  ["Fantascienza"] = { { file = "' .. FILE .. '" } },\n'
        .. '  ["Preferiti"] = { { file = "' .. FILE .. '" } },\n'
        .. "}\n")

    os.remove(MD_PATH)
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local baseline = T.readFile(MD_PATH) or ""
    T.check(baseline ~= "", "26: the baseline book is exported")
    for __, key in ipairs({ "published:", "rating:", "review:",
            "date_started:", "date_finished:", "collections:" }) do
        T.check(not baseline:find(key, 1, true),
            "26: a normal export carries no imported field: " .. key)
    end
    T.check(not T.contains(baseline, "Fantascienza")
            and not baseline:find("collections:", 1, true),
        "26: the imported collections do not leak into a normal export")
    T.check(T.contains(baseline, "  - Horror"),
        "26: the book's own keywords still tag a normal export")
    local baseline_hash = store.tomedown.exports[FILE].hash

    -- the same export again, with only_updated: nothing to rewrite. The
    -- metadata is there in KOReader, but the book was never imported.
    plugin:runExport({ FILE }, { only_updated = true })
    UIManager:runPending()
    T.check(T.readFile(MD_PATH) == baseline,
        "26: a second run leaves the normal book byte for byte")
    T.check(store.tomedown.exports[FILE].hash == baseline_hash,
        "26: and the 1.2.0 fingerprint is unchanged")
    T.check(T.contains(Notification.last_text or "", "1 files unchanged, skipped"),
        "26: the book was skipped, not rewritten: "
            .. tostring(Notification.last_text))

    -- the reader's own text in the file must survive the import
    baseline = baseline:gsub("(exported: [^\n]+\n)", '%1mood: "cupo"\n', 1)
    baseline = baseline:gsub("(<!%-%- tomedown:begin body)",
        "Nota del lettore.\n\n%1", 1)
    wr(MD_PATH, baseline)
    shared.setBookOverride(FILE, "published", "1999-05")

    ui.document = { file = FILE }
    local current = plugin:genCurrentBookMenu()
    T.check(current[2] and current[2].text == "Book info",
        "26: Current book holds the Book info submenu")
    local book_info_menu = current[2].sub_item_table_func()
    local import_row
    for __, row in ipairs(book_info_menu) do
        if row.text == "Import book info" then
            import_row = row
        end
    end
    T.check(import_row ~= nil, "26: the open book offers the import inside Book info")
    ConfirmBox.last = nil
    local live_info_menu = { item_table = book_info_menu, updateItems = function() end }
    import_row.callback(live_info_menu)
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "", "The Three Impostors.epub")
            and T.contains(ConfirmBox.last.text or "", "Your notes are kept"),
        "26: the import asks first and names the book")
    T.check(ConfirmBox.last and ConfirmBox.last.ok_text == "Import",
        "26: the import has its own ok label")
    ConfirmBox.last.ok_callback()
    UIManager:runPending()

    T.check(shared.getBookImported(FILE), "26: the book is imported")
    local imported = T.readFile(MD_PATH) or ""
    T.check(T.contains(imported, 'published: "1999-05"'),
        "26: the publication date is written")
    T.check(T.contains(imported, "rating: 4"), "26: the rating is written")
    T.check(T.contains(imported, 'review: "Bello e davvero intenso."'),
        "26: the review is folded to one line")
    T.check(T.contains(imported, "date_started: " .. START_DATE),
        "26: the start date comes from the statistics")
    T.check(T.contains(imported, "date_finished: 2026-10-01"),
        "26: the finish date comes from the completed summary")
    T.check(T.contains(imported,
            "collections:\n  - Fantascienza\n  - Preferiti"),
        "26: the collections are written sorted")
    T.check(T.contains(imported, "  - Horror")
            and T.contains(imported, "  - Gotico"),
        "26: the shared keywords become tags")
    T.check(T.contains(imported, "Nota del lettore."),
        "26: the reader's zone is kept through the import")
    T.check(T.contains(imported, 'mood: "cupo"'),
        "26: the reader's own frontmatter key is kept")
    T.check(T.contains(imported, "nota utente"),
        "26: the highlights and their notes are still there")
    T.check(shared.getBookInfoSnapshot(FILE) ~= nil,
        "26: the import stores the automatic-update snapshot")
    local imported_index = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(imported_index, "★★★★☆"),
        "26: the imported rating appears as stars in the index")

    local after_import = plugin:genBookInfoMenu(FILE)
    local rating_row, dates_row
    for __, row in ipairs(after_import) do
        if type(row.text_func) == "function"
                and T.contains(row.text_func(), "Rating:") then
            rating_row = row
        end
        if row.text == "Dates" then
            dates_row = row
        end
    end
    T.check(rating_row ~= nil
            and rating_row.text_func() == "Rating: 4/5",
        "26: the open book shows the imported rating")
    T.check(dates_row ~= nil, "26: the Dates submenu has no ellipsis")

    -- removal: the imported fields go, the note, the reader's text and
    -- the tags stay, and Tomedown stops managing the book
    local remove_row
    for __, row in ipairs(after_import) do
        if row.text and row.text:find("Remove imported", 1, true) then
            remove_row = row
        end
    end
    T.check(remove_row ~= nil, "26: the imported book offers the removal")
    ConfirmBox.last = nil
    remove_row.callback(nil)
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "",
                "The note and its tags stay"),
        "26: the removal says what is kept")
    T.check(ConfirmBox.last and ConfirmBox.last.ok_text == "Remove",
        "26: the removal has its own ok label")
    ConfirmBox.last.ok_callback()
    UIManager:runPending()

    T.check(not shared.getBookImported(FILE),
        "26: the book is no longer managed")
    T.check(shared.getBookInfoSnapshot(FILE) == nil,
        "26: the snapshot is gone")
    T.check(shared.getBookOverride(FILE, "published") == nil,
        "26: the date overrides are gone")
    local removed = T.readFile(MD_PATH) or ""
    for __, key in ipairs({ "published:", "rating:", "review:",
            "date_started:", "date_finished:", "collections:", "tomedown_book_tags:" }) do
        T.check(not removed:find(key, 1, true),
            "26: the removal deletes the imported field: " .. key)
    end
    T.check(T.contains(removed, "Nota del lettore."),
        "26: the reader's zone survives the removal")
    T.check(T.contains(removed, 'mood: "cupo"'),
        "26: the reader's key survives the removal")
    T.check(T.contains(removed, "nota utente"),
        "26: the highlights and notes survive the removal")
    T.check(T.contains(removed, "  - Horror")
            and T.contains(removed, "  - Gotico"),
        "26: the tags survive the removal")
    local kept_tags = shared.getBookTags(FILE)
    T.check(kept_tags and (kept_tags[1] == "Horror"
            or kept_tags[1] == "Gotico") and #kept_tags == 2,
        "26: the tags become the book's own chosen list")
    local props = DocSettings.getCustomProps(FILE)
    T.check(props and props.keywords == "Horror, Gotico",
        "26: the shared keywords are untouched")

    -- bulk import: its own confirmation, only the books it may write,
    -- and the excluded book is left exactly as it was
    BookList.registry[FILE3].summary = { rating = 5, status = "reading" }
    store.tomedown.bookinfo_imported = nil
    store.tomedown.bookinfo_auto_import = nil
    store.tomedown.bookinfo_opt_out = nil
    store.tomedown.bookinfo_dates = nil
    store.tomedown.bookinfo_snapshot = nil
    store.tomedown.bookinfo_removal = nil
    plugin:runExport({ FILE2 }, { force = true })
    UIManager:runPending()
    local file2_before = T.readFile(DIR .. "/N_A - LibroVecchio.md") or ""
    T.check(file2_before ~= "", "26: the excluded book has a note to keep")
    shared.setBookExclusion(FILE2, "none")
    store.tomedown.exports[FILE2].hash = nil

    local bookinfo_group = plugin:genSettingsMenu()[4]
    T.check(bookinfo_group.text == "\xEF\x81\x9A  Book info",
        "26: the Book info group keeps its glyph")
    local bookinfo_rows = bookinfo_group.sub_item_table
    T.check(#bookinfo_rows == 3, "26: three rows in the Book info group")
    T.check(bookinfo_rows[1].text == "Auto-import book info for new books"
            and bookinfo_rows[1].checked_func() == false,
        "26: auto-import book info is off by default")
    T.check(bookinfo_rows[2].text == "Update book info automatically"
            and bookinfo_rows[2].checked_func() == true,
        "26: automatic updates are on by default")
    T.check(bookinfo_rows[3].text == "\xEF\x80\xAD  Import book info for all books…",
        "26: the bulk import has its own glyph: "
            .. bookinfo_rows[3].text)
    -- opt out FILE3 before bulk import to verify bulk respects opt-out
    shared.setBookInfoOptOut(FILE3, true)
    local closed = false
    ConfirmBox.last = nil
    bookinfo_rows[3].callback({ closeMenu = function()
        closed = true
    end })
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "", "all 1 books"),
        "26: the bulk import skips excluded and opted-out books")
    shared.setBookInfoOptOut(FILE3, false)
    ConfirmBox.last = nil
    bookinfo_rows[3].callback({ closeMenu = function()
        closed = true
    end })
    T.check(ConfirmBox.last ~= nil
            and T.contains(ConfirmBox.last.text or "", "all 2 books"),
        "26: the bulk import asks first and skips the excluded book")
    T.check(ConfirmBox.last and ConfirmBox.last.ok_text == "Import all",
        "26: the bulk import has its own ok label")
    ConfirmBox.last.ok_callback()
    UIManager:runPending()
    T.check(closed, "26: the menu closes before the bulk export")

    T.check(shared.getBookImported(FILE), "26: the first book is imported again")
    T.check(shared.getBookImported(FILE3), "26: the third book is imported")
    T.check(not shared.getBookImported(FILE2),
        "26: the excluded book is not imported")
    local bulk = T.readFile(DIR .. "/Autore X - Senza Meta.md") or ""
    T.check(T.contains(bulk, "rating: 5"),
        "26: the bulk import writes the imported fields")
    T.check(not T.contains(bulk, "date_finished:"),
        "26: a book still being read has no finish date")
    T.check(T.readFile(DIR .. "/N_A - LibroVecchio.md") == file2_before,
        "26: the excluded book's note is untouched")
    T.check(store.tomedown.exports[FILE2].hash == nil,
        "26: and it was not recorded as exported")
    T.check(T.contains(Notification.last_text or "", "2 files exported"),
        "26: only the imported books are written: "
            .. tostring(Notification.last_text))

    -- global auto-import on export respects opt-out
    store.tomedown.bookinfo_imported = nil
    store.tomedown.bookinfo_opt_out = nil
    store.tomedown.bookinfo_snapshot = nil
    shared.setBookInfoOptOut(FILE3, true)
    bookinfo_rows[1].callback()
    T.check(shared.getAutoImportBookInfo() == true,
        "26: auto-import toggle enables bookinfo_auto_import")
    plugin:runExport({ FILE, FILE3 }, { only_updated = true })
    UIManager:runPending()
    T.check(shared.getBookImported(FILE) == true,
        "26: auto-import imports non-opted-out book on export")
    T.check(shared.getBookImported(FILE3) == false,
        "26: auto-import skips opted-out book on export")
    -- hidden book info field does not change export hash when its value moves
    plugin.book_cache = {}
    local hash_before = plugin:buildBook(FILE).hash
    shared.setFrontmatterKeyEnabled("rating", false, FILE)
    plugin.book_cache = {}
    local hash_hidden_1 = plugin:buildBook(FILE).hash
    local prev_summary = BookList.registry[FILE].summary
    BookList.registry[FILE].summary = {
        rating = 1,
        note = prev_summary and prev_summary.note,
        status = prev_summary and prev_summary.status,
        modified = prev_summary and prev_summary.modified,
    }
    plugin.book_cache = {}
    local hash_hidden_2 = plugin:buildBook(FILE).hash
    T.check(hash_hidden_1 ~= hash_before and hash_hidden_1 == hash_hidden_2,
        "26: hiding rating masks it in bookinfoMeta hash")
    BookList.registry[FILE].summary = prev_summary
    shared.setBookStyleOverride(FILE, "fm_hidden", nil)
    shared.setAutoImportBookInfo(false)

    ui.document = nil
    os.remove(COLLECTION)
    os.remove(DATA .. "/statistics.sqlite3")
    SQ3.reset()
    store.tomedown.preserve = false
    store.tomedown.bookinfo_imported = nil
    store.tomedown.bookinfo_auto_import = nil
    store.tomedown.bookinfo_opt_out = nil
    store.tomedown.bookinfo_dates = nil
    store.tomedown.bookinfo_snapshot = nil
    store.tomedown.bookinfo_removal = nil
    store.tomedown.book_tags = nil
    shared.setBookExclusion(FILE2, nil)
end

-- ------------------------------------------- 27. universal Markdown (v1.4.0)
do
    local shared = require("tomedown_shared")
    local function wr(p, s)
        local f = io.open(p, "wb")
        f:write(s)
        f:close()
    end
    cleanDir()
    resetUpload()
    store = {}
    store.tomedown = {}
    BookList.registry[FILE].annotations = modernAnnotations()
    BookList.registry[FILE].doc_props = {
        title = "The Three Impostors",
        authors = "Arthur Machen",
    }

    -- 1. Stable identity: once exported, changing title/author or template
    --    keeps the existing file name so user notes are never orphaned.
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(store.tomedown.exports[FILE]
            and store.tomedown.exports[FILE].base == BASE,
        "27: initial export records base: "
            .. tostring(store.tomedown.exports[FILE]
                and store.tomedown.exports[FILE].base))
    BookList.registry[FILE].doc_props.title = "The Three Impostors (Revised)"
    shared.setFilenameTemplate("%T (%A)")
    plugin.book_cache = nil
    local rebuilt = plugin:buildBook(FILE)
    T.check(rebuilt and rebuilt.base == BASE,
        "27: stable identity keeps the recorded base after metadata/template change: "
            .. tostring(rebuilt and rebuilt.base))

    -- 2. New book uses the active template, and case-insensitive collisions
    --    get a numeric suffix (_2).
    BookList.registry[FILE].doc_props.title = "The Three Impostors"
    store.tomedown.exports = {}
    shared.setFilenameTemplate("%T (%A)")
    plugin.book_cache = nil
    local b_tpl = plugin:buildBook(FILE)
    T.check(b_tpl and b_tpl.base == "The Three Impostors (Arthur Machen)",
        "27: new book uses %T (%A) template: " .. tostring(b_tpl and b_tpl.base))
    store.tomedown.exports["/other/book.epub"] = {
        base = "the three impostors (arthur machen)",
    }
    plugin.book_cache = nil
    local b_coll = plugin:buildBook(FILE)
    T.check(b_coll and b_coll.base == "The Three Impostors (Arthur Machen)_2",
        "27: case-insensitive collision gets _2 suffix: "
            .. tostring(b_coll and b_coll.base))

    -- 3. Subfolder organization (offline + cloud) + Standard Markdown links
    --    + Footnotes
    cleanDir()
    uploadSetup()
    shared.setFilenameTemplate("%A - %T")
    shared.setFolderLayout("author")
    shared.setIndexLinks("markdown")
    shared.setNoteStyle("footnote")
    NetworkMgr.connected = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()

    local sub_rel = "Arthur Machen/" .. BASE .. ".md"
    local sub_md = T.readFile(DIR .. "/" .. sub_rel)
    T.check(sub_md ~= nil, "27: book exported inside author subfolder")
    T.check(T.contains(sub_md or "", "[^1]: nota utente"),
        "27: footnote rendered in exported book note")
    local idx_md = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(idx_md,
            "[The Three Impostors](Arthur%20Machen/Arthur%20Machen%20-%20The%20Three%20Impostors.md)"),
        "27: index uses standard markdown link pointing to subfolder")
    local made_author_folder = false
    for __, cf in ipairs(created_folders) do
        if cf.name == "Arthur Machen" then
            made_author_folder = true
        end
    end
    T.check(made_author_folder,
        "27: cloud upload created remote author subfolder via createFolder")

    shared.setFolderLayout("flat")
    shared.setIndexLinks("wikilink")
    shared.setNoteStyle("inline")

    -- 4. Reading Digest (00 - Reading Digest.md): manual menu action and
    --    automatic with_digest setting, both offline and with cloud upload.
    cleanDir()
    uploadSetup()
    NetworkMgr.connected = true
    plugin:exportDigest(nil)
    UIManager:runPending()
    local digest_path = DIR .. "/00 - Reading Digest.md"
    local digest_md = T.readFile(digest_path)
    T.check(digest_md ~= nil, "27: manual exportDigest creates 00 - Reading Digest.md")
    T.check(T.contains(digest_md or "", 'title: "Reading digest"'),
        "27: digest frontmatter title")
    T.check(T.contains(digest_md or "", "> Prima frase."),
        "27: digest includes book highlights")
    T.check(#uploads == 1 and uploads[1].path == digest_path,
        "27: manual exportDigest uploads 00 - Reading Digest.md when cloud is enabled")

    cleanDir()
    resetUpload()
    store.tomedown.upload = false
    store.tomedown.with_digest = true
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    T.check(T.fileExists(digest_path),
        "27: with_digest=true generates 00 - Reading Digest.md automatically during runExport")
    store.tomedown.with_digest = nil
end

-- ==========================================================================
-- 28. Multi-slot safety backup rotation (.bak.1 -> .bak.2 -> .bak.3)
--     and frontmatter field customization (hide & reorder)
-- ==========================================================================
do
    local shared = require("tomedown_shared")
    local function wr(p, s)
        local f = io.open(p, "wb")
        f:write(s)
        f:close()
    end
    cleanDir()
    resetUpload()
    store.tomedown = {
        local_dir = DIR,
        with_index = false,
        preserve = true,
    }
    plugin:runExport({ FILE }, {})
    UIManager:runPending()

    do
    -- Edit 1 inside generated region -> saved to .bak.1
    local md1 = T.readFile(MD_PATH):gsub("> Prima frase%.", "> Edit dentro blocco 1.", 1)
    wr(MD_PATH, md1)
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    T.check(T.readFile(MD_PATH .. ".bak.1") == md1,
        "28: first edited region is backed up in .bak.1")

    -- Edit 2 inside generated region -> .bak.1 rotates to .bak.2, new copy in .bak.1
    local md2 = T.readFile(MD_PATH):gsub("> Prima frase%.", "> Edit dentro blocco 2.", 1)
    wr(MD_PATH, md2)
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    T.check(T.readFile(MD_PATH .. ".bak.1") == md2,
        "28: second edited region is backed up in .bak.1")
    T.check(T.readFile(MD_PATH .. ".bak.2") == md1,
        "28: first safety copy was rotated to .bak.2 instead of being overwritten")

    -- Edit 3 inside generated region -> rotates to .bak.3
    local md3 = T.readFile(MD_PATH):gsub("> Prima frase%.", "> Edit dentro blocco 3.", 1)
    wr(MD_PATH, md3)
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    T.check(T.readFile(MD_PATH .. ".bak.1") == md3
            and T.readFile(MD_PATH .. ".bak.2") == md2
            and T.readFile(MD_PATH .. ".bak.3") == md1,
        "28: three consecutive edits are preserved across .bak.1, .bak.2 and .bak.3")

    local copies = plugin:bookBackups(FILE)
    T.check(#copies == 3, "28: bookBackups lists all three safety slots")

    -- Frontmatter customization via Export -> Frontmatter fields menu
    local settings_menu = plugin:genSettingsMenu()
    local fm_menu = settings_menu[1].sub_item_table[5]
    T.check(fm_menu and fm_menu.text == "Frontmatter fields",
        "28: Frontmatter fields submenu in Settings -> Export")
    local fm_rows = fm_menu.sub_item_table
    T.check(#fm_rows == 14,
        "28: 1 YAML toggle + 9 hideable fields + Book info fields + last_read + Custom fields + order entry")
    T.check(fm_rows[11].key == "bookinfo_fields"
            and fm_rows[12].key == "last_read"
            and fm_rows[12].checked_func() == false,
        "28: Book info fields submenu and opt-in last_read toggle appear before Custom fields")
    T.check(fm_rows[13].key == "custom"
            and fm_rows[13].text == "Custom fields"
            and fm_rows[13].checked_func() == false,
        "28: Custom fields is unchecked by default and named cleanly")

    -- Toggle off 'progress' and 'special' via menu callbacks
    local prog_row = fm_rows[10]
    local spec_row = fm_rows[8]
    T.check(prog_row.key == "progress" and prog_row.checked_func() == true,
        "28: progress enabled by default")
    prog_row.callback()
    spec_row.callback()
    T.check(prog_row.checked_func() == false and spec_row.checked_func() == false,
        "28: progress and special disabled after callback")

    -- Guard-rail: attempting to disable 'tomedown' is ignored
    shared.setFrontmatterKeyEnabled("tomedown", false)
    T.check(shared.isFrontmatterKeyEnabled("tomedown") == true,
        "28: tomedown key cannot be disabled")

    -- Custom frontmatter order via ReorderPopup
    local order_row = fm_rows[14]
    local pop = order_row.callback()
    T.check(pop ~= nil and type(pop._rows) == "table",
        "28: Frontmatter key order opens ReorderPopup")
    local function findPopRow(id)
        for __, r in ipairs(pop._rows) do
            if r.id == id then
                return r
            end
        end
    end
    findPopRow("tags").on_top(pop)
    findPopRow("status").on_top(pop)
    findPopRow("status").on_down(pop)
    pop:onClose()
    local saved_order = shared.getFrontmatterOrder()
    T.check(saved_order and saved_order[1] == "tags" and saved_order[2] == "status",
        "28: frontmatter order saved from popup")

    -- Export with Preserve ON: stale 'progress:' and 'special:' are removed from disk note
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local exported_md = T.readFile(MD_PATH) or ""
    T.check(T.contains(exported_md, 'tomedown: "1.0"')
            and not T.contains(exported_md, "\nprogress:")
            and not T.contains(exported_md, "\nspecial:"),
        "28: hidden progress and special keys are removed from preserved note")
    local pos_tags = exported_md:find("\ntags:\n", 1, true)
    local pos_title = exported_md:find('\ntitle: "The Three Impostors"\n', 1, true)
    T.check(pos_tags and pos_title and pos_tags < pos_title,
        "28: custom frontmatter order applied in exported note")

    -- Export format: Both (.md and .txt) + chapter_headings + highlight_details
    shared.setExportFormat("both")
    shared.setChapterHeadings("h2")
    shared.setHighlightDetails("page_only")
    plugin:invalidateExportHashes()
    plugin:runExport({ FILE }, {})
    UIManager:runPending()
    local TXT_PATH = DIR .. "/" .. BASE .. ".txt"
    T.check(T.fileExists(TXT_PATH), "28: export_format = both writes .txt alongside .md")
    local exported_txt = T.readFile(TXT_PATH) or ""
    T.check(T.contains(exported_txt, "The Three Impostors")
            and T.contains(exported_txt, "Prima frase."),
        "28: .txt file contains title and highlights")
    local exported_h2_md = T.readFile(MD_PATH) or ""
    T.check(T.contains(exported_h2_md, "\n## Capitolo I\n")
            and T.contains(exported_h2_md, "- **p. 10**\n"),
        "28: chapter_headings = h2 and highlight_details = page_only applied")

    -- Automatic transition to .txt (parks .md into .bak, excludes from index)
    do
        shared.setSetting("with_index", true)
        shared.setExportFormat("txt")
        plugin:invalidateExportHashes()
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        T.check(not T.fileExists(MD_PATH),
            "28: switching to txt removes .md from active vault")
        T.check(T.fileExists(MD_PATH .. ".bak"),
            "28: switching to txt parks .md safely into .md.bak")
        T.check(T.fileExists(TXT_PATH),
            "28: switching to txt writes .txt file")
        local index_txt_mode = T.readFile(DIR .. "/" .. INDEX_NAME) or ""
        T.check(not T.contains(index_txt_mode, "The Three Impostors"),
            "28: index excludes book when in txt-only mode")

        -- Switching back to .md (restores from .bak, removes leftover .txt, cleans .bak, re-includes in index)
        shared.setExportFormat("md")
        plugin:invalidateExportHashes()
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        T.check(T.fileExists(MD_PATH),
            "28: switching back to md restores .md file")
        T.check(not T.fileExists(TXT_PATH),
            "28: switching back to md cleans up leftover .txt")
        T.check(T.fileExists(MD_PATH .. ".bak"),
            "28: .md.bak is kept safe beside the restored .md")
        local index_md_mode = T.readFile(DIR .. "/" .. INDEX_NAME) or ""
        T.check(T.contains(index_md_mode, "The Three Impostors"),
            "28: index re-includes book when restored to md")
        shared.setSetting("with_index", false)
    end

    -- Reset settings
    shared.setFrontmatterKeyEnabled("progress", true)
    shared.setFrontmatterKeyEnabled("special", true)
    shared.setFrontmatterOrder("")
    shared.setExportFormat("md")
    shared.setChapterHeadings("h1")
    shared.setHighlightDetails("page_date")
    T.check(shared.getFrontmatterHidden() == nil and shared.getFrontmatterOrder() == nil,
        "28: frontmatter settings reset cleanly to nil")
    end

    -- Per-book style overrides via Current book -> Format & layout
    ui.document = { file = FILE }
    local cur_menu = plugin:genCurrentBookMenu()
    local style_row = cur_menu[#cur_menu]
    T.check(style_row and style_row.text == "Format & layout",
        "28: Format & layout is the last row in Current book menu")
    local bstyle = style_row.sub_item_table_func()
    T.check(#bstyle == 7,
        "28: Format & layout fits on 1 Kindle page (7 rows: format, md style, Notes & highlights, Book page, YAML, Frontmatter fields, Reset)")
    T.check(bstyle[2].mandatory_func() == "Global",
        "28: markdown_style starts on Global")
    T.check(bstyle[3].key == "book_notes_highlights" and bstyle[3].text == "Notes & highlights" and bstyle[3].mandatory_func() == "Global",
        "28: Notes & highlights group is present and starts on Global")
    T.check(bstyle[4].key == "book_card_sections" and bstyle[4].text == "Book page" and bstyle[4].mandatory_func() == "Global",
        "28: Book page group is present and starts on Global")
    T.check(bstyle[6].text == "Frontmatter fields" and bstyle[6].mandatory_func() == "Global",
        "28: Frontmatter fields row is present and starts on Global")
    T.check(bstyle[7].enabled_func() == false,
        "28: Reset to global style settings disabled when no overrides exist")

    local bnh = bstyle[3].sub_item_table_func()
    T.check(#bnh == 14
            and bnh[1].key == "special_marker"
            and bnh[2].key == "highlight_details"
            and bnh[3].key == "highlight_context"
            and bnh[4].key == "block_ids"
            and bnh[5].key == "callout"
            and bnh[6].key == "note_style"
            and bnh[7].key == "highlight_separator"
            and bnh[8].key == "list_item_highlights"
            and bnh[9].key == "chapter_headings"
            and bnh[10].key == "include_bookmarks"
            and bnh[11].key == "highlight_color"
            and bnh[13].key == "include_handwritten"
            and bnh[14].key == "handwritten_page_snippet",
        "28: Current book -> Notes & highlights omits Board in note when Ink Away is absent")
    ui.paging = {}
    local paged_bstyle = plugin:genBookStyleMenu(FILE)
    local paged_bnh = paged_bstyle[3].sub_item_table_func()
    T.check(#paged_bnh == 15 and paged_bnh[15].key == "snapshot_mode",
        "28: Current book -> Notes & highlights shows snapshot_mode on paged books")
    ui.paging = nil
    ui[#ui + 1] = { name = "inkaway" }
    local ia_bstyle = plugin:genBookStyleMenu(FILE)
    local ia_bnh = ia_bstyle[3].sub_item_table_func()
    T.check(#ia_bnh == 15
            and ia_bnh[15].text_func() == "Board in note: Board section"
            and #ia_bnh[15].sub_item_table == 7,
        "28: Current book -> Notes & highlights appends Board in note when Ink Away is present")
    ui[#ui] = nil

    -- Pin FILE to chapter_headings = "none", highlight_details = "none", include_bookmarks = true,
    -- block_ids = true, and special_marker = "highlight" via submenu callbacks
    bnh[9].sub_item_table[5].callback() -- chapter_headings = "none"
    bnh[2].sub_item_table[5].callback() -- highlight_details = "none"
    bnh[10].sub_item_table[2].callback() -- include_bookmarks = true
    bnh[4].sub_item_table[2].callback() -- block_ids = true
    bnh[1].sub_item_table[4].callback() -- special_marker = "highlight" (==text==)
    -- Pin FILE to hide progress in frontmatter via Frontmatter fields
    bstyle[6].sub_item_table[10].callback() -- progress toggled off
    T.check(shared.isFrontmatterKeyEnabled("progress", FILE) == false
            and shared.isFrontmatterKeyEnabled("progress") == true,
        "28: progress hidden for FILE only, global still enabled")
    T.check(bstyle[3].mandatory_func() == "Custom"
            and bnh[9].mandatory_func() == "Custom"
            and bnh[10].mandatory_func() == "Custom"
            and bnh[4].mandatory_func() == "Custom"
            and bnh[1].mandatory_func() == "Custom"
            and bstyle[6].mandatory_func() == "Custom"
            and bstyle[7].enabled_func() == true,
        "28: mandatory shows Custom on Notes & highlights + Frontmatter fields and Reset is enabled")

    plugin:runExport({ FILE, FILE2 }, { force = true })
    UIManager:runPending()
    local file1_md = T.readFile(MD_PATH) or ""
    local file2_base = (store.tomedown.exports[FILE2] or {}).base
    local file2_md = T.readFile(DIR .. "/" .. file2_base .. ".md") or ""
    T.check(not T.contains(file1_md, "# Capitolo I")
            and not T.contains(file1_md, "**p. 10**")
            and T.contains(file1_md, "Segnalibro di pagina")
            and T.contains(file1_md, " ^hl-")
            and not T.contains(file1_md, "progress:"),
        "28: FILE uses per-book override (no chapter headings, no highlight details, page bookmarks enabled, per-book block IDs, no progress)")
    T.check(T.contains(file2_md, "**p. 3**")
            and not T.contains(file2_md, " ^hl-")
            and T.contains(file2_md, "status:"),
        "28: FILE2 still uses global settings (page and date details, no block IDs, status enabled): base="
            .. tostring(file2_base) .. " md=" .. tostring(file2_md))

    -- If YAML frontmatter is set to Disabled, Frontmatter fields row disappears
    bstyle[5].sub_item_table[3].callback() -- fm_enabled = false
    local bstyle_disabled = style_row.sub_item_table_func()
    T.check(#bstyle_disabled == 6 and bstyle_disabled[6].key == "reset_book_style",
        "28: Frontmatter fields row disappears when YAML frontmatter is disabled")
    bstyle[5].sub_item_table[1].callback() -- reset to global (enabled)

    -- Reset FILE back to global settings
    bstyle[7].callback()
    T.check(bstyle[3].mandatory_func() == "Global"
            and bstyle[4].mandatory_func() == "Global"
            and bstyle[6].mandatory_func() == "Global"
            and bstyle[7].enabled_func() == false,
        "28: Reset to global style settings clears all overrides for FILE")

    do
        -- Markdown style row in Global Export is disabled with mandatory reason whenever Export format is 'txt', enabled for 'md' and 'both'
        local g_files = plugin:genSettingsMenu()[1].sub_item_table_func()
        T.check(#g_files == 10
                and g_files[2].text_func():find("Markdown style", 1, true)
                and g_files[2].enabled_func() == true
                and g_files[2].mandatory_func() == nil,
            "28: Global Export menu enables Markdown style when export_format is md")
        g_files[1].sub_item_table[2].callback() -- txt
        T.check(#g_files == 10
                and g_files[2].enabled_func() == false
                and g_files[2].mandatory_func() == "Not used with .txt",
            "28: Global Export menu disables Markdown style with reason when export_format switches to txt")
        g_files[1].sub_item_table[3].callback() -- both
        T.check(#g_files == 10
                and g_files[2].enabled_func() == true
                and g_files[2].mandatory_func() == nil,
            "28: Global Export menu re-enables Markdown style when export_format switches to both")
        g_files[1].sub_item_table[1].callback() -- back to md

        -- Per-book: export_format = txt hides markdown_style; 'both' shows it again
        bstyle[1].sub_item_table[3].callback() -- txt
        T.check(#bstyle == 6 and bstyle[2].key ~= "markdown_style",
            "28: Per-book Format & layout hides markdown_style when export_format is txt")
        bstyle[1].sub_item_table[4].callback() -- both
        T.check(#bstyle == 7 and bstyle[2].key == "markdown_style",
            "28: Per-book Format & layout shows markdown_style when export_format is both")
        bstyle[7].callback() -- reset FILE overrides
    end

    do
        -- Test Custom Frontmatter fields: progressive disclosure, global -> per-book checkboxes, and book-only custom fields
        local global_fm_rows = plugin:genSettingsMenu()[1].sub_item_table[5].sub_item_table
        T.check(#global_fm_rows == 14 and global_fm_rows[13].key == "custom"
                and global_fm_rows[13].checked_func() == false,
            "28: Custom fields starts unchecked with 14 rows")
        -- Check 'Custom fields' in Global -> 'Custom frontmatter fields…' appears in place
        global_fm_rows[13].callback()
        T.check(global_fm_rows[13].checked_func() == true
                and #global_fm_rows == 15
                and global_fm_rows[14].key == "edit_custom",
            "28: checking Custom fields reveals Custom frontmatter fields… in place")
        local cf_dlg = global_fm_rows[14].callback()
        cf_dlg:setText("genre: sci-fi\nproject: test")
        cf_dlg:simulateSave()
        T.check(#global_fm_rows == 17
                and global_fm_rows[14].key == "genre"
                and global_fm_rows[15].key == "project",
            "28: saving global custom fields adds individual checkboxes in Global menu")

        -- Open Current book -> Format & layout -> Frontmatter fields: global custom keys appear as checkboxes
        local book_fm_rows = plugin:genBookStyleMenu(FILE)[6].sub_item_table
        T.check(book_fm_rows[11].key == "genre" and book_fm_rows[11].checked_func() == true
                and book_fm_rows[12].key == "project" and book_fm_rows[12].checked_func() == true,
            "28: global custom keys appear as checkboxes in Current book -> Frontmatter fields")
        -- Uncheck 'project' for FILE only
        book_fm_rows[12].callback()
        T.check(shared.isFrontmatterKeyEnabled("project", FILE) == false
                and shared.isFrontmatterKeyEnabled("project") == true,
            "28: unchecking a global custom key in Current book disables it for FILE only")

        -- Enable book-specific Custom fields in Current book and add 'doi: 10.1234/test'
        T.check(book_fm_rows[15].key == "custom" and book_fm_rows[15].checked_func() == false,
            "28: per-book Custom fields is unchecked by default")
        book_fm_rows[15].callback()
        T.check(book_fm_rows[15].checked_func() == true
                and book_fm_rows[16].key == "edit_custom",
            "28: checking per-book Custom fields reveals per-book Custom frontmatter fields…")
        local book_cf_dlg = book_fm_rows[16].callback()
        book_cf_dlg:setText("doi: 10.1234/test")
        book_cf_dlg:simulateSave()
        T.check(book_fm_rows[16].key == "doi" and book_fm_rows[16].checked_func() == true,
            "28: book-specific custom key appears as checkbox in Current book")
        -- Verify 'doi' does NOT appear in Global or FILE2
        local file2_fm_rows = plugin:genBookStyleMenu(FILE2)[5].sub_item_table
        for __, r in ipairs(file2_fm_rows) do
            T.check(r.key ~= "doi", "28: book-only custom key doi does not leak to FILE2")
        end

        shared.setFrontmatterOrder("doi, title, author, tags", FILE)
        local ord_book = shared.getFrontmatterOrder(FILE)
        T.check(ord_book and ord_book[1] == "doi" and ord_book[2] == "title",
            "28: per-book frontmatter order set for FILE")

        plugin:runExport({ FILE, FILE2 }, { force = true })
        UIManager:runPending()
        local custom_md = T.readFile(MD_PATH) or ""
        local custom_md2 = T.readFile(DIR .. "/" .. file2_base .. ".md") or ""
        T.check(T.contains(custom_md, 'doi: "10.1234/test"')
                and T.contains(custom_md, 'genre: "sci-fi"')
                and not T.contains(custom_md, "project:"),
            "28: FILE exports book-only doi + global genre, and omits unchecked global project")
        T.check(T.contains(custom_md2, 'genre: "sci-fi"')
                and T.contains(custom_md2, 'project: "test"')
                and not T.contains(custom_md2, "doi:"),
            "28: FILE2 exports both global custom fields and not FILE's book-only doi")
        local pos_doi = custom_md:find('doi: "10.1234/test"', 1, true)
        local pos_title = custom_md:find('title:', 1, true)
        T.check(pos_doi ~= nil and pos_title ~= nil and pos_doi < pos_title,
            "28: per-book key order places doi before title in YAML")

        -- Clean up test custom fields
        shared.setCustomFrontmatterFields(nil)
        shared.setCustomFrontmatterFields(nil, FILE)
        shared.setFrontmatterKeyEnabled("project", true, FILE)
        shared.setFrontmatterOrder(nil, FILE)
    end

    -- Top bar icon toggle (Settings -> App & updates -> Top bar icon)
    do
    T.check(shared.getTopbarIcon() == false,
        "28: topbar_icon is off by default")
    local mock_reader_order = {
        ["KOMenu:menu_buttons"] = { "navi", "typeset", "setting", "tools", "search", "filemanager", "main" },
        navi = { "table_of_contents", "bookmarks" },
        tools = { "statistics" },
    }
    local mock_fm_order = {
        ["KOMenu:menu_buttons"] = { "filemanager_settings", "setting", "tools", "search", "plus_menu", "main" },
        filemanager_settings = { "sort_by" },
        tools = { "statistics" },
    }
    package.loaded["ui/elements/reader_menu_order"] = mock_reader_order
    package.loaded["ui/elements/filemanager_menu_order"] = mock_fm_order

    local mock_tabs = {
        { id = "navi", icon = "appbar.navigation", { id = "table_of_contents" } },
        { id = "tools", icon = "appbar.tools" },
        { id = "main", icon = "appbar.menu" },
    }
    ui.menu.tab_item_table = mock_tabs

    local s_menu = plugin:genSettingsMenu()
    local topbar_row = s_menu[7].sub_item_table[1]
    T.check(topbar_row and topbar_row.text == "Top bar icon",
        "28: Top bar icon is row 1 of App & updates")
    T.check(topbar_row.checked_func() == false,
        "28: topbar row unchecked by default")

    local switched_tab
    local mock_touchmenu = {
        width = 600,
        tab_item_table = mock_tabs,
        item_table_stack = { mock_tabs[1], { id = "tomedown" }, s_menu },
        bar = {
            new = function(_self, o)
                o.switchToTab = function(_b, idx)
                    switched_tab = idx
                end
                return o
            end,
        },
    }

    -- Turn topbar icon ON
    topbar_row.callback(mock_touchmenu)
    T.check(shared.getTopbarIcon() == true and topbar_row.checked_func() == true,
        "28: topbar_icon enabled after callback")
    T.check(mock_reader_order["KOMenu:menu_buttons"][7] == "tomedown"
            and mock_reader_order["KOMenu:menu_buttons"][8] == "main"
            and type(mock_reader_order.tomedown) == "table"
            and mock_reader_order.navi[1] ~= "tomedown",
        "28: reader_menu_order places tomedown at the end of the left group before main")
    T.check(mock_fm_order["KOMenu:menu_buttons"][6] == "tomedown"
            and mock_fm_order["KOMenu:menu_buttons"][7] == "main"
            and type(mock_fm_order.tomedown) == "table"
            and mock_fm_order.filemanager_settings[1] ~= "tomedown",
        "28: filemanager_menu_order places tomedown at the end of the left group before main")
    T.check(mock_tabs[3] and mock_tabs[3].id == "tomedown"
            and mock_tabs[3].icon == "appbar.tomedown"
            and type(mock_tabs[3].callback) == "function"
            and #mock_tabs[3] > 0,
        "28: live tab_item_table gains standalone tomedown tab with icon and rows")
    T.check(switched_tab == 3 and mock_touchmenu.cur_tab == 3,
        "28: live touchmenu bar switches highlight to new tomedown tab")

    -- Turn topbar icon OFF
    topbar_row.callback(mock_touchmenu)
    T.check(shared.getTopbarIcon() == false and topbar_row.checked_func() == false,
        "28: topbar_icon disabled after second callback")
    T.check(mock_reader_order.navi[1] == "tomedown"
            and mock_reader_order.tomedown == nil,
        "28: reader_menu_order restores tomedown to top of navi")
    T.check(mock_fm_order.filemanager_settings[1] == "tomedown"
            and mock_fm_order.tomedown == nil,
        "28: filemanager_menu_order restores tomedown to top of filemanager_settings")
    T.check(#mock_tabs == 3 and mock_tabs[1][1] and mock_tabs[1][1].id == "tomedown",
        "28: live tab_item_table restores tomedown to first row of tab 1")

    package.loaded["ui/elements/reader_menu_order"] = nil
    package.loaded["ui/elements/filemanager_menu_order"] = nil
    ui.menu.tab_item_table = nil
    end

    -- Pillars 7 & 8: C3 backup labels, global backup cleanup (including Index .bak),
    -- and Export / Restore settings to file
    do
        local idx_bak = DIR .. "/" .. INDEX_NAME .. ".bak"
        local f_ibak = assert(io.open(idx_bak, "wb"))
        f_ibak:write("<!-- tomedown:begin index -->\n<!-- tomedown:end index -->\n")
        f_ibak:close()

        local all_b = plugin:allBackups()
        T.check(#all_b >= 2, "29: allBackups collects index and book backups")
        local b_menu = plugin:genAllBackupsMenu()
        T.check(T.contains(b_menu[1].text, "Book index — Saved notes · "),
            "29: index backup uses C3 label with date")
        T.check(b_menu[#b_menu].text == "Delete all backup copies…",
            "29: Delete all backup copies… action sits at the bottom of the menu")

        -- Trigger Delete all backup copies…
        ConfirmBox.last = nil
        b_menu[#b_menu].callback()
        UIManager:runPending()
        T.check(ConfirmBox.last ~= nil
                and T.contains(ConfirmBox.last.text, "backup copies (.bak)"),
            "29: Delete all backup copies shows confirmation dialog")
        ConfirmBox.last.ok_callback()
        T.check(#plugin:allBackups() == 0,
            "29: confirming Delete all backup copies removes every .bak file")

        -- Export & Restore settings
        local backup_file = DIR .. "/" .. shared.SETTINGS_BACKUP_FILENAME
        os.remove(backup_file)
        shared.setOverviewStyle("callout")
        shared.setIndexTagsMode("first_3")
        shared.setCompletedBooks(true)
        T.check(shared.exportSettingsToFile(backup_file) == true
                and T.fileExists(backup_file),
            "29: exportSettingsToFile writes tomedown_settings_backup.lua")

        -- Mutate settings and then restore from backup
        shared.setOverviewStyle("inline")
        shared.setIndexTagsMode("all")
        shared.setCompletedBooks(false)
        T.check(shared.getOverviewStyle() == "inline"
                and shared.getCompletedBooks() == false,
            "29: settings mutated before restore")

        T.check(shared.restoreSettingsFromFile(backup_file) == true,
            "29: restoreSettingsFromFile succeeds")
        T.check(shared.getOverviewStyle() == "callout"
                and shared.getIndexTagsMode() == "first_3"
                and shared.getCompletedBooks() == true,
            "29: restoreSettingsFromFile restores all saved settings")
        os.remove(backup_file)

        do
            local orig_save = G_reader_settings.saveSetting
            local save_calls = 0
            G_reader_settings.saveSetting = function(self, k, v)
                save_calls = save_calls + 1
                return orig_save(self, k, v)
            end

            local bytecode_file = backup_file .. ".luac"
            local bf = io.open(bytecode_file, "wb")
            bf:write(string.char(27) .. "LJ\x01\x00test")
            bf:close()
            save_calls = 0
            T.check(shared.restoreSettingsFromFile(bytecode_file) == false
                    and save_calls == 0,
                "29b: restoreSettingsFromFile rejects bytecode without saving")
            os.remove(bytecode_file)

            local prev_settings = G_reader_settings:readSetting("tomedown")
            local func_file = backup_file .. ".func.lua"
            local ff = io.open(func_file, "wb")
            ff:write("return { overview_style = 'callout', nested = { ok = 1, fn_val = function() end, [function() end] = 'bad' } }")
            ff:close()
            save_calls = 0
            local ok_func = shared.restoreSettingsFromFile(func_file)
            local restored_func = G_reader_settings:readSetting("tomedown")
            local has_fn_key = false
            if type(restored_func) == "table" and type(restored_func.nested) == "table" then
                for k, v in pairs(restored_func.nested) do
                    if type(k) == "function" or type(v) == "function" then
                        has_fn_key = true
                    end
                end
            end
            T.check(ok_func == true and save_calls == 1
                    and type(restored_func) == "table"
                    and restored_func.overview_style == "callout"
                    and type(restored_func.nested) == "table"
                    and restored_func.nested.ok == 1
                    and restored_func.nested.fn_val == nil
                    and not has_fn_key,
                "29c: restoreSettingsFromFile strips functions as values and keys")
            os.remove(func_file)

            local cycle_file = backup_file .. ".cycle.lua"
            local cf = io.open(cycle_file, "wb")
            cf:write("local t = { a = 1 }; t.self = t; return t")
            cf:close()
            save_calls = 0
            T.check(shared.restoreSettingsFromFile(cycle_file) == false
                    and save_calls == 0,
                "29d: restoreSettingsFromFile rejects cyclic tables without saving")
            os.remove(cycle_file)

            local deep_file = backup_file .. ".deep.lua"
            local df = io.open(deep_file, "wb")
            df:write("return { a = { b = { c = { d = { e = { f = { g = { h = { i = 1 } } } } } } } } }")
            df:close()
            save_calls = 0
            T.check(shared.restoreSettingsFromFile(deep_file) == false
                    and save_calls == 0,
                "29e: restoreSettingsFromFile rejects nesting deeper than 8 levels without saving")
            os.remove(deep_file)

            G_reader_settings.saveSetting = orig_save
            G_reader_settings:saveSetting("tomedown", prev_settings)
        end

        -- 30: Index menu options enabled_func respects with_index toggle
        shared.setSetting("with_index", true)
        for i = 2, #plugin:genSettingsMenu()[2].sub_item_table do
            T.check(plugin:genSettingsMenu()[2].sub_item_table[i].enabled_func() == true,
                "30: Index item " .. i .. " is enabled when with_index is true")
        end
        shared.setMarkdownStyle("standard")
        T.check(plugin:genSettingsMenu()[2].sub_item_table[3].enabled_func() == false
                and plugin:genSettingsMenu()[2].sub_item_table[4].enabled_func() == false,
            "30: Index layout and Index links rows are disabled in Standard Markdown mode")
        T.check(plugin:genSettingsMenu()[2].sub_item_table[5].enabled_func() == true,
            "30: Index style row is enabled in Standard Markdown mode too")
        local tags_row = plugin:genSettingsMenu()[2].sub_item_table[6]
        local std_tags_sub = tags_row.sub_item_table_func()
        T.check(#std_tags_sub == 2,
            "30: Index tags display hides Collapsible in Standard Markdown mode")
        shared.setIndexTagsMode("collapsible")
        T.check(T.contains(tags_row.text_func(), "First 3 (+N)")
                and std_tags_sub[2].checked_func() == true,
            "30: Collapsible setting reflects as First 3 (+N) in Standard Markdown mode")
        shared.setMarkdownStyle("obsidian")
        local obs_tags_sub = tags_row.sub_item_table_func()
        T.check(#obs_tags_sub == 3 and obs_tags_sub[3].checked_func() == true,
            "30: Index tags display shows Collapsible in Obsidian mode")
        shared.setIndexTagsMode("all")
        shared.setSetting("with_index", false)
        for i = 2, #plugin:genSettingsMenu()[2].sub_item_table do
            T.check(plugin:genSettingsMenu()[2].sub_item_table[i].enabled_func() == false,
                "30: Index item " .. i .. " is disabled when with_index is false")
        end
        shared.setSetting("with_index", true)

        -- 31: Special highlights and Book page -> Section styles submenu
        do
        shared.setMarkdownStyle("standard")
        local g_style = plugin:genSettingsMenu()[3].sub_item_table_func()
        local sp_sub = g_style[1].sub_item_table
        T.check(sp_sub[1].enabled_func() == false
                and sp_sub[2].enabled_func() == false
                and sp_sub[3].enabled_func() == false
                and sp_sub[4].enabled_func() == false,
            "31: Callout, Alert, ==text== and ==**text**== are disabled in Standard Markdown mode")
        local card_group = g_style[16].sub_item_table
        T.check(g_style[16].text == "Book page"
                and #card_group == 9
                and card_group[9].text == "Section styles",
            "31: Book page has 9 fixed rows with Section styles submenu at the bottom")
        local sec_style = card_group[9].sub_item_table_func()
        T.check(#sec_style == 2
                and sec_style[1].text == "Harmonize book styles"
                and sec_style[1].checked_func() == true
                and T.contains(sec_style[2].text_func(), "Book style:"),
            "31: When Harmonize book styles is on, Section styles submenu has ONLY Harmonize + Book style (2 rows)")
        -- Toggle off Harmonize book styles -> Book style is replaced by the 4 section style rows (5 rows)
        sec_style[1].callback()
        T.check(shared.getHarmonizeBookStyle() == false and #sec_style == 5
                and T.contains(sec_style[2].text_func(), "Dashboard style:")
                and T.contains(sec_style[3].text_func(), "Synopsis style:")
                and T.contains(sec_style[4].text_func(), "Tags style:")
                and T.contains(sec_style[5].text_func(), "Showcase style:"),
            "31: disabling Harmonize book styles reveals the 4 individual section style rows inside Section styles submenu")
        T.check(sec_style[2].enabled_func() == false,
            "31: Dashboard style is disabled when Reading dashboard is off")
        shared.setReadingDashboard(true)
        T.check(sec_style[2].enabled_func() == true,
            "31: Dashboard style is enabled when Reading dashboard is on")
        local bstyle_std = plugin:genBookStyleMenu(FILE)
        local bcard_std = bstyle_std[4].sub_item_table_func()
        T.check(bstyle_std[4].key == "book_card_sections"
                and bstyle_std[4].text == "Book page"
                and #bcard_std == 8
                and bcard_std[2].key == "covers"
                and bcard_std[3].key == "overview_style"
                and bcard_std[3].sub_item_table[4].enabled_func() == false,
            "31: Current book -> Book page has 8 rows when synopsis is off (includes Book cover) and disables Callout ([!summary]) in Standard Markdown mode")
        -- Enable Book synopsis for FILE -> Synopsis display appears conditionally (9 rows)
        bcard_std[5].sub_item_table[2].callback() -- book_synopsis = true
        T.check(#bcard_std == 9 and bcard_std[6].key == "synopsis_mode",
            "31: Current book -> Book page reveals Synopsis display only when Book synopsis is enabled")
        bcard_std[5].sub_item_table[1].callback() -- reset book_synopsis to global (false)
        T.check(#bcard_std == 8 and bcard_std[6].key == "body_tags",
            "31: Current book -> Book page hides Synopsis display again when Book synopsis is off")
        local bsec_style = bcard_std[8].sub_item_table_func()
        T.check(bcard_std[8].key == "book_card_style"
                and bcard_std[8].text == "Section styles"
                and #bsec_style == 5
                and bsec_style[1].key == "harmonize_book_style"
                and bsec_style[2].key == "dashboard_style"
                and bsec_style[2].enabled_func() == true,
            "31: Current book -> Book page -> Section styles submenu places style rows below Harmonize book styles")
        sec_style[1].callback() -- re-enable Harmonize book styles
        shared.setReadingDashboard(false)
        -- Verify Book style in Current book is ALWAYS selectable under Harmonize even when all 4 optional modules are off
        local bsec_harmonized = bcard_std[8].sub_item_table_func()
        T.check(#bsec_harmonized == 2
                and bsec_harmonized[2].key == "book_visual_style"
                and bsec_harmonized[2].enabled_func == nil,
            "31: Current book -> Book style under Harmonize is always selectable even when optional header modules are off")
        T.check(shared.getHarmonizeBookStyle() == true and #sec_style == 2
                and T.contains(sec_style[2].text_func(), "Book style:"),
            "31: re-enabling Harmonize book styles leaves only Book style inside Section styles submenu (2 rows)")
        shared.setMarkdownStyle("obsidian")
        end

        -- 32: Index style can follow Book style (default) or keep its own independent style
        do
            shared.setSetting("with_index", true)
            shared.setReadingDashboard(true)
            shared.setHarmonizeBookStyle(true)
            shared.setBookVisualStyle("emoji")
            shared.setIndexFollowBook(true)
            shared.setIndexStyle("minimal")
            shared.setMarkdownStyle("obsidian")
            plugin:runExport({ FILE }, { force = true })
            local h_book_md = T.readFile(MD_PATH) or ""
            local h_idx_md = T.readFile(INDEX_PATH) or ""
            T.check(T.contains(h_book_md, "> [!book] 📊 Reading dashboard"),
                "32: Book style = emoji styles Book Reading dashboard in Obsidian")
            T.check(T.contains(h_idx_md, "### 📚 Series books (") or T.contains(h_idx_md, "### 📖 My books ("),
                "32: Index style with Follow book style on tracks Book style (emoji)")

            -- Switch Index style to an independent choice (badges) while Book style stays emoji
            shared.setIndexStyle("badges")
            shared.setIndexFollowBook(false)
            T.check(shared.getEffectiveIndexStyle() == "badges"
                    and shared.getBookVisualStyle() == "emoji",
                "32: Follow book style off keeps Index style independent from Book style")
            plugin:runExport({ FILE }, { force = true })
            local ind_book = T.readFile(MD_PATH) or ""
            local ind_idx = T.readFile(INDEX_PATH) or ""
            T.check(T.contains(ind_book, "> [!book] 📊 Reading dashboard"),
                "32: Book keeps its own emoji style while Index is independent")
            T.check(T.contains(ind_idx, "`(") and not T.contains(ind_idx, "### 📖 "),
                "32: Index renders its own independent badges style")

            shared.setIndexFollowBook(true)
            T.check(shared.getEffectiveIndexStyle() == "emoji",
                "32: Follow book style on makes Index track Book style again")

            -- Custom frontmatter values containing commas and Digest visual_style parity
            shared.setSetting("fm_custom_enabled", true)
            shared.setSetting("fm_custom_fields", "subtitle: Crime, Mystery, and Horror, related: [[Other Note]], genre: gothic")
            plugin:runExport({ FILE }, { force = true })
            local cfm_md = T.readFile(MD_PATH) or ""
            T.check(T.contains(cfm_md, 'subtitle: "Crime, Mystery, and Horror"')
                    and T.contains(cfm_md, 'related: "[[Other Note]]"')
                    and T.contains(cfm_md, 'genre: "gothic"'),
                "32: parseCustomFields preserves commas inside values and quotes wikilinks end-to-end")
            shared.setSetting("fm_custom_enabled", nil)
            shared.setSetting("fm_custom_fields", nil)

            shared.setBookVisualStyle("emoji")
            shared.setDigestFollowBook(true)
            shared.setDigestStyle("minimal")
            plugin:exportDigest(nil)
            local dig_emoji = T.readFile(DIR .. "/00 - Reading Digest.md") or ""
            T.check(T.contains(dig_emoji, "📚 **") and T.contains(dig_emoji, "✍️ **"),
                "32: Digest style with Follow book style on tracks Book style (emoji)")

            shared.setDigestStyle("badges")
            shared.setDigestFollowBook(false)
            T.check(shared.getEffectiveDigestStyle() == "badges"
                    and shared.getBookVisualStyle() == "emoji",
                "32: Follow book style off keeps Digest style independent from Book style")
            plugin:exportDigest(nil)
            local dig_badges = T.readFile(DIR .. "/00 - Reading Digest.md") or ""
            T.check(T.contains(dig_badges, "BOOK") and T.contains(dig_badges, "HIGHLIGHT")
                    and not T.contains(dig_badges, "📚 **"),
                "32: Digest renders its own independent badges style")
            shared.setDigestFollowBook(true)
            shared.setDigestStyle("minimal")

            -- restore defaults
            shared.setMarkdownStyle("obsidian")
            shared.setBookVisualStyle("minimal")
            shared.setIndexStyle("minimal")
            shared.setReadingDashboard(false)
        end

        -- 33: Strict Current book isolation across graphical & structural/code options
        do
            -- Global baseline: covers = true, note_style = inline, fm_hidden hides 'status',
            -- reading_dashboard = true, book_visual_style = minimal, preserve = false
            local saved_global_preserve = store.tomedown.preserve
            store.tomedown.preserve = false
            store.tomedown.covers = true
            BookInfo.cover_bb = fakeBB(800, 1200)
            shared.setNoteStyle("inline")
            shared.setFrontmatterKeyEnabled("status", false)
            shared.setReadingDashboard(true)
            shared.setHarmonizeBookStyle(true)
            shared.setBookVisualStyle("minimal")
            shared.setOverviewStyle("inline")
            shared.setBookPreserve(FILE, false)
            shared.setBookPreserve(FILE2, false)

            -- Export both books once so covers exist on disk and both hashes are stored
            plugin:runExport({ FILE, FILE2 }, { force = true })
            UIManager:runPending()
            local file2_hash_before = (store.tomedown.exports[FILE2] or {}).hash
            T.check(file2_hash_before ~= nil, "33: FILE2 has stored export hash before Current book edits on FILE")

            -- Customize FILE ONLY via Current book:
            -- 1) Re-enable globally-hidden 'status' frontmatter key on FILE (regression check for empty fm_hidden override)
            shared.setFrontmatterKeyEnabled("status", true, FILE)
            T.check(shared.isFrontmatterKeyEnabled("status", FILE) == true
                    and shared.isFrontmatterKeyEnabled("status", FILE2) == false
                    and shared.isFrontmatterKeyEnabled("status") == false,
                "33: re-enabling globally-hidden frontmatter key works for FILE without affecting FILE2 or global")

            -- 2) Disable Book cover on FILE while global covers stays true; customize note_style, visual style, overview, preserve, heading, tags
            local fm_menu = plugin:genBookStyleMenu(FILE)
            local nh_sub = fm_menu[3].sub_item_table_func()
            local card_sub = fm_menu[4].sub_item_table_func()
            nh_sub[6].sub_item_table[3].callback() -- Personal notes format = Callout ([!note]) for FILE
            card_sub[2].sub_item_table[3].callback() -- Book cover = Disabled for FILE
            card_sub[3].sub_item_table[5].callback() -- Overview style = Table for FILE
            local sec_sub = card_sub[8].sub_item_table_func()
            sec_sub[2].sub_item_table[4].callback() -- Book style = Code badges for FILE
            shared.setBookPreserve(FILE, true)
            shared.setBookNotesTitle(FILE, "Solo questo libro")
            plugin:saveBookTags(FILE, { "isolato" })

            -- Verify FILE2's export hash was NEVER invalidated by FILE's Current book edits
            T.check((store.tomedown.exports[FILE2] or {}).hash == file2_hash_before,
                "33: Current book edits on FILE never invalidate FILE2 export hash")
            -- Verify global settings remain untouched
            T.check(store.tomedown.covers == true
                    and shared.getNoteStyle() == "inline"
                    and shared.getBookVisualStyle() == "minimal"
                    and shared.getEffectiveIndexStyle() == "minimal"
                    and shared.getOverviewStyle() == "inline"
                    and shared.getBookPreserve(FILE2) == false
                    and shared.getNotesTitle(FILE2) == "My notes...",
                "33: Current book edits on FILE leave all global settings and FILE2 getters untouched")

            -- Re-export both books and verify isolation in generated Markdown + 00 - Index.md
            plugin:runExport({ FILE, FILE2 }, { force = true })
            UIManager:runPending()
            local iso_md1 = T.readFile(MD_PATH) or ""
            local iso_base2 = (store.tomedown.exports[FILE2] or {}).base
            local iso_md2 = T.readFile(DIR .. "/" .. iso_base2 .. ".md") or ""
            local iso_idx = T.readFile(INDEX_PATH) or ""
            local file1_cover_rel = "covers/" .. BASE .. ".jpg"
            local file2_cover_rel = "covers/" .. tostring(iso_base2) .. ".jpg"

            T.check(not T.contains(iso_md1, file1_cover_rel)
                    and T.contains(iso_md1, "status:")
                    and T.contains(iso_md1, "> [!note]")
                    and T.contains(iso_md1, "> [!book] `READING DASHBOARD`")
                    and T.contains(iso_md1, "| Highlights")
                    and T.contains(iso_md1, "## Solo questo libro <!-- tomedown:notes -->")
                    and T.contains(iso_md1, "isolato"),
                "33: FILE renders all per-book graphical and code overrides (no cover, status re-enabled, [!note], badges, table overview, custom zone, tag)")

            T.check(T.contains(iso_md2, file2_cover_rel)
                    and not T.contains(iso_md2, "\nstatus:")
                    and not T.contains(iso_md2, "> [!note]")
                    and not T.contains(iso_md2, "`READING DASHBOARD`")
                    and not T.contains(iso_md2, "Solo questo libro")
                    and not T.contains(iso_md2, "isolato"),
                "33: FILE2 keeps global cover, omits globally-hidden status, keeps inline notes and minimal style")

            T.check(not T.contains(iso_idx, file1_cover_rel)
                    and T.contains(iso_idx, file2_cover_rel),
                "33: 00 - Index.md respects FILE per-book cover disabled while keeping FILE2 cover")

            -- Clean up section 33 state
            shared.clearBookStyleOverrides(FILE)
            shared.setFrontmatterKeyEnabled("status", true)
            shared.setReadingDashboard(false)
            shared.setBookPreserve(FILE, false)
            shared.setBookNotesTitle(FILE, nil)
            shared.clearBookTags(FILE)
            store.tomedown.covers = nil
            store.tomedown.preserve = saved_global_preserve
        end
    end
end

-- ------- 34. concurrent close export + pending flush race (Kindle bug)
do
    local saved_anns1 = BookList.registry[FILE].annotations
    local saved_cover_bb = BookInfo.cover_bb
    local orig_upload_file = provider.uploadFile
    -- Real WebDavApi:uploadFile opens local_path on disk and returns
    -- "<path>: No such file or directory" when a concurrent job deleted it.
    provider.uploadFile = function(url, local_path, etag, overwrite)
        if lfs.attributes(local_path, "mode") ~= "file" then
            local n = (attempt_count[local_path] or 0) + 1
            attempt_count[local_path] = n
            uploads[#uploads + 1] = { url = url, path = local_path, attempt = n, missing = true }
            return local_path .. ": No such file or directory"
        end
        return orig_upload_file(url, local_path, etag, overwrite)
    end

    -- 34a. Exact Kindle sequence:
    -- 1) Library exported online with covers=true (covers uploaded & deleted locally)
    -- 2) Suspend while reading FILE queues MD_PATH, INDEX_PATH, COVER_PATH + backfilled COVER2_PATH
    -- 3) Closing FILE fires ReaderUI:onCloseDocument() AND creates FileManager's Tomedown:init()
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        BookInfo.cover_bb = fakeBB(400, 600)
        store.tomedown.covers = true
        store.tomedown.auto_export = true
        BookList.registry[FILE].annotations = modernAnnotations()

        plugin:runExport({ FILE, FILE2 }, { force = true })
        UIManager:runPending()
        local base2 = (store.tomedown.exports[FILE2] or {}).base
        local cover2_path = DIR .. "/covers/" .. tostring(base2) .. ".jpg"
        T.check(not T.fileExists(COVER_PATH) and not T.fileExists(cover2_path),
            "34a: initial online export uploaded and removed both covers")

        -- Simulate pre-existing vault before cloud_base asset ledger (or switched remote folder)
        -- so suspend + close both exercise the 4-file concurrent cover upload race:
        store.tomedown.cloud_base = nil

        -- Reader adds a highlight and suspends Kindle: silent offline export queues 4 files
        local anns_suspend = modernAnnotations()
        anns_suspend[#anns_suspend + 1] = {
            drawer = "underline",
            text = "Highlight prima della sospensione.",
            pageno = 42,
            datetime = "2026-11-25 14:50:00",
            chapter = "Capitolo III",
        }
        BookList.registry[FILE].annotations = anns_suspend
        resetUpload()
        ui.document = { file = FILE }
        plugin:onSuspend()
        T.check(store.tomedown.pending_uploads[MD_PATH] == true
                and store.tomedown.pending_uploads[INDEX_PATH] == true
                and store.tomedown.pending_uploads[COVER_PATH] == true
                and store.tomedown.pending_uploads[cover2_path] == true,
            "34a: suspend queued book md, index, and both covers")

        -- Reader adds one more highlight and closes the book:
        -- ReaderUI schedules close export (1s) AND FileManager creates a fresh Tomedown instance
        local anns_close = modernAnnotations()
        anns_close[#anns_close + 1] = {
            drawer = "underline",
            text = "Highlight prima della sospensione.",
            pageno = 42,
            datetime = "2026-11-25 14:50:00",
            chapter = "Capitolo III",
        }
        anns_close[#anns_close + 1] = {
            drawer = "underline",
            text = "Highlight prima della chiusura.",
            pageno = 45,
            datetime = "2026-11-25 15:14:00",
            chapter = "Capitolo III",
        }
        BookList.registry[FILE].annotations = anns_close
        resetUpload()
        plugin:onCloseDocument()
        ui.document = nil

        local fm_ui = {
            cloudstorage = cloud,
            menu = { registerToMainMenu = function() end },
            bookinfo = {},
            addFileDialogButtons = function() end,
        }
        local fm_plugin = Tomedown:new { ui = fm_ui }
        T.check(fm_plugin ~= plugin, "34a: FileManager uses a distinct plugin instance")

        UIManager:runPending()

        local log_all = table.concat(logger.history, "\n")
        local had_error_modal = false
        for __, w in ipairs(UIManager.shown) do
            if w.__widget == "InfoMessage" and T.contains(w.text or "", "errors") then
                had_error_modal = true
            end
        end
        T.check(not had_error_modal,
            "34a: closing book with pending cover uploads shows no error modal")
        T.check(not T.contains(log_all, "No such file or directory")
                and not T.contains(log_all, "upload failed"),
            "34a: no missing-cover upload failure in crash.log: " .. log_all)
        T.check(next(store.tomedown.pending_uploads or {}) == nil,
            "34a: all pending uploads (including other books' covers) flushed cleanly")
        T.check(not T.fileExists(COVER_PATH) and not T.fileExists(cover2_path),
            "34a: both transient covers cleaned up after upload")
        T.check(#uploads == 4
                and attempt_count[MD_PATH] == 1
                and attempt_count[INDEX_PATH] == 1
                and attempt_count[COVER_PATH] == 1
                and attempt_count[cover2_path] == 1,
            "34a: zero duplicate cloud uploads — each of the 4 files uploaded once: " .. #uploads)
    end

    -- 34d. Closing an unchanged book (exported == 0) still flushes deferred pending uploads
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        BookInfo.cover_bb = fakeBB(400, 600)
        store.tomedown.covers = true
        store.tomedown.auto_export = true
        BookList.registry[FILE].annotations = modernAnnotations()

        -- Offline suspend queues MD_PATH, INDEX_PATH, COVER_PATH
        ui.document = { file = FILE }
        plugin:onSuspend()
        T.check(store.tomedown.pending_uploads[COVER_PATH] == true,
            "34d: suspend queued COVER_PATH")

        -- Book closed with zero changes while FileManager initializes
        resetUpload()
        plugin:onCloseDocument()
        ui.document = nil
        local fm_ui = {
            cloudstorage = cloud,
            menu = { registerToMainMenu = function() end },
            bookinfo = {},
            addFileDialogButtons = function() end,
        }
        Tomedown:new { ui = fm_ui }
        UIManager:runPending()

        T.check(#uploads == 3
                and next(store.tomedown.pending_uploads or {}) == nil
                and not T.fileExists(COVER_PATH),
            "34d: deferred flush runs after unchanged close export finishes: " .. #uploads)
    end

    -- 34b. Flush already mid-flight when a new export starts uploading overlapping cover
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        BookInfo.cover_bb = fakeBB(400, 600)
        store.tomedown.covers = true
        BookList.registry[FILE].annotations = modernAnnotations()

        -- Offline export creates MD_PATH, INDEX_PATH, COVER_PATH in pending_uploads
        NetworkMgr.connected = false
        plugin:runExport({ FILE }, { force = true })
        T.check(T.fileExists(COVER_PATH) and store.tomedown.pending_uploads[COVER_PATH] == true,
            "34b: offline export queued COVER_PATH")

        -- Flush starts online and pauses on transient retries on INDEX_PATH
        NetworkMgr.connected = true
        resetUpload()
        upload_script[INDEX_PATH] = { 500, 500, 200 }
        plugin:flushPendingUploads()
        T.check(UIManager:pendingCount() > 0, "34b: flush is mid-flight awaiting retry")

        -- While flush is mid-flight, a new export runs and wants to upload MD_PATH + COVER_PATH + INDEX_PATH
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()

        local log_b = table.concat(logger.history, "\n")
        local had_err_b = false
        for __, w in ipairs(UIManager.shown) do
            if w.__widget == "InfoMessage" and T.contains(w.text or "", "errors") then
                had_err_b = true
            end
        end
        T.check(not had_err_b and not T.contains(log_b, "No such file or directory"),
            "34b: overlapping export during active flush serializes without missing-cover error")
        T.check(next(store.tomedown.pending_uploads or {}) == nil,
            "34b: pending_uploads empty after serialized batches complete")
        T.check(not T.fileExists(COVER_PATH),
            "34b: cover removed after final queued upload completes")
    end

    -- 34c. Missing local file is never retried with exponential backoff
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        local ghost = DIR .. "/covers/ghost.jpg"
        plugin:uploadPaths(SERVER, { ghost }, function() end)
        UIManager:runPending()
        T.check((attempt_count[ghost] or 0) == 0 and #positives() == 0,
            "34c: missing local file fails fast without network retries or backoff")
    end

    -- 34e. Uploaded covers & MKCOL folders are remembered in cloud_base:
    -- subsequent auto-exports (suspend / close / only_updated) upload ONLY the 2 changed .md files
    -- with 0 redundant cover re-extractions and 0 redundant MKCOL calls.
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        BookInfo.cover_bb = fakeBB(400, 600)
        store.tomedown.covers = true
        store.tomedown.auto_export = true
        BookList.registry[FILE].annotations = modernAnnotations()

        plugin:runExport({ FILE, FILE2 }, { force = true })
        UIManager:runPending()
        local base2 = (store.tomedown.exports[FILE2] or {}).base
        local cover2_path = DIR .. "/covers/" .. tostring(base2) .. ".jpg"
        T.check(#created_folders == 1, "34e: initial export creates covers/ folder once")
        T.check(not T.fileExists(COVER_PATH) and not T.fileExists(cover2_path),
            "34e: initial covers uploaded and cleaned from local transfer buffer")

        -- Add a highlight to FILE and close the book: covers stay linked in Markdown,
        -- neither cover is re-extracted or re-uploaded, and no MKCOL is issued.
        local anns_next = modernAnnotations()
        anns_next[#anns_next + 1] = {
            drawer = "underline",
            text = "Nuova nota veloce su Koofr.",
            pageno = 50,
            datetime = "2026-12-08 16:30:00",
            chapter = "Capitolo IV",
        }
        BookList.registry[FILE].annotations = anns_next
        resetUpload()
        local cover_extract_calls = 0
        local orig_get_cover = BookInfo.getCoverImage
        BookInfo.getCoverImage = function(...)
            cover_extract_calls = cover_extract_calls + 1
            return orig_get_cover(...)
        end
        ui.document = { file = FILE }
        plugin:onCloseDocument()
        ui.document = nil
        UIManager:runPending()
        BookInfo.getCoverImage = orig_get_cover

        T.check(cover_extract_calls == 0,
            "34e: incremental close export does not re-extract already-uploaded covers: " .. cover_extract_calls)
        T.check(#uploads == 2 and #created_folders == 0,
            "34e: incremental close export uploads only book.md + index.md with 0 MKCOL: " .. #uploads)
        T.check(T.contains(T.readFile(MD_PATH) or "", COVER_REL)
                and T.contains(T.readFile(INDEX_PATH) or "", COVER_REL)
                and T.contains(T.readFile(INDEX_PATH) or "", "covers/" .. tostring(base2) .. ".jpg"),
            "34e: book.md and 00 - Index.md still embed all uploaded cover paths")

        -- Single-book manual `Export this book` (force = true) re-extracts FILE's cover
        -- without re-extracting untouched FILE2's cover, and skips MKCOL because covers/ is known.
        resetUpload()
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        T.check(#uploads == 3 and attempt_count[COVER_PATH] == 1
                and (attempt_count[cover2_path] or 0) == 0 and #created_folders == 0,
            "34e: single-book force export refreshes FILE cover only, 0 MKCOL: " .. #uploads)

        -- Self-healing deleted remote covers/ subfolder: if PUT into cached covers/ returns 409,
        -- attemptUpload recreates covers/ immediately and retries PUT within the same attempt.
        resetUpload()
        upload_script[COVER_PATH] = { 409, 200 }
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        T.check(attempt_count[COVER_PATH] == 2 and #created_folders == 1 and #positives() == 0,
            "34e: 409 on cached subfolder recreates covers/ immediately and succeeds without backoff")
    end

    -- 34f. fetchRemote treats LuaSocket/LuaSec string errors ("timeout", "wantread") as "failed"
    -- (holding the upload back safely), never as "absent" (404).
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        store.tomedown.preserve = true
        store.tomedown.cloud_merge = true
        BookList.registry[FILE].annotations = modernAnnotations()

        plugin:runExport({ FILE }, {})
        UIManager:runPending()
        remote_files[ BASE .. ".md" ] = (T.readFile(MD_PATH) or "") .. "\nNota scritta in Obsidian.\n"

        local saved_dl = provider.downloadFile
        provider.downloadFile = function(url, local_path)
            local f = io.open(local_path, "w")
            if f then f:close() end -- WebDavApi creates empty file before http.request times out
            if T.contains(url, BASE) or T.contains(url, "Impostors") then
                return "wantread"
            end
            return saved_dl(url, local_path)
        end

        BookList.registry[FILE].annotations = modernAnnotationsWithExtra()
        resetUpload()
        plugin:runExport({ FILE }, { only_updated = true })
        UIManager:runPending()
        provider.downloadFile = saved_dl

        T.check((attempt_count[MD_PATH] or 0) == 0
                and store.tomedown.pending_uploads[MD_PATH] == true,
            "34f: TLS wantread timeout in fetchRemote holds book.md in pending_uploads instead of overwriting")

        -- Once connection stabilizes, flush folds the Obsidian edit and uploads cleanly
        resetUpload()
        plugin:flushPendingUploads()
        UIManager:runPending()
        T.check(attempt_count[MD_PATH] == 1
                and T.contains(T.readFile(MD_PATH) or "", "Nota scritta in Obsidian."),
            "34f: subsequent flush folds cloud edit and uploads book.md")
    end

    -- 34g. Koofr WebDAV 423 Locked extended 5-attempt window (2s, 4s, 8s, 16s) + provider.base isolation
    -- + NetworkMgr disconnect mid-batch (never invokes provider.run while offline)
    do
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        BookList.registry[FILE].annotations = modernAnnotations()

        local sentinel_base = { address = "https://sentinel.invalid" }
        provider.base = sentinel_base
        upload_script[MD_PATH] = { 423, 423, 423, 200 }
        plugin:runExport({ FILE }, {})
        UIManager:runPending()
        T.check(attempt_count[MD_PATH] == 4 and sameList(positives(), { 2, 4, 8 }),
            "34g: 423 WebDAV lock survives 14s lock window across 4 attempts: " .. listStr(positives()))
        T.check(provider.base == sentinel_base,
            "34g: provider.base restored after upload so concurrent KOReader Cloud:sync is unharmed")

        -- Real KOReader UIManager._task_queue recognition + mid-batch WiFi drop
        uploadSetup()
        cleanDir()
        NetworkMgr.connected = true
        local provider_run_while_offline = 0
        local saved_run = provider.run
        provider.run = function(cb)
            if not NetworkMgr.connected then
                provider_run_while_offline = provider_run_while_offline + 1
                return -- mimics WebDav.run deferring to NetworkMgr:willRerunWhenConnected
            end
            return cb()
        end
        upload_script[MD_PATH] = function(n)
            if n == 1 then
                NetworkMgr.connected = false
                return "closed"
            end
            return 200
        end
        plugin:runExport({ FILE }, {})
        -- Mirror scheduled tasks into UIManager._task_queue ({ action = fn }) like real KOReader
        UIManager._task_queue = {}
        for idx, item in ipairs(UIManager.scheduled) do
            UIManager._task_queue[idx] = { time = idx, action = item.fn }
        end
        UIManager:runPending()
        UIManager._task_queue = nil
        provider.run = saved_run
        NetworkMgr.connected = true

        T.check(provider_run_while_offline == 0,
            "34g: attemptUpload never calls provider.run while offline (prevents zombie WebDav.run callback)")
        T.check(store.tomedown.pending_uploads[MD_PATH] == true,
            "34g: dropped WiFi mid-batch queues MD_PATH in pending_uploads for clean reconnect flush")
    end

    provider.uploadFile = orig_upload_file
    BookInfo.cover_bb = saved_cover_bb
    BookList.registry[FILE].annotations = saved_anns1
    store.tomedown.covers = nil
    store.tomedown.auto_export = nil
    -- Re-bind active_instance to primary test `plugin`
    plugin:init()
    UIManager:reset()
end

-- ------- 35. 3-profile Markdown style: Obsidian, Standard (HTML), CommonMark (pure)
do
    local shared = require("tomedown_shared")

    -- 35a. Shared getters/setters, isObsidianStyle, per-book override, and settings backup round-trip
    T.check(shared.getMarkdownStyle() == "obsidian" and shared.isObsidianStyle() == true,
        "35a: default Markdown style is obsidian")
    shared.setMarkdownStyle("commonmark")
    T.check(shared.getMarkdownStyle() == "commonmark" and shared.isObsidianStyle() == false,
        "35a: setMarkdownStyle('commonmark') persists commonmark and marks non-Obsidian")
    shared.setBookStyleOverride(FILE, "markdown_style", "standard")
    T.check(shared.getMarkdownStyle(FILE) == "standard"
            and shared.getMarkdownStyle(FILE2) == "commonmark"
            and shared.isObsidianStyle(FILE) == false,
        "35a: per-book markdown_style override isolates FILE from global commonmark")

    local cm_backup = DIR .. "/cm_settings_backup.lua"
    T.check(shared.exportSettingsToFile(cm_backup) == true, "35a: backup written")
    shared.setMarkdownStyle("obsidian")
    shared.clearBookStyleOverrides(FILE)
    T.check(shared.restoreSettingsFromFile(cm_backup) == true, "35a: backup restored")
    T.check(shared.getMarkdownStyle() == "commonmark"
            and shared.getMarkdownStyle(FILE) == "standard",
        "35a: settings backup/restore preserves global commonmark and per-book standard")
    os.remove(cm_backup)
    shared.clearBookStyleOverrides(FILE)

    -- 35b. Global & Per-Book menus expose 3 profiles and adapt Synopsis display in CommonMark
    local g_export = plugin:genSettingsMenu()[1].sub_item_table_func()
    local md_style_row = g_export[2]
    T.check(#md_style_row.sub_item_table == 3
            and T.contains(md_style_row.text_func(), "CommonMark")
            and md_style_row.sub_item_table[3].checked_func() == true,
        "35b: Global Markdown style row offers 3 profiles and checks CommonMark")

    shared.setBookSynopsis(true)
    shared.setSynopsisMode("collapsed")
    local g_style = plugin:genSettingsMenu()[3].sub_item_table_func()
    local g_card = g_style[16].sub_item_table
    local g_syn_disp = g_card[6]
    T.check(T.contains(g_syn_disp.text_func(), "Expanded")
            and g_syn_disp.sub_item_table[1].enabled_func() == false
            and g_syn_disp.sub_item_table[3].enabled_func() == false
            and g_syn_disp.sub_item_table[4].checked_func() == true,
        "35b: In CommonMark mode, Global Synopsis display disables Collapsed options and reflects Expanded")

    local bstyle = plugin:genBookStyleMenu(FILE)
    T.check(#bstyle[2].sub_item_table == 4,
        "35b: Per-book Markdown style offers Follow global + 3 profiles (4 items)")
    local bcard = bstyle[4].sub_item_table_func()
    T.check(bcard[6].key == "synopsis_mode"
            and T.contains(bcard[6].text_func(), "Expanded")
            and bcard[6].sub_item_table[2].enabled_func() == false
            and bcard[6].sub_item_table[4].enabled_func() == false,
        "35b: Per-book Synopsis display disables Collapsed options when effective profile is CommonMark")

    -- 35c. End-to-end export in CommonMark produces zero HTML tags + compact 260x390 cover,
    -- and switching back to Standard/Obsidian automatically re-extracts 800x1200 cover
    store.tomedown.upload = false
    store.tomedown.covers = true
    BookInfo.cover_bb = fakeBB(800, 1200)
    BookList.registry[FILE].doc_props.description = "<p>Una sinossi gotica misteriosa.</p>"
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    local out_book = T.readFile(MD_PATH) or ""
    local out_idx = T.readFile(INDEX_PATH) or ""
    local cm_jpg = T.readFile(COVER_PATH) or ""
    T.check(not out_book:find("<details>")
            and not out_book:find("<img ")
            and T.contains(out_book, "### § Book synopsis")
            and T.contains(out_book, "![The Three Impostors](covers/"),
        "35c: CommonMark end-to-end book export has pure Markdown cover and synopsis without HTML")
    T.check(cm_jpg == "JPG:260x390:jpg:75",
        "35c: CommonMark extracts compact 260x390 @ q75 cover: " .. tostring(cm_jpg))
    T.check(not out_idx:find("<img ")
            and not out_idx:find("<br>")
            and not T.contains(out_idx, "&nbsp;"),
        "35c: CommonMark end-to-end 00 - Index.md has zero HTML tags and zero &nbsp;")

    -- Switch back to Standard (GitHub / HTML) and re-export -> cover automatically upgrades back to 800x1200
    g_export[2].sub_item_table[2].callback() -- standard
    plugin:runExport({ FILE }, { only_updated = true })
    local std_jpg = T.readFile(COVER_PATH) or ""
    T.check(std_jpg == "JPG:800x1200:jpg:50",
        "35c: switching from CommonMark to Standard re-extracts full 800x1200 cover automatically: " .. tostring(std_jpg))

    -- Switch back to CommonMark -> cover shrinks back to 260x390 on normal re-export
    g_export[2].sub_item_table[3].callback() -- commonmark
    plugin:runExport({ FILE }, { only_updated = true })
    local cm_jpg_again = T.readFile(COVER_PATH) or ""
    T.check(cm_jpg_again == "JPG:260x390:jpg:75",
        "35c: switching back to CommonMark shrinks existing cover back to 260x390 automatically: " .. tostring(cm_jpg_again))

    -- Restore clean state
    BookList.registry[FILE].doc_props.description = nil
    store.tomedown.covers = nil
    store.tomedown.upload = true
    shared.setBookSynopsis(false)
    shared.setSynopsisMode("collapsed")
    shared.setMarkdownStyle("obsidian")
    UIManager:reset()
end

-- ------- 36. Nested asset folders (assets/covers, assets/drawings, Logseq/Obsidian)
do
    local shared = require("tomedown_shared")

    -- 36a. Sanitization & folderRoot
    T.check(shared.sanitizeCoversFolder("assets/covers") == "assets/covers",
        "36a: nested 2-level path preserved")
    T.check(shared.sanitizeCoversFolder(" \\media\\books\\covers\\ ") == "media/books/covers",
        "36a: Windows backslashes and outer spaces normalized up to 3 levels")
    T.check(shared.sanitizeCoversFolder("l1/l2/l3/l4") == "l1/l2/l3",
        "36a: depth capped at 3 segments")
    T.check(shared.sanitizeCoversFolder("../assets/./covers/..") == "assets/covers",
        "36a: dot and dot-dot segments dropped safely")
    T.check(shared.folderRoot("assets/covers") == "assets"
            and shared.folderRoot("covers") == "covers",
        "36a: folderRoot extracts top-level directory segment")

    -- 36b. migrateFolder across all 4 topologies + shared assets/ directory safety
    local function putFile(p, c)
        local fh = assert(io.open(p, "wb"))
        fh:write(c)
        fh:close()
    end
    cleanDir()
    os.execute('mkdir -p "' .. DIR .. '/covers"')
    putFile(DIR .. "/covers/c1.jpg", "JPG1")
    T.check(Cover.migrateFolder(DIR, "covers", "assets/covers") == true
            and T.fileExists(DIR .. "/assets/covers/c1.jpg")
            and lfs.attributes(DIR .. "/covers", "mode") == nil,
        "36b: covers -> assets/covers")
    T.check(Cover.migrateFolder(DIR, "assets/covers", "assets") == true
            and T.fileExists(DIR .. "/assets/c1.jpg")
            and lfs.attributes(DIR .. "/assets/covers", "mode") == nil,
        "36b: child -> parent (assets/covers -> assets)")
    -- Put a stylus .svg inside shared assets/ and migrate covers to img/covers -> .svg MUST stay in assets/!
    putFile(DIR .. "/assets/sketch.svg", "<svg/>")
    T.check(Cover.migrateFolder(DIR, "assets", "img/covers") == true
            and T.fileExists(DIR .. "/img/covers/c1.jpg")
            and T.fileExists(DIR .. "/assets/sketch.svg"),
        "36b: migrating covers out of shared assets/ preserves non-cover .svg drawings")
    os.remove(DIR .. "/assets/sketch.svg")
    os.execute('rmdir "' .. DIR .. '/assets"')
    T.check(Cover.migrateFolder(DIR, "img/covers", "assets") == true
            and lfs.attributes(DIR .. "/img", "mode") == nil,
        "36b: img/covers -> assets prunes empty img/")
    T.check(Cover.migrateFolder(DIR, "assets", "assets/covers") == true
            and T.fileExists(DIR .. "/assets/covers/c1.jpg")
            and not T.fileExists(DIR .. "/assets/c1.jpg"),
        "36b: parent -> child (assets -> assets/covers) succeeds and returns true")
    T.check(Cover.migrateFolder(DIR, "assets/covers", "covers") == true
            and T.fileExists(DIR .. "/covers/c1.jpg")
            and lfs.attributes(DIR .. "/assets", "mode") == nil,
        "36b: nested -> flat (assets/covers -> covers) prunes empty assets/")

    -- Empty child -> parent (assets/covers -> assets) must NOT delete destination assets/
    os.execute('mkdir -p "' .. DIR .. '/assets/covers"')
    T.check(Cover.migrateFolder(DIR, "assets/covers", "assets") == true
            and lfs.attributes(DIR .. "/assets", "mode") == "directory"
            and lfs.attributes(DIR .. "/assets/covers", "mode") == nil,
        "36b: empty child -> parent keeps target parent directory intact")

    -- 36c. Step-by-step WebDAV MKCOL, author subfolder ../assets/covers, Index, reuploadAll, and pending remap
    uploadSetup()
    cleanDir()
    NetworkMgr.connected = true
    BookInfo.cover_bb = fakeBB(400, 600)
    store.tomedown.covers = true
    shared.setCoversFolder("assets/covers")
    shared.setDrawingsFolder("assets/drawings")
    shared.setFolderLayout("author")

    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()

    -- Verify step-by-step MKCOL created "assets" at root and "covers" inside "/Bookshelf/Kindle/assets"
    local saw_assets_mkcol, saw_covers_mkcol = false, false
    for __, cf in ipairs(created_folders) do
        if cf.url == "/Bookshelf/Kindle" and cf.name == "assets" then
            saw_assets_mkcol = true
        elseif cf.url == "/Bookshelf/Kindle/assets" and cf.name == "covers" then
            saw_covers_mkcol = true
        end
    end
    T.check(saw_assets_mkcol and saw_covers_mkcol,
        "36c: WebDAV MKCOL builds nested folder step-by-step (assets, then assets/covers)")

    -- Verify ../assets/covers in author-subfolder book .md and root-relative assets/covers in 00 - Index.md
    local author_md_path = DIR .. "/Arthur Machen/" .. BASE .. ".md"
    local author_md = T.readFile(author_md_path) or ""
    local root_idx = T.readFile(INDEX_PATH) or ""
    T.check(T.contains(author_md, 'cover: "../assets/covers/' .. BASE .. '.jpg"')
            and T.contains(author_md, 'src="../assets/covers/' .. BASE .. '.jpg"'),
        "36c: book inside author subfolder links cover via ../assets/covers/")
    T.check(T.contains(root_idx, 'src="assets/covers/' .. BASE .. '.jpg"'),
        "36c: 00 - Index.md links cover via root-relative assets/covers/")

    -- Verify reuploadAll ignores stray .md inside assets/ root while uploading nested cover
    putFile(DIR .. "/assets/stray_readme.md", "should not be treated as a book note")
    os.execute('mkdir -p "' .. DIR .. '/assets/covers"')
    putFile(DIR .. "/assets/covers/" .. BASE .. ".jpg", "JPGDATA")
    resetUpload()
    plugin:reuploadAll(nil)
    UIManager:runPending()
    local uploaded_stray = false
    local uploaded_nested_cover = false
    for __, u in ipairs(uploads) do
        if T.contains(u.path, "stray_readme.md") then
            uploaded_stray = true
        end
        if u.path == DIR .. "/assets/covers/" .. BASE .. ".jpg"
                and u.url == "/Bookshelf/Kindle/assets/covers" then
            uploaded_nested_cover = true
        end
    end
    T.check(not uploaded_stray and uploaded_nested_cover,
        "36c: reuploadAll skips assets/ root for note scan and uploads nested cover to /assets/covers")
    os.remove(DIR .. "/assets/stray_readme.md")

    -- Verify offline pending_uploads remap when folder is renamed via InputDialog
    NetworkMgr.connected = false
    plugin:runExport({ FILE }, { force = true })
    local old_pending_cover = DIR .. "/assets/covers/" .. BASE .. ".jpg"
    T.check(store.tomedown.pending_uploads[old_pending_cover] == true,
        "36c: offline export queued nested cover in pending_uploads")
    plugin:editCoversFolder(nil)
    InputDialog.last.input_text = "covers"
    InputDialog.last:simulateSave()
    local new_pending_cover = DIR .. "/covers/" .. BASE .. ".jpg"
    T.check(store.tomedown.pending_uploads[old_pending_cover] == nil
            and store.tomedown.pending_uploads[new_pending_cover] == true
            and T.fileExists(new_pending_cover),
        "36c: renaming covers folder remaps pending_uploads to the migrated file path")

    -- Clean up section 36 state
    NetworkMgr.connected = true
    shared.setCoversFolder("covers")
    shared.setDrawingsFolder("drawings")
    shared.setFolderLayout("flat")
    store.tomedown.covers = nil
    store.tomedown.pending_uploads = {}
    cleanDir()
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    UIManager:reset()
end

-- 37. Highlight colour label & custom aliases (global, per-book, menu, backup, export)
do
    local shared = require("tomedown_shared")
    local function findMenuItem(items, prefix)
        for __, item in ipairs(items or {}) do
            local label = item.text or (item.text_func and item.text_func()) or ""
            if T.contains(label, prefix) then
                return item
            end
        end
        return nil
    end
    T.check(shared.getHighlightColor() == false,
        "37: highlight_color defaults to false")

    -- CleanAnnotations preserves item.color
    local colored_raw = {
        {
            drawer = "lighten",
            color = "yellow",
            text = "Colored insight",
            chapter = "Ch 1",
            pageno = 10,
            pageref = "10",
            datetime = "2026-09-02 10:00:00",
        },
        {
            drawer = "lighten",
            color = "blue",
            text = "Blue question",
            chapter = "Ch 1",
            pageno = 11,
            pageref = "11",
            datetime = "2026-09-02 10:05:00",
        },
    }
    local cleaned_col = plugin:cleanAnnotations(colored_raw)
    T.check(#cleaned_col == 2 and cleaned_col[1].color == "yellow" and cleaned_col[2].color == "blue",
        "37: cleanAnnotations preserves highlight color")

    -- Settings menu has Highlight color toggle and dependent Color aliases submenu
    local nh_menu = settings[3].sub_item_table_func()
    local hc_row = findMenuItem(nh_menu, "Highlight color")
    local alias_row = findMenuItem(nh_menu, "Color aliases")
    T.check(hc_row ~= nil and alias_row ~= nil,
        "37: Notes & highlights menu exposes Highlight color and Color aliases")
    T.check(hc_row.checked_func() == false and alias_row.enabled_func() == false,
        "37: Color aliases submenu is disabled while Highlight color is off")

    hc_row.callback()
    T.check(shared.getHighlightColor() == true and alias_row.enabled_func() == true,
        "37: toggling Highlight color enables it and unlocks Color aliases submenu")

    -- Set alias for Yellow -> Key idea via menu InputDialog
    local yellow_row = findMenuItem(alias_row.sub_item_table_func(), "Yellow")
    T.check(yellow_row ~= nil, "37: Color aliases submenu lists Yellow")
    yellow_row.callback()
    InputDialog.last.input_text = "Key idea"
    InputDialog.last:simulateSave()
    T.check(shared.getHighlightColorAliases().yellow == "Key idea",
        "37: InputDialog saves custom alias for Yellow")

    -- Export with color enabled + alias
    local saved_anns = BookList.registry[FILE].annotations
    BookList.registry[FILE].annotations = colored_raw
    cleanDir()
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    local exported_col_md = T.readFile(DIR .. "/" .. BASE .. ".md") or ""
    T.check(T.contains(exported_col_md, "· Key idea\n")
            and T.contains(exported_col_md, "· Blue\n"),
        "37: exported Markdown appends mapped alias 'Key idea' and plain 'Blue'")

    -- Per-book override: disable highlight_color for this book alone
    shared.setBookStyleOverride(FILE, "highlight_color", false)
    T.check(shared.getHighlightColor(FILE) == false and shared.getHighlightColor("/other.epub") == true,
        "37: per-book highlight_color override isolates single book")
    plugin:invalidateExportHash(FILE)
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    local perbook_off_md = T.readFile(DIR .. "/" .. BASE .. ".md") or ""
    T.check(not T.contains(perbook_off_md, "Key idea") and not T.contains(perbook_off_md, "· Blue"),
        "37: per-book override false omits colour labels from book Markdown")

    -- Current book -> Format & layout -> Notes & highlights exposes Highlight color: %1 and Color aliases
    local fmt_sub = plugin:genBookStyleMenu(FILE)
    local cur_nh = findMenuItem(fmt_sub, "Notes & highlights").sub_item_table_func()
    T.check(findMenuItem(cur_nh, "Highlight color:") ~= nil,
        "37: Current book -> Format & layout -> Notes & highlights exposes Highlight color override")
    T.check(findMenuItem(cur_nh, "Color aliases") ~= nil,
        "37: Current book -> Format & layout -> Notes & highlights exposes Color aliases")

    -- Settings backup round-trip preserves highlight_color and highlight_color_aliases
    local bkp_path = DIR .. "/tomedown_settings_backup.lua"
    T.check(shared.exportSettingsToFile(bkp_path) == true, "37: settings backup exported")
    local reset_row = findMenuItem(alias_row.sub_item_table_func(), "Reset all aliases")
    T.check(reset_row ~= nil and reset_row.enabled_func() == true, "37: Reset all aliases enabled when alias exists")
    reset_row.callback()
    T.check(next(shared.getHighlightColorAliases()) == nil, "37: Reset all aliases clears map")
    shared.setHighlightColor(false)
    T.check(shared.restoreSettingsFromFile(bkp_path) == true
            and shared.getHighlightColor() == true
            and shared.getHighlightColorAliases().yellow == "Key idea",
        "37: settings backup restore recovers highlight_color and aliases")

    -- KOReader custom highlight color names fallback (e.g. user patch on ReaderHighlight)
    do
        local fake_ko_t = function(s)
            if s == "Red" then return "Rosso" end
            return s
        end
        local fake_rh = {
            highlight_colors = {
                { "Rosso", "red" },         -- stock localized name -> must NOT be treated as custom
                { "Yellow", "yellow" },     -- stock English name -> must NOT be treated as custom
                { "Vocabulary", "blue" },   -- user-renamed colour -> must be picked up
                { "Favourite", "green" },   -- user-renamed colour -> must be picked up
            },
            getHighlightColorString = function(self, key)
                for __, pair in ipairs(self.highlight_colors) do
                    if pair[2] == key then return pair[1] end
                end
                return key
            end,
        }
        local ko_names = shared.getKOReaderHighlightColorNames(fake_rh, fake_ko_t)
        T.check(ko_names.blue == "Vocabulary" and ko_names.green == "Favourite"
                and ko_names.red == nil and ko_names.yellow == nil,
            "37: getKOReaderHighlightColorNames detects only user-renamed colours, ignoring stock/localized defaults")

        local eff_aliases = shared.getEffectiveHighlightColorAliases(fake_rh, fake_ko_t)
        T.check(eff_aliases.yellow == "Key idea" and eff_aliases.blue == "Vocabulary"
                and eff_aliases.green == "Favourite",
            "37: Tomedown Color aliases take precedence over KOReader renamed colour fallback")

        -- End-to-end export picks up ReaderHighlight fallback without polluting Tomedown's own alias map
        local prev_rh = package.loaded["apps/reader/modules/readerhighlight"]
        local prev_gt = package.loaded["gettext"]
        package.loaded["apps/reader/modules/readerhighlight"] = fake_rh
        package.loaded["gettext"] = fake_ko_t
        shared.clearBookStyleOverrides(FILE)
        plugin:invalidateExportHash(FILE)
        cleanDir()
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        local fallback_md = T.readFile(DIR .. "/" .. BASE .. ".md") or ""
        package.loaded["apps/reader/modules/readerhighlight"] = prev_rh
        package.loaded["gettext"] = prev_gt
        T.check(T.contains(fallback_md, "· Key idea\n")
                and T.contains(fallback_md, "· Vocabulary\n"),
            "37: exported Markdown uses Tomedown alias for Yellow and KOReader renamed fallback for Blue")
        T.check(shared.getHighlightColorAliases().blue == nil,
            "37: KOReader fallback never pollutes Tomedown's saved highlight_color_aliases")
    end

    -- Clean up section 37 state
    shared.clearBookStyleOverrides(FILE)
    shared.setHighlightColor(false)
    shared.resetHighlightColorAliases()
    BookList.registry[FILE].annotations = saved_anns
    cleanDir()
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()
    UIManager:reset()

    -- 38. Highlight separator: Global vs Current book independence
    do
        local sep_anns1 = {
            { drawer = "lighten", text = "Quote A1", chapter = "Ch 1", pageno = 10, datetime = "2026-09-03 10:00:00" },
            { drawer = "lighten", text = "Quote A2", chapter = "Ch 1", pageno = 11, datetime = "2026-09-03 10:05:00", note = "Note A2" },
        }
        local sep_anns2 = {
            { drawer = "lighten", text = "Quote B1", chapter = "Ch 1", pageno = 3, datetime = "2026-09-03 11:00:00" },
            { drawer = "lighten", text = "Quote B2", chapter = "Ch 1", pageno = 4, datetime = "2026-09-03 11:05:00" },
        }
        local prev_a1 = BookList.registry[FILE].annotations
        local prev_a2 = BookList.registry[FILE2].annotations
        BookList.registry[FILE].annotations = sep_anns1
        BookList.registry[FILE2].annotations = sep_anns2
        plugin.ui.document = { file = FILE }

        -- 1) Set Global Highlight separator = "line" via Global Settings menu
        local g_settings = plugin:genSettingsMenu()
        local g_nh = findMenuItem(g_settings, "Notes & highlights").sub_item_table
        local g_sep = findMenuItem(g_nh, "Highlight separator:")
        T.check(g_sep ~= nil, "38: Global menu has Highlight separator row")
        findMenuItem(g_sep.sub_item_table, "Line (---)").callback()
        T.check(shared.getHighlightSeparator() == "line"
                and shared.getHighlightSeparator(FILE) == "line"
                and shared.getHighlightSeparator(FILE2) == "line",
            "38: Global Highlight separator set to line")

        -- 2) In Current book (FILE), set Highlight separator = "dots"
        local b_style = plugin:genBookStyleMenu(FILE)
        local b_nh = findMenuItem(b_style, "Notes & highlights").sub_item_table_func()
        local b_sep = findMenuItem(b_nh, "Highlight separator:")
        T.check(b_sep ~= nil and b_sep.mandatory_func() == "Global", "38: Current book Highlight separator starts on Global")
        findMenuItem(b_sep.sub_item_table, "Dots (· · ·)").callback()
        T.check(b_sep.mandatory_func() == "Custom"
                and shared.getHighlightSeparator(FILE) == "dots"
                and shared.getHighlightSeparator(FILE2) == "line"
                and shared.getHighlightSeparator() == "line",
            "38: Current book override to dots is independent from Global line")

        plugin:runExport({ FILE, FILE2 }, {})
        UIManager:runPending()
        local f1_base = (store.tomedown.exports[FILE] or {}).base
        local f2_base = (store.tomedown.exports[FILE2] or {}).base
        local f1_md = T.readFile(DIR .. "/" .. f1_base .. ".md") or ""
        local f2_md = T.readFile(DIR .. "/" .. f2_base .. ".md") or ""
        local tr = require("tomedown_render")
        local dt_a1 = tr.fmtDateTime("2026-09-03 10:00:00")
        local dt_b1 = tr.fmtDateTime("2026-09-03 11:00:00")
        T.check(T.contains(f1_md, "# Ch 1") and T.contains(f1_md, "\n· · ·\n"),
            "38: FILE exports with per-book dots and # Ch 1 while Global is line")
        T.check(T.contains(f2_md, "## Ch 1") and T.contains(f2_md, "**p. 3** · " .. dt_b1 .. "\n\n---\n\n> Quote B2"),
            "38: FILE2 exports with Global line and promoted ## Ch 1")

        -- 3) Change Current book (FILE) to Editorial + Dots (· · ·)
        findMenuItem(b_sep.sub_item_table, "Editorial + Dots (· · ·)").callback()
        T.check(shared.getHighlightSeparator(FILE) == "editorial_dots",
            "38: Current book updated to editorial_dots")

        -- 4) Change Global from Line to Dots and run Export all books again:
        -- FILE must keep editorial_dots while FILE2 switches to dots
        findMenuItem(g_sep.sub_item_table, "Dots (· · ·)").callback()
        T.check(shared.getHighlightSeparator() == "dots"
                and shared.getHighlightSeparator(FILE) == "editorial_dots"
                and shared.getHighlightSeparator(FILE2) == "dots",
            "38: Changing Global to dots preserves FILE's editorial_dots override")
        plugin:runExport({ FILE, FILE2 }, {})
        UIManager:runPending()
        f1_md = T.readFile(DIR .. "/" .. f1_base .. ".md") or ""
        f2_md = T.readFile(DIR .. "/" .. f2_base .. ".md") or ""
        T.check(T.contains(f1_md, "> Quote A1\n> — *p. 10 · " .. dt_a1 .. "*\n\n· · ·\n")
                and T.contains(f1_md, ":* Note A2") or T.contains(f1_md, ":** Note A2"),
            "38: FILE retains editorial_dots after Global changed to dots and Export all books again ran")
        T.check(T.contains(f2_md, "# Ch 1")
                and T.contains(f2_md, "- **p. 3** · " .. dt_b1 .. "\n\n· · ·\n\n> Quote B2"),
            "38: FILE2 updates to Global dots after Export all books again")

        -- 5) Reset Current book (FILE) to Follow global setting
        findMenuItem(b_sep.sub_item_table, "Follow global setting").callback()
        T.check(b_sep.mandatory_func() == "Global"
                and shared.getHighlightSeparator(FILE) == "dots",
            "38: Follow global setting clears per-book override")

        shared.setHighlightSeparator("none")
        shared.clearBookStyleOverrides(FILE)
        BookList.registry[FILE].annotations = prev_a1
        BookList.registry[FILE2].annotations = prev_a2
        cleanDir()
        plugin:runExport({ FILE }, { force = true })
        UIManager:runPending()
        UIManager:reset()
    end

    -- 39. PDF area highlights, in-page coordinate sorting, strict weak order
    --     on mixed sort_pos/no-sort_pos items, and pcall guards on buildBook
    do
        -- 39a. Area highlight on paged doc (pos0 table and pboxes-only fallback)
        --      is kept with *Area highlight* marker and stable id_text="area";
        --      empty EPUB highlight is still dropped.
        local raw_area = {
            {
                drawer = "lighten",
                text = "",
                pageno = 4,
                datetime = "2026-12-01 10:00:00",
                pos0 = { page = 4, x = 40, y = 120 },
            },
            {
                drawer = "lighten",
                text = "   ",
                pageno = 4,
                datetime = "2026-12-01 10:01:00",
                pboxes = { { x = 80, y = 260, w = 100, h = 50 } },
            },
            {
                drawer = "lighten",
                text = "",
                pageno = 4,
                datetime = "2026-12-01 10:02:00",
                pos0 = "/body/DocFragment[2]/body/p[1]/text().0",
            },
        }
        local cleaned_area = plugin:cleanAnnotations(raw_area)
        T.check(#cleaned_area == 2, "39a: two paged area highlights kept, empty EPUB highlight dropped")
        T.check(cleaned_area[1].area == true
                and cleaned_area[1].text == "*Area highlight*"
                and cleaned_area[1].id_text == "area"
                and cleaned_area[1].id_pos == "p4:120:40",
            "39a: pos0 table area highlight keeps marker, id_text='area', id_pos")
        T.check(cleaned_area[2].area == true
                and cleaned_area[2].text == "*Area highlight*"
                and cleaned_area[2].id_pos == "p4:260:80",
            "39a: pboxes-only fallback area highlight keeps coordinates and marker")

        -- 39b. PDF in-page reading order (y then x) with handwritten note last
        --      on the same page, independent of input order
        local pdf_raw = {
            { drawer = "lighten", text = "Bottom", pageno = 7, datetime = "2026-12-01 09:00:00",
              pos0 = { page = 7, x = 20, y = 300 } },
            { drawer = "lighten", text = "TopRight", pageno = 7, datetime = "2026-12-01 09:05:00",
              pos0 = { page = 7, x = 200, y = 50 } },
            { drawer = "lighten", text = "TopLeft", pageno = 7, datetime = "2026-12-01 09:10:00",
              pos0 = { page = 7, x = 30, y = 50 } },
        }
        local pdf_items = plugin:cleanAnnotations(pdf_raw)
        pdf_items[#pdf_items + 1] = {
            text = "Handwritten note",
            handwritten = true,
            sort_page = 7,
            sort_time = "2026-12-01 08:00:00",
        }
        plugin:sortAnnotations(pdf_items)
        T.check(pdf_items[1].text == "TopLeft"
                and pdf_items[2].text == "TopRight"
                and pdf_items[3].text == "Bottom"
                and pdf_items[4].handwritten == true,
            "39b: PDF highlights sort top-to-bottom then left-to-right, handwritten last on page")

        -- 39c. Mixed sort_pos / no-sort_pos transitivity: all 6 permutations of
        --      (A1, A2, B) on the same page produce the exact same order (A1, A2, B)
        local epub_pair = plugin:cleanAnnotations({
            { drawer = "lighten", text = "A1", pageno = 5, datetime = "2026-12-01 10:05:00",
              pos0 = "/body/DocFragment[1]/body/p[1]/text().0" },
            { drawer = "lighten", text = "A2", pageno = 5, datetime = "2026-12-01 10:01:00",
              pos0 = "/body/DocFragment[1]/body/p[3]/text().0" },
        })
        local a1, a2 = epub_pair[1], epub_pair[2]
        local b0 = { text = "B", handwritten = true, sort_page = 5, sort_time = "2026-12-01 10:03:00" }
        local perms = {
            { a1, a2, b0 }, { a1, b0, a2 }, { a2, a1, b0 },
            { a2, b0, a1 }, { b0, a1, a2 }, { b0, a2, a1 },
        }
        local all_same = true
        for __, p in ipairs(perms) do
            plugin:sortAnnotations(p)
            if p[1].text ~= "A1" or p[2].text ~= "A2" or p[3].text ~= "B" then
                all_same = false
                break
            end
        end
        T.check(all_same, "39c: mixed sort_pos/no-sort_pos yields identical order across all 6 permutations")

        -- 39d. buildIndexEntries and buildDigestBooks survive a throwing buildBook
        local orig_buildBook = plugin.buildBook
        local orig_listBookFiles = plugin.listBookFiles
        plugin.listBookFiles = function()
            return { "/corrupt/book.epub", FILE }
        end
        plugin.buildBook = function(self, f, live)
            if f == "/corrupt/book.epub" then
                error("simulated corrupt sdr")
            end
            return orig_buildBook(self, f, live)
        end
        local idx_ok, idx_entries = pcall(plugin.buildIndexEntries, plugin, DIR, store.tomedown.exports)
        local dig_ok, dig_books = pcall(plugin.buildDigestBooks, plugin)
        plugin.buildBook = orig_buildBook
        plugin.listBookFiles = orig_listBookFiles
        T.check(idx_ok and type(idx_entries) == "table" and #idx_entries >= 1,
            "39d: buildIndexEntries catches buildBook error and keeps valid books")
        T.check(dig_ok and type(dig_books) == "table" and #dig_books >= 1,
            "39d: buildIndexEntries/buildDigestBooks catch buildBook error")

        -- 39e. bookHighlights includes area snapshots (PDF & EPUB) and native area highlights
        ;(function()
        local saved_open = plugin.openReader
        local snap_annots = {
            { drawer = "lighten", text = "Regular text", pageno = 1 },
            { drawer = "lighten", text = "", pageno = 2, pboxes = { { x = 50, y = 120, w = 80, h = 40 } },
              pos0 = { x = 60, y = 135, page = 2 }, tomedown_snapshot = true, note = "Equation 1" },
            { drawer = "lighten", text = "", pageno = 3, pos0 = "/body/DocFragment[1]/body/p[2]",
              tomedown_snapshot = true, tomedown_snapshot_file = "tomedown_snapshots/snap-1.png",
              tomedown_special = true },
            { drawer = "lighten", text = "", page = 4, pos0 = { x = 5, y = 5, page = 4 } },
            { drawer = "pencil", text = "", pageno = 5, pos0 = { x = 1, y = 1, page = 5 } },
            { drawer = "lighten", text = "Sketch", pageno = 6, handwritten = true },
            { drawer = "lighten", text = "", pageno = 7 }, -- empty non-area: excluded
        }
        local jumped = {}
        local fake_view
        plugin.openReader = function()
            return {
                annotation = { annotations = snap_annots },
                view = fake_view,
                handleEvent = function(_, ev) jumped[#jumped + 1] = ev end,
            }
        end
        local all_hl = plugin:bookHighlights(FILE, "all")
        local note_hl = plugin:bookHighlights(FILE, "notes")
        local sp_hl = plugin:bookHighlights(FILE, "special")
        T.check(#all_hl == 4, "39e: bookHighlights(all) includes text + PDF/EPUB snapshots + native area, excludes pencil/handwritten/empty (got " .. #all_hl .. ")")
        T.check(#note_hl == 1 and note_hl[1].note == "Equation 1",
            "39e: bookHighlights(notes) includes note on area snapshot")
        T.check(#sp_hl == 1 and sp_hl[1].tomedown_snapshot_file == "tomedown_snapshots/snap-1.png",
            "39e: bookHighlights(special) includes special EPUB area snapshot")
        local saved_event = package.loaded["ui/event"]
        package.loaded["ui/event"] = { new = function(_, name, ...) return { name = name, args = { ... } } end }
        local Button = require("ui/widget/button")
        local btn_start = #Button.all
        local before_hl_card = #UIManager.shown
        plugin:openBookHighlights(FILE, "all")
        T.check(#UIManager.shown == before_hl_card + 1,
            "39e: openBookHighlights renders card with area snapshots")
        -- Tap PDF area snapshot row (2nd item) and EPUB area snapshot row (3rd item)
        local pdf_btn, epub_btn
        for b = btn_start + 1, #Button.all do
            local txt = tostring(Button.all[b].text or "")
            if txt:find("✎", 1, true) and txt:find("Area snapshot", 1, true) then pdf_btn = Button.all[b] end
            if txt:find("★", 1, true) and txt:find("Area snapshot", 1, true) then epub_btn = Button.all[b] end
        end
        T.check(pdf_btn ~= nil and epub_btn ~= nil,
            "39e: openBookHighlights renders [Area snapshot] rows for PDF and EPUB")
        if pdf_btn then pdf_btn.callback() end
        if epub_btn then epub_btn.callback() end
        T.check(jumped[1] and jumped[1].name == "GotoPage"
                and jumped[1].args[1] == 2 and jumped[1].args[2] == nil,
            "39e: tapping PDF area snapshot resets to top of page first")
        T.check(jumped[2] and jumped[2].name == "GotoPage"
                and jumped[2].args[1] == 2 and type(jumped[2].args[2]) == "table"
                and jumped[2].args[2].x == 30 and jumped[2].args[2].y == 20,
            "39e: tapping PDF area snapshot pans to padded topmost pbox pos")
        T.check(jumped[3] and jumped[3].name == "GotoXPointer"
                and jumped[3].args[1] == "/body/DocFragment[1]/body/p[2]"
                and jumped[3].args[2] == "/body/DocFragment[1]/body/p[2]",
            "39e: tapping EPUB area snapshot passes xpointer + marker to GotoXPointer")
        -- Fit-to-page single-page mode (Kindle/Kobo default): skips redundant second GotoPage
        jumped = {}
        fake_view = { page_scroll = false, state = { zoom = 2 },
            page_area = { x = 0, y = 0, w = 800, h = 1200 },
            visible_area = { x = 0, y = 0, w = 800, h = 1200 } }
        btn_start = #Button.all
        plugin:openBookHighlights(FILE, "all")
        for b = btn_start + 1, #Button.all do
            local txt = tostring(Button.all[b].text or "")
            if txt:find("✎", 1, true) and txt:find("Area snapshot", 1, true) then
                Button.all[b].callback()
                break
            end
        end
        T.check(#jumped == 1 and jumped[1].name == "GotoPage" and jumped[1].args[2] == nil,
            "39e: fit-to-page single-page mode emits only 1 GotoPage event")
        -- Scroll mode top-of-cropped-page guard: never emits negative scroll pan
        jumped = {}
        fake_view = { page_scroll = true, state = { zoom = 2 },
            page_area = { x = 0, y = 200, w = 800, h = 2000 },
            visible_area = { x = 0, y = 200, w = 800, h = 1000 } }
        btn_start = #Button.all
        plugin:openBookHighlights(FILE, "all")
        for b = btn_start + 1, #Button.all do
            local txt = tostring(Button.all[b].text or "")
            if txt:find("✎", 1, true) and txt:find("Area snapshot", 1, true) then
                Button.all[b].callback()
                break
            end
        end
        T.check(#jumped == 1 and jumped[1].name == "GotoPage" and jumped[1].args[2] == nil,
            "39e: scroll mode skips second GotoPage when pos lies above cropped page_area.y")
        local before_notes_card = #UIManager.shown
        plugin:openBookHighlights(FILE, "notes")
        T.check(#UIManager.shown == before_notes_card + 1,
            "39e: openBookHighlights(notes) renders card for snapshot note")
        package.loaded["ui/event"] = saved_event
        plugin.openReader = saved_open
        end)()
    end
end

-- 36. Board & canvas: same rows in Global and Current book -> Notes & highlights
do
    local shared = require("tomedown_shared")
    local saved_export = store.tomedown.board_export
    local saved_canvas = store.tomedown.board_canvas
    local saved_scale = store.tomedown.board_canvas_scale
    local saved_records = store.tomedown.exports
    shared.clearBookStyleOverrides(FILE)

    store.tomedown.board_export, store.tomedown.board_canvas = nil, nil
    store.tomedown.board_canvas_scale = nil
    store.tomedown.board_canvas_edges = nil
    store.tomedown.board_canvas_vault_folder = nil

    local function findGlobalBoardRow()
        for __, row in ipairs(plugin:genSettingsMenu()[3].sub_item_table_func()) do
            if row.text_func and row.text_func():find("Board in note", 1, true) == 1 then
                return row
            end
        end
        return nil
    end
    local function findBookBoardRow(target_file)
        for __, row in ipairs(plugin:genBookStyleMenu(target_file or FILE)) do
            if row.key == "book_notes_highlights" then
                for __, item in ipairs(row.sub_item_table_func()) do
                    if item.text_func and item.text_func():find("Board in note", 1, true) == 1 then
                        return item
                    end
                end
            end
        end
        return nil
    end

    -- 36a. Visibility gating: tied strictly to the Ink Away plugin being loaded
    T.check(findGlobalBoardRow() == nil and findBookBoardRow(FILE) == nil,
        "36a: Board in note hidden in Global and Current book when Ink Away is not loaded")

    -- Leftover global/per-book settings, ink away folder, and sidecar links do not show the row
    -- once Ink Away is disabled or uninstalled
    store.tomedown.board_canvas = true
    shared.setBookStyleOverride(FILE, "board_export", "inline")
    local saved_data_dir = DataStorage.data_dir
    local sync_root = saved_data_dir .. "/test_inkaway_menu_sync"
    T.rmrf(sync_root)
    lfs.mkdir(sync_root)
    DataStorage.data_dir = sync_root
    lfs.mkdir(sync_root .. "/ink away")
    local linked_book = sync_root .. "/Linked.epub"
    local lf = io.open(linked_book, "wb"); lf:write("epub"); lf:close()
    lfs.mkdir(linked_book .. ".sdr")
    local sf = io.open(linked_book .. ".sdr/inkaway.lua", "wb")
    sf:write('return { board = "/tmp/boards/demo.inkaway" }\n'); sf:close()
    T.check(findGlobalBoardRow() == nil
            and findBookBoardRow(FILE) == nil
            and findBookBoardRow(linked_book) == nil,
        "36a: leftover board settings, ink away folder, or sidecar link stay hidden without Ink Away")
    store.tomedown.board_canvas = nil
    shared.clearBookStyleOverrides(FILE)
    DataStorage.data_dir = saved_data_dir
    T.rmrf(sync_root)

    -- Mount Ink Away widget on ui: row appears in both Global and Current book
    ui[#ui + 1] = { name = "inkaway" }
    local board_row = findGlobalBoardRow()
    local board_menu = board_row and board_row.sub_item_table
    T.check(board_row ~= nil and findBookBoardRow(FILE) ~= nil,
        "36a: Board in note appears in Global and Current book once Ink Away is loaded")
    T.check(board_menu and #board_menu == 6,
        "36: global board rows without Off (section, inline, canvas, scale, connections, folder)")
    board_menu[3].callback() -- Export Obsidian .canvas on
    T.check(store.tomedown.board_canvas == true and store.tomedown.board_export == nil,
        "36: global .canvas toggle on leaves the mode alone")
    board_menu = board_row.sub_item_table_func()
    T.check(#board_menu == 7 and board_menu[3].text_func() == "Off (Canvas only)"
            and board_menu[3].checked_func() == false,
        "36: global Off appears with the canvas and starts unselected")
    local g_scale_ok = true
    for __, sr in ipairs(board_menu[5].sub_item_table_func()) do
        if sr.keep_menu_open ~= true then g_scale_ok = false end
    end
    local g_edges_ok = true
    for __, er in ipairs(board_menu[6].sub_item_table) do
        if er.keep_menu_open ~= true then g_edges_ok = false end
    end
    T.check(board_menu[1].keep_menu_open == true
            and board_menu[2].keep_menu_open == true
            and board_menu[3].keep_menu_open == true
            and g_scale_ok and g_edges_ok,
        "36: global board/canvas radio items set keep_menu_open = true")
    board_menu[3].callback() -- Off
    T.check(store.tomedown.board_export == "off" and store.tomedown.board_canvas == true
            and board_row.text_func() == "Board in note: Off (Canvas only)",
        "36: global Off + .canvas is canvas only")
    board_menu[4].callback() -- canvas back off
    T.check(store.tomedown.board_export == "section",
        "36: hiding the canvas clears the stale Off")
    T.check(#board_row.sub_item_table_func() == 6
            and board_row.text_func() == "Board in note: Board section",
        "36: global Off row disappears with the canvas")

    store.tomedown.board_export, store.tomedown.board_canvas = nil, nil
    store.tomedown.board_canvas_scale = 1.5
    store.tomedown.exports = { [FILE] = { hash = "x" }, ["/books/other.epub"] = { hash = "y" } }
    local function bookBoard()
        for __, row in ipairs(plugin:genBookStyleMenu(FILE)) do
            if row.key == "book_notes_highlights" then
                return row.sub_item_table_func()
            end
        end
    end
    local group = bookBoard()
    T.check(group[15].text_func() == "Board in note: Board section"
            and group[15].mandatory_func and group[15].mandatory_func() == "Global"
            and #group[15].sub_item_table_func() == 7,
        "36: per-book Board in note opens Follow global plus the six global rows")
    local menu = group[15].sub_item_table_func()
    T.check(menu[1].text == "Follow global setting" and menu[1].checked_func() == true
            and menu[2].checked_func() == false and menu[3].checked_func() == false,
        "36: per-book board starts on Follow global without checking inherited mode radio")
    menu[4].callback() -- Export Obsidian .canvas on
    group = bookBoard()
    menu = group[15].sub_item_table_func()
    T.check(shared.getBookStyleOverride(FILE, "board_canvas") == true
            and shared.getBookStyleOverride(FILE, "board_export") == nil
            and group[15].mandatory_func() == "Custom"
            and #menu == 8,
        "36: per-book .canvas toggle on leaves the mode alone and marks row Custom")
    T.check(menu[4].text_func() == "Off (Canvas only)" and menu[4].checked_func() == false
            and menu[1].checked_func() == false
            and menu[2].checked_func() == true and menu[3].checked_func() == false,
        "36: per-book Off appears unselected while inherited Board section stays checked")
    local b_scale_ok = true
    for __, sr in ipairs(menu[6].sub_item_table_func()) do
        if sr.keep_menu_open ~= true then b_scale_ok = false end
    end
    local b_edges_ok = true
    for __, er in ipairs(menu[7].sub_item_table) do
        if er.keep_menu_open ~= true then b_edges_ok = false end
    end
    T.check(menu[2].keep_menu_open == true
            and menu[3].keep_menu_open == true
            and menu[4].keep_menu_open == true
            and b_scale_ok and b_edges_ok,
        "36: per-book board/canvas radio items set keep_menu_open = true")
    menu[4].callback() -- Off
    group = bookBoard()
    menu = group[15].sub_item_table_func()
    T.check(shared.getBookStyleOverride(FILE, "board_export") == "off"
            and store.tomedown.board_export == nil and store.tomedown.board_canvas == nil,
        "36: per-book Off writes the override only")
    T.check(group[15].text_func() == "Board in note: Off (Canvas only)"
            and menu[1].checked_func() == false
            and menu[4].checked_func() == true
            and menu[2].checked_func() == false and menu[3].checked_func() == false,
        "36: per-book parent row mirrors the state, Follow global unchecks, only Off is checked")
    T.check(store.tomedown.exports[FILE].hash == nil
            and store.tomedown.exports["/books/other.epub"].hash == "y",
        "36: per-book Off invalidates this book only")

    local scale_row = menu[6].sub_item_table_func()
    T.check(#scale_row == 5, "36: per-book scale has no Follow global row of its own")
    scale_row[1].callback() -- 0.5
    T.check(shared.getBoardCanvasScale(FILE) == 0.5, "36: per-book scale 0.5")
    scale_row[5].callback() -- 2
    T.check(shared.getBoardCanvasScale(FILE) == 2 and shared.getBoardCanvasScale() == 1.5,
        "36: per-book scale 2 leaves the global value")

    local edges_row = menu[7].sub_item_table
    edges_row[2].callback() -- top pins
    T.check(shared.getBoardCanvasEdges(FILE) == "top",
        "36: per-book connections top pins")

    shared.setBoardCanvasVaultFolder("Study/BookOnly", FILE)
    T.check(shared.getBoardCanvasVaultFolder(FILE) == "Study/BookOnly"
            and shared.getBoardCanvasVaultFolder() == ""
            and menu[8].text_func() == "Folder inside the vault: Study/BookOnly",
        "36: per-book Folder inside the vault override updates row text and leaves global empty")

    menu = group[15].sub_item_table_func()
    menu[5].callback() -- canvas off
    group = bookBoard()
    menu = group[15].sub_item_table_func()
    T.check(shared.getBookStyleOverride(FILE, "board_canvas") == false
            and shared.getBookStyleOverride(FILE, "board_export") == "section"
            and menu[2].checked_func() == true
            and #menu == 7 and menu[4].text == "Export Obsidian .canvas"
            and group[15].text_func() == "Board in note: Board section",
        "36: per-book canvas off clears Off and hides its row")

    menu[1].callback() -- Follow global setting
    group = bookBoard()
    menu = group[15].sub_item_table_func()
    T.check(menu[1].checked_func() == true
            and menu[2].checked_func() == false and menu[3].checked_func() == false
            and group[15].mandatory_func() == "Global"
            and shared.getBookStyleOverride(FILE, "board_canvas") == nil
            and shared.getBookStyleOverride(FILE, "board_export") == nil
            and shared.getBookStyleOverride(FILE, "board_canvas_scale") == nil
            and shared.getBookStyleOverride(FILE, "board_canvas_edges") == nil
            and shared.getBookStyleOverride(FILE, "board_canvas_vault_folder") == nil,
        "36: Follow global setting clears every board override of the book")

    ui[#ui] = nil
    shared.clearBookStyleOverrides(FILE)
    store.tomedown.board_export = saved_export
    store.tomedown.board_canvas = saved_canvas
    store.tomedown.board_canvas_scale = saved_scale
    store.tomedown.exports = saved_records
end

-- 37: post-merge Ink Away sticker_hash and guaranteed export session cleanup on error
do
    local shared = require("tomedown_shared")
    local Konnotation = require("tomedown_konnotation")
    local Handwritten = require("tomedown_handwritten")
    local saved_clean_hw = plugin.cleanHandwritten
    local saved_sticker_hash = Konnotation.stickerHashKey
    local saved_merge_tags = shared.mergeKnownTags
    local saved_book_cache = plugin.book_cache
    local saved_kn_session = Konnotation.setExportSession
    local saved_hw_session = Handwritten.setExportSession
    local saved_kn_mode = store.tomedown.konnotation_stickers
    local saved_board_export = store.tomedown.board_export
    local saved_inc_hw = store.tomedown.include_handwritten
    local saved_file_overrides = shared.getBookStyleOverride(FILE, "konnotation_stickers")

    store.tomedown.konnotation_stickers = "image"
    store.tomedown.board_export = "inline"
    store.tomedown.include_handwritten = true
    shared.setBookStyleOverride(FILE, "konnotation_stickers", nil)

    plugin.book_cache = nil
    local baseline_book = plugin:buildBook(FILE)
    local target_hl = baseline_book and baseline_book.annotations and baseline_book.annotations[1]
    T.check(target_hl ~= nil and target_hl.id_seed ~= nil,
        "37: fixture book has a highlight with id_seed")

    local stub_hash_ver = "v1"
    local seen_notes = {}
    Konnotation.stickerHashKey = function(note)
        seen_notes[#seen_notes + 1] = note
        if note and note:find("[sticker: merged/cat]", 1, true) then
            return "merged/cat.png:" .. stub_hash_ver
        end
        return nil
    end
    plugin.cleanHandwritten = function()
        return {
            {
                handwritten = false,
                merge_hl_dt = target_hl.id_seed,
                note = "[sticker: merged/cat]",
            },
        }
    end

    plugin.book_cache = nil
    local b1 = plugin:buildBook(FILE)
    local merged_hl = b1.annotations[1]
    local found_merged_note = false
    for __, n in ipairs(seen_notes) do
        if type(n) == "string" and n:find("[sticker: merged/cat]", 1, true) then
            found_merged_note = true
            break
        end
    end
    T.check(found_merged_note and merged_hl.sticker_hash == "merged/cat.png:v1",
        "37: sticker_hash is computed after Ink Away note merge")

    stub_hash_ver = "v2"
    plugin.book_cache = nil
    local b2 = plugin:buildBook(FILE)
    T.check(b2.annotations[1].sticker_hash == "merged/cat.png:v2" and b1.hash ~= b2.hash,
        "37: changed merged sticker image invalidates book.hash")

    -- Verify flipping/rotating a sticker in KOnnotation memoria.lua invalidates book.hash.
    local saved_load_mem = Konnotation.loadMemoria
    local saved_find_tr = Konnotation.findStickerTransform
    local seen_tr
    Konnotation.loadMemoria = function() return { books = {} } end
    Konnotation.findStickerTransform = function() return { flip = true, rot = 90 } end
    Konnotation.stickerHashKey = function(note, _, tr)
        seen_tr = tr
        if note and note:find("[sticker: merged/cat]", 1, true) then
            local sfx = (tr and tr.flip and "-fh" or "") .. (tr and tr.rot and ("-r" .. tr.rot) or "")
            return "merged/cat.png:v2" .. sfx
        end
        return nil
    end
    plugin.book_cache = nil
    local b3 = plugin:buildBook(FILE)
    T.check(seen_tr and seen_tr.flip == true and seen_tr.rot == 90
            and b3.annotations[1].sticker_transform and b3.annotations[1].sticker_transform.rot == 90
            and b3.hash ~= b2.hash,
        "37: sticker flip/rot transform invalidates sticker_hash and book.hash")
    Konnotation.loadMemoria = saved_load_mem
    Konnotation.findStickerTransform = saved_find_tr

    plugin.cleanHandwritten = saved_clean_hw
    Konnotation.stickerHashKey = saved_sticker_hash

    -- Verify runExport and exportDigest always call setExportSession(false) on error.
    local events = {}
    Konnotation.setExportSession = function(active)
        events[#events + 1] = "kn:" .. tostring(active)
        saved_kn_session(active)
    end
    Handwritten.setExportSession = function(active)
        events[#events + 1] = "hw:" .. tostring(active)
        saved_hw_session(active)
    end
    shared.mergeKnownTags = function()
        error("boom-export")
    end

    local ok_exp, err_exp = pcall(plugin.runExport, plugin, { FILE }, {})
    T.check(not ok_exp and tostring(err_exp):find("boom-export", 1, true) ~= nil,
        "37: runExport propagates unexpected error")
    T.check(events[#events - 1] == "hw:false" and events[#events] == "kn:false",
        "37: runExport always resets Handwritten and Konnotation export sessions on error")

    events = {}
    local saved_build_digest = plugin.buildDigestBooks
    plugin.buildDigestBooks = function()
        error("boom-digest")
    end
    local ok_dig, err_dig = pcall(plugin.exportDigest, plugin)
    T.check(not ok_dig and tostring(err_dig):find("boom-digest", 1, true) ~= nil,
        "37: exportDigest propagates unexpected error")
    T.check(events[#events] == "kn:false",
        "37: exportDigest always resets Konnotation export session on error")

    -- Verify buildBook prefers live open.doc_settings over flushed BookList doc_settings
    -- when resolving KOnnotation preset labels for the currently open book.
    local saved_apply = Konnotation.applyToAnnotations
    local saved_ui_doc = ui.document
    local saved_ui_ds = ui.doc_settings
    local live_ds = { readSetting = function() return "ks-live" end }
    local seen_ds
    Konnotation.applyToAnnotations = function(_, doc_settings)
        seen_ds = doc_settings
    end
    ui.document = { file = FILE }
    ui.doc_settings = live_ds
    plugin.book_cache = nil
    plugin:buildBook(FILE)
    T.check(seen_ds == live_ds,
        "37: buildBook passes live open.doc_settings to Konnotation.applyToAnnotations")
    Konnotation.applyToAnnotations = saved_apply
    ui.document = saved_ui_doc
    ui.doc_settings = saved_ui_ds

    plugin.buildDigestBooks = saved_build_digest
    shared.mergeKnownTags = saved_merge_tags
    plugin.book_cache = saved_book_cache
    Konnotation.setExportSession = saved_kn_session
    Handwritten.setExportSession = saved_hw_session
    store.tomedown.konnotation_stickers = saved_kn_mode
    store.tomedown.board_export = saved_board_export
    store.tomedown.include_handwritten = saved_inc_hw
    shared.setBookStyleOverride(FILE, "konnotation_stickers", saved_file_overrides)
end

-- 38. handwritten_page_snippet: shared helper, export & digest call-site wiring, hw_assets persistence
do
    local Handwritten = require("tomedown_handwritten")
    local shared = require("tomedown_shared")
    local saved_snip = store.tomedown.handwritten_page_snippet
    local saved_book_style = store.tomedown.book_style
    local saved_exports = store.tomedown.exports
    local saved_ensure = Handwritten.ensureDrawings
    local saved_digest_dirty = store.tomedown.digest_dirty
    local saved_inc_hw = store.tomedown.include_handwritten

    shared.setHandwrittenPageSnippet(false)
    T.check(store.tomedown.handwritten_page_snippet == nil
            and shared.getHandwrittenPageSnippet() == false
            and shared.getHandwrittenPageSnippet(FILE) == false,
        "38a: global handwritten_page_snippet defaults to false and stores nil when disabled")
    shared.setHandwrittenPageSnippet(true)
    T.check(store.tomedown.handwritten_page_snippet == true
            and shared.getHandwrittenPageSnippet() == true
            and shared.getHandwrittenPageSnippet(FILE) == true,
        "38a: global handwritten_page_snippet true propagates to books following global")
    shared.setHandwrittenPageSnippet(false, FILE)
    T.check(shared.getHandwrittenPageSnippet(FILE) == false
            and shared.getHandwrittenPageSnippet() == true,
        "38a: per-book false overrides global true")
    shared.setHandwrittenPageSnippet(nil, FILE)
    T.check(shared.getHandwrittenPageSnippet(FILE) == true,
        "38a: per-book nil falls back to global setting")

    local captured = {}
    Handwritten.ensureDrawings = function(book, dir, folder, opts)
        captured[#captured + 1] = {
            file = opts and opts.file,
            page_snippet = opts and opts.page_snippet,
            document = opts and opts.document,
            prev_hw_assets = opts and opts.prev_hw_assets,
            base = book and book.base,
        }
        return {}, {}, true, { ["drawings/x.svg"] = "s1:deadbeef" }
    end

    store.tomedown.exports = {
        [FILE] = { hw_assets = { ["drawings/x.svg"] = "s0:11111111" } },
    }
    store.tomedown.include_handwritten = true
    local prev_doc = ui.document
    local fake_doc = { file = FILE }
    ui.document = fake_doc
    plugin.book_cache = nil
    plugin:runExport({ FILE }, { force = true })
    UIManager:runPending()

    local run_call = captured[1]
    T.check(run_call ~= nil
            and run_call.file == FILE
            and run_call.page_snippet == true
            and run_call.document == fake_doc
            and run_call.prev_hw_assets
            and run_call.prev_hw_assets["drawings/x.svg"] == "s0:11111111",
        "38b: runExportBody passes file, page_snippet, document, prev_hw_assets to ensureDrawings")
    T.check(store.tomedown.exports[FILE]
            and store.tomedown.exports[FILE].hw_assets
            and store.tomedown.exports[FILE].hw_assets["drawings/x.svg"] == "s1:deadbeef",
        "38b: runExportBody persists returned hw_assets in export_records[file]")

    captured = {}
    local saved_list = plugin.listBookFiles
    plugin.listBookFiles = function() return { FILE } end
    plugin:buildDigestBooks({})
    plugin.listBookFiles = saved_list
    local dig_call = captured[1]
    T.check(dig_call ~= nil
            and dig_call.file == FILE
            and dig_call.page_snippet == true
            and dig_call.document == fake_doc
            and dig_call.prev_hw_assets
            and dig_call.prev_hw_assets["drawings/x.svg"] == "s1:deadbeef",
        "38c: buildDigestBooks also passes file, page_snippet, document, prev_hw_assets to ensureDrawings")

    ui.document = prev_doc
    Handwritten.ensureDrawings = saved_ensure
    store.tomedown.handwritten_page_snippet = saved_snip
    store.tomedown.book_style = saved_book_style
    store.tomedown.exports = saved_exports
    store.tomedown.digest_dirty = saved_digest_dirty
    store.tomedown.include_handwritten = saved_inc_hw
end

T.finish("test_main")
