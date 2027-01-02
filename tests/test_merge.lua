-- tests for tomedown_merge.lua (pure module: render markers + md5)
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")
local render = require("tomedown_render")
local merge = require("tomedown_merge")

local function renderBook(annotations, opts)
    return render.buildBookMd({
        title = "The Three Impostors",
        author = "Arthur Machen",
        exported = "2026-09-26",
        count = #annotations,
        annotations = annotations,
    }, opts)
end

-- markers are literal text: escape Lua's magic characters to use them
-- as patterns (plain string.find would also do, but gsub needs it)
local function pat(s)
    return (s:gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1"))
end

-- the begin marker as it sits on disk: with its hash and hint text
local BODY_BEGIN = "<!%-%- tomedown:begin body[^\n]*%-%->"

local annA = { { text = "Prima frase.", chapter = "Capitolo I", page = "10",
    date = "02/09/2026" } }
local annB = { { text = "Nuova frase.", chapter = "Capitolo I", page = "12",
    date = "03/09/2026" } }

-- ------------------------------------------------------------ split / join
local fresh = renderBook(annA)
local doc = merge.split(fresh)
T.check(doc ~= nil, "a fresh render splits")
T.check(merge.join(doc) == fresh, "join(split(x)) reproduces x byte for byte")

local idx = render.buildIndexMd({
    { link = "A - B", title = "B", author = "A", count = 1, date = "01/01/2026" },
}, { exported = "2026-10-04" })
local idoc = merge.split(idx)
T.check(idoc ~= nil, "the index splits")
T.check(merge.join(idoc) == idx, "index roundtrip")

T.check(merge.split("---\ntitle: \"x\"\n---\n\nno markers here\n") == nil,
    "a legacy file (no markers) does not split")
T.check(merge.split("no frontmatter at all") == nil, "no frontmatter: no split")
T.check(merge.split("---\ntitle: \"x\"\n---\n\n<!-- tomedown:begin a -->\ntext\n") == nil,
    "an unterminated region does not split")
T.check(merge.split("---\ntitle: \"x\"\n---\n\nonly zones\n") == nil,
    "frontmatter alone is not a marked document")

-- files written by older builds (short markers, no hint text) keep
-- parsing; join() rewrites them in the current format
local oldStyle = "---\ntomedown: \"1.0\"\ntitle: \"x\"\n---\n\n"
    .. "<!-- tomedown:begin preamble -->\nold body\n<!-- tomedown:end -->\n"
local odoc = merge.split(oldStyle)
T.check(odoc ~= nil and #odoc.blocks == 3 and odoc.blocks[2].name == "preamble"
    and odoc.blocks[2].text == "old body\n",
    "the older short markers still split")
T.check(merge.join(odoc):find(render.beginMarker("preamble"), 1, true) ~= nil
    and merge.join(odoc):find("<!-- tomedown:end -->", 1, true) == nil,
    "join() upgrades the markers to the current format")

-- ----------------------------------------------------------- fingerprints
local fps = merge.fingerprints(doc)
T.check(fps.body and not fps.index, "the book file has a single body fingerprint")
T.check(fps.body:match("^%x+$") and #fps.body == 32, "md5 hex digests")
local fpsB = merge.fingerprints(merge.split(renderBook(annB)))
T.check(fpsB.body ~= fps.body, "a new annotation changes the fingerprint")
T.check(next(merge.fingerprints(nil)) == nil, "no document: no fingerprints")

-- the marker's hash is the digest of the block it wraps
local marker_hash = fresh:match("<!%-%- tomedown:begin body hash=(%w+)")
T.check(marker_hash ~= nil, "the begin marker carries a hash")
T.check(marker_hash == render.digest(doc.blocks[2].text),
    "the hash is the digest of the block it wraps")
T.check(render.endMarker("body") == "<!-- tomedown:end body -->",
    "the end marker is plain")

-- ------------------------------------------------------------- apply basics
local rendered = renderBook(annB)
local out, info = merge.apply(fresh, rendered, fps, { mode = "overwrite" })
T.check(out == rendered and info.reason == "overwrite",
    "overwrite mode writes what was generated")

-- the export behind preserve off carries no handles: overwrite never
-- parses, so a plain render still writes as it is
local bare = (rendered:gsub("<!%-%- tomedown:begin body[^\n]*%-%->\n", ""))
bare = (bare:gsub("<!%-%- tomedown:end body[^\n]*%-%->\n?", ""))
T.check(not T.contains(bare, "tomedown:begin")
        and not T.contains(bare, "tomedown:end"),
    "the plain render has no handles")
out, info = merge.apply(fresh, bare, fps, { mode = "overwrite" })
T.check(out == bare and info.reason == "overwrite",
    "overwrite never parses: a handleless render still writes")

-- a file with no markers at all: its text becomes the zone above the
-- block, nothing of it is lost
out, info = merge.apply("Appunto scritto a mano.\n", rendered, fps,
    { mode = "preserve" })
T.check(info.reason == "adopt", "a note without markers is adopted")
T.check(T.contains(out, "Appunto scritto a mano."), "the note's text survives")
T.check(T.contains(out, "Nuova frase."), "the generated block joins in")
local zone_pos = out:find("Appunto scritto a mano.", 1, true)
local mark_pos = out:find("<!-- tomedown:begin body", 1, true)
T.check(zone_pos and mark_pos and zone_pos < mark_pos,
    "the note sits above the block")
out, info = merge.apply(out, rendered, fps, { mode = "preserve" })
T.check(info.reason == "merged" and #info.edited == 0,
    "the adopted file merges normally afterwards")

-- a v0.8 export: our front matter, no markers — rebuilt once
local legacy08 = table.concat({
    "---",
    'title: "The Three Impostors"',
    "exported: 2026-01-01",
    "highlights: 1",
    "tags:",
    "  - ebook",
    "  - highlights",
    "---",
    "",
    "> vecchio contenuto generato",
}, "\n")
out, info = merge.apply(legacy08, rendered, fps, { mode = "preserve" })
T.check(out == rendered and info.reason == "legacy",
    "a v0.8 export is rebuilt once, with markers")
T.check(info.backup == true, "the rebuild is flagged for a .bak")

-- the rebuild keeps a key only the user knows about
local legacyRated = legacy08:gsub("exported: 2026%-01%-01",
    "exported: 2026-01-01\nrating: 5")
out, info = merge.apply(legacyRated, rendered, fps, { mode = "preserve" })
T.check(info.reason == "legacy" and T.contains(out, "rating: 5"),
    "a rebuild keeps the user's front matter")

-- our own front matter without usable markers: rebuilt too
local mangled = '---\ntomedown: "1.0"\ntitle: "x"\n---\nmarkers deleted\n'
out, info = merge.apply(mangled, rendered, fps, { mode = "preserve" })
T.check(out == rendered and info.reason == "legacy",
    "mangled markers are rebuilt")

-- a file written with preserve off — no markers, no tag on the
-- heading: switching preserve on folds the reader's zone in on top of
-- the fresh render and keeps the plain file whole as .bak
local headed = renderBook(annB, { notes_title = "My notes..." })
local plain = (headed:gsub("<!%-%- tomedown:begin body[^\n]*%-%->\n", ""))
plain = (plain:gsub("<!%-%- tomedown:end body[^\n]*%-%->\n?", ""))
plain = (plain:gsub(" <!%-%- tomedown:notes %-%->", ""))
-- what the reader wrote after the last plain export
plain = plain:gsub("(## My notes%.%.%.\n\n\n)",
    "%1una nota scritta a mano.\n\n", 1)
T.check(not T.contains(plain, "tomedown:begin")
        and T.contains(plain, "## My notes...\n"),
    "the plain file carries no handles and a bare heading")
out, info = merge.apply(plain, headed, fps,
    { mode = "preserve", notes_title = "My notes..." })
T.check(info.reason == "merged",
    "the plain file folds in once preserve is on: " .. tostring(info.reason))
T.check(info.backup == true, "the plain file is kept as .bak")
T.check(select(2, out:gsub("una nota scritta a mano%.", "")) == 1,
    "the reader's note survives the transition")
T.check(select(2, out:gsub("## My notes%.%.%.", "")) == 1,
    "a single heading: the bare one is replaced by the tagged one")
T.check(select(2, out:gsub("# %*%*%d+ highlight", "")) == 1,
    "the old region is not duplicated")

-- the book moved on since the plain export: the zone still comes
-- across, up to the first region line the old export left behind
local moved = plain:gsub("Nuova frase%.", "Nuova frase e via.")
out, info = merge.apply(moved, headed, fps,
    { mode = "preserve", notes_title = "My notes..." })
T.check(info.reason == "merged" and info.backup == true,
    "the moved-on file merges with a .bak: " .. tostring(info.reason))
T.check(select(2, out:gsub("una nota scritta a mano%.", "")) == 1,
    "the reader's note survives even when the region changed")
T.check(select(2, out:gsub("Nuova frase%.", "")) == 1
        and not T.contains(out, "Nuova frase e via."),
    "the fresh region replaces the stale one")

local wrongStamp = rendered:gsub('tomedown: "1%.0"', 'tomedown: "0.9"')
out, info = merge.apply(wrongStamp, rendered, fps, { mode = "preserve" })
T.check(out == rendered and info.reason == "format",
    "a file stamped with another format version is regenerated")

-- the format rewrite keeps what the reader wrote around the block
local oldStamped = wrongStamp:gsub("highlights: 1",
    "highlights: 1\nrating: 5", 1)
    :gsub("(" .. BODY_BEGIN .. ")", "Appunto sotto l'heading.\n\n%1")
out, info = merge.apply(oldStamped, rendered, fps, { mode = "preserve" })
T.check(info.reason == "format", "the stale stamp still regenerates")
T.check(T.contains(out, "Appunto sotto l'heading."),
    "the format rewrite keeps the zone")
T.check(T.contains(out, "rating: 5") and T.contains(out, 'tomedown: "1.0"'),
    "the user's key and the new stamp join")

local stamped = rendered:gsub('\ttomedown: "1%.0"\n', ""):gsub('tomedown: "1%.0"\n', "")
out, info = merge.apply(stamped, rendered, fps, { mode = "preserve" })
T.check(info.reason == "merged", "a missing stamp is not a blocker")

local renamed = rendered:gsub("tomedown:begin body", "tomedown:begin stale")
out, info = merge.apply(renamed, rendered, fps, { mode = "preserve" })
T.check(out == rendered and info.reason == "shape",
    "another region name is a format change: regenerate")

-- --------------------------------------------------------- zones are kept
local diskIntro = fresh:gsub("(" .. BODY_BEGIN .. ")",
    "La mia introduzione scritta in Obsidian.\n\n%1")
out, info = merge.apply(diskIntro, rendered, merge.fingerprints(
    merge.split(fresh)), { mode = "preserve" })
T.check(info.reason == "merged" and #info.edited == 0,
    "text outside the block is not an edit")
T.check(T.contains(out, "La mia introduzione scritta in Obsidian."),
    "the reader's zone survives")
T.check(T.contains(out, "Nuova frase.") and not T.contains(out, "Prima frase."),
    "the block takes the new annotations")

-- -------------------------------------- markers damaged while writing
-- the render's own text locates the region again: the zone, the front
-- matter and the heading all come across
local damaged = diskIntro:gsub("<!%-%- tomedown:begin body",
    "<! tomedown:begin body", 1)
out, info = merge.apply(damaged, rendered, fps, { mode = "preserve" })
T.check(info.reason == "merged", "a mangled begin marker still merges")
T.check(T.contains(out, "La mia introduzione scritta in Obsidian."),
    "the zone survives the mangled marker")
T.check(T.contains(out, "<!-- tomedown:begin body hash="),
    "the damaged marker line is repaired")

local removed = diskIntro:gsub("<!%-%- tomedown:begin body[^\n]*\n", "", 1)
out, info = merge.apply(removed, rendered, fps, { mode = "preserve" })
T.check(info.reason == "merged" and info.backup,
    "a deleted begin marker: the zone is recovered, the file is kept as .bak")
T.check(T.contains(out, "La mia introduzione scritta in Obsidian."),
    "the zone survives the deleted marker")

-- when no boundary can be found the rebuild keeps a .bak instead
local scrambled = diskIntro:gsub("# Capitolo I\n", "", 1)
    :gsub("<!%-%- tomedown:begin body[^\n]*\n", "", 1)
out, info = merge.apply(scrambled, rendered, fps, { mode = "preserve" })
T.check(info.reason == "legacy" and info.backup == true,
    "unlocatable content: rebuild with a .bak")

-- the tail cannot be told from a truncated end marker: rebuild too
local noEnd = diskIntro:gsub("<!%-%- tomedown:end body %-%->", "")
out, info = merge.apply(noEnd, rendered, fps, { mode = "preserve" })
T.check(info.reason == "legacy" and info.backup == true,
    "a missing end marker: rebuild with a .bak")

-- ------------------------------------------ a block the reader wrote inside
local diskEdited = fresh:gsub(
    "(" .. BODY_BEGIN .. "\n)", "%1Pensiero mio personale.\n")
local stored = merge.fingerprints(merge.split(fresh))

out, info = merge.apply(diskEdited, rendered, stored, { mode = "preserve" })
T.check(info.reason == "merged" and info.edited[1] == "body",
    "the line inside the block is detected as an edit")
T.check(info.backup == true, "the file is flagged for a .bak")
T.check(not T.contains(out, "Pensiero mio personale."),
    "the block is rebuilt: the line lives on only in the .bak")
T.check(T.contains(out, "Nuova frase."),
    "the rebuilt block takes the new annotations")

-- the rebuilt file is clean again on the next export
local kept_fps = merge.fingerprints(merge.split(rendered))
out, info = merge.apply(out, rendered, kept_fps, { mode = "preserve" })
T.check(info.reason == "merged" and #info.edited == 0 and not info.backup,
    "a rebuilt file needs no backup the next time")
T.check(T.contains(out, "Nuova frase."), "it updates normally")

-- markers written by older builds carry no hash: the stored
-- fingerprint decides, and without one nothing can be proven
local hashless = fresh:gsub(" hash=%w+", "")
T.check(hashless:find("tomedown:begin body", 1, true)
        and not hashless:find("hash=", 1, true),
    "the hashes are stripped from the markers")

out, info = merge.apply(hashless, rendered, stored, { mode = "preserve" })
T.check(info.reason == "merged" and #info.edited == 0,
    "an untouched hashless block stays ours")

local hlEdited = hashless:gsub("(" .. pat(render.beginMarker("body")) .. "\n)",
    "%1Pensiero\n")
T.check(hlEdited ~= hashless, "the hashless marker accepts a line too")
out, info = merge.apply(hlEdited, rendered, stored, { mode = "preserve" })
T.check(info.edited[1] == "body" and info.backup,
    "without a hash the stored fingerprint still catches the edit")
out, info = merge.apply(hlEdited, rendered, nil, { mode = "preserve" })
T.check(info.reason == "merged" and #info.edited == 0,
    "no hash and no fingerprint: the edit cannot be proven")
T.check(T.contains(out, "Nuova frase."),
    "the block is rebuilt either way")

-- ----------------------------------------- migrating the old layout
local old3 = table.concat({
    "---",
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'author: "Arthur Machen"',
    "exported: 2026-09-26",
    "tags:",
    "  - ebook",
    "  - highlights",
    "---",
    "",
    "Introduzione scritta in Obsidian.",
    "",
    "<!-- tomedown:begin preamble -->",
    "",
    "---",
    "",
    "# **HIGHLIGHTS: 1**",
    "",
    "<!-- tomedown:end preamble -->",
    "",
    "<!-- tomedown:begin highlights -->",
    "",
    "> Prima frase.",
    "",
    "- **p. 10** · 02/09/2026",
    "",
    "<!-- tomedown:end highlights -->",
    "",
    "Appunto sotto gli highlight.",
    "",
    "<!-- tomedown:begin bookmarks -->",
    "<!-- tomedown:end bookmarks -->",
    "",
    "Nota in fondo al file.",
}, "\n")

local ofps = merge.fingerprints(merge.split(old3))
out, info = merge.apply(old3, rendered, ofps, { mode = "preserve" })
T.check(info.reason == "restructured", "the old three-region layout is migrated")
T.check(T.contains(out, "Introduzione scritta in Obsidian."),
    "the zone above the preamble stays above")
T.check(T.contains(out, "Appunto sotto gli highlight.")
        and T.contains(out, "Nota in fondo al file."),
    "the inner and tail zones are kept below")
T.check(T.contains(out, "Nuova frase.") and not T.contains(out, "Prima frase."),
    "the old generated content is replaced by the render")
T.check(not T.contains(out, "tomedown:begin preamble"),
    "the old markers are gone")
local inner_pos = out:find("Appunto sotto gli highlight.", 1, true)
local end_pos = out:find("<!-- tomedown:end body", 1, true)
T.check(inner_pos and end_pos and inner_pos > end_pos,
    "the old inner zones sit below the end marker")

-- an old region the reader had edited: only the .bak saves it
local old3Edited = old3:gsub(
    "(" .. pat("<!-- tomedown:begin highlights -->") .. "\n)",
    "%1Riga scritta a mano.\n")
out, info = merge.apply(old3Edited, rendered, ofps, { mode = "preserve" })
T.check(info.reason == "restructured" and info.backup
        and info.edited[1] == "highlights",
    "an edited old region is flagged for the .bak")

-- ------------------------------------------------------------ frontmatter
local diskFm = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'status: "abandoned"',
    "exported: 2020-01-01",
    'language: "it"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - my-tag",
    "rating: 5",
}, "\n")
local renderedFm = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'status: "reading"',
    "exported: 2026-09-26",
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - horror",
}, "\n")
local mfm = merge.mergeFrontmatter(diskFm, renderedFm)
T.check(T.contains(mfm, 'status: "reading"'), "the exporter owns status")
T.check(T.contains(mfm, "exported: 2026-09-26"), "the exporter owns exported")
T.check(T.contains(mfm, "  - my-tag"), "the user's tag is kept")
T.check(T.contains(mfm, "  - horror"), "the new keyword joins the tags")
T.check(T.contains(mfm, "rating: 5"), "a key only the user knows survives")
T.check(not T.contains(mfm, "language:"), "a key the exporter dropped is dropped")
local ipos, rpos = mfm:find("rating: 5"), mfm:find("exported: 2026")
T.check(ipos and rpos and rpos < ipos, "user keys come after the exporter's")
local oddFm = merge.mergeFrontmatter('broken\nline\nwithout key', renderedFm)
T.check(oddFm == renderedFm .. "\nbroken\nline\nwithout key",
    "an unplaceable line is kept verbatim instead of dropping the rest")

