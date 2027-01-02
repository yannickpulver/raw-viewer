# RAW Viewer

Fast photo and video viewer for culling RAW, JPEG and MOV/MP4, with Lightroom-compatible ratings.

![Screenshot](docs/screenshot.png)

## Install

```sh
brew install --cask yannickpulver/tap/raw-viewer
```

Or grab the latest build from the [Releases](https://github.com/yannickpulver/raw-viewer/releases) page.

## Features

- Load RAW files from folder (recursive) or drag-drop
- Fast preview using embedded JPEGs
- Star ratings (0-5) saved to XMP sidecar files
- Filmstrip navigation
- Sidebar (`I`) with the photo info (histogram, exposure, camera and lens), clickable stars, faces, filters with rating counts and sort order
- Pinch-to-zoom, two-finger swipe navigation
- Filter by minimum rating
- Start screen: a picture tile for each year, recent shoots with their best photos, how much is rated, and which drive they are on, even while it is unplugged
- Face detection (optional, switched on the start screen; local, Apple Vision): boxes on the photo, face crops with closed-eye markers in the sidebar, click a face to zoom in
- Sort oldest first, newest first, or by best faces (most sharp, open-eyed faces first)
- Video mode (MOV/MP4 playback)
- All mode: RAW, JPEG and video in one timeline
- Grid grouped by day, with a day list in the sidebar to jump between days (`Option+↑/↓`)
- Group by scene (optional): frames shot within a minute of each other form a scene, with gaps in the filmstrip (the grid stays sectioned by day); exposure brackets (HDR) fold into one stack tile, rated together (`K` expands)
- Reopening a folder continues at the photo where you left off
- Unviewed only: show just the frames no earlier session opened; what you view now stays in the list
- Duel: two frames of a scene side by side with shared zoom; keep one or both until the scene's best get 2★ (`Cmd+1`, then `V`)
- Rate on your phone: the app serves a page over [Tailscale](https://tailscale.com); open it on any device in your tailnet, pick a recent folder and swipe through it (start screen or Settings → Rate on Phone)
- DaVinci Resolve export with rating metadata
- Lightroom collection: `P` marks a photo as one to post or edit later; whenever Lightroom Classic is closed, the app writes every marked photo into the collection `raw-viewer` of your catalog (with a daily backup), also after the shoot moved and was imported later
- Year view: every photo of a year from your Lightroom catalogs on one wall, also while the drives are not connected. Shows Lightroom's stars and edits, filters by both, and `P` marks photos as above. The app makes its own small previews for it (about 70 KB per photo); you choose which folders
- Auto-updates: new releases are offered in the app and installed with one click

## Development

The released app is the native SwiftUI/AppKit app in [`mac/`](mac/README.md) (macOS 15+). It
follows the behavioural spec in [`docs/spec/`](docs/spec/README.md).

```bash
cd mac
tuist generate --no-open
xcodebuild -project RAWViewer.xcodeproj -scheme RAWViewer -configuration Debug build
```

## Releasing

Bump [`VERSION`](VERSION) and merge to `main`. CI builds, signs and notarizes the app, publishes
the GitHub release `v<VERSION>` and updates the Homebrew cask.

## Legacy Python app

The original PySide6 viewer is still in the repo root but is no longer released.

```bash
pip install -r requirements.txt
python main.py "/path/to/photos"
```

## Shortcuts

| Key | Action |
|-----|--------|
| `←` `→` | Previous / Next image |
| `↑` `↓` | Previous / Next scene (while grouped by scene) |
| `Option+↑` `Option+↓` | Previous / Next day (also Page Up / Page Down) |
| `0-5` | Set rating (auto-advances) |
| `Cmd+0-5` | Filter by minimum rating |
| `S` | Jump to first (start) |
| `E` | Jump to last (end) |
| `Shift+R` | Jump to last rated |
| `Shift+S` | Group by scene (and stacks) |
| `K` | Expand / collapse stack |
| `V` | Duel: `←` / `→` keeps one, `↓` both, `Cmd+Z` undoes |
| `U` | Unviewed only (not opened in an earlier session) |
| `R` | Rotate image 90° (view only) |
| `I` | Toggle sidebar |
| `F` | Show / hide faces (needs face detection on) |
| `H` | Toggle help overlay |
| `J` | Toggle JPEG mode |
| `M` | Toggle Video mode |
| `A` | Toggle All mode |
| `Space` | Play/Pause video |
| `O` | Reveal in Finder |
| `Cmd+L` | Open in Lightroom |
| `Cmd+D` | Export to DaVinci Resolve |
| `Cmd+S` | Toggle filmstrip |
| `Esc` | Up a level: single image → grid → close folder |
| `Cmd+Q` / `Cmd+W` | Quit |

Pinch to zoom, drag to pan, two-finger swipe to navigate. Scroll wheel on filmstrip.

## DaVinci Resolve Export

Press `Cmd+D` to export all visible files (respecting current filter) to DaVinci Resolve. Creates a project, imports media, and maps star ratings to clip colors:

| Rating | Clip Color | Keywords |
|--------|-----------|----------|
| 1★ | Blue | `1star` |
| 2★ | Teal | `2stars` |
| 3★ | Yellow | `3stars` |
| 4★ | Orange | `4stars` |
| 5★ | Green | `5stars,keeper` |

4-5★ clips are also marked as "Good Take". Requires **DaVinci Resolve Studio** (scripting API not available in free version).
