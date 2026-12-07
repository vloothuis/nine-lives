# Help book

## Goal

A manual that follows macOS conventions: an Apple Help Book that opens in the Tips/Help viewer
from the Help menu, is searchable, and works offline.

## Design

- Source lives in `help/NineLives.help`, in the standard bundle layout:
  `Contents/Info.plist` and `Contents/Resources/en.lproj/*.html`, with one shared stylesheet.
- `scripts/bundle.sh` copies the book to `Contents/Resources` of the app, stamps its version,
  and builds the search index with `hiutil` in the copy. The index is not committed.
  The book is copied before code signing, so the signature covers it.
- The app's `Info.plist` sets `CFBundleHelpBookFolder` and `CFBundleHelpBookName`.
- The standard Help menu item then opens the book. The menu bar panel gets a
  **Nine Lives Help** button, because it is the main surface of a menu bar app.
- Pages are task topics with short steps, linked from one landing page. English only.
  Light and dark appearance follow the system.

## Threat model

Assets: the app's integrity, and the user's ability to restore. The book adds no input, network
access or permission.

| Threat | Effect | Mitigation |
| --- | --- | --- |
| A page loads remote content or runs a script | Tracking, or code in the help viewer | No scripts and no remote resources, and a restrictive Content Security Policy. A test checks links and the stylesheet. The book has no `HPDBookRemoteURL`. |
| The book is changed after signing | Misleading instructions | It is copied before `codesign`, so `codesign --verify` detects changes. Opening help does not verify the signature. |
| Wrong instructions about passphrases or restoring | The user loses access to backups | Statements are reviewed against the source code; no test enforces this. |
| The help text shows a real passphrase, host or user name | Information disclosure | Only placeholders are used. |
| macOS shows a cached book, or one from another copy of the app | Old instructions | The book's version is the app's version. Two builds on the same day share it; `hiutil -P` clears the cache during development. |
| The Mac is lost, so the book is gone | The user cannot restore | `HOW TO RESTORE.txt` stays next to the backups on a disk. Residual risk: servers have no such file, and on a disk shared by several Macs it names only one Mac's folder. |
| Pages go out of date or links break | The user is misled | A test checks that every local link resolves. Behaviour changes should update the book; this is not enforced. |
