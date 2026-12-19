# Shelf

A tiny, calibre-style e-book manager for macOS. Native Swift/SwiftUI with no dependencies.

- **Library in `~/Documents/books`**, organized as `Author/Title.ext`. Metadata and covers live in `.shelf/`.
- **Drop to add.** Drop EPUB, PDF, MOBI, AZW3, AZW or TXT files onto the window or the Dock icon, use ⌘O, or put them in the folder with Finder. Duplicates are skipped.
- **Metadata like calibre.** Edit title, authors, series, tags and description in the inspector, or use *Find Metadata & Cover Online* (Open Library, plus Google Books when its quota allows). Edits are **written into the file** (EPUB OPF, PDF info, MOBI/AZW3 EXTH), and the file is renamed to match.
- **Kindle sync.** Plug in a Kindle (USB-drive models *and* the 2024+ MTP models like the new Paperwhite) and Shelf syncs it automatically:
  - books you add go to the Kindle (`documents/Shelf/`); EPUBs are converted to MOBI by a built-in converter
  - DRM-free books that are only on the Kindle are copied back to the Mac — including **Send-to-Kindle documents**, which Amazon stores as KFX: Shelf converts them back to EPUB (text, styles, headings, links, table of contents, cover)
  - metadata edits re-send the book
  - delete a book in Shelf and it's removed from the Kindle; delete it on the Kindle and Shelf stops sending it
  - books already on the Kindle via Send-to-Kindle are recognized by title and not duplicated
- Lives in the **menu bar** too, so syncing still works with the window closed. Settings let you turn on *Open at login*.

## Install

```sh
brew tap itaicoffee/shelf https://github.com/itaicoffee/shelf
brew trust itaicoffee/shelf        # Homebrew 7+ asks you to trust third-party taps
brew install --cask shelf
```

Update with `brew upgrade --cask shelf`.

Or grab `Shelf-x.y.z.zip` from [Releases](https://github.com/itaicoffee/shelf/releases) (right-click → Open the first time; it isn't notarized).

## Build

```sh
./build.sh            # → build/Shelf.app
./build.sh --install  # also copies it to /Applications
swift test            # core tests: zip, EPUB, MOBI writer/rewriter, sync engine
Scripts/release.sh 1.0.1   # build, upload a GitHub release, update the cask
```

Needs macOS 14+ and Xcode/Swift 6.

## How sync stays safe

- The Kindle keeps a manifest at `/.shelf/manifest.json` (`documents/.shelf/manifest.json` on MTP models) that maps each library book to its file on the device.
- Shelf only deletes a file from the Kindle when that book is **explicitly deleted** in Shelf (a tombstone) or switched off with *Keep on Kindle*. Losing the library database never wipes the device.
- If a book you sent disappears from the Kindle, Shelf treats that as "you removed it there" and doesn't send it again.

## Limits

- **DRM-protected books** (Amazon store purchases) are never copied or converted. Shelf only recognizes them so it doesn't send duplicates.
- KFX images in **JPEG XR** format can't be decoded on macOS and are left out of converted books (JPEG/PNG images and covers are kept). You can also drop a `.kfx` file on the window to convert and add it.
- Newer Kindles connect over **MTP** instead of appearing as a drive; Shelf talks MTP itself (IOUSBHost, no drivers). These models hide `system/`, so custom cover thumbnails are skipped — the Kindle shows the cover embedded in the book. They're safe to unplug whenever Shelf isn't syncing.
- The EPUB→MOBI converter keeps text, headings, bold/italic (including from CSS classes), alignment, images, links, the table of contents and the cover. Fancy CSS layouts are flattened.
- If you edit metadata for a book that originally came *from* the Kindle, the library copy is updated but the Kindle's own file isn't replaced.

## Layout

```
Sources/ShelfCore   formats + sync engine (Zip, EPUB, MOBI reader/rewriter, MOBIWriter, PDF, KFX + KFXConverter, KindleSync, MTP, DeviceStorage, MetadataFetcher)
Sources/Shelf       SwiftUI app (LibraryStore, KindleController, views)
Sources/shelfctl    dev CLI: inspect | convert | kfx2epub | kfx-dump | scan | fetch | retitle | sync | mtp-ls | mtp-tree | mtp-selftest
```

Dev env vars: `SHELF_LIBRARY=<dir>` uses another library, `SHELF_KINDLE_PATH=<dir>` treats a folder as a Kindle, and `SHELF_NO_KINDLE=1` turns off device detection.
