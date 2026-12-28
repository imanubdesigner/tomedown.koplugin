# Changelog

All notable changes to Tomedown are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [3.5.0-beta.4] - 2026-12-28

### Added

- **KOnnotation sticker transforms (live + disk)**: reads `flip` and `rot` metadata live from `KOnnotation._memory` in RAM on `ReaderUI`/`ui` (so changes export immediately while the book stays open), with sandboxed fallback to `<DataDir>/konnotation/memoria.lua` validated by `mtime` and `size`.
  - Matches highlights primarily by normalized XPointer endpoints (`sticker.pos0`/`pos1`, collapsing optional `[1]` indices), using `dt` only as tie-breaker or fallback.
  - Writes unique derived RGBA `.png` files (`name-fh.png`, `name-r90.png`, `name-fh-r180.png`, etc.) via `ffi/png` `Png.encodeToFile(..., 4)` with `bb:writePNG` / `bb:writeToFile` fallback and soft-rotation normalization, leaving untransformed stickers untouched.
  - Includes flip and rotation transforms in `a.sticker_hash` so orienting an already-exported sticker invalidates `book.hash` and updates the Markdown link.
- **Documentation**: added KOnnotation setup, preset label resolution, sticker modes (`Image`, `Hide`, `Raw text`), and `Stickers folder` documentation across `README.md`, `OBSIDIAN.md`, `TUTORIAL.md`, and `docs/`.

### Changed

- **Conditional KOnnotation menus**: `Konnotation.isAvailable()` now verifies that `konnotation.koplugin` (`_meta.lua` or `main.lua`) is installed and not listed in `plugins_disabled`, hiding `KOnnotation stickers` and `Stickers folder` when absent or disabled. Cached per session and cleared on `setExportSession(false)`.
- **URL and path encoding**: `encodeRelPath` now percent-encodes spaces, reserved CommonMark/HTML characters (`%`, `#`, `?`, `(`, `)`, `&`, `"`), and non-ASCII UTF-8 bytes without double-encoding `%XX`.

### Fixed

- Deferred `a.sticker_hash` calculation until after Ink Away note merging so sticker tokens from merged notes invalidate export cache.
- Read live `open.doc_settings` (when it exposes `readSetting`) in `buildBook` so KOnnotation preset changes on an open book apply immediately on export.
- Added fallback mapping in `Konnotation.resolveLabel` for raw preset color keys (`brown` to `kn_brown`, `grey` to `gray`, `lilac` to `purple`, `turquoise` to `cyan`, without conflating native `pink`).
- Normalized ISO-8601 `konnotation_installed_at` timestamps before comparing against KOReader space-separated `item.datetime`.
- Wrapped `runExport` and `exportDigest` in `xpcall` cleanup so `Handwritten.setExportSession(false)` and `Konnotation.setExportSession(false)` always run (and any open progress dialog closes) on error.
- Rejected 0-byte derived sticker PNGs during freshness checks and post-encode validation.
- Fixed the broken `#install` anchor link in `TUTORIAL.md` to target `README.md#installation`.

## [3.5.0-beta.1 to 3.5.0-beta.3] - 2026-12-25 to 2026-12-26

### Added

- **KOnnotation preset labels**: read-only loading of `konnotation.koplugin` presets (`format: 1`, bundled and `<DataDir>/konnotation/presets/` overrides). Resolves `category › label` on non-Legacy books (and highlights at or after `konnotation_installed_at`), with fallback to TomeDown aliases and built-in labels (`kn_brown` mapped to `Brown`).
- **KOnnotation sticker export**: discovers `figurinhas/` packs (`png`, `webp`, `svg`, `jpg`, `jpeg`, max 2 MB/file, 200 images/pack; loose user images under `minhas`; user packs override bundled packs). Adds **KOnnotation stickers** globally and per book (`Image`, `Hide`, `Raw text`) and **Stickers folder** (default `stickers`, up to 3 nested levels, migration, and cloud upload/cleanup).
- **Translations**: updated `de.po`, `es.po`, `fr.po`, `it.po`, and `pt_BR.po` for the new KOnnotation strings.

### Changed

- Placed KOnnotation sticker images between the highlight blockquote and context/notes across default, list-item, and editorial Markdown layouts.
- Bumped `hashBook` format version to `fmt:12`.
- Stripped sticker tokens from `00 - Reading Digest.md` and plain `.txt` exports.

[3.5.0-beta.4]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.5.0-beta.3...v3.5.0-beta.4
[3.5.0-beta.1 to 3.5.0-beta.3]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.4.1...v3.5.0-beta.3
