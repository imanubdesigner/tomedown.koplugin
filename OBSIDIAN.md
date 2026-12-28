# Obsidian guide: your notes inside the vault

A visual guide to how exported books, reading progress, and index tables look and function inside an Obsidian vault.

For full technical specifications of the generated Markdown, YAML properties, and index tables, see the [File format & specifications](docs/file-format.md) page.

## The book note in Obsidian

Every exported book note is a self-contained Markdown file ready for Obsidian.

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Book note header modules</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="assets/obsidian/book-header-modules.webp" alt="Book note header modules in Obsidian: Reading dashboard, collapsible synopsis, tags, Overview callout, and Special highlights" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Book layout in Obsidian: Reading dashboard, collapsible Book synopsis, clickable tags, Overview callout, and Special highlights showcase.</figcaption>
</figure>

- **Reading View vs. Live Preview**: in Reading View, YAML frontmatter renders cleanly as Obsidian Properties, and internal Tomedown hashes stay out of sight.
- **Embedded Covers**: when *Settings → Notes & highlights → Book page → Book cover* is enabled, covers are stored in your vault folder (default `covers/`, configurable in *Settings → Export → File names & folders*) and render natively in Obsidian (requires Obsidian 1.8.1 or newer).
- **Wikilinks**: internal references connect book titles directly across your notes.

## Personal notes with *Keep my notes*

Enable **Tomedown → Settings → My notes → Keep my notes for all books** (or per book in **Tomedown → Current book → Keep my notes in this book**) to turn exported files into shared workspaces.

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Keep my notes workspace</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="assets/obsidian/keep-my-notes-obsidian.webp" alt="Keep my notes in Obsidian: personal thoughts written above the marker survive every export" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Personal notes written in <code>## My notes...</code> survive every export — the boundary marker protects your writing.</figcaption>
</figure>

1. **Write freely**: write reflections, permanent notes, and synthesis directly under the `## My notes...` section.
2. **Resilient merging**: when you take new highlights on your e-reader, Tomedown folds them into the generated section below without touching a single word of your manual notes.
3. **Safety copies**: if content inside the generated block is ever altered unexpectedly, Tomedown creates a `.bak` backup copy before merging. For a complete deep dive, see [Keep my notes](docs/keep-my-notes.md).

## The Library Index (`00 - Index.md`)

`00 - Index.md` acts as your personal bookshelf dashboard in Obsidian.

<figure class="doc-specimen is-fade-bottom">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · 00 - Index.md</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="assets/obsidian/index-dashboard-trophy.webp" alt="00 - Index.md in Obsidian showing Library dashboard, Tag cloud, and Completed books trophy room" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption><code>00 - Index.md</code> in Obsidian: Library dashboard, Tag cloud, and Completed books trophy room.</figcaption>
</figure>

- **Interactive table**: click any book title or cover to navigate straight to that book note.
- **Visual reading progress**: 5-cell Unicode indicators (`▰▰▰▰▰`) display exact completion percentages without breaking columns.
- **Stacked tag pills**: subject tags stack vertically as clean pills, preventing table widening.
- **Customizable views**: choose between *Tags under the title*, *Tags column*, or *Tags column, compact* in **Settings → Index & library → Index layout**.

## Reading Digest (`00 - Reading Digest.md`)

A consolidated chronological reading journal grouping all highlights across your whole library by day:

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · 00 - Reading Digest.md</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="assets/obsidian/reading-digest-timeline.webp" alt="00 - Reading Digest.md in Obsidian showing literary date headings, horizontal book dividers, and clean quote times" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption><code>00 - Reading Digest.md</code> in Obsidian: literary day headings, thin book dividers, and clean quote times.</figcaption>
</figure>

## Handwritten notes & Stylus drawings

For stylus devices, handwritten notes are rendered as pure SVG vector strokes or PNGs in `drawings/` and embedded seamlessly inside your book notes when **Settings → Notes & highlights → Handwritten notes** is enabled.

## Ink Away boards & Obsidian Canvas

When the `ink-away.koplugin` plugin is loaded in KOReader, **Settings → Notes & highlights → Board in note** (and **Current book → Format & layout → Notes & highlights → Board in note**) exports each book's Ink Away board directly into your vault:

