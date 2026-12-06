--[[
Tests for tomedown_snapshot: geometry helpers, math heuristics, filename
matching, Blitbuffer/page ownership and pcall guards in renderRegion,
ensure/prune/offline-queue protection, deleteUploaded, hashBook
byte-identity in off mode, failed-render retry, bookSubdir reservation,
and cleanupUploadedAssets with per-book overrides.
]]
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")

local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local Snapshot = require("tomedown_snapshot")
local shared = require("tomedown_shared")
local Export = require("tomedown_export")
local Upload = require("tomedown_upload")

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
}

local WORK = DataStorage:getSettingsDir() .. "/test_snapshot_work"
local VAULT_DIR = WORK .. "/vault"

local function rmrf(path)
    local attr = lfs.attributes(path)
    if not attr then
        return
    end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                rmrf(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function writeBytes(path, bytes)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        util.makePath(dir)
    end
    local f = assert(io.open(path, "wb"))
    f:write(bytes)
    f:close()
end

rmrf(WORK)
util.makePath(VAULT_DIR)

-- ------------------------------------------------------------------ unionRect
T.check(Snapshot.unionRect(nil) == nil, "unionRect: nil -> nil")
T.check(Snapshot.unionRect({}) == nil, "unionRect: empty -> nil")
T.check(Snapshot.unionRect({ { x = 10, y = 20, w = 0, h = 10 } }) == nil,
    "unionRect: zero width -> nil")

local u = Snapshot.unionRect({
    { x = 50, y = 100, w = 80, h = 20 },
    { x = 30, y = 115, w = 120, h = 30 },
})
T.check(u and u.x == 30 and u.y == 100 and u.w == 120 and u.h == 45,
    "unionRect: bounding box across multiple pboxes")

-- ------------------------------------------------------------------ id / relPath / isSnapshotPath
local sid = Snapshot.id(12, { x = 30, y = 100, w = 120, h = 45 })
T.check(type(sid) == "string" and #sid == 8 and sid:match("^[0-9a-f]+$") ~= nil,
    "id: 8-char lowercase hex")
T.check(sid == Snapshot.id(12.9, { x = 30, y = 100, w = 120, h = 45 }),
    "id: floors page number deterministically")
T.check(Snapshot.id(12, { x = 0, y = 0, w = 0, h = 10 }) == nil,
    "id: invalid rect -> nil")

local rel = Snapshot.relPath("Author - Book", 12, sid, "snapshots")
T.check(rel == "snapshots/Author - Book-p12-" .. sid .. ".png",
    "relPath: expected format")
T.check(Snapshot.isSnapshotPath(VAULT_DIR .. "/" .. rel, VAULT_DIR, "snapshots"),
    "isSnapshotPath: matches inside snapshots folder")
T.check(not Snapshot.isSnapshotPath(VAULT_DIR .. "/covers/x.png", VAULT_DIR, "snapshots"),
    "isSnapshotPath: rejects outside snapshots folder")

-- ------------------------------------------------------------------ matchesBookFile (Improvement #6)
T.check(Snapshot.matchesBookFile("Libro-p5-a1b2c3d4.png", "Libro"),
    "matchesBookFile: exact book match")
T.check(not Snapshot.matchesBookFile("Libro-p2-p5-a1b2c3d4.png", "Libro"),
    "matchesBookFile: does not match sibling book Libro-p2")
T.check(not Snapshot.matchesBookFile("Libro - Sequel-p5-a1b2c3d4.png", "Libro"),
    "matchesBookFile: does not match Libro - Sequel")
T.check(not Snapshot.matchesBookFile("Libro-p5-nothex!.png", "Libro"),
    "matchesBookFile: requires lowercase hex id")
T.check(Snapshot.matchesBookFile("C++ (v2) [test]-p1-00ff.png", "C++ (v2) [test]"),
    "matchesBookFile: escapes Lua pattern metacharacters in leaf")

-- ------------------------------------------------------------------ isSuspectMath (Improvement #1)
T.check(not Snapshot.isSuspectMath(nil), "isSuspectMath: nil -> false")
T.check(not Snapshot.isSuspectMath(""), "isSuspectMath: empty -> false")
T.check(not Snapshot.isSuspectMath("This is a normal sentence about physics."),
    "isSuspectMath: normal prose -> false")
T.check(not Snapshot.isSuspectMath("https://example.com/page?a=1&b=2"),
    "isSuspectMath: URL -> false")
T.check(not Snapshot.isSuspectMath("2026-12-06 10:30:00"),
    "isSuspectMath: ISO date -> false")

-- Rule 1: U+FFFD, PUA, math Unicode, ± × ÷
T.check(Snapshot.isSuspectMath("x \239\191\189 y"), "isSuspectMath Rule 1: U+FFFD")
T.check(Snapshot.isSuspectMath("f \239\128\129 x"), "isSuspectMath Rule 1: PUA")
T.check(Snapshot.isSuspectMath("a \226\136\145 b"), "isSuspectMath Rule 1: summation U+2211")
T.check(Snapshot.isSuspectMath("\206\177 + \206\178"), "isSuspectMath Rule 1: Greek alpha/beta")
T.check(Snapshot.isSuspectMath("3 \195\151 4"), "isSuspectMath Rule 1: multiplication sign")

-- Rule 2: TeX / caret / underscore
T.check(Snapshot.isSuspectMath("\\frac{a}{b}"), "isSuspectMath Rule 2: TeX command")
T.check(Snapshot.isSuspectMath("x^2 + y_1"), "isSuspectMath Rule 2: caret/subscript")

-- Rule 3: High operator density
T.check(Snapshot.isSuspectMath("(a+b)/(c-d)"), "isSuspectMath Rule 3: operator density")

-- Rule 4: Short `=` equations
T.check(Snapshot.isSuspectMath("E = mc2"), "isSuspectMath Rule 4: E = mc2")
T.check(Snapshot.isSuspectMath("a + b = c"), "isSuspectMath Rule 4: a + b = c")
T.check(Snapshot.isSuspectMath("y = mx + b"), "isSuspectMath Rule 4: y = mx + b")
T.check(not Snapshot.isSuspectMath("In this long sentence where we discuss history, x = 1 is mentioned only in passing at the very end."),
    "isSuspectMath Rule 4: long sentence > 80 chars -> false")

-- ------------------------------------------------------------------ wanted
local base_ann = {
    text = "Normal text",
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(not Snapshot.wanted(base_ann, "off"), "wanted: off -> false")
T.check(not Snapshot.wanted(base_ann, "auto"), "wanted: auto normal text -> false")
T.check(Snapshot.wanted(base_ann, "all"), "wanted: all normal text -> true")

local area_ann = {
    text = "*Area highlight*",
    area = true,
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(Snapshot.wanted(area_ann, "auto"), "wanted: auto area -> true")

local math_ann = {
    text = "E = mc2",
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(Snapshot.wanted(math_ann, "auto"), "wanted: auto math -> true")

local hw_ann = {
    text = "E = mc2",
    handwritten = true,
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(not Snapshot.wanted(hw_ann, "all"), "wanted: handwritten -> false")

-- ------------------------------------------------------------------ renderRegion ownership & pcall (Improvement #4)
local bb_freed = 0
local page_closed = 0
local color_set_calls = {}
local write_should_fail = false
local draw_should_error = false

package.loaded["ffi/blitbuffer"] = {
    TYPE_BBRGB32 = 4,
    COLOR_WHITE = 255,
    new = function(w, h)
        return {
            w = w,
            h = h,
            fill = function() end,
            writeToFile = function(_, path)
                if write_should_fail then
                    return false
                end
                writeBytes(path, "PNGDATA")
                return true
            end,
            free = function()
                bb_freed = bb_freed + 1
            end,
        }
    end,
}
package.loaded["ffi/drawcontext"] = {
    new = function()
        return {
            setZoom = function() end,
        }
    end,
}

local mock_doc = {
    file = "/books/test.pdf",
    is_locked = false,
    render_color = false,
    color_bb_type = 4,
    getPageCount = function() return 10 end,
    _document = {
        setColorRendering = function(_, val)
            color_set_calls[#color_set_calls + 1] = val
        end,
        openPage = function(_, pageno)
            return {
                getSize = function() return 600, 800 end,
                draw = function()
                    if draw_should_error then
                        error("simulated mupdf error")
                    end
                end,
                close = function()
                    page_closed = page_closed + 1
                end,
            }
        end,
    },
}

local target_ok = VAULT_DIR .. "/snapshots/render-ok.png"
local ok_r = Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_ok)
T.check(ok_r == true and T.fileExists(target_ok), "renderRegion: writes PNG atomically")
T.check(bb_freed == 1 and page_closed == 1, "renderRegion: frees own bb and closes page")
T.check(mock_doc.render_color == false, "renderRegion: restores doc.render_color")
T.check(#color_set_calls == 2 and color_set_calls[1] == true and color_set_calls[2] == false,
    "renderRegion: enables color rendering then restores false")

-- Error path inside draw: still frees bb, closes page, restores render_color, leaves no .tmp
draw_should_error = true
bb_freed, page_closed, color_set_calls = 0, 0, {}
local target_err = VAULT_DIR .. "/snapshots/render-err.png"
local ok_err = Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_err)
T.check(ok_err == false and not T.fileExists(target_err) and not T.fileExists(target_err .. ".tmp"),
    "renderRegion error: returns false and cleans up .tmp")
T.check(bb_freed == 1 and page_closed == 1, "renderRegion error: still frees bb and closes page")
T.check(mock_doc.render_color == false and color_set_calls[2] == false,
    "renderRegion error: restores render_color on error")
draw_should_error = false

-- Locked PDF
mock_doc.is_locked = true
T.check(Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_err) == false,
    "renderRegion: rejects locked PDF")
mock_doc.is_locked = false

-- ------------------------------------------------------------------ ensure / prune / queued protection
local orphan_same = VAULT_DIR .. "/snapshots/SubBook-p1-deadbeef.png"
local orphan_other = VAULT_DIR .. "/snapshots/SubBook-p2-p1-deadbeef.png"
local queued_orphan = VAULT_DIR .. "/snapshots/SubBook-p2-cafebabe.png"
writeBytes(orphan_same, "OLD")
writeBytes(orphan_other, "OTHER")
writeBytes(queued_orphan, "QUEUED")

local book_sub = {
    file = "/books/sub.pdf",
    base = "Folder/SubBook",
    annotations = {
        {
            text = "E = mc2",
            snap_src = { page = 4, pboxes = { { x = 10, y = 10, w = 80, h = 20 } } },
        },
    },
}

-- Off mode: skips render and skips prune
local w_off, f_off = Snapshot.ensure(book_sub, VAULT_DIR, "snapshots", { mode = "off", prune = true })
T.check(#w_off == 0 and not f_off, "ensure off: returns empty")
T.check(T.fileExists(orphan_same), "ensure off: does not prune")

-- Auto mode with subdir, open document, queued_paths protection
local closed_opened = 0
local w_auto, f_auto = Snapshot.ensure(book_sub, VAULT_DIR, "snapshots", {
    mode = "auto",
    prune = true,
    queued_paths = { [queued_orphan] = true },
    open_document = function()
        return {
            file = "/books/sub.pdf",
            is_locked = false,
            close = function() closed_opened = closed_opened + 1 end,
        }
    end,
    render_fn = function(_, _, _, abs)
        writeBytes(abs, "PNG")
        return true
    end,
})
T.check(#w_auto == 1 and not f_auto, "ensure auto: renders 1 snapshot")
T.check(closed_opened == 1, "ensure auto: closes cold-opened document")
T.check(book_sub.annotations[1].snapshot_vault_rel:match("^snapshots/SubBook%-p4%-[0-9a-f]+%.png$") ~= nil,
    "ensure auto: sets snapshot_vault_rel")
T.check(book_sub.annotations[1].snapshot == "../" .. book_sub.annotations[1].snapshot_vault_rel,
    "ensure auto: prefixes ../ for book in subdir")
T.check(not T.fileExists(orphan_same), "ensure prune: removes orphan of same book")
T.check(T.fileExists(orphan_other), "ensure prune: preserves sibling book SubBook-p2")
T.check(T.fileExists(queued_orphan), "ensure prune: preserves file in offline upload queue")

-- Failed render sets had_failure and skips prune
local orphan_fail = VAULT_DIR .. "/snapshots/SubBook-p9-11223344.png"
writeBytes(orphan_fail, "KEEP")
local book_fail = {
    file = "/books/fail.pdf",
    base = "Folder/SubBook",
    annotations = {
        {
            text = "a + b = c",
            snap_src = { page = 5, pboxes = { { x = 10, y = 10, w = 80, h = 20 } } },
        },
    },
}
local w_fail, f_fail = Snapshot.ensure(book_fail, VAULT_DIR, "snapshots", {
    mode = "auto",
    prune = true,
    open_document = function() return nil end,
})
T.check(#w_fail == 0 and f_fail == true, "ensure fail: reports had_failure = true")
T.check(T.fileExists(orphan_fail), "ensure fail: skips prune when render fails")

-- ------------------------------------------------------------------ deleteUploaded
local removed = Snapshot.deleteUploaded({ w_auto[1], orphan_other }, VAULT_DIR, "snapshots")
T.check(removed == 2 and not T.fileExists(w_auto[1]), "deleteUploaded: removes snapshot files")

-- ------------------------------------------------------------------ Export / Shared integration
store["tomedown"] = {
    snapshot_mode = "off",
    snapshots_folder = "my_snaps",
}
T.check(shared.getSnapshotMode() == "off", "shared: default/off snapshot_mode")
T.check(shared.getSnapshotsFolder() == "my_snaps", "shared: custom snapshots_folder")
T.check(Export:bookSubdir({ display_title = "Snapshots" }, {}) == nil,
    "bookSubdir: reserves 'snapshots'")
T.check(Export:bookSubdir({ display_title = "my_snaps" }, {}) == nil,
    "bookSubdir: reserves custom snapshots_folder root")

-- Hash byte-identity in off mode (Improvement #7)
local raw_anns = {
    {
        drawer = "lighten",
        text = "E = mc2",
        pageno = 7,
        pboxes = { { x = 10, y = 20, w = 40, h = 15 } },
        datetime = "2026-12-06 08:00:00",
    },
}
local cleaned_off = Export:cleanAnnotations(raw_anns, "off")
T.check(#cleaned_off == 1 and cleaned_off[1].snap_id == nil,
    "cleanAnnotations off: snap_id is nil (byte-identical hash to 3.2.3)")
local cleaned_auto = Export:cleanAnnotations(raw_anns, "auto")
T.check(#cleaned_auto == 1 and type(cleaned_auto[1].snap_id) == "string",
    "cleanAnnotations auto: snap_id is computed")

-- cleanupUploadedAssets deletes snapshots even when global snapshot_mode == "off" (Improvement #2)
local per_book_snap = VAULT_DIR .. "/my_snaps/Book-p1-abcdef12.png"
writeBytes(per_book_snap, "SNAP")
local up_stub = {
    cleanupUploadedAssets = Upload.cleanupUploadedAssets,
    queuedUploadPaths = Upload.queuedUploadPaths,
}
up_stub:cleanupUploadedAssets({ per_book_snap }, VAULT_DIR, false)
T.check(not T.fileExists(per_book_snap),
    "cleanupUploadedAssets: deletes uploaded snapshot even when global mode is off")

rmrf(WORK)
T.finish("test_snapshot")
