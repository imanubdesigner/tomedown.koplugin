# Highlight Styles & Frontmatter

Tomedown works with Obsidian, GitHub, Logseq, or any plain text viewer. Highlight and note formatting options live in **Tomedown → Settings → Notes & highlights**, frontmatter configuration lives in **Settings → Export → Frontmatter fields**, and you can override any of them for a single book in **Current book → Format & layout**.

## 6 Special highlight styles

Flag standout quotes with **Special Highlight** when selecting text in KOReader. In **Settings → Notes & highlights → Special highlight style**, choose:

1. **Callout (`[!highlight]`)**: Obsidian callout block.
2. **Alert (`[!IMPORTANT]`)**: GitHub-flavored alert box.
3. **Highlight (`==text==`)**: standard Markdown highlight.
4. **Highlight & Bold (`==**text**==`)**: highlighted and bold.
5. **Star & Bold (`⭐ **text**`)**: star badge next to bold text.
6. **Bold (`**text**`)**: clean bold text that works everywhere.

Enable **Every highlight is special** in **Settings → Notes & highlights** if you want *all* highlights to use your chosen style automatically.

<figure class="doc-device-figure">
  <img src="{{base}}/assets/img/docs-09-special-highlight-selection.svg" alt="Special Highlight button in KOReader text selection popup" width="463" height="647" loading="lazy" decoding="async" />
</figure>

### Promote or remove a Special Highlight anytime

You are never locked into your initial choice while reading. Tap any existing highlight on the page in KOReader to toggle its starred status right from the highlight popup:

- **Make special**: promotes a normal highlight into a **★ Special Highlight** so it adopts your chosen highlight style and appears in the *Special highlights showcase*.
- **Remove special**: converts a starred passage back into a standard highlight while keeping the quote and any attached personal note intact.

<figure class="doc-device-figure doc-device-figure-wide">
  <img src="{{base}}/assets/img/docs-09-special-highlight-make-special.svg" alt="Toggling Make special and Remove special on an existing highlight in KOReader" width="746" height="647" loading="lazy" decoding="async" />
</figure>

