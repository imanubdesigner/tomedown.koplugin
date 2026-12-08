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
local AreaSelect = require("tomedown_areaselect")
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

-- Rule 1: U+FFFD, full PUA (U+E000..U+F8FF), unmapped TeX control bytes, math Unicode, ÷
T.check(Snapshot.isSuspectMath("x \239\191\189 y"), "isSuspectMath Rule 1: U+FFFD")
T.check(Snapshot.isSuspectMath("f \238\128\128 x"), "isSuspectMath Rule 1: PUA U+E000")
T.check(Snapshot.isSuspectMath("f \239\128\129 x"), "isSuspectMath Rule 1: PUA U+F001")
T.check(Snapshot.isSuspectMath("f \3 x"), "isSuspectMath Rule 1: unmapped TeX control byte")
T.check(Snapshot.isSuspectMath("a \226\136\145 b"), "isSuspectMath Rule 1: summation U+2211")
T.check(Snapshot.isSuspectMath("x \226\136\136 \226\132\157"), "isSuspectMath Rule 1: in R (blackboard bold)")
T.check(Snapshot.isSuspectMath("\226\142\155 a b \226\142\158"), "isSuspectMath Rule 1: multi-piece matrix paren U+239B")
T.check(Snapshot.isSuspectMath("A \226\135\146 B"), "isSuspectMath Rule 1: implication arrow U+21D2")
T.check(Snapshot.isSuspectMath("12 \195\183 4"), "isSuspectMath Rule 1: division sign")

-- Rule 1b: Contextual Greek, ²/³, ×, ±, and simple arrows (true positives vs prose false positives)
T.check(Snapshot.isSuspectMath("\206\177 + \206\178"), "isSuspectMath Rule 1b: Greek alpha + beta")
T.check(Snapshot.isSuspectMath("2\207\128r"), "isSuspectMath Rule 1b: 2*pi*r")
T.check(Snapshot.isSuspectMath("\206\148x"), "isSuspectMath Rule 1b: Delta x")
T.check(Snapshot.isSuspectMath("f(\206\184)"), "isSuspectMath Rule 1b: f(theta)")
T.check(Snapshot.isSuspectMath("\207\131\194\178"), "isSuspectMath Rule 1b: sigma^2")
T.check(not Snapshot.isSuspectMath("Aristotle defines logos (\206\187\207\140\206\179\206\191\207\130) as reasoned discourse."),
    "isSuspectMath Rule 1b: Greek word in philosophy prose -> false")
T.check(not Snapshot.isSuspectMath("\206\151 \206\180\206\183\206\188\206\191\206\186\207\129\206\177\207\132\206\175\206\177 \207\131\207\132\206\183\206\189 \206\145\206\184\206\174\206\189\206\177"),
    "isSuspectMath Rule 1b: Modern Greek sentence -> false")
T.check(not Snapshot.isSuspectMath("In human biology, well-known beta (\206\178) cells in the pancreas secrete insulin into the bloodstream."),
    "isSuspectMath Rule 1b: parenthetical (beta) in long prose -> false")

T.check(Snapshot.isSuspectMath("x\194\178 + y\194\179"), "isSuspectMath Rule 1b: x^2 + y^3")
T.check(Snapshot.isSuspectMath("(a + b)\194\178"), "isSuspectMath Rule 1b: (a + b)^2")
T.check(Snapshot.isSuspectMath("mc\194\178"), "isSuspectMath Rule 1b: standalone mc^2")
T.check(not Snapshot.isSuspectMath("According to Smith\194\178 the northern treaty covered 500 km\194\178 of agricultural land."),
    "isSuspectMath Rule 1b: footnote Smith^2 and 500 km^2 -> false")
T.check(not Snapshot.isSuspectMath("The apartment measures 85 m\194\178 with a wide southern balcony."),
    "isSuspectMath Rule 1b: 85 m^2 metric area in prose -> false")

