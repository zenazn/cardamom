<img src="Resources/icon.png" width="128" align="right" alt="Cardamom icon">

# Cardamom

A small Mac app that imports photos from camera cards.

Each *source* (a camera) has its own list of *destinations*, and every file on the card
goes to each destination whose file types match. For example: everything to a NAS
mirror, RAWs to a working folder organised by day, and JPEG/HEIF to Apple Photos.

It is a personal tool, built for one person's workflow, but nothing in it is hardcoded:
sources, destinations and rules are all set up in the app.

## Build

    Scripts/build-app.sh            # → build/Cardamom.app
    Scripts/build-app.sh --install  # also copies it to /Applications

Requires macOS 14+ and Xcode's Swift toolchain. The app is ad-hoc signed, so macOS asks
again for Photos and removable-volume access after each rebuild.

## Using it

1. Plug in a card. A new card asks which camera it's from; name a new source or attach
   it to an existing one.
2. Add destinations to the source:
   - **Folder** — pick the folder, the file types (RAW, JPEG, HEIF, video, other), and a
     subfolder pattern such as `{dcim}` (mirror the card) or `{YYYY}/{YYYY}-{MM}-{DD}`.
   - **Apple Photos** — JPEG, HEIF and video only, optionally into an album.
3. **Preview…** shows exactly what would be copied where, without copying anything.
4. **Import**. Destinations run in parallel; each shows progress, speed and time left.

**Refresh** (⌘R or ⌃R) checks cards, destinations and the Photos library again.

A source can also import automatically when its card is inserted, and eject the card
when done.

## How it behaves

- **It never deletes or overwrites photos.** The card is only read. Copies are written
  to a temporary `.cardamom-<uuid>.partial` file, flushed, size-checked (optionally
  re-read and checksummed), then moved into place with an exclusive rename. The only
  files the app ever removes are its own leftover `.partial` files.
- **Ledger on the card.** `.cardamom/ledger.sqlite` identifies the card, ties it to a
  source, and records which file (path + size + modification time) went to which
  destination.
- **Already-copied files.** A file that isn't in the ledger but is already at the
  destination with the same name and size is recorded as present, not copied. Same
  name but a different size: both are kept (`DSC00001 (2).JPG`).
- **Already in Apple Photos.** Cardamom reads the Photos library's catalogue
  (`Photos.sqlite`, strictly read-only) and treats a file as imported when its original
  file name and exact size are already there, including photos in Recently Deleted.
  That catalogue is undocumented; if it can't be read, Cardamom falls back to matching
  file name and capture date through PhotoKit.
- **Reorganising is fine.** By default a file is imported to a destination once; move,
  rename or delete the copy and it won't come back. Turn on *Keep in sync* for mirror
  destinations to have missing files copied again.
- **RAW never goes to Apple Photos.** The option doesn't exist and the engine refuses.
- **Formatted cards** lose their ledger. They are re-attached to their source by EXIF
  camera model when exactly one source matches.
- **Network drives reconnect themselves.** Cardamom remembers the address of a network
  drive once it has seen it mounted. If files are waiting for a drive that isn't mounted,
  it is connected once when the card is inserted and again on Refresh, silently, using
  the login saved in the keychain. **Connect** does the same but lets macOS ask for a
  password. An address is stored in the config; a password never is.
- **Unreachable destinations** are skipped and picked up on the next import.

## Layout

- `Sources/CardamomCore` — scanner, planner, copier, ledger, Photos bridge
- `Sources/Cardamom` — the SwiftUI app
- `Sources/cardamom-cli` — `scan | plan | import <card> <config.json>`, for testing
  folder destinations without the app
- `Scripts/make-icon.swift` — draws the icon
- Rules are stored in `~/Library/Application Support/Cardamom/config.json`

Testing aids (environment variables): `CARDAMOM_CONFIG=<file>` uses another config,
`CARDAMOM_SNAPSHOT=<prefix>` saves a PNG of the window every second, and
`CARDAMOM_PHOTOS_DIAG=<file>` writes a read-only report about the Photos catalogue and
quits.

## License

MIT — see [LICENSE](LICENSE).