<div class="styles-showcase" data-reveal role="region" aria-label="Interactive 6 special highlight styles preview">
  <div class="showcase-tabs" role="tablist" aria-label="Special highlight styles">
    <button type="button" class="style-tab is-active" role="tab" id="style-tab-callout" aria-selected="true" aria-controls="style-pane-callout" data-style="callout">
      <span class="tab-badge">01</span>
      <code>[!highlight]</code>
      <span class="tab-label">Callout</span>
    </button>
    <button type="button" class="style-tab" role="tab" id="style-tab-alert" aria-selected="false" tabindex="-1" aria-controls="style-pane-alert" data-style="alert">
      <span class="tab-badge">02</span>
      <code>[!IMPORTANT]</code>
      <span class="tab-label">Alert</span>
    </button>
    <button type="button" class="style-tab" role="tab" id="style-tab-highlight" aria-selected="false" tabindex="-1" aria-controls="style-pane-highlight" data-style="highlight">
      <span class="tab-badge">03</span>
      <code>==text==</code>
      <span class="tab-label">Highlight</span>
    </button>
    <button type="button" class="style-tab" role="tab" id="style-tab-hl-bold" aria-selected="false" tabindex="-1" aria-controls="style-pane-hl-bold" data-style="hl-bold">
      <span class="tab-badge">04</span>
      <code>==**text**==</code>
      <span class="tab-label">Highlight &amp; Bold</span>
    </button>
    <button type="button" class="style-tab" role="tab" id="style-tab-star" aria-selected="false" tabindex="-1" aria-controls="style-pane-star" data-style="star">
      <span class="tab-badge">05</span>
      <code>⭐ **text**</code>
      <span class="tab-label">Star &amp; Bold</span>
    </button>
    <button type="button" class="style-tab" role="tab" id="style-tab-bold" aria-selected="false" tabindex="-1" aria-controls="style-pane-bold" data-style="bold">
      <span class="tab-badge">06</span>
      <code>**text**</code>
      <span class="tab-label">Bold</span>
    </button>
  </div>

  <div class="showcase-window">
    <div class="window-header">
      <div class="window-title">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/></svg>
        <span>Arthur Machen - The Three Impostors.md</span>
      </div>
      <span class="window-env">Obsidian Live Render</span>
    </div>

    <div class="window-content">
      <!-- 1. Callout -->
      <div class="style-pane is-active" role="tabpanel" id="style-pane-callout" aria-labelledby="style-tab-callout" data-pane="callout">
        <div class="obsidian-callout callout-highlight">
          <div class="callout-header">
            <svg class="callout-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><path d="M17 3a2.828 2.828 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5L17 3z"/></svg>
            <span class="callout-title">Highlight</span>
          </div>
          <p class="callout-body">“She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.”</p>
        </div>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>

      <!-- 2. Alert -->
      <div class="style-pane" role="tabpanel" id="style-pane-alert" aria-labelledby="style-tab-alert" data-pane="alert" hidden="until-found">
        <div class="obsidian-callout callout-alert">
          <div class="callout-header">
            <svg class="callout-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><circle cx="12" cy="12" r="10"/><line x1="12" y1="8" x2="12" y2="12"/><line x1="12" y1="16" x2="12.01" y2="16"/></svg>
            <span class="callout-title">Important</span>
          </div>
          <p class="callout-body">“She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.”</p>
        </div>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>

      <!-- 3. Highlight -->
      <div class="style-pane" role="tabpanel" id="style-pane-highlight" aria-labelledby="style-tab-highlight" data-pane="highlight" hidden="until-found">
        <blockquote class="obsidian-quote">
          <p><mark class="render-mark">She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.</mark></p>
        </blockquote>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>

      <!-- 4. Highlight & Bold -->
      <div class="style-pane" role="tabpanel" id="style-pane-hl-bold" aria-labelledby="style-tab-hl-bold" data-pane="hl-bold" hidden="until-found">
        <blockquote class="obsidian-quote">
          <p><mark class="render-mark"><strong>She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.</strong></mark></p>
        </blockquote>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>

      <!-- 5. Star & Bold -->
      <div class="style-pane" role="tabpanel" id="style-pane-star" aria-labelledby="style-tab-star" data-pane="star" hidden="until-found">
        <blockquote class="obsidian-quote">
          <p><span class="render-star" aria-hidden="true">⭐</span> <strong>She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.</strong></p>
        </blockquote>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>

      <!-- 6. Bold -->
      <div class="style-pane" role="tabpanel" id="style-pane-bold" aria-labelledby="style-tab-bold" data-pane="bold" hidden="until-found">
        <blockquote class="obsidian-quote">
          <p><strong>She had the feeling that he resented her presence in the country, and was anxious to replace her with a proprietor less poverty-stricken.</strong></p>
        </blockquote>
        <div class="quote-meta"><strong>p. 26</strong> — 14 Nov 2026 | 10:20</div>
      </div>
    </div>
  </div>
</div>

## Notes & highlights menu overview

All formatting controls for highlights, personal notes, chapter headings, page bookmarks, handwritten drawings, and book page modules are organized under **Settings → Notes & highlights** in KOReader:

<figure class="doc-device-figure">
  <img src="{{base}}/assets/img/docs-main-book-page-section-styles.svg" alt="Settings → Notes &amp; highlights full menu in KOReader" width="463" height="647" loading="lazy" decoding="async" />
</figure>

## Book page & Section styles

In **Settings → Notes & highlights → Book page**, you can configure the header layout and rich visual sections of every exported book note:

- **Book title in body**: includes `# Book Title` H1 and `### by Author · *Series (#N)*` H3 at the start of the body.
- **Book cover**: extracts the book's full-color cover into `covers/` and embeds it at the top of the book note and in `00 - Index.md`.
- **Overview style**: pick how the highlights count and star metrics look:
  - **Inline / Heading**: `### **14 highlights · ★ 2 special**` (default).
  - **Classic blockquote**: `> **14 highlights · ★ 2 special**`.
  - **Callout ([!summary])**: `> [!summary] Overview` box.
  - **Table**: compact Markdown summary table.
