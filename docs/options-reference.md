# Options reference

Every Tomedown setting in one place: where it lives in the menu, its default, its choices, and whether you can override it for a single book.

This page is the **single source for defaults and values**. Other pages explain *why* and *how*; they link here instead of repeating the tables.

- Global settings: **☰ → Tomedown → Settings**.
- Per-book overrides: **☰ → Tomedown → Current book → Format & layout** (only while a book is open). Every override starts with *Follow global setting*, and **Reset to global style settings** removes them all.
- *Per book* column: **Yes** = can be overridden for one book, **No** = global only, **Only here** = exists only as a per-book control (see [Per-book controls](#per-book-controls)).

## Terms used in these docs

| Term | Meaning |
|---|---|
| **Special highlight** | A highlight you starred in KOReader (shown as ★). Use this name everywhere. |
| **Book style** | The visual style (*Minimal symbols*, *Emoji*, *Code badges*, *Editorial*) used by a book note's header modules. The index and the digest can follow it. |
| **Notes zone** | The part of a note that belongs to you (above the generated block) when *Keep my notes* is on. |
| **Generated block** | The part Tomedown rewrites on every export, between the `tomedown:begin` and `tomedown:end` comments. |
| **Saved notes** (`.bak`) | Your whole note set aside when you turn *Keep my notes* off. It can be the only copy of your notes. |
| **Safety copies** (`.bak.1` to `.bak.3`) | Automatic snapshots taken before an overwrite or merge. |

## Export

Menu: **Settings → Export**. See [Templates, folders and index](templates-and-folders.md) for naming and folder examples.

| Setting | Default | Choices | Per book | Notes |
|---|---|---|---|---|
| Export format | Markdown (.md) | Markdown (.md), Plain text (.txt), Both | Yes | `.txt` has no YAML or HTML. Switching format cleans up old files on the next export. |
| Markdown style | Obsidian | Obsidian, Standard (GitHub / HTML), CommonMark (no HTML) | Yes | Disabled with `.txt` (*Not used with .txt*). See [Style compatibility](style-compatibility.md). |
| Local folder | `clipboard/tomedown` in KOReader's data folder | Any folder (long-press a folder in the picker to choose it) | No | |
| File name template | `Author - Title` | `Author - Title`, `Title (Author)`, `Title only`, Custom | No | Custom uses `%A` author, `%T` title, `%S` series, `%i` series index. Existing files can be renamed after a change. |
| Folder organization | Single folder | Single folder, By author, By series, By reading status | No | |
| Covers folder | `covers` | Any name or nested path (up to 3 levels, e.g. `assets/covers`) | No | Active when *Book cover image* is on. Files migrate when renamed. |
| Drawings folder | `drawings` | Same rules | No | Active when *Handwritten notes* is on. |
| Snapshots folder | `snapshots` | Same rules | No | Used by area snapshots. |
| Stickers folder | `stickers` | Same rules | No | Shown when KOnnotation is present. Used by *KOnnotation stickers* in *Image* mode; files migrate when renamed. |
| Include YAML frontmatter | On | On, Off | Yes | `tomedown` stays the first key and cannot be turned off. |
| Frontmatter fields | All optional keys on | Toggle `cover`, `series`, `language`, `pages`, `exported`, `highlights`, `special`, `status`, `progress` | Yes | Also: *Custom frontmatter fields…* (add `key: value`) and *Frontmatter key order…* (comma-separated list). Per book you can add book-specific fields. |
| Export when I close a book | Off | On, Off | No | Also exports again, silently, before the device suspends. |
| Reading digest (`00 - Reading Digest.md`) | Off | On, Off | No | Reveals *Digest style*. See [Reading digest](reading-digest.md). |
| Digest style | Follow book style | Follow book style, Minimal symbols, Emoji, Code badges, Editorial | No | Shown while *Reading digest* is on. |
| Backup copies | n/a | Opens the backup list across the library | No | Includes *Delete all backup copies…*, which also removes *Saved notes* (`.bak`). See [Keep my notes](keep-my-notes.md#the-backup-copies). |
| Export settings to file | n/a | Action | No | Writes `tomedown_settings_backup.lua` to your local folder. |
| Restore settings from backup… | n/a | Action | No | Asks for confirmation first. |

Covers are always extracted in full colour, even on greyscale e-ink screens.

## Index and library

Menu: **Settings → Index & library**. All of these are global. Changing any of them marks the index as stale, so the next export rebuilds `00 - Index.md` alone.

| Setting | Default | Choices | Notes |
|---|---|---|---|
| Index note (`00 - Index.md`) | On | On, Off | Master switch. When off, the rows below are disabled. |
| Index order | Author | Author, Title, Last read, Highlights | Last read and Highlights sort newest and most first. Series books keep their own order. |
| Index layout | Tags under the title | Tags under the title, Tags column, Tags column (compact) | *Compact* merges Status and Last read into one column. |
| Index links | Obsidian wikilink | Obsidian wikilink, Standard Markdown | Disabled outside **Obsidian** Markdown style (*Standard* and *CommonMark* force standard Markdown links). |
| Index style | Follow book style | Follow book style, Minimal symbols, Emoji, Code badges, Editorial | |
| Tags display | Show all | Show all, First 3 (+N), Collapsible (`<details>`) | Collapsible is available with the Obsidian Markdown style only; *Standard* and *CommonMark* fall back to *First 3 (+N)*. |
| Reading now section | On | On, Off | Repeats books you are reading above the full table. |
| Completed books | Off | On, Off | Adds a `### Completed books` section with ratings and stats. |
| Library dashboard | Off | On, Off | Summary block at the top: total books, completed, in progress, total highlights (plus special count and digest link when active). |
| Tag cloud | Off | On, Off | Tags with book counts, most used first, above the main table. |

When several sections are on, the index lists them in this order: Library dashboard, Tag cloud, Completed books, Reading now, series, books table.

## Notes and highlights

Menu: **Settings → Notes & highlights**. Per book: **Current book → Format & layout → Notes & highlights**.

| Setting | Default | Choices | Per book | Notes |
|---|---|---|---|---|
| Special highlight style | Callout (`[!highlight]`) | Callout `[!highlight]`, Alert `[!IMPORTANT]`, Highlight `==text==`, Highlight & Bold, Star & Bold `⭐ **text**`, Bold `**text**` | Yes | Callout, Alert, Highlight, and Highlight & Bold are Obsidian-only and fall back to **Bold** in *Standard* and *CommonMark*. |
| Every highlight is special | Off | On, Off | Yes | Available with **Obsidian** Markdown style only (disabled in *Standard* and *CommonMark*). |
| Highlight details | Page and date | Page and date, Page only, Date only, None | Yes | |
| Highlight context | Off | On, Off | Yes | Reflowable books only (EPUB, FB2, MOBI…). Adds a `- **Context:** *…*` line. |
| Highlight color | Off | On, Off | Yes | Adds the colour name or your alias to the metadata line. |
| Color aliases | None | Map each KOReader colour to a label | No | Global map; a shortcut also appears in the per-book menu while *Highlight color* is on. |
| Highlight separator | None | None, Line `---`, Dots `· · ·`, Editorial + Dots, Editorial + Line | Yes | Line and Editorial + Line promote chapters to `##`. |
| List-item highlights | Off | On, Off | Yes | Blockquote list items for Dataview. See [File format](file-format.md). |
| Link IDs on highlights | Off | On, Off | Yes | Adds `^hl-xxxxxxxx` block IDs. Obsidian Markdown style only. |
| Personal notes format | Inline | Inline, Callout `[!note]`, Footnotes `[^1]` | Yes | Callout is Obsidian-only. |
| Chapter headings | Heading 1 | Heading 1, Heading 2, Heading 3, None (continuous list) | Yes | |
| Page bookmarks | Off | On, Off | Yes | Adds a `# Page bookmarks` section. |
| Handwritten notes | On | On, Off | Yes | Stylus drawings from `.sdr` folders, as SVG (vector strokes) or PNG (raster drawings). Turning it off removes the ink but keeps the Ink Away board and its image cards. |
| Board in note | Board section | Board section, Inline with highlights, Off | Yes | Shown automatically only while the Ink Away plugin is loaded in KOReader (both globally and per book). Places the whole Ink Away board (passages, sticky notes, titles, connections, sketches) in a `# 📌 Board` section at the end of the book note, or inline with highlights. Includes optional *Export Obsidian .canvas* (JSON Canvas 1.0 alongside the `.md`, preserving user layout, colors, labels, sides and arrowheads). *Off* appears only while *Export Obsidian .canvas* is on: the board leaves the note and lives in the canvas, the row reads *Off (Canvas only)*, and ticking the canvas never selects it on its own. **Current book → Notes & highlights** shows the same *Board in note* row and opens the same submenu, preceded by *Follow global setting*, which clears the book's board overrides. Canvas options: coordinate scale `0.5×` to `2×` (global and per book, default `1×`), connections anchor to *Facing sides* or *Top pins*, `board_canvas_vault_folder` (*Folder inside the vault*, global and per book; auto-detected from `.obsidian` when empty, and saving empty per book reverts to the global value) so links resolve when the export folder is a vault subfolder. Note: because every book exports to the same local export folder, a per-book vault folder override is mainly useful when you move a single book's exported `.md` and `.canvas` into a different folder inside your Obsidian vault. No `.canvas` is written with export format *Plain text (.txt)*, since its quote nodes point to the `.md`. |
| KOnnotation stickers | Image | Image, Hide, Raw text | Yes | Shown automatically only when `konnotation.koplugin` is installed and enabled in KOReader. Copies referenced stickers into `<stickers_folder>/<pack>/<file>` in *Image* mode, strips tokens in *Hide* mode, or keeps tokens in *Raw text* mode. Reading digest and `.txt` always strip sticker tokens. |
| Area snapshots | Manual only | Manual only, Auto (areas & equations), All PDF highlights | Yes | Manual only exports PNGs just for *Capture area snapshot* rectangles and highlights marked *Snapshot*. |

## Book page and section styles

Menu: **Settings → Notes & highlights → Book page**. Per book: **Current book → Format & layout → Book page**.

| Setting | Default | Choices | Per book | Notes |
|---|---|---|---|---|
| Book title in body | On | On, Off | Yes | Adds the H1 title and the author line (active while *Include YAML frontmatter* is On). |
| Book cover image | Off | On, Off | Yes | Needs Obsidian 1.8.1 or newer to display. |
| Overview style | Inline / Heading | Inline / Heading, Classic blockquote, Callout `[!summary]`, Table | Yes | Callout is Obsidian-only. |
| Reading dashboard | Off | On, Off | Yes | Status, rating, reading dates, link back to the index. |
| Book synopsis | Off | On, Off | Yes | |
| Synopsis display | Collapsed (foldable) | Collapsed, Short preview (~300 chars), Collapsed + Short preview, Expanded | Yes | Shown while *Book synopsis* is on. In CommonMark mode, foldable choices adapt to Expanded or Short preview. |
| Tags in body | Off | On, Off | Yes | Adds `#tag` hashtags under the header. |
| Special highlights showcase | Off | On, Off | Yes | Starred quotes at the top of the note. |
| Harmonize book styles | On | On, Off | Yes | When on, one *Book style* drives the header modules. |
| Book style | Minimal symbols | Minimal symbols, Emoji, Code badges, Editorial | Yes | |
| Dashboard / Synopsis / Tags / Showcase style | Follow Book style | Same four styles | Yes | Available when *Harmonize book styles* is off. |

*Index style* and *Digest style* have their own **Follow book style** switches (both on by default), separate from *Harmonize book styles*.

## Book info

Menu: **Settings → Book info**.

| Setting | Default | Notes |
|---|---|---|
| Update book info automatically | On | Once a book is imported, a change to its rating, review, status, tags, collections or dates rewrites that note about two seconds later. |
| Import book info for all books… | Action | Asks first. Imports every book KOReader has opened except those set to *Do not export*. |

The import itself is always explicit: **Current book → Book info → Import book info**, or the same row in a long-press menu.

## Cloud upload

Menu: **Settings → Cloud upload**. All global.

| Setting | Default | Choices | Notes |
|---|---|---|---|
| Upload to cloud | Off | On, Off | WebDAV, Dropbox or FTP. Koofr and Nextcloud use WebDAV. |
| Destination | Not set | Choose in cloud storage…, Enter remote path…, Clear remote path… | Inherits the server from KOReader's cloud storage (including one saved by AnnotationSync). |
| Setup cloud via phone (QR)… | Action | Starts a temporary local pairing server | **Plain HTTP on your Wi-Fi: credentials travel unencrypted. Use only on a network you trust.** |
| Re-upload all files… | Action | Confirms, then uploads notes, index, covers, drawings, and area snapshots | Uploads missing or newer files without a full export. |

Tomedown never touches AnnotationSync's files (`<md5>.json`, `settings_sync.json`); it only reads `.sdr` folders.

## My notes

Menu: **Settings → My notes**. See [Keep my notes](keep-my-notes.md) for how the zone works.

| Setting | Default | Notes |
|---|---|---|
| Keep my notes for all books | Off | When on, it governs every book and the index. |
| Keep my notes in the index | Same as the global switch | Disabled with *On for all books* while the global switch is on. |
| Notes heading | `My notes...` | Shown while the global switch is on. Empty means no heading. |
| Index notes heading | `My notes...` | Shown while the index switch is on and the global switch is off. |
| Bring in edits made in Obsidian | On | Shown when a cloud server is configured, *Upload to cloud* is on and *Keep my notes for all books* is on. Fetches the cloud copy and uses it as the base if it changed. |

## App and updates

Menu: **Settings → App & updates**.

| Setting | Default | Choices | Notes |
|---|---|---|---|
| Top bar icon | Off | On, Off | Adds the Tomedown icon to KOReader's top bar. |
| Check for updates | n/a | Action | Also shows the installed version. |
| Release channel | Stable | Stable, Beta | Beta reveals *Check for beta updates*; *Go back to the stable version…* reverts. |
| Check for updates in background | Off | On, Off | Quiet check at start-up and when the menu opens, at most once an hour. |
| View changelog | n/a | Action | Cached for offline reading, with *Refresh*. |

## Per-book controls

These exist in the open book's menu or in the long-press dialog (File Manager, History, Collections, Bookshelf). They have no global setting.

| Control | Where | What it does |
|---|---|---|
| Book visibility | Current book, long-press | **Export and show in the index** (default), **Export, but hide from the index**, **Do not export**. The note already written is never deleted. |
| Keep my notes in this book | Current book | Keeps the notes zone for one book while the global switch is off. Turning it off asks first and sets the notes aside as `.bak`. |
| Notes heading | Current book | Heading of that book's zone. Shown while the book keeps a zone. |
| Tags | Current book → Book info, long-press | Tags for this book only. A tag made only of digits is ignored; use `1500s` instead. |
| Import book info | Current book → Book info, long-press | Reads rating, review, reading dates, status and collections into the frontmatter. |
| Backup copies | Current book | Lists and deletes this book's `.bak` and `.bak.1` to `.bak.3` files. Shown when backups exist. |
| Book summary | Current book | Dashboard card with highlight, special and note counts, format and export status. |
| Export this book | Current book, long-press | Immediate export of one book. Works even for a book set to *Do not export*. |
| Capture area snapshot | Main menu (PDF, DjVu, CBZ, EPUB) | Draw a rectangle and save it as a PNG. Can also be bound under *Gesture manager → Reader*. |
