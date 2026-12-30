# Changelog

All notable changes to Tomedown are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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

[3.5.0]: https://github.com/imanubdesigner/tomedown.koplugin/compare/v3.4.1...v3.5.0