T.check(Snapshot.isSuspectMath("3 \195\151 4"), "isSuspectMath Rule 1b: multiplication sign 3 x 4")
T.check(Snapshot.isSuspectMath("u \195\151 v"), "isSuspectMath Rule 1b: cross product u x v")
T.check(not Snapshot.isSuspectMath("In modern laptops, a 1920 \195\151 1080 display consumes significantly less battery power."),
    "isSuspectMath Rule 1b: 1920 x 1080 resolution in long prose -> false")
T.check(not Snapshot.isSuspectMath("This algorithm runs 10\195\151 faster on modern hardware."),
    "isSuspectMath Rule 1b: 10x faster multiplier -> false")
T.check(Snapshot.isSuspectMath("x \194\177 2y"), "isSuspectMath Rule 1b: x +- 2y")
T.check(not Snapshot.isSuspectMath("The polling margin of error was \194\1775% across all surveyed voters in the region."),
    "isSuspectMath Rule 1b: +-5% in long prose -> false")

T.check(Snapshot.isSuspectMath("x \226\134\146 0"), "isSuspectMath Rule 1b: limit x -> 0")
T.check(Snapshot.isSuspectMath("f: A \226\134\146 B"), "isSuspectMath Rule 1b: mapping f: A -> B")
T.check(Snapshot.isSuspectMath("P \226\134\148 Q"), "isSuspectMath Rule 1b: P <-> Q")
T.check(not Snapshot.isSuspectMath("Settings \226\134\146 Cloud upload \226\134\146 WebDAV"),
    "isSuspectMath Rule 1b: menu breadcrumb arrows -> false")
T.check(not Snapshot.isSuspectMath("Step 1 \226\134\146 Step 2"),
    "isSuspectMath Rule 1b: Step 1 -> Step 2 -> false")
T.check(not Snapshot.isSuspectMath("1990 \226\134\146 2000"),
    "isSuspectMath Rule 1b: year range arrow -> false")

-- Rule 2: TeX / caret / math subscript (excluding snake_case and Windows paths)
T.check(Snapshot.isSuspectMath("\\frac{a}{b}"), "isSuspectMath Rule 2: TeX command")
T.check(Snapshot.isSuspectMath("2\\pi r"), "isSuspectMath Rule 2: 2\\pi r")
T.check(Snapshot.isSuspectMath("x^2 + y_1"), "isSuspectMath Rule 2: caret/subscript")
T.check(Snapshot.isSuspectMath("a_{i+1}"), "isSuspectMath Rule 2: braced subscript")
T.check(Snapshot.isSuspectMath("x_i + x_j"), "isSuspectMath Rule 2: single-letter index subscript")
T.check(not Snapshot.isSuspectMath("Set max_width and snapshot_mode in tomedown_shared."),
    "isSuspectMath Rule 2: snake_case identifiers -> false")
T.check(not Snapshot.isSuspectMath("G_reader_settings and step_1 and UTF_8 and a_b_c"),
    "isSuspectMath Rule 2: code identifiers and multi-underscore -> false")
T.check(not Snapshot.isSuspectMath("Copy the folder to E:\\koreader\\plugins\\tomedown.koplugin"),
    "isSuspectMath Rule 2: Windows drive path -> false")
T.check(not Snapshot.isSuspectMath("applications\\koreader\\plugins"),
    "isSuspectMath Rule 2: Windows relative path -> false")
T.check(not Snapshot.isSuspectMath('printf("hello\\n")'),
    "isSuspectMath Rule 2: single-letter string escape \\n -> false")

