--[[--
Tests for tomedown_handwritten: vector stroke-to-SVG serialization,
sidecar `.sdr` scanning (`pencil.koplugin` and `stylus-annotations`),
drawing extraction, folder migration, cloud cleanup, and Markdown/Digest/TXT
rendering of freehand annotations.
--]]
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")

local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local Handwritten = require("tomedown_handwritten")
local render = require("tomedown_render")
local merge = require("tomedown_merge")
local shared = require("tomedown_shared")
local Export = require("tomedown_export")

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

local WORK = DataStorage:getSettingsDir() .. "/test_handwritten_work"
local BOOKS_DIR = WORK .. "/books"
local VAULT_DIR = WORK .. "/vault"

local function writeBytes(path, bytes)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        util.makePath(dir)
    end
    local f = assert(io.open(path, "wb"))
    f:write(bytes)
    f:close()
end

-- ---------------------------------------------------------------------------
-- 1. Pure Lua vector stroke-to-SVG serializer
-- ---------------------------------------------------------------------------
do
    T.check(Handwritten.renderStrokesToSvg(nil) == nil, "nil strokes -> nil")
    T.check(Handwritten.renderStrokesToSvg({}) == nil, "empty strokes -> nil")

    -- Multi-stroke with {x,y} tables, array pairs, custom width and color, and single-point dot
    local strokes = {
        {
            points = { { x = 100, y = 200 }, { x = 150, y = 220 }, { x = 180, y = 260 } },
            width = 3,
            color = "#112233",
        },
        {
            { 120, 210 }, { 140, 250 },
        },
        {
            points = { { x = 130, y = 230 } },
            width = 4,
            color = "#cc0000",
        },
    }
    local svg = Handwritten.renderStrokesToSvg(strokes)
    T.check(type(svg) == "string" and T.contains(svg, "<svg "), "SVG header generated")
    T.check(T.contains(svg, 'M 100 200 L 150 220 L 180 260'), "first path serialized")
    T.check(T.contains(svg, 'stroke="#112233"') and T.contains(svg, 'stroke-width="3"'),
        "custom color and stroke width preserved")
    T.check(T.contains(svg, 'M 120 210 L 140 250'), "array-pair stroke serialized")
    T.check(T.contains(svg, '<circle cx="130" cy="230" r="2" fill="#cc0000"/>'),
        "single-point stroke serialized as circle")
    T.check(T.contains(svg, "</svg>"), "SVG closed cleanly")

    -- Explicit canvas dimensions
    local fixed_svg = Handwritten.renderStrokesToSvg(strokes, 800, 1200)
    T.check(T.contains(fixed_svg, 'viewBox="0 0 800 1200" width="800" height="1200"'),
        "explicit canvas dimensions respected")
end

