# Style compatibility

Tomedown writes the same notes in three Markdown styles. Pick the one your app understands; a few options only exist, or look their best, in one style.

Set it globally in **Settings → Export → Markdown style**, or for one book in **Current book → Format & layout → Markdown style**. The **Plain text (.txt)** format ignores the style entirely: no YAML, no HTML.

## Which style should I pick?

| You use | Pick | Why |
|---|---|---|
| Obsidian | **Obsidian** (default) | Wikilinks, callouts, block IDs, collapsible sections, Dataview. |
| GitHub, MarkText, Typora, VS Code | **Standard (GitHub / HTML)** | Plain `[Title](file.md)` links and headings; keeps `<details>` and `<img>`. |
| Zettlr, Pandoc, Logseq, iA Writer, strict CommonMark pipelines | **CommonMark (no HTML)** | Zero HTML tags, compact covers, nested-list index. |

Not sure? Start with **Standard**. It reads well almost everywhere. Switch to **Obsidian** later to unlock links, callouts and block IDs.

**How to read the tables below:** *Yes* = written as designed. *Fallback* = Tomedown automatically writes a simpler equivalent. *No* = not available in that style.

## Links and structure

| Feature | Obsidian | Standard | CommonMark |
|---|---|---|---|
| Links to book notes | Yes: `[[Book]]` wikilinks | Fallback: `[Title](Book.md)` | Fallback: `[Title](Book.md)` |
| Header modules (dashboard, synopsis, overview, showcase) | Yes: callouts such as `> [!book]` | Fallback: headings (`### Reading dashboard`) | Fallback: headings |
| Foldable synopsis | Yes: collapsible callout | Yes: HTML `<details>` | Fallback: `### § Book synopsis` plus blockquote, expanded or short preview |
| Index table | Yes: multi-column table with wikilinks | Fallback: bullet list separated by `---` (or 2-column cover + details table when covers are on) | Fallback: nested Markdown lists |
| Reading digest | Yes: wikilinks to each book note | Fallback: standard links | Fallback: standard links, no HTML |
| Inline HTML (`<details>`, `<img>`, `<br>`, `<hr>`, `&nbsp;`) | May appear | May appear | Never emitted |

## Highlights and notes

| Feature | Obsidian | Standard | CommonMark |
|---|---|---|---|
| Special highlight: Callout `[!highlight]` | Yes | Fallback: Bold (`**text**`) | Fallback: Bold (`**text**`) |
| Special highlight: Alert `[!IMPORTANT]` | Yes (also renders as a GitHub alert if published in Obsidian style) | Fallback: Bold (`**text**`) | Fallback: Bold (`**text**`) |
| Special highlight: `==text==` and `==**text**==` | Yes | Fallback: Bold (`**text**`) | Fallback: Bold (`**text**`) |
| Special highlight: Bold, Star & Bold | Yes | Yes | Yes |
| Every highlight is special | Yes | No (disabled) | No (disabled) |
| Link IDs (`^hl-xxxxxxxx`) and embeds (`![[Book#^hl-…]]`) | Yes | No: IDs omitted | No: IDs omitted |
| Personal notes: Inline | Yes | Yes | Yes |
| Personal notes: Callout `[!note]` | Yes | Fallback: inline | Fallback: inline |
| Personal notes: Footnotes `[^1]` | Yes | Yes on GitHub and most editors | Emitted as `[^1]` (depends on parser, e.g. Pandoc and Zettlr support it; strict CommonMark does not) |
| Overview style: Inline / Heading, Classic blockquote | Yes | Yes | Yes |
| Overview style: Callout `[!summary]` | Yes | Fallback: classic blockquote (`> **headline**`) | Fallback: classic blockquote (`> **headline**`) |
| Overview style: Table | Yes | Yes | Emitted as a pipe table (depends on parser; not in core CommonMark) |
| Highlight separators (None, Line, Dots, Editorial) | Yes | Yes | Yes |
| Highlight details, context, colour and aliases | Yes | Yes | Yes |
| List-item highlights (`> - …`) | Yes | Valid Markdown | Valid Markdown |
| Dataview queries | Yes, with the Dataview plugin | No | No |
| `#tag` hashtags in the body | Clickable tags | Plain text | Plain text (Logseq makes them tags) |

## Covers, images and metadata

| Feature | Obsidian | Standard | CommonMark |
|---|---|---|---|
| Book cover | `<img>` tag (`400×533` box, `800×1200` JPEG). Needs Obsidian 1.8.1 or newer. | `<img>` tag (width `240`, `800×1200` JPEG) | `![Title](covers/…)`, compact `260×390` JPEG |
| Handwritten notes (SVG or PNG) and area snapshots (PNG) | Yes: standard image syntax | Yes | Yes |
| KOnnotation preset labels (`category › label`) | Yes (when `konnotation.koplugin` presets exist) | Yes | Yes |
| KOnnotation stickers (*Image* / *Hide* / *Raw text*) | Yes (`<img width="48">` in *Image* mode) | Yes (`<img width="48">` in *Image* mode) | Yes (`![alt](path)` in *Image* mode, no HTML) |
| Ink Away board in note (`# 📌 Board` / inline) | Yes (with `[[#^hl-…]]` block links when block IDs are on) | Yes (plain links/text, no `^hl-` IDs) | Yes (plain links/text, no HTML) |
| Ink Away Obsidian `.canvas` (JSON Canvas 1.0) | Yes (alongside `.md`, optional) | Same `.canvas` file (quote links target Obsidian) | Same `.canvas` file (not written in `.txt`) |
| YAML frontmatter | Yes: shown as Properties | Yes: shown as a table on GitHub | Yes (Zettlr and Pandoc read it) |
| Tags display: Collapsible (`<details>`) | Yes | Fallback: First 3 (+N) | Fallback: First 3 (+N) |

Switching a book between styles re-extracts the cover at the right size on the next export.

## Fallback rules

These happen automatically. You never need to change a setting by hand to avoid broken output.

- Picking **Standard** or **CommonMark** replaces callouts with headings, wikilinks with `[Title](file.md)`, and drops `^hl-` IDs.
- Obsidian-only special highlight styles (*Callout `[!highlight]`*, *Alert `[!IMPORTANT]`*, *Highlight `==text==`*, and *Highlight & Bold*) fall back to **Bold (`**text**`)**.
- Obsidian-only options (*Callout `[!summary]`* in Overview style, *Callout `[!note]`* in Personal notes format, *Link IDs on highlights*) fall back to universal Markdown or become unavailable, and *Every highlight is special* and *Index links* are disabled.
- **CommonMark** additionally removes every HTML tag from book notes, the index and the digest.
- Foldable choices in *Synopsis display* become *Expanded* or *Short preview* in CommonMark.
- With **Plain text (.txt)**, the Markdown style setting is disabled.

## What needs an Obsidian plugin

| Feature | Plugin |
|---|---|
| Dataview queries over highlights | Dataview |
| Sync of the vault between devices | Obsidian Sync or the [bridge options](OBSIDIAN_SYNC.md) |
| Merging your edits with new exports | None. Needs *Keep my notes* on; see [Keep my notes](keep-my-notes.md). |