-- Rule 3: High operator density (excluding bracket citations, dates, hyphens, ISBN, C++)
T.check(Snapshot.isSuspectMath("(a+b)/(c-d)"), "isSuspectMath Rule 3: operator density")
T.check(Snapshot.isSuspectMath("a + b\nc - d"), "isSuspectMath Rule 3: stacked PDF fraction without bar")
T.check(not Snapshot.isSuspectMath("[1], [2]"), "isSuspectMath Rule 3: bracket citations -> false")
T.check(not Snapshot.isSuspectMath("(see [1])"), "isSuspectMath Rule 3: parenthetical citation -> false")
T.check(not Snapshot.isSuspectMath("2024/05/12 - 2025/01/01"), "isSuspectMath Rule 3: slash date range -> false")
T.check(not Snapshot.isSuspectMath("state-of-the-art well-known"), "isSuspectMath Rule 3: hyphenated words -> false")
T.check(not Snapshot.isSuspectMath("TCP/IP/UDP and/or"), "isSuspectMath Rule 3: word slashes -> false")
T.check(not Snapshot.isSuspectMath("ISBN 978-0-13-110362-7"), "isSuspectMath Rule 3: ISBN -> false")
T.check(not Snapshot.isSuspectMath("+1-800-555-0199"), "isSuspectMath Rule 3: phone number -> false")
T.check(not Snapshot.isSuspectMath("C++"), "isSuspectMath Rule 3: C++ -> false")
T.check(not Snapshot.isSuspectMath("* * *"), "isSuspectMath Rule 3: section divider -> false")
T.check(not Snapshot.isSuspectMath("<div><span>text</span></div>"), "isSuspectMath Rule 3: HTML tags -> false")

-- Rule 4: Short `=` equations and multi-step derivations
T.check(Snapshot.isSuspectMath("E = mc2"), "isSuspectMath Rule 4: E = mc2")
T.check(Snapshot.isSuspectMath("a + b = c"), "isSuspectMath Rule 4: a + b = c")
T.check(Snapshot.isSuspectMath("y = mx + b"), "isSuspectMath Rule 4: y = mx + b")
T.check(Snapshot.isSuspectMath("(x + y)(x - y) = x(x - y) + y(x - y) = x2 - xy + yx - y2 = x2 - y2"),
    "isSuspectMath Rule 4: multi-step derivation > 80 chars -> true")
T.check(not Snapshot.isSuspectMath("--mode=auto"), "isSuspectMath Rule 4: CLI flag --mode=auto -> false")
T.check(not Snapshot.isSuspectMath("In this long sentence where we discuss history, x = 1 is mentioned only in passing at the very end."),
    "isSuspectMath Rule 4: long sentence > 80 chars -> false")

-- Rule 5: Compiled-PDF flattened algebra, derivatives, and math functions
T.check(Snapshot.isSuspectMath("x2 + y2"), "isSuspectMath Rule 5: flattened PDF exponents x2 + y2")
T.check(Snapshot.isSuspectMath("2x + 3y"), "isSuspectMath Rule 5: linear combination 2x + 3y")
T.check(Snapshot.isSuspectMath("dy/dx"), "isSuspectMath Rule 5: derivative dy/dx")
T.check(Snapshot.isSuspectMath("dy\ndx"), "isSuspectMath Rule 5: stacked PDF derivative dy\\ndx")
T.check(Snapshot.isSuspectMath("sin(x) + cos(x)"), "isSuspectMath Rule 5: trig functions")
T.check(Snapshot.isSuspectMath("log2(n)"), "isSuspectMath Rule 5: log2(n)")
T.check(Snapshot.isSuspectMath("O(n log n)"), "isSuspectMath Rule 5: Big-O complexity")
T.check(not Snapshot.isSuspectMath("tan a menudo sin embargo"),
    "isSuspectMath Rule 5: Spanish prose 'tan a menudo sin embargo' -> false")
T.check(not Snapshot.isSuspectMath("v1 - v2"),
    "isSuspectMath Rule 5: version range v1 - v2 -> false")
T.check(not Snapshot.isSuspectMath("console.log(x)"),
    "isSuspectMath Rule 5: JS console.log(x) -> false")