-- ---------------------------------------------------------------------------
-- 2. Sidecar `.sdr` detection (`pencil.koplugin` PNGs + bookmarks + stylus strokes)
-- ---------------------------------------------------------------------------
do
    util.makePath(BOOKS_DIR)
    util.makePath(VAULT_DIR)
    local book_path = BOOKS_DIR .. "/LibraColour.epub"
    local sdr_dir = book_path .. ".sdr"
    util.makePath(sdr_dir .. "/pencil")

    local fake_png_1 = "\137PNG\r\n\26\npencil_page_12"
    local fake_png_2 = "\137PNG\r\n\26\npencil_page_45"
    writeBytes(sdr_dir .. "/pencil_p12.png", fake_png_1)
    writeBytes(sdr_dir .. "/pencil/note_page_45.png", fake_png_2)

    T.check(Handwritten.getSidecarDir(book_path) == sdr_dir,
        "getSidecarDir locates book.epub.sdr")
    T.check(Handwritten.isPencilBookmarkNote("Pencil annotation on page 12") == true,
        "isPencilBookmarkNote recognizes pencil.koplugin bookmark note")
    T.check(Handwritten.isPencilBookmarkNote("Normal user bookmark") == false,
        "isPencilBookmarkNote ignores normal bookmark note")

    local raw_annotations = {
        -- Standard text highlight on page 10
        {
            drawer = "lighten",
            text = "A standard highlighted passage.",
            chapter = "Chapter I",
            pageno = 10,
            pageref = "10",
            datetime = "2026-11-16 09:00:00",
        },
        -- pencil.koplugin bookmark on page 12 matching pencil_p12.png
        {
            page = "/body/DocFragment[2]/body/p[4]",
            pageno = 12,
            pageref = "12",
            chapter = "Chapter I",
            note = "Pencil annotation on page 12",
            datetime = "2026-11-16 09:15:00",
        },
        -- Normal page bookmark on page 20
        {
            page = "/body/DocFragment[3]/body/p[1]",
            pageno = 20,
            pageref = "20",
            note = "Remember this character",
            datetime = "2026-11-16 09:20:00",
        },
    }

    local mock_ds = {
        readSetting = function(_, key)
            if key == "stylus_annotations" then
                return {
                    {
                        pageno = 30,
                        chapter = "Chapter II",
                        datetime = "2026-11-16 09:30:00",
                        note = "Margin arrow & star",
                        strokes = {
                            { { 10, 10 }, { 50, 50 }, { 90, 10 } },
                        },
                    },
                }
            end
            return nil
        end,
    }

    local collected = Handwritten.collect(book_path, mock_ds, raw_annotations)
    T.check(#collected == 3, "collected 3 handwritten items (1 matched bm PNG + 1 vector stroke + 1 unmatched pencil subfolder PNG): got " .. #collected)

    local cleaned_hl = Export:cleanAnnotations(raw_annotations)
    T.check(#cleaned_hl == 1 and cleaned_hl[1].text == "A standard highlighted passage.",
        "cleanAnnotations keeps only the text highlight")

    local cleaned_hw = Export:cleanHandwritten(book_path, mock_ds, raw_annotations)
    T.check(#cleaned_hw == 3, "cleanHandwritten produces 3 normalized handwritten items")
    T.check(cleaned_hw[1].handwritten == true and cleaned_hw[1].page == "12"
            and cleaned_hw[1].drawing_ext == "png",
        "first handwritten item is page 12 PNG")
    T.check(cleaned_hw[2].handwritten == true and cleaned_hw[2].page == "30"
            and cleaned_hw[2].drawing_ext == "svg"
            and cleaned_hw[2].note == "Margin arrow & star",
        "second handwritten item is page 30 vector SVG with user note")
    T.check(cleaned_hw[3].handwritten == true and cleaned_hw[3].page == "45"
            and cleaned_hw[3].drawing_ext == "png",
        "third handwritten item is page 45 PNG from pencil/ subfolder")

    -- cleanBookmarks skips the pencil bookmark when skip_pencil_notes is true, keeping normal bookmarks
    local bms = Export:cleanBookmarks(raw_annotations, true)
    T.check(#bms == 1 and bms[1].text == "Remember this character",
        "cleanBookmarks drops the auto-generated pencil bookmark and keeps user page bookmarks")

    -- Combine highlights + handwritten and extract drawings into vault
    local all_anns = { cleaned_hl[1], cleaned_hw[1], cleaned_hw[2], cleaned_hw[3] }
    local mock_book = {
        title = "The Colour Notebook",
        author = "Kobo Writer",
        base = "Kobo Writer - The Colour Notebook",
        exported = "2026-11-16",
        count = #all_anns,
        annotations = all_anns,
        bookmarks = bms,
    }
    local written_files = Handwritten.ensureDrawings(mock_book, VAULT_DIR, "drawings")
    T.check(#written_files == 3, "ensureDrawings writes 3 files into vault/drawings")
    for __, wf in ipairs(written_files) do
        T.check(lfs.attributes(wf, "mode") == "file", "drawing file exists on disk: " .. wf)
    end
    T.check(all_anns[2].drawing == "drawings/Kobo Writer - The Colour Notebook - p12-1.png",
        "relative drawing path set on page 12 item")
    T.check(all_anns[3].drawing == "drawings/Kobo Writer - The Colour Notebook - p30-1.svg",
        "relative SVG drawing path set on page 30 item")

    -- Subfolder layout (e.g. author/Book.md) prefixes "../" to book-local drawing link while keeping vault_rel
    local subdir_book = {
        base = "Kobo Writer/Kobo Writer - The Colour Notebook",
        annotations = {
            {
                handwritten = true,
                drawing_id = "p12-1",
                drawing_ext = "png",
                drawing_source = sdr_dir .. "/pencil_p12.png",
            },
        },
    }
    Handwritten.ensureDrawings(subdir_book, VAULT_DIR, "drawings")
    T.check(subdir_book.annotations[1].drawing == "../drawings/Kobo Writer - The Colour Notebook - p12-1.png"
            and subdir_book.annotations[1].drawing_vault_rel == "drawings/Kobo Writer - The Colour Notebook - p12-1.png",
        "subfolder layout uses ../drawings/ for book note and drawings/ for root digest")

    -- Render Book Markdown (Standard Markdown image embed + block IDs + Keep my notes merge)
    local md = render.buildBookMd(mock_book, {
        markers = true,
        block_ids = true,
        notes_title = "My notes...",
    })
    T.check(T.contains(md, "![Handwritten note · p. 12](drawings/Kobo%20Writer%20-%20The%20Colour%20Notebook%20-%20p12-1.png) ^hl-"),
        "Book Markdown embeds standard Markdown image with URL-encoded path and block ID")
    T.check(T.contains(md, "![Handwritten note · p. 30](drawings/Kobo%20Writer%20-%20The%20Colour%20Notebook%20-%20p30-1.svg) ^hl-"),
        "Book Markdown embeds SVG stroke drawing")
    T.check(T.contains(md, "- **p. 12** · 16 Nov 2026 | 09:15 · ✍️ Handwritten note"),
        "Book Markdown metadata line includes stylus marker")
    T.check(T.contains(md, "**Note** — *Margin arrow & star*"),
        "Book Markdown includes user note attached to stylus drawing")

    -- Keep my notes preservation across re-exports
    local edited = md:gsub("# My notes%.%.%. <!%-%- tomedown:notes %-%->\n\n",
        "# My notes... <!-- tomedown:notes -->\nMy personal reflection on the sketch.\n\n", 1)
    local merged = merge.apply(edited, md, merge.fingerprints(merge.split(md)), {
        mode = "preserve",
        notes_title = "My notes...",
    })
    T.check(T.contains(merged, "My personal reflection on the sketch.")
            and T.contains(merged, "![Handwritten note · p. 12]"),
        "Keep my notes preserves user notes alongside handwritten embeds")

    -- Render Reading Digest Markdown
    local digest_md = render.buildDigestMd({
        {
            link = mock_book.base,
            title = mock_book.title,
            author = mock_book.author,
            annotations = mock_book.annotations,
        },
    }, {
        title = "Reading digest",
        exported = "2026-11-16",
    })
    T.check(T.contains(digest_md, "![Handwritten note · p. 12](drawings/Kobo%20Writer%20-%20The%20Colour%20Notebook%20-%20p12-1.png)")
            and T.contains(digest_md, "✍️ Handwritten note"),
        "Reading Digest embeds handwritten drawing and stylus badge")

    -- Render Plain Text (.txt)
    local txt = render.buildBookTxt(mock_book, {})
    T.check(T.contains(txt, "✍️ Handwritten note")
            and T.contains(txt, "NOTE: Margin arrow & star"),
        "Plain text export includes stylus marker and note")

    -- Folder migration (drawings -> attachments)
    local migrated = Handwritten.migrateFolder(VAULT_DIR, "drawings", "attachments")
    T.check(migrated == true
            and lfs.attributes(VAULT_DIR .. "/attachments", "mode") == "directory"
            and lfs.attributes(VAULT_DIR .. "/drawings", "mode") == nil,
        "migrateFolder moves drawings to attachments and removes old folder")

    -- Cloud upload cleanup
    local attach_files = {
        VAULT_DIR .. "/attachments/Kobo Writer - The Colour Notebook - p12-1.png",
        VAULT_DIR .. "/attachments/Kobo Writer - The Colour Notebook - p30-1.svg",
        VAULT_DIR .. "/attachments/Kobo Writer - The Colour Notebook - p45-1.png",
    }
    local deleted_count = Handwritten.deleteUploaded(attach_files, VAULT_DIR, "attachments")
    T.check(deleted_count == 3
            and lfs.attributes(attach_files[1], "mode") == nil,
        "deleteUploaded removes transferred drawing files from local buffer")

    -- uploaded_assets deduplication: unchanged SVG/PNG drawings already in cloud_base are linked without re-writing
    local md5 = require("ffi/sha2").md5
    local svg_preview = Handwritten.renderStrokesToSvg(
        all_anns[3].drawing_strokes,
        all_anns[3].drawing_width,
        all_anns[3].drawing_height)
    local f_png1 = assert(io.open(all_anns[2].drawing_source, "rb"))
    local b_png1 = f_png1:read("*a"); f_png1:close()
    local f_png3 = assert(io.open(all_anns[4].drawing_source, "rb"))
    local b_png3 = f_png3:read("*a"); f_png3:close()
    all_anns[2].drawing = nil
    all_anns[3].drawing = nil
    all_anns[4].drawing = nil
    local dedup_written = Handwritten.ensureDrawings(mock_book, VAULT_DIR, "attachments", {
        uploaded_assets = {
            ["attachments/Kobo Writer - The Colour Notebook - p12-1.png"] = md5(b_png1),
            ["attachments/Kobo Writer - The Colour Notebook - p30-1.svg"] = md5(svg_preview),
            ["attachments/Kobo Writer - The Colour Notebook - p45-1.png"] = md5(b_png3),
        },
    })
    T.check(#dedup_written == 0
            and all_anns[3].drawing == "attachments/Kobo Writer - The Colour Notebook - p30-1.svg"
            and lfs.attributes(attach_files[2], "mode") == nil,
        "ensureDrawings skips writing and uploading drawings whose MD5 matches uploaded_assets")
end

-- ---------------------------------------------------------------------------
-- 3. Settings helpers (getDrawingsFolder, setDrawingsFolder, getIncludeHandwritten)
-- ---------------------------------------------------------------------------
do
    store = {}
    T.check(shared.getDrawingsFolder() == "drawings", "default drawings folder is 'drawings'")
    shared.setDrawingsFolder("  /my_sketches/ ")
    T.check(shared.getDrawingsFolder() == "my_sketches", "custom drawings folder sanitized and saved")
    shared.setDrawingsFolder("  \\assets\\drawings/ ")
    T.check(shared.getDrawingsFolder() == "assets/drawings", "nested drawings folder with backslashes normalized to POSIX")
    shared.setDrawingsFolder("a/b/c/d/e")
    T.check(shared.getDrawingsFolder() == "a/b/c", "nested drawings folder capped at 3 levels")
    shared.setDrawingsFolder("../../assets/drawings")
    T.check(shared.getDrawingsFolder() == "assets/drawings", "parent traversal segments stripped safely")
    shared.setDrawingsFolder("drawings")
    T.check(store.tomedown.drawings_folder == nil, "setting default folder clears key to nil")

    -- Nested drawings migration edge cases: flat -> nested, parent -> child, child -> parent, nested -> flat (prunes empty parent)
    local function putFile(p, c)
        local fh = assert(io.open(p, "wb"))
        fh:write(c)
        fh:close()
    end
    local MIG_DIR = VAULT_DIR .. "_mig"
    T.rmrf(MIG_DIR)
    os.execute('mkdir -p "' .. MIG_DIR .. '/drawings"')
    putFile(MIG_DIR .. "/drawings/s1.svg", "<svg/>")
    putFile(MIG_DIR .. "/drawings/s2.jpeg", "JPEGDATA")
    T.check(Handwritten.migrateFolder(MIG_DIR, "drawings", "assets/drawings") == true
            and T.fileExists(MIG_DIR .. "/assets/drawings/s1.svg")
            and T.fileExists(MIG_DIR .. "/assets/drawings/s2.jpeg")
            and lfs.attributes(MIG_DIR .. "/drawings", "mode") == nil,
        "handwritten migrateFolder moves .svg and .jpeg from drawings -> assets/drawings")
    T.check(Handwritten.migrateFolder(MIG_DIR, "assets/drawings", "assets") == true
            and T.fileExists(MIG_DIR .. "/assets/s1.svg")
            and lfs.attributes(MIG_DIR .. "/assets/drawings", "mode") == nil,
        "handwritten migrateFolder moves child -> parent (assets/drawings -> assets) without deleting assets/")
    T.check(Handwritten.migrateFolder(MIG_DIR, "assets", "assets/drawings") == true
            and T.fileExists(MIG_DIR .. "/assets/drawings/s1.svg")
            and not T.fileExists(MIG_DIR .. "/assets/s1.svg"),
        "handwritten migrateFolder moves parent -> child (assets -> assets/drawings) and returns true")
    T.check(Handwritten.migrateFolder(MIG_DIR, "assets/drawings", "drawings") == true
            and T.fileExists(MIG_DIR .. "/drawings/s1.svg")
            and lfs.attributes(MIG_DIR .. "/assets", "mode") == nil,
        "handwritten migrateFolder nested -> flat prunes empty parent assets/")
    T.rmrf(MIG_DIR)

    T.check(shared.getIncludeHandwritten() == true, "include_handwritten is enabled by default")
    shared.setBookStyleOverride("/book.epub", "include_handwritten", false)
    T.check(shared.getIncludeHandwritten("/book.epub") == false
            and shared.getIncludeHandwritten("/other.epub") == true,
        "per-book include_handwritten override works independently")
    shared.clearBookStyleOverrides("/book.epub")
end

-- ---------------------------------------------------------------------------
-- 4. InkAway (`ink-away.koplugin`) support: PDF paging, shapes, alpha/RGB,
--    text ops, mutation digest, `.old` fallback, sandbox, EPUB rolling & notebooks
-- ---------------------------------------------------------------------------
do
    local INK_WORK = WORK .. "/inkaway"
    T.rmrf(INK_WORK)
    util.makePath(INK_WORK .. "/books")
    util.makePath(INK_WORK .. "/vault")

    -- 4a. PDF (`paging`) with ONLY InkAway annotations (no KOReader text highlights)
    local pdf_path = INK_WORK .. "/books/LinearAlgebra.pdf"
    local pdf_sdr = pdf_path .. ".sdr"
    util.makePath(pdf_sdr)

    local inkaway_pdf_v1 = [[return {
        ["version"]=1,
        ["items"]={
            {
                ["op"]={["kind"]="ink",["width"]=3,["alpha"]=255,["color"]={210,45,30,},["pts"]={0,0,40,12,85,5,},},
                ["a"]={["page"]=7,["x"]=120,["y"]=240,},
            },
            {
                ["op"]={["kind"]="ink",["width"]=14,["alpha"]=90,["color"]={255,220,0,},["pts"]={0,0,110,0,},},
                ["a"]={["page"]=7,["x"]=115,["y"]=255,},
            },
            {
                ["op"]={["kind"]="shape",["shape"]="rect",["fill"]=false,["width"]=2,["alpha"]=255,["color"]={30,90,200,},["pts"]={0,0,90,40,},},
                ["a"]={["page"]=7,["x"]=110,["y"]=230,},
            },
            {
                ["op"]={["kind"]="shape",["shape"]="line",["arrow"]="end",["width"]=2,["pts"]={0,0,50,30,},},
                ["a"]={["page"]=7,["x"]=210,["y"]=250,},
            },
            {
                ["op"]={["kind"]="erase",["width"]=20,["pts"]={0,0,30,30,},},
                ["a"]={["page"]=7,["x"]=600,["y"]=600,},
            },
            {
                ["op"]={["kind"]="ink",["hidden"]=true,["width"]=4,["pts"]={0,0,70,70,},},
                ["a"]={["page"]=7,["x"]=700,["y"]=700,},
            },
            {
                ["op"]={["kind"]="text",["x"]=0,["y"]=0,["paras"]={{["spans"]={{["t"]="Key theorem",},},},},},
                ["a"]={["page"]=7,["x"]=120,["y"]=280,},
            },
            {
                ["op"]={["kind"]="shape",["shape"]="ellipse",["fill"]=true,["width"]=2,["color"]={40,160,80,},["pts"]={0,0,24,24,},},
                ["a"]={["page"]=19,["x"]=60,["y"]=300,},
            },
        },
    }]]
    writeBytes(pdf_sdr .. "/inkaway.lua", inkaway_pdf_v1)

    local pdf_hw = Export:cleanHandwritten(pdf_path, nil, nil)
    T.check(#pdf_hw == 2,
        "4a: InkAway PDF collects 2 page annotations (p. 7 and p. 19): got " .. tostring(#pdf_hw))
    T.check(pdf_hw[1] and pdf_hw[1].page == "7" and pdf_hw[1].drawing_ext == "svg"
            and pdf_hw[1].note == "Key theorem",
        "4a: page 7 InkAway item has page '7', svg ext, and extracted text-box note")
    T.check(pdf_hw[2] and pdf_hw[2].page == "19" and pdf_hw[2].drawing_ext == "svg",
        "4a: page 19 InkAway item has page '19' and svg ext")

    local pdf_book = {
        title = "Linear Algebra",
        author = "Gilbert Strang",
        base = "Gilbert Strang - Linear Algebra",
        exported = "2026-11-26",
        count = #pdf_hw,
        annotations = pdf_hw,
        bookmarks = {},
    }
    local pdf_written = Handwritten.ensureDrawings(pdf_book, INK_WORK .. "/vault", "drawings")
    T.check(#pdf_written == 2, "4a: ensureDrawings writes 2 InkAway SVG files")

    local p7_svg = T.readFile(pdf_written[1] or "") or ""
    T.check(T.contains(p7_svg, "M 120 240 L 160 252 L 205 245"),
        "4a: page 7 freehand stroke translated by anchor (a.x, a.y)")
    T.check(T.contains(p7_svg, 'stroke="#d22d1e"'),
        "4a: InkAway {r,g,b} color converted to hex #d22d1e")
    T.check(T.contains(p7_svg, 'opacity="0.35"'),
        "4a: InkAway alpha=90 marker stroke rendered with SVG opacity")
    T.check(T.contains(p7_svg, "M 110 230 L 200 230 L 200 270 L 110 270 Z"),
        "4a: InkAway rect shape rendered as closed SVG path")
    T.check(not T.contains(p7_svg, "600") and not T.contains(p7_svg, "700"),
        "4a: erase and hidden ops excluded from SVG")

    local p19_svg = T.readFile(pdf_written[2] or "") or ""
    T.check(T.contains(p19_svg, 'fill="#28a050"') and T.contains(p19_svg, " Z\""),
        "4a: InkAway filled ellipse rendered as closed filled SVG path")

    -- 4b. Adding a new stroke on page 7 updates drawing_digest and overwrites SVG while keeping drawing_id stable
    local old_id = pdf_hw[1].drawing_id
    local old_digest = pdf_hw[1].drawing_digest
    local inkaway_pdf_v2 = inkaway_pdf_v1:gsub(
        '%["items"%]=%{',
        '["items"]={{["op"]={["kind"]="ink",["width"]=2,["pts"]={0,0,25,25,},},["a"]={["page"]=7,["x"]=140,["y"]=260,},},',
        1)
    writeBytes(pdf_sdr .. "/inkaway.lua", inkaway_pdf_v2)
    local pdf_hw_v2 = Export:cleanHandwritten(pdf_path, nil, nil)
    T.check(pdf_hw_v2[1].drawing_id == old_id
            and pdf_hw_v2[1].drawing_digest ~= nil
            and pdf_hw_v2[1].drawing_digest ~= old_digest,
        "4b: adding stroke on same PDF page preserves drawing_id (block ID stability) while changing drawing_digest")
    pdf_book.annotations = pdf_hw_v2
    Handwritten.ensureDrawings(pdf_book, INK_WORK .. "/vault", "drawings")
    local p7_svg_v2 = T.readFile(pdf_written[1] or "") or ""
    T.check(T.contains(p7_svg_v2, "M 140 260 L 165 285"),
        "4b: ensureDrawings updates existing SVG file on disk when strokes change")

    -- 4c. Sandbox safety, split-function (>65k constants) chunk format, and `.old` backup fallback
    local sec_book = INK_WORK .. "/books/Sandbox.pdf"
    local sec_sdr = sec_book .. ".sdr"
    util.makePath(sec_sdr)
    writeBytes(sec_sdr .. "/inkaway.lua", 'os.execute("touch ' .. INK_WORK .. '/pwned"); return { items = {} }')
    writeBytes(sec_sdr .. "/inkaway.lua.old",
        'return (function() local t={}; (function() t["version"]=1; t["items"]={{["op"]={["kind"]="ink",["width"]=2,["pts"]={0,0,10,10}},["a"]={["page"]=3,["x"]=5,["y"]=5}}}; end)(); return t end)()')
    local sec_hw = Export:cleanHandwritten(sec_book, nil, nil)
    T.check(lfs.attributes(INK_WORK .. "/pwned", "mode") == nil,
        "4c: sandbox blocks global access in tampered inkaway.lua")
    T.check(#sec_hw == 1 and sec_hw[1].page == "3",
        "4c: falls back to inkaway.lua.old and decodes InkAway split-function format")

    -- 4d. EPUB rolling anchors (xp0 + pinned pg) + linked `.inkaway` notebook (highlight note + chapter note)
    local epub_path = INK_WORK .. "/books/ReflowBook.epub"
    local epub_sdr = epub_path .. ".sdr"
    local nb_path = INK_WORK .. "/Book notes/ReflowBook.inkaway"
    util.makePath(epub_sdr)
    writeBytes(nb_path, [[return {
        ["v"]=2,["w"]=600,["h"]=800,
        ["pages"]={
            {
                ["title"]="Chapter I",
                ["book"]={["toc"]=1,},
                ["ops"]={
                    {["kind"]="ink",["width"]=2.5,["pts"]={10,20,60,40,},},
                },
            },
            {
                ["title"]="“Important quote”",
                ["book"]={["toc"]=1,["hl"]={["dt"]="2026-11-20 14:00:00",["pos0"]="/body/DocFragment[2]/body/p[3]/text().0",},},
                ["ops"]={
                    {["kind"]="ink",["width"]=3,["color"]={180,20,90,},["pts"]={15,15,45,35,80,15,},},
                },
            },
        },
    }]])
    writeBytes(epub_sdr .. "/inkaway.lua", string.format([[return {
        ["version"]=1,
        ["notes"]=%q,
        ["hl_notes"]={["2026-11-20 14:00:00"]="(Handwritten note)",},
        ["items"]={
            {
                ["op"]={["kind"]="ink",["width"]=2,["pts"]={0,0,30,10,},},
                ["a"]={["xp0"]="/body/DocFragment[2]/body/p[1]/text().0",["xp1"]="/body/DocFragment[2]/body/p[1]/text().5",["dx"]=12,["dy"]=-4,},
            },
            {
                ["op"]={["kind"]="ink",["width"]=2,["pts"]={0,0,20,8,},},
                ["a"]={["xp0"]="/body/DocFragment[2]/body/p[1]/text().0",["xp1"]="/body/DocFragment[2]/body/p[1]/text().5",["dx"]=50,["dy"]=-4,},
            },
            {
                ["op"]={["kind"]="ink",["width"]=2,["pts"]={0,0,40,40,},},
                ["a"]={["pg"]=22,["fx"]=0.25,["fy"]=0.5,},
            },
        },
    }]], nb_path))

    local epub_raw = {
        {
            drawer = "lighten",
            text = "Important quote",
            note = "(Handwritten note)",
            chapter = "Chapter I",
            page = "/body/DocFragment[2]/body/p[3]/text().0",
            pos0 = "/body/DocFragment[2]/body/p[3]/text().0",
            pos1 = "/body/DocFragment[2]/body/p[3]/text().15",
            pageno = 11,
            pageref = "11",
            datetime = "2026-11-20 14:00:00",
        },
    }
    local mock_doc = {
        getPageFromXPointer = function(_, xp)
            if xp:find("p%[1%]") then return 9 end
            if xp:find("p%[3%]") then return 11 end
            return nil
        end,
    }
    local epub_hw = Export:cleanHandwritten(epub_path, nil, epub_raw, mock_doc)
    T.check(#epub_hw == 4,
        "4d: EPUB collects 4 InkAway items (grouped xp0 margin note, pinned pg=22, chapter notebook page, highlight notebook page): got " .. tostring(#epub_hw))
    local by_page = {}
    local saw_chap_nb = false
    for __, h in ipairs(epub_hw) do
        if h.page then
            by_page[h.page] = h
        elseif h.chapter == "Chapter I" then
            saw_chap_nb = true
        end
    end
    T.check(saw_chap_nb, "4d: chapter notebook page extracted with Chapter I heading")
    T.check(by_page["9"] and #by_page["9"].drawing_strokes == 2,
        "4d: two strokes on same xp0 grouped into 1 SVG resolved via document:getPageFromXPointer to page 9")
    T.check(by_page["11"] and by_page["11"].chapter == "Chapter I",
        "4d: highlight handwritten note page matched to highlight p. 11 and Chapter I")
    T.check(by_page["22"] ~= nil,
        "4d: pinned reflowable page pg=22 extracted")

    -- 4e. Chapter resolution from Document TOC (PDF without text highlights),
    --     EPUB xpointer (sort_pos) precedence over shifted pageno, and
    --     Book notes chapter page sorting into its own chapter
    local mock_pdf_doc = {
        getToc = function()
            return {
                { page = 1,  depth = 1, title = "Preface" },
                { page = 5,  depth = 1, title = "1. Vector Spaces\13" },
                { page = 15, depth = 1, title = "2. Orthogonality" },
            }
        end,
    }
    local pdf_hw_toc = Export:cleanHandwritten(pdf_path, nil, nil, mock_pdf_doc)
    T.check(pdf_hw_toc[1] and pdf_hw_toc[1].chapter == "1. Vector Spaces"
            and pdf_hw_toc[2] and pdf_hw_toc[2].chapter == "2. Orthogonality",
        "4e: PDF without text highlights resolves chapter titles from document:getToc()")

    -- Test Confessions of Zeno scenario:
    -- Highlight in DocFragment[6] ("The Last Cigarette", p. 19),
    -- InkAway drawing in DocFragment[6]/p[145] (reflowed p. 21),
    -- Highlight in DocFragment[7] ("The Death of My Father", p. 21),
    -- plus Book notes chapter page for "The Death of My Father" (no pageno).
    local zeno_book = INK_WORK .. "/books/Zeno.epub"
    local zeno_sdr = zeno_book .. ".sdr"
    local zeno_nb = INK_WORK .. "/Book notes/Zeno.inkaway"
    util.makePath(zeno_sdr)
    writeBytes(zeno_nb, [[return {
        ["v"]=2,["w"]=1261,["h"]=688,
        ["pages"]={
            {
                ["id"]=1,
                ["title"]="The Death of My Father",
                ["book"]={["toc"]=7,},
                ["ops"]={
                    {["kind"]="ink",["width"]=4,["pts"]={10,10,50,50,},},
                    {["kind"]="text",["paras"]={{["spans"]={{["t"]="rtgfr",},},},},},
                },
            },
        },
    }]])
    writeBytes(zeno_sdr .. "/inkaway.lua", string.format([[return {
        ["version"]=1,
        ["notes"]=%q,
        ["items"]={
            {
                ["op"]={["kind"]="ink",["width"]=4,["pts"]={0,0,40,20,},},
                ["a"]={["xp0"]="/body/DocFragment[6]/body/section/p[145]/text().113",["xp1"]="/body/DocFragment[6]/body/section/p[145]/text().118",["dx"]=56,["dy"]=1,},
            },
        },
    }]], zeno_nb))
    local zeno_raw = {
        {
            drawer = "lighten",
            text = "I came back discouraged to the table.",
            chapter = "The Last Cigarette",
            page = "/body/DocFragment[6]/body/section/p[5]/text().0",
            pos0 = "/body/DocFragment[6]/body/section/p[5]/text().0",
            pos1 = "/body/DocFragment[6]/body/section/p[5]/text().37",
            pageno = 8,
            pageref = "8",
            datetime = "2026-11-26 00:08:47",
        },
        {
            drawer = "lighten",
            text = "For whoever it may interest let me explain.",
            chapter = "The Death of My Father",
            page = "/body/DocFragment[7]/body/section/p[2]/text()[1].0",
            pos0 = "/body/DocFragment[7]/body/section/p[2]/text()[1].0",
            pos1 = "/body/DocFragment[7]/body/section/p[2]/text()[2].200",
            pageno = 21,
            pageref = "21",
            datetime = "2026-11-26 00:09:18",
        },
    }
    local zeno_doc = {
        getPageFromXPointer = function(_, xp)
            if xp:find("DocFragment%[6%]") then return 21 end
            return nil
        end,
    }
    local zeno_anns = Export:cleanAnnotations(zeno_raw)
    local zeno_hw = Export:cleanHandwritten(zeno_book, nil, zeno_raw, zeno_doc)
    Export:assignHandwrittenChapters(zeno_hw, zeno_anns)
    T.check(zeno_hw[1].chapter == "The Last Cigarette"
            and zeno_hw[2].chapter == "The Death of My Father",
        "4e: DocFragment[6] drawing gets 'The Last Cigarette' via sort_pos despite pageno=21 tie with DocFragment[7]")
    for __, h in ipairs(zeno_hw) do
        zeno_anns[#zeno_anns + 1] = h
    end
    Export:sortAnnotations(zeno_anns)
    T.check(zeno_anns[1].chapter == "The Last Cigarette"
            and zeno_anns[2].chapter == "The Last Cigarette"
            and zeno_anns[3].chapter == "The Death of My Father"
            and zeno_anns[4].chapter == "The Death of My Father",
        "4e: Book notes chapter page sorts inside 'The Death of My Father' after 'The Last Cigarette' (no split chapters)")

    -- 4f. Regression: closed EPUB (unrendered CreDocument in DocumentRegistry)
    --     must NEVER call C++ getToc()/getPageFromXPointer() (SIGSEGV in libkoreader-cre.so+0x608aa),
    --     locked PDFs must not call getToc(), closed PDFs cache TOC once, and
    --     cached EPUB xpointer TOC resolves chapters after close even with zero highlights.
    writeBytes(zeno_book, "PK\3\4fake-epub")
    local cre_toc_called = false
    local cre_xp_called = false
    local locked_toc_called = false
    local locked_closed = false
    local pdf_open_count = 0
    local pdf_close_count = 0
    local closed_pdf = INK_WORK .. "/books/DraculaClosed.pdf"
    local closed_pdf_sdr = closed_pdf .. ".sdr"
    local locked_pdf = INK_WORK .. "/books/Locked.pdf"
    local locked_pdf_sdr = locked_pdf .. ".sdr"
    util.makePath(closed_pdf_sdr)
    util.makePath(locked_pdf_sdr)
    writeBytes(closed_pdf, "%PDF-1.4 fake")
    writeBytes(locked_pdf, "%PDF-1.4 locked")
    writeBytes(closed_pdf_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["op"]={["kind"]="ink",["width"]=3,["pts"]={0,0,10,10,},},["a"]={["pg"]=4,["fx"]=0,["fy"]=0,},},
            {["op"]={["kind"]="ink",["width"]=3,["pts"]={0,0,10,10,},},["a"]={["pg"]=7,["fx"]=0,["fy"]=0,},},
        },
    }]])
    writeBytes(locked_pdf_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["op"]={["kind"]="ink",["width"]=3,["pts"]={0,0,10,10,},},["a"]={["pg"]=2,["fx"]=0,["fy"]=0,},},
        },
    }]])

    local prev_dr = package.loaded["document/documentregistry"]
    package.loaded["document/documentregistry"] = {
        getProvider = function(_, path)
            if path:match("%.epub$") then
                return { loadDocument = function() end, info = { has_pages = false } }
            end
            return { info = { has_pages = true } }
        end,
        openDocument = function(_, path)
            if path:match("%.epub$") then
                return {
                    loadDocument = function() end,
                    been_rendered = false,
                    info = { has_pages = false },
                    getToc = function()
                        cre_toc_called = true
                        error("SIGSEGV in libkoreader-cre.so+0x608aa")
                    end,
                    close = function() end,
                }
            elseif path == locked_pdf then
                return {
                    is_locked = true,
                    info = { has_pages = true },
                    getToc = function()
                        locked_toc_called = true
                        return {}
                    end,
                    close = function()
                        locked_closed = true
                    end,
                }
            elseif path == closed_pdf then
                pdf_open_count = pdf_open_count + 1
                return {
                    is_locked = false,
                    info = { has_pages = true },
                    getToc = function()
                        return {
                            { page = 3, depth = 1, title = "Prefazione" },
                            { page = 6, depth = 1, title = "Capitolo I" },
                        }
                    end,
                    close = function()
                        pdf_close_count = pdf_close_count + 1
                    end,
                }
            end
            return nil
        end,
    }

    -- 4f.1: Closed EPUB on disk must not invoke getToc() on unloaded CreDocument
    local zeno_closed_hw = Export:cleanHandwritten(zeno_book, nil, zeno_raw, nil, nil)
    Export:assignHandwrittenChapters(zeno_closed_hw, Export:cleanAnnotations(zeno_raw))
    T.check(not cre_toc_called,
        "4f.1: closed EPUB on disk never calls getToc() on unloaded CreDocument")
    T.check(zeno_closed_hw[1].chapter == "The Last Cigarette"
            and zeno_closed_hw[2].chapter == "The Death of My Father",
        "4f.1: closed EPUB still resolves chapters from highlight DocFragments and Book notes")

    -- 4f.2: Unrendered live CreDocument passed directly must not invoke C++ getToc/getPageFromXPointer
    local unrendered_cre = {
        loadDocument = function() end,
        been_rendered = false,
        info = { has_pages = false },
        getToc = function() cre_toc_called = true; return {} end,
        getPageFromXPointer = function() cre_xp_called = true; return 5 end,
    }
    Export:cleanHandwritten(zeno_book, nil, zeno_raw, unrendered_cre, {
        fillToc = function() cre_toc_called = true end,
        getTocTitleByPage = function() cre_toc_called = true; return "Bad" end,
    })
    T.check(not cre_toc_called and not cre_xp_called,
        "4f.2: unrendered live CreDocument never triggers getToc, fillToc, or getPageFromXPointer")

    -- 4f.3: Password-locked PDF opened offscreen closes cleanly without calling getToc
    Export:cleanHandwritten(locked_pdf, nil, nil, nil, nil)
    T.check(not locked_toc_called and locked_closed,
        "4f.3: locked PDF opened via DocumentRegistry never calls getToc() and still closes")

    -- 4f.4: Closed PDF resolves chapters via DocumentRegistry once and caches TOC
    local drac1 = Export:cleanHandwritten(closed_pdf, nil, nil, nil, nil)
    local drac2 = Export:cleanHandwritten(closed_pdf, nil, nil, nil, nil)
    T.check(drac1[1].chapter == "Prefazione" and drac1[2].chapter == "Capitolo I"
            and drac2[1].chapter == "Prefazione" and drac2[2].chapter == "Capitolo I",
        "4f.4: closed PDF resolves Prefazione (p. 4) and Capitolo I (p. 7) without text highlights")
    T.check(pdf_open_count == 1 and pdf_close_count == 1,
        "4f.4: closed PDF TOC is cached after first lookup (open_count=" .. tostring(pdf_open_count) .. ")")

    -- 4f.5: Closed EPUB with zero text highlights resolves chapters after cacheBookToc on close
    local nohl_epub = INK_WORK .. "/books/NoHighlights.epub"
    local nohl_sdr = nohl_epub .. ".sdr"
    util.makePath(nohl_sdr)
    writeBytes(nohl_epub, "PK\3\4fake-epub-2")
    writeBytes(nohl_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["op"]={["kind"]="ink",["width"]=3,["pts"]={0,0,10,10,},},["a"]={["xp0"]="/body/DocFragment[6]/body/section/p[145]/text().113",["dx"]=10,["dy"]=0,},},
            {["op"]={["kind"]="ink",["width"]=3,["pts"]={0,0,10,10,},},["a"]={["xp0"]="/body/DocFragment[7]/body/section/p[3]/text().700",["dx"]=10,["dy"]=0,},},
        },
    }]])
    local rendered_cre = {
        loadDocument = function() end,
        been_rendered = true,
        info = { has_pages = false },
        getToc = function()
            return {
                { page = 8,  depth = 1, title = "The Last Cigarette",     xpointer = "/body/DocFragment[6]/body/h1[1]" },
                { page = 21, depth = 1, title = "The Death of My Father", xpointer = "/body/DocFragment[7]/body/h1[1]" },
            }
        end,
    }
    T.check(type(Handwritten.cacheBookToc) == "function",
        "4f.5: Handwritten.cacheBookToc exists for caching live TOC before close")
    if type(Handwritten.cacheBookToc) == "function" then
        Handwritten.cacheBookToc(nohl_epub, rendered_cre, nil)
    end
    local nohl_hw = Export:cleanHandwritten(nohl_epub, nil, {}, nil, nil)
    T.check(nohl_hw[1] and nohl_hw[1].chapter == "The Last Cigarette"
            and nohl_hw[2] and nohl_hw[2].chapter == "The Death of My Father"
            and not cre_toc_called,
        "4f.5: closed EPUB with zero highlights resolves chapters from cached xpointer TOC without opening CreDocument")

    package.loaded["document/documentregistry"] = prev_dr

    -- 4g. Unified InkAway EPUB annotation grouping (arrow + box + multi-word "This"),
    --     multi-word horizontal spacing, two-note vertical separation, stable IDs +
    --     stale SVG cleanup, and full InkAway op fidelity (highlighter, breaks, fill_color, fill, sym, continuation pages)
    local arrow_epub = INK_WORK .. "/books/ArrowThis.epub"
    local arrow_sdr = arrow_epub .. ".sdr"
    util.makePath(arrow_sdr)
    writeBytes(arrow_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["a"]={["dx"]=132,["dy"]=-1,["xp0"]="/body/DocFragment[7]/body/section/p[48]/text().421",["xp1"]="/body/DocFragment[7]/body/section/p[48]/text().426",},["op"]={["alpha"]=255,["color"]={0,0,0},["fill"]=false,["kind"]="shape",["pts"]={9.6,9.5,69.0,54.5},["shape"]="rect",["width"]=9,},},
            {["a"]={["dx"]=232,["dy"]=-25,["xp0"]="/body/DocFragment[7]/body/section/p[49]/text().28",["xp1"]="/body/DocFragment[7]/body/section/p[49]/text().38",},["op"]={["alpha"]=255,["arrow"]="end",["color"]={0,0,0},["fill"]=false,["head"]=39,["kind"]="shape",["pts"]={9.3,25.9,115.5,27.7},["shape"]="line",["width"]=9,},},
            {["a"]={["dx"]=387,["dy"]=-20,["xp0"]="/body/DocFragment[7]/body/section/p[49]/text().28",["xp1"]="/body/DocFragment[7]/body/section/p[49]/text().38",},["op"]={["alpha"]=255,["color"]={0,0,0},["kind"]="ink",["pts"]={9.1,9.2,18.0,25.0,27.1,42.5},["style"]="solid",["width"]=9,},},
            {["a"]={["dx"]=343,["dy"]=-5,["xp0"]="/body/DocFragment[7]/body/section/p[48]/text().421",["xp1"]="/body/DocFragment[7]/body/section/p[48]/text().426",},["op"]={["alpha"]=255,["color"]={0,0,0},["kind"]="ink",["pts"]={9.2,10.8,81.2,11.7},["style"]="solid",["width"]=9,},},
            {["a"]={["dx"]=427,["dy"]=2,["xp0"]="/body/DocFragment[7]/body/section/p[48]/text().421",["xp1"]="/body/DocFragment[7]/body/section/p[48]/text().426",},["op"]={["alpha"]=255,["color"]={0,0,0},["kind"]="ink",["pts"]={8.9,9.2,28.7,42.5},["style"]="solid",["width"]=9,},},
            {["a"]={["dy"]=-29,["mr"]=277,["xp0"]="/body/DocFragment[7]/body/section/p[49]/text().28",["xp1"]="/body/DocFragment[7]/body/section/p[49]/text().38",},["op"]={["alpha"]=255,["color"]={0,0,0},["kind"]="ink",["pts"]={29.8,9.2,22.6,40.7},["style"]="solid",["width"]=9,},},
        },
    }]])
    local arrow_doc = {
        loadDocument = function() return true end,
        been_rendered = true,
        info = { has_pages = false },
        getPageFromXPointer = function() return 57 end,
        gotoPage = function() end,
        getCurrentPage = function() return 1 end,
        getScreenWidth = function() return 1261 end,
        getScreenBoxesFromPositions = function(_, xp0)
            if xp0:find("p%[48%]") then
                return { { x = 109, y = 554, w = 49, h = 26 } }
            end
            return { { x = 326, y = 580, w = 98, h = 26 } }
        end,
    }
    local arrow_hw = Export:cleanHandwritten(arrow_epub, nil, {}, arrow_doc, nil)
    T.check(#arrow_hw == 1,
        "4g.1: rectangle + arrow + 'This' across p[48] & p[49] merge into 1 single annotation (got " .. tostring(#arrow_hw) .. ")")
    if arrow_hw[1] and arrow_hw[1].drawing_strokes then
        local st = arrow_hw[1].drawing_strokes
        -- rect (1) + arrow shaft & 2 barbs (3) + 4 letter strokes = 8 strokes
        T.check(#st == 8,
            "4g.1: unified annotation keeps all 8 vector strokes (rect, arrow shaft + 2 barbs, 'This' letters): got " .. tostring(#st))
        local rect_x = st[1].points[1].x
        local s_x = st[#st].points[1].x
        T.check(s_x > rect_x + 500,
            "4g.1: right-margin stroke 's' (mr=277 on W=1261) placed to the right of rectangle (s_x=" .. tostring(s_x) .. ", rect_x=" .. tostring(rect_x) .. ")")
    end
    local arrow_offline = Export:cleanHandwritten(arrow_epub, nil, {}, nil, nil)
    T.check(#arrow_offline == 1,
        "4g.1b: offline fallback also merges rectangle + arrow + 'This' across p[48]/p[49] into 1 single annotation (got " .. tostring(#arrow_offline) .. ")")

    -- 4g.2: Multi-word handwritten sentence across .16, .29, .39, .47 + h2 (dyb) merges into 1 annotation without piling letters at x=0
    local word_epub = INK_WORK .. "/books/MultiWord.epub"
    local word_sdr = word_epub .. ".sdr"
    util.makePath(word_sdr)
    writeBytes(word_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["a"]={["dx"]=27,["dy"]=-54,["xp0"]="/body/DocFragment[8]/body/section/p[1]/text().16",["xp1"]="/body/DocFragment[8]/body/section/p[1]/text().22",},["op"]={["kind"]="ink",["pts"]={9,31,45,9},["width"]=9,},},
            {["a"]={["dx"]=-28,["dy"]=-61,["xp0"]="/body/DocFragment[8]/body/section/p[1]/text().29",["xp1"]="/body/DocFragment[8]/body/section/p[1]/text().34",},["op"]={["kind"]="ink",["pts"]={8,22,40,35},["width"]=9,},},
            {["a"]={["dx"]=-1,["dy"]=-65,["xp0"]="/body/DocFragment[8]/body/section/p[1]/text().39",["xp1"]="/body/DocFragment[8]/body/section/p[1]/text().43",},["op"]={["kind"]="ink",["pts"]={18,9,9,28},["width"]=9,},},
            {["a"]={["dx"]=0,["dy"]=-63,["xp0"]="/body/DocFragment[8]/body/section/p[1]/text().47",["xp1"]="/body/DocFragment[8]/body/section/p[1]/text().57",},["op"]={["kind"]="ink",["pts"]={9,9,58,44},["width"]=9,},},
            {["a"]={["dx"]=85,["dyb"]=20,["xp0"]="/body/DocFragment[8]/body/section/h2/text().16",["xp1"]="/body/DocFragment[8]/body/section/h2/text().24",},["op"]={["kind"]="ink",["pts"]={9,9,78,44},["width"]=9,},},
        },
    }]])
    local word_offline = Export:cleanHandwritten(word_epub, nil, {}, nil, nil)
    T.check(#word_offline == 1,
        "4g.2: multi-word sentence across .16/.29/.39/.47 + adjacent h2 merges into 1 annotation offline (got " .. tostring(#word_offline) .. ")")
    if word_offline[1] and word_offline[1].drawing_strokes and #word_offline[1].drawing_strokes >= 4 then
        local x_first = word_offline[1].drawing_strokes[1].points[1].x
        local x_fourth = word_offline[1].drawing_strokes[4].points[1].x
        T.check(x_fourth > x_first + 150,
            "4g.2: offline char-offset estimator spaces .47 well to the right of .16 (x1=" .. tostring(x_first) .. ", x4=" .. tostring(x_fourth) .. ")")
    end

    -- 4g.3: Two distinct margin notes far apart vertically on same PDF page (y=60 vs y=900) stay 2 separate annotations
    local two_pdf = INK_WORK .. "/books/TwoNotes.pdf"
    local two_sdr = two_pdf .. ".sdr"
    util.makePath(two_sdr)
    writeBytes(two_sdr .. "/inkaway.lua", [[return {
        ["version"]=1,
        ["items"]={
            {["a"]={["page"]=5,["x"]=40,["y"]=60,},["op"]={["kind"]="ink",["pts"]={0,0,50,15},["width"]=3,},},
            {["a"]={["page"]=5,["x"]=40,["y"]=900,},["op"]={["kind"]="ink",["pts"]={0,0,50,15},["width"]=3,},},
        },
    }]])
    local two_hw = Export:cleanHandwritten(two_pdf, nil, {}, nil, nil)
    T.check(#two_hw == 2,
        "4g.3: two notes 840px apart vertically on same page stay 2 separate compact annotations (got " .. tostring(#two_hw) .. ")")

    -- 4g.4: Stable reflowable drawing_id across page-number changes & orphan SVG cleanup
    local hw_p19 = Export:cleanHandwritten(arrow_epub, nil, {}, {
        loadDocument = function() return true end,
        been_rendered = true,
        getPageFromXPointer = function() return 19 end,
    }, nil)
    local hw_p41 = Export:cleanHandwritten(arrow_epub, nil, {}, {
        loadDocument = function() return true end,
        been_rendered = true,
        getPageFromXPointer = function() return 41 end,
    }, nil)
    local hw_closed = Export:cleanHandwritten(arrow_epub, nil, {}, nil, nil)
    T.check(hw_p19[1] and hw_p41[1] and hw_closed[1]
            and hw_p19[1].drawing_id == hw_p41[1].drawing_id
            and hw_p19[1].drawing_id == hw_closed[1].drawing_id,
        "4g.4: EPUB drawing_id stays identical across p.19 -> p.41 -> closed (" ..
        tostring(hw_p19[1] and hw_p19[1].drawing_id) .. " vs " .. tostring(hw_closed[1] and hw_closed[1].drawing_id) .. ")")

    local vault_dir = INK_WORK .. "/vault"
    util.makePath(vault_dir .. "/drawings")
    writeBytes(vault_dir .. "/drawings/ArrowThis - p19-1.svg", "<svg/>")
    writeBytes(vault_dir .. "/drawings/ArrowThis - note-8.svg", "<svg/>")
    writeBytes(vault_dir .. "/drawings/ArrowThis - Sequel - p1-1.svg", "<svg/>")
    Handwritten.ensureDrawings({ base = "ArrowThis", annotations = hw_p41 }, vault_dir, "drawings")
    T.check(lfs.attributes(vault_dir .. "/drawings/ArrowThis - p19-1.svg", "mode") == nil
            and lfs.attributes(vault_dir .. "/drawings/ArrowThis - note-8.svg", "mode") == nil
            and lfs.attributes(vault_dir .. "/drawings/ArrowThis - Sequel - p1-1.svg", "mode") == "file",
        "4g.4b: ensureDrawings removes stale drawings of same book while preserving neighbouring book titles")

    -- 4g.5: Highlighter translucency, eraser breaks, shape fill_color, paint-bucket fill, symmetry, and Book notes continuation page
    local rich_pdf = INK_WORK .. "/books/RichOps.pdf"
    local rich_sdr = rich_pdf .. ".sdr"
    local rich_nb = INK_WORK .. "/Book notes/RichOps.inkaway"
    util.makePath(rich_sdr)
    writeBytes(rich_nb, [[return {
        ["v"]=2,["w"]=200,["h"]=100,
        ["pages"]={
            {
                ["title"]="Chapter One",
                ["book"]={["toc"]=1,},
                ["ops"]={
                    {["kind"]="ink",["style"]="solid",["sym"]="vert",["width"]=3,["pts"]={10,10,30,30,},},
                },
            },
            {
                ["ops"]={
                    {["kind"]="fill",["color"]={50,110,220},["alpha"]=255,["runs"]={10,20,15,10,21,15},},
                },
            },
        },
    }]])
    writeBytes(rich_sdr .. "/inkaway.lua", string.format([[return {
        ["version"]=1,
        ["notes"]=%q,
        ["items"]={
            {["a"]={["page"]=1,["x"]=0,["y"]=0,},["op"]={["kind"]="ink",["style"]="highlighter",["color"]={255,235,59},["alpha"]=255,["width"]=28,["pts"]={10,20,120,20},},},
            {["a"]={["page"]=1,["x"]=0,["y"]=40,},["op"]={["kind"]="ink",["style"]="solid",["color"]={0,0,0},["alpha"]=255,["width"]=4,["breaks"]={3},["pts"]={10,10,30,10,80,10,100,10},},},
            {["a"]={["page"]=1,["x"]=0,["y"]=80,},["op"]={["kind"]="shape",["shape"]="rect",["fill"]=false,["fill_color"]={255,236,128},["color"]={38,38,38},["alpha"]=255,["width"]=3,["pts"]={10,10,60,40},},},
        },
    }]], rich_nb))
    local rich_hw = Export:cleanHandwritten(rich_pdf, nil, {}, nil, nil)
    Handwritten.ensureDrawings({ base = "RichOps", annotations = rich_hw }, vault_dir, "drawings")
    local rich_by_id = {}
    for __, rh in ipairs(rich_hw) do
        rich_by_id[rh.drawing_id] = rh
    end
    local p1_item = rich_by_id["p1-1"]
    local nb1_item = rich_by_id["nb-1"]
    local nb2_item = rich_by_id["nb-2"]
    local page1_svg = T.readFile(vault_dir .. "/" .. tostring(p1_item and p1_item.drawing))
    T.check(page1_svg and page1_svg:find('opacity="0.42"', 1, true) ~= nil,
        "4g.5a: highlighter stroke with alpha=255 renders with translucent opacity=0.42")
    T.check(page1_svg and not page1_svg:find("L 30 50 L 80 50", 1, true)
            and page1_svg:find("M 80 50", 1, true) ~= nil,
        "4g.5b: eraser-cut stroke (breaks={3}) splits into separate subpaths without bridging erased gap")
    T.check(page1_svg and page1_svg:find('fill="#ffec80"', 1, true) ~= nil
            and page1_svg:find('stroke="#262626"', 1, true) ~= nil,
        "4g.5c: sticker/bucket-filled shape renders both fill_color interior and stroke outline")
    T.check(nb1_item and nb1_item.chapter == "Chapter One" and #nb1_item.drawing_strokes == 2,
        "4g.5d: sym='vert' notebook stroke emits original + mirrored stroke")
    T.check(nb2_item and nb2_item.chapter == "Chapter One" and #nb2_item.drawing_strokes >= 1,
        "4g.5e: untagged Book notes continuation page inherits 'Chapter One' and exports flood-fill runs")

    -- 4g.6: Text highlight and linked handwritten note at same page/time sort highlight FIRST, handwritten AFTER
    local paired = {
        {
            text = "Handwritten note",
            handwritten = true,
            sort_page = 27,
            sort_time = "2026-11-28 12:47:00",
        },
        {
            text = "He set the time of his visit at ten the following morning.",
            sort_page = 27,
            sort_time = "2026-11-28 12:47:00",
        },
    }
    Export:sortAnnotations(paired)
    T.check(not paired[1].handwritten and paired[2].handwritten,
        "4g.6: text highlight sorts before linked handwritten note on same page/time")

    -- 4g.7: Eraser op (kind="erase") inside Book notes removes prior strokes ("S") while keeping square and later strokes ("Hope")
    local erase_pdf = INK_WORK .. "/books/EraseNote.pdf"
    local erase_sdr = erase_pdf .. ".sdr"
    local erase_nb = INK_WORK .. "/Book notes/EraseNote.inkaway"
    util.makePath(erase_sdr)
    writeBytes(erase_nb, [[return {
        ["v"]=2,["w"]=400,["h"]=300,
        ["pages"]={
            {
                ["title"]="Chapter 1",
                ["book"]={["toc"]=1,},
                ["ops"]={
                    {["kind"]="shape",["shape"]="rect",["fill"]=false,["width"]=3,["pts"]={10,10,80,80},},
                    {["kind"]="ink",["style"]="solid",["width"]=4,["pts"]={120,20,100,40,120,60},},
                    {["kind"]="erase",["width"]=30,["pts"]={100,20,125,60},},
                    {["kind"]="ink",["style"]="solid",["width"]=4,["pts"]={110,15,110,65},},
                },
            },
        },
    }]])
    writeBytes(erase_sdr .. "/inkaway.lua", string.format([[return {
        ["version"]=1,
        ["notes"]=%q,
        ["items"]={},
    }]], erase_nb))
    local erase_hw = Export:cleanHandwritten(erase_pdf, nil, {}, nil, nil)
    T.check(#erase_hw == 1 and erase_hw[1].drawing_strokes and #erase_hw[1].drawing_strokes == 2,
        "4g.7: eraser removes erased 'S' stroke while keeping prior rect and subsequent 'Hope' stroke (got " ..
        tostring(erase_hw[1] and erase_hw[1].drawing_strokes and #erase_hw[1].drawing_strokes) .. ")")

    -- 4h. Portable InkAway path resolution and InkAway v4.7.0 Board export
    do
        local bd_root = INK_WORK .. "/board_test"
        local bd_lib = bd_root .. "/lib"
        local bd_books = bd_root .. "/books"
        local STORED_OUTSIDE = "/storage/emulated/0/elsewhere/Libro.inkaway"
        local DIGEST = "249920670e1b5714a684fa1270e921f82d13bcc488179ba27125ba7d8d4c80c1"

        local saved_lib_dir = store["inkaway_library_dir"]
        local saved_sha2_preload = package.preload["ffi/sha2"]
        local saved_sha2_loaded = package.loaded["ffi/sha2"]
        store["inkaway_library_dir"] = bd_lib
        package.loaded["ffi/sha2"] = nil
        package.preload["ffi/sha2"] = function()
            return { sha256 = function(s) return s == STORED_OUTSIDE and DIGEST or ("00"):rep(32) end }
        end

        local BOARD = [[return {["kind"]="board",["v"]=1,["md5"]="abc123",["title"]="Libro",
["board"]={["u"]=1,["next"]=20,["strings"]={
 {["id"]=30,["a"]=1,["b"]=2,["t"]="contraddice"},
 {["id"]=31,["a"]=2,["b"]=3}},["cam"]={["x"]=0,["y"]=0,["z"]=1}},
["items"]={
 {["id"]=1,["k"]="quote",["x"]=0,["y"]=0,["w"]=300,["h"]=200,["t"]="Passo duplicato",
  ["src"]={["md5"]="abc123",["pos0"]="/body/DocFragment[3]/body/p[2]/text().10",["page"]=12,["chapter"]="Capitolo 3",["hl"]={["dt"]="2026-01-01 10:00:00"}}},
 {["id"]=2,["k"]="quote",["x"]=400,["y"]=0,["w"]=300,["h"]=200,["t"]="Un passo nuovo\ncon due righe",
  ["src"]={["md5"]="abc123",["pos0"]="/body/DocFragment[5]/body/p[1]/text().0",["page"]=30,["chapter"]="Capitolo 5"},
  ["ops"]={{["kind"]="ink",["color"]={0,0,0},["width"]=2.5,["pts"]={10,10,50,50,90,20}},
           {["kind"]="text",["paras"]={{["spans"]={{["t"]="mia glossa"}}}}}}},
 {["id"]=3,["k"]="note",["x"]=0,["y"]=300,["w"]=200,["h"]=150,["t"]="idea sciolta"},
 {["id"]=4,["k"]="title",["x"]=0,["y"]=600,["t"]="Tema: tempo"},
 {["id"]=5,["k"]="quote",["x"]=800,["y"]=0,["w"]=300,["h"]=200,["t"]="Passo di un altro libro",
  ["src"]={["md5"]="zzz999",["pos0"]="/body/DocFragment[1]/body/p[1]/text().0",["page"]=1}},
 {["id"]=6,["k"]="ink",["x"]=100,["y"]=700,["ops"]={{["kind"]="ink",["color"]={0,0,0},["width"]=3,["pts"]={0,0,30,30,60,0}}}},
 {["id"]=7,["k"]="image",["x"]=0,["y"]=900,["w"]=100,["h"]=100,["path"]="/mnt/us/x.png"},
}}]]

        local RAW = { { datetime = "2026-01-01 10:00:00", drawer = "lighten", text = "Passo duplicato",
            pos0 = "/body/DocFragment[3]/body/p[2]/text().10", pos1 = "/body/DocFragment[3]/body/p[2]/text().40" } }
        local DS = { readSetting = function(_, k) if k == "partial_md5_checksum" then return "abc123" end end }

        local bd_book_n = 0
        local function collectBoardWith(stored)
            bd_book_n = bd_book_n + 1
            local book = bd_books .. "/Libro" .. bd_book_n .. ".epub"
            writeBytes(book, "x")
            writeBytes(book .. ".sdr/inkaway.lua",
                'return {["items"]={},["board"]="' .. stored .. '"}\n')
            return Handwritten.collect(book, DS, RAW, nil, nil), book
        end
        local function byId(entries)
            local m = {}
            for __, e in ipairs(entries) do m[e.drawing_id] = e end
            return m
        end

        util.makePath(bd_lib .. "/Boards")
        util.makePath(bd_books)

        writeBytes(bd_lib .. "/Boards/Libro.inkaway", BOARD)
        local e_tail = byId(collectBoardWith("/mnt/us/koreader/ink away/Boards/Libro.inkaway"))
        T.check(e_tail["board-q2"] ~= nil, "4h.1: portable board found by its tail under library root")

        writeBytes(bd_lib .. "/Boards/Real.inkaway", BOARD)
        local e_real = byId(collectBoardWith(bd_lib .. "/Boards/Real.inkaway"))
        T.check(e_real["board-q2"] ~= nil, "4h.2: existing board path used as-is")

        os.remove(bd_lib .. "/Boards/Libro.inkaway")
        writeBytes(bd_lib .. "/.attachments/" .. DIGEST:sub(1, 20) .. "/Libro.inkaway", BOARD)
        local e_att = byId(collectBoardWith(STORED_OUTSIDE))
        T.check(e_att["board-q2"] ~= nil, "4h.3: portable board found in .attachments/<sha256>/<name>")

        T.check(#collectBoardWith("/nowhere/Missing.inkaway") == 0,
            "4h.4: missing board yields no entries and no error")

        writeBytes(bd_lib .. "/OnlyHere.inkaway", BOARD)
        T.check(#collectBoardWith("/x/y/z/Other.inkaway") == 0,
            "4h.5: bare file name alone is not matched under root")

        writeBytes(bd_lib .. "/Boards/Libro.inkaway", BOARD)
        local STORED = "/mnt/us/koreader/ink away/Boards/Libro.inkaway"
        local entries, last_book = collectBoardWith(STORED)
        local e = byId(entries)

        local q = e["board-q2"]
        T.check(q and q.quote == "Un passo nuovo\ncon due righe"
            and q.pageno == 30 and q.chapter == "Capitolo 5"
            and q.pos0 == "/body/DocFragment[5]/body/p[1]/text().0",
            "4h.6: new board passage exports quote, page, chapter, and pos0")
        T.check(q and q.note == "mia glossa"
            and type(q.board_ties) == "table" and #q.board_ties == 1
            and q.board_ties[1].from == 2 and q.board_ties[1].to == 3
            and q.board_ties[1].to_text == "idea sciolta"
            and q.note:find("\226\128\148", 1, true) == nil,
            "4h.7: board passage note preserves typed text and owns only its structured tie (2->3)")

        local d = e["board-2"]
        T.check(d and d.drawing_strokes and #d.drawing_strokes == 1 and d.quote == nil and d.pageno == 30,
            "4h.8: ink drawn on board passage emits its own drawing entry")

        T.check(e["board-q1"] == nil
            and e["board-1"] and e["board-1"].quote == nil
            and type(e["board-1"].board_ties) == "table" and #e["board-1"].board_ties == 1
            and e["board-1"].board_ties[1].to == 2
            and e["board-1"].board_ties[1].to_text == "Un passo nuovo con due righe"
            and e["board-1"].board_ties[1].label == "contraddice",
            "4h.9: duplicate highlight passage is not repeated while owning its tie (1->2)")

        local has_other_book = false
        for __, x in ipairs(entries) do
            if (x.quote and x.quote:find("altro libro", 1, true))
                    or (x.note and x.note:find("altro libro", 1, true)) then
                has_other_book = true
            end
        end
        T.check(not has_other_book, "4h.10: passage from another book (md5 mismatch) is excluded")

        T.check(e["board-3"] and e["board-3"].note:find("idea sciolta", 1, true) ~= nil
            and e["board-4"] and e["board-4"].note == "Tema: tempo"
            and e["board-ink"] and #e["board-ink"].drawing_strokes == 1,
            "4h.11: sticky notes and titles become notes, loose ink becomes one drawing")

        T.check(#entries == 6, "4h.12: board images are skipped and exact entry count is 6")

        local saved_ds_read = DS.readSetting
        DS.readSetting = function() return nil end
        local e_nomd5 = byId(collectBoardWith(STORED))
        DS.readSetting = saved_ds_read
        T.check(e_nomd5["board-q5"] ~= nil, "4h.13: without book md5 checksum, passages are kept")

        -- End-to-end check through Export:cleanHandwritten
        local cleaned = byId(Export:cleanHandwritten(last_book, DS, RAW, nil, nil))
        T.check(cleaned["board-q2"]
            and cleaned["board-q2"].text == "Un passo nuovo\ncon due righe"
            and cleaned["board-q2"].handwritten == false,
            "4h.14: cleanHandwritten exports board quote as text with handwritten=false")
        T.check(cleaned["board-2"] and cleaned["board-2"].handwritten == true,
            "4h.15: cleanHandwritten keeps board card ink drawing as handwritten=true")

        -- EPUB board card without src.page resolves pageno from document:getPageFromXPointer or raw highlight
        local epub_bd_book = bd_books .. "/EpubPage.epub"
        writeBytes(epub_bd_book, "x")
        writeBytes(bd_lib .. "/Boards/EpubPage.inkaway", [[return {["kind"]="board",["v"]=1,["md5"]="abc123",["items"]={
            {["id"]=1,["k"]="quote",["x"]=0,["y"]=0,["w"]=300,["h"]=200,["t"]="From highlight",
             ["src"]={["md5"]="abc123",["pos0"]="/body/DocFragment[2]/body/p[1]/text().0",["hl"]={["dt"]="2026-01-02 10:00:00"}},
             ["ops"]={{["kind"]="text",["paras"]={{["spans"]={{["t"]="hl note"}}}}}}},
            {["id"]=2,["k"]="quote",["x"]=0,["y"]=300,["w"]=300,["h"]=200,["t"]="From open doc",
             ["src"]={["md5"]="abc123",["pos0"]="/body/DocFragment[4]/body/p[3]/text().5"}},
        }}]])
        writeBytes(epub_bd_book .. ".sdr/inkaway.lua",
            'return {["items"]={},["board"]="' .. bd_lib .. '/Boards/EpubPage.inkaway"}\n')
        local epub_raw = { { datetime = "2026-01-02 10:00:00", drawer = "lighten", pageno = 14,
            chapter = "Ch 2", pos0 = "/body/DocFragment[2]/body/p[1]/text().0" } }
        local fake_doc = {
            been_rendered = true,
            getPageFromXPointer = function(_, xp)
                if xp == "/body/DocFragment[4]/body/p[3]/text().5" then return 27 end
                return nil
            end,
        }
        local epub_bd_res = byId(Handwritten.collect(epub_bd_book, DS, epub_raw, fake_doc, nil))
        T.check(epub_bd_res["board-1"] and epub_bd_res["board-1"].pageno == 14 and epub_bd_res["board-1"].chapter == "Ch 2",
            "4h.16a: board card without src.page inherits pageno and chapter from matching raw highlight")
        T.check(epub_bd_res["board-q2"] and epub_bd_res["board-q2"].pageno == 27,
            "4h.16b: board card without src.page resolves pageno via document:getPageFromXPointer")

        T.check(e["board-3"] and e["board-3"].chapter == "Capitolo 5" and e["board-3"].pageno == 30,
            "4h.17a: sticky note tied to a single-chapter quote inherits its chapter and page")
        T.check(cleaned["board-3"] and cleaned["board-3"].text == "📌 idea sciolta"
            and cleaned["board-3"].note == nil
            and cleaned["board-3"].handwritten == false,
            "4h.17b: cleanHandwritten renders text-only sticky note with pin, no duplicate tie, handwritten=false")
        T.check(cleaned["board-1"] and cleaned["board-1"].merge_hl_dt == "2026-01-01 10:00:00"
            and cleaned["board-1"].note == "↔ “Un passo nuovo con due righe”: contraddice",
            "4h.17c: duplicate highlight board tie carries merge_hl_dt and curly quotes")

        -- 4h.18-4h.22: Handwritten.loadBoard normalization & edge cases
        local lb = Handwritten.loadBoard(bd_lib .. "/Boards/Libro.inkaway")
        T.check(lb and lb.version == 1 and lb.md5 == "abc123" and lb.title == "Libro"
            and #lb.items == 7 and #lb.strings == 2 and #lb.warnings == 0,
            "4h.18: loadBoard normalizes fixture counts, version, md5, and title")

        local unk_path = bd_lib .. "/Boards/UnkVer.inkaway"
        writeBytes(unk_path, [[return {["kind"]="board",["v"]=99,["md5"]="abc123",["items"]={
            {["id"]=1,["k"]="note",["t"]="still works"}}}]])
        local lb_unk = Handwritten.loadBoard(unk_path)
        T.check(lb_unk and lb_unk.version == 99 and #lb_unk.items == 1 and #lb_unk.warnings == 1,
            "4h.19: unknown board version exports best effort with a warning")

        local dup_path = bd_lib .. "/Boards/DupId.inkaway"
        writeBytes(dup_path, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",["items"]={
            {["id"]=1,["k"]="note",["t"]="first wins"},
            {["id"]=1,["k"]="note",["t"]="second dropped"}}}]])
        local lb_dup = Handwritten.loadBoard(dup_path)
        T.check(lb_dup and #lb_dup.items == 1 and lb_dup.items[1].text == "first wins" and #lb_dup.warnings == 1,
            "4h.20: duplicate item id keeps first item and records warning")

        local str_path = bd_lib .. "/Boards/LoopDup.inkaway"
        writeBytes(str_path, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",
            ["board"]={["strings"]={
                {["a"]=1,["b"]=1,["t"]="self"},
                {["a"]=1,["b"]=2,["t"]="same"},
                {["a"]=2,["b"]=1,["t"]="same"},
                {["a"]=1,["b"]=999,["t"]="missing"}}},
            ["items"]={
                {["id"]=1,["k"]="note",["t"]="one"},
                {["id"]=2,["k"]="note",["t"]="two"}}}]])
        local lb_str = Handwritten.loadBoard(str_path)
        T.check(lb_str and #lb_str.strings == 1 and lb_str.strings[1].label == "same",
            "4h.21: self-loop, missing endpoint, and unordered duplicate string are dropped/collapsed")

        local bad_path = bd_lib .. "/Boards/NotBoard.inkaway"
        writeBytes(bad_path, 'return {["kind"]="notebook",["items"]={}}')
        local lb_nil1, lb_err1 = Handwritten.loadBoard(nil)
        local lb_nil2, lb_err2 = Handwritten.loadBoard(bad_path)
        T.check(lb_nil1 == nil and lb_err1 ~= nil and lb_nil2 == nil and lb_err2 == "not a board",
            "4h.22: nil path and non-board file return nil with error")

        -- 4h.23-4h.25: structured ties (arrow text, no cross-book leak, exact count)
        local arrow_path = bd_lib .. "/Boards/Arrow.inkaway"
        writeBytes(arrow_path, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",
            ["board"]={["strings"]={{["a"]=1,["b"]=2,["t"]="leak"}}},
            ["items"]={
                {["id"]=1,["k"]="note",["t"]="↔ not a tie"},
                {["id"]=2,["k"]="quote",["t"]="secret other book",["src"]={["md5"]="other999"}}}}]])
        local arrow_entries, arrow_book = collectBoardWith(arrow_path)
        local arrow_clean = byId(Export:cleanHandwritten(arrow_book, DS, {}, nil, nil))
        T.check(arrow_clean["board-1"] and arrow_clean["board-1"].text == "📌 ↔ not a tie"
            and arrow_clean["board-1"].note == nil,
            "4h.23: sticky note starting with ↔ stays body text and is not misparsed")
        local leaked = false
        for __, x in ipairs(arrow_entries) do
            if x.board_ties then
                for ___, t in ipairs(x.board_ties) do
                    if t.to_text and t.to_text:find("secret other book", 1, true) then leaked = true end
                end
            end
        end
        T.check(not leaked, "4h.24: tie to another book card does not leak its text")

        local total_ties = 0
        for __, x in ipairs(entries) do
            total_ties = total_ties + (x.board_ties and #x.board_ties or 0)
        end
        local arrow_lines = 0
        for __, x in pairs(cleaned) do
            if x.note then
                for line in (x.note .. "\n"):gmatch("(.-)\n") do
                    if line:match("^↔") then arrow_lines = arrow_lines + 1 end
                end
            end
        end
        T.check(total_ties == 2 and arrow_lines == 2,
            "4h.25: each valid connection appears exactly once across all entries")

        -- 4h.26-4h.27: multi-book board free items ownership
        local DS_OTHER = { readSetting = function(_, k) if k == "partial_md5_checksum" then return "zzz999" end end }
        local other_book = bd_books .. "/OtherBook.epub"
        writeBytes(other_book, "x")
        writeBytes(other_book .. ".sdr/inkaway.lua",
            'return {["items"]={},["board"]="' .. STORED .. '"}\n')
        local e_other = byId(Handwritten.collect(other_book, DS_OTHER, {}, nil, nil))
        T.check(e_other["board-q5"] ~= nil and e_other["board-3"] == nil
            and e_other["board-4"] == nil and e_other["board-ink"] == nil,
            "4h.26: non-owning book gets only its passages, not sticky notes/titles/loose ink")

        local nomd5_bd = bd_lib .. "/Boards/NoMd5.inkaway"
        writeBytes(nomd5_bd, [[return {["kind"]="board",["v"]=1,["items"]={
            {["id"]=1,["k"]="note",["t"]="free note"}}}]])
        local e_bd_nomd5 = byId(collectBoardWith(nomd5_bd))
        T.check(e_bd_nomd5["board-1"] ~= nil,
            "4h.27: board without md5 keeps free items in linking book")

        -- 4h.28: empty sticky/title fallback labels
        local empty_lbl_bd = bd_lib .. "/Boards/EmptyLbl.inkaway"
        writeBytes(empty_lbl_bd, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",
            ["board"]={["strings"]={{["a"]=1,["b"]=2}}},
            ["items"]={
                {["id"]=1,["k"]="title",["t"]=""},
                {["id"]=2,["k"]="note",["t"]=""}}}]])
        local ___, empty_lbl_book = collectBoardWith(empty_lbl_bd)
        local empty_lbl_clean = byId(Export:cleanHandwritten(empty_lbl_book, DS, {}, nil, nil))
        T.check(empty_lbl_clean["board-1"] and empty_lbl_clean["board-1"].text == "📌 Title"
            and empty_lbl_clean["board-1"].note == "↔ “Sticky note”",
            "4h.28: empty title and sticky note fall back to translated kind labels")

        -- 4h.50-4h.52: empty board, single card, malformed fields
        local empty_bd = bd_lib .. "/Boards/Empty.inkaway"
        writeBytes(empty_bd, 'return {["kind"]="board",["v"]=1,["md5"]="abc123",["items"]={}}')
        T.check(#collectBoardWith(empty_bd) == 0, "4h.50: empty board yields 0 entries and no error")

        local single_bd = bd_lib .. "/Boards/Single.inkaway"
        writeBytes(single_bd, 'return {["kind"]="board",["v"]=1,["md5"]="abc123",["items"]={{["id"]=1,["k"]="title",["t"]="Solo"}}}')
        local e_single = collectBoardWith(single_bd)
        T.check(#e_single == 1 and e_single[1].note == "Solo", "4h.51: single-card board exports cleanly")

        local mal_bd = bd_lib .. "/Boards/Malformed.inkaway"
        writeBytes(mal_bd, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",["items"]={
            {["id"]={},["k"]="note",["t"]="bad id"},
            {["id"]=1,["k"]="note",["t"]="good",["ops"]="not a table"}}}]])
        local e_mal = collectBoardWith(mal_bd)
        T.check(#e_mal == 1 and e_mal[1].note == "good", "4h.52: malformed id/ops do not crash and rest exports")

        -- 4h.53: unmatched merge_hl_* entry does not become Handwritten note (B3)
        T.check(cleaned["board-1"] and cleaned["board-1"].handwritten == false
            and cleaned["board-1"].text == "Passo duplicato",
            "4h.53: unmatched merge_hl entry keeps passage text and handwritten=false")

        -- 4h.54: inkaway cache invalidated when raw highlights change (B4)
        local cache_book = bd_books .. "/CacheTest.epub"
        writeBytes(cache_book, "x")
        writeBytes(cache_book .. ".sdr/inkaway.lua",
            'return {["items"]={},["board"]="' .. STORED .. '"}\n')
        local c1 = byId(Handwritten.collect(cache_book, DS, {}, nil, nil))
        local c2 = byId(Handwritten.collect(cache_book, DS, RAW, nil, nil))
        T.check(c1["board-q1"] ~= nil and c2["board-q1"] == nil and c2["board-1"] ~= nil,
            "4h.54: inkaway cache invalidates when raw highlights change")

        -- 4h.29-4h.34: # 📌 Board section (PR 2), inline toggle, digest stability, preserve idempotence
        local BookList = require("ui/widget/booklist")
        local saved_board_export = shared.getBoardExport()
        shared.setBoardExport("section")
        local sec_book_path = bd_books .. "/SectionBook.epub"
        writeBytes(sec_book_path, "x")
        writeBytes(sec_book_path .. ".sdr/inkaway.lua",
            'return {["items"]={},["board"]="' .. STORED .. '"}\n')
        BookList.registry[sec_book_path] = {
            partial_md5_checksum = "abc123",
            doc_props = { display_title = "Section Book", authors = "Tester" },
            annotations = {
                { datetime = "2026-01-01 10:00:00", drawer = "lighten", text = "Passo duplicato",
                  pageno = 12, chapter = "Capitolo 3",
                  pos0 = "/body/DocFragment[3]/body/p[2]/text().10",
                  pos1 = "/body/DocFragment[3]/body/p[2]/text().40" },
            },
        }

        local sec_vault = bd_root .. "/sec_vault"
        util.makePath(sec_vault)
        local built_sec = Export:buildBook(sec_book_path)
        T.check(built_sec and built_sec.board
            and built_sec.board.title == "Libro"
            and #built_sec.annotations == 1 and built_sec.annotations[1].note == nil
            and #built_sec.board.cards == 5
            and #built_sec.board.sketches == 1
            and built_sec.board.images == 1,
            "4h.29a: buildBook puts all board items in book.board and keeps chapter highlights clean")

        local written_sec = Handwritten.ensureDrawings(built_sec, sec_vault, "drawings")
        T.check(#written_sec >= 2 and built_sec.board.sketches[1].drawing ~= nil,
            "4h.29b: ensureDrawings writes board-ink SVG and sets sketch.drawing")

        built_sec.bookmarks = { { text = "A bookmark", page = "5", date = "2026-01-01" } }
        local md_sec = render.buildBookMd(built_sec, {
            markers = true,
            notes_title = "Notes",
            block_ids = true,
            no_chapter_label = "No chapter",
        })
        local pos_bm = md_sec:find("# Page bookmarks", 1, true)
        local pos_bd = md_sec:find("# 📌 Board: Libro", 1, true)
        local pos_end = md_sec:find("<!-- tomedown:end", 1, true)
        local bd_chunk = pos_bd and pos_end and md_sec:sub(pos_bd, pos_end) or ""
        local chap_chunk = pos_bd and md_sec:sub(1, pos_bd - 1) or ""
        local expected_hid = render.blockId("2026-01-01 10:00:00")
        T.check(pos_bm and pos_bd and pos_end and pos_bm < pos_bd and pos_bd < pos_end
            and chap_chunk:find("↔", 1, true) == nil
            and bd_chunk:find("> Passo duplicato", 1, true) ~= nil
            and bd_chunk:find("[[#^" .. expected_hid .. "]]", 1, true) ~= nil
            and bd_chunk:find("↔ “Un passo nuovo con due righe”: contraddice", 1, true) ~= nil
            and bd_chunk:find("> Un passo nuovo", 1, true) ~= nil
            and bd_chunk:find("- mia glossa", 1, true) ~= nil
            and bd_chunk:find("**Tema: tempo**", 1, true) ~= nil
            and bd_chunk:find("- 📌 idea sciolta", 1, true) ~= nil
            and bd_chunk:find("board%-ink%.svg") ~= nil
            and bd_chunk:find("> %[!note%] 1 image card not exported") ~= nil
            and md_sec:find("No chapter", 1, true) == nil,
            "4h.29c: # 📌 Board renders full board (passages, links, ties, notes, titles, sketches) inside markers")

        local md_empty_bd = render.buildBookMd({
            title = "NoBoard", author = "A", count = 0, annotations = {}, bookmarks = {},
            board = { title = "Empty", cards = {}, sketches = {}, images = 0 },
        }, { markers = true, notes_title = "Notes" })
        T.check(md_empty_bd:find("# 📌 Board", 1, true) == nil,
            "4h.30: empty board produces no # 📌 Board section")

        shared.setBoardExport("inline")
        Export.book_cache = nil
        local built_inline = Export:buildBook(sec_book_path)
        T.check(built_inline and built_inline.board == nil and #built_inline.annotations >= 4,
            "4h.31: board_export=inline keeps board items inline with no book.board section")
        shared.setBoardExport("section")
        Export.book_cache = nil

        local md_sec2 = render.buildBookMd(built_sec, {
            markers = true,
            notes_title = "Notes",
            block_ids = true,
            no_chapter_label = "No chapter",
        })
        local dig1 = md_sec:match("<!%-%- tomedown:begin body hash=([0-9a-f]+)")
        local dig2 = md_sec2:match("<!%-%- tomedown:begin body hash=([0-9a-f]+)")
        T.check(dig1 ~= nil and dig1 == dig2,
            "4h.32: body digest is stable across identical exports with # 📌 Board")

        -- 4h.33: idempotence with preserve on (manual edit in user zone survives, no duplicates)
        local user_edited = md_sec:gsub("(## Notes <!%-%- tomedown:notes %-%->\n)", "%1\nMy personal reflection.\n", 1)
        local merged1 = merge.apply(user_edited, md_sec2, nil, { mode = "preserve", notes_title = "Notes" })
        local merged2 = merge.apply(merged1, md_sec2, nil, { mode = "preserve", notes_title = "Notes" })
        local function countSub(s, pat)
            local n = 0
            for __ in s:gmatch(pat) do n = n + 1 end
            return n
        end
        T.check(merged2:find("My personal reflection.", 1, true) ~= nil
            and countSub(merged2, "📌") == countSub(md_sec, "📌")
            and countSub(merged2, "↔") == countSub(md_sec, "↔")
            and merged1 == merged2,
            "4h.33: preserve re-export keeps user zone intact with zero duplicate 📌 or ↔")

        -- 4h.34: preserve on/off/on/off/on cycles (deleted user note does not return)
        local md_plain = render.buildBookMd(built_sec, {
            markers = false,
            block_ids = true,
            no_chapter_label = "No chapter",
        })
        -- on -> user deletes their reflection -> re-export on -> off -> on
        local user_deleted = merged2:gsub("My personal reflection%.\n", "", 1)
        local m_on1 = merge.apply(user_deleted, md_sec2, nil, { mode = "preserve", notes_title = "Notes" })
        local m_off = merge.apply(m_on1, md_plain, nil, { mode = "overwrite", notes_title = "Notes" })
        -- restoring parked zoned file (m_on1) when preserve turns back on
        local m_on2 = merge.apply(m_on1, md_sec2, nil, { mode = "preserve", notes_title = "Notes" })
        T.check(m_on1:find("My personal reflection.", 1, true) == nil
            and m_off:find("<!-- tomedown:begin", 1, true) == nil
            and m_off:find("# 📌 Board: Libro", 1, true) ~= nil
            and m_on2:find("My personal reflection.", 1, true) == nil
            and m_on2:find("# 📌 Board: Libro", 1, true) ~= nil,
            "4h.34: preserve on/off/on cycles keep # 📌 Board updated and never resurrect deleted user notes")

        BookList.registry[sec_book_path] = nil
        shared.setBoardExport(saved_board_export)

        -- 4h.35-4h.49: JSON Canvas 1.0 build, preserve, atomic write, and cloud sync (PR 3)
        ;(function()
        local json = require("json")
        local lb_full = Handwritten.loadBoard(bd_lib .. "/Boards/Libro.inkaway")
        local expected_cid = render.blockId("2026-01-01 10:00:00")
        local cv_ctx = {
            book_md_rel = "Tester - Section Book.md",
            block_ids = true,
            scale = 1,
            drawing_rel_by_id = { ["board-ink"] = "drawings/Section Book - board-ink.svg" },
            hl_id_by_seed = { ["2026-01-01 10:00:00"] = expected_cid },
            hl_id_by_pos = {},
        }
        local cv1 = Handwritten.buildCanvas(lb_full, cv_ctx)
        local cv2 = Handwritten.buildCanvas(lb_full, cv_ctx)
        local nid_set, dup_nid, valid_edges = {}, false, true
        for __, n in ipairs(cv1.nodes) do
            if not n.id or not n.type or n.x == nil or n.y == nil or not n.width or not n.height then
                dup_nid = true
            end
            if nid_set[n.id] then dup_nid = true end
            nid_set[n.id] = n
        end
        for __, ed in ipairs(cv1.edges) do
            if not ed.id or not nid_set[ed.fromNode] or not nid_set[ed.toNode]
                    or ed.fromEnd ~= "none" or ed.toEnd ~= "none" then
                valid_edges = false
            end
        end
        T.check(not dup_nid and valid_edges and #cv1.nodes == 7 and #cv1.edges == 2,
            "4h.35: buildCanvas produces valid JSON Canvas 1.0 structure with unique ids and valid edges")

        T.check(Handwritten.encodeCanvas(cv1) == Handwritten.encodeCanvas(cv2),
            "4h.36: buildCanvas and encodeCanvas are deterministic across runs")

        local q1_node = nid_set["td-quote-1"]
        T.check(q1_node and q1_node.type == "file"
            and q1_node.file == "Tester - Section Book.md"
            and q1_node.subpath == "#^" .. expected_cid,
            "4h.37: matched passage with block_ids uses file node with #^hl- subpath")

        local cv_nobid = Handwritten.buildCanvas(lb_full, {
            book_md_rel = "Tester - Section Book.md",
            block_ids = false,
            scale = 1,
            hl_id_by_seed = { ["2026-01-01 10:00:00"] = expected_cid },
        })
        local q1_nobid
        for __, n in ipairs(cv_nobid.nodes) do
            if n.id == "td-quote-1-t" then q1_nobid = n end
        end
        T.check(q1_nobid and q1_nobid.type == "text" and q1_nobid.text:find("> Passo duplicato", 1, true) ~= nil,
            "4h.38: without block_ids passage card becomes text node with quote")

        local img_node = nid_set["td-image-7-t"]
        T.check(img_node and img_node.type == "text" and img_node.text:find("🖼", 1, true) ~= nil,
            "4h.39: image card produces text placeholder node")

        local cyc_path = bd_lib .. "/Boards/Cyclic.inkaway"
        writeBytes(cyc_path, [[return {["kind"]="board",["v"]=1,["md5"]="abc123",
            ["board"]={["strings"]={
                {["a"]=1,["b"]=2,["t"]="e1"},
                {["a"]=2,["b"]=3,["t"]="e2"},
                {["a"]=3,["b"]=1,["t"]="e3"}}},
            ["items"]={
                {["id"]=1,["k"]="note",["t"]="A"},
                {["id"]=2,["k"]="note",["t"]="B"},
                {["id"]=3,["k"]="note",["t"]="C"}}}]])
        local cv_cyc = Handwritten.buildCanvas(Handwritten.loadBoard(cyc_path), {})
        T.check(#cv_cyc.nodes == 3 and #cv_cyc.edges == 3,
            "4h.40: cyclic strings (1->2->3->1) emit 3 edges without looping")

        -- 4h.41-4h.47: canvas preserve & atomic write
        local cv_dir = bd_root .. "/canvas_test"
        util.makePath(cv_dir)
        local cv_file = cv_dir .. "/Book.canvas"
        local ok_w1, snap1, enc1 = Handwritten.writeCanvas(cv_file, nil, cv1, nil)
        T.check(ok_w1 and enc1 ~= nil and lfs.attributes(cv_file .. ".tmp", "mode") == nil,
            "4h.47a: initial writeCanvas writes atomically with no .tmp leftover")
        local ok_w2, snap2, enc2, info2 = Handwritten.writeCanvas(cv_file, enc1, cv1, snap1)
        T.check(ok_w2 and enc1 == enc2 and info2.unchanged == true,
            "4h.47b: two exports without changes produce byte-identical canvas JSON")

        -- User moves/recolors td-note-3, adds custom node & edge, deletes td-title-4
        local dec_u = json.decode(enc1)
        for i = #dec_u.nodes, 1, -1 do
            local n = dec_u.nodes[i]
            if n.id == "td-note-3" then
                n.x, n.y, n.width, n.height, n.color = 999, 888, 555, 444, "2"
            elseif n.id == "td-title-4" then
                table.remove(dec_u.nodes, i)
            end
        end
        dec_u.nodes[#dec_u.nodes + 1] = { id = "user-custom-1", type = "text", text = "My box", x = 10, y = 20, width = 100, height = 80 }
        dec_u.edges[#dec_u.edges + 1] = { id = "user-edge-1", fromNode = "user-custom-1", toNode = "td-note-3" }
        local user_json = Handwritten.encodeCanvas(dec_u)

        -- Update content of td-note-3 on board & re-export
        local cv1_upd = Handwritten.buildCanvas(lb_full, cv_ctx)
        for __, n in ipairs(cv1_upd.nodes) do
            if n.id == "td-note-3" then n.text = "idea aggiornata" end
        end
        local merged_u, snap_u = Handwritten.mergeCanvas(user_json, cv1_upd, snap2)
        local by_nid_u = {}
        for __, n in ipairs(merged_u.nodes) do by_nid_u[n.id] = n end
        local has_user_edge = false
        for __, ed in ipairs(merged_u.edges) do
            if ed.id == "user-edge-1" then has_user_edge = true end
        end
        T.check(by_nid_u["td-note-3"]
            and by_nid_u["td-note-3"].x == 999 and by_nid_u["td-note-3"].y == 888
            and by_nid_u["td-note-3"].width == 555 and by_nid_u["td-note-3"].color == "2"
            and by_nid_u["td-note-3"].text == "idea aggiornata",
            "4h.41: preserve keeps user geometry and color while updating node text")
        T.check(by_nid_u["user-custom-1"] ~= nil and has_user_edge,
            "4h.42: custom non-td user node and edge survive merge")
        T.check(by_nid_u["td-title-4"] == nil,
            "4h.44: td node deleted by user does not come back on re-export")

        -- 4h.43: removed from board: unmodified node drops, modified node stays with ⚠
        local cv_shrunk = { nodes = {}, edges = {} }
        for __, n in ipairs(cv1_upd.nodes) do
            if n.id ~= "td-note-3" and n.id ~= "td-image-7-t" then
                cv_shrunk.nodes[#cv_shrunk.nodes + 1] = n
            end
        end
        local merged_rem = Handwritten.mergeCanvas(user_json, cv_shrunk, snap2)
        local by_rem = {}
        for __, n in ipairs(merged_rem.nodes) do by_rem[n.id] = n end
        T.check(by_rem["td-image-7-t"] == nil
            and by_rem["td-note-3"] ~= nil and by_rem["td-note-3"].text:sub(1, 4) == "⚠ ",
            "4h.43: unmodified removed node disappears; modified removed node stays with ⚠ prefix")

        -- 4h.45: invalid JSON -> do not overwrite, create .bak.1 safety copy, report invalid_json
        local bad_cv_file = cv_dir .. "/Broken.canvas"
        writeBytes(bad_cv_file, "{not valid json!!!")
        local ok_bad, ___, ____, info_bad = Handwritten.writeCanvas(bad_cv_file, "{not valid json!!!", cv1, snap1)
        T.check(not ok_bad and info_bad and info_bad.invalid_json == true
            and T.readFile(bad_cv_file) == "{not valid json!!!"
            and T.readFile(bad_cv_file .. ".bak.1") == "{not valid json!!!",
            "4h.45: invalid JSON is backed up to .bak.1 and never overwritten")

        -- 4h.46: on/off/on/off/on coherent with snapshot (deleted td-title-4 stays deleted)
        local enc_u = Handwritten.encodeCanvas(merged_u)
        local merged_cycle, snap_cycle = Handwritten.mergeCanvas(enc_u, cv1_upd, snap_u)
        local by_cyc = {}
        for __, n in ipairs(merged_cycle.nodes) do by_cyc[n.id] = n end
        T.check(by_cyc["td-title-4"] == nil and by_cyc["user-custom-1"] ~= nil
            and by_cyc["td-note-3"].x == 999 and snap_cycle.nodes["td-title-4"] ~= nil,
            "4h.46: on/off/on cycles keep user edits and deleted nodes coherent via snapshot")

        -- 4h.48-4h.49: export & cloud sync dedup + failed fetchRemote holdback
        local saved_canvas_on = shared.getBoardCanvas()
        shared.setBoardCanvas(true)
        local sync_dir = bd_root .. "/sync_vault"
        util.makePath(sync_dir)
        local saved_tomedown_dir = store.tomedown and store.tomedown.dir
        local saved_exports_rec = store.tomedown and store.tomedown.exports
        store.tomedown = store.tomedown or {}
        store.tomedown.dir = sync_dir
        store.tomedown.exports = {}
        BookList.registry[sec_book_path] = {
            partial_md5_checksum = "abc123",
            doc_props = { display_title = "Section Book", authors = "Tester" },
            annotations = {
                { datetime = "2026-01-01 10:00:00", drawer = "lighten", text = "Passo duplicato",
                  pageno = 12, chapter = "Capitolo 3",
                  pos0 = "/body/DocFragment[3]/body/p[2]/text().10",
                  pos1 = "/body/DocFragment[3]/body/p[2]/text().40" },
            },
        }
        local saved_get_dir = Export.getLocalDir
        local saved_get_srv = Export.getServer
        local saved_fetch = Export.fetchRemote
        local saved_cbase = Export.cloudBase
        local saved_show_p = Export.showProgress
        local saved_close_p = Export.closeProgress
        local saved_finish = Export.finishDeferredFlush
        local saved_mark_pend = Export.markPendingUploads
        local saved_upload_paths = Export.uploadPaths
        local saved_upload_flag = store.tomedown.upload
        local saved_cloud_merge = store.tomedown.cloud_merge
        local last_push = {}
        Export.getLocalDir = function() return sync_dir end
        Export.getServer = function() return { name = "test-dav" } end
        Export.cloudBase = function() return nil end
        Export.showProgress = function() end
        Export.closeProgress = function() end
        Export.finishDeferredFlush = function() end
        Export.markPendingUploads = function(_, paths) last_push = paths or {} end
        Export.uploadPaths = function(_, _, push) last_push = push or {} end
        Export.fetchRemote = function() return nil, "absent" end
        store.tomedown.upload = true
        store.tomedown.cloud_merge = false
        Export.book_cache = nil
        Export:runExport({ sec_book_path }, { force = false, silent = true })
        local c_queued1, sync_cpath = 0, nil
        for __, p in ipairs(last_push) do
            if p:sub(-7) == ".canvas" then
                c_queued1 = c_queued1 + 1
                sync_cpath = p
            end
        end
        last_push = {}
        Export.book_cache = nil
        Export:runExport({ sec_book_path }, { force = false, silent = true })
        local c_queued2 = 0
        for __, p in ipairs(last_push) do
            if p:sub(-7) == ".canvas" then c_queued2 = c_queued2 + 1 end
        end
        T.check(c_queued1 == 1 and c_queued2 == 0
            and sync_cpath ~= nil and lfs.attributes(sync_cpath, "mode") == "file",
            "4h.48: canvas is written and queued once when unchanged on second export")

        -- 4h.49: failed remote fetch holds canvas back without overwriting (with preserve on)
        local saved_preserve = store.tomedown.preserve
        store.tomedown.preserve = true
        writeBytes(sync_cpath, "REMOTE_HOLD_SENTINEL")
        store.tomedown.cloud_merge = true
        Export.fetchRemote = function(_, _, path)
            if path:sub(-7) == ".canvas" then return nil, "failed" end
            return nil, "absent"
        end
        last_push = {}
        Export.book_cache = nil
        Export:runExport({ sec_book_path }, { force = true, silent = true })
        local c_queued3 = 0
        for __, p in ipairs(last_push) do
            if p:sub(-7) == ".canvas" then c_queued3 = c_queued3 + 1 end
        end
        T.check(c_queued3 == 0 and T.readFile(sync_cpath) == "REMOTE_HOLD_SENTINEL",
            "4h.49: failed fetchRemote holds canvas back without overwriting or queueing")

        Export.getLocalDir = saved_get_dir
        Export.getServer = saved_get_srv
        Export.fetchRemote = saved_fetch
        Export.cloudBase = saved_cbase
        Export.showProgress = saved_show_p
        Export.closeProgress = saved_close_p
        Export.finishDeferredFlush = saved_finish
        Export.markPendingUploads = saved_mark_pend
        Export.uploadPaths = saved_upload_paths
        store.tomedown.upload = saved_upload_flag
        store.tomedown.preserve = saved_preserve
        store.tomedown.cloud_merge = saved_cloud_merge
        store.tomedown.dir = saved_tomedown_dir
        store.tomedown.exports = saved_exports_rec
        BookList.registry[sec_book_path] = nil
        shared.setBoardCanvas(saved_canvas_on)
        end)()

        -- 4h.56-4h.60: Ink Away v1 author-confirmed contract (book table, board.u, RGB colors, resolved images, skip unknown k)
        ;(function()
        local v1_img = bd_lib .. "/.attachments/" .. DIGEST:sub(1, 20) .. "/photo.png"
        writeBytes(v1_img, "\137PNG\13\10\26\10stub")
        local v1_path = bd_lib .. "/Boards/V1Real.inkaway"
        writeBytes(v1_path, [[return {
            ["kind"]="board", ["v"]=1,
            ["book"]={["md5"]="abc123", ["title"]="Real Book", ["author"]="Author"},
            ["board"]={["u"]=2, ["strings"]={
                {["a"]=1, ["b"]=2, ["t"]="link", ["c"]={255, 0, 128}}}},
            ["items"]={
                {["id"]=1, ["k"]="note", ["x"]=-200, ["y"]=100, ["w"]=400, ["h"]=200, ["t"]="default yellow"},
                {["id"]=2, ["k"]="note", ["x"]=400, ["y"]=100, ["w"]=300, ["h"]=200, ["t"]="custom color", ["c"]={10, 20, 30}},
                {["id"]=3, ["k"]="ink", ["x"]=100, ["y"]=200, ["ops"]={
                    {["kind"]="ink", ["pts"]={0, 0, 200, 100}}}},
                {["id"]=4, ["k"]="image", ["x"]=0, ["y"]=400, ["w"]=200, ["h"]=200, ["path"]="]] .. STORED_OUTSIDE:gsub("Libro%.inkaway", "photo.png") .. [["},
                {["id"]=5, ["k"]="future_widget", ["x"]=0, ["y"]=0, ["t"]="skip me"}}
        }]])
        -- ensure sha256 stub also maps photo.png path to DIGEST
        local prev_preload = package.preload["ffi/sha2"]
        local prev_loaded = package.loaded["ffi/sha2"]
        local photo_orig = STORED_OUTSIDE:gsub("Libro%.inkaway", "photo.png")
        package.loaded["ffi/sha2"] = nil
        package.preload["ffi/sha2"] = function()
            return { sha256 = function(s) return (s == STORED_OUTSIDE or s == photo_orig) and DIGEST or ("00"):rep(32) end }
        end

        local lb_v1 = Handwritten.loadBoard(v1_path)
        T.check(lb_v1 and lb_v1.md5 == "abc123" and lb_v1.title == "Real Book" and lb_v1.u == 2,
            "4h.56: loadBoard reads top-level book.md5, book.title, and board.u")

        local cv_v1 = Handwritten.buildCanvas(lb_v1, {
            scale = 1,
            drawing_rel_by_id = {
                ["board-ink"] = "drawings/Real - board-ink.svg",
                ["board-img-4"] = "drawings/Real - board-img-4.png",
            },
        })
        local by_v1 = {}
        for __, n in ipairs(cv_v1.nodes) do by_v1[n.id] = n end
        T.check(by_v1["td-note-1"] and by_v1["td-note-1"].x == -100 and by_v1["td-note-1"].y == 50
            and by_v1["td-note-1"].width == 200 and by_v1["td-note-1"].height == 100
            and by_v1["td-ink-board"] and by_v1["td-ink-board"].x == 50 and by_v1["td-ink-board"].y == 100
            and by_v1["td-ink-board"].width == 100 and by_v1["td-ink-board"].height == 50,
            "4h.57: buildCanvas divides x/y/w/h by board.u, supports negative coords, and computes ink bbox")

        T.check(by_v1["td-note-1"].color == "#ffec80"
            and by_v1["td-note-2"] and by_v1["td-note-2"].color == "#0a141e"
            and cv_v1.edges[1] and cv_v1.edges[1].color == "#ff0080",
            "4h.58: RGB colors map to hex on notes (default yellow) and edges")

        T.check(by_v1["td-unknown-5"] == nil and by_v1["td-future_widget-5"] == nil and #cv_v1.nodes == 4,
            "4h.59: unknown item kinds are skipped in JSON Canvas")

        local v1_entries = byId(collectBoardWith(v1_path))
        T.check(v1_entries["board-img-4"] and v1_entries["board-img-4"].drawing_source == v1_img
            and by_v1["td-image-4"] and by_v1["td-image-4"].type == "file"
            and by_v1["td-image-4"].file == "drawings/Real - board-img-4.png",
            "4h.60: image card resolved via .attachments emits drawing and canvas file node")

        -- 4h.61: 3-way merge updates Ink Away geometry & color when user did not edit them in Obsidian
        local m1, s1 = Handwritten.mergeCanvas(nil, cv_v1, nil)
        local enc_m1 = Handwritten.encodeCanvas(m1)
        local cv_v1_moved = Handwritten.buildCanvas(lb_v1, {
            scale = 1,
            drawing_rel_by_id = { ["board-ink"] = "drawings/Real - board-ink.svg" },
        })
        for __, n in ipairs(cv_v1_moved.nodes) do
            if n.id == "td-note-1" then
                n.x, n.y, n.color = 777, 666, "#112233"
            end
        end
        cv_v1_moved.edges[1].color = "#00ff00"
        local m2 = Handwritten.mergeCanvas(enc_m1, cv_v1_moved, s1)
        local by_m2 = {}
        for __, n in ipairs(m2.nodes) do by_m2[n.id] = n end
        T.check(by_m2["td-note-1"] and by_m2["td-note-1"].x == 777 and by_m2["td-note-1"].y == 666
            and by_m2["td-note-1"].color == "#112233"
            and m2.edges[1] and m2.edges[1].color == "#00ff00",
            "4h.61: 3-way merge applies Ink Away geometry and color changes without deleting .canvas")

        -- 4h.62: edge IDs stay stable when an earlier string is removed
        local e_before = Handwritten.buildCanvas({
            u = 1,
            items = { { id = 1, kind = "note", text = "a" }, { id = 2, kind = "note", text = "b" }, { id = 3, kind = "note", text = "c" } },
            strings = { { a = 1, b = 2 }, { a = 2, b = 3 } },
        }, {})
        local e_after = Handwritten.buildCanvas({
            u = 1,
            items = { { id = 1, kind = "note", text = "a" }, { id = 2, kind = "note", text = "b" }, { id = 3, kind = "note", text = "c" } },
            strings = { { a = 2, b = 3 } },
        }, {})
        T.check(e_before.edges[2].id == "td-e-2-3-1" and e_after.edges[1].id == "td-e-2-3-1",
            "4h.62: edge IDs use per-pair counters and stay stable when earlier strings are removed")

        -- 4h.63: exact Ink Away default red (#c82630), facing sides default, top option, title min-width
        local lb_def = Handwritten.loadBoard(bd_lib .. "/Boards/Libro.inkaway")
        local cv_def = Handwritten.buildCanvas(lb_def, {})
        local cv_top = Handwritten.buildCanvas(lb_def, { edge_anchor = "top" })
        local cv_short_title = Handwritten.buildCanvas({
            u = 1,
            items = { { id = 1, kind = "title", x = 0, y = 0, w = 80, h = 60, text = "thanks" } },
            strings = {},
        }, {})
        T.check(cv_def.edges[1].color == "#c82630"
            and cv_def.edges[1].fromSide == "right" and cv_def.edges[1].toSide == "left"
            and cv_top.edges[1].fromSide == "top" and cv_top.edges[1].toSide == "top"
            and cv_short_title.nodes[1].width >= 160,
            "4h.63: default red #c82630, facing/top edge anchor option, and title min-width prevent clipping")

        -- 4h.64-4h.69: Emir beta review fixes
        local emir_img = bd_lib .. "/.attachments/" .. DIGEST:sub(1, 20) .. "/tripod.png"
        writeBytes(emir_img, "\137PNG\13\10\26\10stub")
        local tripod_orig = STORED_OUTSIDE:gsub("Libro%.inkaway", "tripod.png")
        package.loaded["ffi/sha2"] = nil
        package.preload["ffi/sha2"] = function()
            return {
                md5 = saved_sha2_loaded and saved_sha2_loaded.md5,
                sha256 = function(s) return (s == STORED_OUTSIDE or s == photo_orig or s == tripod_orig) and DIGEST or ("00"):rep(32) end,
            }
        end
        local emir_path = bd_lib .. "/Boards/EmirBusy.inkaway"
        writeBytes(emir_path, [[return {
            ["kind"]="board", ["v"]=1,
            ["book"]={["md5"]="abc123", ["title"]="War of the Worlds"},
            ["board"]={["u"]=1, ["strings"]={
                {["a"]=1, ["b"]=2, ["t"]="vertical"},
                {["a"]=1, ["b"]=4, ["t"]="handwritten"},
                {["a"]=1, ["b"]=5, ["t"]="illustration"}}},
            ["items"]={
                {["id"]=1, ["k"]="quote", ["x"]=0, ["y"]=0, ["w"]=300, ["h"]=200, ["t"]="And this Thing I saw!",
                 ["src"]={["md5"]="abc123", ["hl"]={["dt"]="2026-01-01 10:00:00"}},
                 ["ops"]={{["kind"]="ink", ["pts"]={10, 10, 80, 30}}}},
                {["id"]=2, ["k"]="note", ["x"]=0, ["y"]=350, ["w"]=300, ["h"]=200, ["t"]="Compare\n# not a heading\n#realtag"},
                {["id"]=3, ["k"]="note", ["x"]=400, ["y"]=350, ["w"]=300, ["h"]=200, ["t"]="Second sticky"},
                {["id"]=4, ["k"]="note", ["x"]=-350, ["y"]=0, ["w"]=200, ["h"]=200, ["t"]="",
                 ["ops"]={{["kind"]="ink", ["pts"]={5, 5, 50, 50}}}},
                {["id"]=5, ["k"]="image", ["x"]=-350, ["y"]=300, ["w"]=200, ["h"]=200, ["t"]="A tripod", ["path"]="]] .. tripod_orig .. [["},
                {["id"]=6, ["k"]="ink", ["x"]=0, ["y"]=700, ["ops"]={{["kind"]="ink", ["pts"]={0, 0, 60, 60}}}},
                {["id"]=7, ["k"]="ink", ["x"]=300, ["y"]=700, ["ops"]={{["kind"]="ink", ["pts"]={0, 0, 80, 40}}}}}
        }]])
        local emir_entries, emir_book = collectBoardWith(emir_path)
        local emir_by_id = byId(emir_entries)
        local emir_clean = byId(Export:cleanHandwritten(emir_book, DS, RAW, nil, nil))
        -- 4h.64: unique id_seed -> unique block IDs on sticky notes
        local id2 = render.blockId(emir_clean["board-2"].id_seed)
        local id3 = render.blockId(emir_clean["board-3"].id_seed)
        local id4 = render.blockId(emir_clean["board-4"].id_seed)
        T.check(id2 ~= id3 and id2 ~= id4 and id3 ~= id4,
            "4h.64: every board sticky note gets a unique block ID")

        -- 4h.65: leading # escaped in Board section, #realtag preserved, groups separated by ---
        local md_emir = render.buildBookMd({
            title = "War", author = "Wells", count = 0, annotations = {}, bookmarks = {},
            board = {
                title = "War of the Worlds",
                cards = {
                    { kind = "quote", quote = "And this Thing I saw!", ties = emir_by_id["board-1"].board_ties },
                    { kind = "quote", quote = "# Out of the pit" },
                    { kind = "note", text = "Compare\n# not a heading\n#realtag", id_seed = emir_clean["board-2"].id_seed },
                    { kind = "note", text = "Second sticky", id_seed = emir_clean["board-3"].id_seed },
                    { kind = "note", text = nil, drawing = "drawings/War - board-4.svg", id_seed = emir_clean["board-4"].id_seed },
                },
                sketches = {},
            },
        }, { block_ids = true })
        T.check(md_emir:find("\\# not a heading", 1, true) ~= nil
            and md_emir:find("- 📌 Compare ^" .. id2, 1, true) ~= nil
            and md_emir:find("  - #realtag", 1, true) ~= nil
            and md_emir:find("> \\# Out of the pit", 1, true) ~= nil
            and md_emir:find("---\n\n- 📌 Compare", 1, true) ~= nil
            and md_emir:find("- 📌 ![Handwritten note](drawings/War%20-%20board-4.svg)", 1, true) ~= nil,
            "4h.65: # headings escaped in notes and quotes, #tags kept, groups separated, handwritten sticky omits fake label")

        -- 4h.66-4h.68: end-to-end buildBook + ensureDrawings + buildCanvas (real drawing IDs incl. board-1-2)
        local emir_vault = bd_root .. "/emir_vault"
        util.makePath(emir_vault)
        BookList.registry[emir_book] = {
            partial_md5_checksum = "abc123",
            doc_props = { display_title = "War", authors = "Wells" },
            annotations = RAW,
        }
        Export.book_cache = nil
        local built_emir = Export:buildBook(emir_book)
        Handwritten.ensureDrawings(built_emir, emir_vault, "drawings")
        local emir_draw_rel = {}
        for __, c in ipairs(built_emir.board and built_emir.board.cards or {}) do
            if c.drawing_id and (c.drawing_vault_rel or c.drawing) then
                emir_draw_rel[c.drawing_id] = c.drawing_vault_rel or c.drawing
            end
        end
        for __, sk in ipairs(built_emir.board and built_emir.board.sketches or {}) do
            if sk.drawing_id and (sk.drawing_vault_rel or sk.drawing) then
                emir_draw_rel[sk.drawing_id] = sk.drawing_vault_rel or sk.drawing
            end
        end
        BookList.registry[emir_book] = nil
        local lb_emir = Handwritten.loadBoard(emir_path)
        local cv_emir = Handwritten.buildCanvas(lb_emir, {
            book_md_rel = "Wells - War.md",
            block_ids = true,
            scale = 1,
            hl_id_by_seed = { ["2026-01-01 10:00:00"] = render.blockId("2026-01-01 10:00:00") },
            drawing_rel_by_id = emir_draw_rel,
        })
        local by_em = {}
        for __, n in ipairs(cv_emir.nodes) do by_em[n.id] = n end

        -- 4h.65b: the canvas text node is Markdown too, so "#" lines are escaped
        -- exactly like the .md; a title keeps its intentional "# " heading
        local cv_title_check = Handwritten.buildCanvas({ u = 1, strings = {},
            items = { { id = 9, kind = "title", x = 0, y = 0, w = 300, h = 60, text = "Theme" } } }, {})
        local by_t = {}
        for __, n in ipairs(cv_title_check.nodes) do by_t[n.id] = n end
        T.check(by_em["td-note-2"] and by_em["td-note-2"].text:find("\\# not a heading", 1, true) ~= nil
            and by_em["td-note-2"].text:find("#realtag", 1, true) ~= nil
            and by_em["td-note-2"].text:find("\\#realtag", 1, true) == nil
            and by_t["td-title-9"] and by_t["td-title-9"].text == "# Theme",
            "4h.65b: canvas text nodes escape leading # like the Markdown, titles stay headings")

        -- 4h.65c: a board written on Windows keeps no CR inside a canvas node
        local cv_crlf = Handwritten.buildCanvas({ u = 1, strings = {},
            items = { { id = 8, kind = "note", x = 0, y = 0, w = 300, h = 200,
                text = "one\r\n# two\r\nthree" } } }, {})
        local by_crlf = {}
        for __, n in ipairs(cv_crlf.nodes) do by_crlf[n.id] = n end
        T.check(by_crlf["td-note-8"] and by_crlf["td-note-8"].text == "one\n\\# two\nthree",
            "4h.65c: canvas notes normalize CRLF before escaping")
        T.check(by_em["td-note-4"] and by_em["td-note-4"].color == "#ffec80"
            and by_em["td-note-4"].text:find("![[drawings/", 1, true) == 1
            and by_em["td-note-4"].text:find("board-4.svg]]", 1, true) ~= nil
            and by_em["td-cardink-1"] and by_em["td-cardink-1"].type == "file"
            and by_em["td-cardink-1"].file:find("board-1-2.svg", 1, true) ~= nil,
            "4h.66: end-to-end canvas embeds handwriting SVG inside yellow sticky and companion node for dup-hl passage ink")

        T.check(cv_emir.edges[1] and cv_emir.edges[1].fromSide == "bottom" and cv_emir.edges[1].toSide == "top",
            "4h.67: vertical connection attaches bottom->top")

        T.check(emir_by_id["board-ink-6"] ~= nil and emir_by_id["board-ink-7"] ~= nil
            and by_em["td-ink-6"] and by_em["td-ink-6"].x == 0 and by_em["td-ink-6"].width == 60
            and by_em["td-ink-7"] and by_em["td-ink-7"].x == 300 and by_em["td-ink-7"].width == 80,
            "4h.68: multiple ink items export as separate SVGs and separate canvas nodes at their own bboxes")

        -- 4h.69: ties to resolved image and handwritten-only sticky note in Markdown
        local q1_note = emir_clean["board-1"] and emir_clean["board-1"].note or ""
        T.check(q1_note:find("“tripod.png”: illustration", 1, true) ~= nil
            and q1_note:find("“Handwritten note”: handwritten", 1, true) ~= nil,
            "4h.69: Markdown ties include resolved image filename and label handwritten sticky as Handwritten note")

        -- 4h.69b: the image card carries its own file name for the alt text
        local md_img_name = render.buildBookMd({ title = "T", author = "A", count = 0,
            annotations = {}, bookmarks = {},
            board = { cards = {
                { kind = "image", label = "tripod.png", drawing = "drawings/T - board-img-5.png" },
            } } }, {})
        T.check(emir_by_id["board-img-5"] and emir_by_id["board-img-5"].board_label == "tripod.png"
            and md_img_name:find("![tripod.png](", 1, true) ~= nil,
            "4h.69b: image card alt text uses the file name instead of the generic Card")

        -- 4h.69c: a caption in the card's text does not hide the image name
        T.check(emir_by_id["board-img-5"] and emir_by_id["board-img-5"].board_label == "tripod.png",
            "4h.69c: the image file name wins over a caption for the card label")

        -- 4h.70: mergeCanvas keeps ⚠ removed-modified node permanently across Export 2 AND Export 3
        local base_cv = {
            nodes = { { id = "td-note-1", type = "text", text = "orig", x = 0, y = 0, width = 200, height = 100 } },
            edges = {},
        }
        local m_e1, s_e1 = Handwritten.mergeCanvas(nil, base_cv, nil)
        m_e1.nodes[1].x = 500 -- user moves card in Obsidian
        local m_e2, s_e2 = Handwritten.mergeCanvas(Handwritten.encodeCanvas(m_e1), base_cv, s_e1)
        -- Now user deletes card in Ink Away; export twice (Export 3 and Export 4)
        local empty_cv = { nodes = {}, edges = {} }
        local m_e3, s_e3 = Handwritten.mergeCanvas(Handwritten.encodeCanvas(m_e2), empty_cv, s_e2)
        local m_e4 = Handwritten.mergeCanvas(Handwritten.encodeCanvas(m_e3), empty_cv, s_e3)
        T.check(#m_e3.nodes == 1 and m_e3.nodes[1].text == "⚠ orig"
            and #m_e4.nodes == 1 and m_e4.nodes[1].text == "⚠ orig",
            "4h.70: user-modified node deleted in Ink Away survives both Export 3 and Export 4 with ⚠")

        -- 4h.71: multi-line sticky note places ^hl- at the end of the first paragraph (before nested bullets)
        local md_ml = render.buildBookMd({
            title = "ML", author = "A", count = 0, annotations = {}, bookmarks = {},
            board = {
                cards = {
                    { kind = "note", text = "Compare with the\nheat-ray scene\n- page 40\n# not a heading", id_seed = "board:ml-1" },
                },
            },
        }, { block_ids = true })
        local ml_id = render.blockId("board:ml-1")
        T.check(md_ml:find("- 📌 Compare with the ^" .. ml_id
            .. "\n  - heat-ray scene\n  - page 40\n  - \\# not a heading", 1, true) ~= nil,
            "4h.71: multi-line sticky keeps one bullet per line and the block id on the note bullet")

        -- 4h.72: td-cardink sits below td-quote without overlapping, and text-mode quote keeps typed ops gloss
        local q_node, ci_node = by_em["td-quote-1"], by_em["td-cardink-1"]
        local lb_libro = Handwritten.loadBoard(bd_lib .. "/Boards/Libro.inkaway")
        local cv_gloss = Handwritten.buildCanvas(lb_libro, { block_ids = false, scale = 1 })
        local q2_gloss
        for __, n in ipairs(cv_gloss.nodes) do
            if n.id == "td-quote-2-t" then q2_gloss = n end
        end
        T.check(q_node and ci_node
            and ci_node.x >= q_node.x and ci_node.x + ci_node.width <= q_node.x + q_node.width
            and ci_node.y >= q_node.y and ci_node.y + ci_node.height <= q_node.y + q_node.height
            and q2_gloss and q2_gloss.text:find("mia glossa", 1, true) ~= nil,
            "4h.72: td-cardink sits inside the passage card and text-mode quote keeps typed ops gloss")

        -- 4h.73: buildBookTxt renders book.board content
        local txt_bd = render.buildBookTxt({
            title = "TxtBook", author = "A", count = 0, annotations = {}, bookmarks = {},
            board = {
                title = "My Board",
                cards = {
                    { kind = "title", text = "Theme" },
                    { kind = "quote", quote = "A passage", text = "A gloss", ties = { { to_text = "Idea", label = "links" } } },
                    { kind = "note", text = "Idea" },
                },
            },
        }, {})
        T.check(txt_bd:find("Board: My Board", 1, true) ~= nil
            and txt_bd:find("A passage", 1, true) ~= nil
            and txt_bd:find("NOTE: A gloss", 1, true) ~= nil
            and txt_bd:find('<-> "Idea": links', 1, true) ~= nil,
            "4h.73: buildBookTxt exports board title, passages, glosses, notes, and ties")

        -- 4h.74: reuploadAll includes .canvas and reconcilePending holds back .canvas on failed fetch
        local Upload = require("tomedown_upload")
        local up_dir = bd_root .. "/up_all_test"
        util.makePath(up_dir)
        writeBytes(up_dir .. "/Book.md", "md")
        local up_cv = up_dir .. "/Book.canvas"
        writeBytes(up_cv, '{"nodes":[],"edges":[]}')
        local captured_all = {}
        local up_obj = setmetatable({
            getLocalDir = function() return up_dir end,
            getServer = function() return { name = "dav" } end,
            showProgress = function() return {} end,
            uploadPaths = function(_, _, paths) captured_all = paths or {} end,
            markPendingUploads = function() end,
            fetchRemote = function(_, _, p)
                if p:sub(-7) == ".canvas" then return nil, "failed" end
                return nil, "absent"
            end,
        }, { __index = Upload })
        local saved_up_flag = store.tomedown and store.tomedown.upload
        local saved_cm_flag = store.tomedown and store.tomedown.cloud_merge
        local saved_pr_flag = store.tomedown and store.tomedown.preserve
        store.tomedown = store.tomedown or {}
        store.tomedown.upload = true
        store.tomedown.cloud_merge = false
        store.tomedown.preserve = true
        up_obj:reuploadAll()
        store.tomedown.cloud_merge = true
        local ready_r, held_r = up_obj:reconcilePending({ name = "dav" }, { up_cv }, up_dir)
        store.tomedown.upload = saved_up_flag
        store.tomedown.cloud_merge = saved_cm_flag
        store.tomedown.preserve = saved_pr_flag
        local found_cv = false
        for __, p in ipairs(captured_all) do
            if p:sub(-7) == ".canvas" then found_cv = true end
        end
        T.check(found_cv and #ready_r == 0 and #held_r == 1 and held_r[1] == up_cv,
            "4h.74: reuploadAll includes .canvas and reconcilePending holds back .canvas on failed fetch")

        -- 4h.75a-f: 3-way canvas merge & cloud regression scenarios
        ;(function()
        local b_init = {
            u = 1,
            items = {
                { id = 1, kind = "note", x = 0, y = 0, w = 200, h = 150, text = "A", color = "#ffec80" },
                { id = 2, kind = "note", x = 300, y = 0, w = 200, h = 150, text = "B", color = "#ffec80" },
                { id = 3, kind = "note", x = 600, y = 0, w = 200, h = 150, text = "C", color = "#ffec80" },
            },
            strings = {
                { a = 1, b = 2, label = "e1", color = "#c82630" },
                { a = 2, b = 3, label = "e2", color = "#c82630" },
            },
        }
        local f0 = Handwritten.buildCanvas(b_init, {})
        local m0, s0 = Handwritten.mergeCanvas(nil, f0, nil)
        local e0 = Handwritten.encodeCanvas(m0)

        -- 4h.75a: card moved on board, canvas untouched by user -> applies new position
        b_init.items[1].x = 120
        local f_a = Handwritten.buildCanvas(b_init, {})
        local m_a, s_a = Handwritten.mergeCanvas(e0, f_a, s0)
        T.check(m_a.nodes[1].x == 120,
            "4h.75a: card moved on board updates untouched canvas node")

        -- 4h.75b: node moved in Obsidian -> keeps user position even when board moves again
        m_a.nodes[1].x = 999
        local e_b = Handwritten.encodeCanvas(m_a)
        b_init.items[1].x = 240
        local f_b = Handwritten.buildCanvas(b_init, {})
        local m_b, s_b = Handwritten.mergeCanvas(e_b, f_b, s_a)
        T.check(m_b.nodes[1].x == 999,
            "4h.75b: node moved in Obsidian keeps user coordinates when board moves")

        -- 4h.75c: edge recolored by user (kept) + edge deleted by user (stays deleted)
        m_b.edges[2].color = "#00aa00"
        table.remove(m_b.edges, 1) -- user deletes td-e-1-2-1
        local m_c, s_c = Handwritten.mergeCanvas(Handwritten.encodeCanvas(m_b), f_b, s_b)
        T.check(#m_c.edges == 1 and m_c.edges[1].id == "td-e-2-3-1" and m_c.edges[1].color == "#00aa00",
            "4h.75c: user edge recolor is preserved and user-deleted edge stays deleted")

        -- 4h.75d: removing earlier string on board keeps surviving edge ID & user color intact
        local b_rem = { u = 1, items = b_init.items, strings = { { a = 2, b = 3, label = "e2", color = "#c82630" } } }
        local m_d = Handwritten.mergeCanvas(Handwritten.encodeCanvas(m_c), Handwritten.buildCanvas(b_rem, {}), s_c)
        T.check(#m_d.edges == 1 and m_d.edges[1].id == "td-e-2-3-1" and m_d.edges[1].color == "#00aa00",
            "4h.75d: removing earlier string preserves surviving edge ID and user color")

        -- 4h.75e: canvas created by previous version (legacy string-only snapshot) upgrades cleanly
        local legacy_snap = { nodes = { ["td-note-1"] = "old_md5" }, edges = { ["td-e-1-2-1"] = "old_edge_md5" } }
        local m_e = Handwritten.mergeCanvas(e0, f_b, legacy_snap)
        T.check(m_e.nodes[1].x == 240 and m_e.edges[1].color == "#c82630",
            "4h.75e: legacy string-only snapshot upgrades geometry and colors cleanly")

        -- 4h.75f: cloud copy older than local (matches cloudBase) -> local canvas wins in reconcilePending
        local cl_dir = bd_root .. "/cloud_older_test"
        util.makePath(cl_dir)
        local cl_cv = cl_dir .. "/Book.canvas"
        local stale_remote = '{"nodes":[],"edges":[]}\n'
        local newer_local = '{"nodes":[{"id":"td-note-1","type":"text","x":10,"y":10,"width":200,"height":100,"text":"new"}],"edges":[]}\n'
        writeBytes(cl_cv, newer_local)
        local md5_fn = (saved_sha2_loaded and saved_sha2_loaded.md5) or require("ffi/sha2").md5
        local cl_up = setmetatable({
            cloudBase = function() return { ["Book.canvas"] = md5_fn(stale_remote) } end,
            fetchRemote = function() return stale_remote, "ok" end,
        }, { __index = Upload })
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local cl_ready, cl_held = cl_up:reconcilePending({ name = "dav" }, { cl_cv }, cl_dir)
        store.tomedown.cloud_merge = saved_cm_flag
        store.tomedown.preserve = saved_pr_flag
        T.check(#cl_ready == 1 and #cl_held == 0 and T.readFile(cl_cv) == newer_local,
            "4h.75f: stale cloud copy matching cloudBase does not overwrite newer local canvas")

        -- 4h.76a-c: Obsidian edge defaults, sticky/label edits, and offline merge (ported from canvas_merge_test.lua)
        local json_mod = require("json")
        local function mkNote(id, x, text)
            return { id = id, kind = "note", text = text or ("t" .. id), x = x, y = 0, w = 200, h = 100 }
        end
        local nA, nB, nC = mkNote(1, 0), mkNote(2, 400), mkNote(3, 800)
        local function mkBuild(items, strings)
            return Handwritten.buildCanvas({ u = 1, items = items, strings = strings or {} }, {})
        end
        local function mkMerge(existing, fresh, snap)
            local m, s = Handwritten.mergeCanvas(existing, fresh, snap)
            return Handwritten.encodeCanvas(m), s, m
        end
        local link12 = { { a = 1, b = 2 } }
        local f1, s1 = mkMerge(nil, mkBuild({ nA, nB }, link12))

        -- 4h.76a: removed string goes away even after Obsidian drops default fromEnd="none"
        local d1 = json_mod.decode(f1)
        d1.edges[1].fromEnd = nil
        local _, _, m_drop = mkMerge(Handwritten.encodeCanvas(d1), mkBuild({ nA, nB }), s1)
        T.check(#m_drop.edges == 0,
            "4h.76a: removed string disappears after Obsidian drops default fromEnd")

        -- 4h.76b: user-edited edge label and sticky text persist across exports and removal; untouched text follows device
        local d2 = json_mod.decode(f1)
        d2.edges[1].label = "mine"
        d2.nodes[1].text = "edited"
        local f2, s2, m2_lbl = mkMerge(Handwritten.encodeCanvas(d2), mkBuild({ nA, nB }, link12), s1)
        local _, _, m2_next = mkMerge(f2, mkBuild({ nA, nB }, link12), s2)
        local _, _, m2_rem = mkMerge(f2, mkBuild({ nB }), s2)
        local _, _, m2_dev = mkMerge(f1, mkBuild({ mkNote(1, 0, "new"), nB }, link12), s1)
        T.check(m2_lbl.edges[1].label == "mine" and m2_lbl.nodes[1].text == "edited"
            and m2_next.edges[1].label == "mine" and m2_next.nodes[1].text == "edited"
            and #m2_rem.nodes == 2 and m2_rem.nodes[1].text == "⚠ edited"
            and m2_dev.nodes[1].text == "new",
            "4h.76b: user edge label & sticky text persist across exports/removal; untouched text follows device")

        -- 4h.76c: offline added & moved cards survive merge against last uploaded snapshot s1 without false ug
        local off_add = mkMerge(f1, mkBuild({ nA, nB, nC }, link12), s1)
        local _, _, m_off_add = mkMerge(f1, json_mod.decode(off_add), s1)
        local off_mv = mkMerge(f1, mkBuild({ mkNote(1, 50), nB }, link12), s1)
        local _, s_off_mv, m_off_mv = mkMerge(f1, json_mod.decode(off_mv), s1)
        T.check(#m_off_add.nodes == 3 and m_off_mv.nodes[1].x == 50
            and s_off_mv.nodes["td-note-1"].ug == nil,
            "4h.76c: offline added & moved cards survive sync against cloud snap without ug flag")

        -- 4h.76d: user arrowheads follow JSON Canvas defaults (fromEnd "none",
        -- toEnd "arrow") and keep an edge the board later drops
        local d3 = json_mod.decode(f1)
        d3.edges[1].fromEnd = "arrow"
        d3.edges[1].toEnd = nil -- Obsidian omits the default "arrow"
        local f3, s3, m3_ends = mkMerge(Handwritten.encodeCanvas(d3), mkBuild({ nA, nB }, link12), s1)
        local _, _, m3_rem = mkMerge(f3, mkBuild({ nA, nB }), s3)
        T.check(m3_ends.edges[1] and m3_ends.edges[1].fromEnd == "arrow"
            and m3_ends.edges[1].toEnd == nil
            and s3.edges["td-e-1-2-1"].e == "arrow:arrow"
            and s3.edges["td-e-1-2-1"].ue == true
            and #m3_rem.edges == 1 and m3_rem.edges[1].fromEnd == "arrow",
            "4h.76d: user arrowheads survive re-export and keep a removed edge")

        -- 4h.77: carryCanvasFlags preserves local user flags without copying kept or clobbering new flags
        local new_fl = {
            nodes = {
                ["td-note-1"] = { d = "n1", g = "0,0,1,1", c = "", ug = true },
                ["td-note-2"] = { d = "n2", g = "0,0,1,1", c = "" },
            },
            edges = {
                ["td-e-1-2-1"] = { d = "e1", c = "", s = "right:left" },
            },
        }
        local loc_fl = {
            nodes = {
                ["td-note-1"] = { d = "o1", uc = true, ut = true, kept = true },
                ["td-note-2"] = { d = "o2", ug = true, kept = true },
            },
            edges = {
                ["td-e-1-2-1"] = { d = "oe1", uc = true, us = true, ul = true, ue = true, kept = true },
            },
        }
        Handwritten.carryCanvasFlags(new_fl, loc_fl)
        T.check(new_fl.nodes["td-note-1"].ug == true and new_fl.nodes["td-note-1"].uc == true
            and new_fl.nodes["td-note-1"].ut == true and new_fl.nodes["td-note-1"].kept == nil
            and new_fl.nodes["td-note-2"].ug == true and new_fl.nodes["td-note-2"].kept == nil
            and new_fl.edges["td-e-1-2-1"].uc == true and new_fl.edges["td-e-1-2-1"].us == true
            and new_fl.edges["td-e-1-2-1"].ul == true and new_fl.edges["td-e-1-2-1"].ue == true
            and new_fl.edges["td-e-1-2-1"].kept == nil
            and Handwritten.carryCanvasFlags(nil, loc_fl) == nil,
            "4h.77: carryCanvasFlags copies ug/uc/ut and uc/us/ul/ue without copying kept")

        -- 4h.78: markUploaded updates canvas_cloud_snap only when canvas_disk matches uploaded bytes
        local mu_dir = bd_root .. "/mark_uploaded_test"
        util.makePath(mu_dir)
        local mu_cv = mu_dir .. "/BookMU.canvas"
        writeBytes(mu_cv, f1)
        local saved_ex_mu = store.tomedown.exports
        local saved_cb_mu = store.tomedown.cloud_base
        local mu_srv = { name = "dav-mu", url = "https://example.invalid/dav", type = "webdav" }
        store.tomedown.exports = {
            ["/books/BookMU.epub"] = {
                base = "BookMU",
                canvas_disk = md5_fn(f1),
                canvas_snap = { nodes = { ["td-note-1"] = { d = "v1", g = "0,0,200,100" } }, edges = {} },
            },
        }
        local mu_up = setmetatable({}, { __index = Upload })
        mu_up:markUploaded(mu_srv, mu_cv, mu_dir)
        local rec_mu = store.tomedown.exports["/books/BookMU.epub"]
        local snap_after_match = rec_mu.canvas_cloud_snap
        -- Mutate canvas_snap to verify deep copy
        rec_mu.canvas_snap.nodes["td-note-1"].d = "v2-mutated"
        local deep_ok = snap_after_match ~= nil and snap_after_match.nodes["td-note-1"].d == "v1"
        -- Now write different bytes on disk without updating canvas_disk: canvas_cloud_snap must NOT update
        writeBytes(mu_cv, off_add)
        mu_up:markUploaded(mu_srv, mu_cv, mu_dir)
        local no_overwrite_ok = store.tomedown.exports["/books/BookMU.epub"].canvas_cloud_snap.nodes["td-note-1"].d == "v1"
        store.tomedown.exports = saved_ex_mu
        store.tomedown.cloud_base = saved_cb_mu
        T.check(deep_ok and no_overwrite_ok,
            "4h.78: markUploaded deep-copies canvas_cloud_snap only when canvas_disk matches uploaded file")

        -- 4h.79: runExport after offline export uses canvas_cloud_snap when pulled=true and keeps it across exports
        local ex_dir = bd_root .. "/export_offline_test"
        util.makePath(ex_dir)
        local off_book_path = bd_root .. "/OfflineBook.epub"
        writeBytes(off_book_path, "dummy epub")
        local off_bd_path = bd_lib .. "/Boards/OfflineBook.inkaway"
        writeBytes(off_book_path .. ".sdr/inkaway.lua",
            'return {["items"]={},["board"]="' .. off_bd_path .. '"}\n')
        local function writeOffBoard(items_lua)
            writeBytes(off_bd_path, 'return {\n  kind = "board", v = 1,\n'
                .. '  book = { md5 = "offmd5", title = "Offline Book", author = "Tester", file = "OfflineBook.epub" },\n'
                .. '  board = { u = 1, strings = {} },\n'
                .. '  items = ' .. items_lua .. ',\n}\n')
        end
        writeOffBoard('{ { id = 1, k = "note", x = 0, y = 0, w = 200, h = 100, t = "Note A" },'
            .. ' { id = 2, k = "note", x = 400, y = 0, w = 200, h = 100, t = "Note B" } }')
        BookList.registry[off_book_path] = {
            partial_md5_checksum = "offmd5",
            doc_props = { display_title = "Offline Book", authors = "Tester" },
            annotations = {
                { datetime = "2026-01-01 10:00:00", drawer = "lighten", text = "Highlight 1", pageno = 1 },
            },
        }
        local saved_ex_dir = store.tomedown.dir
        local saved_ex_rec = store.tomedown.exports
        local saved_ex_cb = store.tomedown.cloud_base
        local saved_ex_up = store.tomedown.upload
        local saved_ex_pr = store.tomedown.preserve
        local saved_ex_cm = store.tomedown.cloud_merge
        local saved_ex_cv = shared.getBoardCanvas()
        local saved_e_getdir = Export.getLocalDir
        local saved_e_getsrv = Export.getServer
        local saved_e_fetch = Export.fetchRemote
        local saved_e_cbase = Export.cloudBase
        local saved_e_showp = Export.showProgress
        local saved_e_closep = Export.closeProgress
        local saved_e_fin = Export.finishDeferredFlush
        local saved_e_mpend = Export.markPendingUploads
        local saved_e_upaths = Export.uploadPaths

        local off_srv = { name = "dav-off", url = "https://example.invalid/dav-off", type = "webdav" }
        store.tomedown.dir = ex_dir
        store.tomedown.exports = {}
        store.tomedown.cloud_base = nil
        store.tomedown.upload = true
        store.tomedown.preserve = true
        store.tomedown.cloud_merge = true
        shared.setBoardCanvas(true)
        Export.getLocalDir = function() return ex_dir end
        Export.getServer = function() return off_srv end
        Export.cloudBase = function(self_e, s) return Upload.cloudBase(self_e, s) end
        Export.showProgress = function() end
        Export.closeProgress = function() end
        Export.finishDeferredFlush = function() end
        Export.markPendingUploads = function() end
        Export.uploadPaths = function() end
        Export.fetchRemote = function() return nil, "absent" end

        -- Step 1: online export + markUploaded -> records canvas_cloud_snap
        Export.book_cache = nil
        Export:runExport({ off_book_path }, { force = true, silent = true })
        local off_rec1 = store.tomedown.exports[off_book_path]
        local off_cpath = ex_dir .. "/" .. off_rec1.base .. ".canvas"
        local cloud_v1_str = T.readFile(off_cpath)
        local up_helper = setmetatable({}, { __index = Upload })
        up_helper:markUploaded(off_srv, off_cpath, ex_dir)
        local cloud_snap_v1_d = store.tomedown.exports[off_book_path].canvas_cloud_snap
            and store.tomedown.exports[off_book_path].canvas_cloud_snap.nodes["td-note-1"]
            and store.tomedown.exports[off_book_path].canvas_cloud_snap.nodes["td-note-1"].g

        -- Step 2: offline export (move A to x=60, add C) without markUploaded
        writeOffBoard('{ { id = 1, k = "note", x = 60, y = 0, w = 200, h = 100, t = "Note A" },'
            .. ' { id = 2, k = "note", x = 400, y = 0, w = 200, h = 100, t = "Note B" },'
            .. ' { id = 3, k = "note", x = 800, y = 0, w = 200, h = 100, t = "Note C" } }')
        store.tomedown.upload = false
        Export.book_cache = nil
        Export:runExport({ off_book_path }, { force = true, silent = true })
        local snap_after_offline_has_c = store.tomedown.exports[off_book_path].canvas_snap.nodes["td-note-3"] ~= nil
        local cloud_snap_still_no_c = store.tomedown.exports[off_book_path].canvas_cloud_snap
            and store.tomedown.exports[off_book_path].canvas_cloud_snap.nodes["td-note-3"] == nil

        -- Step 2b: local-only nodes that were never uploaded (a kept ⚠ card, a
        -- custom node and their edge), plus a node the cloud snapshot knows but
        -- the cloud copy no longer has (deleted on the other device)
        local pulled_local = json_mod.decode(T.readFile(off_cpath))
        pulled_local.nodes[#pulled_local.nodes + 1] = {
            id = "td-note-9", type = "text", text = "⚠ Old card",
            x = 0, y = 900, width = 200, height = 100,
        }
        pulled_local.nodes[#pulled_local.nodes + 1] = {
            id = "obs-local-1", type = "text", text = "local idea",
            x = 1200, y = 900, width = 200, height = 100,
        }
        pulled_local.nodes[#pulled_local.nodes + 1] = {
            id = "td-note-4", type = "text", text = "⚠ uploaded then deleted",
            x = 0, y = 1200, width = 200, height = 100,
        }
        pulled_local.edges[#pulled_local.edges + 1] = {
            id = "obs-e-local", fromNode = "td-note-9", toNode = "obs-local-1",
            fromSide = "right", toSide = "left",
        }
        writeBytes(off_cpath, Handwritten.encodeCanvas(pulled_local))
        local off_rec_local = store.tomedown.exports[off_book_path]
        off_rec_local.canvas_snap.nodes["td-note-9"] = {
            d = "local9", g = "0,900,200,100", c = "", kept = true,
        }
        off_rec_local.canvas_snap.nodes["td-note-4"] = {
            d = "cloud4", g = "0,1200,200,100", c = "",
        }
        off_rec_local.canvas_cloud_snap.nodes["td-note-4"] = {
            d = "cloud4", g = "0,1200,200,100", c = "",
        }

        -- Step 3: Obsidian edited cloud copy (descended from v1: B edited, no C, A still at x=0)
        local cloud_ed = json_mod.decode(cloud_v1_str)
        for __, n in ipairs(cloud_ed.nodes) do
            if n.id == "td-note-2" then n.text = "Obsidian B" end
        end
        local cloud_ed_str = Handwritten.encodeCanvas(cloud_ed)
        store.tomedown.upload = true
        Export.fetchRemote = function(_, _, p)
            if p:sub(-7) == ".canvas" then return cloud_ed_str, nil end
            return nil, "absent"
        end
        Export.book_cache = nil
        Export:runExport({ off_book_path }, { force = true, silent = true })
        local merged_after_pull = json_mod.decode(T.readFile(off_cpath))
        local by_pull = {}
        for __, n in ipairs(merged_after_pull.nodes) do by_pull[n.id] = n end
        local rec_after_pull = store.tomedown.exports[off_book_path]
        local cloud_snap_survived_pull = rec_after_pull.canvas_cloud_snap ~= nil
            and rec_after_pull.canvas_cloud_snap.nodes["td-note-1"] ~= nil
            and rec_after_pull.canvas_cloud_snap.nodes["td-note-1"].g == cloud_snap_v1_d

        -- Step 4: another export (no markUploaded) still preserves canvas_cloud_snap
        Export.book_cache = nil
        Export:runExport({ off_book_path }, { force = true, silent = true })
        local cloud_snap_survived_next = store.tomedown.exports[off_book_path].canvas_cloud_snap ~= nil
            and store.tomedown.exports[off_book_path].canvas_cloud_snap.nodes["td-note-1"].g == cloud_snap_v1_d

        local final_canvas = json_mod.decode(T.readFile(off_cpath))
        local by_final, final_edges = {}, {}
        for __, n in ipairs(final_canvas.nodes) do by_final[n.id] = n end
        for __, e in ipairs(final_canvas.edges) do final_edges[e.id] = true end
        T.check(by_pull["td-note-9"] ~= nil and by_pull["td-note-9"].text == "⚠ Old card"
            and by_pull["obs-local-1"] ~= nil
            and by_pull["td-note-4"] == nil
            and rec_after_pull.canvas_snap.nodes["td-note-9"] ~= nil
            and rec_after_pull.canvas_snap.nodes["td-note-9"].kept == true
            and by_final["td-note-9"] ~= nil and by_final["obs-local-1"] ~= nil
            and by_final["td-note-4"] == nil and final_edges["obs-e-local"] == true,
            "4h.79b: pulled merge keeps never-uploaded local nodes and edges, cloud deletion wins")

        -- 4h.79c: a pulled export with no uploaded anchor must not read a node
        -- that only this device has as deleted in the cloud copy
        store.tomedown.exports[off_book_path].canvas_cloud_snap = nil
        local cloud_ed2 = json_mod.decode(cloud_v1_str)
        for __, n in ipairs(cloud_ed2.nodes) do
            if n.id == "td-note-2" then n.text = "Obsidian B2" end
        end
        local cloud_ed2_str = Handwritten.encodeCanvas(cloud_ed2)
        Export.fetchRemote = function(_, _, p)
            if p:sub(-7) == ".canvas" then return cloud_ed2_str, nil end
            return nil, "absent"
        end
        Export.book_cache = nil
        Export:runExport({ off_book_path }, { force = true, silent = true })
        local by_no_anchor = {}
        for __, n in ipairs(json_mod.decode(T.readFile(off_cpath)).nodes) do
            by_no_anchor[n.id] = n
        end
        T.check(by_no_anchor["td-note-3"] ~= nil and by_no_anchor["td-note-1"] ~= nil
            and store.tomedown.exports[off_book_path].canvas_snap.nodes["td-note-3"] ~= nil,
            "4h.79c: pulled export without uploaded anchor keeps offline-exported nodes")

        -- 4h.79d: the same flag keeps pending nodes and only the edges whose
        -- endpoints survive; an edge to a missing node is still dropped
        local kd_base = { nodes = { {
            id = "td-note-1", type = "text", text = "A",
            x = 0, y = 0, width = 10, height = 10,
        } }, edges = {} }
        local kd_fresh = {
            nodes = {
                { id = "td-note-1", type = "text", text = "A", x = 0, y = 0, width = 10, height = 10 },
                { id = "td-note-2", type = "text", text = "B", x = 20, y = 0, width = 10, height = 10 },
                { id = "td-note-3", type = "text", text = "C", x = 40, y = 0, width = 10, height = 10 },
            },
            edges = {
                { id = "td-e-1-2", fromNode = "td-note-1", toNode = "td-note-2" },
                { id = "td-e-2-3", fromNode = "td-note-2", toNode = "td-note-3" },
                { id = "td-e-3-4", fromNode = "td-note-3", toNode = "td-note-4" },
            },
        }
        local kd_snap = {
            nodes = {
                ["td-note-1"] = { d = "a" },
                ["td-note-2"] = { d = "b", ug = true },
                ["td-note-3"] = { d = "c", kept = true },
            },
            edges = {},
        }
        local kd_m = Handwritten.mergeCanvas(Handwritten.encodeCanvas(kd_base), kd_fresh, kd_snap,
            { keep_unsynced_local = true })
        local kd_ids, kd_edges = {}, {}
        for __, n in ipairs(kd_m.nodes) do kd_ids[n.id] = n end
        for __, e in ipairs(kd_m.edges) do kd_edges[e.id] = true end
        T.check(kd_ids["td-note-2"] and kd_ids["td-note-2"].text == "B"
            and kd_ids["td-note-3"] and kd_edges["td-e-1-2"] and kd_edges["td-e-2-3"]
            and not kd_edges["td-e-3-4"],
            "4h.79d: keep_unsynced_local keeps pending nodes and their edges only")

        -- 4h.79e: a node the user deleted in Obsidian is absent from BOTH the
        -- local canvas and the cloud base; a missing anchor must not undo that
        local kd_del, kd_del_snap = Handwritten.mergeCanvas(
            Handwritten.encodeCanvas(kd_base), kd_fresh, kd_snap, {
                local_canvas = Handwritten.encodeCanvas({ nodes = {
                    { id = "td-note-1", type = "text", text = "A", x = 0, y = 0, width = 10, height = 10 },
                }, edges = {} }),
                local_snap = kd_snap,
                cloud_snap = nil,
                keep_unsynced_local = true,
            })
        local kd_del_ids = {}
        for __, n in ipairs(kd_del.nodes) do kd_del_ids[n.id] = true end
        T.check(kd_del_ids["td-note-1"] and not kd_del_ids["td-note-2"]
            and not kd_del_ids["td-note-3"]
            and kd_del_snap.nodes["td-note-2"] ~= nil,
            "4h.79e: keep_unsynced_local does not resurrect nodes missing from the local canvas")

        -- 4h.79f: the companion card-ink node follows the passage card the
        -- user dragged in Obsidian, and records the shifted geometry
        local ci_fresh = { nodes = {
            { id = "td-quote-1", type = "file", file = "B.md", subpath = "#^hl1",
              x = 10, y = 10, width = 300, height = 200 },
            { id = "td-cardink-1", type = "file", file = "d/board-1.svg",
              x = 10, y = 120, width = 300, height = 90 },
        }, edges = {} }
        local _, ci_snap = Handwritten.mergeCanvas(nil, ci_fresh, nil)
        local ci_base = { nodes = {
            { id = "td-quote-1", type = "file", file = "B.md", subpath = "#^hl1",
              x = 410, y = 60, width = 300, height = 200 },
            { id = "td-cardink-1", type = "file", file = "d/board-1.svg",
              x = 10, y = 120, width = 300, height = 90 },
        }, edges = {} }
        local ci_merged, ci_new_snap = Handwritten.mergeCanvas(
            Handwritten.encodeCanvas(ci_base), ci_fresh, ci_snap)
        local by_ci = {}
        for __, n in ipairs(ci_merged.nodes) do by_ci[n.id] = n end
        T.check(by_ci["td-quote-1"].x == 410 and by_ci["td-quote-1"].y == 60
            and by_ci["td-cardink-1"].x == 410 and by_ci["td-cardink-1"].y == 170
            and ci_new_snap.nodes["td-cardink-1"].g == "410,170,300,90",
            "4h.79f: card-ink companion follows the dragged passage card")

        -- 4h.79g: dragging both the passage card and its card-ink manually in
        -- the same session keeps the user's card-ink position (no extra dx/dy)
        do
            local ci_both_base = { nodes = {
                { id = "td-quote-1", type = "file", file = "B.md", subpath = "#^hl1",
                  x = 410, y = 60, width = 300, height = 200 },
                { id = "td-cardink-1", type = "file", file = "d/board-1.svg",
                  x = 900, y = 500, width = 300, height = 90 },
            }, edges = {} }
            local ci_both_merged, ci_both_snap = Handwritten.mergeCanvas(
                Handwritten.encodeCanvas(ci_both_base), ci_fresh, ci_snap)
            local by_cib = {}
            for __, n in ipairs(ci_both_merged.nodes) do by_cib[n.id] = n end
            T.check(by_cib["td-quote-1"].x == 410 and by_cib["td-quote-1"].y == 60
                and by_cib["td-cardink-1"].x == 900 and by_cib["td-cardink-1"].y == 500
                and ci_both_snap.nodes["td-cardink-1"].ug == true,
                "4h.79g: manually moved card-ink is not shifted again by its card's dx/dy")

            -- 4h.79h: an erased/kept card-ink (absent from fresh) does not drift by dx/dy
            local ci_kept_base = { nodes = {
                { id = "td-quote-1", type = "file", file = "B.md", subpath = "#^hl1",
                  x = 410, y = 60, width = 300, height = 200 },
                { id = "td-cardink-1", type = "file", file = "d/board-1.svg",
                  x = 410, y = 170, width = 300, height = 90, color = "#ff0000" },
            }, edges = {} }
            local ci_no_ink_fresh = { nodes = {
                { id = "td-quote-1", type = "file", file = "B.md", subpath = "#^hl1",
                  x = 10, y = 10, width = 300, height = 200 },
            }, edges = {} }
            local ci_kept_merged = Handwritten.mergeCanvas(
                Handwritten.encodeCanvas(ci_kept_base), ci_no_ink_fresh, ci_new_snap)
            local by_cik = {}
            for __, n in ipairs(ci_kept_merged.nodes) do by_cik[n.id] = n end
            T.check(by_cik["td-cardink-1"] and by_cik["td-cardink-1"].x == 410
                and by_cik["td-cardink-1"].y == 170,
                "4h.79h: kept card-ink removed from fresh does not double-shift")
        end

        Export.getLocalDir = saved_e_getdir
        Export.getServer = saved_e_getsrv
        Export.fetchRemote = saved_e_fetch
        Export.cloudBase = saved_e_cbase
        Export.showProgress = saved_e_showp
        Export.closeProgress = saved_e_closep
        Export.finishDeferredFlush = saved_e_fin
        Export.markPendingUploads = saved_e_mpend
        Export.uploadPaths = saved_e_upaths
        store.tomedown.dir = saved_ex_dir
        store.tomedown.exports = saved_ex_rec
        store.tomedown.cloud_base = saved_ex_cb
        store.tomedown.upload = saved_ex_up
        store.tomedown.preserve = saved_ex_pr
        store.tomedown.cloud_merge = saved_ex_cm
        shared.setBoardCanvas(saved_ex_cv)

        T.check(snap_after_offline_has_c and cloud_snap_still_no_c
            and by_pull["td-note-3"] ~= nil
            and by_pull["td-note-1"] and by_pull["td-note-1"].x == 60
            and rec_after_pull.canvas_snap.nodes["td-note-1"].ug == nil
            and by_pull["td-note-2"] and by_pull["td-note-2"].text == "Obsidian B"
            and cloud_snap_survived_pull and cloud_snap_survived_next,
            "4h.79: runExport with pulled=true uses canvas_cloud_snap as base and preserves it across subsequent exports")

        -- 4h.80: reconcilePending keeps cards added & moved offline and carries local flags
        local rp_dir = bd_root .. "/reconcile_offline_test"
        util.makePath(rp_dir)
        local rp_cv = rp_dir .. "/BookRP.canvas"
        -- Online v1: A(0), B(400) -> s1
        -- Offline local: A(50), B(400), C(800) -> soff (with a pre-existing local uc flag on B)
        local rp_off_str, rp_soff = mkMerge(f1, mkBuild({ mkNote(1, 50), nB, nC }, link12), s1)
        rp_soff.nodes["td-note-2"].uc = true
        writeBytes(rp_cv, rp_off_str)
        -- Cloud edited in Obsidian (descended from f1): B moved to x=900, custom node added
        local rp_remote_tbl = json_mod.decode(f1)
        rp_remote_tbl.nodes[2].x = 900
        rp_remote_tbl.nodes[#rp_remote_tbl.nodes + 1] = {
            id = "obsidian-custom-1", type = "text", text = "from obsidian",
            x = 1200, y = 0, width = 200, height = 100,
        }
        local rp_remote_str = Handwritten.encodeCanvas(rp_remote_tbl)
        local saved_rp_ex = store.tomedown.exports
        store.tomedown.exports = {
            ["/books/BookRP.epub"] = {
                base = "BookRP",
                canvas_snap = rp_soff,
                canvas_cloud_snap = util.tableDeepCopy(s1),
                canvas_disk = md5_fn(rp_off_str),
            },
        }
        local rp_up = setmetatable({
            cloudBase = function() return { ["BookRP.canvas"] = md5_fn(f1) } end,
            fetchRemote = function() return rp_remote_str, nil end,
        }, { __index = Upload })
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local rp_ready, rp_held = rp_up:reconcilePending({ name = "dav-rp" }, { rp_cv }, rp_dir)
        local rp_merged = json_mod.decode(T.readFile(rp_cv))
        local by_rp = {}
        for __, n in ipairs(rp_merged.nodes) do by_rp[n.id] = n end
        local rp_rec = store.tomedown.exports["/books/BookRP.epub"]
        local rp_ok = #rp_ready == 1 and #rp_held == 0
            and by_rp["td-note-3"] ~= nil
            and by_rp["td-note-1"] and by_rp["td-note-1"].x == 50
            and rp_rec.canvas_snap.nodes["td-note-1"].ug == nil
            and by_rp["td-note-2"] and by_rp["td-note-2"].x == 900
            and rp_rec.canvas_snap.nodes["td-note-2"].ug == true
            and rp_rec.canvas_snap.nodes["td-note-2"].uc == true
            and by_rp["obsidian-custom-1"] ~= nil
        store.tomedown.exports = saved_rp_ex
        store.tomedown.cloud_merge = saved_cm_flag
        store.tomedown.preserve = saved_pr_flag
        T.check(rp_ok,
            "4h.80: reconcilePending keeps offline added & moved cards, preserves cloud edits, and carries local flags")

        -- 4h.80b: no uploaded canvas anchor: absence from the cloud copy must
        -- not delete pending local nodes, while cloud edits still win
        local rpb_dir = bd_root .. "/reconcile_no_cloud_snap_test"
        util.makePath(rpb_dir)
        local rpb_cv = rpb_dir .. "/BookRPB.canvas"
        -- anchor: what the last local export wrote (C included, never uploaded)
        local _, rpb_snap = mkMerge(nil, mkBuild({ mkNote(1, 0), nB, nC }))
        -- local file after an offline move of A
        local rpb_local_str = Handwritten.encodeCanvas(mkBuild({ mkNote(1, 50), nB, nC }))
        writeBytes(rpb_cv, rpb_local_str)
        local rpb_remote = json_mod.decode(f1)
        rpb_remote.nodes[2].x = 900
        local rpb_remote_str = Handwritten.encodeCanvas(rpb_remote)
        local saved_rpb_ex = store.tomedown.exports
        store.tomedown.exports = {
            ["/books/BookRPB.epub"] = {
                base = "BookRPB",
                canvas_snap = rpb_snap,
                canvas_disk = md5_fn(rpb_local_str),
            },
        }
        local rpb_up = setmetatable({
            cloudBase = function() return { ["BookRPB.canvas"] = md5_fn(f1) } end,
            fetchRemote = function() return rpb_remote_str, nil end,
        }, { __index = Upload })
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local rpb_ready, rpb_held = rpb_up:reconcilePending({ name = "dav-rpb" }, { rpb_cv }, rpb_dir)
        local rpb_merged = json_mod.decode(T.readFile(rpb_cv))
        local by_rpb = {}
        for __, n in ipairs(rpb_merged.nodes) do by_rpb[n.id] = n end
        T.check(#rpb_ready == 1 and #rpb_held == 0
            and by_rpb["td-note-3"] ~= nil
            and by_rpb["td-note-1"] and by_rpb["td-note-1"].x == 50
            and by_rpb["td-note-2"] and by_rpb["td-note-2"].x == 900,
            "4h.80b: without an uploaded anchor reconcilePending keeps pending local nodes and cloud moves")
        store.tomedown.exports = saved_rpb_ex

        -- 4h.81a: buildCanvas vault_prefix prefixes all type="file" nodes and card_svg wikilinks in text nodes
        local vp_board = {
            u = 1,
            items = {
                { id = 1, kind = "quote", x = 0, y = 0, w = 300, h = 200, text = "Passage",
                  src = { hl_dt = "2026-01-01 10:00:00" } },
                { id = 2, kind = "note", x = 400, y = 0, w = 200, h = 100, text = "Sticky" },
                { id = 3, kind = "ink", x = 0, y = 300, strokes = { { points = { { x = 0, y = 0 }, { x = 50, y = 50 } } } } },
                { id = 4, kind = "image", x = 400, y = 300, w = 200, h = 150, text = "pic" },
                { id = 5, kind = "title", x = 0, y = -100, w = 400, h = 60, text = "Heading" },
            },
            strings = {},
        }
        local vp_ctx_base = {
            book_md_rel = "Author/Book.md",
            block_ids = true,
            hl_id_by_seed = { ["2026-01-01 10:00:00"] = "hl-abc123" },
            drawing_rel_by_id = {
                ["board-1"] = "drawings/Book/board-1.svg",
                ["board-2"] = "drawings/Book/board-2.svg",
                ["board-5"] = "drawings/Book/board-5.svg",
                ["board-ink-3"] = "drawings/Book/board-ink-3.svg",
                ["board-img-4"] = "drawings/Book/board-img-4.png",
            },
        }
        local vp_ctx_pref = util.tableDeepCopy(vp_ctx_base)
        vp_ctx_pref.vault_prefix = " /Books/KOReader/ "
        local vp_cv = Handwritten.buildCanvas(vp_board, vp_ctx_pref)
        local by_vp = {}
        for __, n in ipairs(vp_cv.nodes) do by_vp[n.id] = n end
        T.check(by_vp["td-quote-1"] and by_vp["td-quote-1"].file == "Books/KOReader/Author/Book.md"
            and by_vp["td-quote-1"].subpath == "#^hl-abc123"
            and by_vp["td-cardink-1"] and by_vp["td-cardink-1"].file == "Books/KOReader/drawings/Book/board-1.svg"
            and by_vp["td-ink-3"] and by_vp["td-ink-3"].file == "Books/KOReader/drawings/Book/board-ink-3.svg"
            and by_vp["td-image-4"] and by_vp["td-image-4"].file == "Books/KOReader/drawings/Book/board-img-4.png"
            and by_vp["td-note-2"] and by_vp["td-note-2"].text == "Sticky\n\n![[Books/KOReader/drawings/Book/board-2.svg]]"
            and by_vp["td-title-5"] and by_vp["td-title-5"].text == "# Heading\n\n![[Books/KOReader/drawings/Book/board-5.svg]]",
            "4h.81a: buildCanvas vault_prefix prefixes type=file nodes and card_svg text wikilinks")

        -- 4h.81b: detectVaultFolder walks up to .obsidian; manual setting wins over auto and strips slashes
        local obs_root = bd_root .. "/obs_vault"
        util.makePath(obs_root .. "/.obsidian")
        util.makePath(obs_root .. "/Books/KOReader")
        local no_obs_dir = bd_root .. "/plain_dir/sub"
        util.makePath(no_obs_dir)
        local saved_vf = store.tomedown.board_canvas_vault_folder
        shared.setBoardCanvasVaultFolder("")
        local det_root = shared.detectVaultFolder(obs_root)
        local det_1 = shared.detectVaultFolder(obs_root .. "/Books")
        local det_2 = shared.detectVaultFolder(obs_root .. "/Books/KOReader/")
        local det_none = shared.detectVaultFolder(no_obs_dir)
        local res_auto = shared.resolveBoardCanvasVaultFolder(obs_root .. "/Books/KOReader")
        shared.setBoardCanvasVaultFolder(" /Custom/Sub/ ")
        local manual_clean = shared.getBoardCanvasVaultFolder()
        local res_manual = shared.resolveBoardCanvasVaultFolder(obs_root .. "/Books/KOReader")
        shared.setBoardCanvasVaultFolder(saved_vf or "")
        T.check(det_root == "" and det_1 == "Books" and det_2 == "Books/KOReader"
            and det_none == "" and res_auto == "Books/KOReader"
            and manual_clean == "Custom/Sub" and res_manual == "Custom/Sub",
            "4h.81b: detectVaultFolder finds .obsidian ancestor and manual setting overrides auto with trimmed slashes")

        -- 4h.81c: mergeCanvas updates file paths on existing canvas without losing user positions or colors
        local vp_old = Handwritten.buildCanvas(vp_board, vp_ctx_base)
        local vp_m1, vp_s1 = Handwritten.mergeCanvas(nil, vp_old, nil)
        -- User moves quote node and recolors image node in Obsidian
        for __, n in ipairs(vp_m1.nodes) do
            if n.id == "td-quote-1" then n.x = 777; n.y = 888; n.color = "#112233" end
            if n.id == "td-image-4" then n.x = 555; n.color = "#445566" end
        end
        local vp_m2, vp_s2 = Handwritten.mergeCanvas(Handwritten.encodeCanvas(vp_m1), vp_cv, vp_s1)
        local by_vp2 = {}
        for __, n in ipairs(vp_m2.nodes) do by_vp2[n.id] = n end
        T.check(by_vp2["td-quote-1"].file == "Books/KOReader/Author/Book.md"
            and by_vp2["td-quote-1"].x == 777 and by_vp2["td-quote-1"].y == 888
            and by_vp2["td-quote-1"].color == "#112233"
            and by_vp2["td-image-4"].file == "Books/KOReader/drawings/Book/board-img-4.png"
            and by_vp2["td-image-4"].x == 555 and by_vp2["td-image-4"].color == "#445566"
            and by_vp2["td-ink-3"].file == "Books/KOReader/drawings/Book/board-ink-3.svg"
            and by_vp2["td-note-2"].text == "Sticky\n\n![[Books/KOReader/drawings/Book/board-2.svg]]"
            and vp_s2.nodes["td-quote-1"].ug == true and vp_s2.nodes["td-quote-1"].uc == true,
            "4h.81c: mergeCanvas updates file paths and card_svg wikilinks while preserving user positions and colors")

        -- 4h.81d: changing Folder inside the vault invalidates export hashes; saving same normalized value does not
        local Menu = require("tomedown_menu")
        local UIManager = require("ui/uimanager")
        local saved_show_ui = UIManager.show
        local saved_close_ui = UIManager.close
        local saved_ex_inv = store.tomedown.exports
        local saved_vf_d = store.tomedown.board_canvas_vault_folder
        shared.setBoardCanvasVaultFolder("")
        store.tomedown.exports = { ["/books/B.epub"] = { hash = "h1", base = "B" } }
        local shown_dlg
        UIManager.show = function(_, d) shown_dlg = d end
        UIManager.close = function() end
        local menu_obj = setmetatable({}, { __index = Menu })
        menu_obj:editBoardCanvasVaultFolder()
        -- Simulate typing " /Reading/Notes/ " and clicking Save
        shown_dlg.getInputText = function() return " /Reading/Notes/ " end
        shown_dlg.buttons[2][1].callback()
        local changed_ok = shared.getBoardCanvasVaultFolder() == "Reading/Notes"
            and store.tomedown.exports["/books/B.epub"].hash == nil
        -- Reset hash and save equivalent value with slashes: must NOT invalidate
        store.tomedown.exports["/books/B.epub"].hash = "h2"
        menu_obj:editBoardCanvasVaultFolder()
        shown_dlg.getInputText = function() return "/Reading/Notes/" end
        shown_dlg.buttons[2][1].callback()
        local unchanged_ok = store.tomedown.exports["/books/B.epub"].hash == "h2"
        UIManager.show = saved_show_ui
        UIManager.close = saved_close_ui
        store.tomedown.exports = saved_ex_inv
        shared.setBoardCanvasVaultFolder(saved_vf_d or "")
        T.check(changed_ok and unchanged_ok,
            "4h.81d: editBoardCanvasVaultFolder trims slashes and invalidates export hashes only on change")
        end)();

        (function()
        -- 4h.81e: inline quote fallback escapes leading # in quoted lines and card text ops, keeps #tag, and prefixes card_svg wikilink
        local qfb_board = {
            u = 1,
            items = {
                {
                    id = 10, kind = "quote", x = 0, y = 0, w = 300, h = 200,
                    text = "# Heading line\r\nNormal #tag\n  ## Indented\n###",
                    ops = {
                        {
                            kind = "text",
                            paras = {
                                { spans = { { t = "# Gloss heading" } } },
                                { spans = { { t = "#keep_tag and text" } } },
                            },
                        },
                    },
                },
            },
            strings = {},
        }
        local qfb_cv = Handwritten.buildCanvas(qfb_board, {
            block_ids = false,
            vault_prefix = "Books/KOReader",
            drawing_rel_by_id = { ["board-10"] = "drawings/Book/board-10.svg" },
        })
        local qfb_node = qfb_cv.nodes[1]
        local expected_qfb = "> \\# Heading line\n> Normal #tag\n>   \\## Indented\n> \\###\n\n\\# Gloss heading\n#keep_tag and text\n\n![[Books/KOReader/drawings/Book/board-10.svg]]"
        T.check(qfb_node and qfb_node.id == "td-quote-10-t" and qfb_node.type == "text"
            and qfb_node.text == expected_qfb,
            "4h.81e: inline quote fallback escapes leading # in quote lines and card text ops and prefixes card_svg")

        -- 4h.81f: missing image fallback shows file name from it.path, preserves escaped non-duplicate caption, or falls back to text/image
        local imgfb_board = {
            u = 1,
            items = {
                { id = 20, kind = "image", x = 0, y = 0, path = "/mnt/onboard/pics/map.png" },
                { id = 21, kind = "image", x = 0, y = 0, path = "C:\\imgs\\chart.jpg", text = "# Chapter chart\nDetails" },
                { id = 22, kind = "image", x = 0, y = 0, path = "/dir/same.png", text = "same.png" },
                { id = 23, kind = "image", x = 0, y = 0, text = "Caption only\n# sub" },
                { id = 24, kind = "image", x = 0, y = 0, path = "/dir/" },
            },
            strings = {},
        }
        local imgfb_cv = Handwritten.buildCanvas(imgfb_board, {})
        local by_ifb = {}
        for __, n in ipairs(imgfb_cv.nodes) do by_ifb[n.id] = n end
        T.check(by_ifb["td-image-20-t"] and by_ifb["td-image-20-t"].text == "🖼 map.png"
            and by_ifb["td-image-21-t"] and by_ifb["td-image-21-t"].text == "🖼 chart.jpg\n\n\\# Chapter chart\nDetails"
            and by_ifb["td-image-22-t"] and by_ifb["td-image-22-t"].text == "🖼 same.png"
            and by_ifb["td-image-23-t"] and by_ifb["td-image-23-t"].text == "🖼 Caption only\n\\# sub"
            and by_ifb["td-image-24-t"] and by_ifb["td-image-24-t"].text == "🖼 image",
            "4h.81f: missing image fallback uses file name from path, escapes captions, and avoids duplicate labels")

        -- 4h.81g: per-book Folder inside the vault override isolates book, preserves global, and clears on empty input
        local Menu = require("tomedown_menu")
        local UIManager = require("ui/uimanager")
        local saved_show_ui = UIManager.show
        local saved_close_ui = UIManager.close
        local saved_ex = store.tomedown.exports
        local saved_vf = store.tomedown.board_canvas_vault_folder
        local book_a = "/books/A.epub"
        local book_b = "/books/B.epub"
        shared.clearBookStyleOverrides(book_a)
        shared.clearBookStyleOverrides(book_b)
        shared.setBoardCanvasVaultFolder("Books/KOReader")
        store.tomedown.exports = {
            [book_a] = { hash = "ha", base = "A" },
            [book_b] = { hash = "hb", base = "B" },
        }
        local shown_dlg
        UIManager.show = function(_, d) shown_dlg = d end
        UIManager.close = function() end
        local menu_obj = setmetatable({}, { __index = Menu })
        local saved_calls = 0
        local function on_saved() saved_calls = saved_calls + 1 end
        -- Opening with no override and saving equivalent global value must NOT store override or invalidate
        menu_obj:editBoardCanvasVaultFolder(nil, book_a, on_saved)
        local prefill_ok = shown_dlg.input == "Books/KOReader"
        shown_dlg.getInputText = function() return " /Books/KOReader/ " end
        shown_dlg.buttons[2][1].callback()
        local noop_ok = shared.getBookStyleOverride(book_a, "board_canvas_vault_folder") == nil
            and store.tomedown.exports[book_a].hash == "ha"
            and saved_calls == 0
        -- Saving a distinct per-book folder stores override, leaves global & book_b untouched, invalidates only book_a
        menu_obj:editBoardCanvasVaultFolder(nil, book_a, on_saved)
        shown_dlg.getInputText = function() return " /Study/Phil/ " end
        shown_dlg.buttons[2][1].callback()
        local set_ok = shared.getBookStyleOverride(book_a, "board_canvas_vault_folder") == "Study/Phil"
            and shared.getBoardCanvasVaultFolder(book_a) == "Study/Phil"
            and shared.getBoardCanvasVaultFolder() == "Books/KOReader"
            and shared.getBoardCanvasVaultFolder(book_b) == "Books/KOReader"
            and shared.resolveBoardCanvasVaultFolder(bd_root, book_a) == "Study/Phil"
            and store.tomedown.exports[book_a].hash == nil
            and store.tomedown.exports[book_b].hash == "hb"
            and saved_calls == 1
        -- Saving empty clears per-book override back to global and invalidates only book_a
        store.tomedown.exports[book_a].hash = "ha2"
        menu_obj:editBoardCanvasVaultFolder(nil, book_a, on_saved)
        shown_dlg.getInputText = function() return "   " end
        shown_dlg.buttons[2][1].callback()
        local clear_ok = shared.getBookStyleOverride(book_a, "board_canvas_vault_folder") == nil
            and shared.getBoardCanvasVaultFolder(book_a) == "Books/KOReader"
            and store.tomedown.exports[book_a].hash == nil
            and store.tomedown.exports[book_b].hash == "hb"
            and saved_calls == 2
        shared.clearBookStyleOverrides(book_a)
        shared.clearBookStyleOverrides(book_b)
        UIManager.show = saved_show_ui
        UIManager.close = saved_close_ui
        store.tomedown.exports = saved_ex
        shared.setBoardCanvasVaultFolder(saved_vf or "")
        T.check(prefill_ok and noop_ok and set_ok and clear_ok,
            "4h.81g: per-book board_canvas_vault_folder override isolates book, skips noop global save, and clears on empty")
        end)()

        package.preload["ffi/sha2"] = prev_preload
        package.loaded["ffi/sha2"] = prev_loaded
        end)()

        store["inkaway_library_dir"] = saved_lib_dir
        package.preload["ffi/sha2"] = saved_sha2_preload
        package.loaded["ffi/sha2"] = saved_sha2_loaded
    end

    T.rmrf(INK_WORK)
end

-- 4h.90: board in note "off", "Handwritten notes" off with a board, canvas scale
do
    local BookList = require("ui/widget/booklist")
    local root = DataStorage:getSettingsDir() .. "/test_board_modes"
    T.rmrf(root)
    local out_dir, book = root .. "/vault", root .. "/Modes.epub"
    local board_path = root .. "/lib/Boards/Modes.inkaway"
    local image_path = root .. "/lib/photo.png"
    util.makePath(out_dir)
    writeBytes(book, "dummy epub")
    writeBytes(image_path, "\137PNG\r\n\26\nphoto")
    writeBytes(book .. ".sdr/inkaway.lua",
        'return {["items"]={},["board"]="' .. board_path .. '"}\n')
    writeBytes(board_path, 'return { kind="board", v=1,\n'
        .. ' book={ md5="modesmd5", title="Modes" }, board={ u=1, strings={} }, items={\n'
        .. ' { id=1, k="quote", x=0, y=0, w=300, h=200, t="Board only passage",\n'
        .. '   src={ md5="modesmd5" }, ops={ { kind="ink", pts={10,10,80,30} } } },\n'
        .. ' { id=2, k="note", x=400, y=0, w=300, h=200, t="Sticky typed",\n'
        .. '   ops={ { kind="ink", pts={5,5,50,50} } } },\n'
        .. ' { id=3, k="image", x=0, y=300, w=200, h=200, path="' .. image_path .. '" },\n'
        .. ' { id=4, k="ink", x=0, y=700, ops={ { kind="ink", pts={0,0,60,60} } } },\n'
        .. '} }\n')
    BookList.registry[book] = {
        partial_md5_checksum = "modesmd5",
        doc_props = { display_title = "Modes", authors = "Tester" },
        annotations = {
            { datetime = "2026-01-01 10:00:00", drawer = "lighten", text = "Plain highlight", pageno = 1 },
            { datetime = "2026-01-01 11:00:00", drawer = "pencil", pageno = 2, note = "Loose scribble",
              strokes = { { points = { { x = 1, y = 1 }, { x = 9, y = 9 } } } } },
        },
    }

    local saved_store = store.tomedown
    local names = { "getLocalDir", "getServer", "showProgress", "closeProgress", "finishDeferredFlush" }
    local saved = {}
    for __, n in ipairs(names) do saved[n] = Export[n] end
    Export.getLocalDir = function() return out_dir end
    Export.getServer = function() return nil end
    Export.showProgress = function() end
    Export.closeProgress = function() end
    Export.finishDeferredFlush = function() end

    -- every scenario starts from an empty vault
    local function export(settings)
        T.rmrf(out_dir)
        util.makePath(out_dir)
        store.tomedown = { dir = out_dir, exports = {}, upload = false,
            inkaway_library_dir = saved_store and saved_store.inkaway_library_dir }
        for k, v in pairs(settings) do store.tomedown[k] = v end
        Export.book_cache = nil
        local built = Export:buildBook(book)
        Export.book_cache = nil
        Export:runExport({ book }, { force = true, silent = true })
        local rec = store.tomedown.exports[book]
        local base = out_dir .. "/" .. rec.base
        return built, T.readFile(base .. ".md") or "", T.readFile(base .. ".canvas")
    end
    local function has(s, needle) return s ~= nil and s:find(needle, 1, true) ~= nil end

    local built, md, canvas = export({ board_export = "off", board_canvas = true })
    T.check(built.board and built.board.hidden == true
            and not has(md, "# 📌") and not has(md, "Board only passage")
            and not has(md, "Sticky typed") and has(md, "Plain highlight")
            and has(canvas, "td-quote-1") and has(canvas, "td-note-2") and has(canvas, "td-image-3"),
        "4h.90a: board off + canvas keeps the board out of the note and in the .canvas")

    built, md, canvas = export({ board_export = "off" })
    T.check(built.board ~= nil and built.board.hidden ~= true and canvas == nil
            and has(md, "# 📌") and has(md, "Board only passage")
            and has(md, "Plain highlight"),
        "4h.90b: Off needs the .canvas, so without it the board section comes back")

    built, md = export({ include_handwritten = false })
    local drawings = {}
    for __, c in ipairs(built.board and built.board.cards or {}) do
        if c.kind == "image" then
            Handwritten.ensureDrawings(built, out_dir, "drawings", {})
            drawings[#drawings + 1] = c.drawing_vault_rel
        end
    end
    local svg_count = 0
    for entry in lfs.dir(out_dir .. "/drawings") do
        if entry:match("%.svg$") then svg_count = svg_count + 1 end
    end
    T.check(has(md, "# 📌") and has(md, "Board only passage") and has(md, "Sticky typed")
            and not has(md, ".svg") and svg_count == 0 and not has(md, "Loose scribble")
            and #drawings == 1 and has(md, ".png")
            and lfs.attributes(out_dir .. "/" .. drawings[1], "mode") == "file",
        "4h.90c: Handwritten notes off keeps board text and images, drops the ink")

    local function noteGeometry(scale)
        store.tomedown.board_canvas = true
        shared.setBookStyleOverride(book, "board_canvas_scale", scale)
        Export.book_cache = nil
        Export:runExport({ book }, { force = true, silent = true })
        local path = out_dir .. "/" .. store.tomedown.exports[book].base .. ".canvas"
        local data = require("json").decode(T.readFile(path))
        for __, n in ipairs(data.nodes) do
            if n.id == "td-note-2" then
                return table.concat({ n.x, n.y, n.width, n.height }, ",")
            end
        end
    end
    export({ board_canvas = true })
    local half, double = noteGeometry(0.5), noteGeometry(2)
    local global = noteGeometry(nil)
    T.check(half == "200,0,150,100" and double == "800,0,600,400" and global == "400,0,300,200",
        "4h.90d: per-book canvas scale changes node geometry, following global restores it: "
            .. tostring(half) .. " / " .. tostring(double) .. " / " .. tostring(global))

    -- 4h.90e: cleanHandwritten preserves board_label through buildBook into # 📌 Board alt text
    local _, md_img_lbl = export({})
    T.check(has(md_img_lbl, "![photo.png](") and not has(md_img_lbl, "![Card]("),
        "4h.90e: exported # 📌 Board uses image filename alt text instead of generic Card")

    -- 4h.90f: decodeCanvas handles KOReader LuaJSON callable table, UTF-8 BOM,
    -- json.util.null function sentinel, and empty array metatable round-trip
    do
        local jmod = require("json")
        local saved_util = jmod.util
        local null_fn = function() end
        jmod.util = { null = null_fn }
        local orig_mt = getmetatable(jmod.decode)
        local wrapped_dec = setmetatable({}, {
            __call = function(_, s)
                local res = orig_mt.__call(jmod.decode, s)
                if type(res) == "table" and type(res.nodes) == "table" and res.nodes[1] then
                    res.nodes[1].color = null_fn
                    res.nodes[1].tags = setmetatable({}, {})
                end
                return res
            end,
        })
        local saved_dec = jmod.decode
        jmod.decode = wrapped_dec
        local bom_canvas = "\239\187\191"
            .. '{"nodes":[{"id":"user-1","type":"text","x":1,"y":2,"width":100,"height":80,"text":"hi"}],"edges":[]}'
        local m_bom, _, info_bom = Handwritten.mergeCanvas(bom_canvas, { nodes = {}, edges = {} }, nil)
        local enc_bom = m_bom and Handwritten.encodeCanvas(m_bom) or ""
        jmod.decode = saved_dec
        jmod.util = saved_util
        T.check(type(jmod.decode) == "table"
            and info_bom and info_bom.invalid_json == false
            and m_bom and #m_bom.nodes == 1
            and m_bom.nodes[1].color == nil
            and has(enc_bom, '"tags":[]'),
            "4h.90f: decodeCanvas accepts callable-table json.decode, BOM, json.util.null, and empty array metatable")
    end

    -- 4h.91: canvas backups, unreachable board, emptied note
    do
        local ann = BookList.registry[book].annotations
        local function run()
            Export.book_cache = nil
            Export:runExport({ book }, { silent = true })
        end
        local function file(ext)
            return out_dir .. "/" .. store.tomedown.exports[book].base .. ext
        end
        local function addCard(name)
            local s = T.readFile(file(".canvas"))
            writeBytes(file(".canvas"), (s:gsub('%],\n  "edges":', ',\n {"id":"' .. name
                .. '","type":"text","x":1,"y":1,"width":90,"height":60,"text":"' .. name
                .. '"}\n ],\n "edges":', 1)))
        end
        local function holds(ext, needle) return has(T.readFile(file(ext)), needle) end

        export({ board_canvas = true })
        addCard("obs-plain"); run()
        T.check(not holds(".canvas", "obs-plain") and holds(".canvas.bak.1", "obs-plain"),
            "4h.91a: preserve off keeps a safety copy of an edited .canvas")

        export({ board_canvas = true, preserve = true })
        addCard("obs-kept"); run()
        store.tomedown.preserve = false; run(); run()
        local parked = not holds(".canvas", "obs-kept") and holds(".canvas.bak", "obs-kept")
        addCard("obs-while-off")
        store.tomedown.preserve = true; run()
        T.check(parked and holds(".canvas", "obs-kept")
                and holds(".canvas.bak.1", "obs-while-off"),
            "4h.91b: preserve on/off/on brings the parked .canvas back")
        local s = T.readFile(file(".canvas"))
        writeBytes(file(".canvas"), (s:gsub(',\n%s*%{"id":"obs%-kept"[^\n]*%}', "")))
        run()
        store.tomedown.preserve = false; run()
        store.tomedown.preserve = true; run()
        T.check(not holds(".canvas", "obs-kept"),
            "4h.91c: a card deleted before the next off/on cycle stays deleted")

        export({ board_canvas = true })
        local before = T.readFile(file(".canvas"))
        os.rename(board_path, board_path .. ".away"); run()
        T.check(T.readFile(file(".canvas")) == before,
            "4h.91d: an unreachable board leaves the .canvas alone")
        os.rename(board_path .. ".away", board_path)

        export({})
        writeBytes(file(".md"), T.readFile(file(".md")) .. "\nTYPED BY HAND\n")
        os.rename(book .. ".sdr/inkaway.lua", book .. ".sdr/inkaway.off")
        BookList.registry[book].annotations = {}
        run()
        T.check(holds(".md.bak.1", "TYPED BY HAND"),
            "4h.91e: emptying a note with preserve off keeps a safety copy")
        os.rename(book .. ".sdr/inkaway.off", book .. ".sdr/inkaway.lua")
        BookList.registry[book].annotations = ann

        -- 4h.92a: writeCanvas with invalid JSON must write safety copy to .bak.1, never clobber parked .bak
        export({ board_canvas = true, preserve = true })
        addCard("obs-parked-safe"); run()
        store.tomedown.preserve = false; run()
        local bad_ok, _, _, bad_info = Handwritten.writeCanvas(
            file(".canvas"), "{corrupt cloud json!!!", { nodes = {}, edges = {} }, nil)
        T.check(not bad_ok and bad_info and bad_info.invalid_json == true
                and holds(".canvas.bak", "obs-parked-safe")
                and holds(".canvas.bak.1", "{corrupt cloud json!!!"),
            "4h.92a: writeCanvas invalid JSON backs up to .bak.1 without overwriting parked .canvas.bak")

        -- 4h.92b: renamed book (record.base ~= book.base) moves .canvas and parked .canvas.bak to new base
        export({ board_canvas = true, preserve = true })
        addCard("obs-rename-parked"); run()
        store.tomedown.preserve = false; run()
        local old_base_b = store.tomedown.exports[book].base
        store.tomedown.folder_layout = "author"; run()
        local new_base_b = store.tomedown.exports[book].base
        local moved_while_off = new_base_b ~= old_base_b
            and lfs.attributes(out_dir .. "/" .. old_base_b .. ".canvas", "mode") == nil
            and lfs.attributes(out_dir .. "/" .. old_base_b .. ".canvas.bak", "mode") == nil
            and holds(".canvas.bak", "obs-rename-parked")
        store.tomedown.preserve = true; run()
        T.check(moved_while_off and holds(".canvas", "obs-rename-parked"),
            "4h.92b: renaming a book moves .canvas and parked .canvas.bak so preserve on restores it")

        -- 4h.92c: renamed book with preserve ON carries active edited .canvas to new base
        export({ board_canvas = true, preserve = true })
        addCard("obs-rename-live")
        local old_base_c = store.tomedown.exports[book].base
        store.tomedown.folder_layout = "author"; run()
        local new_base_c = store.tomedown.exports[book].base
        T.check(new_base_c ~= old_base_c
                and lfs.attributes(out_dir .. "/" .. old_base_c .. ".canvas", "mode") == nil
                and holds(".canvas", "obs-rename-live"),
            "4h.92c: renaming a book with preserve ON carries edited .canvas to new base")

        -- 4h.92d: renameBookToTemplate moves .canvas and parked .canvas.bak alongside .md
        local Menu = require("tomedown_menu")
        export({ board_canvas = true, preserve = true })
        addCard("obs-tpl-parked"); run()
        store.tomedown.preserve = false; run()
        local old_base_d = store.tomedown.exports[book].base
        store.tomedown.filename_template = "%A"
        local rename_host = setmetatable({
            getLocalDir = function() return out_dir end,
            buildBook = function(_, f, live)
                Export.book_cache = nil
                return Export:buildBook(f, live)
            end,
            runExport = function(_, files, opts)
                Export.book_cache = nil
                return Export:runExport(files, opts)
            end,
        }, { __index = Menu })
        rename_host:renameBookToTemplate(book)
        local new_base_d = store.tomedown.exports[book].base
        local tpl_moved = new_base_d ~= old_base_d
            and lfs.attributes(out_dir .. "/" .. old_base_d .. ".canvas", "mode") == nil
            and lfs.attributes(out_dir .. "/" .. old_base_d .. ".canvas.bak", "mode") == nil
            and holds(".canvas.bak", "obs-tpl-parked")
        store.tomedown.preserve = true; run()
        T.check(tpl_moved and holds(".canvas", "obs-tpl-parked"),
            "4h.92d: renameBookToTemplate moves .canvas and parked .canvas.bak to new template name")

        -- 4h.92e: legacy beta record without canvas_preserved parks edited canvas when preserve goes off
        export({ board_canvas = true, preserve = true })
        addCard("obs-legacy-beta"); run()
        store.tomedown.exports[book].canvas_preserved = nil
        store.tomedown.preserve = false; run()
        local legacy_parked = not holds(".canvas", "obs-legacy-beta")
            and holds(".canvas.bak", "obs-legacy-beta")
        store.tomedown.preserve = true; run()
        T.check(legacy_parked and holds(".canvas", "obs-legacy-beta"),
            "4h.92e: legacy record without canvas_preserved parks and restores edited .canvas on off/on")

        -- 4h.92f: legacy beta record without canvas_preserved and unzoned .md still parks edited .canvas
        export({ board_canvas = true, preserve = true })
        addCard("obs-legacy-nomd"); run()
        writeBytes(file(".md"), "# Plain note without zone markers\n")
        store.tomedown.exports[book].canvas_preserved = nil
        store.tomedown.preserve = false; run()
        local legacy_nomd_parked = holds(".canvas.bak", "obs-legacy-nomd")
        store.tomedown.preserve = true; run()
        T.check(legacy_nomd_parked and holds(".canvas", "obs-legacy-nomd"),
            "4h.92f: legacy record without canvas_preserved parks edited .canvas even if .md has no zone")

        -- 4h.92g: legacy beta record from preserve=false creates no spurious backup
        export({ board_canvas = true, preserve = false })
        store.tomedown.exports[book].canvas_preserved = nil
        run()
        T.check(lfs.attributes(file(".canvas.bak"), "mode") == nil
                and lfs.attributes(file(".canvas.bak.1"), "mode") == nil,
            "4h.92g: legacy preserve=false record creates no spurious .canvas.bak or .bak.1")

        -- 4h.92h: reconcilePending sets canvas_preserved=true so folded cloud edits survive later preserve=false
        local Upload = require("tomedown_upload")
        local md5_mod = require("ffi/sha2").md5
        export({ board_canvas = true, preserve = false })
        local plain_cv = T.readFile(file(".canvas"))
        local cloud_cv = (plain_cv:gsub('%],\n  "edges":',
            ',\n    {"id":"obs-from-cloud","type":"text","x":5,"y":5,"width":100,"height":60,"text":"obs-from-cloud"}\n  ],\n  "edges":', 1))
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local rec_up1 = setmetatable({
            cloudBase = function() return {} end,
            fetchRemote = function() return cloud_cv, nil end,
        }, { __index = Upload })
        local r1, h1 = rec_up1:reconcilePending({ name = "dav-92h" }, { file(".canvas") }, out_dir)
        local preserved_after_rec = store.tomedown.exports[book].canvas_preserved == true
        store.tomedown.preserve = false; run()
        T.check(#r1 == 1 and #h1 == 0 and preserved_after_rec
                and holds(".canvas.bak", "obs-from-cloud"),
            "4h.92h: reconcilePending marks canvas_preserved=true so cloud edits park when preserve turns off")

        -- 4h.92i: reconcilePending folds parked .canvas.bak with cloud edits and clears canvas_parked
        export({ board_canvas = true, preserve = true })
        addCard("obs-parked-local"); run()
        local base_cv_92i = T.readFile(file(".canvas"))
        store.tomedown.preserve = false; run()
        local cloud_cv_92i = (base_cv_92i:gsub('%],\n  "edges":',
            ',\n    {"id":"obs-cloud-92i","type":"text","x":20,"y":20,"width":100,"height":60,"text":"obs-cloud-92i"}\n  ],\n  "edges":', 1))
        -- simulate cloud copy that never had obs-parked-local
        cloud_cv_92i = (cloud_cv_92i:gsub(',\n%s*%{"id":"obs%-parked%-local"[^\n]*%}', ""))
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local rec_up2 = setmetatable({
            cloudBase = function() return { [store.tomedown.exports[book].base .. ".canvas"] = md5_mod("older") } end,
            fetchRemote = function() return cloud_cv_92i, nil end,
        }, { __index = Upload })
        local r2, h2 = rec_up2:reconcilePending({ name = "dav-92i" }, { file(".canvas") }, out_dir)
        T.check(#r2 == 1 and #h2 == 0
                and holds(".canvas", "obs-cloud-92i")
                and holds(".canvas", "obs-parked-local")
                and store.tomedown.exports[book].canvas_parked == nil
                and store.tomedown.exports[book].canvas_preserved == true,
            "4h.92i: reconcilePending merges parked .canvas.bak with cloud edits and clears canvas_parked")

        -- 4h.92k: reconcilePending with parked .canvas.bak and unchanged cloud copy (ours=true)
        -- still restores parked canvas before uploading (never pushes plain canvas over cloud)
        export({ board_canvas = true, preserve = true })
        addCard("obs-parked-ours"); run()
        local uploaded_cv_92k = T.readFile(file(".canvas"))
        store.tomedown.preserve = false; run()
        store.tomedown.cloud_merge = true
        store.tomedown.preserve = true
        local rec_up3 = setmetatable({
            cloudBase = function() return { [store.tomedown.exports[book].base .. ".canvas"] = md5_mod(uploaded_cv_92k) } end,
            fetchRemote = function() return uploaded_cv_92k, nil end,
        }, { __index = Upload })
        local r3, h3 = rec_up3:reconcilePending({ name = "dav-92k" }, { file(".canvas") }, out_dir)
        T.check(#r3 == 1 and #h3 == 0
                and holds(".canvas", "obs-parked-ours")
                and store.tomedown.exports[book].canvas_parked == nil
                and store.tomedown.exports[book].canvas_preserved == true,
            "4h.92k: reconcilePending restores parked .canvas.bak even when cloud copy is still ours")

        -- 4h.92j: hasBoardLink handles missing sidecar, valid sidecar without items over .old,
        -- board-only sidecar without items, corrupt sidecar falling back to .old, and board.hidden emptied note
        local saved_sidecar = T.readFile(book .. ".sdr/inkaway.lua")
        -- 1) missing sidecar
        os.remove(book .. ".sdr/inkaway.lua")
        os.remove(book .. ".sdr/inkaway.lua.old")
        local hbl_missing = Handwritten.hasBoardLink(book)
        -- 2) unlinked valid sidecar without items while .old still links board -> must NOT fall back to .old
        writeBytes(book .. ".sdr/inkaway.lua", "return { version = 1 }\n")
        writeBytes(book .. ".sdr/inkaway.lua.old", saved_sidecar)
        local hbl_unlinked_old = Handwritten.hasBoardLink(book)
        local fbp_unlinked_old = Handwritten.findBoardPath(book)
        -- 3) valid sidecar with board ONLY (no items key)
        os.remove(book .. ".sdr/inkaway.lua.old")
        writeBytes(book .. ".sdr/inkaway.lua", 'return { board = "' .. board_path .. '" }\n')
        local hbl_board_only = Handwritten.hasBoardLink(book)
        local fbp_board_only = Handwritten.findBoardPath(book)
        -- 4) corrupt sidecar falls back to .old (with unreachable board)
        writeBytes(book .. ".sdr/inkaway.lua", "return {{{ corrupt")
        writeBytes(book .. ".sdr/inkaway.lua.old", saved_sidecar)
        os.rename(board_path, board_path .. ".away")
        local hbl_corrupt_old = Handwritten.hasBoardLink(book)
        os.rename(board_path .. ".away", board_path)
        os.remove(book .. ".sdr/inkaway.lua.old")
        writeBytes(book .. ".sdr/inkaway.lua", saved_sidecar)
        -- 5) board_export="off" + board_canvas=true (book.board.hidden=true) + emptied highlights keeps .md.bak.1
        export({ board_export = "off", board_canvas = true, preserve = false })
        writeBytes(file(".md"), T.readFile(file(".md")) .. "\nTYPED IN CANVAS ONLY MODE\n")
        BookList.registry[book].annotations = {}
        run()
        local hidden_md_saved = holds(".md.bak.1", "TYPED IN CANVAS ONLY MODE")
        BookList.registry[book].annotations = ann
        T.check(hbl_missing == false
                and hbl_unlinked_old == false and fbp_unlinked_old == nil
                and hbl_board_only == true and fbp_board_only == board_path
                and hbl_corrupt_old == true
                and hidden_md_saved,
            "4h.92j: hasBoardLink sidecar/missing/.old/unlinked cases and hidden-board emptied note backup")

        -- 4h.93: Obsidian screenshot regressions (pruned SVGs for kept ⚠ cards & dead ^hl- file embeds)
        local orig_board_bytes = T.readFile(board_path)
        local empty_board_bytes = 'return { kind="board", v=1,\n'
            .. ' book={ md5="modesmd5", title="Modes" }, board={ u=1, strings={} }, items={} }\n'

        -- 4h.93a: kept ⚠ card referencing board-2.svg must keep board-2.svg on disk while unmodified ink is pruned
        export({ board_canvas = true, preserve = true })
        local cv_93a = T.readFile(file(".canvas"))
        local svg_keep = cv_93a:match("drawings/[^%]\"\\]+board%-2%.svg")
        local svg_drop = cv_93a:match("drawings/[^%]\"\\]+board%-ink%.svg")
        writeBytes(file(".canvas"), (cv_93a:gsub(
            '("id":"td%-note%-2"[^}]-"color":)"#ffec80"', '%1"6"', 1)))
        writeBytes(board_path, empty_board_bytes)
        run()
        T.check(svg_keep ~= nil and svg_drop ~= nil
                and holds(".canvas", "⚠ Sticky typed")
                and lfs.attributes(out_dir .. "/" .. svg_keep, "mode") == "file"
                and lfs.attributes(out_dir .. "/" .. svg_drop, "mode") == nil,
            "4h.93a: ensureDrawings preserves SVGs referenced by kept ⚠ canvas cards while pruning dropped ones")
        writeBytes(board_path, orig_board_bytes)

        -- 4h.93b: parked .canvas.bak referencing board-2.svg keeps board-2.svg on disk while preserve is off
        export({ board_canvas = true, preserve = true })
        local cv_93b = T.readFile(file(".canvas"))
        local svg_parked = cv_93b:match("drawings/[^%]\"\\]+board%-2%.svg")
        writeBytes(file(".canvas"), (cv_93b:gsub(
            '("id":"td%-note%-2"[^}]-"color":)"#ffec80"', '%1"6"', 1)))
        run()
        store.tomedown.preserve = false
        writeBytes(board_path, empty_board_bytes)
        run()
        T.check(svg_parked ~= nil
                and holds(".canvas.bak", "board-2.svg")
                and lfs.attributes(out_dir .. "/" .. svg_parked, "mode") == "file",
            "4h.93b: drawings referenced by parked .canvas.bak are not pruned while preserve is off")
        writeBytes(board_path, orig_board_bytes)

        -- 4h.93c: removed user-touched td-quote file node whose highlight was deleted from .md
        -- converts to a ⚠ text card with the quote instead of a broken "#^hl-..." embed
        local hl_dt_93 = BookList.registry[book].annotations[1].datetime
        local board_linked_93 = orig_board_bytes:gsub(
            'src=%{ md5="modesmd5" %}',
            'src={ md5="modesmd5", hl={ dt="' .. hl_dt_93 .. '" } }', 1)
        writeBytes(board_path, board_linked_93)
        export({ board_canvas = true, preserve = true, block_ids = true })
        local cv_93c = T.readFile(file(".canvas"))
        local had_file_subpath = has(cv_93c, '"id":"td-quote-1"') and has(cv_93c, '"subpath":"#^hl-')
        -- user drags td-quote-1 in Obsidian (user_touched = true)
        writeBytes(file(".canvas"), (cv_93c:gsub('("id":"td%-quote%-1"[^}]-"x":)%-?%d+', '%1555', 1)))
        BookList.registry[book].annotations = {}
        writeBytes(board_path, empty_board_bytes)
        run()
        local after_93c = T.readFile(file(".canvas"))
        run()
        local after_93c_2 = T.readFile(file(".canvas"))
        T.check(had_file_subpath
                and has(after_93c, '"id":"td-quote-1-t"')
                and not has(after_93c, '"subpath":"#^hl-')
                and has(after_93c, '⚠ ')
                and has(after_93c, 'Plain highlight')
                and not has(after_93c_2, '⚠ ⚠ '),
            "4h.93c: removed quote file node with deleted highlight converts to ⚠ text with quote instead of dead ^hl- embed")

        -- 4h.93d: already-broken kept file node with dead ^hl- subpath self-heals on next export
        local dec_93d = Handwritten.decodeCanvas(after_93c)
        dec_93d.nodes[#dec_93d.nodes + 1] = {
            id = "td-quote-99", type = "file",
            file = store.tomedown.exports[book].base .. ".md",
            subpath = "#^hl-deadbeef",
            x = 10, y = 10, width = 200, height = 120,
        }
        writeBytes(file(".canvas"), Handwritten.encodeCanvas(dec_93d))
        store.tomedown.exports[book].canvas_snap.nodes["td-quote-99"] = { kept = true, ug = true }
        run()
        local after_93d = T.readFile(file(".canvas"))
        T.check(has(after_93d, '"id":"td-quote-99-t"')
                and not has(after_93d, '"subpath":"#^hl-deadbeef"')
                and has(after_93d, '⚠ '),
            "4h.93d: existing kept quote file node with missing ^hl- block ID self-heals to ⚠ text")

        -- 4h.94a: deleting ONLY the highlight while keeping the passage on the board switches
        -- node id from "td-quote-1" (type="file") to "td-quote-1-t" (type="text") so Obsidian
        -- destroys the live CanvasFileNode instead of creating a corrupt file+text hybrid
        BookList.registry[book].annotations = ann
        writeBytes(board_path, board_linked_93)
        export({ board_canvas = true, preserve = false, block_ids = true })
        local cv_94_before = T.readFile(file(".canvas"))
        BookList.registry[book].annotations = {}
        run()
        local cv_94_after = T.readFile(file(".canvas"))
        T.check(has(cv_94_before, '"id":"td-quote-1","type":"file"')
                and not has(cv_94_after, '"id":"td-quote-1"')
                and has(cv_94_after, '"id":"td-quote-1-t","type":"text"')
                and not has(cv_94_after, '"subpath"'),
            "4h.94a: quote card switching file->text changes id to td-quote-1-t so Obsidian updates live")

        -- 4h.94b: with preserve=true, file->text id switch preserves user drag, color, and user edges
        -- without leaving a duplicate td-quote-1 node behind
        BookList.registry[book].annotations = ann
        writeBytes(board_path, board_linked_93)
        export({ board_canvas = true, preserve = true, block_ids = true })
        local dec_94b = Handwritten.decodeCanvas(T.readFile(file(".canvas")))
        for __, n in ipairs(dec_94b.nodes) do
            if n.id == "td-quote-1" then n.x = 555; n.color = "5" end
        end
        dec_94b.nodes[#dec_94b.nodes + 1] = {
            id = "user-94b", type = "text", text = "My link", x = 10, y = 10, width = 100, height = 60,
        }
        dec_94b.edges[#dec_94b.edges + 1] = {
            id = "user-e-94b", fromNode = "user-94b", fromSide = "right", toNode = "td-quote-1", toSide = "left",
        }
        writeBytes(file(".canvas"), Handwritten.encodeCanvas(dec_94b))
        BookList.registry[book].annotations = {}
        run()
        local dec_94b_after = Handwritten.decodeCanvas(T.readFile(file(".canvas")))
        local n94_old, n94_new, e94
        for __, n in ipairs(dec_94b_after.nodes) do
            if n.id == "td-quote-1" then n94_old = n end
            if n.id == "td-quote-1-t" then n94_new = n end
        end
        for __, e in ipairs(dec_94b_after.edges) do
            if e.id == "user-e-94b" then e94 = e end
        end
        T.check(n94_old == nil
                and n94_new ~= nil and n94_new.type == "text"
                and n94_new.x == 555 and n94_new.color == "5"
                and n94_new.file == nil and n94_new.subpath == nil
                and e94 ~= nil and e94.toNode == "td-quote-1-t",
            "4h.94b: preserve=true file->text twin switch keeps drag/color/user edges with no duplicate")

        -- 4h.94c: a [[#^hl-...]] wikilink in user notes is not mistaken for a block ID definition
        local dec_94c = Handwritten.decodeCanvas(T.readFile(file(".canvas")))
        dec_94c.nodes[#dec_94c.nodes + 1] = {
            id = "td-quote-77", type = "file",
            file = store.tomedown.exports[book].base .. ".md",
            subpath = "#^hl-feedface",
            x = 10, y = 10, width = 200, height = 100,
        }
        writeBytes(file(".canvas"), Handwritten.encodeCanvas(dec_94c))
        store.tomedown.exports[book].canvas_snap.nodes["td-quote-77"] = { kept = true, ug = true }
        local md_94c = T.readFile(file(".md"))
        writeBytes(file(".md"), (md_94c:gsub("(<!%-%- tomedown:notes %-%->\n)", "%1\nSee [[#^hl-feedface]]\n", 1)))
        run()
        local after_94c = T.readFile(file(".canvas"))
        T.check(not has(after_94c, '"id":"td-quote-77"')
                and has(after_94c, '"id":"td-quote-77-t","type":"text"')
                and not has(after_94c, '"subpath":"#^hl-feedface"'),
            "4h.94c: [[#^hl-...]] wikilink does not count as block ID definition and dead node flips to -t")

        writeBytes(board_path, orig_board_bytes)
        BookList.registry[book].annotations = ann

        -- 4h.95: handwritten note tie block-ID links and "Sketch" label for loose ink
        local hw_board = [[return { kind="board", v=1,
            book={ md5="modesmd5", title="Modes" },
            board={ u=1, strings={
                { a=1, b=4, t="first" },
                { a=1, b=5 },
                { a=4, b=5 },
            }},
            items={
                { id=1, k="quote", x=0, y=0, w=280, h=140, t="Plain highlight",
                  src={ md5="modesmd5", hl_dt="2026-01-01 10:00:00" } },
                { id=4, k="note", x=0, y=200, w=200, h=140,
                  ops={ { kind="ink", pts={ 0, 0, 40, 40 } } } },
                { id=5, k="note", x=240, y=200, w=200, h=140,
                  ops={ { kind="ink", pts={ 0, 0, 50, 20 } } } },
                { id=6, k="ink", x=0, y=400,
                  ops={ { kind="ink", pts={ 0, 0, 70, 30 } } } },
            } }]]
        writeBytes(board_path, hw_board)

        export({ block_ids = true, include_handwritten = true, board_export = "section", markdown_style = "obsidian" })
        local md_95a = T.readFile(file(".md")) or ""
        local id4 = md_95a:match("%- 📌 !%[Handwritten note%]%([^%)]*board%-4%.svg%) %^(hl%-[%w%-]+)")
        local id5 = md_95a:match("%- 📌 !%[Handwritten note%]%([^%)]*board%-5%.svg%) %^(hl%-[%w%-]+)")
        T.check(id4 ~= nil and id5 ~= nil and id4 ~= id5
                and has(md_95a, "- ↔ [[#^" .. id4 .. "|Handwritten note]]: first")
                and has(md_95a, "- ↔ [[#^" .. id5 .. "|Handwritten note]]")
                and has(md_95a, "  - ↔ [[#^" .. id5 .. "|Handwritten note]]")
                and md_95a:find("!%[Sketch%]%([^%)]*board%-ink%.svg%)") ~= nil
                and md_95a:find("!%[Handwritten note%]%([^%)]*board%-ink%.svg%)") == nil,
            "4h.95a: handwritten note ties link to each note's block ID and loose ink uses Sketch alt text")

        export({ block_ids = false, include_handwritten = true, board_export = "section", markdown_style = "obsidian" })
        local md_95b_nobid = T.readFile(file(".md")) or ""
        export({ block_ids = true, include_handwritten = true, board_export = "section", markdown_style = "standard" })
        local md_95b_std = T.readFile(file(".md")) or ""
        T.check(has(md_95b_nobid, "- ↔ “Handwritten note”: first")
                and not has(md_95b_nobid, "[[#^")
                and md_95b_nobid:find("!%[Sketch%]%([^%)]*board%-ink%.svg%)") ~= nil
                and has(md_95b_std, "- ↔ “Handwritten note”: first")
                and not has(md_95b_std, "[[#^")
                and md_95b_std:find("!%[Sketch%]%([^%)]*board%-ink%.svg%)") ~= nil,
            "4h.95b: block_ids off and Standard Markdown fall back to plain Handwritten note ties while keeping Sketch")

        export({ block_ids = true, include_handwritten = false, board_export = "section", markdown_style = "obsidian" })
        local md_95c = T.readFile(file(".md")) or ""
        T.check(has(md_95c, "- 📌 Sticky note ^" .. id4)
                and has(md_95c, "- ↔ [[#^" .. id4 .. "|Handwritten note]]: first")
                and has(md_95c, "- ↔ “Handwritten note”")
                and has(md_95c, "  - ↔ “Handwritten note”")
                and not has(md_95c, "^" .. id5)
                and not has(md_95c, "[[#^" .. id5),
            "4h.95c: Handwritten notes off links only rendered stickies and never emits dead block-ID tie links")

        export({ block_ids = true, include_handwritten = true, board_export = "inline", markdown_style = "obsidian" })
        local md_95d = T.readFile(file(".md")) or ""
        T.check(md_95d:find("!%[Sketch%]%([^%)]*board%-ink%.svg%)") ~= nil
                and has(md_95d, "✍️ Sketch"),
            "4h.95d: inline mode labels loose board ink as Sketch")

        -- 4h.95e: rewiring an unlabeled tie from note 4 to note 5 invalidates fingerprint on only_updated
        local rewire_a = [[return { kind="board", v=1,
            book={ md5="modesmd5", title="Modes" },
            board={ u=1, strings={ { a=1, b=4 } } },
            items={
                { id=1, k="quote", x=0, y=0, w=280, h=140, t="Plain highlight",
                  src={ md5="modesmd5", hl_dt="2026-01-01 10:00:00" } },
                { id=4, k="note", x=0, y=200, w=200, h=140,
                  ops={ { kind="ink", pts={ 0, 0, 40, 40 } } } },
                { id=5, k="note", x=240, y=200, w=200, h=140,
                  ops={ { kind="ink", pts={ 0, 0, 50, 20 } } } },
            } }]]
        local rewire_b = rewire_a:gsub("{ a=1, b=4 }", "{ a=1, b=5 } ", 1)
        writeBytes(board_path, rewire_a)
        export({ block_ids = true, include_handwritten = true, board_export = "section", markdown_style = "obsidian" })
        local md_ra = T.readFile(file(".md")) or ""
        writeBytes(board_path, rewire_b)
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })
        local md_rb = T.readFile(file(".md")) or ""
        T.check(has(md_ra, "- ↔ [[#^" .. id4 .. "|Handwritten note]]")
                and not has(md_ra, "- ↔ [[#^" .. id5 .. "|Handwritten note]]")
                and has(md_rb, "- ↔ [[#^" .. id5 .. "|Handwritten note]]")
                and not has(md_rb, "- ↔ [[#^" .. id4 .. "|Handwritten note]]"),
            "4h.95e: rewiring an unlabeled tie between handwritten notes invalidates fingerprint and updates link")

        writeBytes(board_path, orig_board_bytes)
        BookList.registry[book].annotations = ann
    end

    -- 4h.90g: Three Men in a Boat regression — Keep my notes ON + edited .canvas,
    -- then deleting all highlights and emptying the board updates both .md and .canvas
    -- without creating a spurious .canvas.bak, and skips on the next only_updated run
    do
        export({ board_canvas = true, preserve_books = { [book] = true } })
        local rec = store.tomedown.exports[book]
        local md_file = out_dir .. "/" .. rec.base .. ".md"
        local cv_file = out_dir .. "/" .. rec.base .. ".canvas"
        -- Reader writes a note in the preserved zone and edits the .canvas in Obsidian
        local cur_md = T.readFile(md_file)
        writeBytes(md_file, (cur_md:gsub("(<!%-%- tomedown:notes %-%->\n)", "%1\nMy personal boat note.\n", 1)))
        local cur_cv = T.readFile(cv_file)
        local edited_cv = cur_cv:gsub(
            '("id":"td%-note%-2"[^}]-"color":)"#ffec80"',
            '%1"#bee896"')
        edited_cv = edited_cv:gsub('%],\n  "edges":',
            ',\n    {"id":"obs-user-1","type":"text","x":10,"y":10,"width":120,"height":60,"text":"User card"}\n  ],\n  "edges":', 1)
        writeBytes(cv_file, edited_cv)

        -- Delete all highlights & scribbles, and clear all items from the Ink Away board
        BookList.registry[book].annotations = {}
        writeBytes(board_path, 'return { kind="board", v=1,\n'
            .. ' book={ md5="modesmd5", title="Modes" }, board={ u=1, strings={} }, items={} }\n')
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })

        local after_md = T.readFile(md_file) or ""
        local after_cv = T.readFile(cv_file) or ""
        local bak_exists = lfs.attributes(cv_file .. ".bak", "mode") == "file"
        T.check(not bak_exists
            and has(after_md, "My personal boat note.")
            and not has(after_md, "Plain highlight")
            and not has(after_md, "# 📌")
            and not has(after_cv, "td-quote-1")
            and not has(after_cv, "td-image-3")
            and has(after_cv, "obs-user-1")
            and has(after_cv, "⚠ Sticky typed"),
            "4h.90g: emptying highlights and board with Keep my notes ON updates .md and .canvas without .canvas.bak")

        -- Next only_updated run skips cleanly once both .md and .canvas match empty state
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })
        T.check(store.tomedown.last_export and store.tomedown.last_export.skipped == 1
            and store.tomedown.last_export.exported == 0,
            "4h.90h: emptied book is skipped on subsequent only_updated export")

        -- 4h.95f: flipping Keep my notes (per-book non-force or global only_updated) queues
        -- .canvas even when canvas_disk == new_digest, while unchanged same-mode exports skip it
        writeBytes(board_path, 'return { kind="board", v=1,\n'
            .. ' book={ md5="modesmd5", title="Modes" }, board={ u=1, strings={} }, items={\n'
            .. ' { id=2, k="note", x=400, y=0, w=300, h=200, t="Sticky typed" } } }\n')
        export({ board_canvas = true, preserve = true })
        local cpath_95 = out_dir .. "/" .. store.tomedown.exports[book].base .. ".canvas"
        local queued_95 = {}
        local saved_get_srv = Export.getServer
        local saved_mark_pend = Export.markPendingUploads
        local saved_upload = Export.uploadPaths
        local saved_fetch = Export.fetchRemote
        local saved_cbase = Export.cloudBase
        Export.getServer = function() return { name = "dav-95", url = "https://example.invalid/dav", type = "webdav" } end
        Export.cloudBase = function() return nil end
        Export.fetchRemote = function() return nil, "absent" end
        local function capturePush(paths)
            queued_95 = {}
            for __, p in ipairs(paths or {}) do queued_95[p] = true end
        end
        Export.markPendingUploads = function(_, paths) capturePush(paths) end
        Export.uploadPaths = function(_, _, push) capturePush(push) end
        store.tomedown.upload = true
        store.tomedown.cloud_merge = false
        -- Turning off Keep my notes in this book runs runExport({ book }, {}) without opts.force
        store.tomedown.preserve = false
        Export.book_cache = nil
        Export:runExport({ book }, { silent = true })
        local q_flip_off_nf = queued_95[cpath_95] == true
        -- Flipping preserve back on then off with only_updated (global toggle + Export new and changed)
        store.tomedown.preserve = true
        store.tomedown.exports[book].hash = nil
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })
        local q_flip_on = queued_95[cpath_95] == true
        store.tomedown.preserve = false
        store.tomedown.exports[book].hash = nil
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })
        local q_flip_off = queued_95[cpath_95] == true
        -- Same preserve=false, highlight-only change on only_updated must NOT re-upload unchanged .canvas
        store.tomedown.exports[book].hash = nil
        Export.book_cache = nil
        Export:runExport({ book }, { only_updated = true, silent = true })
        local q_same_inc = queued_95[cpath_95] == true
        Export.getServer = saved_get_srv
        Export.markPendingUploads = saved_mark_pend
        Export.uploadPaths = saved_upload
        Export.fetchRemote = saved_fetch
        Export.cloudBase = saved_cbase
        T.check(q_flip_off_nf and q_flip_on and q_flip_off and not q_same_inc,
            "4h.95f: preserve-flip exports queue .canvas even with unchanged digest; same-mode incremental skips it")
    end

    for __, n in ipairs(names) do Export[n] = saved[n] end
    BookList.registry[book] = nil
    store.tomedown = saved_store
    Export.book_cache = nil
    T.rmrf(root)