-- imported book information: while the book is imported the exporter
-- owns these keys, so a removal can take them out again
local importedDisk = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'status: "complete"',
    'published: "1999-05"',
    "rating: 4",
    'review: "Bello e davvero intenso."',
    'date_started: "2026-09-10"',
    'date_finished: "2026-10-01"',
    "collections:",
    "  - Fantascienza",
    "  - Da leggere",
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - horror",
    "  - my-tag",
    'mood: "cupo"',
}, "\n")
local removedRender = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'status: "complete"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - horror",
}, "\n")
local ifm = merge.mergeFrontmatter(importedDisk, removedRender,
    merge.BOOKINFO_OWNED)
for __, key in ipairs({ "published:", "rating:", "review:",
        "date_started:", "date_finished:", "collections:" }) do
    T.check(not ifm:find(key, 1, true),
        "an imported field the render no longer carries is dropped: " .. key)
end
T.check(not T.contains(ifm, "Fantascienza") and not T.contains(ifm, "Da leggere"),
    "the dropped collection entries go with the key")
T.check(T.contains(ifm, 'mood: "cupo"'),
    "a key that is not imported information is still the reader's")
T.check(T.contains(ifm, "  - my-tag") and T.contains(ifm, "  - horror"),
    "the tags are untouched by the book-info ownership")