-- ------------------------------------------------------------------ wanted
local base_ann = {
    text = "Normal text",
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(not Snapshot.wanted(base_ann, "manual"), "wanted: manual -> false")
T.check(not Snapshot.wanted(base_ann, "off"), "wanted: off (compat) -> false")
T.check(not Snapshot.wanted(base_ann, "auto"), "wanted: auto normal text -> false")
T.check(Snapshot.wanted(base_ann, "all"), "wanted: all normal text -> true")

local manual_paged_ann = {
    text = "Plain theory text",
    manual_snapshot = true,
    snap_src = { page = 3, pboxes = { { x = 10, y = 20, w = 50, h = 20 } } },
}
T.check(Snapshot.wanted(manual_paged_ann, "manual"), "wanted: manual_snapshot in manual -> true")
T.check(Snapshot.wanted(manual_paged_ann, "off"), "wanted: manual_snapshot in off (compat) -> true")
T.check(Snapshot.wanted(manual_paged_ann, "auto"), "wanted: manual_snapshot in auto -> true")

local epub_snap_ann = {
    text = "*Area highlight*",
    area = true,
    manual_snapshot = true,
    snap_file = "tomedown_snapshots/snap-deadbeef.png",
}
T.check(Snapshot.wanted(epub_snap_ann, "manual"), "wanted: epub manual_snapshot -> true")
T.check(Snapshot.wanted(epub_snap_ann, "auto"), "wanted: epub manual_snapshot in auto -> true")
T.check(Snapshot.wanted(epub_snap_ann, "all"), "wanted: epub manual_snapshot in all -> true")

T.check(Snapshot.fileId("tomedown_snapshots/snap-deadbeef.png") == "deadbeef",
    "fileId: extracts hex id from snap-<hex>.png")
local custom_fid = Snapshot.fileId("custom/other.png")
T.check(type(custom_fid) == "string" and #custom_fid == 8,
    "fileId: hashes non-matching path to 8-char hex")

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

-- Manual mode with no manual snapshots: skips render and skips prune (even without prune=true)
local book_no_manual = {
    file = "/books/sub.pdf",
    base = "Folder/SubBook",
    annotations = {
        {
            text = "E = mc2",
            snap_src = { page = 4, pboxes = { { x = 10, y = 10, w = 80, h = 20 } } },
        },
    },
}
local w_manual_empty, f_manual_empty = Snapshot.ensure(book_no_manual, VAULT_DIR, "snapshots", { mode = "manual" })
T.check(#w_manual_empty == 0 and not f_manual_empty, "ensure manual (no manual anns): returns empty")
T.check(T.fileExists(orphan_same), "ensure manual (no prune): does not prune")

-- Manual mode with manual PDF snapshot (area = true -> padding = 0; normal -> padding = PADDING_PT)
local captured_pads = {}
local book_manual_pdf = {
    file = "/books/sub.pdf",
    base = "Folder/SubBook",
    annotations = {
        {
            text = "*Area highlight*",
            area = true,
            manual_snapshot = true,
            snap_src = { page = 2, pboxes = { { x = 10, y = 10, w = 80, h = 20 } } },
        },
        {
            text = "Plain theory text",
            manual_snapshot = true,
            snap_src = { page = 3, pboxes = { { x = 10, y = 10, w = 80, h = 20 } } },
        },
    },
}
local w_manual_pdf, f_manual_pdf = Snapshot.ensure(book_manual_pdf, VAULT_DIR, "snapshots", {
    mode = "manual",
    document = { file = "/books/sub.pdf", is_locked = false },
    render_fn = function(_, _, _, abs, pad)
        captured_pads[#captured_pads + 1] = pad
        writeBytes(abs, "PNG")
        return true
    end,
})
T.check(#w_manual_pdf == 2 and not f_manual_pdf, "ensure manual PDF: renders 2 snapshots")
T.check(captured_pads[1] == 0, "ensure manual PDF: area = true uses padding = 0")
T.check(captured_pads[2] == Snapshot.PADDING_PT, "ensure manual PDF: text highlight uses PADDING_PT")
os.remove(w_manual_pdf[1])
os.remove(w_manual_pdf[2])

-- Manual mode with EPUB snap_file inside .sdr
local sdr_dir = WORK .. "/epub.sdr"
writeBytes(sdr_dir .. "/tomedown_snapshots/snap-cafe1234.png", "EPUBPNG")
local book_epub = {
    file = "/books/book.epub",
    base = "Folder/EpubBook",
    annotations = {
        {
            text = "*Area highlight*",
            area = true,
            manual_snapshot = true,
            sort_page = 12,
            snap_file = "tomedown_snapshots/snap-cafe1234.png",
        },
    },
}
local w_epub, f_epub = Snapshot.ensure(book_epub, VAULT_DIR, "snapshots", {
    mode = "manual",
    sdr_dir = sdr_dir,
})
T.check(#w_epub == 1 and not f_epub and T.fileExists(w_epub[1]),
    "ensure manual EPUB: copies snap_file into vault snapshots folder")
T.check(book_epub.annotations[1].snapshot_vault_rel == "snapshots/EpubBook-p12-cafe1234.png",
    "ensure manual EPUB: sets snapshot_vault_rel")
T.check(book_epub.annotations[1].snapshot == "../snapshots/EpubBook-p12-cafe1234.png",
    "ensure manual EPUB: prefixes ../ for subdir book")
os.remove(w_epub[1])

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
T.check(shared.getSnapshotMode() == "manual", "shared: off/default normalizes to manual")
T.check(shared.getSnapshotsFolder() == "my_snaps", "shared: custom snapshots_folder")
T.check(Export:bookSubdir({ display_title = "Snapshots" }, {}) == nil,
    "bookSubdir: reserves 'snapshots'")
T.check(Export:bookSubdir({ display_title = "my_snaps" }, {}) == nil,
    "bookSubdir: reserves custom snapshots_folder root")

-- Hash byte-identity in manual mode without manual snapshots
local raw_anns = {
    {
        drawer = "lighten",
        text = "E = mc2",
        pageno = 7,
        pboxes = { { x = 10, y = 20, w = 40, h = 15 } },
        datetime = "2026-12-06 08:00:00",
    },
}
local cleaned_manual = Export:cleanAnnotations(raw_anns, "manual")
T.check(#cleaned_manual == 1 and cleaned_manual[1].snap_id == nil,
    "cleanAnnotations manual: snap_id is nil (byte-identical hash to 3.2.3)")
local cleaned_auto = Export:cleanAnnotations(raw_anns, "auto")
T.check(#cleaned_auto == 1 and type(cleaned_auto[1].snap_id) == "string",
    "cleanAnnotations auto: snap_id is computed")

-- EPUB manual area snapshot preserved in cleanAnnotations
local epub_raw = {
    {
        drawer = "lighten",
        text = "",
        page = "/body/DocFragment[1]/body/p[3]/text().0",
        pageno = 15,
        datetime = "2026-12-06 10:00:00",
        tomedown_snapshot = true,
        tomedown_snapshot_file = "tomedown_snapshots/snap-abcd1234.png",
    },
}
local cleaned_epub = Export:cleanAnnotations(epub_raw, "manual")
T.check(#cleaned_epub == 1 and cleaned_epub[1].area == true
    and cleaned_epub[1].manual_snapshot == true
    and cleaned_epub[1].snap_file == "tomedown_snapshots/snap-abcd1234.png"
    and cleaned_epub[1].snap_id == "abcd1234",
    "cleanAnnotations epub manual snapshot: preserved with area, manual_snapshot, snap_file, snap_id")

-- ------------------------------------------------------------------ AreaSelect pure geometry helpers
local bounds = { x = 0, y = 0, w = 600, h = 800 }
local nr = AreaSelect.normalizeRect(300, 400, 100, 150, bounds, 20)
T.check(nr.x == 100 and nr.y == 150 and nr.w == 200 and nr.h == 250,
    "normalizeRect: swaps inverted drag coordinates")
local nr_min = AreaSelect.normalizeRect(595, 795, 650, 850, bounds, 20)
T.check(nr_min.x == 580 and nr_min.y == 780 and nr_min.w == 20 and nr_min.h == 20,
    "normalizeRect: clamps to bounds and enforces min_size")

local box = { x = 100, y = 200, w = 200, h = 100 }
T.check(AreaSelect.hitTest(box, 100, 200, 20) == "tl", "hitTest: tl")
T.check(AreaSelect.hitTest(box, 300, 200, 20) == "tr", "hitTest: tr")
T.check(AreaSelect.hitTest(box, 100, 300, 20) == "bl", "hitTest: bl")
T.check(AreaSelect.hitTest(box, 300, 300, 20) == "br", "hitTest: br")
T.check(AreaSelect.hitTest(box, 200, 200, 20) == "t", "hitTest: t")
T.check(AreaSelect.hitTest(box, 200, 300, 20) == "b", "hitTest: b")
T.check(AreaSelect.hitTest(box, 100, 250, 20) == "l", "hitTest: l")
T.check(AreaSelect.hitTest(box, 300, 250, 20) == "r", "hitTest: r")
T.check(AreaSelect.hitTest(box, 200, 250, 20) == "inside", "hitTest: inside")
T.check(AreaSelect.hitTest(box, 50, 50, 20) == "outside", "hitTest: outside")

local moved = AreaSelect.applyDrag(box, "inside", 500, 600, bounds, 20)
T.check(moved.x == 400 and moved.y == 700 and moved.w == 200 and moved.h == 100,
    "applyDrag inside: moves and clamps to bounds")
local resized_tl = AreaSelect.applyDrag(box, "tl", 250, 200, bounds, 20)
T.check(resized_tl.x == 280 and resized_tl.y == 280 and resized_tl.w == 20 and resized_tl.h == 20,
    "applyDrag tl: enforces min_size without inverting")
local resized_br = AreaSelect.applyDrag(box, "br", 50, 30, bounds, 20)
T.check(resized_br.x == 100 and resized_br.y == 200 and resized_br.w == 250 and resized_br.h == 130,
    "applyDrag br: expands right/bottom")

local pg, prect = AreaSelect.screenRectToPageRect({ x = 100, y = 200, w = 150, h = 80 }, function(pos)
    return { x = pos.x / 2, y = pos.y / 2, page = 4 }
end)
T.check(pg == 4 and prect.x == 50 and prect.y == 100 and prect.w == 75 and prect.h == 40,
    "screenRectToPageRect: transforms screen rect to page coords")
local pg_nil, prect_nil = AreaSelect.screenRectToPageRect({ x = 10, y = 10, w = 50, h = 50 }, function()
    return nil
end)
T.check(pg_nil == nil and prect_nil == nil, "screenRectToPageRect: nil when out of page")

local pg_cross, prect_cross = AreaSelect.screenRectToPageRect({ x = 10, y = 10, w = 50, h = 200 }, function(pos)
    return { x = pos.x, y = pos.y, page = pos.y < 100 and 4 or 5 }
end)
T.check(pg_cross == nil and prect_cross == nil, "screenRectToPageRect: nil when spanning two pages")

-- ------------------------------------------------------------------ computeVerticalTrim (padding & edge bleed)
local function makeInkRows(h, ranges)
    local rows = {}
    for y = 1, h do
        rows[y] = false
    end
    for __, r in ipairs(ranges) do
        for y = r[1], r[2] do
            rows[y] = true
        end
    end
    return rows
end

-- All white -> nil
T.check(Snapshot.computeVerticalTrim(makeInkRows(100, {}), 4.0) == nil,
    "computeVerticalTrim: all white -> nil")

-- Excess top and bottom whitespace -> trimmed to PADDING_PT * zoom (8px at 4x)
local ty0, th0 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 30, 50 } }), 4.0)
T.check(ty0 == 21 and th0 == 37,
    "computeVerticalTrim: trims excess whitespace keeping 2pt padding")

