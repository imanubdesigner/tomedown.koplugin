# Frequently asked questions

- [General](#general)
- [Files, formats & tags](#files-formats-tags)
- [Notes & sync](#notes-sync)
- [Updates & help](#updates-help)

## General

### Do I need a cloud account or Obsidian?

No. Tomedown writes plain `.md` (or `.txt`) files directly to a folder on your device, and that works completely offline. Cloud upload (WebDAV, Dropbox, FTP) and Obsidian are optional.

### Which devices does it run on?

Anywhere KOReader runs (Kindle, Kobo, Android, PocketBook…). The plugin is plain Lua and touches no hardware.

### Does Tomedown support stylus and handwritten notes?

Yes. On devices supporting a pen or stylus (Kindle Scribe, Kobo Sage/Elipsa, Android e-ink, or via KOReader's `pencil.koplugin`), Tomedown extracts pen drawings from `.sdr` folders, renders vector point sequences into scalable SVG images, and embeds them directly in your notes inside the `drawings/` folder (configured in **Settings → Export → File names & folders → Drawings folder**).

### Can I capture equations, figures, or page areas as PNG snapshots?

Yes. Open **Tomedown → Capture area snapshot** (or bind **Tomedown: Capture area snapshot** under *Gesture manager → Reader*) to draw, move, and resize a Zotero-style selection rectangle on **PDF, DjVu, CBZ, or EPUB** pages and save it as a PNG in `snapshots/`. On PDFs you can also force any highlight to export as a PNG via the **Snapshot** toggle in the highlight menu, or set **Settings → Notes & highlights → Area snapshots** to **Manual only** *(default)*, **Auto (areas & equations)**, or **All PDF highlights**.

### Can Tomedown export Ink Away boards and Obsidian Canvas files?

Yes. Whenever `ink-away.koplugin` is loaded in KOReader, **Settings → Notes & highlights → Board in note** (and its per-book mirror under **Current book → Format & layout → Notes & highlights**) appears automatically. By default it exports passages, titles, sticky notes, red-string connections, images, and sketches into a `# 📌 Board` section at the end of the book note (or inline with highlights). Turn on **Export Obsidian .canvas** to also generate a JSON Canvas 1.0 file alongside the `.md` (or pick **Off (Canvas only)**), with 3-way merging that keeps your manual Obsidian layout, colors, and edits intact across re-exports.

### Can I backup and restore my Tomedown configuration?

Yes. In **Settings → Export**, tap **Export settings to file** to save a snapshot of all your settings to `tomedown_settings_backup.lua`. You can restore your configuration at any time using **Restore settings from backup…**.

### Can I delete all backup copies across my entire library?

Yes, but read this first. **Settings → Export → Backup copies → Delete all backup copies…** removes every backup file next to your notes with a single confirmation. That includes the safety snapshots (`.bak.1` to `.bak.3`) **and** the *Saved notes* (`.bak`).

A *Saved notes* copy is created when you turn *Keep my notes* off for a book, and it can be the only place your personal notes still exist. Your current exported notes are not touched.

To clear only the safety snapshots, open each book's **Current book → Backup copies** and delete them one by one.

### Is it free and open source?

Yes. Tomedown is free software licensed under the GNU AGPL-3.0, with no telemetry and no lock-in.

## Files, formats & tags

### Where do the files go?

By default into `clipboard/tomedown` inside KOReader's data folder: one file per book, plus `00 - Index.md` (and `00 - Reading Digest.md` when exported). You can change the folder in **Settings → Export → Local folder** (see [Menu & Settings](settings.md)).

### What happens if I switch between `.md` and `.txt`?

In **Settings → Export → Export format**, you can pick **Markdown (.md)**, **Plain text (.txt)**, or **Both (.md and .txt)**. When you switch formats, Tomedown automatically manages and cleans up the files on the next export so you do not end up with stale duplicates.

### Why do my EPUB tags look cleaner in `00 - Index.md`?

Tomedown automatically splits Calibre/EPUB subject facets (like `Fiction -- Mystery & Detective`) into clean individual tags and stacks them as compact `#tag` pills so the index table stays tidy.

### Can I customize highlight styles or frontmatter for just one book?

Yes. Open the book, go to **Tomedown → Current book → Format & layout**, and override export format, Markdown style, personal notes format, highlight details, chapter headings, context, book cover, page bookmarks, handwritten notes, area snapshots, or **Book page** sections (including **Section styles** and **Frontmatter fields**) for that book alone.

### Can I export only certain selected books?

Yes. Tap **Tomedown → All books → Select books…** to open an interactive checklist of all books in your library. You can select or deselect individual books, check the total count, and tap **Export selected** to export only those volumes.

### What is Export all books again?

**Export all books again…** inside **Tomedown → All books** regenerates the generated block of every book note using KOReader's stored reading history; when **Keep my notes** is enabled, your personal notes zones are preserved. It is the easiest way to restore notes if a file was deleted by mistake on your computer or if a vault sync went wrong.

## Notes & sync

### Will an export overwrite what I wrote in a note?

Not if **Keep my notes** is turned on (for all books in **Settings → My notes → Keep my notes for all books**, or per book in **Current book → Keep my notes in this book**). The next export folds new highlights into the existing file, preserves your personal notes and inline comments below quotes, and keeps rotating backup copies (`.bak`, `.bak.1`–`.bak.3`). See [Keep my notes](keep-my-notes.md).

### How does Tomedown protect my notes with backup copies?

Tomedown maintains two types of backups right next to your note:
1. **Saved notes (`.bak`)**: when you turn off *Keep my notes* for a book, Tomedown parks your zoned file with your personal notes in `.bak`. It is restored automatically when you turn Keep my notes back on.
2. **Safety copies (`.bak.1`, `.bak.2`, `.bak.3`)**: when an external edit from Obsidian conflicts or a file rewrite occurs, safety snapshots are automatically rotated.

Inside any book, tap **Tomedown → Current book → Backup copies** to view timestamps, file sizes, or delete obsolete copies safely.

```text
Current book
└── Backup copies
    ├── Saved notes      → file .bak   (preserved personal notes)
    ├── Latest snapshot  → file .bak.1 (latest emergency snapshot)
    └── Snapshot 2       → file .bak.2 (previous snapshot in rotation)
```

### What does Re-upload all files do?

If you configure cloud upload (WebDAV, Koofr, Dropbox, FTP), **Settings → Cloud upload → Re-upload all files…** re-examines every local note and uploads any missing or newer files to your cloud server without needing to trigger a full re-export.

### Can I delete obsolete tags across my entire library?

Yes. Open any book, tap **Current book → Book info → Tags → Delete tags…**, and Tomedown will display a clean grid of all tags used across your library. Tapping a tag removes it from every managed book's keywords automatically.

### What happens if I export while offline?

The local export always succeeds. If cloud upload is enabled, the modified files wait in a pending list and upload automatically the next time KOReader connects to Wi‑Fi.

### Which Remotely Save sync direction should I pick?

Leave it on *Bidirectional*. The [Sync direction](sync-direction.md) page explains all five options.

### I already use AnnotationSync. Will they conflict?

No. Tomedown inherits your configured cloud server from KOReader's *Cloud storage*, never touches AnnotationSync's `<md5>.json` files, and only reads `.sdr` folders.

## Updates & help

### How do I update the plugin?

Open **Tomedown → Settings → App & updates → Check for updates** right inside KOReader. You can also switch **Release channel** to **Beta** or install manually from [GitHub Releases](https://github.com/imanubdesigner/tomedown.koplugin/releases).

### Something does not work

Open an [issue](https://github.com/imanubdesigner/tomedown.koplugin/issues) or ask in [Discussions](https://github.com/imanubdesigner/tomedown.koplugin/discussions).