local plainFm = merge.mergeFrontmatter(importedDisk, removedRender)
for __, key in ipairs({ 'published: "1999-05"', "rating: 4",
        'review: "Bello e davvero intenso."', 'date_started: "2026-09-10"',
        'date_finished: "2026-10-01"' }) do
    T.check(plainFm:find(key, 1, true),
        "a book that was never imported keeps its own field: " .. key)
end
T.check(T.contains(plainFm, "collections:\n  - Fantascienza\n  - Da leggere"),
    "a book that was never imported keeps its own collections")

-- a fresh import's values win over what the note held before
local freshRender = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    'status: "complete"',
    'published: "2001"',
    "rating: 5",
    'review: "Nuova riga."',
    'date_started: "2026-01-01"',
    'date_finished: "2026-02-02"',
    "collections:",
    "  - Saga",
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - horror",
}, "\n")
local ffm = merge.mergeFrontmatter(importedDisk, freshRender,
    merge.BOOKINFO_OWNED)
T.check(T.contains(ffm, 'published: "2001"') and T.contains(ffm, "rating: 5"),
    "the imported values replace the note's old ones")
T.check(not T.contains(ffm, "rating: 4")
        and not T.contains(ffm, "Fantascienza"),
    "the replaced values are not duplicated as user keys")
