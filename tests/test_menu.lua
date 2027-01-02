--[[--
Dedicated test suite for tomedown_menu.lua.

Covers:
1. Recursive menu tree evaluation (text_func, checked_func, enabled_func,
   mandatory_func, sub_item_table_func) across FileManager, EPUB Reader,
   and PDF + Ink Away Reader contexts, plus context-gated rows.
2. Asset folder & filename template dialogs (editCustomFilenameTemplate,
   editDrawingsFolder, editSnapshotsFolder, chooseCloudFolder) including
   folder migration, offline upload remapping, and hash invalidation.
3. Frontmatter customization menus & dialogs (genFrontmatterFieldsMenu,
   refreshFrontmatterFieldsMenu, editFrontmatterOrder,
   editCustomFrontmatterFields) globally and per book.
4. Book visibility & imported book info workflows (bookVisibilityLabel,
   genBookVisibilityMenu, editBookVisibility, importBookInfo,
   confirmImportBookInfo, removeBookInfo, confirmRemoveBookInfo,
   bookInfoStatus/Rating/Review/Date labels & editBookInfoDate validation,
   openBookStatusEditor).
5. Free-text book tags dialog (editBookTagsText), special highlights
   (bookSpecialHighlights, openSpecialHighlights), backup menus & deletion
   confirmation (indexBackups, genBackupsMenu, askDeleteBackup), About card
   (showAbout), and topbar menu placement (buildMenuItem,
   refreshMenuPlacement, refreshCurrentBookMenu, refreshBookStyleMenu).
--]]
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")

local store = {}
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
    flush = function() end,
    isTrue = function() return false end,
}

package.loaded["ui/event"] = {
    new = function(_, name, ...)
        return { name = name, args = { ... } }
    end,
}

local GetText = require("gettext")
local DataStorage = require("datastorage")
local BookList = require("ui/widget/booklist")
local UIManager = require("ui/uimanager")
local util = require("util")
local shared = require("tomedown_shared")
local Plugin = require("main")

GetText.current_lang = nil

local WORK = DataStorage:getSettingsDir() .. "/test_menu_work"
local VAULT = WORK .. "/vault"
local EPUB_FILE = WORK .. "/books/Sample.epub"
local PDF_FILE = WORK .. "/books/Paper.pdf"

T.rmrf(WORK)
util.makePath(VAULT)
util.makePath(WORK .. "/books")

local function writeBytes(path, bytes)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        util.makePath(dir)
    end
    local f = assert(io.open(path, "wb"))
    f:write(bytes)
    f:close()
end

writeBytes(EPUB_FILE, "PK\3\4fake-epub")
writeBytes(PDF_FILE, "%PDF-1.4\n%%EOF\n")

store.tomedown = { local_dir = VAULT }

-- Track shown widgets and immediate scheduled callbacks when requested
local shown_widgets = {}
local scheduled_tasks = {}
local orig_show = UIManager.show
local orig_close = UIManager.close
local orig_schedule = UIManager.scheduleIn

