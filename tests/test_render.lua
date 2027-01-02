-- tests for tomedown_render.lua (almost pure module: only tomedown_i18n)
local HERE = arg[0]:match("^(.*)/") or "."
package.path = HERE .. "/?.lua;" .. package.path
local T = require("common")
local render = require("tomedown_render")

local book = {
    title = "The Three Impostors",
    author = "Arthur Machen",
    exported = "2026-09-26",
    count = 2,
    annotations = {
        {
            text = "Prima frase.",
            note = "nota utente",
            chapter = "Capitolo I",
            page = "10",
            date = "02/09/2026",
        },
        {
            text = "Seconda riga.",
            chapter = "Capitolo II",
            page = "38",
            date = "03/09/2026",
        },
    },
}

local md = render.buildBookMd(book)
T.check(md:sub(1, 4) == "---\n", "frontmatter opens with ---")
T.check(T.contains(md, 'title: "The Three Impostors"'), "frontmatter title")
T.check(T.contains(md, 'author: "Arthur Machen"'), "frontmatter author")
T.check(T.contains(md, "exported: 2026-09-26"), "frontmatter exported")
T.check(T.contains(md, "highlights: 2"), "frontmatter highlights")
T.check(T.contains(md, "special: 0"), "frontmatter special count")
T.check(T.contains(md, "  - ebook"), "tag ebook")
T.check(not T.contains(md, "kindle"), "the old kindle tag is gone")
T.check(T.contains(md, "  - highlights"), "tag highlights")
T.check(not T.contains(md, "series:"), "no series line when absent")
T.check(not T.contains(md, "language:"), "no language line when absent")
T.check(not T.contains(md, "pages:"), "no pages line when absent")
T.check(not T.contains(md, "status:"), "no status line when absent")
T.check(not T.contains(md, "progress:"), "no progress line when absent")
T.check(not T.contains(md, "# The Three Impostors"), "no h1 in the body")
T.check(not T.contains(md, "*Arthur Machen*"), "author stays in the frontmatter only")
T.check(T.contains(md, "# **2 highlights**"), "highlight count as a heading")
T.check(T.contains(md, "\n# Capitolo I"), "first chapter")
T.check(T.contains(md, "\n# Capitolo II"), "second chapter")
T.check(T.contains(md, "> Prima frase."), "quote 1")
T.check(T.contains(md, "> Seconda riga."), "quote 2")
T.check(T.contains(md, "- **p. 10** · 02/09/2026\n  - **Note** — *nota utente*"),
    "meta row with page, date and note")
T.check(T.contains(md, "- **p. 38** · 03/09/2026"), "meta row without note")
local i10 = md:find("- **p. 10**", 1, true)
local i38 = md:find("- **p. 38**", 1, true)
T.check(i10 < i38, "highlights stay in page order")
T.check(md:sub(-1) == "\n", "ends with a newline")
T.check(not T.contains(md, "cover"), "no cover in the markdown")
T.check(not T.contains(md, "![]("), "no image in the markdown")

-- separators: the frontmatter rule, under the stats, between chapters,
-- never at the end of the file
T.check(T.contains(md, "# **2 highlights**\n\n---\n\n# Capitolo I"),
    "separator between the stats and the first chapter")
T.check(T.contains(md, "- **p. 10** · 02/09/2026\n  - **Note** — *nota utente*\n\n---\n\n# Capitolo II"),
    "separator when the chapter changes")
-- markers carry a hash; strip it when asserting literal marker text
local plain_md = (md:gsub(" hash=%w+", ""))
T.check(T.contains(plain_md, "---\n\n\n" .. render.beginMarker("body")
    .. "\n\n---\n\n# **2 highlights**"),
    "the body opens with a rule after two blank lines, inside the body region")
local doubled = select(2, md:gsub("%-%-%-\n\n%-%-%-", ""))
T.check(doubled == 0,
    "the frontmatter rule and the body rule never touch: " .. doubled)
T.check(md:match("%-%-%-%s*$") == nil, "no separator at the end of the file")

