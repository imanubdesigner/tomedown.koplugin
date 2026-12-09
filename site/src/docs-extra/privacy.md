# Privacy Policy

Tomedown is built around a simple principle: your reading life belongs to you. Neither this website nor the KOReader plugin collects personal data, behavioral analytics, or tracking identifiers.

## No cookies, no tracking

This website does **not** use cookies (neither first-party nor third-party), and does **not** load analytics scripts, advertising pixels, or fingerprinting tools. The only value it keeps in your browser is your light/dark theme choice, stored in `localStorage` under the key `tomedown-theme`. It stays on your device and is not a tracking identifier.

## Hosting & external requests

- **Static hosting**: this site is served as static HTML, CSS, and JavaScript files (via GitHub Pages). Like any web server, the hosting provider may process standard technical connection logs (such as IP address and user-agent) according to its own privacy policy.
- **Release & changelog lookup**: on the [Download]({{base}}/download/) and [Changelog]({{base}}/changelog/) pages, your browser fetches public release metadata directly from the GitHub Releases API (`api.github.com/repos/imanubdesigner/tomedown.koplugin/releases`) so you always see the latest version and release notes. No personal information is sent by Tomedown.

## The Tomedown KOReader plugin

The plugin itself runs **100% locally** on your e-reader:

- **Zero telemetry**: Tomedown never phones home, never collects usage statistics, and never sends crash reports.
- **Local-first exports**: highlights, notes, covers, and `00 - Index.md` are written straight to your device storage.
- **Optional network actions**: network traffic occurs only if you explicitly enable Cloud upload (to the WebDAV, Dropbox, or FTP destination you configured in KOReader; Koofr and Nextcloud work through WebDAV), tap **Check for updates**, or turn on **Check for updates in background** (off by default).
- **Phone pairing (optional)**: if you tap **Setup cloud via phone (QR)…**, Tomedown starts a temporary web server on your e-reader with a one-time link that your phone opens over your local Wi-Fi. It uses plain HTTP, so the credentials you type on the phone travel unencrypted on that network. Use it only on a network you trust, or enter the details on the e-reader instead.

## Questions

If you have any questions about privacy or how Tomedown handles your files, open an issue on [GitHub](https://github.com/imanubdesigner/tomedown.koplugin/issues).
