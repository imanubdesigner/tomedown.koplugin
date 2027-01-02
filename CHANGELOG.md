# Changelog

All notable changes to Tomedown are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [3.6.0-beta.2] - 2027-01-02

### Fixed

- **Offline EPUB handwritten snippet alignment** (#82): matched KOReader's layout settings when rendering closed EPUB books in `openRenderedReflowDoc` so page snippets line up more closely with handwritten SVG strokes.
  - Read `copt_font_size` (scaled via `Screen:scaleBySize`) instead of the non-existent `font_size` key, and scale all four `setPageMargins` values.
  - Mapped `copt_block_rendering_mode` (`0` to `3`) to KOReader's `BLOCK_RENDERING_FLAGS` bitmasks, including the legacy fallback for books with `last_xpointer` and no `docsettings_reset_done`.
  - Fixed the inverted `copt_view_mode` mapping (`0` = `"page"`, `1` = `"scroll"`).
  - Passed `copt_word_spacing` as a `{scale, condense}` table instead of calling `tonumber(...)`.
  - Passed the resolved base stylesheet path (`css`, `copt_css` / `copt_fb2_css`, or `default_css`) to `setStyleSheet`, and applied `copt_status_line`, `header_font`, fractional font positioning, CJK width scaling, and global `G_reader_settings` fallbacks.
  - Added regression test `5h` in `tests/test_handwritten.lua`.

## [3.6.0-beta.1] - 2027-01-02

### Added

- **Reorderable Index sections popup** (#77): replaces the separate section checkboxes in **Index & library** with a single **Index sections…** button backed by an E-Ink popup (`tomedown_reorder_popup.lua`). Supports toggling and reordering `dashboard`, `tag_cloud`, `completed`, `reading_now`, and `books` (locked) with arrow controls, hold-to-jump, **Reset**, and **Done**, persisted under `index_sections_order`. Compact index stats stay pinned at the top when the dashboard is turned off.
- **Book info auto-import, hideable fields, and `last_read`** (#78):
  - Adds opt-in global **Auto-import book info for new books** (`bookinfo_auto_import`, default off) for non-imported books that have not opted out. Removing imported book info records `bookinfo_opt_out`, respected by bulk import.
  - Adds the **Book info fields** submenu (globally and per book) to show or hide `published`, `rating`, `review`, `date_started`, `date_finished`, and `collections`.
  - Adds a fallback chain for `date_started`: manual override, then `statistics.sqlite3`, then the earliest non-deleted sidecar annotation or bookmark date.
  - Adds opt-in **Last read date (`last_read`)** (`fm_last_read`, default off) with preserve-merge ownership (`last_read_owned`) so turning it off removes only Tomedown-managed `last_read` entries.
- **Page snippet background behind handwritten SVG notes** (#80): adds an opt-in global toggle (**Page snippet behind handwritten notes**, default off) and a per-book tri-state setting (**Page snippet behind handwritten notes: %1**: follow global, enabled, disabled) under **Notes & highlights**.
  - Embeds a cropped PNG page snippet behind vector strokes (`opacity="0.82"` over `#ffffff`, `2.0x` max zoom capped at `1000 px`, `TYPE_BBRGB32` for color docs and `TYPE_BB8` for grayscale) with exact crop coordinates, `xmlns:xlink="http://www.w3.org/1999/xlink"`, and a pure-Lua Base64 fallback.
  - Covers real PDF/DjVu/CBZ page buckets (`page:*`), reflowable EPUB anchors (`a.xp0`, `a.pxp`), and in-range page-anchored EPUB notes (`a.pg`), while excluding notebooks (`nb-*`), boards (`board-*`), `room:*`, `offblk:*`, `idx:*`, `pencil` PNGs, and generic `stylus_annotations`.
  - Caches snippet state in `O(1)` via `<!-- td:s1:<adler32> -->` and `export_records[file].hw_assets` across both book exports and the Reading Digest, with safe FFI buffer and temp-file cleanup.
- **Translations**: updated `de.po`, `es.po`, `fr.po`, `it.po`, and `pt_BR.po` for all new labels and popups.

### Changed

- **Frontmatter key order popup** (#79): replaces the **Frontmatter key order…** text dialog (globally and per book) with the E-Ink reorder popup. Syncs visibility toggles for `fm_hidden`, `fm_last_read`, and `fm_custom_enabled`, keeps `series_index` linked to `series`, preserves legacy comma-separated orders and explicit custom keys, and tracks page position automatically when moving items across pages.

### Fixed

- Resolved Book info fields and `last_read` before `custom_fields` during YAML generation so Book info wins case-insensitively and duplicate frontmatter keys are no longer emitted (#78).
- Updated `ReorderPopup` to respect explicit `checked = false` on locked rows (such as `series_index` when `series` is hidden) (#79).
- Removed orphaned text-input hint strings from all five `.po` catalogs (#79).

## [3.5.0] - 2026-12-30

### Added

- **KOnnotation preset labels**: reads `konnotation.koplugin` preset definitions (`format: 1`, both bundled and `<DataDir>/konnotation/presets/` overrides) in read-only mode. Resolves `category › label` on non-legacy books (and on highlights created at or after `konnotation_installed_at`), falling back to TomeDown color aliases and built-in labels (`kn_brown` mapped to `Brown`).
- **KOnnotation sticker export**: discovers `figurinhas/` sticker packs (`png`, `webp`, `svg`, `jpg`, `jpeg`, up to 2 MB per file and 200 images per pack; loose user images under `minhas`; user packs override bundled packs). Adds **KOnnotation stickers** (`Image`, `Hide`, `Raw text`) both globally and per book, plus **Stickers folder** (default `stickers`, up to 3 nested levels, with automatic migration and cloud upload/cleanup).
- **KOnnotation live sticker transforms**: reads `flip` and `rot` metadata from `KOnnotation._memory` in RAM when a book is open, with sandboxed fallback to `<DataDir>/konnotation/memoria.lua` validated by modification time and file size.
  - Matches highlights by normalized XPointer endpoints (`sticker.pos0` and `pos1`), using timestamp (`dt`) only as a tie-breaker or fallback.
  - Exports unique derived RGBA `.png` files (`name-fh.png`, `name-r90.png`, `name-fh-r180.png`, etc.) while leaving untransformed stickers untouched.
  - Tracks flip and rotation transforms in `a.sticker_hash` so re-orienting an exported sticker invalidates the export cache and updates the Markdown link.
- **Documentation and translations**: added KOnnotation setup, preset labels, sticker modes, and `Stickers folder` documentation across `README.md`, `OBSIDIAN.md`, `TUTORIAL.md`, and `docs/`, and updated `de.po`, `es.po`, `fr.po`, `it.po`, and `pt_BR.po`.

### Changed

- **Conditional KOnnotation menus**: `KOnnotation stickers` and `Stickers folder` are shown only when `konnotation.koplugin` is installed and enabled.
- **Sticker placement in Markdown**: places KOnnotation sticker images between the highlight blockquote and context or notes across default, list-item, and editorial layouts, and strips sticker tokens from `00 - Reading Digest.md` and plain `.txt` exports.
- **URL and path encoding**: `encodeRelPath` percent-encodes spaces, reserved CommonMark/HTML characters (`%`, `#`, `?`, `(`, `)`, `&`, `"`), and non-ASCII UTF-8 bytes without double-encoding existing `%XX` sequences.
- **Cache format version**: bumped `hashBook` format version to `fmt:12`.

### Fixed

- Read live `open.doc_settings` in `buildBook` so KOnnotation preset changes on an open book apply immediately on export.
- Deferred `a.sticker_hash` calculation until after Ink Away note merging so sticker tokens inside merged notes invalidate the export cache.
- Added fallback mapping in `Konnotation.resolveLabel` for raw preset color keys (`brown` to `kn_brown`, `grey` to `gray`, `lilac` to `purple`, `turquoise` to `cyan`, without conflating native `pink`).
- Normalized ISO-8601 `konnotation_installed_at` timestamps before comparing against KOReader space-separated `item.datetime`.
- Wrapped `runExport` and `exportDigest` in `xpcall` cleanup so export sessions are always closed and any open progress dialog is dismissed on error.
- Rejected 0-byte derived sticker PNGs during freshness checks and post-encode validation.
- Fixed the broken `#install` anchor link in `TUTORIAL.md` to point to `README.md#installation`.

[3.6.0-beta.2]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.6.0-beta.1...v3.6.0-beta.2
[3.6.0-beta.1]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.5.0...v3.6.0-beta.1
[3.5.0]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.4.1...v3.5.0