-- region markers: a single generated region per file, always paired
local begins = {}
for name in md:gmatch("<!%-%- tomedown:begin ([%w_]+)[^\n]*%-%->") do
    begins[#begins + 1] = name
end
T.check(table.concat(begins, ",") == "body",
    "one book region, named body: " .. table.concat(begins, ","))
local ends = select(2, md:gsub("<!%-%- tomedown:end[^\n]*%-%->", ""))
T.check(ends == 1, "one end marker: " .. ends)
local body_tail = render.endMarker("body")
T.check(md:sub(-#body_tail - 1) == body_tail .. "\n",
    "the file ends on the end marker, no trailing blank line")
T.check(T.contains(md, 'tomedown: "1.0"'), "format stamp in the book frontmatter")

-- markers: the begin carries the digest of the block, the end is plain
T.check(T.contains(md, "hash="), "the begin marker carries a hash")
T.check(T.contains(md, "⛔ generated below: do not edit inside"),
    "the begin marker tells the block is generated")
T.check(render.endMarker("body") == "<!-- tomedown:end body -->",
    "the end marker is plain")
T.check(render.digest("  x  ") == render.digest("x"),
    "the digest ignores surrounding whitespace")
T.check(#render.digest("x") == 8, "the digest is the short hash")
T.check(not T.contains(render.beginMarker("body"), "hash="),
    "a marker built without a hash stays hash-free")

-- the notes heading: titles the writable zone above the marker,
-- outside the hashed block, and only appears with opts.notes_title
T.check(not T.contains(md, "tomedown:notes"),
    "no heading without opts.notes_title")
local headed = render.buildBookMd(book, { notes_title = "My notes..." })
T.check(T.contains(headed, "## My notes... <!-- tomedown:notes -->"),
    "the heading titles the zone")
T.check(headed:find('---\n## My notes... <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin body", 1, true) ~= nil,
    "rule, heading, two blank lines, marker")
T.check(select(2, headed:gsub("tomedown:notes", "")) == 1, "one heading only")
T.check(headed:match("tomedown:begin body hash=(%w+)")
        == md:match("tomedown:begin body hash=(%w+)"),
    "the heading sits outside the hashed block")
T.check(not T.contains(render.buildBookMd(book, { notes_title = "" }),
    "tomedown:notes"), "an empty title exports no heading")
local headed_index = render.buildIndexMd({}, { notes_title = "Appunti" })
T.check(headed_index:find('---\n## Appunti <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin index", 1, true) ~= nil,
    "the index gets the heading too")

-- the invitation of older builds is never written again: the room
-- alone opens the zone, and opts.notes_invite is not honoured anymore
local INVITE = render.notesInvite()
T.check(not T.contains(headed, INVITE),
    "no invitation in the book file")
local invited = render.buildBookMd(book,
    { notes_title = "My notes...", notes_invite = true })
T.check(invited == headed, "opts.notes_invite is ignored since 1.0")
T.check(invited:find('---\n## My notes... <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin body", 1, true) ~= nil,
    "the zone opens with the heading and the room to write")
T.check(invited:match("tomedown:begin body hash=(%w+)")
        == md:match("tomedown:begin body hash=(%w+)"),
    "the room lives outside the hashed block")
local invited_index = render.buildIndexMd({},
    { notes_title = "Appunti", notes_invite = true })
T.check(invited_index:find('---\n## Appunti <!-- tomedown:notes -->\n\n\n'
        .. "<!-- tomedown:begin index", 1, true) ~= nil
        and not T.contains(invited_index, INVITE),
    "the index zone opens with the room, without the invitation")
local bare_invited = render.buildIndexMd({}, { notes_invite = true })
T.check(not T.contains(bare_invited, "tomedown:notes")
        and not T.contains(bare_invited, INVITE),
    "no heading and no invitation either")

-- markers=false is the export behind preserve off: no handles at all
-- and no heading either — nothing to merge (every run overwrites) and
-- nothing to write under (the next export would take it away)
local unmarked = render.buildBookMd(book,
    { notes_title = "My notes...", markers = false })
T.check(not T.contains(unmarked, "tomedown:begin")
        and not T.contains(unmarked, "tomedown:end")
        and not T.contains(unmarked, "tomedown:notes")
        and not T.contains(unmarked, "## My notes"),
    "markers=false writes no markers, no tag and no heading")
T.check(not T.contains(unmarked, INVITE),
    "nor the invitation of older builds")
-- apart from the handles and the zone framed around them the two
-- documents are byte for byte the same
local dehandled = (headed:gsub("<!%-%- tomedown:begin body[^\n]*%-%->\n", ""))
dehandled = (dehandled:gsub("<!%-%- tomedown:end body[^\n]*%-%->\n?", ""))
dehandled = (dehandled:gsub(
    "## My notes%.%.%. <!%-%- tomedown:notes %-%->\n\n\n", "", 1))
T.check(dehandled == unmarked,
    "markers=false only takes the handles and the zone's frame out")
local unmarked_index = render.buildIndexMd({},
    { notes_title = "Appunti", markers = false })
T.check(not T.contains(unmarked_index, "## Appunti")
        and not T.contains(unmarked_index, "tomedown:begin"),
    "the plain index carries no heading and no handles")
T.check(not T.contains(render.buildBookMd(book, { markers = false }),
    "tomedown:begin"), "no heading, no handles either")

-- no chapters: the body has only the HIGHLIGHTS heading
local noChapters = render.buildBookMd({
    title = "Senza capitoli",
    count = 1,
    annotations = { { text = "Solo testo", page = "1" } },
})
local body_h1 = select(2, noChapters:gsub("\n# ", ""))
T.check(body_h1 == 1, "without chapters only HIGHLIGHTS is an H1: " .. body_h1)
T.check(noChapters:match("%-%-%-%s*$") == nil, "chapterless: no separator at the end")

-- mixed chapters: annotations without a chapter use the given label
local mixed = render.buildBookMd({
    title = "Misto",
    count = 2,
    annotations = {
        { text = "A", chapter = "Capitolo I" },
        { text = "B" },
    },
}, { no_chapter_label = "Senza capitolo" })
T.check(T.contains(mixed, "\n# Capitolo I"), "chapter present")
T.check(T.contains(mixed, "\n# Senza capitolo"), "fallback label")
T.check(not T.contains(mixed, "\n## No chapter"), "no leftover English msgid")

-- multiline note flattened onto one line
local multi = render.buildBookMd({
    title = "Note",
    count = 1,
    annotations = { { text = "X", note = "riga1\nriga2" } },
})
T.check(T.contains(multi, "**Note** — riga1\n  riga2"), "multiline note keeps its lines")
T.check(not T.contains(multi, "riga1 riga2"), "the lines are not flattened")

-- a blank line inside the note becomes a paragraph break
local para = render.buildBookMd({
    title = "Par",
    count = 1,
    annotations = { { text = "Y", note = "a\n\nb" } },
})
T.check(T.contains(para, "**Note** — a\n\n  b"), "blank line in the note")

-- a note without page/date: the note is the meta row
local only_note = render.buildBookMd({
    title = "SoloNota",
    count = 1,
    annotations = { { text = "Z", note = "solo nota" } },
})
T.check(T.contains(only_note, "- **Note** — *solo nota*"), "note-only annotation")

-- nested under a meta row: the continuation lines indent deeper
local nest = render.buildBookMd({
    title = "Nido", count = 1,
    annotations = { { text = "W", page = 5, date = "01/02/2026", note = "a\nb" } },
})
T.check(T.contains(nest, "- **p. 5** · 01/02/2026\n  - **Note** — a\n    b"),
    "note nested under the meta row")

-- no page/date/note: ellipsis
local bare = render.buildBookMd({
    title = "Nudo",
    count = 1,
    annotations = { { text = "Y" } },
})
T.check(T.contains(bare, "- …"), "empty meta with ellipsis")

-- escaping YAML
local escaped = render.buildBookMd({
    title = 'Dice "ciao"\nalla fine',
    author = "A\\B",
    count = 0,
    annotations = {},
})
T.check(T.contains(escaped, 'title: "Dice \\"ciao\\" alla fine"'), "quotes and newline in the title")
T.check(T.contains(escaped, 'author: "A\\\\B"'), "backslash in the author")

-- ---------------------------------------------------------- rich frontmatter
local rich = render.buildBookMd({
    title = "The Three Impostors",
    author = "Arthur Machen",
    series = "The Three Impostors",
    series_index = 3,
    language = "it",
    pages = 1140,
    exported = "2026-09-26",
    count = 2,
    status = "reading",
    progress = "96%",
    keywords = { "horror", "gothic-fiction" },
    annotations = { { text = "Riga.", page = "1" } },
})
T.check(T.contains(rich, 'series: "The Three Impostors"'), "frontmatter series")
T.check(T.contains(rich, "series_index: 3"), "series_index as a number, unquoted")
T.check(T.contains(rich, 'language: "it"'), "frontmatter language")
T.check(T.contains(rich, "pages: 1140"), "frontmatter pages")
T.check(T.contains(rich, 'status: "reading"'), "frontmatter status")
T.check(T.contains(rich, 'progress: "96%"'), "frontmatter progress")
local fm = rich:match("^%-%-%-\n(.-)\n%-%-%-\n")
local seq = {
    "title:", "author:", "series:", "series_index:", "language:", "pages:",
    "exported:", "highlights:", "status:", "progress:", "tags:",
}
local last, order_ok = 0, fm ~= nil
for __, key in ipairs(seq) do
    local pos = fm and fm:find(key, 1, true)
    if not pos or pos < last then
        order_ok = false
    end
    last = pos or last
end
T.check(order_ok, "frontmatter keys in the documented order")
local t1 = rich:find("  - ebook", 1, true)
local t2 = rich:find("  - highlights", 1, true)
local t3 = rich:find("  - horror", 1, true)
local t4 = rich:find("  - gothic-fiction", 1, true)
T.check(t1 and t2 and t3 and t4 and t1 < t2 and t2 < t3 and t3 < t4,
    "tags: ebook, highlights, then the book keywords")
for __, key in ipairs({ "published:", "rating:", "review:", "date_started:",
        "date_finished:", "collections:" }) do
    T.check(not rich:find(key, 1, true),
        "a normal book carries no imported field: " .. key)
end

-- imported book information: present only when the reader imported this
-- one book, in a fixed order before the tags
local importedBook = render.buildBookMd({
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
    annotations = { { text = "Riga.", page = "1" } },
})
T.check(T.contains(importedBook, 'published: "1999-05"'),
    "the publication date is quoted")
T.check(T.contains(importedBook, "rating: 4"), "the rating is a number")
T.check(T.contains(importedBook, 'review: "Bello e davvero intenso."'),
    "the review is a quoted one-liner")
T.check(T.contains(importedBook, "date_started: 2026-09-10"),
    "the reading start date is an unquoted native ISO date")
T.check(T.contains(importedBook, "date_finished: 2026-10-01"),
    "the reading finish date is an unquoted native ISO date")
T.check(T.contains(importedBook, "collections:\n  - Fantascienza\n  - Da leggere"),
    "the collections are a list")
local importedFm = importedBook:match("^%-%-%-\n(.-)\n%-%-%-\n")
local importedOrder = { "status:", "published:", "rating:", "review:",
    "date_started:", "date_finished:", "collections:", "tags:" }
local lastImported = 0
for __, key in ipairs(importedOrder) do
    local pos = importedFm and importedFm:find(key, 1, true)
    if not pos or pos < lastImported then
        lastImported = -1
        break
    end
    lastImported = pos
end
T.check(lastImported ~= -1,
    "the imported fields sit between progress and tags")
T.check(T.contains(importedBook, '  - "rating"') == false,
    "the rating field itself is never mistaken for a tag")

-- per book tags: chosen at the book menu, washed in with ebook,
-- highlights and the keywords, and receipted in the internal ledger
local bookTagged = render.buildBookMd({
    title = "The Three Impostors",
    keywords = { "horror" },
    tags = { "Horror", "Psicologico", "ebook" },
    tags_managed = true,
    count = 1,
    annotations = { { text = "X" } },
})
local b1 = bookTagged:find("  - ebook", 1, true)
local b2 = bookTagged:find("  - highlights", 1, true)
local b3 = bookTagged:find("  - horror", 1, true)
local b4 = bookTagged:find("  - Psicologico", 1, true)
T.check(b1 and b2 and b3 and b4 and b1 < b2 and b2 < b3 and b3 < b4,
    "the book tags join the list after the keywords, without duplicates")
T.check(select(2, (bookTagged:match("tags:\n(.-)\ntomedown_book_tags:")
        or ""):gsub("%- ebook", "")) == 1,
    "ebook is written once even when the book chose it too")
T.check(T.contains(bookTagged,
        "  - Psicologico\ntomedown_book_tags:\n  - Horror\n  - Psicologico\n  - ebook\n---"),
    "the ledger lists only the tags the menu manages")
T.check(not T.contains(bookTagged, "tomedown_book_tags:\n  - horror"),
    "a keyword is not in the ledger")
T.check(T.contains(render.buildBookMd({
    title = "T", tags = { "Horror" }, tags_managed = true,
    count = 0, annotations = {},
}, { markers = false }), "tomedown_book_tags:\n  - Horror"),
    "the ledger of chosen tags is written without markers too")

-- a tag that is only digits is not valid for Obsidian, and a tag YAML
-- would type as a number or a boolean is quoted so the list stays strings
local yamlTags = render.buildBookMd({
    title = "T",
    keywords = { "1500", "1500s", "true", "no", "null", "2026-11-01" },
    count = 0,
    annotations = {},
})
T.check(not T.contains(yamlTags, "  - 1500\n"),
    "a numeric-only keyword never reaches the frontmatter")
T.check(T.contains(yamlTags, '  - "1500s"'),
    "a digit-led tag is quoted for YAML")
T.check(T.contains(yamlTags, '  - "true"'), "a boolean-looking tag is quoted")
T.check(T.contains(yamlTags, '  - "no"'), "a yes/no-looking tag is quoted")
T.check(T.contains(yamlTags, '  - "null"'), "a null-looking tag is quoted")
T.check(T.contains(yamlTags, '  - "2026-11-01"'), "a date-like tag is quoted")
local numericBook = render.buildBookMd({
    title = "T", tags = { "Storico", "1500", "Paranormale" },
    tags_managed = true, count = 0, annotations = {},
})
T.check(not T.contains(numericBook, "1500"),
    "a numeric tag stays out of tags and ledger")
T.check(T.contains(numericBook, "  - Storico")
        and T.contains(numericBook, "  - Paranormale"),
    "the valid tags around it still render")

local bookUnmanaged = render.buildBookMd({
    title = "T", keywords = { "horror" }, count = 0, annotations = {},
})
T.check(not T.contains(bookUnmanaged, "tomedown_book_tags"),
    "a book that never chose writes no ledger")

-- cleared tags: the empty ledger is the signal the merge needs, and it
-- exists only with markers (without them the whole file is rewritten)
local cleared = render.buildBookMd({
    title = "T", tags = {}, tags_managed = true, count = 0, annotations = {},
})
T.check(T.contains(cleared, "tomedown_book_tags: []"),
    "cleared tags leave an empty ledger")
T.check(not T.contains(render.buildBookMd({
    title = "T", tags = {}, tags_managed = true, count = 0, annotations = {},
}, { markers = false }), "tomedown_book_tags"),
    "no ledger without markers: the file is replaced whole")

local idxBook = render.buildBookMd({
    title = "T",
    series = "S",
    series_index = "1.5",
    annotations = {},
})
T.check(T.contains(idxBook, 'series_index: "1.5"'), "string series_index is quoted")
T.check(not T.contains(idxBook, "status:"), "status still absent without data")

local weird = render.buildBookMd({
    title = "T",
    keywords = { "Sci-Fi & Fantasy" },
    annotations = {},
})
T.check(T.contains(weird, "  - Sci-Fi\n  - Fantasy"),
    "conjunction & splits compound keyword into separate capitalized tags")

-- ------------------------------------------------------------ page bookmarks
local bmBook = render.buildBookMd({
    title = "T",
    count = 1,
    annotations = { { text = "Evidenziato", page = "1" } },
    bookmarks = {
        { text = "Nota segnalibro", page = "5", date = "01/09/2026" },
        { page = "7", date = "02/09/2026" },
    },
})
T.check(T.contains(bmBook, "\n# Page bookmarks"), "bookmarks heading")
T.check(T.contains(bmBook, "> Nota segnalibro"), "bookmark note quoted")
T.check(T.contains(bmBook, "- **p. 5** · 01/09/2026"), "bookmark meta row")
T.check(T.contains(bmBook, "- **p. 7** · 02/09/2026"), "bookmark without note: meta only")
T.check(T.contains(bmBook, "# **1 highlight**"), "highlight count kept")
local iHl = bmBook:find("> Evidenziato", 1, true)
local iSect = bmBook:find("\n# Page bookmarks", 1, true)
T.check(iHl and iSect and iHl < iSect, "the section comes after the highlights")
T.check(T.contains(bmBook, "\n\n---\n\n# Page bookmarks"),
    "separator before the bookmarks section")
local quoted = select(2, bmBook:gsub("> ", ""))
T.check(quoted == 2, "the highlight and the bookmark note: " .. quoted)

local onlyBookmarks = render.buildBookMd({
    title = "Solo bm",
    count = 0,
    annotations = {},
    bookmarks = { { page = "1", date = "01/01/2026" } },
})
T.check(not T.contains(onlyBookmarks, "# **0 highlight"), "no zero count line")
T.check(T.contains(onlyBookmarks, "\n# Page bookmarks"), "bookmark-only book gets the section")
T.check(select(2, onlyBookmarks:gsub("\n%-%-%-\n", "")) == 2,
    "bookmark-only: frontmatter rule and body rule, nothing else")
T.check(not T.contains(md, "Page bookmarks"), "no section without bookmarks")

-- ---------------------------------------------------------------- cover
local withCover = render.buildBookMd(book, { cover = "covers/The Three Impostors.jpg" })
T.check(T.contains(withCover, 'cover: "covers/The Three Impostors.jpg"'), "cover in the frontmatter")
T.check(T.contains(withCover,
    '<p align="center"><img src="covers/The Three Impostors.jpg" alt="" style="object-fit:contain;width:400px;height:533px"></p>'),
    "cover embedded in the body, centered")
T.check(T.contains(withCover, "</p>\n\n---\n\n# **2 highlights**"),
    "the rule between the cover and the highlights heading")
local img_pos = withCover:find("<img ", 1, true)
local hl_pos = withCover:find("# **2 highlights", 1, true)
T.check(img_pos and hl_pos and img_pos < hl_pos, "the cover sits before the highlights heading")
local doubledCover = select(2, withCover:gsub("%-%-%-\n\n%-%-%-", ""))
T.check(doubledCover == 0,
    "with a cover no two rules touch: " .. doubledCover)
local withUnderscoreCover = render.buildBookMd(book, { cover = "_covers/The Three Impostors.jpg" })
T.check(T.contains(withUnderscoreCover, 'cover: "_covers/The Three Impostors.jpg"'),
    "custom _covers in frontmatter")
T.check(T.contains(withUnderscoreCover, '<img src="_covers/The Three Impostors.jpg"'),
    "custom _covers in image tag")
local withTopolinoCover = render.buildBookMd(book, { cover = "Topolino/The Three Impostors.jpg" })
T.check(T.contains(withTopolinoCover, 'cover: "Topolino/The Three Impostors.jpg"'),
    "arbitrary custom cover folder in frontmatter")
T.check(render.coverImg('a"b.jpg', 90, 120):find("a&quot;b.jpg", 1, true) ~= nil,
    "a quote in the path is escaped for the attribute")

-- ---------------------------------------------------------------- callout
local plainCallout = render.buildBookMd({
    title = "P",
    count = 1,
    annotations = { { text = "Riga uno\nRiga due" } },
})
T.check(not T.contains(plainCallout, "[!highlight]"), "no callout by default")
local allCallout = render.buildBookMd({
    title = "P",
    count = 2,
    annotations = { { text = "Uno" }, { text = "Due", special = true } },
}, { callout = true })
T.check(select(2, allCallout:gsub("%[!highlight%]", "")) == 2,
    "the option turns every highlight into a callout")
T.check(T.contains(allCallout, "> [!highlight]\n> Uno"), "callout marker before the text")
T.check(T.contains(allCallout, "> [!highlight]\n> Due"), "multi-line text stays inside the callout")
local onlySpecial = render.buildBookMd({
    title = "P",
    count = 2,
    annotations = { { text = "Uno" }, { text = "Due", special = true } },
})
T.check(select(2, onlySpecial:gsub("%[!highlight%]", "")) == 1,
    "without the option only the special one is a callout")
T.check(T.contains(onlySpecial, "> [!highlight]\n> Due"), "special one rendered as callout")
T.check(T.contains(onlySpecial, "\n> Uno\n"), "the plain one stays a blockquote")

-- ---------------------------------------------------------------- index
local index = render.buildIndexMd({}, {})
T.check(T.contains(index, 'title: "Book index"'), "index default title in the frontmatter")
T.check(not T.contains(index, "# Book index"), "no h1 in the index")
T.check(T.contains(index, "_No exported books with highlights._"), "empty index")
T.check(T.contains(index, "  - index"), "tag index")
T.check(T.contains(index, "---\n"), "index frontmatter")
T.check(T.contains(index, "  - ebook"), "tag ebook in the index")
T.check(not T.contains(index, "kindle"), "the old kindle tag is gone from the index")
local plain_index = (index:gsub(" hash=%w+", ""))
T.check(T.contains(plain_index, "---\n\n\n" .. render.beginMarker("index")
    .. "\n\n---\n\n_No exported"),
    "the empty index opens the body with a rule after two blank lines")
T.check(index:match("tomedown: \"1%.0\"") ~= nil, "format stamp in the index frontmatter")
T.check(select(2, index:gsub("<!%-%- tomedown:end[^\n]*%-%->", "")) == 1,
    "the empty index still closes its region")
local index_tail = render.endMarker("index")
T.check(index:sub(-#index_tail - 1) == index_tail .. "\n",
    "the index ends on its end marker, no trailing blank line")
T.check(not T.contains(index, "click a title"), "no stats line without books")

local rows = render.buildIndexMd({
    {
        link = "Arthur Machen - The Three Impostors",
        title = "The Three Impostors",
        author = "Arthur Machen",
        count = 2,
    },
    {
        link = "Altro Autore - Altro",
        title = "Altro",
        author = "A | B",
        count = 0,
    },
}, { title = "Indice dei libri", exported = "2026-09-26" })

T.check(not T.contains(rows, "# Indice dei libri"), "no h1 in the index")
T.check(T.contains(rows, 'title: "Indice dei libri"'), "index frontmatter")
T.check(T.contains(rows, "| Book | Author | Highlights |"),
    "table header: adaptive columns, no export date")
T.check(not T.contains(rows, "| Cover |"), "no cover column when the option is off")
T.check(not T.contains(rows, "Last export"),
    "the export date column is gone")
T.check(T.contains(rows, "|:---|:---|---:|"), "table separators")
T.check(T.contains(rows, "[[Arthur Machen - The Three Impostors\\|The Three Impostors]]"), "wikilink with alias")
T.check(T.contains(rows, "| Arthur Machen | 2 |"), "author and count in the row")
T.check(T.contains(rows, "| A \\| B | 0 |"), "pipes escaped, count zero")
local order = rows:find("[[Arthur Machen - The Three Impostors\\|The Three Impostors]]", 1, true)
local order2 = rows:find("[[Altro Autore - Altro\\|Altro]]", 1, true)
T.check(order2 < order, "author order is the default for My books")
T.check(T.contains(rows, "### ▪ My books (2)"),
    "the plain group keeps its heading even when it is alone")
T.check(not T.contains(rows, "Series books"),
    "no series heading without series books")
local plain_rows = (rows:gsub(" hash=%w+", ""))
T.check(T.contains(plain_rows,
    "---\n\n\n" .. render.beginMarker("index")
    .. "\n\n---\n\n**2 books** · **2 highlights**\n\n### ▪ My books (2)\n\n| Book |"),
    "the stats line, the heading and then the table")

local single = render.buildIndexMd({
    {
        link = "Autore - Solo",
        title = "Solo",
        author = "Autore",
        count = 1,
    },
}, { title = "Indice", exported = "2026-10-02" })
T.check(T.contains(single, "**1 book** · **1 highlight**"),
    "singular stats line with one book and one highlight")

-- alias: no characters that break the wikilink
local clean = render.alias("Titolo [x] #y | z ^w")
T.check(not clean:find("[", 1, true) and not clean:find("|", 1, true),
    "alias without brackets or pipes")
T.check(not clean:find("%s%s"), "alias without double spaces")
T.check(render.alias("") == "", "empty alias")
T.check(render.alias(nil) == "", "alias with nil")

-- title with pipe: the index alias stays valid
local pipeIndex = render.buildIndexMd({
    { link = "Base", title = "A | B", author = "Aut", count = 1 },
})
local line = pipeIndex:match("| %[[^\n]+")
T.check(line and T.contains(line, "[[Base\\|A B]]"),
    "title with pipe: the alias stays a single valid wikilink")
T.check(line and line:gsub("[^|]", "") == "|||||",
    "the row has the right number of columns (4 separators + the escaped one)")

-- index v3: cover column, series and status cells
local covered = render.buildIndexMd({
    {
        link = "Autore - Titolo",
        title = "Titolo",
        author = "Autore",
        series = "Saga",
        series_index = 2,
        status = "reading",
        count = 3,
        cover = "covers/Autore - Titolo.jpg",
    },
}, { show_covers = true })
T.check(T.contains(covered,
    "| Cover | Book | Author | Series | Status | Highlights |"),
    "header with the cover column, no export date")
T.check(T.contains(covered,
    '<img src="covers/Autore - Titolo.jpg" alt="" style="object-fit:contain;width:90px;height:120px">'),
    "cover cell in the index row")
T.check(T.contains(covered, "| Saga #2 |"), "series cell with the series index")
T.check(T.contains(covered, "| ◐ Reading | 3 |"), "status cell translated to English")
T.check(T.contains(covered, "### ▸ Reading now (1)"),
    "a book being read gets the short section above the index")
T.check(T.contains(covered, "### § Series books (1)"),
    "a lone series group keeps its heading")
T.check(not T.contains(covered, "My books"),
    "no plain heading without plain books")
-- a book without a series/status/cover drops those columns, no dash
local sparse = render.buildIndexMd({
    { link = "B", title = "B", author = "Au", count = 1 },
}, { show_covers = false })
T.check(T.contains(sparse, "| [[B\\|B]] | Au | 1 |"),
    "missing series/status drop their columns, no cover cell")

-- Reading now: repeats the books being read above the full index, latest
-- opening first, and disappears when empty or when the setting is off.
local readingIndex = render.buildIndexMd({
    { link = "Autore - Primo", title = "Primo", author = "Autore",
        status = "reading", count = 1, last_read_sort = 10,
        progress = "20%" },
    { link = "Autore - Secondo", title = "Secondo", author = "Autore",
        status = "reading", count = 2, last_read_sort = 20,
        progress = "70%" },
    { link = "Altro - Finito", title = "Finito", author = "Altro",
        status = "complete", count = 3, series = "Saga" },
})
local readingSection = readingIndex:match("### ▸ Reading now %(2%)(.-)###")
T.check(readingSection ~= nil, "the Reading now section is there")
local firstReading = readingSection and readingSection:find("\\|Primo]]", 1, true)
local secondReading = readingSection and readingSection:find("\\|Secondo]]", 1, true)
T.check(firstReading and secondReading and secondReading < firstReading,
    "Reading now sorts by the latest opening")
T.check(readingSection and T.contains(readingSection, "◐ Reading<br>")
        and T.contains(readingSection, "▰▱▱▱▱&nbsp;20%"),
    "Reading now keeps the status and the progress bar")
T.check(readingIndex:find("### ▸ Reading now (2)", 1, true)
        < readingIndex:find("### § Series books (1)", 1, true),
    "Reading now sits above the series and My books tables")
T.check(not T.contains(render.buildIndexMd({
    { link = "B", title = "B", author = "Au", status = "complete", count = 1 },
}, {}), "Reading now"), "no section when nothing is being read")
T.check(not T.contains(render.buildIndexMd({
    { link = "B", title = "B", author = "Au", status = "reading", count = 1 },
}, { reading_now = false }), "Reading now"),
    "the setting removes the section")
local hiddenEmpty = render.buildIndexMd({}, { hidden_books = 2 })
T.check(T.contains(hiddenEmpty, "_Every exported book is hidden from the index._"),
    "the empty state names the hidden books")
T.check(not T.contains(hiddenEmpty, "No exported books"),
    "the old empty message is not used when every book is hidden")

-- index v4: per-book tags. The default keeps them under the title,
-- after a thin rule with room around it; the old column is the second
-- layout, and the third folds the date into the status cell.
local indexTags = render.buildIndexMd({
    {
        link = "Au - Tagged", title = "Tagged", author = "Au", series = "Saga",
        series_index = 1, tags = { "Horror", "Psicologico" },
        status = "reading", count = 1,
    },
    { link = "Au - Plain", title = "Plain", author = "Au", count = 1 },
}, { index_layout = "tags_column" })
T.check(T.contains(indexTags,
        "| Book | Author | Series | Tags | Status | Highlights |"),
    "the tags column sits between Series and Status")
T.check(T.contains(indexTags,
        '| [[Au - Tagged\\|Tagged]] | Au | Saga #1 | <span style="line-height:1.9;display:inline-block"><span style="white-space:nowrap">#Horror</span> <span style="white-space:nowrap">#Psicologico</span></span> |'),
    "the tags are rendered as unbreakable pills with breathing room")
T.check(T.contains(indexTags, "| Book | Author | Highlights |"),
    "a table with no tags of its own keeps no Tags column")
T.check(not T.contains(indexTags, "| [[Au - Plain\\|Plain]] | Au | — | 1 |"),
    "the untagged table gets no empty Tags cell")

local tagsBelow = render.buildIndexMd({
    {
        link = "Au - Tagged", title = "Tagged", author = "Au",
        tags = { "Horror", "Psicologico" }, count = 1,
    },
}, {})
T.check(not T.contains(tagsBelow, "| Tags |"),
    "the default layout has no Tags column to widen the table")
T.check(T.contains(tagsBelow,
        "[[Au - Tagged\\|Tagged]]<hr style=\"margin:12px 0 10px 0;"
        .. "border:0;border-top:1px solid rgba(128,128,128,0.45)\">"
        .. '<span style="line-height:1.9;display:inline-block"><span style="white-space:nowrap">#Horror</span> <span style="white-space:nowrap">#Psicologico</span></span> |'),
    "the tags sit under the title after a spaced thin rule as unbreakable pills")

local wrappedTags = render.buildIndexMd({
    {
        link = "Jerome K. Jerome - Three Men in a Boat", title = "Three Men in a Boat", author = "A", count = 1,
        tags = { "Strega", "Paranormale", "Vecchie", "football", "1500s" },
    },
}, {})
T.check(T.contains(wrappedTags, '<span style="white-space:nowrap">#Strega</span> <span style="white-space:nowrap">#Paranormale</span>'),
    "tags are rendered as unbreakable pills with spaces between them")
T.check(T.contains(wrappedTags, '<span style="line-height:1.9;display:inline-block">'),
    "tags are wrapped in a line-height span for vertical breathing room in Obsidian")

local multiColTags = render.buildIndexMd({
    {
        link = "B", title = "B", author = "A", count = 1,
        tags = { "Strega", "Paranormale", "Vecchie", "football" },
    },
}, { index_layout = "tags_column" })
T.check(T.contains(multiColTags, '<span style="line-height:1.9;display:inline-block">'),
    "multi-line tags column is wrapped in a line-height span")
T.check(T.contains(multiColTags, '<span style="white-space:nowrap">#Strega</span>'),
    "column tags are individual unbreakable pills")

local dirtyIndexTags = render.buildIndexMd({
    {
        link = "B", title = "B", author = "A", count = 1,
        tags = { "Horror tales", "1500", "horror-tales", "" },
    },
}, { index_layout = "tags_column" })
T.check(T.contains(dirtyIndexTags, '<span style="white-space:nowrap">#Horror-tales</span>'),
    "raw index tags are sanitized, deduplicated and numbers dropped")

-- the compact layout folds Status and Last read into a single column
local compactIndex = render.buildIndexMd({
    {
        link = "Au - One", title = "One", author = "Au", status = "reading",
        count = 2, progress = "6%", last_read = "2026-10-01",
    },
    {
        link = "Au - Two", title = "Two", author = "Au", count = 1,
        status = "complete",
    },
}, { index_layout = "tags_column_compact" })
T.check(T.contains(compactIndex, "| Status · Last read | Highlights |"),
    "the compact layout has one status and date column")
T.check(T.contains(compactIndex,
        "| ◐ Reading · 01/10/2026<br>▰▱▱▱▱&nbsp;6% | 2 |"),
    "the date joins the status word, the bar keeps its own line")
T.check(T.contains(compactIndex, "| ● Complete | 1 |"),
    "a book with no date shows the status alone in the merged column")
local compactSingle = render.buildIndexMd({
    { link = "B", title = "B", author = "A", count = 1,
        last_read = "2026-10-02" },
}, { index_layout = "tags_column_compact" })
T.check(T.contains(compactSingle, "| Last read | Highlights |"),
    "the merged column drops the missing half from its title")
T.check(T.contains(compactSingle, "| 02/10/2026 | 1 |"),
    "a date alone still fills the merged column")
local bogusLayout = render.buildIndexMd({
    { link = "B", title = "B", author = "A", count = 1,
        tags = { "Horror" } },
}, { index_layout = "bogus" })
T.check(T.contains(bogusLayout, "### ▪ My books (1)")
        and not T.contains(bogusLayout, "| Tags |"),
    "an unknown layout falls back to tags under the title")

-- imported book rating stars in the index
T.check(render.stars(nil) == nil and render.stars(0) == nil
        and render.stars(6) == nil,
    "stars returns nil outside 1..5")
T.check(render.stars(4) == "★★★★☆" and render.stars(5) == "★★★★★",
    "stars formats 1..5 as five-star glyphs")
local ratedIndex = render.buildIndexMd({
    {
        link = "Au - Rated", title = "Rated", author = "Au",
        status = "complete", progress = "100%", rating = 4, count = 3,
    },
}, {})
T.check(T.contains(ratedIndex, "● Complete<br>▰▰▰▰▰&nbsp;100%<br>★★★★☆"),
    "an imported rating appears under the status and progress bar")

-- index v3: two groups, each with its own columns and a heading
local split = render.buildIndexMd({
    {
        link = "Z - First", title = "First", author = "Zoe",
        series = "Saga", series_index = 1, count = 1,
    },
    { link = "A - Solo", title = "Solo", author = "Al", count = 4 },
}, {})
T.check(T.contains(split, "### § Series books (1)"), "heading for the series group")
T.check(T.contains(split, "### ▪ My books (1)"), "heading for the plain group")
T.check(T.contains(split, "| Book | Author | Series | Highlights |"),
    "the series table keeps the Series column")
T.check(T.contains(split, "| Book | Author | Highlights |"),
    "the plain table has no Series column")
T.check(T.contains(split, "| [[A - Solo\\|Solo]] | Al | 4 |"),
    "the plain row carries only its own cells")

-- series books read by series, then by position in it
local sorted = render.buildIndexMd({
    { link = "B", title = "B", series = "Alpha", series_index = 2, count = 1 },
    { link = "C", title = "C", series = "Zeta", series_index = 1, count = 1 },
    { link = "A", title = "A", series = "Alpha", series_index = 1, count = 1 },
}, {})
local posA = sorted:find("[[A\\|A]]", 1, true)
local posB = sorted:find("[[B\\|B]]", 1, true)
local posC = sorted:find("[[C\\|C]]", 1, true)
T.check(posA and posB and posC and posA < posB and posB < posC,
    "series books read by series, then by position")

-- My books: the four index orders, descending for last read and count
local orderBooks = {
    { link = "A", title = "Zeta", author = "Anna", count = 1,
        last_read = "2026-01-01", last_read_sort = 100 },
    { link = "B", title = "Alfa", author = "Bruno", count = 2,
        last_read = "2026-03-01", last_read_sort = 300 },
    { link = "C", title = "Beta", author = "Carla", count = 5,
        last_read = "2026-02-01", last_read_sort = 200 },
}
local function positions(md, links)
    local out = {}
    for __, link in ipairs(links) do
        out[#out + 1] = md:find("[[" .. link .. "\\|", 1, true)
    end
    for i = 2, #out do
        if not (out[i - 1] and out[i] and out[i - 1] < out[i]) then
            return false
        end
    end
    return #out > 0
end
T.check(positions(render.buildIndexMd(orderBooks, {}), { "A", "B", "C" }),
    "default order: author")
T.check(positions(render.buildIndexMd(orderBooks, { index_order = "title" }),
        { "B", "C", "A" }), "title order")
T.check(positions(render.buildIndexMd(orderBooks, { index_order = "last_read" }),
        { "B", "C", "A" }), "last read, newest first")
T.check(positions(render.buildIndexMd(orderBooks, { index_order = "highlights" }),
        { "C", "B", "A" }), "highlights, most first")
local tie = render.buildIndexMd({
    { link = "T2", title = "Beta", author = "Anna", count = 1 },
    { link = "T1", title = "Alfa", author = "Anna", count = 1 },
}, {})
T.check(positions(tie, { "T1", "T2" }),
    "ties fall back to the title in author order")
local unread = render.buildIndexMd({
    { link = "Old", title = "Old", author = "A", count = 1,
        last_read_sort = 100 },
    { link = "Never", title = "Never", author = "B", count = 1 },
}, { index_order = "last_read" })
T.check(positions(unread, { "Old", "Never" }),
    "a book never read goes last in last-read order")
local withSeries = render.buildIndexMd({
    { link = "P1", title = "Zeta", author = "Anna", count = 1 },
    { link = "S2", title = "Second", series = "Saga", series_index = 2, count = 1 },
    { link = "P2", title = "Alfa", author = "Bruno", count = 1 },
    { link = "S1", title = "First", series = "Saga", series_index = 1, count = 1 },
}, { index_order = "title" })
local s1 = withSeries:find("[[S1\\|First]]", 1, true)
local s2 = withSeries:find("[[S2\\|Second]]", 1, true)
local p1 = withSeries:find("[[P2\\|Alfa]]", 1, true)
local p2 = withSeries:find("[[P1\\|Zeta]]", 1, true)
T.check(s1 and s2 and s1 < s2, "a title order leaves the series in its own order")
T.check(p1 and p2 and p1 < p2, "and sorts My books by title")

-- index v3: progress, last read and the special count
local rich = render.buildIndexMd({
    {
        link = "Au - One", title = "One", author = "Au", status = "reading",
        count = 5, special = 2, progress = "6%", last_read = "2026-10-01",
    },
    {
        link = "Au - Two", title = "Two", author = "Au",
        count = 1, progress = "", last_read = "",
    },
}, {})
T.check(T.contains(rich,
    "**2 books** · **6 highlights** · **★ 2 special**"),
    "the stats line counts the specials")
T.check(T.contains(rich, "| Book | Author | Status | Last read | Highlights |"),
    "the percent rides with the bar, the date gets a column of its own")
T.check(T.contains(rich,
    "| ◐ Reading<br>▰▱▱▱▱&nbsp;6% | 01/10/2026 |"),
    "the status word over the bar, the percent stuck to it with a nbsp")
T.check(T.contains(rich, "| 5 · ★2 |"),
    "special count in the highlights cell")
T.check(T.contains(rich, "| Au | — | — | 1 |"),
    "a book with no handle at all gets a dash in both cells")
T.check(not T.contains(rich, "Last export"),
    "the export date is not among the columns")

-- fmtDate
T.check(render.fmtDate("2026-09-02 10:00:00") == "02/09/2026", "ISO date in Italian format")
T.check(render.fmtDate("2026-12-31") == "31/12/2026", "date without time")
T.check(render.fmtDate("01/02/2026") == "01/02/2026", "already formatted date passes through")
T.check(render.fmtDate(nil) == "", "nil date is empty")
T.check(render.fmtDate(42) == "", "non-string date is empty")

-- fmtDateTime
T.check(render.fmtDateTime("2026-11-16 09:29:00") == "16 Nov 2026 | 09:29",
    "ISO datetime formats into literary date and pipe-separated time")
T.check(render.fmtDateTime("2026-09-02 10:00:00") == "2 Sep 2026 | 10:00",
    "ISO datetime keeps the time with single-digit day")
T.check(render.fmtDateTime("2026-12-31") == "31 Dec 2026",
    "date without time falls back to fmtDateLiterary")
T.check(render.fmtDateTime("01/02/2026") == "1 Feb 2026",
    "DD/MM/YYYY date formats to literary date")
T.check(render.fmtDateTime(nil) == "", "nil datetime is empty")
T.check(render.fmtDateTime(42) == "", "non-string datetime is empty")

-- series_index only when the book belongs to a series
local orphan = render.buildBookMd({
    title = "Orfano",
    series_index = 4,
    count = 1,
    annotations = { { text = "X" } },
})
T.check(not T.contains(orphan, "series_index:"), "no series_index without a series")
local named = render.buildBookMd({
    title = "Serie senza numero",
    series = "Saga",
    count = 1,
    annotations = { { text = "X" } },
})
T.check(T.contains(named, 'series: "Saga"'), "series without an index is kept")
T.check(not T.contains(named, "series_index:"), "no index line when the index is unknown")

-- sanitizeTag: a keyword has to become a valid Obsidian tag
T.check(render.sanitizeTag("Occult & Supernatural") == "Occult-Supernatural",
    "spaces to dashes, & dropped")
T.check(render.sanitizeTag("Horror tales: American") == "Horror-tales-American",
    "colon dropped, the dashes around it collapsed")
T.check(render.sanitizeTag("American Horror tales") == "American-Horror-tales",
    "plain multi-word keyword")
T.check(render.sanitizeTag("  spaced   out  ") == "spaced-out",
    "run of spaces and edge spaces trimmed")
T.check(render.sanitizeTag("!!!") == "", "only forbidden characters: empty result")
T.check(render.sanitizeTag(nil) == "", "nil is empty, not an error")
T.check(render.sanitizeTag("gothic-fiction") == "gothic-fiction",
    "an already valid keyword is untouched")
T.check(render.sanitizeTag("Favole dell'ORRORE!") == "Favole-dellORRORE",
    "case kept, apostrophe and ! dropped")
T.check(render.sanitizeTag("Séries noires") == "Séries-noires",
    "accents kept")
T.check(render.sanitizeTag("fantasy/sci-fi") == "fantasy/sci-fi",
    "the nested tag separator survives")
T.check(render.sanitizeTag("Horror tales; American") == "Horror-tales-American",
    "semicolon dropped: Obsidian rejects it although its docs list allows it")
T.check(render.sanitizeTag("Scifi [2020] = cult") == "Scifi-2020-cult",
    "brackets and equals dropped, dashes around them collapsed")
T.check(render.sanitizeTag("C# tips") == "C-tips",
    "hash dropped")
T.check(render.sanitizeTag("a\194\160b") == "a-b",
    "non-breaking space becomes a dash")
T.check(render.sanitizeTag("fantasy \240\159\144\137") == "fantasy-\240\159\144\137",
    "emoji (multi-byte) survives")
T.check(render.sanitizeTag("1500") == "",
    "a tag made only of digits is not a tag for Obsidian")
T.check(render.sanitizeTag("1984") == "", "another numeric-only tag is dropped")
T.check(render.sanitizeTag("1500s") == "1500s",
    "a digit-led tag with a letter survives")
T.check(render.sanitizeTag("2026-11-01") == "2026-11-01",
    "a date-like tag survives, the hyphen is not numerical")
local clean_once = render.sanitizeTag("Occult & Supernatural")
T.check(render.sanitizeTag(clean_once) == clean_once, "sanitizeTag is idempotent")

-- parseTagList: the comma separated field of the book menu
local parsed = render.parseTagList("Horror, psicologico, Horror, , Sci-Fi!")
T.check(#parsed == 3 and parsed[1] == "Horror" and parsed[2] == "psicologico"
        and parsed[3] == "Sci-Fi",
    "tags split on commas, sanitized, deduplicated case-insensitively")
T.check(#render.parseTagList("  ,  , ") == 0, "empty field: no tags")
T.check(#render.parseTagList(nil) == 0, "nil field: no tags")
T.check(render.parseTagList("A\nB")[2] == "B", "newlines split tags too")
local facetTags = render.parseTagList("Young men--Travel--England--Thames River--Fiction")
T.check(#facetTags == 5 and facetTags[1] == "Young-men" and facetTags[2] == "Travel"
        and facetTags[3] == "England" and facetTags[4] == "Thames-River" and facetTags[5] == "Fiction",
    "Calibre hierarchical subject facets with -- are split into clean individual tags")
local numericTags, numericRejected = render.parseTagList(
    "Horror, 1500, 1984, Psicologico, 1500")
T.check(#numericTags == 2 and numericTags[1] == "Horror"
        and numericTags[2] == "Psicologico",
    "numeric-only tags are dropped from the field")
T.check(#numericRejected == 2 and numericRejected[1] == "1500"
        and numericRejected[2] == "1984",
    "the dropped numbers are reported once each")
local digitLed, digitRejected = render.parseTagList("1500s")
T.check(#digitLed == 1 and digitLed[1] == "1500s"
        and #digitRejected == 0,
    "a valid digit-led tag is not reported as dropped")

-- through the exporter: dirty keywords render sanitized, dead ones vanish
local tagged = render.buildBookMd({
    title = "The Three Impostors",
    keywords = { "Occult & Supernatural", "!!!", "American Horror tales" },
    count = 1,
    annotations = { { text = "X" } },
})
T.check(T.contains(tagged, "  - Occult\n  - Supernatural"),
    "conjunction & splits compound keyword into separate capitalized tags")
T.check(T.contains(tagged, "  - American-Horror-tales"),
    "the second dirty keyword too")
T.check(not T.contains(tagged, "Occult &"), "no raw keyword reaches the frontmatter")
T.check(not T.contains(tagged, "- !!!"), "the dead keyword is not exported")

local detectiveSplit = render.parseTagList("Detective and mystery stories, English")
T.check(#detectiveSplit == 3 and detectiveSplit[1] == "Detective"
        and detectiveSplit[2] == "Mystery-stories" and detectiveSplit[3] == "English",
    "conjunction 'and' splits LCSH heading into capitalized tags")

-- ------------------------------------------------------- reading bar
T.check(render.progressBar("0%") == "▱▱▱▱▱",
    "a book never opened gets an empty bar")
T.check(render.progressBar("4%") == "▰▱▱▱▱",
    "progress below 10% still lights one cell")
T.check(render.progressBar("25%") == "▰▱▱▱▱",
    "25% rounds to one cell")
T.check(render.progressBar("150%") == "▰▰▰▰▰",
    "the bar never runs past five cells")
T.check(render.progressBar("") == nil and render.progressBar(nil) == nil,
    "no bar without a percentage")
T.check(render.progressPct("0%") == "0%" and render.progressPct("4%") == "4%"
        and render.progressPct("25%") == "25%" and render.progressPct("150%") == "150%",
    "the percentage keeps its own shape")
T.check(render.progressPct("") == nil and render.progressPct(nil) == nil,
    "no percentage without a progress")

-- Block ID and special marker cases for tests/test_render.lua: paste this
-- block before the final T.finish("test_render"). It only needs `render`
-- and `T`, both already in scope there (the md5 stub gives deterministic
-- ids). The existing test that pins `> [!highlight]` for a special stays
-- valid: callout is still the default marker.

do
    local function ann(text, seed, pos, extra)
        local a = { text = text, page = 1, date = "15/10/2026 11:59",
            id_seed = seed, id_pos = pos, id_text = text }
        for k, v in pairs(extra or {}) do a[k] = v end
        return a
    end
    local function book(list)
        return { title = "T", author = "A", annotations = list }
    end
    local function ids(md)
        local out = {}
        for id in md:gmatch(" %^(hl%-[%w%-]+)\n") do
            out[#out + 1] = id
        end
        return out
    end

    local A = function() return ann("one", "2026-10-15 11:59:23", "/p1") end
    local B = function() return ann("two", "2026-10-15 12:10:00", "/p2") end
    local C = function() return ann("three", "2026-10-16 09:00:00", "/p3") end

    -- 1. option off: no ids
    local off = render.buildBookMd(book({ A(), B() }), {})
    T.check(not off:find("%^hl%-"), "block ids: none when the option is off")

    -- 9. option off: the output is what it always was
    local nil_opt = render.buildBookMd(book({ A(), B() }), {})
    local false_opt = render.buildBookMd(book({ A(), B() }), { block_ids = false })
    T.check(nil_opt == false_opt, "block ids: absent and false options render the same")
    T.check(T.contains(nil_opt, "> one\n\n- **p. 1**"),
        "block ids: option off keeps the quote followed by a blank line and the metadata")

    -- 2. option on: one id per highlight, `hl-` plus eight hex digits
    local on = render.buildBookMd(book({ A(), B() }), { block_ids = true })
    local first = ids(on)
    T.check(#first == 2, "block ids: one per highlight")
    T.check(first[1]:match("^hl%-%x%x%x%x%x%x%x%x$") ~= nil,
        "block ids: hl- followed by eight hex digits")
    T.check(T.contains(on, "> one ^" .. first[1] .. "\n\n- **p. 1**"),
        "block ids: the id ends the last line of the quote")

    -- 3. identical between two exports
    local again = ids(render.buildBookMd(book({ A(), B() }), { block_ids = true }))
    T.check(again[1] == first[1] and again[2] == first[2],
        "block ids: identical across exports")

    -- 4. unchanged when other highlights come or go
    local plus = ids(render.buildBookMd(book({ A(), B(), C() }), { block_ids = true }))
    local minus = ids(render.buildBookMd(book({ B() }), { block_ids = true }))
    T.check(plus[1] == first[1] and plus[2] == first[2],
        "block ids: unchanged when a highlight is added")
    T.check(minus[1] == first[2], "block ids: unchanged when another is removed")

    -- 5. same creation time: distinct ids; the one holding the plain id
    --    is the first in rendering order, and the other takes it when
    --    that one goes away (accepted)
    local X = function() return ann("x", "2026-10-15 11:59:23", "/a") end
    local Y = function() return ann("y", "2026-10-15 11:59:23", "/b") end
    local both = ids(render.buildBookMd(book({ X(), Y() }), { block_ids = true }))
    T.check(both[1] ~= both[2], "block ids: same creation time, distinct ids")
    local only_x = ids(render.buildBookMd(book({ X() }), { block_ids = true }))
    local only_y = ids(render.buildBookMd(book({ Y() }), { block_ids = true }))
    T.check(only_x[1] == both[1], "block ids: the first keeps the plain id")
    T.check(only_y[1] == only_x[1],
        "block ids: the survivor takes the plain id when the first is gone")

    -- 6. no creation time: still stable
    local F = function() return ann("no date", nil, "/z") end
    local f1 = ids(render.buildBookMd(book({ F() }), { block_ids = true }))
    local f2 = ids(render.buildBookMd(book({ F(), A() }), { block_ids = true }))
    T.check(f1[1] == f2[1], "block ids: stable without a creation time")

    -- 7. same time and same position: numeric suffix
    local P = ann("p", "2026-10-15 11:59:23", "/s")
    local Q = ann("q", "2026-10-15 11:59:23", "/s")
    local R = ann("r", "2026-10-15 11:59:23", "/s")
    local s = ids(render.buildBookMd(book({ P, Q, R }), { block_ids = true }))
    T.check(s[1] ~= s[2] and s[2] ~= s[3] and s[3]:match("%-2$") ~= nil,
        "block ids: residual clash gets a numeric suffix")

    -- 8. callout: the id ends the last line inside the callout
    local sp = render.buildBookMd(book({ ann("spec", "2026-10-15 11:59:23", "/p1",
        { special = true }) }), { block_ids = true })
    T.check(sp:match("> %[!highlight%]\n> spec %^hl%-%x+\n\n%- %*%*p%. 1%*%*") ~= nil,
        "block ids: in a callout the id ends the last quote line")
    local multi = render.buildBookMd(book({ ann("one\ntwo", "2026-10-15 11:59:23", "/p1") }),
        { block_ids = true, callout = true })
    T.check(T.contains(multi, "> one\n> two ^hl-"),
        "block ids: multi-line quote, id on the last line only")

    -- the ids live inside the generated region, so the digest covers them
    T.check(on:find("^hl-", 1, true) > on:find("tomedown:begin body", 1, true),
        "block ids: inside the generated region")
end

-- special marker: callout (default), bold
do
    local function sbook(text, special)
        return { title = "T", author = "A", annotations = { {
            text = text, page = 1, date = "15/10/2026 11:59", special = special,
            id_seed = "2026-10-15 11:59:23", id_pos = "/p", id_text = text } } }
    end
    local function quote(md)
        return md:match("(> .-)\n\n%- %*%*p%. 1%*%*")
    end

    T.check(quote(render.buildBookMd(sbook("one", true), {})) == "> [!highlight]\n> one",
        "special marker: callout is the default")
    T.check(quote(render.buildBookMd(sbook("one", true), { special_marker = "callout" }))
        == "> [!highlight]\n> one", "special marker: callout when chosen")
    T.check(quote(render.buildBookMd(sbook("one\ntwo", true), { special_marker = "bold" }))
        == "> **one\n> two**", "special marker: bold wraps the quote as a whole")
    T.check(quote(render.buildBookMd(sbook("one\ntwo\n\nthree", true), { special_marker = "bold" }))
        == "> **one\n> two**\n> \n> **three**",
        "special marker: bold wraps paragraph by paragraph across a blank line")
    T.check(quote(render.buildBookMd(sbook("  one  ", true), { special_marker = "bold" }))
        == "> **one**", "special marker: bold trims the edges of a paragraph")
    T.check(quote(render.buildBookMd(sbook("a **b** c", true), { special_marker = "bold" }))
        == "> a **b** c", "special marker: bold leaves a paragraph with ** inside plain")
    T.check(quote(render.buildBookMd(sbook("*note* text", true), { special_marker = "bold" }))
        == "> *note* text", "special marker: bold leaves a paragraph with * at the edge plain")
    -- "none" was a real choice until 1.1: a stored value must fall back
    -- to the callout, never render as a plain quote the reader never chose
    T.check(quote(render.buildBookMd(sbook("one\ntwo", true), { special_marker = "none" }))
        == "> [!highlight]\n> one\n> two",
        "special marker: any unknown value falls back to the callout")
    T.check(quote(render.buildBookMd(sbook("one", true), { special_marker = "alert" }))
        == "> [!IMPORTANT]\n> one", "special marker: alert adds [!IMPORTANT]")
    T.check(quote(render.buildBookMd(sbook("one", true), { special_marker = "highlight" }))
        == "> ==one==", "special marker: highlight wraps with ==")
    T.check(quote(render.buildBookMd(sbook("one\ntwo", true), { special_marker = "highlight" }))
        == "> ==one\n> two==", "special marker: highlight wraps multi-line")
    T.check(quote(render.buildBookMd(sbook("one", true), { special_marker = "highlight_bold" }))
        == "> ==**one**==", "special marker: highlight_bold wraps with ==**")
    T.check(quote(render.buildBookMd(sbook("one", true), { special_marker = "star_bold" }))
        == "> ⭐ **one**", "special marker: star_bold wraps with star and bold")
    T.check(quote(render.buildBookMd(sbook("one\n\ntwo", true), { special_marker = "star_bold" }))
        == "> ⭐ **one**\n> \n> **two**", "special marker: star_bold puts star on first paragraph only")
    T.check(quote(render.buildBookMd(sbook("one", true), { callout = true, special_marker = "bold" }))
        == "> [!highlight]\n> one", "special marker: the global callout wins")
    T.check(quote(render.buildBookMd(sbook("one", false), { special_marker = "bold" }))
        == "> one", "special marker: a normal highlight is never wrapped")
    local with_id = render.buildBookMd(sbook("one\ntwo", true),
        { special_marker = "bold", block_ids = true })
    T.check(T.contains(with_id, "> **one\n> two** ^hl-"),
        "special marker: the block id follows the closing emphasis")
    local counted = render.buildBookMd(sbook("one", true), { special_marker = "bold" })
    T.check(T.contains(counted, "special: 1") and T.contains(counted, "★ 1 special"),
        "special marker: counts stay whatever the marker")
end

-- standard Markdown links in the index and footnotes in book notes (v1.4.0)
do
    T.check(render.bookLink("Arthur Machen - The Three Impostors", "The Three Impostors", "wikilink")
        == "[[Arthur Machen - The Three Impostors\\|The Three Impostors]]",
        "bookLink: wikilink in table uses escaped pipe")
    T.check(render.bookLink("Arthur Machen - The Three Impostors", "The Three Impostors", "wikilink", false)
        == "[[Arthur Machen - The Three Impostors|The Three Impostors]]",
        "bookLink: wikilink outside table uses unescaped pipe")
    T.check(render.bookLink("Arthur Machen - The Three Impostors", "The Three Impostors", "markdown")
        == "[The Three Impostors](Arthur%20Machen%20-%20The%20Three%20Impostors.md)",
        "bookLink: standard markdown link encodes spaces")
    T.check(render.bookLink("Arthur Machen/The Three Impostors (1895)", "The Three Impostors", "markdown")
        == "[The Three Impostors](Arthur%20Machen/The%20Three%20Impostors%20%281895%29.md)",
        "bookLink: subfolder slash kept, parentheses encoded")

    local md_idx = render.buildIndexMd({
        {
            link = "Arthur Machen/Arthur Machen - The Three Impostors",
            title = "The Three Impostors",
            author = "Arthur Machen",
            count = 2,
        },
    }, { index_links = "markdown" })
    T.check(T.contains(md_idx,
            "[The Three Impostors](Arthur%20Machen/Arthur%20Machen%20-%20The%20Three%20Impostors.md)"),
        "index with markdown links")
    T.check(not T.contains(md_idx, "[["), "no wikilink when markdown format is chosen")

    local fn_book = render.buildBookMd({
        title = "The Three Impostors",
        author = "Arthur Machen",
        count = 2,
        annotations = {
            {
                text = "First passage.",
                note = "First personal note\nSecond line",
                chapter = "Chapter I",
                page = "7",
                date = "05/11/2026",
            },
            {
                text = "Second passage.",
                note = "Another note",
                chapter = "Chapter II",
                page = "14",
            },
        },
    }, { note_style = "footnote" })
    T.check(T.contains(fn_book, "- **p. 7** · 05/11/2026 [^1]"),
        "footnote marker 1 on first highlight meta")
    T.check(T.contains(fn_book, "- **p. 14** [^2]"),
        "footnote marker 2 on second highlight meta")
    T.check(not T.contains(fn_book, "**Note**"),
        "inline NOTE label omitted in footnote mode")
    T.check(T.contains(fn_book, "[^1]: First personal note\n    Second line"),
        "multiline footnote definition indented")
    T.check(T.contains(fn_book, "[^2]: Another note"),
        "second footnote definition")
    T.check(fn_book:find("[^1]:", 1, true) < fn_book:find("tomedown:end body", 1, true),
        "footnotes stay inside the generated body region")

    -- Reading Digest (00 - Reading Digest.md)
    local empty_digest = render.buildDigestMd({}, {})
    T.check(T.contains(empty_digest, 'title: "Reading digest"'),
        "digest default title in frontmatter")
    T.check(T.contains(empty_digest, "  - digest"), "digest tag in frontmatter")
    T.check(T.contains(empty_digest, "# Reading digest"), "digest H1 heading")
    T.check(T.contains(empty_digest, "Welcome to the quiet space"),
        "digest inspirational epigraph")
    T.check(T.contains(empty_digest, "_No exported books with highlights._"),
        "empty digest message")

    local digest = render.buildDigestMd({
        {
            link = "Arthur Machen - The Three Impostors",
            title = "The Three Impostors",
            author = "Arthur Machen",
            annotations = {
                {
                    text = "Older quote.",
                    chapter = "Prologue",
                    page = "5",
                    date = "04/11/2026 10:00",
                    sort_time = "2026-11-04 10:00:00",
                    sort_page = 5,
                },
                {
                    text = "Newer quote.",
                    note = "Key passage",
                    chapter = "Adventure of the Gold Tiberius",
                    page = "18",
                    date = "05/11/2026 21:15",
                    sort_time = "2026-11-05 21:15:00",
                    sort_page = 18,
                    special = true,
                },
            },
        },
        {
            link = "Edgar Wallace - The Three Just Men",
            title = "The Three Just Men",
            author = "Edgar Wallace",
            annotations = {
                {
                    text = "Same day earlier.",
                    page = "12",
                    date = "05/11/2026 09:30",
                    sort_time = "2026-11-05 09:30:00",
                    sort_page = 12,
                },
            },
        },
    }, { index_links = "markdown", note_style = "footnote" })
    T.check(T.contains( digest, "**2 books** · **3 highlights** · **★ 1 special**"),
        "digest stats summary line")
    T.check(render.fmtDateLiterary("2026-11-16") == "16 Nov 2026"
            and render.fmtDateLiterary("05/11/2026") == "5 Nov 2026",
        "fmtDateLiterary formats ISO and DD/MM/YYYY into literary date")
    T.check(render.fmtTimeOnly("2026-11-16 09:41:20") == "09:41"
            and render.fmtTimeOnly("16/11/2026 21:15") == "21:15"
            and render.fmtTimeOnly("16/11/2026") == "",
        "fmtTimeOnly extracts HH:MM and returns empty when no time is present")
    local d_nov5 = digest:find("## 5 Nov 2026", 1, true)
    local d_nov4 = digest:find("## 4 Nov 2026", 1, true)
    T.check(d_nov5 and d_nov4 and d_nov5 < d_nov4,
        "digest groups newest day first using literary date heading")
    T.check(T.contains(digest, "- *Adventure of the Gold Tiberius* · **p. 18** · 21:15 [^1]")
            and not T.contains(digest, "05/11/2026 21:15"),
        "digest shows clean HH:MM timestamp without repeating the date")
    T.check(T.contains(digest, "- **p. 12** · 09:30\n"),
        "digest second book shows clean HH:MM timestamp")
    T.check(T.contains(digest, "[^1]\n\n---\n\n### [The Three Just Men]"),
        "digest inserts horizontal rule separator between different books on the same day")
    local q_newer = digest:find("> Newer quote.", 1, true)
    local q_earlier = digest:find("> Same day earlier.", 1, true)
    T.check(q_newer and q_earlier and q_newer < q_earlier,
        "digest orders newest highlight first within the same day")
    T.check(T.contains(digest,
            "### [The Three Impostors](Arthur%20Machen%20-%20The%20Three%20Impostors.md) — *Arthur Machen*"),
        "digest book heading uses configured link format and author")
    local wiki_digest = render.buildDigestMd({
        {
            link = "Arthur Machen - The Three Impostors",
            title = "The Three Impostors",
            author = "Arthur Machen",
            annotations = {
                { text = "Quote", page = "1", date = "05/11/2026" },
            },
        },
    }, { index_links = "wikilink" })
    T.check(T.contains(wiki_digest, "### [[Arthur Machen - The Three Impostors|The Three Impostors]] — *Arthur Machen*"),
        "digest wikilink heading uses unescaped pipe so Obsidian renders clean link")
    T.check(not wiki_digest:find("\\[\\[[^\n]+\\\\|", 1, false),
        "digest has no escaped pipes in wikilinks")
    T.check(T.contains(digest, "[^1]: Key passage"),
        "digest supports footnote style for personal notes")
end

-- Frontmatter customization: fm_hidden and fm_order
do
    local fm_book = {
        title = "The Three Impostors",
        author = "Arthur Machen",
        series = "Weird Tales",
        series_index = 2,
        language = "en",
        pages = 240,
        exported = "2026-11-09",
        status = "reading",
        progress = "72%",
        published = "1895",
        rating = 5,
        annotations = {
            { text = "First quote", page = "10", special = true },
        },
    }

    local hidden_md = render.buildBookMd(fm_book, {
        cover = "covers/impostors.jpg",
        fm_hidden = {
            tomedown = true, -- guard-rail: must never be hidden
            progress = true,
            special = true,
            series = true,
            pages = true,
        },
    })
    T.check(T.contains(hidden_md, 'tomedown: "1.0"'),
        "tomedown stamp can never be hidden even if fm_hidden.tomedown is true")
    T.check(not T.contains(hidden_md, "\nprogress:")
            and not T.contains(hidden_md, "\nspecial:")
            and not T.contains(hidden_md, "\nseries:")
            and not T.contains(hidden_md, "\nseries_index:")
            and not T.contains(hidden_md, "\npages:"),
        "hidden frontmatter keys (and series_index when series is hidden) are omitted")
    T.check(T.contains(hidden_md, '\ncover: "covers/impostors.jpg"')
            and T.contains(hidden_md, '\nstatus: "reading"')
            and T.contains(hidden_md, "\nhighlights: 1"),
        "non-hidden frontmatter keys are still emitted")

    local ordered_md = render.buildBookMd(fm_book, {
        cover = "covers/impostors.jpg",
        fm_order = { "tags", "rating", "series", "title", "author" },
    })
    local p_stamp  = ordered_md:find('tomedown: "1.0"', 1, true)
    local p_tags   = ordered_md:find("\ntags:\n", 1, true)
    local p_rating = ordered_md:find("\nrating: 5\n", 1, true)
    local p_series = ordered_md:find('\nseries: "Weird Tales"\n', 1, true)
    local p_sidx   = ordered_md:find("\nseries_index: 2\n", 1, true)
    local p_title  = ordered_md:find('\ntitle: "The Three Impostors"\n', 1, true)
    local p_author = ordered_md:find('\nauthor: "Arthur Machen"\n', 1, true)
    local p_cover  = ordered_md:find('\ncover: "covers/impostors.jpg"\n', 1, true)
    T.check(p_stamp and p_tags and p_rating and p_series and p_sidx and p_title and p_author and p_cover,
        "all ordered keys are present")
    T.check(p_stamp < p_tags and p_tags < p_rating and p_rating < p_series
            and p_series < p_sidx and p_sidx < p_title and p_title < p_author
            and p_author < p_cover,
        "tomedown stays first, fm_order keys follow in exact order (with series_index paired), remaining keys follow in canonical order")

    -- fm_enabled = false omits YAML frontmatter when markers = false, keeps it when markers = true
    local no_fm_plain = render.buildBookMd(fm_book, {
        markers = false,
        fm_enabled = false,
    })
    T.check(no_fm_plain:sub(1, 2) == "# "
            and T.contains(no_fm_plain, "# The Three Impostors\n*Arthur Machen*")
            and not T.contains(no_fm_plain, 'tomedown: "1.0"'),
        "fm_enabled = false with markers = false omits YAML frontmatter and starts with title/author")
    local no_fm_preserve = render.buildBookMd(fm_book, {
        markers = true,
        fm_enabled = false,
    })
    T.check(T.contains(no_fm_preserve, 'tomedown: "1.0"'),
        "fm_enabled = false with markers = true keeps YAML frontmatter so Preserve works safely")

    -- Chapter headings: h1, h2, h3, none
    local ch_book = {
        title = "T", author = "A", exported = "2026-11-09",
        annotations = {
            { text = "Q1", chapter = "Cap 1", page = "10", date = "09/11/2026 10:00",
              context_prev = "parole prima", context_next = "parole dopo" },
        },
    }
    T.check(T.contains(render.buildBookMd(ch_book, { chapter_headings = "h2" }), "\n## Cap 1\n"),
        "chapter_headings = h2 renders ## Chapter")
    T.check(T.contains(render.buildBookMd(ch_book, { chapter_headings = "h3" }), "\n### Cap 1\n"),
        "chapter_headings = h3 renders ### Chapter")
    T.check(not T.contains(render.buildBookMd(ch_book, { chapter_headings = "none" }), "Cap 1"),
        "chapter_headings = none omits chapter headings")

    -- Highlight details: page_only, date_only, none, and highlight_context
    local p_only = render.buildBookMd(ch_book, { highlight_details = "page_only" })
    T.check(T.contains(p_only, "- **p. 10**") and not T.contains(p_only, "09/11/2026"),
        "highlight_details = page_only renders page without date")
    local d_only = render.buildBookMd(ch_book, { highlight_details = "date_only" })
    T.check(T.contains(d_only, "- 09/11/2026 10:00") and not T.contains(d_only, "**p. 10**"),
        "highlight_details = date_only renders date without page")
    local det_none = render.buildBookMd(ch_book, { highlight_details = "none" })
    T.check(not T.contains(det_none, "**p. 10**") and not T.contains(det_none, "- …"),
        "highlight_details = none with no note emits no metadata bullet")
    local with_ctx = render.buildBookMd(ch_book, { highlight_context = true })
    T.check(T.contains(with_ctx, "**Context:** *…parole prima … parole dopo…*"),
        "highlight_context = true renders surrounding context")

    -- Plain text export: buildBookTxt
    local txt_out = render.buildBookTxt(ch_book, {
        highlight_context = true,
        user_notes_head = "Appunto personale in testa.",
        notes_title = "Le mie note",
    })
    T.check(T.contains(txt_out, "Cap 1\n-----")
            and T.contains(txt_out, "Q1\n[p. 10 · 09/11/2026 10:00]")
            and T.contains(txt_out, "Context: …parole prima … parole dopo…")
            and T.contains(txt_out, "Appunto personale in testa."),
        "buildBookTxt formats plain text export with chapters, details, context and user notes")

    -- Book heading in body (H1 title + H3 author/series) and Overview styles (inline, blockquote, callout, table)
    local hd_book = {
        title = "The Three Just Men",
        author = "Edgar Wallace",
        series = "The Four Just Men",
        series_index = 5,
        exported = "2026-11-16",
        annotations = {
            { text = "Quote 1", chapter = "Ch I", page = "4", date = "16/11/2026 10:00", special = true },
            { text = "Quote 2", chapter = "Ch I", page = "8", date = "16/11/2026 10:05" },
        },
    }
    local hd_inline = render.buildBookMd(hd_book, { book_heading = true, overview_style = "inline" })
    T.check(T.contains(hd_inline, "# The Three Just Men\n### by Edgar Wallace · *The Four Just Men (#5)*\n\n---\n\n### **2 highlights · ★ 1 special**"),
        "book_heading = true renders H1 title, H3 author/series, and H3 inline overview")

    local hd_bq = render.buildBookMd(hd_book, { book_heading = true, overview_style = "blockquote" })
    T.check(T.contains(hd_bq, "> **2 highlights · ★ 1 special**"),
        "overview_style = blockquote renders classic blockquote")

    local hd_callout = render.buildBookMd(hd_book, { book_heading = true, overview_style = "callout" })
    T.check(T.contains(hd_callout, "> [!summary] Overview\n> **2 highlights · ★ 1 special**"),
        "overview_style = callout renders [!summary] callout")

    local hd_table = render.buildBookMd(hd_book, { book_heading = true, overview_style = "table" })
    T.check(T.contains(hd_table, "| Highlights | Special |\n|:---:|:---:|\n| 2 | ★ 1 |"),
        "overview_style = table renders markdown table for book")

    local d_books = {
        {
            link = "Edgar Wallace - The Three Just Men",
            title = "The Three Just Men",
            author = "Edgar Wallace",
            annotations = hd_book.annotations,
        },
    }
    T.check(T.contains(render.buildDigestMd(d_books, { overview_style = "blockquote" }),
            "> **1 book** · **2 highlights** · **★ 1 special**"),
        "digest overview_style = blockquote")
    T.check(T.contains(render.buildDigestMd(d_books, { overview_style = "callout" }),
            "> [!summary] Overview\n> **1 book** · **2 highlights** · **★ 1 special**"),
        "digest overview_style = callout")
    T.check(T.contains(render.buildDigestMd(d_books, { overview_style = "table" }),
            "| Books | Highlights | Special |\n|:---:|:---:|:---:|\n| 1 | 2 | ★ 1 |"),
        "digest overview_style = table")

    -- Pillar 4: Index tags display modes (all, first_3, collapsible)
    local many_tags_book = {
        {
            link = "Book",
            title = "Book",
            author = "Author",
            count = 3,
            tags = { "Detective", "Mystery", "Gothic", "Thriller", "London" },
        },
    }
    local idx_all = render.buildIndexMd(many_tags_book, { index_tags_mode = "all" })
    T.check(T.contains(idx_all, "#Detective") and T.contains(idx_all, "#London")
            and not T.contains(idx_all, "+2"),
        "index_tags_mode = all shows every tag")
    local idx_f3 = render.buildIndexMd(many_tags_book, { index_tags_mode = "first_3" })
    T.check(T.contains(idx_f3, "#Detective") and T.contains(idx_f3, "#Gothic")
            and not T.contains(idx_f3, "#Thriller")
            and T.contains(idx_f3, "+2</span>"),
        "index_tags_mode = first_3 shows first 3 tags and +2 badge")
    local idx_col = render.buildIndexMd(many_tags_book, { index_tags_mode = "collapsible" })
    T.check(T.contains(idx_col, "<details") and T.contains(idx_col, "+2</summary>")
            and T.contains(idx_col, "#Thriller") and T.contains(idx_col, "#London"),
        "index_tags_mode = collapsible wraps remaining tags in <details>")

    -- Pillar 5: Complete Book Card modules (reading_dashboard, book_synopsis, body_tags, special_showcase)
    local card_book = {
        title = "The Three Just Men",
        author = "Edgar Wallace",
        series = "The Four Just Men",
        series_index = 5,
        status = "complete",
        progress = "100%",
        pages = 212,
        rating = 4,
        date_started = "2026-11-05",
        date_finished = "2026-11-14",
        description = "<p>Having recently been pardoned, the <b>Just Men</b> continue their mission.</p><p>Second paragraph.</p>",
        keywords = { "Detective", "Mystery-stories" },
        tags = { "English" },
        exported = "2026-11-16",
        annotations = {
            { text = "Six million people rose from their beds.", chapter = "Chapter I", page = "4", date = "13/11/2026 16:34", special = true },
            { text = "Ordinary highlight.", chapter = "Chapter I", page = "5", date = "13/11/2026 16:40" },
        },
    }
    local full_card_md = render.buildBookMd(card_book, {
        book_heading = true,
        reading_dashboard = true,
        book_synopsis = true,
        body_tags = true,
        special_showcase = true,
    })
    T.check(T.contains(full_card_md, "> [!book] Reading dashboard")
            and T.contains(full_card_md, "● **Complete** (100% · 212 pages)")
            and T.contains(full_card_md, "★★★★☆ (4/5)")
            and T.contains(full_card_md, "5 Nov 2026 → 14 Nov 2026")
            and T.contains(full_card_md, "[[00 - Index|← Book index]]"),
        "reading_dashboard renders status (default minimal), pages, rating, literary dates and index link")
    T.check(T.contains(render.buildBookMd(card_book, {
            reading_dashboard = true, dashboard_style = "emoji",
        }), "🟢 **Complete** (100% · 212 pages)"),
        "dashboard_style = emoji renders color emoji in book reading dashboard")
    T.check(T.contains(render.buildBookMd(card_book, {
            reading_dashboard = true, dashboard_style = "badges",
        }), "**Status:** `COMPLETE` · `100%` · `212 PAGES`"),
        "dashboard_style = badges renders inline code badges in book reading dashboard")
    T.check(T.contains(render.buildBookMd(card_book, {
            reading_dashboard = true, dashboard_style = "editorial",
        }), "**Status:** **Complete** (100% · 212 pages)"),
        "dashboard_style = editorial renders clean typography without symbols in book reading dashboard")
    T.check(T.contains(full_card_md, "> [!abstract]- § Book synopsis\n> Having recently been pardoned, the Just Men continue their mission.\n>\n> Second paragraph."),
        "book_synopsis strips HTML and renders collapsible [!abstract]- callout with default minimal § symbol")
    T.check(T.contains(full_card_md, "\n▪ *#Detective* · *#Mystery-stories* · *#English*\n"),
        "body_tags renders default minimal styled hashtags in book body")
    T.check(T.contains(full_card_md, "> [!highlight]- ★ Special highlights (1)\n> “Six million people rose from their beds.”\n> — *Chapter I · p. 4*"),
        "special_showcase renders collapsible ★ Special highlights callout before chapters")

    -- Harmonized book_visual_style vs diversified section styles + synopsis_mode
    local badges_card_md = render.buildBookMd(card_book, {
        book_visual_style = "badges",
        reading_dashboard = true,
        book_synopsis = true,
        body_tags = true,
        special_showcase = true,
    })
    T.check(T.contains(badges_card_md, "**Status:** `COMPLETE` · `100%` · `212 PAGES`")
            and T.contains(badges_card_md, "> [!abstract]- `BOOK SYNOPSIS`")
            and T.contains(badges_card_md, "\n`#Detective` `#Mystery-stories` `#English`\n")
            and T.contains(badges_card_md, "> [!highlight]- Special highlights `(1)`"),
        "book_visual_style = badges harmonizes dashboard, synopsis, body tags and showcase")

    local editorial_card_md = render.buildBookMd(card_book, {
        book_visual_style = "editorial",
        reading_dashboard = true,
        book_synopsis = true,
        synopsis_mode = "expanded",
        body_tags = true,
        special_showcase = true,
    })
    T.check(T.contains(editorial_card_md, "**Status:** **Complete** (100% · 212 pages)")
            and T.contains(editorial_card_md, "> [!abstract]+ Book synopsis")
            and T.contains(editorial_card_md, "\n*Tags:* #Detective · #Mystery-stories · #English\n")
            and T.contains(editorial_card_md, "> [!highlight]- Special highlights (1)"),
        "book_visual_style = editorial with synopsis_mode = expanded renders clean typography and open callout")

    local long_syn_book = {
        title = "Long Book",
        author = "Author",
        description = string.rep("A very long literary sentence about a detective investigating a dark gothic mystery in London. ", 6),
        annotations = { { text = "Quote", page = "1" } },
    }
    local std_short_syn = render.buildBookMd(long_syn_book, {
        markdown_style = "standard",
        book_synopsis = true,
        synopsis_mode = "collapsed_short",
    })
    T.check(T.contains(std_short_syn, "<details>\n<summary><b>§ Book synopsis</b></summary>\n<blockquote><p>")
            and T.contains(std_short_syn, "…</p></blockquote>\n</details>")
            and not T.contains(std_short_syn, "</summary>\n\n")
            and #std_short_syn < 750,
        "Standard Markdown synopsis_mode = collapsed_short wraps truncated ~300-char synopsis in contiguous <details> HTML block without blank lines")

    -- Pillar 6: Index Trophy Room (completed_books), Library Dashboard (index_dashboard), and Tag Cloud (index_tag_cloud)
    local lib_books = {
        {
            link = "Edgar Wallace - The Three Just Men",
            title = "The Three Just Men",
            author = "Edgar Wallace",
            status = "complete",
            progress = "100%",
            rating = 4,
            count = 3,
            special = 1,
            tags = { "Detective", "Mystery" },
            last_read = "14/11/2026",
            last_read_sort = 200,
        },
        {
            link = "George MacDonald - The Portent",
            title = "The Portent",
            author = "George MacDonald",
            status = "reading",
            progress = "23%",
            count = 4,
            special = 2,
            tags = { "Gothic", "Detective" },
            last_read = "15/11/2026",
            last_read_sort = 300,
        },
    }
    local full_idx_md = render.buildIndexMd(lib_books, {
        completed_books = true,
        index_dashboard = true,
        index_tag_cloud = true,
    })
    T.check(T.contains(full_idx_md, "> [!summary] Library dashboard")
            and T.contains(full_idx_md, "● 1 Complete")
            and T.contains(full_idx_md, "◐ 1 Reading")
            and T.contains(full_idx_md, "[[00 - Reading Digest|Reading digest →]]"),
        "index_dashboard renders Library dashboard callout with status breakdown and digest link")
    T.check(T.contains(full_idx_md, "▪ *#Detective* (2) · *#Gothic* (1) · *#Mystery* (1)"),
        "index_tag_cloud aggregates and sorts tags by frequency in default minimal style")
    T.check(T.contains(full_idx_md, "### ✓ Completed books (1)\n")
            and T.contains(full_idx_md, "### ▸ Reading now (1)\n"),
        "completed_books renders Completed books trophy room section")

    local obs_emoji = render.buildIndexMd(lib_books, {
        index_style = "emoji",
        completed_books = true,
        index_dashboard = true,
        index_tag_cloud = true,
    })
    T.check(T.contains(obs_emoji, "> [!summary] Library dashboard")
            and T.contains(obs_emoji, "**🟢 1 Complete** · **🟡 1 Reading**")
            and T.contains(obs_emoji, "🏷️ #Detective (2) · #Gothic (1) · #Mystery (1)")
            and T.contains(obs_emoji, "### 🟢 Completed books (1)\n")
            and T.contains(obs_emoji, "### 🟡 Reading now (1)\n")
            and T.contains(obs_emoji, "| 🟡 Reading<br>▰▱▱▱▱&nbsp;23% |"),
        "Obsidian mode supports index_style = emoji including tag cloud")

    local obs_badges = render.buildIndexMd(lib_books, {
        index_style = "badges",
        completed_books = true,
        index_dashboard = true,
        index_tag_cloud = true,
    })
    T.check(T.contains(obs_badges, "> `2 BOOKS` · `1 COMPLETE` · `1 READING`")
            and T.contains(obs_badges, "`#Detective (2)` `#Gothic (1)` `#Mystery (1)`")
            and T.contains(obs_badges, "### Completed books `(1)`\n")
            and T.contains(obs_badges, "### Reading now `(1)`\n")
            and T.contains(obs_badges, "| `READING`<br>`23%` |"),
        "Obsidian mode supports index_style = badges including tag cloud")

    local obs_editorial = render.buildIndexMd(lib_books, {
        index_style = "editorial",
        completed_books = true,
        index_dashboard = true,
    })
    T.check(T.contains(obs_editorial, "> **2 books** · **1 Complete** · **1 Reading**")
            and T.contains(obs_editorial, "### Completed books (1)\n")
            and T.contains(obs_editorial, "### Reading now (1)\n")
            and T.contains(obs_editorial, "| **Reading**<br>23% |"),
        "Obsidian mode supports index_style = editorial")
end

-- Standard Markdown (index_links = "markdown"): zero Obsidian [!callouts] and zero orphan ^hl- IDs
do
    local std_book = {
        title = "The Brothers Karamazov",
        author = "Fyodor Dostoevsky",
        status = "reading",
        progress = "45%",
        rating = 5,
        description = "A philosophical novel set in 19th-century Russia.",
        count = 1,
        annotations = {
            {
                text = "Above all, do not lie to yourself.",
                chapter = "Book II",
                page = 41,
                special = true,
                id_seed = "2026-11-19 08:00:00",
            },
        },
        exported = "2026-11-19",
    }
    local std_md = render.buildBookMd(std_book, {
        markers = false,
        index_links = "markdown",
        markdown_style = "standard",
        overview_style = "callout",
        special_marker = "callout",
        callout = true,
        reading_dashboard = true,
        book_synopsis = true,
        special_showcase = true,
        block_ids = true,
    })
    T.check(not T.contains(std_md, "[!"),
        "Standard Markdown has zero Obsidian callouts across whole book file")
    T.check(not T.contains(std_md, "[["),
        "Standard Markdown has zero Obsidian wikilinks across whole book file")
    T.check(T.contains(std_md, "### Reading dashboard")
            and not T.contains(std_md, "> [!book]"),
        "Standard Markdown renders Reading dashboard without [!book] callout")
    T.check(T.contains(std_md, "<details>\n<summary><b>§ Book synopsis</b></summary>\n<blockquote><p>A philosophical novel set in 19th-century Russia.</p></blockquote>\n</details>")
            and not T.contains(std_md, "> [!abstract]-"),
        "Standard Markdown renders Book synopsis in a contiguous foldable <details> drawer by default without [!abstract]- callout")
    T.check(not T.contains(std_md, "> [!summary]"),
        "Standard Markdown falls back Overview callout to clean blockquote")
    local std_hl_md = render.buildBookMd(std_book, {
        markdown_style = "standard",
        special_marker = "highlight",
    })
    local std_hlb_md = render.buildBookMd(std_book, {
        markdown_style = "standard",
        special_marker = "highlight_bold",
        reading_dashboard = true,
    })
    T.check(not T.contains(std_hl_md, "==") and T.contains(std_hl_md, "> **Above all, do not lie to yourself.**")
            and not T.contains(std_hlb_md, "==") and T.contains(std_hlb_md, "> **Above all, do not lie to yourself.**")
            and T.contains(std_hlb_md, "[← Book index](00%20-%20Index.md)")
            and not T.contains(std_hlb_md, "[["),
        "Standard Markdown falls back ==text== and ==**text**== to bold and forces standard markdown links even when index_links is omitted")
    T.check(T.contains(std_md, "### ★ Special highlights (1)")
            and not T.contains(std_md, "> [!highlight]-"),
        "Standard Markdown renders Special highlights showcase without [!highlight]- callout")
    T.check(not T.contains(std_md, "^hl-"),
        "Standard Markdown omits Obsidian-only ^hl- block IDs")

    local std_idx = render.buildIndexMd({
        { title = "The Brothers Karamazov", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - The Brothers Karamazov",
          series = "Russian Classics", series_index = 1,
          cover = "covers/karamazov.jpg",
          progress = 45, rating = 5, last_read = "2026-11-19",
          tags = { "Russian", "Philosophy", "Classic", "19th-Century" },
          count = 1, special = 1, status = "reading" },
        { title = "Notes from Underground", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - Notes from Underground",
          progress = "18%",
          count = 3, status = "complete" },
    }, {
        index_links = "markdown",
        markdown_style = "standard",
        show_covers = true,
        index_dashboard = true,
        completed_books = true,
    })
    T.check(not T.contains(std_idx, "[!"),
        "Standard Markdown has zero callouts in 00 - Index.md")
    T.check(not T.contains(std_idx, "[["),
        "Standard Markdown has zero wikilinks in 00 - Index.md")
    T.check(not T.contains(std_idx, "<hr") and not T.contains(std_idx, "<span"),
        "Standard Markdown omits raw <hr> and <span> HTML tags in 00 - Index.md")
    T.check(not T.contains(std_idx, "| Book |"),
        "Standard Markdown replaces multi-column Obsidian table with 2-column cover/info table")
    T.check(T.contains(std_idx, "| | |\n|:---|:---|"),
        "Standard Markdown with covers uses clean 2-column borderless-header table")
    T.check(T.contains(std_idx, "## ✓ Completed books (1)")
            and T.contains(std_idx, "## ▸ Reading now (1)")
            and T.contains(std_idx, "## § Series books (1)")
            and T.contains(std_idx, "## ▪ My books (1)"),
        "Standard Markdown default (minimal) uses monochrome typographic section headings")
    T.check(T.contains(std_idx, "- **2 books** · **● 1 Complete** · **◐ 1 Reading**"),
        "Standard Markdown default (minimal) uses monochrome symbols in Library dashboard")
    T.check(T.contains(std_idx, '| <img src="covers/karamazov.jpg" alt="" width="120"> | **[The Brothers Karamazov](Fyodor%20Dostoevsky%20-%20The%20Brothers%20Karamazov.md)** — *Dostoevsky* · *Russian Classics #1*<br><br>◐ Reading · '),
        "Standard Markdown puts width=120 cover on left and bold encoded title, author, series and minimal status on right")
    T.check(T.contains(std_idx, "Last read: 19/11/2026 · **1 highlight** · ★1<br>*#Russian #Philosophy #Classic #19th-Century* |"),
        "Standard Markdown card formats metadata, highlights, special count and italic tags")
    T.check(T.contains(std_idx, "- **[Notes from Underground](Fyodor%20Dostoevsky%20-%20Notes%20from%20Underground.md)** — *Dostoevsky*\n  ● Complete · **3 highlights**")
            and not T.contains(std_idx, "18%"),
        "Completed book without cover falls back to clean card list and omits contradictory partial progress (18%)")
    T.check(T.contains(std_idx, "### Library dashboard")
            and not T.contains(std_idx, "> [!summary]"),
        "Standard Markdown renders Library dashboard without [!summary] callout")

    local std_sample_books = {
        { title = "The Brothers Karamazov", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - The Brothers Karamazov",
          series = "Russian Classics", series_index = 1,
          cover = "covers/karamazov.jpg",
          progress = 24, rating = 5, last_read = "2026-11-19",
          tags = { "Russian", "Philosophy" },
          count = 13, special = 4, status = "reading" },
        { title = "Wieland", author = "Charles Brockden Brown",
          link = "Charles Brockden Brown - Wieland",
          cover = "covers/wieland.jpg",
          progress = 18, last_read = "2026-11-18",
          count = 5, special = 1, status = "complete" },
    }
    local std_emoji = render.buildIndexMd(std_sample_books, {
        markdown_style = "standard",
        index_style = "emoji",
        show_covers = true,
        index_dashboard = true,
        completed_books = true,
    })
    T.check(T.contains(std_emoji, "**🟢 1 Complete** · **🟡 1 Reading**")
            and T.contains(std_emoji, "## 🟢 Completed books (1)")
            and T.contains(std_emoji, "## 🟡 Reading now (1)")
            and T.contains(std_emoji, "<br><br>🟡 Reading · ▰▱▱▱▱&nbsp;24%"),
        "index_style = emoji renders color emoji and progress bar")

    local std_badges = render.buildIndexMd(std_sample_books, {
        markdown_style = "standard",
        index_style = "badges",
        show_covers = true,
        index_dashboard = true,
        completed_books = true,
    })
    T.check(T.contains(std_badges, "- `2 BOOKS` · `1 COMPLETE` · `1 READING`")
            and T.contains(std_badges, "- `18 HIGHLIGHTS` · `★ 5 SPECIAL`")
            and T.contains(std_badges, "## Completed books `(1)`")
            and T.contains(std_badges, "## Reading now `(1)`")
            and T.contains(std_badges, "<br><br>`READING` · `24%` · ")
            and T.contains(std_badges, "<br><br>`COMPLETE` · Last read:"),
        "index_style = badges renders inline code badges without progress bar")

    local std_editorial = render.buildIndexMd(std_sample_books, {
        markdown_style = "standard",
        index_style = "editorial",
        show_covers = true,
        index_dashboard = true,
        completed_books = true,
    })
    T.check(T.contains(std_editorial, "- **2 books** · **1 Complete** · **1 Reading**")
            and T.contains(std_editorial, "- **18 highlights** · **5 special**")
            and T.contains(std_editorial, "## Completed books (1)")
            and T.contains(std_editorial, "## Reading now (1)")
            and T.contains(std_editorial, "<br><br>**Reading** (24%) · ")
            and T.contains(std_editorial, "<br><br>**Complete** · Last read:"),
        "index_style = editorial renders clean typography without icons or progress bar")

    local std_idx_first3 = render.buildIndexMd({
        { title = "The Brothers Karamazov", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - The Brothers Karamazov",
          tags = { "Russian", "Philosophy", "Classic", "19th-Century" },
          count = 1, special = 1, status = "reading" },
        { title = "Crime and Punishment", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - Crime and Punishment",
          count = 2, status = "reading" },
    }, {
        index_links = "markdown",
        markdown_style = "standard",
        index_tags_mode = "first_3",
    })
    T.check(not T.contains(std_idx_first3, "<span")
            and T.contains(std_idx_first3, "<br>*#Russian #Philosophy #Classic +1*"),
        "Standard Markdown first_3 tags mode renders cleanly without <span> HTML")
    T.check(T.contains(std_idx_first3, "**2 highlights**\n\n---\n\n- **[The Brothers Karamazov]"),
        "Standard Markdown card list places a horizontal rule separator between book cards")

    local std_idx_collapsible = render.buildIndexMd({
        { title = "The Brothers Karamazov", author = "Dostoevsky",
          link = "Fyodor Dostoevsky - The Brothers Karamazov",
          tags = { "Russian", "Philosophy", "Classic", "19th-Century" },
          count = 1, status = "reading" },
    }, {
        markdown_style = "standard",
        index_tags_mode = "collapsible",
    })
    T.check(T.contains(std_idx_collapsible, "<br>*#Russian #Philosophy #Classic +1*")
            and not T.contains(std_idx_collapsible, "<details"),
        "Standard Markdown falls back collapsible tags mode to first_3 (+N) without <details>")

    local cloud_books = {
        { title = "Book A", author = "Auth A", link = "Auth A - Book A",
          tags = { "Detective", "Gothic" }, count = 2, status = "reading" },
        { title = "Book B", author = "Auth B", link = "Auth B - Book B",
          tags = { "Detective", "Mystery" }, count = 1, status = "complete" },
    }
    T.check(T.contains(render.buildIndexMd(cloud_books, {
            markdown_style = "standard", index_style = "minimal", index_tag_cloud = true,
        }), "> ▪ *#Detective* (2) · *#Gothic* (1) · *#Mystery* (1)"),
        "Standard Markdown tag cloud in minimal style uses monochrome symbol and italic tags")
    T.check(T.contains(render.buildIndexMd(cloud_books, {
            markdown_style = "standard", index_style = "badges", index_tag_cloud = true,
        }), "> `Detective (2)` `Gothic (1)` `Mystery (1)`"),
        "Standard Markdown tag cloud in badges style uses inline code pills")
    T.check(T.contains(render.buildIndexMd(cloud_books, {
            markdown_style = "standard", index_style = "editorial", index_tag_cloud = true,
        }), "> *Tags:* #Detective *(2)* · #Gothic *(1)* · #Mystery *(1)*"),
        "Standard Markdown tag cloud in editorial style uses clean typography")
    T.check(T.contains(render.buildIndexMd(cloud_books, {
            markdown_style = "standard", index_style = "emoji", index_tag_cloud = true,
        }), "> 🏷️ #Detective (2) · #Gothic (1) · #Mystery (1)"),
        "Standard Markdown tag cloud in emoji style frames the emoji line as blockquote")

    local std_digest = render.buildDigestMd({
        {
            link = "Fyodor Dostoevsky - The Brothers Karamazov",
            title = "The Brothers Karamazov",
            author = "Fyodor Dostoevsky",
            annotations = {
                {
                    text = "Above all, do not lie to yourself.",
                    chapter = "Book II",
                    page = 41,
                    special = true,
                    time = "2026-11-19 08:00:00",
                },
            },
        },
    }, {
        index_links = "markdown",
        markdown_style = "standard",
        callout = true,
        special_marker = "callout",
        overview_style = "callout",
    })
    T.check(not T.contains(std_digest, "[!"),
        "Standard Markdown has zero callouts in 00 - Reading Digest.md")
    T.check(not T.contains(std_digest, "[["),
        "Standard Markdown has zero wikilinks in 00 - Reading Digest.md")
    T.check(T.contains(std_digest, "### [The Brothers Karamazov](Fyodor%20Dostoevsky%20-%20The%20Brothers%20Karamazov.md) — *Fyodor Dostoevsky*"),
        "Standard Markdown renders CommonMark relative link with encoded target")

    -- Reading Digest visual styles (emoji, badges, editorial) across Obsidian & Standard Markdown
    local digest_books_sample = {
        {
            link = "Fyodor Dostoevsky - The Brothers Karamazov",
            title = "The Brothers Karamazov",
            author = "Fyodor Dostoevsky",
            annotations = {
                {
                    text = "Above all, do not lie to yourself.",
                    chapter = "Book II",
                    page = 41,
                    special = true,
                    time = "2026-11-19 08:00:00",
                },
            },
        },
    }
    local emoji_digest = render.buildDigestMd(digest_books_sample, { visual_style = "emoji" })
    T.check(T.contains(emoji_digest, "📚 **1 book** · ✍️ **1 highlight** · ⭐ **1 special**")
            and T.contains(emoji_digest, "## 📅 ")
            and T.contains(emoji_digest, "### 📖 [[Fyodor Dostoevsky - The Brothers Karamazov|The Brothers Karamazov]]"),
        "Reading Digest renders emoji visual style")
    local badges_digest = render.buildDigestMd(digest_books_sample, { visual_style = "badges", markdown_style = "standard" })
    T.check(T.contains(badges_digest, "`1 BOOK` · `1 HIGHLIGHT` · `★ 1 SPECIAL`")
            and T.contains(badges_digest, "## `"),
        "Reading Digest renders badges visual style in Standard Markdown")
    local editorial_digest = render.buildDigestMd(digest_books_sample, { visual_style = "editorial" })
    T.check(T.contains(editorial_digest, "**1 book** · **1 highlight** · **1 special**")
            and not T.contains(editorial_digest, "★ 1 special"),
        "Reading Digest renders clean editorial visual style without symbols")

    -- Reading dashboard heading & rating respect dashboard_style in Obsidian and Standard Markdown
    local dash_book = {
        title = "The Three Just Men",
        author = "Edgar Wallace",
        status = "complete",
        progress = "100%",
        pages = 212,
        rating = 4,
        annotations = {
            { text = "Six million people rose from their beds.", chapter = "Chapter I", page = "4", special = true },
        },
    }
    local dash_emoji_md = render.buildBookMd(dash_book, {
        reading_dashboard = true, dashboard_style = "emoji",
    })
    T.check(T.contains(dash_emoji_md, "> [!book] 📊 Reading dashboard")
            and T.contains(dash_emoji_md, "**Rating:** ⭐ ★★★★☆ (4/5)"),
        "dashboard_style = emoji styles dashboard heading and rating in Obsidian")
    local dash_badges_std = render.buildBookMd(dash_book, {
        markdown_style = "standard", reading_dashboard = true, dashboard_style = "badges",
    })
    T.check(T.contains(dash_badges_std, "### `READING DASHBOARD`")
            and T.contains(dash_badges_std, "**Rating:** ★★★★☆ `4/5`"),
        "dashboard_style = badges styles dashboard heading and rating in Standard Markdown")

    -- Obsidian YAML safety for custom fields with wikilinks, hash bookLink fallback, and italic notes with *
    local edge_md = render.buildBookMd({
        title = "C# Guide",
        author = "Anders",
        exported = "2026-11-24",
        annotations = {
            { text = "First star", chapter = "Ch 1", page = "1", special = true, note = "See *section 2* for 2 * 3" },
            { text = "Second star", chapter = "Ch 2", page = "9", special = true, note = "Mix *star* and _under_" },
        },
    }, {
        special_showcase = true,
        custom_fields = {
            { key = "related", val = "[[Other Note]]" },
            { key = "cssclasses", val = "[book]" },
            { key = "links", val = '["[[Note A]]", "[[Note B]]"]' },
        },
    })
    T.check(T.contains(edge_md, 'related: "[[Other Note]]"')
            and T.contains(edge_md, "cssclasses: [book]")
            and T.contains(edge_md, 'links: ["[[Note A]]", "[[Note B]]"]'),
        "unquoted wikilinks in custom frontmatter are quoted while valid YAML arrays stay arrays")
    T.check(T.contains(edge_md, "**Note** — See *section 2* for 2 * 3")
            and T.contains(edge_md, "**Note** — Mix *star* and _under_"),
        "personal notes containing Markdown emphasis render cleanly in roman without breaking formatting")
    T.check(T.contains(edge_md, "> — *Ch 1 · p. 1*\n>\n> ---\n>\n> “Second star”"),
        "consecutive special showcase quotes in Obsidian callouts have a clean divider")
    T.check(render.bookLink("Anders - C# Guide", "C# Guide", "obsidian", true)
            == "[C Guide](Anders%20-%20C%23%20Guide.md)",
        "bookLink falls back to encoded Markdown link when target filename contains #")
    local idx_iso = render.buildIndexMd({}, { exported = "2026-11-24" })
    T.check(T.contains(idx_iso, "\nexported: 2026-11-24\n"),
        "buildIndexMd emits unquoted ISO exported date matching buildBookMd")

    -- Proposals 1, 2, 3, 4: showcase & digest deep-links, cross-nav, list notes, and [!note] callout
    local deep_book = render.buildBookMd({
        title = "The Three Impostors",
        author = "Arthur Machen",
        date_started = "2026-11-10",
        date_finished = "2026-11", -- non-ISO partial date stays quoted
        annotations = {
            {
                text = "I yield to fantasy.",
                chapter = "Prologue",
                page = "5",
                special = true,
                id_seed = "2026-11-14 21:15:00",
                note = "- primo livello\n- secondo livello",
            },
        },
    }, {
        block_ids = true,
        special_showcase = true,
        reading_dashboard = true,
        with_digest = true,
    })
    T.check(T.contains(deep_book, "\ndate_started: 2026-11-10\n")
            and T.contains(deep_book, '\ndate_finished: "2026-11"\n'),
        "Proposal 2: full ISO dates are native YAML dates while partial dates stay quoted")
    T.check(T.contains(deep_book, "[[00 - Index|← Book index]] · [[00 - Reading Digest|Reading digest →]]"),
        "Proposal 3: Reading dashboard links to both Book index and Reading digest when digest is enabled")
    local hl_hash = deep_book:match("%^(hl%-%x+)")
    T.check(hl_hash ~= nil
            and T.contains(deep_book, "> — [[#^" .. hl_hash .. "|Prologue · p. 5]]"),
        "Proposal 1: Special highlights showcase links directly to the chapter highlight block ID")
    T.check(T.contains(deep_book, "  - **Note**\n    - primo livello\n    - secondo livello"),
        "Proposal 4 (4A+4C): note starting with a bullet list nests cleanly under **Note**")

    local callout_note_md = render.buildBookMd({
        title = "Callout Book",
        annotations = {
            { text = "Quote.", page = "15", note = "Riflessione con **grassetto**\n- dettaglio" },
        },
    }, { note_style = "callout" })
    T.check(T.contains(callout_note_md, "- **p. 15**\n\n> [!note] Note\n> Riflessione con **grassetto**\n> - dettaglio"),
        "Proposal 4B: note_style = callout renders personal note inside > [!note] callout")

    local std_callout_fallback = render.buildBookMd({
        title = "Std Book",
        annotations = { { text = "Quote.", page = "15", note = "Breve nota" } },
    }, { markdown_style = "standard", note_style = "callout" })
    T.check(T.contains(std_callout_fallback, "  - **Note** — *Breve nota*")
            and not T.contains(std_callout_fallback, "[!note]"),
        "Proposal 4B: note_style = callout falls back cleanly to Inline in Standard Markdown")

    local deep_digest = render.buildDigestMd({
        {
            link = "Arthur Machen - The Three Impostors",
            title = "The Three Impostors",
            author = "Arthur Machen",
            annotations = {
                {
                    text = "I yield to fantasy.",
                    chapter = "Prologue",
                    page = "5",
                    sort_time = "2026-11-14 21:15:00",
                    id_seed = "2026-11-14 21:15:00",
                },
            },
        },
    }, { block_ids = true, with_index = true, note_style = "callout" })
    T.check(T.contains(deep_digest, "[[00 - Index|← Book index]]")
            and T.contains(deep_digest, "[[Arthur Machen - The Three Impostors#^" .. hl_hash .. "|Prologue · p. 5]] · 21:15"),
        "Proposals 1 & 3: Reading Digest links back to Book index and deep-links to exact highlight block ID")

    local cross_idx = render.buildIndexMd({
        { link = "Arthur Machen - The Three Impostors", title = "The Three Impostors", count = 1 },
    }, { with_digest = true })
    T.check(T.contains(cross_idx, "[[00 - Reading Digest|Reading digest →]]"),
        "Proposal 3: Index stats line includes cross-link to Reading digest when with_digest is enabled")
end

-- ---------------------------------------------------------------------------
-- Pure CommonMark profile ("commonmark"): zero HTML tags, Zettlr/Pandoc/Logseq
-- ---------------------------------------------------------------------------
do
    local merge = require("tomedown_merge")
    local long_syn = string.rep("Duncan Campbell is burdened by second sight in the Highlands. ", 8)
    local cm_book_data = {
        title = "The Lifted Veil",
        author = "George Eliot",
        series = "Scottish Tales",
        series_index = 2,
        status = "reading",
        progress = "26%",
        pages = 96,
        description = "<p>" .. long_syn .. "</p>",
        keywords = { "Short stories", "Highlands Scotland", "Fiction" },
        annotations = {
            {
                text = "A strange mental vacancy.",
                chapter = "Chapter I",
                page = "12",
                date = "25 Nov 2026 | 17:00",
                special = true,
                note = "Primo pensiero",
                context_prev = "defined by",
                context_next = "while in a state",
                id_seed = "2026-11-25 17:00:00",
            },
        },
    }

    -- 1. Standard ("standard") keeps <details> and <img width="240"> unchanged (backward compatibility)
    local std_md = render.buildBookMd(cm_book_data, {
        markdown_style = "standard",
        markers = false,
        cover = "covers/George Eliot - The Lifted Veil.jpg",
        book_heading = true,
        reading_dashboard = true,
        book_synopsis = true,
        synopsis_mode = "collapsed",
        body_tags = true,
        special_showcase = true,
    })
    T.check(T.contains(std_md, "<details>") and T.contains(std_md, '<p align="center"><img src='),
        "Standard profile preserves <details> and <img width=\"240\"> for GitHub/GFM")

    -- 2. CommonMark ("commonmark") produces ZERO HTML tags on book notes (collapsed + cover + tags + showcase)
    local cm_md = render.buildBookMd(cm_book_data, {
        markdown_style = "commonmark",
        markers = false,
        cover = "covers/George Eliot - The Lifted Veil.jpg",
        book_heading = true,
        reading_dashboard = true,
        with_index = true,
        with_digest = true,
        book_synopsis = true,
        synopsis_mode = "collapsed",
        body_tags = true,
        special_showcase = true,
        block_ids = true,
        callout = true,
        special_marker = "callout",
        note_style = "callout",
        overview_style = "callout",
        highlight_context = true,
    })
    T.check(not cm_md:find("<[a-zA-Z/!]") and not T.contains(cm_md, "&nbsp;"),
        "CommonMark book note contains zero HTML tags or &nbsp; entities:\n" .. cm_md)
    T.check(T.contains(cm_md, "![The Lifted Veil](covers/George%20Eliot%20-%20The%20Lifted%20Veil.jpg)"),
        "CommonMark renders book cover with pure CommonMark image syntax and encoded spaces")
    T.check(T.contains(cm_md, "### § Book synopsis\n\n> Duncan Campbell"),
        "CommonMark renders collapsed synopsis as ### heading + > blockquote without <details>")
    T.check(T.contains(cm_md, "▪ _#Short-stories_ · _#Highlands-Scotland_ · _#Fiction_")
            and not cm_md:find("%*#"),
        "CommonMark uses _..._ for single emphasis on tags/subtitles (no Zettlr remark-lint * warning)")
    T.check(not T.contains(cm_md, "[[") and not T.contains(cm_md, "[!") and not T.contains(cm_md, "^hl-"),
        "CommonMark omits wikilinks, Obsidian callouts, and block IDs")

    -- 3. CommonMark with collapsed_short keeps ~300-char truncation without <details>
    local cm_short_md = render.buildBookMd(cm_book_data, {
        markdown_style = "commonmark",
        markers = false,
        book_synopsis = true,
        synopsis_mode = "collapsed_short",
    })
    T.check(T.contains(cm_short_md, "### § Book synopsis\n\n> ")
            and T.contains(cm_short_md, "…")
            and not T.contains(cm_short_md, "<details>"),
        "CommonMark collapsed_short keeps ~300-char preview in pure CommonMark without <details>")

    -- 4. CommonMark 00 - Index.md (with covers, progress bar, tag cloud, collapsible tags fallback) has ZERO HTML
    local cm_idx = render.buildIndexMd({
        {
            link = "George Eliot - The Lifted Veil",
            title = "The Lifted Veil",
            author = "George Eliot",
            series = "Scottish Tales",
            series_index = 2,
            status = "reading",
            progress = "26%",
            rating = 4,
            last_read = "25/11/2026",
            count = 5,
            special = 1,
            cover = "covers/George Eliot - The Lifted Veil.jpg",
            tags = { "Short-stories", "Highlands-Scotland", "Fiction", "Gothic" },
        },
    }, {
        markdown_style = "commonmark",
        markers = false,
        show_covers = true,
        index_dashboard = true,
        index_tag_cloud = true,
        index_tags_mode = "collapsible",
        with_digest = true,
    })
    T.check(not cm_idx:find("<[a-zA-Z/!]") and not T.contains(cm_idx, "&nbsp;"),
        "CommonMark 00 - Index.md contains zero HTML tags (<br>, <img>, <details>) and zero &nbsp;:\n" .. cm_idx)
    T.check(T.contains(cm_idx, "![The Lifted Veil](covers/George%20Eliot%20-%20The%20Lifted%20Veil.jpg)")
            and T.contains(cm_idx, "▰▱▱▱▱ 26%")
            and T.contains(cm_idx, "_#Short-stories #Highlands-Scotland #Fiction +1_"),
        "CommonMark 00 - Index.md renders nested pure-Markdown cover, space-separated progress bar, and underscore italic tags")

    -- 5. CommonMark 00 - Reading Digest.md has ZERO HTML and no Obsidian syntax
    local cm_dig = render.buildDigestMd({
        {
            link = "George Eliot - The Lifted Veil",
            title = "The Lifted Veil",
            author = "George Eliot",
            has_block_ids = true,
            annotations = cm_book_data.annotations,
        },
    }, {
        markdown_style = "commonmark",
        with_index = true,
        block_ids = true,
        callout = true,
        special_marker = "callout",
        note_style = "callout",
        overview_style = "callout",
    })
    T.check(not cm_dig:find("<[a-zA-Z/!]")
            and not T.contains(cm_dig, "[[")
            and not T.contains(cm_dig, "[!")
            and T.contains(cm_dig, "[← Book index](00%20-%20Index.md)"),
        "CommonMark 00 - Reading Digest.md contains zero HTML tags and uses CommonMark links")

    -- 6. Keep my notes (tomedown_merge) round-trip across Obsidian -> Standard -> CommonMark
    local z_obs = render.buildBookMd(cm_book_data, {
        markdown_style = "obsidian",
        markers = true,
        notes_title = "My notes...",
        book_synopsis = true,
    })
    z_obs = z_obs:gsub("(<!%-%- tomedown:notes %-%->\n\n)", "%1Appunto personale in cima.\n\n", 1)
    local z_cm_fresh = render.buildBookMd(cm_book_data, {
        markdown_style = "commonmark",
        markers = true,
        notes_title = "My notes...",
        book_synopsis = true,
        synopsis_mode = "collapsed",
    })
    local merged_cm, minfo = merge.apply(z_obs, z_cm_fresh, nil, {
        mode = "preserve",
        notes_title = "My notes...",
    })
    T.check(minfo.reason == "merged"
            and T.contains(merged_cm, "Appunto personale in cima.")
            and T.contains(merged_cm, "### § Book synopsis")
            and not T.contains(merged_cm, "<details>"),
        "Keep my notes preserves user notes cleanly when switching book to CommonMark")
end

-- ---------------------------------------------------------------------------
-- Highlight colour label & custom aliases (Issue #53)
-- ---------------------------------------------------------------------------
do
    local col_book = {
        title = "Color Theory",
        author = "Author Name",
        base = "Author Name - Color Theory",
        exported = "2026-11-27",
        count = 3,
        annotations = {
            {
                text = "Key yellow insight.",
                chapter = "Chapter 1",
                page = "10",
                date = "02/09/2026",
                sort_page = 10,
                sort_time = "2026-09-02 10:00:00",
                color = "yellow",
            },
            {
                text = "Red disagreement.",
                chapter = "Chapter 1",
                page = "12",
                date = "02/09/2026",
                sort_page = 12,
                sort_time = "2026-09-02 10:05:00",
                color = "RED",
            },
            {
                text = "Uncolored legacy highlight.",
                chapter = "Chapter 1",
                page = "14",
                date = "02/09/2026",
                sort_page = 14,
                sort_time = "2026-09-02 10:10:00",
            },
        },
        bookmarks = {},
    }

    -- Default (highlight_color off): existing exports stay unchanged
    local off_md = render.buildBookMd(col_book, {})
    T.check(T.contains(off_md, "- **p. 10** · 02/09/2026\n")
            and not T.contains(off_md, "Yellow"),
        "highlight color is omitted by default")

    -- Plain colour name (capitalized)
    local plain_md = render.buildBookMd(col_book, { highlight_color = true })
    T.check(T.contains(plain_md, "- **p. 10** · 02/09/2026 · Yellow\n")
            and T.contains(plain_md, "- **p. 12** · 02/09/2026 · Red\n")
            and T.contains(plain_md, "- **p. 14** · 02/09/2026\n"),
        "highlight_color=true appends capitalized plain colour name when present")

    -- Custom aliases (case-insensitive lookup; fallback to capitalized colour for unmapped colours)
    local alias_opts = {
        highlight_color = true,
        color_aliases = { yellow = "key idea", red = "Disagree" },
    }
    local alias_md = render.buildBookMd(col_book, alias_opts)
    T.check(T.contains(alias_md, "- **p. 10** · 02/09/2026 · key idea\n")
            and T.contains(alias_md, "- **p. 12** · 02/09/2026 · Disagree\n"),
        "color_aliases maps highlight colours case-insensitively to custom labels")

    -- Works even when highlight_details = "none"
    local none_details_md = render.buildBookMd(col_book, {
        highlight_details = "none",
        highlight_color = true,
        color_aliases = { yellow = "key idea" },
    })
    T.check(T.contains(none_details_md, "- key idea\n")
            and T.contains(none_details_md, "- Red\n"),
        "highlight_color renders metadata line cleanly even when highlight_details is 'none'")

    -- Works in CommonMark (zero HTML) and Plain Text (.txt)
    local cm_col_md = render.buildBookMd(col_book, {
        markdown_style = "commonmark",
        highlight_color = true,
        color_aliases = { yellow = "key idea" },
    })
    T.check(T.contains(cm_col_md, "- **p. 10** · 02/09/2026 · key idea\n"),
        "CommonMark mode includes highlight colour label")

    local col_txt = render.buildBookTxt(col_book, {
        highlight_color = true,
        color_aliases = { yellow = "key idea" },
    })
    T.check(T.contains(col_txt, "[p. 10 · 02/09/2026 · key idea]"),
        "Plain text (.txt) includes highlight colour label")

    -- Reading Digest support
    local dig_col = render.buildDigestMd({
        {
            link = col_book.base,
            title = col_book.title,
            author = col_book.author,
            highlight_color = true,
            annotations = col_book.annotations,
        },
    }, {
        title = "Reading digest",
        exported = "2026-11-27",
        highlight_color = true,
        color_aliases = { yellow = "key idea" },
    })
    T.check(T.contains(dig_col, "· key idea\n")
            and T.contains(dig_col, "· Red\n"),
        "Reading Digest includes highlight colour / alias in metadata line")

    -- KOnnotation color_label beats global color_aliases; kn_brown falls back to "Brown";
    -- [sticker: ...] / [figurinha: ...] tokens stay untouched in exported notes.
    local kn_book = {
        title = "Preset Book",
        author = "Tester",
        annotations = {
            {
                text = "Marked passage",
                note = "My note\n[sticker: cats/happy]",
                page = "12",
                color = "purple",
                color_label = "quote \226\128\186 loved it",
            },
            {
                text = "Brown legacy passage",
                note = "[figurinha: dogs/wave]",
                page = "13",
                color = "kn_brown",
            },
        },
    }
    local kn_opts = {
        highlight_color = true,
        color_aliases = { purple = "Old ZenOS Label" },
        konnotation_stickers = "raw",
    }
    local kn_md = render.buildBookMd(kn_book, kn_opts)
    T.check(T.contains(kn_md, "quote \226\128\186 loved it")
            and not T.contains(kn_md, "Old ZenOS Label"),
        "color_label takes precedence over TomeDown/ZenOS color_aliases in buildBookMd")
    T.check(T.contains(kn_md, "Brown\n")
            and not T.contains(kn_md, "Kn_brown"),
        "kn_brown renders as Brown fallback when no KOnnotation label is set")
    T.check(T.contains(kn_md, "[sticker: cats/happy]")
            and T.contains(kn_md, "[figurinha: dogs/wave]"),
        "sticker and figurinha tokens remain untouched in raw mode")

    local kn_list_md = render.buildBookMd(kn_book, {
        highlight_color = true,
        list_item_highlights = true,
        color_aliases = { purple = "Old ZenOS Label" },
    })
    T.check(T.contains(kn_list_md, "quote \226\128\186 loved it")
            and not T.contains(kn_list_md, "Old ZenOS Label")
            and T.contains(kn_list_md, ">   Brown "),
        "list-item highlights honor color_label precedence and kn_brown fallback")

    local kn_ed_md = render.buildBookMd(kn_book, {
        highlight_color = true,
        highlight_separator = "editorial_line",
        color_aliases = { purple = "Old ZenOS Label" },
    })
    T.check(T.contains(kn_ed_md, "quote \226\128\186 loved it")
            and not T.contains(kn_ed_md, "Old ZenOS Label")
            and T.contains(kn_ed_md, "· Brown"),
        "editorial separator honors color_label precedence and kn_brown fallback")

    local kn_dig = render.buildDigestMd({
        {
            link = "Preset Book",
            title = kn_book.title,
            author = kn_book.author,
            highlight_color = true,
            annotations = kn_book.annotations,
        },
    }, {
        title = "Reading digest",
        exported = "2026-12-25",
        highlight_color = true,
        color_aliases = { purple = "Old ZenOS Label" },
    })
    T.check(T.contains(kn_dig, "quote \226\128\186 loved it")
            and not T.contains(kn_dig, "Old ZenOS Label")
            and T.contains(kn_dig, "· Brown\n"),
        "Reading Digest honors color_label precedence and kn_brown fallback")

    local kn_txt = render.buildBookTxt(kn_book, kn_opts)
    T.check(T.contains(kn_txt, "quote \226\128\186 loved it")
            and not T.contains(kn_txt, "Old ZenOS Label")
            and T.contains(kn_txt, "Brown]"),
        "Plain text export honors color_label precedence and kn_brown fallback")
end

-- Highlight separators (none, line, dots, editorial_dots, editorial_line) across all 3 markdown profiles
do
    local sep_book = {
        title = "The Three Just Men",
        author = "Edgar Wallace",
        annotations = {
            { text = "First quote.", page = "3", date = "23 Nov 2026 | 22:17", color = "yellow", chapter = "I: The Firm" },
            { text = "Second quote.", page = "4", date = "25 Nov 2026 | 12:40", color = "blue", note = "My note", chapter = "I: The Firm" },
            { text = "Next chapter quote.", page = "10", date = "26 Nov 2026 | 09:00", chapter = "II: The Return" },
        },
    }

    local md_line = render.buildBookMd(sep_book, { highlight_separator = "line" })
    T.check(T.contains(md_line, "## I: The Firm")
            and T.contains(md_line, "- **p. 3** · 23 Nov 2026 | 22:17\n\n---\n\n> Second quote."),
        "highlight_separator=line uses ## chapter headings and --- between notes")

    local md_dots = render.buildBookMd(sep_book, { highlight_separator = "dots" })
    T.check(T.contains(md_dots, "# I: The Firm")
            and T.contains(md_dots, "- **p. 3** · 23 Nov 2026 | 22:17\n\n· · ·\n\n> Second quote."),
        "highlight_separator=dots uses · · · between notes and keeps # chapter headings")

    local md_ed_dots = render.buildBookMd(sep_book, {
        highlight_separator = "editorial_dots",
        highlight_color = true,
        markdown_style = "commonmark",
        markers = false,
    })
    T.check(T.contains(md_ed_dots, "> First quote.\n> — _p. 3 · 23 Nov 2026 | 22:17 · Yellow_\n\n· · ·\n\n> Second quote.")
            and T.contains(md_ed_dots, "**Note:** My note")
            and not T.contains(md_ed_dots, "<"),
        "highlight_separator=editorial_dots formats inline quote attribution + dots in pure CommonMark")

    local md_ed_line = render.buildBookMd(sep_book, {
        highlight_separator = "editorial_line",
        chapter_headings = "h1",
        highlight_color = true,
    })
    T.check(T.contains(md_ed_line, "## I: The Firm")
            and T.contains(md_ed_line, "> First quote.\n> — *p. 3 · 23 Nov 2026 | 22:17 · Yellow*\n\n---\n\n> Second quote."),
        "highlight_separator=editorial_line formats ## headings (even with explicit chapter_headings=h1) + inline attribution + ---")

    local md_ed_fn = render.buildBookMd(sep_book, {
        highlight_separator = "editorial_dots",
        note_style = "footnote",
    })
    T.check(T.contains(md_ed_fn, "> Second quote.\n> — *p. 4 · 25 Nov 2026 | 12:40* [^1]")
            and T.contains(md_ed_fn, "[^1]: My note"),
        "highlight_separator=editorial_dots works when note_style=footnote")

    local md_ed_co = render.buildBookMd(sep_book, {
        highlight_separator = "editorial_dots",
        note_style = "callout",
    })
    T.check(T.contains(md_ed_co, "> Second quote.\n> — *p. 4 · 25 Nov 2026 | 12:40*\n\n> [!note] Note\n> My note"),
        "highlight_separator=editorial_dots works when note_style=callout")
end

-- List-item highlights (Discussion #56: Dataview-friendly > - text format)
do
    local li_book = {
        title = "Dataview Book",
        author = "Author",
        annotations = {
            {
                text = "A single highlight.",
                chapter = "Ch 1",
                page = "12",
                date = "2026-04-10",
                color = "yellow",
                context = "before and after",
                note = "Line one\nLine two",
                id_seed = "2026-04-10 10:00:00",
            },
            {
                text = "First paragraph.\n\nSecond paragraph.",
                chapter = "Ch 1",
                page = "15",
                date = "2026-04-11",
                special = true,
                color = "red",
                id_seed = "2026-04-11 11:00:00",
            },
        },
    }
    local md_li = render.buildBookMd(li_book, {
        list_item_highlights = true,
        highlight_color = true,
        color_aliases = { yellow = "#key", red = "#crit" },
        highlight_context = true,
        block_ids = true,
        special_marker = "bold",
    })
    T.check(T.contains(md_li, "> - A single highlight.\n>   #key — *p. 12 · 2026-04-10* ^hl-"),
        "list_item_highlights puts color tag outside italics, details on indented continuation line, and block ID at end")
    T.check(T.contains(md_li, "\n>   - **Context:** *before and after*\n>   - **Note:** Line one\n>     Line two"),
        "list_item_highlights nests Context and multi-line Note as blockquote sub-items")
    T.check(not T.contains(md_li, "\n- **p. 12**"),
        "list_item_highlights omits separate bullet metadata block below quote")
    T.check(T.contains(md_li, "> - **First paragraph.**\n>\n>   **Second paragraph.**\n>   #crit — *p. 15 · 2026-04-11* ^hl-"),
        "list_item_highlights handles multi-paragraph styled quotes with indented continuation")

    local md_li_fn = render.buildBookMd(li_book, {
        list_item_highlights = true,
        note_style = "footnote",
        block_ids = true,
    })
    T.check(T.contains(md_li_fn, "> - A single highlight.\n>   — *p. 12 · 2026-04-10* [^1] ^hl-")
            and T.contains(md_li_fn, "[^1]: Line one"),
        "list_item_highlights places footnote ref before block ID on continuation line")

    local md_li_bare = render.buildBookMd(li_book, {
        list_item_highlights = true,
        highlight_details = "none",
        highlight_color = false,
        block_ids = true,
    })
    T.check(T.contains(md_li_bare, "> - A single highlight. ^hl-"),
        "list_item_highlights keeps lone block ID on quote line when no metadata is shown")
end

-- ------------------------------------------------------------ PDF area snapshots
do
    local snap_book = {
        title = "Physics Notes",
        author = "Author",
        exported = "2026-12-06",
        count = 2,
        annotations = {
            {
                text = "*Area highlight*",
                area = true,
                snapshot = "snapshots/Author - Physics Notes-p5-1234abcd.png",
                page = "5",
                date = "06/12/2026",
            },
            {
                text = "E = mc2",
                chapter = "2. Backgrounds",
                special = true,
                snapshot = "snapshots/Author - Physics Notes-p6-deadbeef.png",
                page = "6",
                date = "06/12/2026",
            },
        },
    }

    local md_norm = render.buildBookMd(snap_book, { special_marker = "bold" })
    T.check(T.contains(md_norm, "> ![Highlighted area · p. 5](snapshots/Author%20-%20Physics%20Notes-p5-1234abcd.png)\n\n- **p. 5**"),
        "snapshot normal: area emits only image line inside blockquote")
    T.check(not T.contains(md_norm, "*Area highlight*"),
        "snapshot normal: pure area highlight omits *Area highlight* placeholder")
    T.check(T.contains(md_norm, "> ![Highlighted area · p. 6](snapshots/Author%20-%20Physics%20Notes-p6-deadbeef.png)\n\n- **p. 6**"),
        "snapshot normal: equation emits only image line inside blockquote")
    T.check(not T.contains(md_norm, "E = mc2") and not T.contains(md_norm, "*2. Backgrounds · p. 6*"),
        "snapshot normal: no raw text or redundant label below image")

    local md_call = render.buildBookMd(snap_book, { special_marker = "callout" })
    T.check(T.contains(md_call, "> [!highlight]\n> ![Highlighted area · p. 6](snapshots/Author%20-%20Physics%20Notes-p6-deadbeef.png)\n\n- **p. 6**"),
        "snapshot callout: [!highlight] wraps only image line")

    local md_alert = render.buildBookMd(snap_book, { special_marker = "alert" })
    T.check(T.contains(md_alert, "> [!IMPORTANT]\n> ![Highlighted area · p. 6](snapshots/Author%20-%20Physics%20Notes-p6-deadbeef.png)\n\n- **p. 6**"),
        "snapshot alert: [!IMPORTANT] wraps only image line")

    local md_li = render.buildBookMd(snap_book, {
        list_item_highlights = true,
        special_marker = "highlight",
        highlight_details = "none",
        highlight_color = false,
    })
    T.check(T.contains(md_li, "> - ![Highlighted area · p. 5](snapshots/Author%20-%20Physics%20Notes-p5-1234abcd.png)\n")
            and T.contains(md_li, "> - ![Highlighted area · p. 6](snapshots/Author%20-%20Physics%20Notes-p6-deadbeef.png)\n")
            and not T.contains(md_li, "*2. Backgrounds · p. 6*"),
        "snapshot list-item: uses > - prefix with only image line")

    local digest_md = render.buildDigestMd({
        {
            link = "Author - Physics Notes",
            title = "Physics Notes",
            author = "Author",
            annotations = {
                {
                    text = "E = mc2",
                    chapter = "2. Backgrounds",
                    special = true,
                    snapshot_vault_rel = "snapshots/Author - Physics Notes-p6-deadbeef.png",
                    page = "6",
                    date = "2026-12-06 08:00:00",
                    sort_page = 6,
                },
            },
        },
    }, { title = "Reading digest", exported = "2026-12-06", special_marker = "bold" })
    T.check(T.contains(digest_md, "> ![Highlighted area · p. 6](snapshots/Author%20-%20Physics%20Notes-p6-deadbeef.png)\n\n")
            and not T.contains(digest_md, "E = mc2")
            and not T.contains(digest_md, "*2. Backgrounds · p. 6*"),
        "snapshot digest: forwards snapshot_vault_rel and emits only image line")
end

-- hidden board (board in note "off"): the .txt carries no board either
do
    local book = { title = "Hidden", author = "Tester", annotations = {}, bookmarks = {},
        board = { title = "Secret board", cards = { { kind = "quote", quote = "Hidden card text" } },
            sketches = {} } }
    T.check(T.contains(render.buildBookTxt(book, {}), "Hidden card text"), "txt shows a visible board")
    book.board.hidden = true
    local txt = render.buildBookTxt(book, {})
    T.check(not T.contains(txt, "Secret board") and not T.contains(txt, "Hidden card text"),
        "txt leaves out a hidden board")
end

-- KOnnotation stickers: image (Obsidian/Standard vs CommonMark), strip, raw, missing, Digest, TXT
do
    local book = {
        title = "Stickers",
        author = "Tester",
        annotations = {
            {
                text = "Quote one",
                note = "[sticker: reactions/happy]",
                stickers = { { rel_path = "stickers/reactions/happy.png", name = "happy" } },
                sort_page = 1,
            },
            {
                text = "Quote two",
                note = "Funny scene\n[figurinha: reactions/crying]",
                stickers = { { rel_path = "stickers/reactions/crying.png", name = "crying" } },
                sort_page = 2,
            },
            {
                text = "Quote three",
                note = "[sticker: reactions/missing]",
                sort_page = 3,
            },
        },
    }
    local md_obs = render.buildBookMd(book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_details = "none",
    })
    T.check(T.contains(md_obs, '<img src="stickers/reactions/happy.png" width="48" alt="happy">'),
        "stickers obsidian: renders compact <img> for sticker-only note")
    T.check(T.contains(md_obs, "Funny scene")
            and T.contains(md_obs, '<img src="stickers/reactions/crying.png" width="48" alt="crying">'),
        "stickers obsidian: preserves text alongside sticker")
    T.check(not T.contains(md_obs, "[sticker: reactions/missing]")
            and not T.contains(md_obs, "Note:"),
        "stickers obsidian: missing sticker strips token and omits empty note")

    local md_cm = render.buildBookMd(book, {
        markdown_style = "commonmark",
        konnotation_stickers = "image",
        highlight_details = "none",
    })
    T.check(T.contains(md_cm, "![happy](stickers/reactions/happy.png)")
            and not T.contains(md_cm, "<img "),
        "stickers commonmark: renders Markdown image without HTML")

    local md_strip = render.buildBookMd(book, {
        markdown_style = "obsidian",
        konnotation_stickers = "strip",
        highlight_details = "none",
    })
    T.check(not T.contains(md_strip, "happy.png")
            and not T.contains(md_strip, "[sticker:")
            and not T.contains(md_strip, "[figurinha:")
            and T.contains(md_strip, "Funny scene"),
        "stickers strip: removes tokens and keeps user text")

    local md_raw = render.buildBookMd(book, {
        markdown_style = "obsidian",
        konnotation_stickers = "raw",
        highlight_details = "none",
    })
    T.check(T.contains(md_raw, "[sticker: reactions/happy]")
            and T.contains(md_raw, "[figurinha: reactions/crying]"),
        "stickers raw: leaves raw tokens untouched")

    local digest_md = render.buildDigestMd({
        {
            link = "Tester - Stickers",
            title = "Stickers",
            author = "Tester",
            annotations = book.annotations,
        },
    }, { title = "Reading digest", exported = "2026-12-25", highlight_details = "none" })
    T.check(not T.contains(digest_md, "[sticker:")
            and not T.contains(digest_md, "[figurinha:")
            and not T.contains(digest_md, "<img ")
            and T.contains(digest_md, "Funny scene"),
        "stickers digest: strips sticker tokens cleanly")

    local txt = render.buildBookTxt(book, { highlight_details = "none" })
    T.check(not T.contains(txt, "[sticker:")
            and not T.contains(txt, "[figurinha:")
            and T.contains(txt, "NOTE: Funny scene")
            and not T.contains(txt, "NOTE: \n"),
        "stickers txt: strips sticker tokens and omits empty NOTE lines")

    -- Highlight -> sticker -> context -> note order across all 3 Markdown layouts + footnote/callout
    local ord_book = {
        title = "Order",
        author = "Tester",
        annotations = {
            {
                text = "Highlighted line",
                context_prev = "before",
                context_next = "after",
                note = "User thought\n[sticker: reactions/happy]",
                stickers = { { rel_path = "stickers/reactions/happy.png", name = "happy" } },
                sort_page = 1,
            },
            {
                text = "Sticker only line",
                context_prev = "prev",
                context_next = "next",
                note = "[sticker: reactions/crying]",
                stickers = { { rel_path = "stickers/reactions/crying.png", name = "crying" } },
                sort_page = 2,
            },
        },
    }
    local function inOrder(md, parts)
        local pos = 1
        for __, p in ipairs(parts) do
            local i, j = md:find(p, pos, true)
            if not i then return false end
            pos = j + 1
        end
        return true
    end
    local md_def = render.buildBookMd(ord_book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_context = true,
        highlight_details = "none",
    })
    T.check(inOrder(md_def, {
        "> Highlighted line",
        '<img src="stickers/reactions/happy.png" width="48" alt="happy">',
        "**Context:**",
        "User thought",
    }), "stickers order default: highlight -> sticker -> context -> note")
    T.check(inOrder(md_def, {
        "> Sticker only line",
        '<img src="stickers/reactions/crying.png" width="48" alt="crying">',
        "**Context:**",
    }) and not T.contains(md_def, "- <img src="),
        "stickers order default: sticker-only sits bare before context without bullet")

    local md_li = render.buildBookMd(ord_book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_context = true,
        list_item_highlights = true,
        highlight_details = "none",
    })
    T.check(inOrder(md_li, {
        "> - Highlighted line",
        '>   <img src="stickers/reactions/happy.png" width="48" alt="happy">',
        ">   - **Context:**",
        ">   - **Note:** User thought",
    }), "stickers order list-item: highlight -> sticker -> context -> note")

    local md_ed = render.buildBookMd(ord_book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_context = true,
        highlight_separator = "editorial_line",
        highlight_details = "none",
    })
    T.check(inOrder(md_ed, {
        "> Highlighted line",
        '<img src="stickers/reactions/happy.png" width="48" alt="happy">',
        "**Context:**",
        "**Note:** User thought",
    }), "stickers order editorial: highlight -> sticker -> context -> note")

    local md_fn = render.buildBookMd(ord_book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_context = true,
        note_style = "footnote",
        highlight_details = "none",
    })
    T.check(inOrder(md_fn, {
        "> Highlighted line",
        '<img src="stickers/reactions/happy.png" width="48" alt="happy">',
        "[^1]",
        "**Context:**",
        "[^1]: User thought",
    }), "stickers order footnote: sticker stays before context, text moves to footnote")

    local md_co = render.buildBookMd(ord_book, {
        markdown_style = "obsidian",
        konnotation_stickers = "image",
        highlight_context = true,
        note_style = "callout",
        highlight_details = "none",
    })
    T.check(inOrder(md_co, {
        "> Highlighted line",
        '<img src="stickers/reactions/happy.png" width="48" alt="happy">',
        "**Context:**",
        "> [!note] Note",
        "> User thought",
    }), "stickers order callout: sticker stays before context, text stays in callout")
end

-- Index section order (index_sections_order)
do
    local function inOrder(haystack, needles)
        local last = 0
        for __, n in ipairs(needles) do
            local pos = haystack:find(n, last + 1, true)
            if not pos then
                return false
            end
            last = pos
        end
        return true
    end

    local sec_books = {
        {
            link = "A - Done",
            title = "Done",
            author = "A",
            status = "complete",
            count = 2,
            tags = { "History" },
            last_read_sort = 10,
        },
        {
            link = "B - Now",
            title = "Now",
            author = "B",
            status = "reading",
            count = 3,
            series = "Saga",
            tags = { "SciFi" },
            last_read_sort = 20,
        },
        {
            link = "C - Plain",
            title = "Plain",
            author = "C",
            status = "abandoned",
            count = 1,
            tags = { "History" },
        },
    }

    local md_def = render.buildIndexMd(sec_books, {
        index_dashboard = true,
        index_tag_cloud = true,
        completed_books = true,
        reading_now = true,
    })
    T.check(inOrder(md_def, {
        "> [!summary] Library dashboard",
        "▪ *#History* (2) · *#SciFi* (1)",
        "### ✓ Completed books (1)",
        "### ▸ Reading now (1)",
        "### § Series books (1)",
        "### ▪ My books (2)",
    }), "default index section order: dashboard, tag_cloud, completed, reading_now, books")

    local md_swapped = render.buildIndexMd(sec_books, {
        index_dashboard = true,
        index_tag_cloud = true,
        completed_books = true,
        reading_now = true,
        index_sections_order = { "reading_now", "books", "completed", "tag_cloud", "dashboard" },
    })
    T.check(inOrder(md_swapped, {
        "### ▸ Reading now (1)",
        "### § Series books (1)",
        "### ▪ My books (2)",
        "### ✓ Completed books (1)",
        "▪ *#History* (2) · *#SciFi* (1)",
        "> [!summary] Library dashboard",
    }), "custom index_sections_order rearranges all 5 sections")

    local md_corrupt = render.buildIndexMd(sec_books, {
        index_dashboard = true,
        index_tag_cloud = true,
        completed_books = true,
        reading_now = true,
        index_sections_order = { "unknown", 99, "reading_now", "reading_now" },
    })
    T.check(inOrder(md_corrupt, {
        "### ▸ Reading now (1)",
        "> [!summary] Library dashboard",
        "▪ *#History* (2) · *#SciFi* (1)",
        "### ✓ Completed books (1)",
        "### § Series books (1)",
        "### ▪ My books (2)",
    }), "corrupt/duplicate/partial index_sections_order falls back cleanly without hiding sections")

    local md_nodash = render.buildIndexMd(sec_books, {
        index_dashboard = false,
        index_tag_cloud = true,
        completed_books = true,
        reading_now = true,
        index_sections_order = { "books", "reading_now", "completed", "tag_cloud", "dashboard" },
    })
    T.check(inOrder(md_nodash, {
        "**3 books** · **6 highlights**",
        "### § Series books (1)",
        "### ▪ My books (2)",
        "### ▸ Reading now (1)",
        "### ✓ Completed books (1)",
        "▪ *#History* (2) · *#SciFi* (1)",
    }), "compact stats line stays pinned at top when dashboard is off")

    local md_std = render.buildIndexMd(sec_books, {
        markdown_style = "standard",
        index_dashboard = true,
        index_tag_cloud = true,
        completed_books = true,
        reading_now = true,
        index_sections_order = { "reading_now", "completed", "dashboard", "books", "tag_cloud" },
    })
    T.check(inOrder(md_std, {
        "## ▸ Reading now (1)",
        "## ✓ Completed books (1)",
        "### Library dashboard",
        "## § Series books (1)",
        "## ▪ My books (2)",
        "> ▪ *#History*",
    }), "standard markdown style respects index_sections_order")
end

-- feat/new-yaml: duplicate YAML keys fix, hideable book info fields, and last_read
do
    local yaml_book = {
        title = "Duplicate Check",
        author = "Author",
        exported = "2026-12-01",
        published = nil,
        rating = 4,
        review = "Great read",
        date_started = "2026-11-01",
        date_finished = "2026-11-20",
        last_read = "2026-12-02",
        collections = { "Favorites" },
        annotations = { { text = "Quote", page = "1" } },
    }
    local function countKey(md, key)
        local fm = md:match("^%-%-%-\n(.-)\n%-%-%-\n") or ""
        local n = 0
        for line in (fm .. "\n"):gmatch("(.-)\n") do
            if line:match("^" .. key .. ":") then
                n = n + 1
            end
        end
        return n
    end

    local dedup_md = render.buildBookMd(yaml_book, {
        custom_fields = {
            { key = "Rating", val = "5" },
            { key = "review", val = "Old review" },
            { key = "published", val = "2020" },
            { key = "mood", val = "tense" },
        },
    })
    T.check(countKey(dedup_md, "rating") == 1 and countKey(dedup_md, "Rating") == 0
            and T.contains(dedup_md, "\nrating: 4\n"),
        "book info rating wins over case-insensitive custom field without duplicate")
    T.check(countKey(dedup_md, "review") == 1
            and T.contains(dedup_md, '\nreview: "Great read"\n'),
        "book info review wins over custom field without duplicate")
    T.check(countKey(dedup_md, "published") == 1
            and T.contains(dedup_md, "\npublished: 2020\n"),
        "custom published field emits when book info published is absent")
    T.check(T.contains(dedup_md, '\nmood: "tense"\n'),
        "unrelated custom field still emits alongside book info")
    T.check(not T.contains(dedup_md, "\nlast_read:"),
        "last_read is omitted by default when fm_last_read is not enabled")

    local dedup_ord = render.buildBookMd(yaml_book, {
        fm_order = { "title", "rating", "review", "tags" },
        custom_fields = {
            { key = "rating", val = "1" },
            { key = "review", val = "Custom" },
        },
    })
    T.check(countKey(dedup_ord, "rating") == 1 and T.contains(dedup_ord, "\nrating: 4\n")
            and countKey(dedup_ord, "review") == 1 and T.contains(dedup_ord, '\nreview: "Great read"\n'),
        "book info wins over custom fields even when keys are in explicit fm_order")

    local hidden_bi = render.buildBookMd(yaml_book, {
        fm_hidden = {
            published = true,
            rating = true,
            review = true,
            date_started = true,
            date_finished = true,
            collections = true,
        },
        custom_fields = {
            { key = "rating", val = "5" },
            { key = "published", val = "2020" },
        },
    })
    for __, k in ipairs({ "published", "rating", "review", "date_started", "date_finished", "collections" }) do
        T.check(countKey(hidden_bi, k) == 0,
            "hideable book info field omitted when hidden: " .. k)
    end

    local lr_md = render.buildBookMd(yaml_book, {
        fm_last_read = true,
        custom_fields = { { key = "last_read", val = "2020-01-01" } },
    })
    local lr_fm = lr_md:match("^%-%-%-\n(.-)\n%-%-%-\n") or ""
    T.check(countKey(lr_md, "last_read") == 1
            and T.contains(lr_fm, "\nlast_read: 2026-12-02\n"),
        "fm_last_read emits unquoted ISO last_read and skips duplicate custom field")
    local p_fin = lr_fm:find("\ndate_finished:", 1, true)
    local p_lr = lr_fm:find("\nlast_read:", 1, true)
    local p_col = lr_fm:find("\ncollections:", 1, true)
    T.check(p_fin and p_lr and p_col and p_fin < p_lr and p_lr < p_col,
        "last_read sits between date_finished and collections")
end

-- Handwritten hybrid SVG notes render with normal image embed markdown
do
    local hw_book = {
        title = "Margin Sketches",
        author = "Tester",
        count = 1,
        annotations = {
            {
                text = "Handwritten note",
                handwritten = true,
                drawing = "drawings/Tester - Margin Sketches - p4-1.svg",
                drawing_vault_rel = "drawings/Tester - Margin Sketches - p4-1.svg",
                page = "4",
                date = "2026-12-02 10:00",
                id_seed = "hw:p4-1",
                id_pos = "p:4",
                id_text = "handwritten:p4-1",
            },
        },
        bookmarks = {},
    }
    local md = render.buildBookMd(hw_book, { markdown_style = "obsidian" })
    T.check(T.contains(md, "![Handwritten note · p. 4](drawings/Tester%20-%20Margin%20Sketches%20-%20p4-1.svg)"),
        "hybrid snippet SVG keeps standard Markdown image embed syntax in Obsidian mode")
    local std_md = render.buildBookMd(hw_book, { markdown_style = "standard" })
    T.check(T.contains(std_md, "![Handwritten note · p. 4](drawings/Tester%20-%20Margin%20Sketches%20-%20p4-1.svg)"),
        "hybrid snippet SVG keeps standard Markdown image embed syntax in standard mode")
end

T.finish("test_render")