- **Reading dashboard**: embeds a `> [!book]` dashboard at the top of the note with Status, 5-star Rating, Reading dates (`10 Nov 2026 → 16 Nov 2026`), and a link back to `00 - Index.md`.
- **Book synopsis** & **Synopsis display**: extracts the EPUB description into a `> [!abstract]- Synopsis` section (**Collapsed** by default, or **Expanded**).
- **Tags in body**: appends `#tag1 #tag2` clickable hashtags directly below the header.
- **Special highlights showcase**: generates a collapsible `> [!highlight]- ★ Special highlights (N)` section showcasing your starred quotes at the top.
- **Section styles ▸**: opens the dedicated visual style submenu:
  - **Harmonize book styles**: master toggle to apply a single unified visual style (**Book style**: *Minimal symbols*, *Emoji*, *Code badges*, or *Editorial*) across your book note header modules. `00 - Index.md` and `00 - Reading Digest.md` have their own **Follow book style** switches (both on by default).
  - When **Harmonize book styles** is off, you can configure **Dashboard style**, **Synopsis style**, **Tags style**, and **Showcase style** individually.

<figure class="doc-device-figure doc-device-figure-wide">
  <img src="{{base}}/assets/img/docs-10-book-page-section-styles.svg" alt="Settings → Notes &amp; highlights → Book page &amp; Section styles menus in KOReader" width="746" height="647" loading="lazy" decoding="async" />
</figure>

## Handwritten notes & Stylus drawings

