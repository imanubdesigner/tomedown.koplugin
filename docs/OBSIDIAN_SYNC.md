# Using Tomedown with Obsidian Sync

Obsidian Sync only syncs files that pass through an official Obsidian client (the app, or Obsidian Headless), so your e-reader cannot send files to it directly. The solution is a **bridge**: Tomedown uploads your notes to
a cloud folder, something on your computer keeps that folder and a folder inside your vault
identical, and Obsidian Sync then spreads the vault to your other devices.

![How your notes travel: e-reader, cloud folder, bridge, vault, Obsidian Sync](../assets/obsidian/obsidian-sync-overview.svg)

The bridge must work **in both directions**. With **Keep my notes** turned on and cloud upload configured, Tomedown reads the copy of each note from the cloud before every export and merges your Obsidian edits with the new highlights. Keep my notes is **off by default**: with it off, every export overwrites the note and never reads the cloud copy, so edits made in Obsidian are lost whichever bridge you use. If the bridge only copied cloud → vault, your notes would never reach the cloud copy and the next export could
overwrite them.

![One-way bridge loses your notes, two-way bridge keeps them](../assets/obsidian/obsidian-sync-two-way.svg)

## Pick your path

|                                      | Who it is for                                                                                                   | Needs a terminal? |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------- | ----------------- |
| **Path 1: your cloud's desktop app** | Koofr or Nextcloud users with a Windows, macOS or Linux computer. The easiest.                                  | No                |
| **Path 2: a plugin inside Obsidian** | Any cloud with WebDAV (Koofr, Nextcloud, ownCloud, Synology). Also works from a phone.                          | No                |
| **Path 3: rclone**                   | Dropbox, Google Drive or FTP users, advanced users, or anyone who wants conflicting versions kept side by side. | Yes               |

![Flowchart to choose between Path 1, Path 2 and Path 3](../assets/obsidian/obsidian-sync-choose-path.svg)

If you are not sure, start with Path 1. Dropbox and Google Drive apps usually cannot sync a folder
of your choice, and those services have no WebDAV, so for them use Path 3.

**Set up the bridge on one device only.** Two devices writing the same notes into the vault at the
same time create conflicts.

## Before you start (all systems)

1. If you want to write in your notes from Obsidian, turn on **Settings → My notes → Keep my notes for all books** in Tomedown (or **Current book → Keep my notes in this book** for single books). Leave **Bring in edits made in Obsidian** on (it is on by default). See [Keep my notes](keep-my-notes.md).
2. In Tomedown, set up the cloud destination you want (WebDAV, Nextcloud, Koofr, Dropbox or FTP)
   and choose a dedicated remote folder, for example `Tomedown` (Path 2 uses a slightly different
   name, see below). Run one export, and check that the files appear in your cloud.
3. In Obsidian, create a folder called `Tomedown` inside your vault.
4. Back up your vault (copy the vault folder somewhere else). Do this once, before the first sync.
   If you have been copying Tomedown files into the vault by hand, this matters even more: the first
   sync compares both sides.
5. Find the folder on disk: in Obsidian's file list, right-click `Tomedown` and choose
   *Show in system explorer* (Windows, Linux) or *Reveal in Finder* (macOS). Keep that window open, you will need its path.

![Which cloud folder is connected to which vault folder](../assets/obsidian/obsidian-sync-folders.svg)

Typical vault paths: `C:\Users\You\Documents\MyVault` (Windows), `/Users/you/Documents/MyVault` (macOS),
`/home/you/Documents/MyVault` (Linux).

## Path 1: your cloud's desktop app

Both apps below keep a cloud folder and a local folder identical in both directions, run in the
background and need no commands. You connect your cloud's `Tomedown` folder to the
`Tomedown` folder inside your vault.

### Windows