- **Markdown `# 📌 Board` section (default)** or **Inline with highlights**: includes passages (linked back to highlights and handwritten notes with `[[#^hl-...]]` block IDs when block IDs are enabled), titles, sticky notes, red-string connections, images, and loose sketches (`Sketch`).
- **Optional Obsidian JSON Canvas (`.canvas`)**: enable **Export Obsidian .canvas** to generate a JSON Canvas 1.0 file alongside the book note, or pick **Off (Canvas only)** to keep the board only on the canvas. Your Ink Away coordinates (`0.5×` to `2×` scale), card colors, handwriting SVGs, and connections (*Facing sides* or *Top pins*) carry over.
- **3-way canvas merge**: when *Keep my notes* is enabled, manual card drags, resizes, color changes, text edits, custom nodes/edges, and deletions you make in Obsidian survive future re-exports (and board cards you modified in Obsidian stay protected with `⚠` if removed on the e-reader), with `.bak` and `.bak.1` safety copies and cloud sync support. Turning *Keep my notes* off parks your customized canvas safely in `.canvas.bak` and resets `.canvas` to a 1:1 copy of the Ink Away board.
- **Vault subfolder links**: **Folder inside the vault** (auto-detected from `.obsidian` when left empty, configurable globally or per book) keeps `.canvas` file links and embedded SVGs working when your export folder lives inside a vault subfolder.

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Exported Ink Away .canvas</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="assets/obsidian/inkaway-board-canvas.png" alt="Ink Away board exported to Obsidian JSON Canvas showing linked passage cards, a handwritten yellow sticky note SVG, and connecting edges" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Ink Away board rendered in Obsidian as a native <code>.canvas</code> with linked passage cards, handwritten sticky note SVG, and connecting edges.</figcaption>
</figure>

## KOnnotation preset labels & stickers

When `konnotation.koplugin` is installed and enabled in KOReader, Tomedown integrates with KOnnotation in read-only mode (no KOnnotation Lua modules are required):

- **Preset labels**: on non-Legacy books (and unassigned-book highlights created at or after `konnotation_installed_at`), highlight colors resolve directly from the active KOnnotation preset as `category › label` (or `category` when that color has no label in the slot). TomeDown's global color aliases remain the fallback for Legacy books and pre-install highlights, and `kn_brown` maps to `Brown`.
- **Sticker modes** (**Settings → Notes & highlights → KOnnotation stickers** and **Current book → Format & layout → Notes & highlights → KOnnotation stickers**):
  - **Image** (default): copies referenced `[sticker: ...]` / `[figurinha: ...]` tokens into `stickers/<pack>/<file>` (customizable via **Settings → Export → File names & folders → Stickers folder**), renders `<img src="..." width="48" alt="...">` (or `![name](path)` in CommonMark) right before the highlight context and personal note, and uploads them through cloud sync.
  - **Hide**: removes sticker tokens from exported notes without copying files.
  - **Raw text**: keeps the original `[sticker: ...]` / `[figurinha: ...]` text untouched inside notes.
- **Digest and plain text**: `00 - Reading Digest.md` and `.txt` exports always omit sticker tokens for readability.

## Link to a single highlight

Enable **Settings → Notes & highlights → Link IDs on highlights** to attach stable block IDs (`^hl-xxxxxxxx`) to every quote:

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Granular block ID (^hl-)</span>
    </div>
    <div class="doc-specimen-viewport doc-specimen-zoom-hl">
      <img src="assets/obsidian/hightlights_context.webp" alt="Single highlight block IDs in Obsidian: ^hl-30d0c4b7 at the end of the quote" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Each quote gets a stable <code>^hl-xxxxxxxx</code> block ID for direct deep linking and transclusion in Obsidian.</figcaption>
</figure>

Because block IDs are tied to quote hashes, they persist across future re-exports:

- **Jump to a highlight**: `[[Book title#^hl-dfd750fa]]` opens the note directly focused on that quote.
- **Transclude anywhere**: `![[Book title#^hl-dfd750fa]]` embeds the quote live into any other note or daily journal in your vault.

<a id="setting-up-remotely-save"></a>
## Syncing with your vault

To sync notes automatically between your e-reader and Obsidian on computer or mobile:

- Follow the step-by-step [Setup tutorial (Koofr & Remotely Save)](TUTORIAL.md) to connect via WebDAV.
- Using official **Obsidian Sync**? Follow the [Obsidian Sync bridge guide](docs/OBSIDIAN_SYNC.md) (cloud folder + two-way bridge).
- Read [Sync direction guide](SYNC-DIRECTION.md) to understand how bidirectional sync keeps your notes safe.
- [README](README.md): installation, the menu, settings and file format.
