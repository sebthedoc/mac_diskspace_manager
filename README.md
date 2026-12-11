# Disk Space Manager

A free, native macOS disk space analyzer. Scan a folder, browse it sorted by
size, and move space hogs to the Trash. No license, no telemetry, no nag
screens.

![native SwiftUI, free](https://img.shields.io/badge/macOS-SwiftUI-blue)

![Disk Space Manager screenshot](docs/screenshot.png)

## Download

Grab the latest prebuilt app from the
[**Releases**](https://github.com/sebthedoc/mac_diskspace_manager/releases/latest)
page (Apple Silicon, macOS 13+). Unzip it and drag **Disk Space Manager.app**
to `/Applications`.

The build is ad-hoc signed (not notarized), so the first launch is blocked by
Gatekeeper. To open it, **right-click the app → Open → Open**, or run:

```bash
xattr -dr com.apple.quarantine "/Applications/Disk Space Manager.app"
```

On an Intel Mac, build from source instead (see below).

## Features

- **Live scanning** — the list appears the instant scanning starts; folders pop
  in and their size bars grow and reorder in real time as the scan proceeds.
  You don't wait for it to finish to start looking around.
- **Scan any folder** — defaults to your home directory on first launch.
- **Scan history** — every scan is saved, so the app opens instantly on the
  last result instead of rescanning. Pick any earlier scan from **History**
  and browse it — even while a new scan is running. The last 10 scans are kept
  (compressed, in `~/Library/Application Support/Disk Space Manager/Scans`);
  delete individual ones from the same menu.
- **Browse by size** — every folder shows its children largest-first, with a
  colored bar (red = biggest hitters) and a recursive item count.
- **Drill down** — double-click a folder to go in; breadcrumb + ↑ button to go back.
- **Delete safely** — select items and *Move to Trash* (⌘⌫), or right-click a
  single item. Nothing is permanently deleted; everything goes to the Trash.
- **Instant updates** — trashing an item updates the sizes up the tree without
  a rescan (and in the saved scan too). Hit **Rescan** (⌘R) anytime to re-read
  from disk.
- **Open in Finder** — the toolbar button (⇧⌘F) opens the folder you're
  viewing; the 🔍 on each row reveals that item; more in the right-click menu.
- Includes hidden files and dot-directories (where caches usually hide).
- **Remote / AI control** — the app doubles as a command-line tool and an MCP
  server, so scripts or an AI assistant can read the latest results or run a
  new scan (see below).

## Build & run

Requires the Swift toolchain from Xcode or the Command Line Tools
(`xcode-select --install`).

```bash
./build.sh
open "build/Disk Space Manager.app"
```

Install it like any app:

```bash
cp -r "build/Disk Space Manager.app" /Applications/
```

## Command line & AI control

The app binary is also a CLI. Link it somewhere on your `PATH`:

```bash
ln -s "/Applications/Disk Space Manager.app/Contents/MacOS/DiskSpaceManager" ~/.local/bin/dsm
```

```bash
dsm status                      # scan running? latest scan, free disk space
dsm latest                      # largest items of the latest scan
dsm latest ~/Library --depth 1  # drill into a subfolder (also --top N, --id ID)
dsm history                     # saved scans
dsm scan [PATH] --wait          # run a new scan and print the results
dsm cancel                      # stop the running scan
```

Add `--json` to any command for machine-readable output. Reading results
works even when the app is closed (they come straight from the saved scans).
`scan` talks to the app over a local socket
(`~/Library/Application Support/Disk Space Manager/control.sock`, owner-only)
and starts it in the background if it isn't running — so the scan uses the
app's own folder permissions and shows up live in its window.

**MCP server** — for Claude Code (or any MCP client):

```bash
claude mcp add --scope user disk-space -- \
  "/Applications/Disk Space Manager.app/Contents/MacOS/DiskSpaceManager" mcp
```

Tools: `disk_status`, `get_scan_results`, `list_scans`, `start_scan`,
`cancel_scan`.

**For unattended scans, grant Full Disk Access.** Without it, macOS shows a
privacy prompt when the scan reaches a protected folder (e.g.
`~/Library/Suggestions`), and the scan waits until someone clicks it. `status`
flags a scan that has made no progress for 30 s and names the folder it is
stuck on.

## First-launch notes

- On first scan macOS may prompt for access to **Desktop / Documents /
  Downloads** — that's the standard privacy (TCC) prompt; click *Allow* to let
  the scan see those folders. To skip these prompts and also see protected
  folders (Mail, Safari, …), grant **Full Disk Access** — the app menu has a
  shortcut to that settings page.
- macOS remembers those grants per code signature. `build.sh` signs with your
  Apple Development / Developer ID certificate if you have one, so grants
  survive rebuilds. Without a certificate it signs ad-hoc, and every rebuild
  counts as a new app that has to be allowed again. Set `SIGN_IDENTITY` to pick
  a specific certificate (`SIGN_IDENTITY=-` forces ad-hoc).
- The app is unsigned by a developer certificate (it's free). If Gatekeeper
  complains, right-click the app → **Open**, or run
  `xattr -dr com.apple.quarantine "build/Disk Space Manager.app"`.

## How sizes are measured

Files report their **on-disk allocated size** (falling back to logical size),
summed bottom-up into each folder. Symlinks are never followed, so nothing is
double-counted and there are no scan loops.

## Known limitations

- The full file tree is held in memory, so scanning a very large home directory
  (millions of files) uses substantial RAM. Scan a subfolder if that's a concern.
- Sizes are a snapshot from the scan you're viewing (its age is shown in the
  status bar); use **Rescan** after big changes made outside the app.

## Project layout

```
Sources/DiskSpaceManager.swift   # entire app (model, scanner, SwiftUI views)
build.sh                         # compiles + bundles into a .app
```

Free to use, modify, and share.