If your device supports a stylus (e.g. Kindle Scribe, Kobo Sage/Elipsa, Android e-ink, or via KOReader's `pencil.koplugin`), Tomedown extracts handwritten annotations from your `.sdr` directory when **Settings → Notes & highlights → Handwritten notes** is enabled:

- Point-sequence pen strokes are converted to crisp **SVG** vector files. Raster drawings (for example pencil PNGs) are kept as PNG.
- Drawings are saved into the `drawings/` folder inside your vault (customizable via **Settings → Export → File names & folders → Drawings folder**).
- Drawings are embedded with standard Markdown syntax (`![Handwritten note · p. X](drawings/...)`) and receive permanent block IDs (`^hl-xxxxxxxx`).

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">KOReader InkAway · Obsidian vector SVG</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/handwritten-note-inkaway.webp" alt="InkAway handwritten margin sketch in KOReader exported as a crisp vector SVG card in Obsidian with block ID and Handwritten note metadata" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Handwritten InkAway strokes drawn in KOReader alongside the exported vector SVG and <code>✍️ Handwritten note</code> metadata in Obsidian.</figcaption>
</figure>

## Ink Away boards & Obsidian Canvas

When `ink-away.koplugin` is loaded in KOReader, **Settings → Notes & highlights → Board in note** (and **Current book → Format & layout → Notes & highlights → Board in note**) exports your book's Ink Away board alongside your highlights:

- **Board section** *(default)* appends a `# 📌 Board` section at the end of the book note with passages (linked via `[[#^hl-...]]` block IDs when enabled in Obsidian Markdown), titles, sticky notes, red-string connections, images, and loose sketches (`Sketch`). Switch to **Inline with highlights** to place board items inline.
- **Export Obsidian .canvas** generates a JSON Canvas 1.0 file alongside the `.md` (unlocking **Off (Canvas only)** when you want the board only on the canvas), preserving Ink Away coordinates (`0.5×` to `2×` scale), colors, connections (*Facing sides* or *Top pins*), handwriting SVGs, and vault subfolder links (**Folder inside the vault**, auto-detected from `.obsidian` when empty).
- With **Keep my notes** enabled, 3-way canvas merging preserves your manual Obsidian card positions, sizes, colors, text edits, custom nodes/edges, and deletions across re-exports and cloud syncs.

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Exported Ink Away .canvas</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/inkaway-board-canvas.png" alt="Ink Away board exported to Obsidian JSON Canvas showing linked passage cards, a handwritten yellow sticky note SVG, and connecting edges" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Ink Away board rendered in Obsidian as a native <code>.canvas</code> with linked passage cards, handwritten sticky note SVG, and connecting edges.</figcaption>
</figure>

<figure class="doc-device-figure doc-device-figure-wide">
  <img src="{{base}}/assets/img/docs-33-board-section.svg" alt="Board in note and Obsidian .canvas settings submenu in KOReader" width="746" height="647" loading="lazy" decoding="async" />
</figure>

## Area snapshots (equations, figures & regions)

For equations, diagrams, or any region that does not extract cleanly as text, Tomedown exports crisp full-colour PNGs into `snapshots/` (customizable via **Settings → Export → File names & folders → Snapshots folder**):

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · PDF equation snapshots</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/snapshots-clean.png" alt="PDF math equations exported as crisp PNG snapshots inside an Obsidian note" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Math equations exported as high-DPI PNG snapshots inside Obsidian, paired with page metadata and personal notes.</figcaption>
</figure>

### Capture area snapshot

Draw a selection rectangle directly on any **PDF, DjVu, CBZ, or EPUB** page, drag inside to move it, or drag corners and edges to resize, then tap **Capture** or **Capture + Note**. On PDF/DjVu/CBZ pages, regions are rendered at up to 4× DPI; on EPUBs, the clean page region is saved into `.sdr` and copied into `snapshots/` on export.

<figure class="doc-device-figure">
  <img src="{{base}}/assets/img/docs-31-capture-snapshot-in-action.svg" alt="Zotero-style Capture area snapshot rectangle selector in KOReader" width="463" height="647" loading="lazy" decoding="async" />
</figure>

### In-reader menu, gesture & per-highlight toggle

Launch **Tomedown → Capture area snapshot** right below **Export this book**, or bind **Tomedown: Capture area snapshot** under *Gesture manager → Reader*. On PDF/DjVu/CBZ books, you can also tap **Snapshot** in the text selection menu or quick edit popup to force any individual highlight to export as a PNG.

<figure class="doc-device-figure">
  <img src="{{base}}/assets/img/docs-32-current-book-capture-area-snapshot.svg" alt="Tomedown menu with Capture area snapshot in KOReader" width="463" height="647" loading="lazy" decoding="async" />
</figure>

### Area snapshots modes

Choose between **Manual only** *(default — normal highlights remain clean text)*, **Auto (areas & equations)**, or **All PDF highlights** globally under *Settings → Notes & highlights → Area snapshots*, or override per book under *Current book → Format & layout → Notes & highlights*.

<figure class="doc-device-figure doc-device-figure-wide">
  <img src="{{base}}/assets/img/docs-30-pdf-area-snapshots.svg" alt="Settings → Notes &amp; highlights and Area snapshots submenu in KOReader" width="746" height="647" loading="lazy" decoding="async" />
</figure>

## Personal notes format, details, chapters & context

In **Settings → Notes & highlights**:

- **Personal notes format**: choose **Inline** *(default: italic for brief plain notes, clean roman text with preserved sub-lists and Markdown for rich/multi-line notes)*, **Callout (`[!note]`)** *(dedicated note callout below the quote in Obsidian)*, or **Footnotes** *(collected as `[^1]` at the end of the file)*.
- **Highlight details**: choose **Page and date** (`- **p. 15** · 16 Nov 2026 | 10:20`), **Page only**, **Date only**, or **None**.
- **Chapter headings**: choose **Heading 1 (`#`)**, **Heading 2 (`##`)**, **Heading 3 (`###`)**, or **None (continuous list)**.
- **Highlight context**: on reflowable books (EPUB, FB2, MOBI…), extracts the words right before and after your highlight and adds a `- **Context:** *…*` line below the quote.
- **Highlight color & Color aliases**: appends the highlight's colour (`· Yellow`) or a custom semantic alias configured in **Color aliases** (e.g. `Yellow → Key idea`, `Blue → Question`) to the metadata line.
- **Highlight separator**: separates consecutive highlights with **None** *(default)*, **Line (`---`)**, **Dots (`· · ·`)**, **Editorial + Dots (`· · ·`)**, or **Editorial + Line (`---`)**.
- **List-item highlights**: off by default; exports each highlight as a blockquote list item (`> - …`) with colour tags outside italics and nested `Context:` / `Note:` sub-items so plain Obsidian Dataview queries can filter highlights by tag.
- **Link IDs on highlights**: appends a stable `^hl-xxxxxxxx` block ID at the end of each quote so Obsidian can link to or embed a single highlight.

> **Tip:** Want your semantic labels to appear **inside KOReader's highlight menu** while reading as well? You can rename the displayed labels (keeping internal keys like `"yellow"`, `"blue"`, etc. untouched) with a KOReader user patch on `ReaderHighlight.highlight_colors` (see [ImSoRight's patch](https://github.com/ImSoRight/KOReader.patches/blob/main/2-customize-highlight-colors.lua) and [Discussion #61](https://github.com/imanubdesigner/tomedown.koplugin/discussions/61)). Tomedown automatically inherits custom KOReader color names as a fallback (with **Color aliases** taking precedence if set). *(Android note: if KOReader's patch manager crashes on the F-Droid build, use the official GitHub APK.)*

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Inline personal note</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/note-inline-context.webp" alt="Quote in Obsidian followed by an inline Note bullet with preserved nested sub-bullets and inline code" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Default <strong>Inline</strong> note format preserving nested bullets, bold text, and inline code right under the citation.</figcaption>
</figure>

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Personal note callout</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/note-callout.webp" alt="Quote in Obsidian followed by page and date metadata and a [!note] Personal note callout with nested bullets and inline code" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Multi-line personal note rendered with <strong>Callout ([!note])</strong> below the citation.</figcaption>
</figure>

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Footnotes format</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/footnote_obsidian.webp" alt="Obsidian note showing personal notes cleanly formatted as footnotes at the bottom of the file" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Personal notes grouped at the bottom of the document as clickable <code>[^1]</code> footnotes.</figcaption>
</figure>

<figure class="doc-specimen">
  <div class="doc-specimen-mat">
    <div class="doc-specimen-head">
      <span class="doc-specimen-label">Obsidian · Sentence context</span>
    </div>
    <div class="doc-specimen-viewport">
      <img src="../../../assets/obsidian/hightlights_context.webp" alt="Obsidian note showing sentence context extracted around the highlighted passage" loading="lazy" decoding="async" />
    </div>
  </div>
  <figcaption>Surrounding words captured automatically via <code>- **Context:** *…*</code>.</figcaption>
</figure>

## Frontmatter fields & custom properties

In **Settings → Export → Frontmatter fields**, you can:

- Toggle YAML frontmatter on or off (*Include YAML frontmatter*).
- Show or hide individual fields (`cover`, `series`, `language`, `pages`, `exported`, `highlights`, `special`, `status`, `progress`).
- Enable **Custom fields** and tap **Custom frontmatter fields…** to add your own `key: value` properties (e.g. `type: book` or `vault: reading`).
- Set a **Frontmatter key order…** (comma-separated list of keys).

<div class="spotlight doc-spotlight" role="region" aria-label="Frontmatter fields and custom key order in KOReader">
  <div class="spotlight-tabs" role="tablist" aria-label="Frontmatter menus">
    <button type="button" class="spotlight-tab is-active" role="tab" aria-selected="true" aria-controls="fm-fields-slide" id="tab-fm-fields">
      <span class="spotlight-tab-num">01</span>
      <span class="spotlight-tab-text">
        <strong>Frontmatter fields</strong>
        <span class="spotlight-tab-sub">Toggle keys &amp; custom properties</span>
      </span>
    </button>
    <button type="button" class="spotlight-tab" role="tab" aria-selected="false" aria-controls="fm-order-slide" id="tab-fm-order">
      <span class="spotlight-tab-num">02</span>
      <span class="spotlight-tab-text">
        <strong>Custom key order</strong>
        <span class="spotlight-tab-sub">Reorder YAML properties</span>
      </span>
    </button>
  </div>
  <div class="spotlight-stage">
    <figure class="spotlight-slide is-active" id="fm-fields-slide" role="tabpanel" aria-labelledby="tab-fm-fields">
      <div class="doc-device-figure">
        <img src="{{base}}/assets/img/frontmatter-fields-kindle.svg" alt="Settings → Export → Frontmatter fields submenu in KOReader" width="463" height="647" loading="lazy" decoding="async" />
      </div>
      <figcaption class="spotlight-caption">Toggle individual YAML keys and enable custom frontmatter properties.</figcaption>
    </figure>
    <figure class="spotlight-slide" id="fm-order-slide" role="tabpanel" aria-labelledby="tab-fm-order">
      <div class="doc-device-figure doc-device-figure-wide">
        <img src="{{base}}/assets/img/frontmatter-key-order-kindle.svg" alt="Frontmatter custom key order dialog in KOReader" width="746" height="648" loading="lazy" decoding="async" />
      </div>
      <figcaption class="spotlight-caption">Customize the exact order of YAML frontmatter keys across your notes.</figcaption>
    </figure>
  </div>
</div>

## Per-book overrides

Inside an open book, go to **Tomedown → Current book → Format & layout** to override any formatting option (**Export format**, **Markdown style**, **Notes & highlights**, **Book page**, **Section styles**, or **YAML frontmatter**) for **that book only**—every option defaults to *Follow global setting*. Tap **Reset to global style settings** anytime to return to your library defaults.