end

-- 4h.96: isInkAwayPresent checks only whether the Ink Away plugin is loaded on ui
do
    local DataStorage = require("datastorage")
    local saved_data_dir = DataStorage.data_dir
    local saved_lib_dir = store.inkaway_library_dir
    local root = saved_data_dir .. "/test_inkaway_detect"
    T.rmrf(root)
    lfs.mkdir(root)
    DataStorage.data_dir = root
    store.inkaway_library_dir = nil

    local book = root .. "/Plain.epub"
    writeBytes(book, "epub")

    T.check(Handwritten.isInkAwayPresent({}) == false
            and Handwritten.isInkAwayPresent(nil) == false,
        "4h.96a: isInkAwayPresent is false without Ink Away plugin widget")
    T.check(Handwritten.isInkAwayPresent({ { name = "inkaway" } }) == true
            and Handwritten.isInkAwayPresent({ active_widgets = { { name = "inkaway" } } }) == true
            and Handwritten.isInkAwayPresent({ inkaway = {} }) == true
            and Handwritten.isInkAwayPresent({ ["ink-away"] = {} }) == true,
        "4h.96b: isInkAwayPresent detects Ink Away widget regardless of plugin folder name")
    T.check(Handwritten.isInkAwayPresent({ { name = "otherplugin" } }) == false,
        "4h.96c: unrelated plugin widgets do not trigger Ink Away detection")

    -- Leftover folders, settings, or sidecar links without the plugin loaded stay false
    store.inkaway_library_dir = "/mnt/us/ink-custom"
    lfs.mkdir(root .. "/ink away")
    lfs.mkdir(book .. ".sdr")
    writeBytes(book .. ".sdr/inkaway.lua", 'return { board = "/tmp/boards/demo.inkaway" }\n')
    T.check(Handwritten.isInkAwayPresent({}) == false,
        "4h.96d: leftover Ink Away data, setting, or sidecar link alone does not show the plugin as loaded")

    store.inkaway_library_dir = saved_lib_dir
    DataStorage.data_dir = saved_data_dir
    T.rmrf(root)