UIManager.show = function(self, widget, ...)
    shown_widgets[#shown_widgets + 1] = widget
    if orig_show then
        return orig_show(self, widget, ...)
    end
end
UIManager.close = function(self, widget, ...)
    if orig_close then
        return orig_close(self, widget, ...)
    end
end
UIManager.scheduleIn = function(_, delay, fn)
    scheduled_tasks[#scheduled_tasks + 1] = { delay = delay, action = fn }
    return fn
end

local function lastShown()
    return shown_widgets[#shown_widgets]
end

local function flushScheduled()
    local pending = scheduled_tasks
    scheduled_tasks = {}
    for __, task in ipairs(pending) do
        if type(task.action) == "function" then
            task.action()
        end
    end
end

local function makePlugin(ui_overrides)
    local ui = {
        menu = { registerToMainMenu = function() end },
        bookinfo = {},
    }
    for k, v in pairs(ui_overrides or {}) do
        ui[k] = v
    end
    return Plugin:new{ ui = ui }
end

local function findRow(rows, pattern)
    for __, row in ipairs(rows or {}) do
        local label = row.text or (type(row.text_func) == "function" and row.text_func()) or ""
        if type(label) == "string" and label:find(pattern, 1, true) then
            return row, label
        end
    end
    return nil, nil
end

-- ==========================================================================
-- 1. Recursive menu tree evaluation & context gating
-- ==========================================================================
do
    local function walkMenu(rows, visited, stats)
        visited = visited or {}
        stats = stats or { rows = 0, funcs = 0, errors = {} }
        if type(rows) ~= "table" or visited[rows] then
            return stats
        end
        visited[rows] = true
        for idx, row in ipairs(rows) do
            if type(row) == "table" then
                stats.rows = stats.rows + 1
                if type(row.text_func) == "function" then
                    stats.funcs = stats.funcs + 1
                    local ok, val = pcall(row.text_func)
                    if not ok or type(val) ~= "string" or val == "" then
                        stats.errors[#stats.errors + 1] = "text_func[" .. idx .. "]: " .. tostring(val)
                    end
                end
                if type(row.checked_func) == "function" then
                    stats.funcs = stats.funcs + 1
                    local ok, val = pcall(row.checked_func)
                    if not ok or type(val) ~= "boolean" then
                        stats.errors[#stats.errors + 1] = "checked_func[" .. idx .. "]: " .. tostring(val)
                    end
                end
                if type(row.enabled_func) == "function" then
                    stats.funcs = stats.funcs + 1
                    local ok, val = pcall(row.enabled_func)
                    if not ok or type(val) ~= "boolean" then
                        stats.errors[#stats.errors + 1] = "enabled_func[" .. idx .. "]: " .. tostring(val)
                    end
                end
                if type(row.mandatory_func) == "function" then
                    stats.funcs = stats.funcs + 1
                    local ok, val = pcall(row.mandatory_func)
                    if not ok or (val ~= nil and type(val) ~= "string" and type(val) ~= "number") then
                        stats.errors[#stats.errors + 1] = "mandatory_func[" .. idx .. "]: " .. tostring(val)
                    end
                end
                local children = row.sub_item_table
                if not children and type(row.sub_item_table_func) == "function" then
                    stats.funcs = stats.funcs + 1
                    local ok, sub = pcall(row.sub_item_table_func)
                    if not ok or type(sub) ~= "table" then
                        stats.errors[#stats.errors + 1] = "sub_item_table_func[" .. idx .. "]: " .. tostring(sub)
                    else
                        children = sub
                    end
                end
                if type(children) == "table" then
                    walkMenu(children, visited, stats)
                end
            end
        end
        return stats
    end

    -- 1a. FileManager context (no open document, no Ink Away)
    local fm_plugin = makePlugin({})
    local fm_stats = walkMenu(fm_plugin:genBookMenu())
    T.check(fm_stats.rows > 80 and fm_stats.funcs > 60 and #fm_stats.errors == 0,
        "1a: FileManager menu tree evaluates cleanly (" .. fm_stats.rows .. " rows, " .. fm_stats.funcs .. " dynamic callbacks)")

    -- 1b. EPUB Reader context without Ink Away: hides Area snapshots mode & Board in note
    local epub_plugin = makePlugin({
        document = { file = EPUB_FILE, info = { has_pages = false } },
    })
    local epub_stats = walkMenu(epub_plugin:genBookMenu())
    T.check(epub_stats.rows > 120 and #epub_stats.errors == 0,
        "1b: EPUB Reader menu tree evaluates cleanly (" .. epub_stats.rows .. " rows)")

    local epub_style_rows = epub_plugin:genBookStyleMenu(EPUB_FILE)
    local epub_nh = findRow(epub_style_rows, "Notes & highlights")
    local epub_nh_sub = epub_nh and (epub_nh.sub_item_table or (epub_nh.sub_item_table_func and epub_nh.sub_item_table_func())) or {}
    T.check(findRow(epub_nh_sub, "Area snapshots") == nil,
        "1c: Current book -> Notes & highlights hides paged-only Area snapshots mode on EPUB")
    T.check(findRow(epub_nh_sub, "Board in note") == nil,
        "1d: Current book -> Notes & highlights hides Board in note when Ink Away is not loaded")

    -- 1c. PDF Reader context with Ink Away loaded: shows both Area snapshots & Board in note
    local pdf_plugin = makePlugin({
        document = { file = PDF_FILE, info = { has_pages = true } },
        paging = {},
        inkaway = { name = "inkaway" },
    })
    local pdf_stats = walkMenu(pdf_plugin:genBookMenu())
    T.check(pdf_stats.rows > epub_stats.rows and #pdf_stats.errors == 0,
        "1e: PDF + Ink Away Reader menu tree evaluates cleanly (" .. pdf_stats.rows .. " rows)")

    local pdf_style_rows = pdf_plugin:genBookStyleMenu(PDF_FILE)
    local pdf_nh = findRow(pdf_style_rows, "Notes & highlights")
    local pdf_nh_sub = pdf_nh and (pdf_nh.sub_item_table or (pdf_nh.sub_item_table_func and pdf_nh.sub_item_table_func())) or {}
    T.check(findRow(pdf_nh_sub, "Area snapshots") ~= nil,
        "1f: Current book -> Notes & highlights shows Area snapshots mode on paged PDF")
    T.check(findRow(pdf_nh_sub, "Board in note") ~= nil,
        "1g: Current book -> Notes & highlights shows Board in note when Ink Away is loaded")
end

-- ==========================================================================
-- 2. Cloud picker, filename template & asset folder migration dialogs
-- ==========================================================================
do
    shown_widgets = {}
    local no_cloud_plugin = makePlugin({})
    no_cloud_plugin:chooseCloudFolder()
    T.check(lastShown() and T.contains(lastShown().text, "Cloud storage"),
        "2a: chooseCloudFolder without CloudStorage plugin shows guidance InfoMessage")

    local picked_cb
    local updated = 0
    local touchmenu = { updateItems = function() updated = updated + 1 end }
    local cloud_plugin = makePlugin({
        cloudstorage = {
            onShowCloudStorageList = function(_, cb)
                picked_cb = cb
            end,
        },
    })
    cloud_plugin:chooseCloudFolder(touchmenu)
    picked_cb({ name = "Koofr", type = "webdav", url = "/Notes" })
    T.check(shared.getSetting("server") and shared.getSetting("server").name == "Koofr" and updated == 1,
        "2b: chooseCloudFolder stores picked server and updates touchmenu")

    -- editCustomFilenameTemplate
    local dlg = cloud_plugin:editCustomFilenameTemplate(touchmenu)
    dlg.getInputText = function() return "  %T (%A)  " end
    dlg.buttons[2][1].callback()
    T.check(shared.getFilenameTemplate() == "%T (%A)" and updated == 2,
        "2c: editCustomFilenameTemplate trims and saves custom template")

    dlg = cloud_plugin:editCustomFilenameTemplate(touchmenu)
    dlg.getInputText = function() return "%A - %T" end
    dlg.buttons[2][1].callback()
    T.check(shared.getSetting("filename_template") == nil and shared.getFilenameTemplate() == "%A - %T",
        "2d: editCustomFilenameTemplate resets setting to nil when matching default template")

    -- editDrawingsFolder: migration + pending_uploads remap + hash invalidation
    local old_draw = VAULT .. "/drawings/Sample - p1-1.svg"
    writeBytes(old_draw, "<svg/>")
    shared.setSetting("exports", { [EPUB_FILE] = { hash = "h_draw", base = "Sample" } })
    shared.setSetting("pending_uploads", { [old_draw] = true })
    shared.setSetting("digest_dirty", false)

    dlg = cloud_plugin:editDrawingsFolder(touchmenu)
    dlg.getInputText = function() return "assets/drawings" end
    dlg.buttons[2][1].callback()

    local new_draw = VAULT .. "/assets/drawings/Sample - p1-1.svg"
    T.check(shared.getDrawingsFolder() == "assets/drawings"
            and T.fileExists(new_draw)
            and not T.fileExists(old_draw)
            and shared.getSetting("pending_uploads", {})[new_draw] == true
            and shared.getSetting("exports", {})[EPUB_FILE].hash == nil
            and shared.getSetting("digest_dirty") == true,
        "2e: editDrawingsFolder migrates drawings, remaps pending uploads, and invalidates hashes")

    -- Saving unchanged drawings folder does not invalidate hashes
    shared.setSetting("exports", { [EPUB_FILE] = { hash = "h_keep", base = "Sample" } })
    dlg = cloud_plugin:editDrawingsFolder(touchmenu)
    dlg.getInputText = function() return "assets/drawings" end
    dlg.buttons[2][1].callback()
    T.check(shared.getSetting("exports", {})[EPUB_FILE].hash == "h_keep",
        "2f: editDrawingsFolder leaves export hashes intact when folder is unchanged")
    shared.setDrawingsFolder("drawings")

    -- editSnapshotsFolder: migration + pending_uploads remap + hash invalidation
    local old_snap = VAULT .. "/snapshots/Paper - snap-1.png"
    writeBytes(old_snap, "\137PNG")
    shared.setSetting("exports", { [PDF_FILE] = { hash = "h_snap", base = "Paper" } })
    shared.setSetting("pending_uploads", { [old_snap] = true })
    shared.setSetting("digest_dirty", false)

    dlg = cloud_plugin:editSnapshotsFolder(touchmenu)
    dlg.getInputText = function() return "assets/snaps" end
    dlg.buttons[2][1].callback()

    local new_snap = VAULT .. "/assets/snaps/Paper - snap-1.png"
    T.check(shared.getSnapshotsFolder() == "assets/snaps"
            and T.fileExists(new_snap)
            and not T.fileExists(old_snap)
            and shared.getSetting("pending_uploads", {})[new_snap] == true
            and shared.getSetting("exports", {})[PDF_FILE].hash == nil
            and shared.getSetting("digest_dirty") == true,
        "2g: editSnapshotsFolder migrates snapshots, remaps pending uploads, and invalidates hashes")
    shared.setSnapshotsFolder("snapshots")
end

-- ==========================================================================
-- 3. Frontmatter fields menu, custom fields & key order (global and per book)
-- ==========================================================================
do
    local p = makePlugin({ document = { file = EPUB_FILE } })
    local refreshed = 0
    local live_rows = {}
    local tm = {
        item_table = live_rows,
        updateItems = function() refreshed = refreshed + 1 end,
    }

    p:genFrontmatterFieldsMenu(nil, live_rows)
    local pages_row = findRow(live_rows, "Page count (pages)")
    T.check(pages_row and pages_row.checked_func() == true,
        "3a: global Frontmatter fields menu starts with optional keys enabled")

    shared.setSetting("exports", { [EPUB_FILE] = { hash = "h_fm", base = "Sample" } })
    pages_row.callback()
    T.check(pages_row.checked_func() == false
            and shared.isFrontmatterKeyEnabled("pages") == false
            and shared.getSetting("exports", {})[EPUB_FILE].hash == nil,
        "3b: unchecking global frontmatter key disables it and invalidates export hashes")
    pages_row.callback() -- re-enable

    -- Custom frontmatter fields globally
    local dlg = p:editCustomFrontmatterFields(tm, nil)
    dlg.getInputText = function() return "genre: sci-fi\nproject: thesis" end
    dlg.buttons[2][1].callback()
    T.check(shared.getCustomFrontmatterEnabled(nil) == true
            and findRow(live_rows, "genre: sci-fi") ~= nil
            and refreshed >= 1,
        "3c: editCustomFrontmatterFields enables custom fields and refreshes live menu rows")

    -- Per-book frontmatter fields menu inherits global custom field and lets book uncheck it
    local book_rows = {}
    local book_tm = { item_table = book_rows, updateItems = function() refreshed = refreshed + 1 end }
    p:genFrontmatterFieldsMenu(EPUB_FILE, book_rows)
    local follow_row = findRow(book_rows, "Follow global setting")
    local book_genre_row = findRow(book_rows, "genre: sci-fi")
    T.check(follow_row and follow_row.checked_func() == true and book_genre_row ~= nil,
        "3d: per-book Frontmatter fields menu starts on Follow global setting and lists global custom keys")

    shared.setSetting("exports", {
        [EPUB_FILE] = { hash = "h_b1", base = "Sample" },
        [PDF_FILE] = { hash = "h_b2", base = "Paper" },
    })
    book_genre_row.callback()
    T.check(shared.isFrontmatterKeyEnabled("genre", EPUB_FILE) == false
            and shared.isFrontmatterKeyEnabled("genre", PDF_FILE) == true
            and follow_row.checked_func() == false
            and shared.getSetting("exports", {})[EPUB_FILE].hash == nil
            and shared.getSetting("exports", {})[PDF_FILE].hash == "h_b2",
        "3e: unchecking a key per book creates a book override and invalidates only that book's hash")

    -- Edit per-book frontmatter key order via ReorderPopup
    local order_pop = p:editFrontmatterOrder(book_tm, EPUB_FILE)
    local function findPopRow(pop, id)
        for idx, r in ipairs(pop._rows) do
            if r.id == id then
                return r, idx
            end
        end
    end
    T.check(order_pop ~= nil and #order_pop._rows == #shared.DEFAULT_FRONTMATTER_ORDER,
        "3f: editFrontmatterOrder opens ReorderPopup with all default frontmatter keys")
    local pop_title = findPopRow(order_pop, "title")
    local pop_author = findPopRow(order_pop, "author")
    local pop_tags = findPopRow(order_pop, "tags")
    local pop_sidx = findPopRow(order_pop, "series_index")
    T.check(pop_title and pop_title.locked and pop_title.checked
            and pop_author and pop_author.locked and pop_author.checked
            and pop_tags and pop_tags.locked and pop_tags.checked
            and pop_sidx and pop_sidx.locked and pop_sidx.checked,
        "3f: title, author, tags, and series_index start locked and checked")
    pop_tags.on_top(order_pop)
    local pop_status = findPopRow(order_pop, "status")
    pop_status.on_top(order_pop)
    pop_status.on_down(order_pop)
    local ord = shared.getFrontmatterOrder(EPUB_FILE)
    T.check(ord and ord[1] == "tags" and ord[2] == "status"
            and order_pop.footer_left.enabled_func(order_pop) == true,
        "3f: editFrontmatterOrder saves reordered per-book key order and enables Reset")
    -- Per-book Reset clears only fm_order override
    order_pop.footer_left.on_tap(order_pop)
    T.check(shared.getFrontmatterOrder(EPUB_FILE) == nil
            and shared.isFrontmatterKeyEnabled("genre", EPUB_FILE) == false
            and order_pop.footer_left.enabled_func(order_pop) == false,
        "3f: per-book Reset clears only fm_order override")
    -- Re-apply a per-book order so 3g checks Follow global setting clears it too
    local pop_tags2 = findPopRow(order_pop, "tags")
    pop_tags2.on_top(order_pop)
    order_pop:onClose()

    -- Follow global setting clears all per-book frontmatter overrides
    follow_row.callback(book_tm)
    T.check(follow_row.checked_func() == true
            and shared.getFrontmatterOrder(EPUB_FILE) == nil
            and shared.isFrontmatterKeyEnabled("genre", EPUB_FILE) == true,
        "3g: Follow global setting resets all per-book frontmatter overrides")

    -- Book info fields submenu and last_read toggle (global and per book)
    local bi_row = findRow(book_rows, "Book info fields")
    local lr_row = findRow(book_rows, "Last read date (last_read)")
    T.check(bi_row and bi_row.mandatory_func() == "6/6"
            and lr_row and lr_row.checked_func() == false,
        "3h: Book info fields starts at 6/6 and last_read starts disabled")
    local bi_sub = bi_row.sub_item_table_func()
    local rating_row = findRow(bi_sub, "Rating (rating)")
    T.check(#bi_sub == 6 and rating_row ~= nil,
        "3i: Book info fields submenu lists all 6 hideable fields")
    rating_row.callback()
    lr_row.callback()
    T.check(bi_row.mandatory_func() == "5/6"
            and shared.isFrontmatterKeyEnabled("rating", EPUB_FILE) == false
            and shared.isFrontmatterKeyEnabled("rating", PDF_FILE) == true
            and shared.getFrontmatterLastRead(EPUB_FILE) == true
            and shared.getFrontmatterLastRead(PDF_FILE) == false
            and follow_row.checked_func() == false,
        "3j: per-book Book info field and last_read toggles stay scoped to the book")
    follow_row.callback(book_tm)
    T.check(follow_row.checked_func() == true
            and bi_row.mandatory_func() == "6/6"
            and shared.getFrontmatterLastRead(EPUB_FILE) == false
            and shared.isFrontmatterLastReadManaged(EPUB_FILE) == false,
        "3k: Follow global setting resets Book info hidden fields and fm_last_read")

    shared.setCustomFrontmatterFields("", nil)
    shared.setCustomFrontmatterEnabled(false, nil)
    shared.setSetting("exports", {})
end

-- ==========================================================================
-- 4. Book visibility & imported book info lifecycle, dates & status labels
-- ==========================================================================
do
    local p = makePlugin({ document = { file = EPUB_FILE } })
    T.check(T.contains(p:bookVisibilityLabel(EPUB_FILE), "Normal"),
        "4a: default bookVisibilityLabel is Normal")

    local vis_dlg = p:editBookVisibility(EPUB_FILE)
    -- Row 2 = "Export, but hide from the index"
    shared.setSetting("index_dirty", false)
    vis_dlg.buttons[2][1].callback()
    T.check(shared.getBookExclusion(EPUB_FILE) == "index"
            and T.contains(p:bookVisibilityLabel(EPUB_FILE), "Hidden from index")
            and shared.getSetting("index_dirty") == true,
        "4b: editBookVisibility switches book to Hidden from index and marks index dirty")

    local vis_menu = p:genBookVisibilityMenu(EPUB_FILE)
    T.check(#vis_menu == 3 and vis_menu[2].checked_func() == true,
        "4c: genBookVisibilityMenu marks active exclusion radio item")
    vis_menu[3].callback()
    T.check(shared.getBookExclusion(EPUB_FILE) == "none"
            and T.contains(p:bookVisibilityLabel(EPUB_FILE), "Not exported"),
        "4d: genBookVisibilityMenu switches book to Do not export")
    vis_menu[1].callback()
    T.check(shared.getBookExclusion(EPUB_FILE) == nil,
        "4e: genBookVisibilityMenu restores Normal visibility")

    -- Unopened book guard in confirmImportBookInfo / importBookInfo
    BookList.setRegistry({})
    shown_widgets = {}
    p:confirmImportBookInfo(EPUB_FILE)
    local cbox = lastShown()
    T.check(cbox and type(cbox.ok_callback) == "function",
        "4f: confirmImportBookInfo opens ConfirmBox")
    cbox.ok_callback()
    T.check(shared.getBookImported(EPUB_FILE) == false
            and lastShown() and T.contains(lastShown().text, "has not opened"),
        "4g: importBookInfo refuses unopened book with InfoMessage")

    -- Opened book with summary rating, long review, status, and annotations
    BookList.setRegistry({
        [EPUB_FILE] = {
            doc_props = { title = "Sample", authors = "Tester" },
            percent_finished = 1,
            summary = {
                status = "complete",
                modified = "2026-10-12",
                rating = 4,
                note = "A remarkably detailed review exceeding forty characters to verify menu label truncation.",
            },
            annotations = {
                {
                    drawer = "lighten",
                    text = "Key sentence.",
                    pageno = 12,
                    datetime = "2026-10-10 09:00:00",
                    chapter = "Chapter 1",
                    tomedown_special = true,
                },
            },
        },
    })

    T.check(p:bookInfoStatus(EPUB_FILE) == "complete"
            and p:bookInfoStatusLabel(EPUB_FILE) == "Complete"
            and T.contains(p:bookInfoStatusRowLabel(EPUB_FILE), "Complete")
            and p:bookInfoRatingLabel(EPUB_FILE) == "Rating: 4/5"
            and T.contains(p:bookInfoReviewLabel(EPUB_FILE), "…"),
        "4h: bookInfo status, rating, and truncated review labels reflect book metadata")

    -- openBookStatusEditor when book matches vs closed
    local status_opened = 0
    local p_with_status = makePlugin({
        document = { file = EPUB_FILE },
        status = { onShowBookStatus = function() status_opened = status_opened + 1 end },
    })
    T.check(p_with_status:openBookStatusEditor(EPUB_FILE) == true and status_opened == 1,
        "4i: openBookStatusEditor delegates to ui.status:onShowBookStatus for the open book")
    T.check(p_with_status:openBookStatusEditor(PDF_FILE) == false,
        "4j: openBookStatusEditor returns false and informs user when book is not currently open")

    -- Import and remove book info round-trip
    local info_rows = p:genBookInfoMenu(EPUB_FILE)
    local info_tm = { item_table = info_rows, updateItems = function() end }
    T.check(p:importBookInfo(EPUB_FILE, info_tm) == true and shared.getBookImported(EPUB_FILE) == true,
        "4k: importBookInfo marks book imported, exports its note, and refreshes menu")

    local exported_md = T.readFile(VAULT .. "/Tester - Sample.md")
    T.check(T.contains(exported_md, "rating: 4") and T.contains(exported_md, "date_finished:"),
        "4l: imported note contains rating and date_finished frontmatter")

    -- editBookInfoDate: invalid date rejected, valid date fixed, reset row removes override
    shared.setAutoBookInfo(false)
    shown_widgets = {}
    local date_dlg = p:editBookInfoDate(EPUB_FILE, "published", info_tm)
    date_dlg.getInputText = function() return "not-a-valid-date" end
    date_dlg.buttons[2][1].callback()
    T.check(shared.getBookOverride(EPUB_FILE, "published") == nil
            and lastShown() and T.contains(lastShown().text, "not a date"),
        "4m: editBookInfoDate rejects malformed date strings without saving")

    date_dlg.getInputText = function() return "1998-04" end
    date_dlg.buttons[2][1].callback()
    T.check(shared.getBookOverride(EPUB_FILE, "published") == "1998-04"
            and T.contains(p:bookInfoDateLabel(EPUB_FILE, "published"), "1998-04 (fixed)")
            and lastShown() and T.contains(lastShown().text, "next export"),
        "4n: editBookInfoDate saves valid YYYY-MM override and notifies when auto-update is off")
    shared.setAutoBookInfo(true)

    local date_rows = p:bookInfoDateMenu(EPUB_FILE)
    local reset_pub = findRow(date_rows, "publication date")
    T.check(reset_pub ~= nil, "4o: bookInfoDateMenu exposes reset row while date override is set")
    reset_pub.callback(info_tm)
    T.check(shared.getBookOverride(EPUB_FILE, "published") == nil,
        "4p: resetting date override clears stored fixed date")

    -- confirmRemoveBookInfo -> removeBookInfo cleans imported fields from note
    shown_widgets = {}
    p:confirmRemoveBookInfo(EPUB_FILE, info_tm)
    local rm_cbox = lastShown()
    T.check(rm_cbox and type(rm_cbox.ok_callback) == "function",
        "4q: confirmRemoveBookInfo opens confirmation dialog")
    rm_cbox.ok_callback()
    local cleaned_md = T.readFile(VAULT .. "/Tester - Sample.md")
    T.check(shared.getBookImported(EPUB_FILE) == false
            and not T.contains(cleaned_md, "rating: 4"),
        "4r: removeBookInfo strips imported frontmatter fields while keeping the exported note")
end

-- ==========================================================================
-- 5. Tags text dialog, special highlights, backup deletion, About & topbar
-- ==========================================================================
do
    local p = makePlugin({
        document = { file = EPUB_FILE },
        annotation = { annotations = BookList.registry[EPUB_FILE].annotations },
    })
    local updated = 0
    local tm = { updateItems = function() updated = updated + 1 end }

    -- editBookTagsText: parses valid tags, ignores numeric-only tags with warning toast
    shown_widgets = {}
    p:editBookTagsText(tm, EPUB_FILE)
    local tag_dlg = lastShown()
    tag_dlg.getInputText = function() return "philosophy, 2026, classic" end
    tag_dlg.buttons[2][1].callback()
    local saved_tags = shared.getBookTags(EPUB_FILE)
    T.check(saved_tags and #saved_tags == 2 and saved_tags[1] == "philosophy" and saved_tags[2] == "classic"
            and updated == 1
            and lastShown() and T.contains(lastShown().text, "2026"),
        "5a: editBookTagsText saves valid tags and warns on rejected pure-numeric tags")

    -- bookSpecialHighlights & openSpecialHighlights
    local specials = p:bookSpecialHighlights(EPUB_FILE)
    T.check(#specials == 1 and specials[1].text == "Key sentence.",
        "5b: bookSpecialHighlights returns only special highlights")
    shown_widgets = {}
    p:openSpecialHighlights(EPUB_FILE)
    T.check(lastShown() ~= nil,
        "5c: openSpecialHighlights renders and displays the special highlights viewer")

    -- indexBackups, genBackupsMenu & askDeleteBackup
    local md_path = VAULT .. "/Tester - Sample.md"
    local bak1 = md_path .. ".bak.1"
    local index_bak = VAULT .. "/" .. shared.INDEX_FILENAME .. ".bak"
    writeBytes(bak1, "old user edit snapshot")
    writeBytes(index_bak, "<!-- tomedown:begin -->\nparked index\n<!-- tomedown:end -->\n")

    local idx_copies = p:indexBackups()
    T.check(#idx_copies == 1 and idx_copies[1].zoned == true,
        "5d: indexBackups detects zoned index .bak copy")

    local bk_menu = p:genBackupsMenu(EPUB_FILE)
    T.check(#bk_menu == 1 and T.contains(bk_menu[1].text, "Latest snapshot"),
        "5e: genBackupsMenu lists .bak.1 safety snapshot for book")

    shown_widgets = {}
    scheduled_tasks = {}
    bk_menu[1].callback()
    flushScheduled()
    local del_box = lastShown()
    T.check(del_box and type(del_box.ok_callback) == "function",
        "5f: askDeleteBackup schedules ConfirmBox after submenu close")
    del_box.cancel_callback()
    T.check(T.fileExists(bak1), "5g: canceling askDeleteBackup leaves backup file untouched")
    del_box.ok_callback()
    T.check(not T.fileExists(bak1), "5h: confirming askDeleteBackup deletes the backup file")

    local empty_bk_menu = p:genBackupsMenu(EPUB_FILE)
    T.check(#empty_bk_menu == 1 and empty_bk_menu[1].enabled_func() == false,
        "5i: genBackupsMenu shows disabled placeholder when book has no backups")

    -- showAbout renders About modal cleanly
    shown_widgets = {}
    p:showAbout()
    T.check(lastShown() ~= nil, "5j: showAbout builds and displays About card without error")

    -- refreshCurrentBookMenu & refreshBookStyleMenu swap live TouchMenu tables in place
    local cur_live = { { text = "stale" } }
    local cur_updates = 0
    p:refreshCurrentBookMenu({ item_table = cur_live, updateItems = function() cur_updates = cur_updates + 1 end })
    T.check(#cur_live > 3 and cur_live[1].text ~= "stale" and cur_updates == 1,
        "5k: refreshCurrentBookMenu replaces live TouchMenu rows in place")

    local style_live = { { text = "stale" } }
    p:refreshBookStyleMenu({ item_table = style_live, updateItems = function() cur_updates = cur_updates + 1 end }, EPUB_FILE)
    T.check(#style_live > 3 and style_live[1].text ~= "stale" and cur_updates == 2,
        "5l: refreshBookStyleMenu replaces live style submenu rows in place")

    -- buildMenuItem & refreshMenuPlacement (plugin menu vs topbar icon tab)
    local tabs = {
        { icon = "tools", { id = "other", text = "Other" } },
        { id = "main", icon = "settings" },
    }
    local switched_tab = nil
    local bar_cls = {}
    bar_cls.__index = bar_cls
    function bar_cls:new(o)
        o.switchToTab = function(__, idx) switched_tab = idx end
        return setmetatable(o, bar_cls)
    end
    local live_tm = {
        width = 600,
        show_parent = tabs[1],
        tab_item_table = tabs,
        item_table_stack = { tabs[1] },
        bar = bar_cls:new{},
    }
    local place_plugin = makePlugin({
        document = { file = EPUB_FILE },
        menu = { registerToMainMenu = function() end, tab_item_table = tabs },
    })

    shared.setTopbarIcon(true)
    place_plugin:refreshMenuPlacement(live_tm)
    T.check(tabs[2] and tabs[2].id == "tomedown" and switched_tab == 2,
        "5m: refreshMenuPlacement inserts Tomedown as topbar tab before main when topbar_icon is on")

    shared.setTopbarIcon(false)
    place_plugin:refreshMenuPlacement(live_tm)
    T.check(tabs[1][1] and tabs[1][1].id == "tomedown" and tabs[2].id == "main" and switched_tab == 1,
        "5n: refreshMenuPlacement moves Tomedown back inside Tools tab when topbar_icon is turned off")
end

-- 6. KOnnotation sticker controls appear only when konnotation.koplugin is installed and active.
do
    local Konnotation = require("tomedown_konnotation")
    local orig_data_dir = DataStorage.data_dir
    local orig_disabled = store.plugins_disabled
    local fake_data = WORK .. "/kn_data"
    local plugin_dir = fake_data .. "/plugins/konnotation.koplugin"

    local function findDeep(rows, pattern, visited)
        visited = visited or {}
        if type(rows) ~= "table" or visited[rows] then return nil end
        visited[rows] = true
        for __, row in ipairs(rows) do
            if type(row) == "table" then
                local label = row.text or (type(row.text_func) == "function" and row.text_func()) or ""
                if type(label) == "string" and label:find(pattern, 1, true) then
                    return row
                end
                local sub = row.sub_item_table
                if not sub and type(row.sub_item_table_func) == "function" then
                    local ok, res = pcall(row.sub_item_table_func)
                    if ok then sub = res end
                end
                if type(sub) == "table" then
                    local hit = findDeep(sub, pattern, visited)
                    if hit then return hit end
                end
            end
        end
        return nil
    end

    local function buildMenus()
        local p = makePlugin({ document = { file = EPUB_FILE } })
        local root = {}
        p:addToMainMenu(root)
        local items = root.tomedown.sub_item_table
            or (root.tomedown.sub_item_table_func and root.tomedown.sub_item_table_func()) or {}
        local book_style = {}
        p:genBookStyleMenu(EPUB_FILE, book_style)
        return items, book_style
    end

    -- Case 6a: absent plugin with leftover presets/figurinhas -> hidden globally and per book.
    util.makePath(fake_data .. "/konnotation/presets")
    util.makePath(fake_data .. "/konnotation/figurinhas/pack")
    util.makePath(plugin_dir) -- empty dir without _meta.lua or main.lua
    writeBytes(fake_data .. "/konnotation/presets/p.json", "{}")
    writeBytes(fake_data .. "/konnotation/figurinhas/pack/a.png", "PNG")
    DataStorage.data_dir = fake_data
    store.plugins_disabled = nil
    Konnotation.setExportSession(false)
    T.check(Konnotation.isAvailable() == false,
        "6a: isAvailable is false without _meta.lua/main.lua even if presets/stickers remain")
    local items_off, book_off = buildMenus()
    T.check(findDeep(items_off, "Stickers folder") == nil
            and findDeep(items_off, "KOnnotation stickers") == nil
            and findDeep(book_off, "KOnnotation stickers") == nil,
        "6a: hides KOnnotation sticker rows globally and per book when plugin is absent")

    -- Case 6b: installed and active -> visible globally and per book.
    writeBytes(plugin_dir .. "/_meta.lua", 'return { fullname = "KOnnotation" }\n')
    Konnotation.setExportSession(false)
    T.check(Konnotation.isAvailable() == true,
        "6b: isAvailable is true when konnotation.koplugin is installed and active")
    local items_on, book_on = buildMenus()
    T.check(findDeep(items_on, "Stickers folder") ~= nil
            and findDeep(items_on, "KOnnotation stickers") ~= nil
            and findDeep(book_on, "KOnnotation stickers") ~= nil,
        "6b: shows Stickers folder and KOnnotation stickers rows when plugin is active")

    -- Case 6c: installed but disabled in plugins_disabled -> hidden globally and per book.
    store.plugins_disabled = { konnotation = true }
    Konnotation.setExportSession(false)
    T.check(Konnotation.isAvailable() == false,
        "6c: isAvailable is false when konnotation is disabled in plugins_disabled")
    local items_dis, book_dis = buildMenus()
    T.check(findDeep(items_dis, "Stickers folder") == nil
            and findDeep(items_dis, "KOnnotation stickers") == nil
            and findDeep(book_dis, "KOnnotation stickers") == nil,
        "6c: hides KOnnotation sticker rows globally and per book when plugin is disabled")

    DataStorage.data_dir = orig_data_dir
    store.plugins_disabled = orig_disabled
    Konnotation.setExportSession(false)
end

-- 7. Index sections reorder popup (FloatDict-style)
do
    store.tomedown.index_sections_order = nil
    store.tomedown.index_dashboard = nil
    store.tomedown.index_tag_cloud = nil
    store.tomedown.completed_books = nil
    store.tomedown.reading_now = nil
    store.tomedown.index_dirty = nil

    local refreshed = false
    local fake_touchmenu = {
        updateItems = function() refreshed = true end,
    }
    local p = makePlugin()
    local popup = p:openIndexSectionsEditor(fake_touchmenu)
    T.check(popup ~= nil and #popup._rows == 5, "index sections popup opens with 5 rows")
    T.check(popup._rows[1].id == "dashboard" and popup._rows[1].checked == false
            and popup._rows[1].can_up == false and popup._rows[1].can_down == true,
        "dashboard starts first, unchecked, cannot move up")
    T.check(popup._rows[4].id == "reading_now" and popup._rows[4].checked == true,
        "reading_now starts checked")
    T.check(popup._rows[5].id == "books" and popup._rows[5].locked == true
            and popup._rows[5].checked == true and popup._rows[5].can_down == false,
        "books row is locked checked and starts last")
    T.check(popup.footer_left.enabled_func(popup) == false,
        "reset button disabled when already at default order")

    -- Toggle completed_books on via popup row callback
    popup._rows[3].on_toggle(popup)
    T.check(shared.getCompletedBooks() == true and store.tomedown.index_dirty == true,
        "toggling completed row enables completed_books and marks index_dirty")
    T.check(popup._rows[3].checked == true, "popup rebuilt with completed checked")

    -- Move reading_now up above completed
    store.tomedown.index_dirty = nil
    popup._rows[4].on_up(popup)
    T.check(table.concat(shared.getIndexSectionsOrder(), ",")
        == "dashboard,tag_cloud,reading_now,completed,books",
        "moving reading_now up swaps it above completed")
    T.check(store.tomedown.index_dirty == true, "reordering marks index_dirty")
    T.check(popup.footer_left.enabled_func(popup) == true,
        "reset button enabled after reordering")

    -- Hold jump to top / bottom
    popup._rows[3].on_top(popup)
    T.check(shared.getIndexSectionsOrder()[1] == "reading_now",
        "on_top jumps reading_now to position 1")
    popup._rows[1].on_bottom(popup)
    T.check(shared.getIndexSectionsOrder()[5] == "reading_now",
        "on_bottom jumps reading_now to position 5")

    -- Reset restores default order
    popup.footer_left.on_tap(popup)
    T.check(store.tomedown.index_sections_order == nil
            and popup.footer_left.enabled_func(popup) == false,
        "reset clears saved order and disables reset button")

    -- Close notifies parent touchmenu
    popup:onClose()
    T.check(refreshed == true, "closing popup refreshes parent touchmenu")
end

-- 8. Frontmatter key order reorder popup (legacy normalization, pagination & visibility sync)
do
    local function findPopRow(pop, id)
        for idx, r in ipairs(pop._rows) do
            if r.id == id then
                return r, idx
            end
        end
    end
    local orig_fm_order = store.tomedown.fm_order
    local orig_fm_hidden = store.tomedown.fm_hidden
    local orig_fm_last_read = store.tomedown.fm_last_read
    local orig_fm_custom_on = store.tomedown.fm_custom_enabled
    local orig_fm_custom_fields = store.tomedown.fm_custom_fields

    -- Legacy comma-separated string with explicit custom key "doi" + unreferenced custom key "note"
    store.tomedown.fm_order = "doi, title, author, tags"
    store.tomedown.fm_hidden = nil
    store.tomedown.fm_last_read = nil
    store.tomedown.fm_custom_enabled = true
    store.tomedown.fm_custom_fields = "doi: 10.1000/x\nnote: grouped"

    local p = makePlugin()
    local refreshed_rows = {}
    local tm = { item_table = refreshed_rows, updateItems = function() end }
    local pop = p:editFrontmatterOrder(tm, nil)
    T.check(#pop._rows == #shared.DEFAULT_FRONTMATTER_ORDER + 1
            and pop._rows[1].id == "doi"
            and pop._rows[2].id == "title"
            and findPopRow(pop, "note") == nil
            and findPopRow(pop, "custom") ~= nil
            and findPopRow(pop, "published") ~= nil
            and findPopRow(pop, "last_read") ~= nil,
        "8a: legacy fm_order string keeps explicit custom key, hides unreferenced custom keys under custom, and appends new default keys")

    -- Toggling series updates locked series_index visual state
    local series_row = findPopRow(pop, "series")
    series_row.on_toggle(pop)
    local sidx_after_off = findPopRow(pop, "series_index")
    T.check(shared.isFrontmatterKeyEnabled("series") == false
            and sidx_after_off.locked == true and sidx_after_off.checked == false,
        "8b: disabling series turns locked series_index row unchecked")
    local series_row2 = findPopRow(pop, "series")
    series_row2.on_toggle(pop)
    local sidx_after_on = findPopRow(pop, "series_index")
    T.check(sidx_after_on.locked == true and sidx_after_on.checked == true,
        "8b: re-enabling series turns locked series_index row checked")

    -- Toggling last_read and custom syncs with shared settings
    local lr_row = findPopRow(pop, "last_read")
    lr_row.on_toggle(pop)
    local cust_row = findPopRow(pop, "custom")
    cust_row.on_toggle(pop)
    T.check(shared.getFrontmatterLastRead(nil) == true
            and shared.getCustomFrontmatterEnabled(nil) == false,
        "8c: toggling last_read and custom updates fm_last_read and fm_custom_enabled")

    -- Cross-page move updates pop.page automatically
    local per_page = pop.per_page
    local edge_row = pop._rows[per_page]
    pop.page = 1
    edge_row.on_down(pop)
    T.check(pop.page == 2,
        "8d: moving last row of page 1 down advances popup to page 2")
    local first_p2 = pop._rows[per_page + 1]
    first_p2.on_up(pop)
    T.check(pop.page == 1,
        "8d: moving first row of page 2 up returns popup to page 1")
    local r1 = pop._rows[1]
    r1.on_bottom(pop)
    T.check(pop.page == math.ceil(#pop._rows / per_page),
        "8d: on_bottom jumps popup to last page")
    local r_last = pop._rows[#pop._rows]
    r_last.on_top(pop)
    T.check(pop.page == 1,
        "8d: on_top jumps popup back to page 1")

    -- Global Reset clears fm_order and jumps back to page 1
    pop.page = 2
    pop.footer_left.on_tap(pop)
    T.check(store.tomedown.fm_order == nil
            and pop.page == 1
            and pop.footer_left.enabled_func(pop) == false,
        "8e: global Reset clears fm_order, resets page to 1, and disables Reset")

    -- Moving a row away and back to default stores nil globally
    local r_author = findPopRow(pop, "author")
    r_author.on_up(pop)
    T.check(store.tomedown.fm_order ~= nil,
        "8f: reordering from default persists custom global fm_order")
    local r_author2 = findPopRow(pop, "author")
    r_author2.on_down(pop)
    T.check(store.tomedown.fm_order == nil,
        "8f: moving back to exact default order clears global fm_order to nil")

    -- Close refreshes parent menu item table (reflects custom toggle)
    pop:onClose()
    local refreshed_custom = findRow(refreshed_rows, "Custom fields")
    T.check(refreshed_custom ~= nil and refreshed_custom.checked_func() == false,
        "8g: closing popup refreshes parent frontmatter menu rows")

    store.tomedown.fm_order = orig_fm_order
    store.tomedown.fm_hidden = orig_fm_hidden
    store.tomedown.fm_last_read = orig_fm_last_read
    store.tomedown.fm_custom_enabled = orig_fm_custom_on
    store.tomedown.fm_custom_fields = orig_fm_custom_fields
end

-- 9. Page snippet behind handwritten notes (global + per-book tri-state + section reset)
do
    local orig_snip = store.tomedown.handwritten_page_snippet
    local orig_inc = store.tomedown.include_handwritten
    local orig_bs = store.tomedown.book_style
    local orig_dirty = store.tomedown.digest_dirty
    local orig_exports = store.tomedown.exports
    local orig_doc = Plugin.ui and Plugin.ui.document
    local orig_ui = Plugin.ui

    store.tomedown.handwritten_page_snippet = nil
    store.tomedown.include_handwritten = true
    store.tomedown.book_style = nil
    store.tomedown.digest_dirty = false
    store.tomedown.exports = { [EPUB_FILE] = { hash = "abc" } }

    local plugin = makePlugin({ document = { file = EPUB_FILE } })
    local g_settings = plugin:genSettingsMenu()
    local nh_menu = findRow(g_settings, "Notes & highlights").sub_item_table
    local hw_idx, snip_idx
    for i, row in ipairs(nh_menu) do
        if row.text == "Handwritten notes" then hw_idx = i end
        if row.text == "Page snippet behind handwritten notes" then snip_idx = i end
    end
    T.check(hw_idx ~= nil and snip_idx == hw_idx + 1,
        "9a: global Page snippet row sits directly below Handwritten notes")
    T.check(nh_menu[hw_idx].separator ~= true and nh_menu[snip_idx].separator == true,
        "9a: separator moved below Page snippet row")
    T.check(nh_menu[snip_idx].checked_func() == false
            and nh_menu[snip_idx].enabled_func() == true,
        "9a: global Page snippet defaults to false and is enabled when Handwritten notes is on")

    nh_menu[snip_idx].callback()
    T.check(shared.getHandwrittenPageSnippet() == true
            and store.tomedown.digest_dirty == true
            and store.tomedown.exports[EPUB_FILE].hash == nil,
        "9b: toggling global Page snippet enables setting, sets digest_dirty, and invalidates hashes")

    nh_menu[hw_idx].callback()
    T.check(nh_menu[snip_idx].enabled_func() == false,
        "9b: disabling global Handwritten notes disables Page snippet row")
    nh_menu[hw_idx].callback()

    -- Per-book menu tri-state + reset of Notes & highlights section
    store.tomedown.digest_dirty = false
    store.tomedown.exports = { [EPUB_FILE] = { hash = "def" } }
    local bstyle = plugin:genBookStyleMenu(EPUB_FILE)
    local bnh_row = findRow(bstyle, "Notes & highlights")
    local bnh = bnh_row.sub_item_table_func()
    local bhw_row, bsnip_row
    for __, row in ipairs(bnh) do
        if row.key == "include_handwritten" then bhw_row = row end
        if row.key == "handwritten_page_snippet" then bsnip_row = row end
    end
    T.check(bsnip_row ~= nil and bsnip_row.enabled_func() == true
            and bsnip_row.text_func() == "Page snippet behind handwritten notes: Enabled"
            and bsnip_row.mandatory_func() == "Global",
        "9c: per-book Page snippet follows global Enabled setting initially")
    bsnip_row.sub_item_table[3].callback() -- Disabled
    T.check(shared.getHandwrittenPageSnippet(EPUB_FILE) == false
            and bsnip_row.mandatory_func() == "Custom"
            and bsnip_row.text_func() == "Page snippet behind handwritten notes: Disabled"
            and store.tomedown.digest_dirty == true
            and store.tomedown.exports[EPUB_FILE].hash == nil,
        "9c: per-book Disabled overrides global, sets digest_dirty, and invalidates book hash")
    bhw_row.sub_item_table[3].callback() -- disable handwritten notes for book
    T.check(bsnip_row.enabled_func() == false,
        "9c: disabling per-book Handwritten notes disables per-book Page snippet row")

    -- Check nh_keys tracks handwritten_page_snippet override, then reset clears it
    bhw_row.sub_item_table[1].callback() -- reset handwritten notes to Follow global
    T.check(bnh_row.mandatory_func() == "Custom",
        "9d: nh_keys marks Notes & highlights as Custom when only handwritten_page_snippet is overridden")
    local reset_row = bstyle[#bstyle]
    T.check(reset_row.key == "reset_book_style" and reset_row.enabled_func() == true,
        "9d: Reset to global style settings is enabled")
    reset_row.callback()
    T.check(bsnip_row.mandatory_func() == "Global"
            and bnh_row.mandatory_func() == "Global"
            and shared.getHandwrittenPageSnippet(EPUB_FILE) == true
            and (store.tomedown.book_style == nil or store.tomedown.book_style[EPUB_FILE] == nil),
        "9d: reset clears handwritten_page_snippet override back to Global")

    Plugin.ui = orig_ui
    if Plugin.ui then Plugin.ui.document = orig_doc end
    store.tomedown.handwritten_page_snippet = orig_snip
    store.tomedown.include_handwritten = orig_inc
    store.tomedown.book_style = orig_bs
    store.tomedown.digest_dirty = orig_dirty
    store.tomedown.exports = orig_exports
end

UIManager.show = orig_show
UIManager.close = orig_close
UIManager.scheduleIn = orig_schedule
T.rmrf(WORK)

T.finish("test_menu")