1. Install the desktop app of your cloud: [Koofr](https://koofr.eu/desktop-apps/) or the
   [Nextcloud Desktop client](https://nextcloud.com/install/#install-clients).
2. Sign in.
3. **Koofr:** open the app, click *Syncs*, then *Create new*. Choose the vault's `Tomedown` folder
   as the folder on your computer and your cloud's `Tomedown` folder as the folder on Koofr.
   **Nextcloud:** *Add Folder Sync Connection*, choose the vault's `Tomedown` folder as the local
   folder and your cloud's `Tomedown` folder as the remote one.
4. Do not sync your whole `C:` drive or system folders.

### macOS

1. Install the Koofr or Nextcloud desktop app (links above).
2. On recent versions of macOS the system may block a downloaded app the first time. Open
   *System Settings → Privacy & Security* and click *Open Anyway*.
3. Create the sync exactly as in the Windows steps: local folder = the vault's `Tomedown` folder,
   cloud folder = your cloud's `Tomedown` folder.

### Linux

1. Install the Koofr or Nextcloud desktop client for Linux from their websites or from your
   distribution's package manager.
2. Create the sync as in the Windows steps: local folder = the vault's `Tomedown` folder,
   cloud folder = your cloud's `Tomedown` folder.
3. On some desktops (for example GNOME) there may be no tray icon; the sync still runs.

### Then

Keep Obsidian Sync active on that computer (Obsidian open). From now on: export on the e-reader,
the cloud app brings the files into the vault, and Obsidian Sync takes them to your other devices.
If both sides change the same note between two syncs, most sync apps keep both versions; check for a
duplicate with a "conflict" name and keep the one you want.

## Path 2: a plugin inside Obsidian

The steps are the same on Windows, macOS, Linux, iOS and Android.

The community plugin **Remotely Save** syncs a vault with a WebDAV server (Nextcloud, Koofr, Synology and others).
Koofr's WebDAV works with an app password; check Koofr's WebDAV help page for the address.
If you only use Koofr, a Koofr-specific community plugin called *Koofr Sync* also exists
(not tested for this guide).

1. In Obsidian: *Settings → Community plugins → Browse*, search **Remotely Save**, install and enable it.
2. In its settings choose **WebDAV** and enter the address, username and password of the same cloud account Tomedown uses.
3. Remotely Save stores a vault in a sub-folder named after the vault. In Tomedown set the remote folder to
   `<VaultName>/Tomedown` (for a vault called `MyVault`: `MyVault/Tomedown`), then export again so the
   files are uploaded to the new folder.
4. Because Obsidian Sync already handles the rest of your vault, tell Remotely Save to skip everything
   except the Tomedown folder: in *Paths to ignore* enter `^(?!Tomedown($|/)).*`
   (the BYOC fork also has *Paths to allow*).
   If `Tomedown` lives inside another folder (e.g. `Reading/Tomedown`), also keep the parent folder reachable so Remotely Save does not skip it before reaching `Tomedown`:
   `^(?!Reading/?$|Reading/Tomedown($|/)).*` (for deeper nesting like `A/B/Tomedown`, list each ancestor: `^(?!A/?$|A/B/?$|A/B/Tomedown($|/)).*`), and set Tomedown's remote folder to `<VaultName>/Reading/Tomedown`.
   Try this on a copy of the vault first.
5. Turn on scheduled auto sync (every few minutes) and sync on save, then press the sync button once.

Good to know:

- Install it on **one** device only (a computer or your phone) and leave Obsidian open there:
  auto sync only runs while Obsidian is open.
- Conflict handling in the free version is basic: roughly, the most recently modified copy wins, and
  smarter merging is a paid feature. If you edit a note and the reader exports before your edit has
  synced, the newer cloud copy can replace your edit. Keep the sync interval short. Obsidian Sync's version history and the File Recovery
  core plugin can bring an older version back. For safer conflict handling use Path 3.
- Always back up the vault before the first sync.

## Path 3: rclone (advanced)

Requirements: rclone **1.66 or newer** (`rclone version`). It checks both sides every few minutes and
**keeps the older version next to the newer one** (`.conflict1`) if both changed, so nothing is lost.

### Install rclone

- **Windows** (PowerShell): `winget install Rclone.Rclone`
- **macOS** (Terminal): `brew install rclone`
- **Linux**: `curl https://rclone.org/install.sh | sudo bash`

### Create the connection and run it once

```bash
rclone config
```

Create a remote named `tomedown` of the same type you use in KOReader (`webdav`, `dropbox`, ...).
For Nextcloud choose `webdav` with vendor `nextcloud` and use an **app password**. Then check:

```bash
rclone ls tomedown:Tomedown
```

First sync, by hand (replace the vault path with yours). Use `--dry-run` first, which changes nothing:

```bash
rclone bisync tomedown:Tomedown "/path/to/MyVault/Tomedown" --resync --resync-mode newer --dry-run
rclone bisync tomedown:Tomedown "/path/to/MyVault/Tomedown" --resync --resync-mode newer
```

`--resync` is only for this first run: it joins both sides without deleting anything. If the same file
exists on both sides with different content, `--resync-mode newer` keeps the more recent one (without it,
the cloud version would win), so back up the vault folder first. From then on never add `--resync`
to the scheduled command. Bisync also refuses to delete more than half of the files in one run.

### Windows: run it every 5 minutes

Save as `C:\Tools\tomedown-bridge.ps1`. Change the `$Vault` line to your own vault path:

```powershell
$Vault  = "$env:USERPROFILE\Documents\MyVault\Tomedown"
$Remote = "tomedown:Tomedown"
$Log    = "$env:LOCALAPPDATA\tomedown-bridge.log"

New-Item -ItemType Directory -Force $Vault | Out-Null
rclone bisync $Remote $Vault --conflict-resolve newer --conflict-loser num --resilient --recover --exclude "*.tmp" -v --log-file $Log
```

Then, in PowerShell:

```powershell
schtasks /Create /SC MINUTE /MO 5 /TN "Tomedown Bridge" /TR "powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File C:\Tools\tomedown-bridge.ps1"
```

### macOS and Linux: the script

Save as `~/bin/tomedown-bridge.sh` and run `chmod +x ~/bin/tomedown-bridge.sh`. Change `VAULT_DIR` to your own vault path:

```bash
#!/usr/bin/env bash
set -euo pipefail

VAULT_DIR="${VAULT_DIR:-$HOME/Documents/MyVault/Tomedown}"
REMOTE="${REMOTE:-tomedown:Tomedown}"
LOG="${LOG:-$HOME/.local/state/tomedown-bridge.log}"

mkdir -p "$VAULT_DIR" "$(dirname "$LOG")"
rclone bisync "$REMOTE" "$VAULT_DIR" \
  --conflict-resolve newer --conflict-loser num \
  --resilient --recover \
  --exclude "*.tmp" \
  -v --log-file "$LOG"
```

### macOS: run it every 5 minutes

Save as `~/Library/LaunchAgents/io.tomedown.bridge.plist` (replace `YOURNAME`; with Homebrew on Apple Silicon rclone lives in `/opt/homebrew/bin`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>io.tomedown.bridge</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/Users/YOURNAME/bin/tomedown-bridge.sh</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
```

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/io.tomedown.bridge.plist
```

### Linux: run it every 5 minutes

`~/.config/systemd/user/tomedown-bridge.service`

```ini
[Unit]
Description=Tomedown and vault bridge

[Service]
Type=oneshot
ExecStart=%h/bin/tomedown-bridge.sh
```

`~/.config/systemd/user/tomedown-bridge.timer`

```ini
[Unit]
Description=Run the Tomedown bridge every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
```

```bash
systemctl --user daemon-reload
systemctl --user enable --now tomedown-bridge.timer
```

### Optional: an always-on server with Obsidian Headless

If you do not want to keep Obsidian open, a Raspberry Pi, NAS or small server can run the rclone
bridge above plus Obsidian's own command-line Sync client. Obsidian Headless is in open beta and needs
Node.js 22 or newer and an active Obsidian Sync subscription.

```bash
npm install -g obsidian-headless
ob login
ob sync-list-remote
mkdir -p ~/vaults/MyVault && cd ~/vaults/MyVault
ob sync-setup --vault "My Vault"
ob sync                      # one-time sync
```

Run it continuously with `~/.config/systemd/user/obsidian-headless.service` (`which ob` gives the full path):

```ini
[Unit]
Description=Obsidian Headless Sync
After=network-online.target

[Service]
ExecStart=/full/path/to/ob sync --continuous --path %h/vaults/MyVault
Restart=on-failure

[Install]
WantedBy=default.target
```

```bash
systemctl --user enable --now obsidian-headless.service
```

Use `VAULT_DIR="$HOME/vaults/MyVault/Tomedown"` in the bridge script. Do not run the desktop app's Sync and
Headless Sync on the same vault on the same device: Obsidian's documentation warns this causes conflicts.

## Troubleshooting

- **Nothing arrives in the vault**: check that Tomedown really uploaded (look at the cloud folder in your browser), then check that the sync app or the log shows no error.
- **A note appears twice with "conflict" in the name**: both sides changed it between two syncs. Keep the version you want and delete the other.
- **rclone says "Must run --resync"**: run the first-sync command again with `--resync`. It does not delete files.
- **WebDAV server without modification times** (rclone): add `--compare size,checksum` and test with `--dry-run`.
- **Your phone does not show the new notes**: Obsidian Sync on mobile downloads changes when the app is open.
- **macOS: the log says "operation not permitted"**: the scheduled job cannot read your Documents folder. In *System Settings → Privacy & Security → Full Disk Access* add `/bin/bash`.
- **Some files reach the computer but not the phone** (for example `.txt`): in Obsidian *Settings → Sync*, look for the selective sync option that syncs all other file types and turn it on.
- **The computer was off for days**: nothing breaks. Files wait in the cloud and are brought in at the next sync.

## Security notes

- Use app passwords instead of your main account password. rclone's config file holds credentials: `rclone config` can encrypt it.
- Tomedown's Wi-Fi QR pairing sends credentials over plain HTTP on your local network. Use it only on a network you trust.