end

-- ==========================================================================
-- 4h.97: Ink Away pre-read byte-size guard, export-session memoization,
--        deferred notebook read on cache hit, and bounded cache eviction
-- ==========================================================================
do
    local DataStorage = require("datastorage")
    local saved_data_dir = DataStorage.data_dir
    local saved_limit = Handwritten.MAX_INKAWAY_BYTES
    local root = saved_data_dir .. "/test_inkaway_guard"
    T.rmrf(root)
    lfs.mkdir(root)
    DataStorage.data_dir = root

    local bd_dir = root .. "/ink away"
    lfs.mkdir(bd_dir)
    lfs.mkdir(bd_dir .. "/Boards")
    lfs.mkdir(bd_dir .. "/Book notes")

    local small_bd = bd_dir .. "/Boards/Small.inkaway"
    local small_payload = 'return { kind = "board", v = 1, md5 = "g123", items = { { id = 1, k = "note", t = "Fast" } } }\n'
    writeBytes(small_bd, small_payload)

    Handwritten.MAX_INKAWAY_BYTES = 32
    local nil_bd, too_big_err = Handwritten.loadBoard(small_bd)
    T.check(nil_bd == nil and too_big_err == "board file too large",
        "4h.97a: loadBoard skips oversized board files before reading/compiling them")

    -- Sidecar size guard falls back to valid inkaway.lua.old when inkaway.lua exceeds limit
    local book = root .. "/GuardBook.epub"
    writeBytes(book, "epub")
    lfs.mkdir(book .. ".sdr")
    Handwritten.MAX_INKAWAY_BYTES = 96
    writeBytes(book .. ".sdr/inkaway.lua",
        'return { board = "' .. small_bd .. '", pad = "' .. string.rep("x", 120) .. '" }\n')
    writeBytes(book .. ".sdr/inkaway.lua.old",
        'return { board = "' .. small_bd .. '" }\n')
    T.check(Handwritten.hasBoardLink(book) == true,
        "4h.97b: loadInkAwaySidecar skips oversized inkaway.lua and falls back to valid inkaway.lua.old")

    -- Export-session memoization: caches within active session, reads fresh once cleared
    Handwritten.MAX_INKAWAY_BYTES = saved_limit
    Handwritten.setExportSession(true)
    local b1 = Handwritten.loadBoard(small_bd)
    writeBytes(small_bd, 'return { kind = "board", v = 1, md5 = "g123", items = { { id = 1, k = "note", t = "Updated" } } }\n')
    local b2 = Handwritten.loadBoard(small_bd)
    T.check(b1 and b2 and b1.items[1].text == "Fast" and b2.items[1].text == "Fast",
        "4h.97c: active export session memoizes normalized board per path without re-reading disk")
    Handwritten.setExportSession(false)
    local b3 = Handwritten.loadBoard(small_bd)
    T.check(b3 and b3.items[1].text == "Updated",
        "4h.97d: ending export session clears transient memoization so next call reads fresh disk data")

    -- Deferred notebook read on inkaway_cache hit + bounded per-book cache eviction (>32 books)
    local ds_stub = { readSetting = function() return "g123" end }
    local nb_file = bd_dir .. "/Book notes/CachedNb.inkaway"
    writeBytes(nb_file, 'return { pages = { { title = "Ch1", ops = { { kind = "ink", width = 2, pts = { 0, 0, 12, 12 } } } } } }\n')
    local nb_book = root .. "/NbCached.epub"
    writeBytes(nb_book, "e")
    lfs.mkdir(nb_book .. ".sdr")
    writeBytes(nb_book .. ".sdr/inkaway.lua", 'return { notes = "' .. nb_file .. '" }\n')
    local first_nb = Handwritten.collect(nb_book, ds_stub, {}, nil, nil)
    -- Lowering MAX_INKAWAY_BYTES below nb_file's size proves the second call hits
    -- inkaway_cache without calling loadLuaDataFile(nb_file)
    Handwritten.MAX_INKAWAY_BYTES = #('return { notes = "' .. nb_file .. '" }\n') + 8
    local second_nb = Handwritten.collect(nb_book, ds_stub, {}, nil, nil)
    T.check(#first_nb == 1 and #second_nb == 1 and second_nb[1].chapter == "Ch1",
        "4h.97e: inkaway_cache hit skips re-reading and re-compiling linked .inkaway notebook")

    Handwritten.MAX_INKAWAY_BYTES = saved_limit
    local all_collected = true
    for idx = 1, 36 do
        local bk = string.format("%s/B%02d.epub", root, idx)
        writeBytes(bk, "e")
        lfs.mkdir(bk .. ".sdr")
        writeBytes(bk .. ".sdr/inkaway.lua",
            'return { items = { { a = { page = 1 }, op = { kind = "ink", width = 2, pts = { 0, 0, 10, 10 } } } } }\n')
        local got = Handwritten.collect(bk, ds_stub, {}, nil, nil)
        if #got ~= 1 then
            all_collected = false
        end
    end
    T.check(all_collected,
        "4h.97f: bounded per-book Ink Away cache evicts oldest slots cleanly past 32 books")

    Handwritten.MAX_INKAWAY_BYTES = saved_limit
    Handwritten.setExportSession(false)
    DataStorage.data_dir = saved_data_dir
    T.rmrf(root)