-- Bottom bleed sliver (e.g. 'Here' with H+e, ~4.5pt = 18px at 4x, within edge_tol) after >= 3pt gap -> dropped
local ty1, th1 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 20, 50 }, { 82, 99 } }), 4.0)
T.check(ty1 == 11 and th1 == 47,
    "computeVerticalTrim: drops bottom H+e bleed sliver and keeps 2pt pad below main ink")

-- Tight bottom bleed sliver with smaller gap (14px at 4x) -> capped above dropped sliver
local ty2, th2 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 20, 68 }, { 83, 100 } }), 4.0)
T.check(ty2 == 11 and th2 == 65,
    "computeVerticalTrim: caps bottom padding strictly above dropped bleed sliver")

-- Legitimate lowercase-only 2nd line (~4.3pt = 17px at 4x) with descender space below (last_ink=90, outside edge_tol) -> preserved
local ty_lc, th_lc = Snapshot.computeVerticalTrim(makeInkRows(100, { { 20, 50 }, { 74, 90 } }), 4.0)
T.check(ty_lc == 11 and th_lc == 87,
    "computeVerticalTrim: preserves legitimate lowercase second line with descender whitespace")

-- Top bleed sliver -> dropped symmetrically
local ty3, th3 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 2, 12 }, { 40, 70 } }), 4.0)
T.check(ty3 == 31 and th3 == 47,
    "computeVerticalTrim: drops top bleed sliver symmetrically")