T.check(T.contains(ffm, "collections:\n  - Saga")
        and not T.contains(ffm, "Da leggere"),
    "the collection list is replaced whole")

-- and apply threads the ownership through the preserve merge
local importedDoc = render.buildBookMd({
    title = "The Three Impostors",
    author = "Arthur Machen",
    exported = "2026-09-26",
    count = 1,
    status = "complete",
    published = "1999-05",
    rating = 4,
    review = "Bello e davvero intenso.",
    date_started = "2026-09-10",
    date_finished = "2026-10-01",
    collections = { "Fantascienza", "Da leggere" },
    keywords = { "horror" },
    annotations = annA,
})
local importedDiskDoc = importedDoc:gsub("(exported: [^\n]+\n)",
    '%1mood: "cupo"\n', 1)
local removedDoc = render.buildBookMd({
    title = "The Three Impostors",
    author = "Arthur Machen",
    exported = "2026-09-26",
    count = 1,
    status = "complete",
    keywords = { "horror" },
    annotations = annA,
})
local applied, ainfo = merge.apply(importedDiskDoc, removedDoc, nil,
    { mode = "preserve", bookinfo = true })
T.check(ainfo.reason == "merged", "the removal is a preserve merge")
for __, key in ipairs({ "published:", "rating:", "review:",
        "date_started:", "date_finished:", "collections:" }) do
    T.check(not applied:find(key, 1, true),
        "apply drops the imported field: " .. key)
end
T.check(T.contains(applied, 'mood: "cupo"'), "apply keeps the reader's key")
T.check(T.contains(applied, "Prima frase."), "the notes are still rendered")

local keptDoc = merge.apply(importedDiskDoc, removedDoc, nil,
    { mode = "preserve" })
T.check(T.contains(keptDoc, 'published: "1999-05"')
        and T.contains(keptDoc, "rating: 4")
        and T.contains(keptDoc, "collections:\n  - Fantascienza"),
    "without the imported flag apply leaves the fields as the reader's")

-- per book tags: the internal ledger tells the merge which tags this
-- plugin owns; the reader's own tags are never in it
local managedDisk = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - my-tag",
    "  - Horror",
    "  - Psicologico",
    "tomedown_book_tags:",
    "  - Horror",
    "  - Psicologico",
}, "\n")
local managedRendered = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - Horror",
    "tomedown_book_tags:",
    "  - Horror",
}, "\n")
local tfm = merge.mergeFrontmatter(managedDisk, managedRendered)
T.check(T.contains(tfm, "  - Horror"), "a managed tag still chosen stays")
T.check(not T.contains(tfm, "Psicologico"),
    "a managed tag removed from the menu is dropped")
T.check(T.contains(tfm, "  - my-tag"), "a hand-written tag is never dropped")
T.check(T.contains(tfm, "tomedown_book_tags:\n  - Horror"),
    "the ledger is rewritten with the surviving tag")

local clearedRendered = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "tomedown_book_tags: []",
}, "\n")
local cfm = merge.mergeFrontmatter(managedDisk, clearedRendered)
T.check(not T.contains(cfm, "Horror") and not T.contains(cfm, "Psicologico"),
    "clearing drops every managed tag")
T.check(T.contains(cfm, "  - my-tag"),
    "clearing keeps the hand-written tag")
T.check(not T.contains(cfm, "tomedown_book_tags"),
    "the empty ledger is not written back")

-- a render with no ledger at all (the book never chose, or the settings
-- were reset) manages nothing: the file's tags and ledger stay as they are
local unmanagedRendered = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - highlights",
    "  - horror",
}, "\n")
local ufm = merge.mergeFrontmatter(managedDisk, unmanagedRendered)
T.check(T.contains(ufm, "  - Horror") and T.contains(ufm, "  - Psicologico"),
    "no ledger: the old managed tags stay")
T.check(T.contains(ufm, "  - my-tag"), "no ledger: the hand-written tag stays")
T.check(T.contains(ufm, "tomedown_book_tags:"),
    "no ledger: the file's ledger is preserved")

-- quoting does not hide a managed tag
local quotedDisk = managedDisk:gsub("  %- Horror", '  - "Horror"')
local qfm = merge.mergeFrontmatter(quotedDisk, clearedRendered)
T.check(not qfm:lower():find("horror", 1, true),
    "a quoted managed tag is recognised and dropped")

-- a tag made only of digits is not a tag for Obsidian: an old export
-- may still carry it, and the union cleans it out while the rest stays
local numericDisk = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - 1500",
    "  - Horror",
    "  - my-tag",
    "tomedown_book_tags:",
    "  - 1500",
    "  - Horror",
}, "\n")
local numericRendered = table.concat({
    'tomedown: "1.0"',
    'title: "The Three Impostors"',
    "tags:",
    "  - ebook",
    "  - Horror",
    "tomedown_book_tags:",
    "  - Horror",
}, "\n")
local nfm = merge.mergeFrontmatter(numericDisk, numericRendered)
T.check(not T.contains(nfm, "1500"),
    "a numeric tag is dropped from the merged frontmatter")
