# Zoom Chat Archive

Zoom Chat Archive keeps the versions of `meeting_saved_new_chat.txt` that it observes on your Mac.

## Quick start

Obtain permission to retain meeting messages. Follow the build instructions below. Choose a test folder and grant Documents access when prompted.

## Features

- **Folders.** Choose which Zoom folders to watch.
- **Archive.** Compare observed versions of a saved chat.

## Usage notes

The app can only archive versions it observes. Protect the archive because it can contain messages removed from later exports.

## Build and run

Use macOS 13 or later and Swift 5.10 or later. Run these commands from the repository root.

```zsh
swift build --product ZoomChatArchive
swift build --product zca
.build/debug/ZoomChatArchive
```

On first launch, choose your test folders. Grant access to Documents if macOS asks. Quit the app before using the CLI on the same archive.

The packaging script expects `Resources/Info.plist`, which is missing from this checkout. The Swift commands build standalone executables. Start at login requires an app bundle.

## Tests

```zsh
swift test
```

## CLI

Use a test folder with saved Zoom chat exports. The following example imports the files, lists archived meetings and checks archive integrity.

```zsh
.build/debug/zca import --source Demo --archive Archive
.build/debug/zca status --archive Archive
.build/debug/zca verify --archive Archive
```

To monitor the folder for changes, run `.build/debug/zca watch --source Demo --archive Archive`. Press Control-C to stop.

## Known limitations (v1)

* Versions Zoom overwrote while the app was not running cannot be recovered.
* No Zoom meeting ID is inferred. Zoom stores none next to the export, and IDs found in
  chat text are links participants pasted. Identity is the export's folder path plus a UUID.
* Protection is against accidents (read-only files with the Finder "Locked" flag,
  hash chain, verification), not against an administrator who deliberately edits files.
* Moving a Zoom meeting folder to a different path creates a new archive meeting for it.
  Nothing is lost, but the history is split.