end

-- ---------------------------------------------------------------------------
-- 5. Page snippet background behind handwritten SVG notes
-- ---------------------------------------------------------------------------
do
    local snip_root = WORK .. "/snippet_tests"
    local snip_vault = snip_root .. "/vault"
    T.rmrf(snip_root)
    util.makePath(snip_vault .. "/drawings")

    -- 5a. SVG background geometry, xmlns:xlink, white backdrop, opacity 0.82, marker
    local strokes = {
        { points = { { x = 10, y = 20 }, { x = 90, y = 60 } }, width = 2, color = "#000000" },
    }
    local plain = Handwritten.renderStrokesToSvg(strokes)
    T.check(not T.contains(plain, "xmlns:xlink")
            and not T.contains(plain, "<image")
            and not T.contains(plain, "<rect"),
        "5a: plain SVG omits xmlns:xlink, rect, and image")
    local with_bg = Handwritten.renderStrokesToSvg(strokes, nil, nil, {
        bg = {
            b64 = "iVBORw0KGgo=",
            x = 0,
            y = 4.5,
            w = 110,
            h = 72.25,
            opacity = 0.82,
            marker = "<!-- td:s1:abcd1234 -->",
        },
    })
    local _, vx, vy, vw, vh = Handwritten.computeStrokesViewBox(strokes)
    T.check(T.contains(with_bg, 'xmlns:xlink="http://www.w3.org/1999/xlink"'),
        "5a: hybrid SVG declares xmlns:xlink namespace")
    T.check(T.contains(with_bg, "<!-- td:s1:abcd1234 -->"),
        "5a: hybrid SVG embeds deterministic s1 marker")
    T.check(T.contains(with_bg, string.format('<rect x="%d" y="%d" width="%d" height="%d" fill="#ffffff"/>',
            vx, vy, vw, vh)),
        "5a: hybrid SVG draws white rect backdrop matching viewBox")
    T.check(T.contains(with_bg,
            '<image x="0" y="4.5" width="110" height="72.25" preserveAspectRatio="none" opacity="0.82" href="data:image/png;base64,iVBORw0KGgo=" xlink:href="data:image/png;base64,iVBORw0KGgo="/>'),
        "5a: hybrid SVG places image with exact coords, opacity 0.82, href and xlink:href")
    local rect_pos = with_bg:find("<rect", 1, true)
    local img_pos = with_bg:find("<image", 1, true)
    local path_pos = with_bg:find("<path", 1, true)
    T.check(rect_pos and img_pos and path_pos and rect_pos < img_pos and img_pos < path_pos,
        "5a: layering order is rect -> image -> path strokes")

    -- 5b. snippet_src tagging & strict exclusion of nb-*, board-*, room, offblk, idx, pencil, stylus_annotations
    local pdf_path = snip_root .. "/Paper.pdf"
    local pdf_sdr = pdf_path .. ".sdr"
    util.makePath(pdf_sdr)
    writeBytes(pdf_path, "%PDF-1.4\n%%EOF\n")
    writeBytes(pdf_sdr .. "/pencil_p9.png", "\137PNG\r\n\26\npencil")
    writeBytes(pdf_sdr .. "/inkaway.lua", [[return {
        items = {
            { a = { page = 3, x = 20, y = 40 }, op = { kind = "ink", pts = { 0, 0, 40, 20 }, width = 2 } },
            { a = { room = "r1", rx = 10, ry = 10 }, op = { kind = "ink", pts = { 0, 0, 30, 10 }, width = 2 } },
            { a = { xp0 = "/body/DocFragment[1]/body/p[1]/text().0" }, op = { kind = "ink", pts = { 0, 0, 20, 10 }, width = 2 } },
        },
    }]])
    local ds_pdf = {
        readSetting = function(_, key)
            if key == "stylus_annotations" then
                return {
                    { pageno = 5, strokes = { { { 5, 5 }, { 25, 25 } } } },
                }
            end
            return nil
        end,
    }
    local pdf_items = Handwritten.collect(pdf_path, ds_pdf, {}, nil, nil)
    local found_paged, bad_excl = false, nil
    for __, it in ipairs(pdf_items) do
        if it.pageno == 3 and it.drawing_strokes then
            found_paged = type(it.snippet_src) == "table"
                and it.snippet_src.kind == "paged"
                and it.snippet_src.page == 3
        elseif it.snippet_src ~= nil then
            bad_excl = it.drawing_id
        end
    end
    T.check(found_paged, "5b: fixed PDF page bucket gets snippet_src kind=paged")
    T.check(bad_excl == nil, "5b: room, offblk, pencil PNG, stylus_annotations excluded (bad=" .. tostring(bad_excl) .. ")")

    -- EPUB xp0, pxp, pg (in-range vs out-of-range), nb-*, board-*
    local epub_path = snip_root .. "/Book.epub"
    local epub_sdr = epub_path .. ".sdr"
    local nb_path = snip_root .. "/nb.inkaway"
    util.makePath(epub_sdr)
    writeBytes(epub_path, "PK\3\4fake")
    writeBytes(nb_path, [[return {
        pages = { { id = 1, title = "Notes", ops = { { kind = "ink", pts = { 0, 0, 30, 30 }, width = 2 } } } },
    }]])
    writeBytes(epub_sdr .. "/inkaway.lua", 'return { notes = "' .. nb_path .. '", items = {'
        .. '{ a = { xp0 = "/body/p[1]/text().0", xp1 = "/body/p[1]/text().5" }, op = { kind = "ink", pts = { 0, 0, 40, 20 }, width = 2 } },'
        .. '{ a = { pxp = "/body/p[2]/text().0", dx = 20, dy = 400 }, op = { kind = "ink", pts = { 0, 0, 40, 20 }, width = 2 } },'
        .. '{ a = { pg = 2, fx = 0.2, fy = 0.3 }, op = { kind = "ink", pts = { 0, 0, 40, 20 }, width = 2 } },'
        .. '{ a = { pg = 99, fx = 0.2, fy = 0.3 }, op = { kind = "ink", pts = { 0, 0, 40, 20 }, width = 2 } },'
        .. '} }\n')
    local mock_epub_doc = {
        getPageCount = function() return 10 end,
        getToc = function() return { { title = "Ch1", page = 1 } } end,
        getScreenWidth = function() return 600 end,
        getScreenHeight = function() return 800 end,
        getPageFromXPointer = function(_, xp)
            if xp:find("p[2]", 1, true) then return 4 end
            return 1
        end,
        getCurrentPage = function() return 1 end,
        gotoPage = function() end,
        getScreenBoxesFromPositions = function()
            return { { x = 40, y = 100, w = 80, h = 20 } }
        end,
    }
    local epub_items = Handwritten.collect(epub_path, nil, {}, mock_epub_doc, nil)
    local got_xp, got_pxp, got_pg, got_pg_oor, got_nb = false, false, false, nil, nil
    for __, it in ipairs(epub_items) do
        if it.drawing_id and it.drawing_id:match("^nb%-") then
            got_nb = it.snippet_src
        elseif it.drawing_id == "pg2" then
            got_pg = type(it.snippet_src) == "table" and it.snippet_src.kind == "cre" and it.snippet_src.page == 2
        elseif it.drawing_id == "pg99" then
            got_pg_oor = it.snippet_src
        elseif it.pageno == 1 and it.drawing_strokes then
            got_xp = type(it.snippet_src) == "table" and it.snippet_src.kind == "cre" and it.snippet_src.page == 1
        elseif it.pageno == 4 and it.drawing_strokes then
            got_pxp = type(it.snippet_src) == "table" and it.snippet_src.kind == "cre" and it.snippet_src.page == 4
        end
    end
    T.check(got_xp and got_pxp and got_pg, "5b: EPUB xp0, pxp, and in-range pg all receive snippet_src kind=cre")
    T.check(got_pg_oor == nil, "5b: out-of-range EPUB a.pg (99 > 10) gets nil snippet_src")
    T.check(got_nb == nil, "5b: linked notebook nb-* is excluded from snippet_src")

    -- 5c. Paged snippet rendering: zoom cap 2.0/1000px, TYPE_BBRGB32 vs TYPE_BB8, Base64 fallback, close order, tmp cleanup
    local saved_bb = package.loaded["ffi/blitbuffer"]
    local saved_dc = package.loaded["ffi/drawcontext"]
    local saved_ri = package.loaded["ui/renderimage"]
    local saved_dr = package.loaded["document/documentregistry"]
    local saved_sha_l = package.loaded["ffi/sha2"]
    local saved_sha_p = package.preload["ffi/sha2"]

    local events = {}
    local allocs = {}
    local scaled_calls = 0
    local fail_write = false
    local draw_zoom, draw_rotate, draw_sx, draw_sy
    local fake_png = "\137PNG\r\n\26\nSNIP"
    local expected_b64 = "iVBORw0KGgpTTklQ"

    local function makeFakeBb(w, h, bb_type)
        local rec = { w = w, h = h, bb_type = bb_type, freed = false, blits = 0 }
        allocs[#allocs + 1] = rec
        return {
            w = w, h = h, bb_type = bb_type,
            getWidth = function() return w end,
            getHeight = function() return h end,
            fill = function() end,
            blitFrom = function() rec.blits = rec.blits + 1 end,
            viewport = function() error("viewport forbidden") end,
            writeToFile = function(_, path)
                if fail_write then error("disk full") end
                writeBytes(path, fake_png)
                events[#events + 1] = "tmp:" .. path
                return true
            end,
            free = function()
                rec.freed = true
                events[#events + 1] = "bb_free"
            end,
        }
    end

    package.loaded["ffi/blitbuffer"] = {
        COLOR_WHITE = -1,
        TYPE_BB8 = "BB8",
        TYPE_BBRGB32 = "RGB32",
        new = function(w, h, bb_type) return makeFakeBb(w, h, bb_type) end,
    }
    package.loaded["ffi/drawcontext"] = {
        new = function()
            local dc = { rotate = 0, zoom = 1 }
            function dc:setZoom(z) self.zoom = z end
            return dc
        end,
    }
    package.loaded["ui/renderimage"] = {
        scaleBlitBuffer = function(_, bb, dw, dh)
            scaled_calls = scaled_calls + 1
            return makeFakeBb(dw, dh, bb.bb_type)
        end,
    }
    -- Strip bin_to_base64 to exercise pure-Lua Base64 fallback
    package.loaded["ffi/sha2"] = nil
    package.preload["ffi/sha2"] = function()
        return { md5 = saved_sha_l and saved_sha_l.md5 or function() return "0" end }
    end

    local fake_paged_doc = {
        render_color = true,
        getPageCount = function() return 10 end,
        close = function() events[#events + 1] = "doc_close" end,
        _document = {
            openPage = function()
                events[#events + 1] = "page_open"
                return {
                    getSize = function(_, dc)
                        T.check(dc.rotate == 0, "5c: page:getSize receives fresh DrawContext with rotate=0")
                        return 600, 800
                    end,
                    draw = function(_, dc, bb, sx, sy, rot)
                        draw_zoom = dc.zoom
                        draw_rotate = rot
                        draw_sx, draw_sy = sx, sy
                    end,
                    close = function() events[#events + 1] = "page_close" end,
                }
            end,
        },
    }
    package.loaded["document/documentregistry"] = {
        openDocument = function() return fake_paged_doc end,
    }

    local book_paged = {
        file = pdf_path,
        base = "Paper",
        annotations = {
            {
                handwritten = true,
                drawing_id = "p3-1",
                drawing_ext = "svg",
                drawing_strokes = {
                    { points = { { x = 0, y = 20 }, { x = 100, y = 120 } }, width = 2, color = "#000000" },
                },
                snippet_src = { kind = "paged", page = 3 },
            },
        },
    }

    local w1, _, _, hw_assets1 = Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
    })
    local svg_path = w1[1]
    local svg1 = T.readFile(svg_path) or ""
    local pc_idx, dc_idx
    for i, e in ipairs(events) do
        if e == "page_close" then pc_idx = i end
        if e == "doc_close" then dc_idx = i end
    end
    T.check(T.contains(svg1, "data:image/png;base64," .. expected_b64),
        "5c: pure-Lua Base64 fallback encodes PNG bytes correctly")
    T.check(draw_zoom == 2.0 and draw_rotate == 0,
        "5c: paged snippet draws at 2.0x zoom with rotate=0")
    T.check(allocs[1] and allocs[1].bb_type == "RGB32" and allocs[1].freed == true,
        "5c: color paged doc uses TYPE_BBRGB32 and frees crop_bb")
    T.check(T.contains(svg1, 'x="0" y="3" width="117" height="134"') or (draw_sx == 0 and draw_sy == 6),
        "5c: clamped edge crop uses exact sx/zoom, sy/zoom coordinates")
    T.check(pc_idx and dc_idx and pc_idx < dc_idx,
        "5c: page:close() runs strictly before opened_doc:close()")
    T.check(lfs.attributes(svg_path .. ".snip.tmp.png") == nil,
        "5c: temporary PNG inside output dir is removed after encoding")
    T.check(hw_assets1 and hw_assets1["drawings/Paper - p3-1.svg"]
            and hw_assets1["drawings/Paper - p3-1.svg"]:match("^s1:%x+$") ~= nil,
        "5c: ensureDrawings returns s1:<adler32> tag in hw_assets")

    -- Local O(1) cache hit: marker match skips opening doc / allocating Blitbuffer
    local prev_alloc_cnt = #allocs
    events = {}
    Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
    })
    T.check(#allocs == prev_alloc_cnt and #events == 0,
        "5d: local SVG with matching td:s1 marker skips doc open and Blitbuffer allocation")

    -- Remote O(1) cache hit when file deleted after upload
    os.remove(svg_path)
    local uploaded_map = { ["drawings/Paper - p3-1.svg"] = "remote-md5" }
    local rem_w, _, _, rem_assets = Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
        uploaded_assets = uploaded_map,
        prev_hw_assets = hw_assets1,
    })
    T.check(#rem_w == 0 and #allocs == prev_alloc_cnt
            and rem_assets["drawings/Paper - p3-1.svg"] == hw_assets1["drawings/Paper - p3-1.svg"],
        "5d: matching prev_hw_assets skips re-render and re-upload when SVG only lives on cloud")

    -- Changing strokes invalidates remote cache and triggers re-render
    book_paged.annotations[1].drawing_strokes[1].points[2].x = 140
    local changed_w, _, _, changed_assets = Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
        uploaded_assets = uploaded_map,
        prev_hw_assets = hw_assets1,
    })
    T.check(#changed_w == 1 and #allocs > prev_alloc_cnt
            and changed_assets["drawings/Paper - p3-1.svg"] ~= hw_assets1["drawings/Paper - p3-1.svg"],
        "5d: changing strokes invalidates s1 marker and triggers snippet regeneration")

    -- Grayscale doc uses TYPE_BB8
    allocs = {}
    fake_paged_doc.render_color = false
    Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
        force = true,
    })
    T.check(allocs[1] and allocs[1].bb_type == "BB8",
        "5e: grayscale paged doc uses TYPE_BB8")

    -- Toggling snippet OFF replaces SVG with plain SVG (no <image>) and updates tag to s0:*
    local _, _, _, off_assets = Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = false,
        file = pdf_path,
    })
    local off_svg = T.readFile(svg_path) or ""
    T.check(not T.contains(off_svg, "<image") and not T.contains(off_svg, "xmlns:xlink")
            and off_assets["drawings/Paper - p3-1.svg"]:match("^s0:%x+$") ~= nil,
        "5e: turning page_snippet off rewrites plain SVG and emits s0 tag")

    -- 5f. Error cleanup: writeToFile failure still frees crop_bb, removes tmp png, closes page before doc
    fail_write = true
    events = {}
    allocs = {}
    Handwritten.ensureDrawings(book_paged, snip_vault, "drawings", {
        page_snippet = true,
        file = pdf_path,
        force = true,
    })
    local fc_idx, fd_idx
    for i, e in ipairs(events) do
        if e == "page_close" then fc_idx = i end
        if e == "doc_close" then fd_idx = i end
    end
    T.check(allocs[1] and allocs[1].freed == true
            and fc_idx and fd_idx and fc_idx < fd_idx
            and lfs.attributes(svg_path .. ".snip.tmp.png") == nil,
        "5f: write error frees crop_bb, removes tmp png, and closes page before doc")
    fail_write = false

    -- 5g. EPUB CreDocument: single reused page_bb, downscale >1000px, SCROLL_VIEW_MODE + saved_xp restored on error
    allocs = {}
    scaled_calls = 0
    local restored_mode, restored_xp
    local draw_pages = {}
    local throw_on_p2 = false
    local fake_cre = {
        SCROLL_VIEW_MODE = "scroll",
        PAGE_VIEW_MODE = "page",
        _view_mode = "scroll",
        render_color = false,
        getScreenWidth = function() return 1200 end,
        getScreenHeight = function() return 1600 end,
        getPageCount = function() return 5 end,
        getXPointer = function() return "/body/p[9]/text().0" end,
        setViewMode = function(self, m)
            self._view_mode = m
            restored_mode = m
        end,
        gotoXPointer = function(_, xp) restored_xp = xp end,
        gotoPage = function(_, p) draw_pages[#draw_pages + 1] = p end,
        _document = {
            drawCurrentPage = function()
                if throw_on_p2 and draw_pages[#draw_pages] == 2 then
                    error("cre draw boom")
                end
            end,
        },
    }
    local book_cre = {
        file = epub_path,
        base = "Book",
        annotations = {
            {
                handwritten = true,
                drawing_id = "ink-a",
                drawing_ext = "svg",
                drawing_strokes = {
                    { points = { { x = 10, y = 10 }, { x = 1150, y = 1200 } }, width = 2, color = "#000000" },
                },
                snippet_src = { kind = "cre", page = 1, sw = 1200, sh = 1600 },
            },
            {
                handwritten = true,
                drawing_id = "ink-b",
                drawing_ext = "svg",
                drawing_strokes = {
                    { points = { { x = 50, y = 50 }, { x = 150, y = 150 } }, width = 2, color = "#000000" },
                },
                snippet_src = { kind = "cre", page = 2, sw = 1200, sh = 1600 },
            },
        },
    }
    Handwritten.ensureDrawings(book_cre, snip_vault, "drawings", {
        page_snippet = true,
        file = epub_path,
        document = fake_cre,
        force = true,
    })
    -- Expect exactly 1 page_bb (1200x1600), 2 crop_bb, 1 scaled_bb (for >1000px crop)
    local page_bbs = 0
    for __, a in ipairs(allocs) do
        if a.w == 1200 and a.h == 1600 then page_bbs = page_bbs + 1 end
        T.check(a.freed == true, "5g: every Blitbuffer allocated for EPUB snippets is freed")
    end
    T.check(page_bbs == 1 and scaled_calls == 1,
        "5g: EPUB allocates single reused page_bb and downscales crop >1000px via scaleBlitBuffer")
    T.check(restored_mode == "scroll" and restored_xp == "/body/p[9]/text().0",
        "5g: SCROLL_VIEW_MODE and saved_xp restored after EPUB snippet render")

    -- Verify restoration still runs on drawCurrentPage error
    restored_mode, restored_xp = nil, nil
    throw_on_p2 = true
    allocs = {}
    Handwritten.ensureDrawings(book_cre, snip_vault, "drawings", {
        page_snippet = true,
        file = epub_path,
        document = fake_cre,
        force = true,
    })
    T.check(restored_mode == "scroll" and restored_xp == "/body/p[9]/text().0"
            and allocs[1] and allocs[1].freed == true,
        "5g: SCROLL_VIEW_MODE, saved_xp, and page_bb restored even when drawCurrentPage errors")

    -- 5h. Offline EPUB (openRenderedReflowDoc): copt_* keys, scaled margins, block flags, view_mode, word_spacing, CSS, status_line
    local captured = {}
    local saved_ds_open = DocSettings.open
    local saved_dev_l = package.loaded["device"]
    local saved_gs_read = G_reader_settings.readSetting
    local mock_ds_map = {
        copt_h_page_margins = { 12, 16 },
        copt_b_page_margin = 14,
        copt_line_spacing = 120,
        copt_view_mode = 0,
        copt_block_rendering_mode = 3,
        copt_word_spacing = { 90, 75 },
        copt_status_line = 0,
        copt_cjk_width_scaling = 95,
    }
    local mock_gs_map = {
        cre_font = "Bookerly",
        header_font = "Inter",
        copt_font_size = 20,
        copt_t_page_margin = 10,
        copt_css = "./data/epub.css",
        cre_font_fractional_positioning = 3,
    }
    DocSettings.open = function()
        return {
            readSetting = function(__, k) return mock_ds_map[k] end,
        }
    end
    G_reader_settings.readSetting = function(__, k, def)
        if mock_gs_map[k] ~= nil then return mock_gs_map[k] end
        return def
    end
    package.loaded["device"] = {
        screen = {
            scaleBySize = function(__, v) return v * 2 end,
            isColorScreen = function() return false end,
        },
    }
    package.loaded["document/documentregistry"] = {
        openDocument = function()
            return {
                default_css = "./data/default.css",
                header_font = "Noto Sans",
                been_rendered = false,
                render_color = false,
                _document = {
                    setIntProperty = function() end,
                    drawCurrentPage = function() end,
                },
                loadDocument = function() return true end,
                render = function(self) self.been_rendered = true end,
                getToc = function() return { { title = "Ch 1", page = 1 } } end,
                getPageCount = function() return 5 end,
                getScreenWidth = function() return 1200 end,
                getScreenHeight = function() return 1600 end,
                gotoPage = function() end,
                close = function() end,
                setViewDimen = function(__, d) captured.dimen = d end,
                setStyleSheet = function(__, css, extra) captured.css = { css, extra } end,
                setFontFace = function(__, f) captured.font_face = f end,
                setHeaderFont = function(__, f) captured.header_font = f end,
                setFontSize = function(__, s) captured.font_size = s end,
                setPageMargins = function(__, l, t, r, b) captured.margins = { l, t, r, b } end,
                setInterlineSpacePercent = function(__, v) captured.lspace = v end,
                setViewMode = function(__, m) captured.view_mode = m end,
                setBlockRenderingFlags = function(__, f) captured.blk_flags = f end,
                setFontFractionalPositioning = function(__, v) captured.frac = v end,
                setWordSpacing = function(__, v) captured.wsp = v end,
                setCJKWidthScaling = function(__, v) captured.cjk = v end,
                setStatusLineProp = function(__, v) captured.status_line = v end,
            }
        end,
    }
    Handwritten.ensureDrawings({
        file = epub_path,
        base = "Book",
        annotations = {
            {
                handwritten = true,
                drawing_id = "ink-offline",
                drawing_ext = "svg",
                drawing_strokes = {
                    { points = { { x = 40, y = 40 }, { x = 160, y = 80 } }, width = 2, color = "#000000" },
                },
                snippet_src = { kind = "cre", page = 1, sw = 1200, sh = 1600 },
            },
        },
    }, snip_vault, "drawings", {
        page_snippet = true,
        file = epub_path,
        force = true,
    })
    T.check(captured.font_size == 40 and captured.font_face == "Bookerly" and captured.header_font == "Inter",
        "5h: offline EPUB reads copt_font_size (scaled) and falls back to cre_font/header_font")
    T.check(captured.margins and captured.margins[1] == 24 and captured.margins[2] == 20
            and captured.margins[3] == 32 and captured.margins[4] == 28,
        "5h: offline EPUB scales all four page margins via Screen:scaleBySize")
    T.check(captured.blk_flags == 0x7FFFFFFF and captured.view_mode == "page",
        "5h: offline EPUB maps block_rendering_mode=3 to 0x7FFFFFFF and view_mode=0 to 'page'")
    T.check(captured.wsp and captured.wsp[1] == 90 and captured.wsp[2] == 75
            and captured.cjk == 95 and captured.frac == 3 and captured.status_line == 0
            and captured.css and captured.css[1] == "./data/epub.css" and captured.css[2] == nil,
        "5h: offline EPUB passes word_spacing table, cjk, fractional pos, status_line=0, and css file")

    -- Verify scroll mode (1) and legacy last_xpointer fallback (0)
    captured = {}
    mock_ds_map.copt_view_mode = 1
    mock_ds_map.copt_block_rendering_mode = nil
    mock_ds_map.last_xpointer = "/body/p[1]"
    Handwritten.ensureDrawings({
        file = epub_path,
        base = "Book",
        annotations = {
            {
                handwritten = true,
                drawing_id = "ink-offline-2",
                drawing_ext = "svg",
                drawing_strokes = {
                    { points = { { x = 40, y = 40 }, { x = 160, y = 80 } }, width = 2, color = "#000000" },
                },
                snippet_src = { kind = "cre", page = 1, sw = 1200, sh = 1600 },
            },
        },
    }, snip_vault, "drawings", {
        page_snippet = true,
        file = epub_path,
        force = true,
    })
    T.check(captured.view_mode == "scroll" and captured.blk_flags == 0,
        "5h: offline EPUB maps view_mode=1 to 'scroll' and legacy last_xpointer book to flags=0")

    DocSettings.open = saved_ds_open
    G_reader_settings.readSetting = saved_gs_read
    package.loaded["device"] = saved_dev_l
    package.loaded["ffi/blitbuffer"] = saved_bb
    package.loaded["ffi/drawcontext"] = saved_dc
    package.loaded["ui/renderimage"] = saved_ri
    package.loaded["document/documentregistry"] = saved_dr
    package.loaded["ffi/sha2"] = saved_sha_l
    package.preload["ffi/sha2"] = saved_sha_p
    T.rmrf(snip_root)
end

T.finish("test_handwritten")