T.check(T.contains(nfm, "  - Horror"), "the valid managed tag stays")
T.check(T.contains(nfm, "  - my-tag"), "the hand-written tag stays")
T.check(T.contains(nfm, "tomedown_book_tags:\n  - Horror"),
    "the ledger is rewritten without the numeric tag")

-- the .bak round trip: a restored copy still loses the tags the menu
-- removed, because the render names them in its empty ledger again
local taggedBook = {
    title = "The Three Impostors", author = "Arthur Machen",
    exported = "2026-09-26", count = 1, annotations = annB,
    tags = { "Horror", "Psicologico" }, tags_managed = true,
}
local clearedBook = {
    title = "The Three Impostors", author = "Arthur Machen",
    exported = "2026-09-26", count = 1, annotations = annB,
    tags = {}, tags_managed = true,
}
local managedRender = render.buildBookMd(taggedBook)
local clearedRender = render.buildBookMd(clearedBook)
local taggedOut = merge.apply(fresh, managedRender, fps, { mode = "preserve" })
T.check(T.contains(taggedOut, "  - Horror")
        and T.contains(taggedOut, "tomedown_book_tags:"),
    "the tagged export lands in the file")
local managedFps = merge.fingerprints(merge.split(managedRender))
local clearedOut = merge.apply(taggedOut, clearedRender, managedFps,
    { mode = "preserve" })
T.check(not T.contains(clearedOut, "  - Horror")
        and not T.contains(clearedOut, "tomedown_book_tags"),
    "the cleared export removes the managed tags")
local restoredOut = merge.apply(taggedOut, clearedRender, managedFps,
    { mode = "preserve" })
T.check(not T.contains(restoredOut, "  - Horror"),
    "a restored .bak does not bring the removed tag back")


-- one odd line in the file's front matter: kept, not dropped
local oddDisk = rendered:gsub("highlights: 1",
    "highlights: 1\nrating : 5", 1)
out, info = merge.apply(oddDisk, rendered, fps, { mode = "preserve" })
T.check(info.reason == "merged" and T.contains(out, "rating : 5"),
    "an odd front matter line survives the merge")

-- ------------------------------------------- the notes heading (v1.0)
local rendered_h = renderBook(annB, { notes_title = "Le mie note" })
T.check(T.contains(rendered_h, "## Le mie note <!-- tomedown:notes -->"),
    "the render opens the zone with the heading")

