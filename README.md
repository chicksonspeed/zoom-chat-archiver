# Zoom Chat Archive

A macOS menu-bar app that preserves every version of Zoom's `meeting_saved_new_chat.txt`
it observes, so chat content removed from a later export is never lost from the archive.

Design, schema, algorithms and test plan: [docs/DESIGN.md](docs/DESIGN.md).

## Build & run

```bash
./scripts/build-app.sh
```

This produces `build/Zoom Chat Archive.app` (ad-hoc signed) and `build/zca` (CLI).
Move the app to `/Applications` (required for "Start at login") and open it. On first
launch it explains what it does, lets you pick the folders, and asks for Documents access.

## Tests

```bash
swift test
```

The 34 tests cover the parser, analysis, engine, crash recovery, tamper detection, and
real-FSEvents simulations of Zoom repeatedly overwriting the chat file.

## CLI

```
zca import  [--source DIR] [--archive DIR]   archive everything on disk now
zca watch   [--source DIR] [--archive DIR]   archive continuously
zca verify  [--archive DIR]                  integrity check
zca status  [--archive DIR]                  list meetings
```

Don't run the CLI and the app against the same archive at once. A lock file refuses a
second writer.

## Layout

```
Sources/ArchiveCore      engine, parser, analysis, SQLite index, watcher, verifier (no UI)
Sources/ZoomChatArchive  menu-bar app (AppKit status item + SwiftUI windows)
Sources/zca              command-line tool
Tests/ArchiveCoreTests   unit + end-to-end simulation tests
```

## Known limitations (v1)

* Versions Zoom overwrote while the app was not running cannot be recovered.
* No Zoom meeting ID is inferred. Zoom stores none next to the export, and IDs found in
  chat text are links participants pasted. Identity is the export's folder path plus a UUID.
* Protection is against accidents (read-only files with the Finder "Locked" flag,
  hash chain, verification), not against an administrator who deliberately edits files.
* Moving a Zoom meeting folder to a different path creates a new archive meeting for it.
  Nothing is lost, but the history is split.