-- Full 2nd line / thick bottom content (> 5.5pt = 22px at 4x) even touching bottom edge -> preserved
local ty4, th4 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 20, 60 }, { 73, 100 } }), 4.0)
T.check(ty4 == 11 and th4 == 89,
    "computeVerticalTrim: preserves thick bottom content (e.g. full line or fraction denominator)")

local ty5, th5 = Snapshot.computeVerticalTrim(makeInkRows(100, { { 20, 88 }, { 96, 100 } }), 4.0)
T.check(ty5 == 11 and th5 == 89,
    "computeVerticalTrim: preserves thin bottom stroke when gap < 3pt (same formula)")

-- renderRegion with trim = true vs trim = false using pixel-bearing Blitbuffer mock
local saved_bb_mod = package.loaded["ffi/blitbuffer"]
local trimmed_writes = {}
local trim_bb_freed = 0
local trim_write_fail = false

local function makePixelBB(w, h, ink_fn)
    local b = {
        w = w,
        h = h,
        _ink = ink_fn,
        getWidth = function(self) return self.w end,
        getHeight = function(self) return self.h end,
        fill = function() end,
        getPixel = function(self, x, y)
            local a = (self._ink and self._ink(x, y)) and 0 or 255
            return { getColor8 = function() return { a = a } end }
        end,
        blitFrom = function(self, src, dx, dy, sx, sy, cw, ch)
            self._blit = { sx = sx, sy = sy, cw = cw, ch = ch }
        end,
        writeToFile = function(self, path)
            if trim_write_fail then
                return false
            end
            trimmed_writes[#trimmed_writes + 1] = { w = self.w, h = self.h, blit = self._blit }
            writeBytes(path, "PNGTRIM")
            return true
        end,
        free = function()
            trim_bb_freed = trim_bb_freed + 1
        end,
    }
    return b
end

package.loaded["ffi/blitbuffer"] = {
    TYPE_BBRGB32 = 4,
    COLOR_WHITE = 255,
    new = function(w, h)
        -- Full render is h=160 (40pt * 4x): ink at rows 20..79 and bleed sliver at 154..159
        return makePixelBB(w, h, function(_, y)
            return (y >= 20 and y <= 79) or (y >= 154 and y <= 159)
        end)
    end,
}

local target_trim = VAULT_DIR .. "/snapshots/render-trim.png"
local ok_tr = Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_trim, 2, true)
T.check(ok_tr == true and #trimmed_writes == 1, "renderRegion trim=true: writes trimmed PNG")
T.check(trimmed_writes[1].h == 76 and trimmed_writes[1].blit and trimmed_writes[1].blit.sy == 12,
    "renderRegion trim=true: crops top/bottom whitespace and bottom bleed sliver")
T.check(trim_bb_freed == 2, "renderRegion trim=true: frees both source and trimmed Blitbuffers")

-- Error path with trim=true still frees both Blitbuffers
trim_bb_freed = 0
trim_write_fail = true
local ok_tr_err = Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_trim, 2, true)
T.check(ok_tr_err == false and trim_bb_freed == 2,
    "renderRegion trim=true error: frees both Blitbuffers on write failure")