-- a file from before the heading gains it above the marker
local out_h, info_h = merge.apply(fresh, rendered_h, fps,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(info_h.reason == "merged" and #info_h.edited == 0, "plain merge")
T.check(out_h:find('---\n## Le mie note <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin body", 1, true) ~= nil,
    "the heading joins above the marker, two blank lines under it")
T.check(T.contains(out_h, "Nuova frase."), "the block still rebuilds")

-- a renamed title lands at once, and only one heading ever stays
out_h = merge.apply(out_h, rendered_h,
    merge.fingerprints(merge.split(rendered_h)),
    { mode = "preserve", notes_title = "Appunti miei" })
local heads = select(2, out_h:gsub("tomedown:notes", ""))
T.check(heads == 1 and T.contains(out_h, "## Appunti miei <!-- tomedown:notes -->")
        and not T.contains(out_h, "Le mie note"),
    "the old heading is replaced, never doubled: " .. heads)

-- the reader's text in the zone keeps its place, right under the heading
local zoned_h = out_h:gsub("(" .. BODY_BEGIN .. ")",
    "Scritto sotto il titolo.\n%1")
local zone_out = merge.apply(zoned_h, rendered_h,
    merge.fingerprints(merge.split(rendered_h)),
    { mode = "preserve", notes_title = "Appunti miei" })
T.check(zone_out:find('## Appunti miei <!-- tomedown:notes -->\n\n\n'
        .. "Scritto sotto il titolo.\n\n\n<!-- tomedown:begin body", 1, true)
        ~= nil,
    "heading first, two blank lines, the reader's line, two more")

-- a title of "" strips the heading, nil leaves the zone untouched
local no_title = merge.apply(out_h, rendered_h, fps,
    { mode = "preserve", notes_title = "" })
T.check(not T.contains(no_title, "tomedown:notes"),
    "an empty title exports the zone without heading")
local keep_title = merge.apply(fresh, rendered_h, fps, { mode = "preserve" })
T.check(not T.contains(keep_title, "tomedown:notes"),
    "without the option the zone keeps no heading")

-- adopted and migrated files get the heading too
local adopt_h = merge.apply("Appunto senza marcatori.\n", rendered_h, nil,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(T.contains(adopt_h, "## Le mie note <!-- tomedown:notes -->"),
    "an adopted file gets the heading")
local apos, amark = adopt_h:find("Appunto senza marcatori.", 1, true),
    adopt_h:find("<!-- tomedown:begin body", 1, true)
T.check(apos and amark and apos < amark,
    "the adopted note sits under the heading")
local mig_h, mig_info_h = merge.apply(old3, rendered_h, ofps,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(mig_info_h.reason == "restructured"
        and T.contains(mig_h, "## Le mie note <!-- tomedown:notes -->"),
    "the migrated file gets the heading")

-- ------------------------------------ the write zone (v1.0, no invite)
local INVITE = render.notesInvite()
local rendered_i = renderBook(annB, { notes_title = "Le mie note" })
local fps_zone = merge.fingerprints(merge.split(fresh))

-- an empty zone opens with the room alone: heading, then the blank
-- lines to write in — the invitation of older builds is never seeded
local roomy = merge.apply(fresh, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(roomy:find('## Le mie note <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin body", 1, true) ~= nil,
    "an empty zone opens with the room to write")
T.check(not T.contains(roomy, INVITE), "no invitation is seeded anymore")

-- a second merge of the same file changes nothing
local roomy2 = merge.apply(roomy, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(roomy2 == roomy, "the room is idempotent")

-- the invitation an older build left behind drops at the merge, the
-- zone around it stays whole
local legacy = (roomy:gsub("(<!%-%- tomedown:begin body)",
    INVITE .. "\n\n%1", 1))
T.check(T.contains(legacy, INVITE), "the file on disk still carries it")
local cleaned = merge.apply(legacy, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(not T.contains(cleaned, INVITE),
    "the invitation of older builds is dropped at the merge")
T.check(cleaned == roomy, "and the zone is back to the plain room")

-- what the reader wrote sits in the room and survives the merge, the
-- old invitation beside it notwithstanding
local written = roomy:gsub("(<!%-%- tomedown:begin body)",
    "Le mia prima riga.\n\n%1", 1)
local written_out = merge.apply(written, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(written_out:find('## Le mie note <!-- tomedown:notes -->\n\n\n'
            .. "Le mia prima riga.\n\n\n<!-- tomedown:begin body", 1, true)
            ~= nil,
    "heading, room, the reader's line, room again")
local legacy_written = (written_out:gsub("(<!%-%- tomedown:begin body)",
    INVITE .. "\n\n%1", 1))
local kept = merge.apply(legacy_written, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(not T.contains(kept, INVITE)
        and T.contains(kept, "Le mia prima riga."),
    "the invitation leaves, the reader's line stays")
local written_again = merge.apply(written_out, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(written_again == written_out,
    "a written zone stays as it is")

-- overwrite mode writes the render as it is
local ow = merge.apply(roomy, rendered_i, fps_zone,
    { mode = "overwrite", notes_title = "Le mie note" })
T.check(ow == rendered_i, "overwrite ignores the file on disk")

-- adopted files open with the room, never with the invitation
local adopt_i = merge.apply("", rendered_i, nil,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(T.contains(adopt_i, "## Le mie note <!-- tomedown:notes -->")
        and not T.contains(adopt_i, INVITE),
    "an empty adopted file opens with the room, without invitation")
local adopt_written = merge.apply("Solo appunti, senza marcatori.\n",
    rendered_i, nil,
    { mode = "preserve", notes_title = "Le mie note" })
T.check(T.contains(adopt_written, "Solo appunti, senza marcatori.")
        and not T.contains(adopt_written, INVITE),
    "an adopted file with writing keeps it")

-- a title of "" drops the heading and never writes the invitation
local nohead = merge.apply(fresh, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "" })
T.check(not T.contains(nohead, "tomedown:notes")
        and not T.contains(nohead, INVITE),
    "no heading and no invitation: the room alone opens the zone")

-- ------------------------------------------ two devices: the zone union
local base_zone = merge.apply(fresh, rendered_i, fps_zone,
    { mode = "preserve", notes_title = "Le mie note" })
local parked_zone = base_zone:gsub("(<!%-%- tomedown:begin body)",
    "Nota del kindle.\n\n%1", 1)
local cloud_zone = base_zone:gsub("(<!%-%- tomedown:begin body)",
    "Nota dal cloud.\n\n%1", 1)
local united = merge.uniteZones(cloud_zone, parked_zone)
T.check(united ~= nil, "two zoned copies unite")
T.check(T.contains(united, "Nota dal cloud.")
        and T.contains(united, "Nota del kindle."),
    "both the cloud note and the parked note stay")
T.check(select(2, united:gsub("Nota dal cloud%.", "")) == 1
        and select(2, united:gsub("Nota del kindle%.", "")) == 1,
    "each note is written once")
T.check(select(2, united:gsub("tomedown:notes", "")) == 1,
    "the heading is not copied twice")
T.check(merge.uniteZones(united, parked_zone) == united,
    "uniting again adds nothing")

-- a note reworded in the cloud keeps its first line: the cloud version
-- wins and the parked one is not appended as a second note
local reworded = base_zone:gsub("(<!%-%- tomedown:begin body)",
    "Nota del kindle.\nvecchia riga\n\n%1", 1)
local edited_cloud = base_zone:gsub("(<!%-%- tomedown:begin body)",
    "Nota del kindle.\nriga nuova\n\n%1", 1)
local kept_reword = merge.uniteZones(edited_cloud, reworded)
T.check(not T.contains(kept_reword, "vecchia riga")
        and select(2, kept_reword:gsub("Nota del kindle%.", "")) == 1,
    "a note reworded in the cloud is not copied twice")

-- the invitation of older builds is furniture, not the reader's text
local with_invite = base_zone:gsub("(<!%-%- tomedown:begin body)",
    INVITE .. "\n\n%1", 1)
T.check(not T.contains(merge.uniteZones(cloud_zone, with_invite), INVITE),
    "the invitation of older builds is not copied")

-- the zone below the block unites as well
local tail_cloud = cloud_zone:gsub(
    "(<!%-%- tomedown:end[^\n]*%-%->\n)", "%1\nCoda del cloud.\n", 1)
local tail_parked = parked_zone:gsub(
    "(<!%-%- tomedown:end[^\n]*%-%->\n)", "%1\nCoda del kindle.\n", 1)
local tail_united = merge.uniteZones(tail_cloud, tail_parked)
T.check(T.contains(tail_united, "Coda del cloud.")
        and T.contains(tail_united, "Coda del kindle."),
    "the zone below the block unites too")

-- the generated regions are the cloud copy's, untouched
local cdoc, udoc = merge.split(cloud_zone), merge.split(united)
local same_regions = true
for i, b in ipairs(cdoc.blocks) do
    local u = udoc.blocks[i]
    if b.kind == "region" and (not u or u.kind ~= "region"
            or u.name ~= b.name or u.text ~= b.text) then
        same_regions = false
    end
end
T.check(same_regions, "the generated regions stay the cloud copy's")

T.check(merge.uniteZones("no markers at all", parked_zone) == nil,
    "a base without markers cannot be united")
T.check(merge.uniteZones(cloud_zone, "no markers at all") == nil,
    "a parked copy without markers cannot be united")

-- --------------------- CRLF, UTF-8 BOM, format/shape safety, special owned
do
    local base_doc = merge.apply(fresh, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    local with_notes = base_doc
        :gsub("^%-%-%-\n", "---\ncssclasses: [book]\n", 1)
        :gsub("(<!%-%- tomedown:begin body)", "Nota sopra.\n\n%1", 1)
        .. "\nNota sotto.\n"

    -- CRLF on disk merges cleanly without falling back to legacy
    local crlf_disk = with_notes:gsub("\n", "\r\n")
    local crlf_out, crlf_info = merge.apply(crlf_disk, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(crlf_info.reason == "merged" and crlf_info.backup == false,
        "CRLF file merges cleanly without safety backup")
    T.check(T.contains(crlf_out, "cssclasses: [book]")
            and T.contains(crlf_out, "Nota sopra.")
            and T.contains(crlf_out, "Nota sotto.")
            and not crlf_out:find("\r", 1, true),
        "CRLF merge preserves frontmatter, head zone and tail zone with LF output")

    -- UTF-8 BOM + CRLF on disk merges cleanly
    local bom_disk = "\239\187\191" .. crlf_disk
    local bom_out, bom_info = merge.apply(bom_disk, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(bom_info.reason == "merged" and bom_info.backup == false,
        "UTF-8 BOM file merges cleanly without safety backup")
    T.check(bom_out == crlf_out,
        "UTF-8 BOM is stripped and produces identical merged output")

    -- Format version change: unedited block needs no backup, edited block sets backup=true
    local fmt_clean_disk = with_notes:gsub('tomedown: "1%.0"', 'tomedown: "0.9"', 1)
    local fmt_clean_out, fmt_clean_info = merge.apply(fmt_clean_disk, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(fmt_clean_info.reason == "format" and fmt_clean_info.backup == false,
        "format version bump with untouched region does not trigger backup")
    T.check(T.contains(fmt_clean_out, "Nota sopra.") and T.contains(fmt_clean_out, "Nota sotto."),
        "format version bump keeps user notes")

    local fmt_edited_disk = fmt_clean_disk:gsub("> Nuova frase%.", "> Frase modificata a mano.", 1)
    local fmt_edited_out, fmt_edited_info = merge.apply(fmt_edited_disk, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(fmt_edited_info.reason == "format"
            and fmt_edited_info.backup == true
            and #fmt_edited_info.edited == 1,
        "format version bump with hand-edited region triggers safety backup")
    T.check(T.contains(fmt_edited_out, "Nota sopra.")
            and T.contains(fmt_edited_out, "> Nuova frase."),
        "format version bump refreshes region while keeping user zone")

    -- Shape mismatch: preserves frontmatter, head zone and tail zone, and sets backup=true
    local shape_disk = with_notes
        :gsub("tomedown:begin body", "tomedown:begin highlights")
        :gsub("tomedown:end body", "tomedown:end highlights")
    local shape_out, shape_info = merge.apply(shape_disk, rendered_i, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(shape_info.reason == "shape" and shape_info.backup == true,
        "shape mismatch triggers safety backup")
    T.check(T.contains(shape_out, "cssclasses: [book]")
            and T.contains(shape_out, "Nota sopra.")
            and T.contains(shape_out, "Nota sotto."),
        "shape mismatch preserves frontmatter, head zone and tail zone")

    -- Hiding 'special' removes stale special: line because special is in OWNED
    local no_special_render = rendered_i:gsub("special: %d+\n", "")
    local drop_special_out = merge.apply(with_notes, no_special_render, fps_zone,
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(not T.contains(drop_special_out, "\nspecial:")
            and T.contains(drop_special_out, "cssclasses: [book]"),
        "owned 'special' key is dropped when omitted from render while custom keys stay")

    -- Personal comment written in Obsidian under a specific quote is preserved across exports
    local annTwo = {
        { text = "Nuova frase.", chapter = "Capitolo I", page = "12", date = "03/09/2026" },
        { text = "Seconda frase.", chapter = "Capitolo I", page = "15", date = "04/09/2026" },
    }
    local rendered_two = renderBook(annTwo, { notes_title = "Le mie note" })
    local disk_with_qcomment = with_notes:gsub(
        "(%- %*%*p%. 12%*%* · 03/09/2026\n)",
        "%1\nIl mio pensiero su questa citazione specifica.\n", 1)
    local q_out, q_info = merge.apply(disk_with_qcomment, rendered_two,
        merge.fingerprints(merge.split(base_doc)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(q_info.reason == "merged" and q_info.backup == false,
        "inline comment under a quote is preserved cleanly without requiring a safety backup")
    T.check(T.contains(q_out, "Il mio pensiero su questa citazione specifica.")
            and T.contains(q_out, "> Seconda frase."),
        "inline comment stays attached under its quote when new highlights arrive")

    -- Body tags below synopsis/dashboard callouts are never mistaken for personal quote comments
    local syn_book = {
        title = "The Three Impostors",
        author = "Arthur Machen",
        status = "reading",
        progress = "40%",
        description = "<p>A strange London tale.</p>",
        tags = { "Horror", "Weird-fiction" },
        tags_managed = true,
        exported = "2026-09-26",
        annotations = {
            { text = "Nuova frase.", chapter = "Capitolo I", page = "12", date = "03/09/2026" },
        },
    }
    local syn_opts = {
        notes_title = "Le mie note",
        reading_dashboard = true,
        book_synopsis = true,
        body_tags = true,
    }
    local syn_disk = render.buildBookMd(syn_book, syn_opts)
    syn_book.tags = { "Horror", "Gothic" }
    local syn_next = render.buildBookMd(syn_book, syn_opts)
    local syn_merged, syn_info = merge.apply(syn_disk, syn_next,
        merge.fingerprints(merge.split(syn_disk)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(syn_info.reason == "merged" and syn_info.backup == false
            and not T.contains(syn_merged, "Weird-fiction")
            and T.contains(syn_merged, "▪ *#Horror* · *#Gothic*"),
        "body_tags under synopsis callout update cleanly without duplication or stale copies")

    -- Callout personal note (> [!note] Note) coexists cleanly with Obsidian quote comments
    local cn_ann = {
        { text = "Citazione con callout.", chapter = "Cap I", page = "8", date = "03/09/2026", note = "Nota da KOReader" },
    }
    local cn_base = renderBook(cn_ann, { notes_title = "Le mie note", note_style = "callout" })
    local cn_disk = cn_base .. ""
    cn_disk = cn_disk:gsub("(> Nota da KOReader\n)", "%1\nCommento aggiunto in Obsidian sotto il callout.\n", 1)
    cn_ann[1].note = "Nota aggiornata da KOReader"
    local cn_next = renderBook(cn_ann, { notes_title = "Le mie note", note_style = "callout" })
    local cn_merged, cn_info = merge.apply(cn_disk, cn_next,
        merge.fingerprints(merge.split(cn_base)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(cn_info.reason == "merged" and cn_info.backup == false
            and T.contains(cn_merged, "> [!note] Note\n> Nota aggiornata da KOReader")
            and T.contains(cn_merged, "Commento aggiunto in Obsidian sotto il callout."),
        "callout personal notes update cleanly while preserving Obsidian quote comments below them")

    -- Switching highlight_separator (dots <-> editorial_dots <-> line <-> none) in preserve mode
    -- never mistakes '· · ·' or editorial '**Note:**' for user comments, and preserves real user comments
    local sep_ann = {
        { text = "Prima citazione.", chapter = "Cap I", page = "3", date = "03/09/2026", note = "Nota KO" },
        { text = "Seconda citazione.", chapter = "Cap I", page = "4", date = "03/09/2026" },
    }
    local sep_dots_md = renderBook(sep_ann, { notes_title = "Le mie note", highlight_separator = "dots" })
    local sep_line_md = renderBook(sep_ann, { notes_title = "Le mie note", highlight_separator = "line" })
    local dots_to_line, dtl_info = merge.apply(sep_dots_md, sep_line_md,
        merge.fingerprints(merge.split(sep_dots_md)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(dtl_info.reason == "merged" and dtl_info.backup == false
            and not T.contains(dots_to_line, "· · ·")
            and T.contains(dots_to_line, "## Cap I"),
        "switching highlight_separator from dots to line in preserve mode removes · · · without false backup")

    local sep_ed_md = renderBook(sep_ann, { notes_title = "Le mie note", highlight_separator = "editorial_dots" })
    local sep_ed_with_comment = sep_ed_md:gsub("(%*%*Note:%*%* Nota KO\n)", "%1\nCommento Obsidian sotto editorial.\n", 1)
    local ed_to_dots, etd_info = merge.apply(sep_ed_with_comment, sep_dots_md,
        merge.fingerprints(merge.split(sep_ed_md)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(etd_info.reason == "merged" and etd_info.backup == false
            and T.contains(ed_to_dots, "Commento Obsidian sotto editorial.")
            and not T.contains(ed_to_dots, "**Note:** Nota KO"),
        "switching from editorial_dots to dots preserves Obsidian comment and drops old editorial Note line")

    -- List-item highlights: preserve Obsidian comments both within list-item mode
    -- and when toggling between classic and list-item format
    local li_ann = {
        { text = "Citazione list-item.", chapter = "Cap I", page = "12", date = "03/09/2026", color = "yellow", context = "ctx", note = "Nota KO", id_seed = "s1" },
        { text = "Citazione speciale.", chapter = "Cap I", page = "14", date = "03/09/2026", special = true, color = "red", id_seed = "s2" },
    }
    local li_md = renderBook(li_ann, {
        notes_title = "Le mie note",
        list_item_highlights = true,
        highlight_color = true,
        color_aliases = { yellow = "#key", red = "#crit" },
        highlight_context = true,
        block_ids = true,
        special_marker = "bold",
    })
    local classic_md = renderBook(li_ann, {
        notes_title = "Le mie note",
        list_item_highlights = false,
        highlight_color = true,
        color_aliases = { yellow = "#key", red = "#crit" },
        highlight_context = true,
        block_ids = true,
        special_marker = "bold",
    })
    local li_with_comment = li_md:gsub("(>   %- %*%*Note:%*%* Nota KO\n)", "%1\nCommento personale sotto list-item.\n", 1)
    local li_ann_plus = {
        li_ann[1],
        li_ann[2],
        { text = "Terza citazione nuova.", chapter = "Cap I", page = "20", date = "04/09/2026", id_seed = "s3" },
    }
    local li_md_plus = renderBook(li_ann_plus, {
        notes_title = "Le mie note",
        list_item_highlights = true,
        highlight_color = true,
        color_aliases = { yellow = "#key", red = "#crit" },
        highlight_context = true,
        block_ids = true,
        special_marker = "bold",
    })
    local li_merged, li_info = merge.apply(li_with_comment, li_md_plus,
        merge.fingerprints(merge.split(li_md)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(li_info.reason == "merged" and li_info.backup == false
            and T.contains(li_merged, "Commento personale sotto list-item.")
            and T.contains(li_merged, "Terza citazione nuova."),
        "list_item_highlights preserves user comments under nested Context/Note on re-export")

    local li_to_classic, ltc_info = merge.apply(li_with_comment, classic_md,
        merge.fingerprints(merge.split(li_md)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(ltc_info.reason == "merged" and ltc_info.backup == false
            and T.contains(li_to_classic, "Commento personale sotto list-item."),
        "switching from list_item_highlights to classic preserves user comments via canonicalQuoteKey")

    local classic_with_comment = classic_md:gsub("(%*%*Citazione speciale%.%*%* %^hl%-[%w%-]+\n\n%- %*%*p%. 14%*%*[^\n]+\n)", "%1\nCommento su speciale.\n", 1)
    local classic_to_li, ctl_info = merge.apply(classic_with_comment, li_md,
        merge.fingerprints(merge.split(classic_md)),
        { mode = "preserve", notes_title = "Le mie note" })
    T.check(ctl_info.reason == "merged" and ctl_info.backup == false
            and T.contains(classic_to_li, "Commento su speciale."),
        "switching from classic to list_item_highlights preserves user comments on styled quotes")
end

-- ------------------------------------------------------------ PDF snapshots merge (Improvement #5)
do
    local prose_only = renderBook({
        { text = "Normal prose sentence.", chapter = "Ch 1", page = "6", date = "06/12/2026", id = "hl-p1" },
    }, { block_ids = true })
    local prose_with_comment = prose_only:gsub("(%- %*%*p%. 6%*%*[^\n]+\n)", "%1\nNota prosa.\n", 1)

    local merged_off_auto, info_oa = merge.apply(prose_with_comment, prose_only,
        merge.fingerprints(merge.split(prose_only)), { mode = "preserve" })
    T.check(info_oa.reason == "merged" and info_oa.backup == false
            and T.contains(merged_off_auto, "Nota prosa."),
        "prose highlight preserves user comment across off <-> auto")

    local snap_1 = renderBook({
        {
            text = "E = mc2",
            snapshot = "snapshots/Book-p6-deadbeef.png",
            chapter = "Ch 1",
            page = "6",
            date = "06/12/2026",
            id = "hl-eq1",
        },
    }, { block_ids = true })
    local snap_with_comment = snap_1:gsub("(%- %*%*p%. 6%*%*[^\n]+\n)", "%1\nNota equazione.\n", 1)
    local snap_renamed = renderBook({
        {
            text = "E = mc2",
            snapshot = "assets/snaps/Book-p6-deadbeef.png",
            chapter = "Ch 1",
            page = "6",
            date = "06/12/2026",
            id = "hl-eq1",
        },
    }, { block_ids = true })
    local merged_snap, info_snap = merge.apply(snap_with_comment, snap_renamed,
        merge.fingerprints(merge.split(snap_1)), { mode = "preserve" })
    T.check(info_snap.reason == "merged" and info_snap.backup == false
            and T.contains(merged_snap, "Nota equazione."),
        "snapshot highlight preserves user comment across snapshots folder rename and auto <-> all")
end

-- feat/new-yaml: conditional last_read ownership
do
    local disk_lr = renderBook({
        { text = "Quote.", chapter = "Ch 1", page = "1", date = "01/12/2026" },
    })
    disk_lr = disk_lr:gsub("(exported: [^\n]+\n)", "%1last_read: 2025-01-01\n", 1)
    local render_no_lr = renderBook({
        { text = "Quote.", chapter = "Ch 1", page = "1", date = "01/12/2026" },
    })

    local kept_lr = merge.apply(disk_lr, render_no_lr, nil, { mode = "preserve" })
    T.check(T.contains(kept_lr, "last_read: 2025-01-01"),
        "without last_read_owned, manual last_read stays untouched on preserve merge")

    local dropped_lr = merge.apply(disk_lr, render_no_lr, nil,
        { mode = "preserve", last_read_owned = true })
    T.check(not T.contains(dropped_lr, "last_read:"),
        "with last_read_owned, stale last_read is removed when turned off")
end

T.finish("test_merge")