trim_write_fail = false

-- trim = false preserves full height
trimmed_writes = {}
trim_bb_freed = 0
local ok_notrim = Snapshot.renderRegion(mock_doc, 2, { x = 10, y = 20, w = 100, h = 40 }, target_trim, 0, false)
T.check(ok_notrim == true and trimmed_writes[1].h == 160 and trim_bb_freed == 1,
    "renderRegion trim=false: preserves exact uncropped height for area captures")

package.loaded["ffi/blitbuffer"] = saved_bb_mod

-- Snapshot.ensure with force = true re-renders existing PNG and passes trim = not is_area
local force_calls = {}
local force_book = {
    file = "/books/force.pdf",
    base = "ForceBook",
    annotations = {
        {
            text = "x = 1",
            manual_snapshot = true,
            snap_src = { page = 1, pboxes = { { x = 10, y = 10, w = 50, h = 20 } } },
        },
        {
            text = "*Area highlight*",
            area = true,
            manual_snapshot = true,
            snap_src = { page = 2, pboxes = { { x = 10, y = 10, w = 50, h = 20 } } },
        },
    },
}
local function mockForceRender(_, pageno, _, abs_target, pad, trim)
    force_calls[#force_calls + 1] = { pageno = pageno, pad = pad, trim = trim }
    writeBytes(abs_target, "FORCE")
    return true
end
Snapshot.ensure(force_book, VAULT_DIR, "snapshots", {
    mode = "manual",
    document = { file = "/books/force.pdf", is_locked = false },
    render_fn = mockForceRender,
})
T.check(#force_calls == 2 and force_calls[1].trim == true and force_calls[2].trim == false,
    "Snapshot.ensure: trim=true for text snapshots and trim=false for area captures")
force_calls = {}
Snapshot.ensure(force_book, VAULT_DIR, "snapshots", {
    mode = "manual",
    document = { file = "/books/force.pdf", is_locked = false },
    render_fn = mockForceRender,
})
T.check(#force_calls == 0, "Snapshot.ensure: skips existing PNGs when force is unset")
Snapshot.ensure(force_book, VAULT_DIR, "snapshots", {
    mode = "manual",
    force = true,
    document = { file = "/books/force.pdf", is_locked = false },
    render_fn = mockForceRender,
})
T.check(#force_calls == 2, "Snapshot.ensure: force=true re-renders existing PNGs")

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

-- Snapshot.ensure skips re-rendering and re-uploading snapshots already recorded in uploaded_assets
local remote_rel_1 = force_book.annotations[1].snapshot_vault_rel
local remote_rel_2 = force_book.annotations[2].snapshot_vault_rel
Snapshot.deleteUploaded({ VAULT_DIR .. "/" .. remote_rel_1, VAULT_DIR .. "/" .. remote_rel_2 }, VAULT_DIR, "snapshots")
force_book.annotations[1].snapshot = nil
force_book.annotations[2].snapshot = nil
force_calls = {}
local w_dedup, f_dedup = Snapshot.ensure(force_book, VAULT_DIR, "snapshots", {
    mode = "manual",
    document = { file = "/books/force.pdf", is_locked = false },
    render_fn = mockForceRender,
    uploaded_assets = { [remote_rel_1] = "md5a", [remote_rel_2] = "md5b" },
})
T.check(#force_calls == 0 and #w_dedup == 0 and f_dedup == false
        and force_book.annotations[1].snapshot == remote_rel_1
        and force_book.annotations[2].snapshot == remote_rel_2,
    "Snapshot.ensure: links already-uploaded snapshots without re-rendering or re-queuing")

rmrf(WORK)
T.finish("test_snapshot")
