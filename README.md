# birthkeeper

Archive macOS folders into APFS sparse disk images — and back — **without losing file creation dates**.

**Who is this for:** you are moving old folders (photos, recordings, documents) to an
external drive on a Mac, and you want every file to keep its original creation date.
macOS calls it the *birth time*; `ditto`, `cp`, zip and DMG all silently reset it.

[한국어 README](README.ko.md)

## Why

Tested on macOS 26 (APFS internal SSD, HFS+ external HDD):

| Method | Creation date | Timestamp precision |
|---|---|---|
| `ditto`, `cp -p`, `ditto -c -k` (zip) | reset to the modification date | — |
| `hdiutil create -srcfolder` (DMG) | reset | — |
| macOS `rsync` (openrsync) | no option for it | — |
| Finder copy to an HFS+ disk | kept | truncated to whole seconds |
| Time Machine (APFS backups) | kept | off by up to ~60 ns |
| **birthkeeper** | kept | **exact, to the nanosecond** |

birthkeeper copies with `ditto`, writes every original creation date back with
`setattrlist(ATTR_CMN_CRTIME)`, then verifies the result. Finder tags and other extended
attributes, flags (e.g. hidden), permissions, symlinks and modification dates are kept too.

It packs a folder into a single APFS **sparse image** (`.sparseimage`). That is handy for
archiving folders full of small files onto a spinning disk: the HDD sees one large file
instead of thousands of tiny ones, and timestamps inside the image keep APFS's
nanosecond precision even on an HFS+ disk.

## Install

```sh
swiftc -O -o birthkeeper birthkeeper.swift
```

No dependencies beyond the Xcode command line tools. Uses only `ditto` and `hdiutil`.

Run the end-to-end test (needs zsh; works only in a temporary directory):

```sh
tests/roundtrip.sh
```

## Usage

```sh
birthkeeper pack    <folder> <name.sparseimage> [--via <staging-dir>] [--verify-content]
birthkeeper unpack  <name.sparseimage> <dest-parent> [--merge]
birthkeeper mount   <name.sparseimage> [--shadow [<file>]] [--verify]
birthkeeper unmount <name.sparseimage> [--rm-shadow]
birthkeeper restore <src> <dst>
birthkeeper verify  <src> <dst> [--verify-content]
```

### pack

Creates a new APFS sparse image containing `<folder>` (under its own name), copies, restores
creation dates, verifies, compacts, and **locks** the image. The source is never touched.

- Without `--via`, the image is built directly at its final path.
- With `--via <dir>`, the image is built and verified in `<dir>` (e.g. on the internal SSD),
  copied to the final path as one sequential file, checked for the same size, and then the
  staged image is deleted. Needs free space in `<dir>` about the size of the folder.
- The built-in check compares metadata only (see `verify`). With `--verify-content`, every
  file is also byte-compared against the source with the cache bypassed (`F_NOCACHE`), and
  with `--via` the final copy is byte-compared against the staged image the same way, so the
  bytes really come off the destination disk.

The finished image is locked (`chflags uchg`, Finder's "Locked"). A locked image mounts
**read-only even on a plain double-click**, so the archive cannot be changed by accident.
(An unlocked sparse image mounts read-write.) Unlock with `chflags nouchg`.

### unpack

Mounts the image read-only and copies its folder into `<dest-parent>`, then restores dates
and verifies. If a folder with the same name already exists it stops, unless `--merge` is given.

`--merge` adds into the existing folder and **never overwrites**:

1. a file missing in the destination is copied;
2. a file at the same path with identical bytes is left alone;
3. a file at the same path that differs is kept, and the image's version is saved next to it
   as `name (from archive).ext` (then `(from archive 2)`, …).

Files that exist only in the destination are not touched. New files and folders get all of the
original's metadata and are checked against the image at the end; items that were already in
the destination keep their own metadata and are not checked.

### mount / unmount

- `mount`: mounts the image in Finder (passes `-noverify` by default; add `--verify` to let
  `hdiutil` verify it). A locked image mounts read-only by default. With `--shadow [<file>]`,
  the image mounts **read-write** while leaving the original image untouched: all writes go to
  a shadow file on the local disk (defaults to `~/Library/Caches/birthkeeper/<name>.shadow`).
  If that shadow file already exists, it is reused so previous writes persist. Handy for apps
  like Final Cut Pro that need write access to open a library.
- `unmount`: finds the mounted image via `hdiutil info` and detaches it. With `--rm-shadow`,
  also deletes the associated shadow file; without it, the shadow file is kept.

### restore / verify

- `restore` writes the creation dates of a source tree onto a copy that already exists.
- `verify` compares type, size, permissions, flags, modification and creation dates (whole
  seconds), Finder's Date Added, extended-attribute names and ACLs, and reports missing and extra entries. File
  contents are **not** read unless `--verify-content` is given, which byte-compares every file
  with the cache bypassed. Exit status is 1 if anything differs.

Directory modification dates are not compared (they change while children are written).

## Measurements

`pack` with default checks on a MacBook Air (M5), from the internal SSD to a 3.5" USB HDD
(HFS+). Each time is the whole command, end to end.

| Folder | Method | Time | HDD reads | HDD writes |
|---|---|---|---|---|
| 4.5 GB, 91,739 small files | `ditto` (creation dates lost) | 149 s | 2,714 | 124,490 |
| | Finder copy | 193 s | 2,623 | 148,272 |
| | birthkeeper, directly onto the HDD | 334 s | 94,747 | 144,086 |
| | birthkeeper `--via` internal SSD | 202 s | 61 | 38,153 |
| 21.8 GB, 16,008 files (sound library) | `ditto` (creation dates lost) | 568 s | 835 | 177,724 |
| | Finder copy | 675 s | 6,209 | 291,710 |
| | birthkeeper, directly onto the HDD | 814 s | 60,717 | 227,517 |
| | birthkeeper `--via` internal SSD | 621 s | 434 | 167,498 |

The plain copies leave loose files on the HDD and check nothing. birthkeeper's times include
restoring the dates, verifying and compacting the image; with `--via`, also building it on
the SSD first and then copying it to the HDD.

Building the image on the HDD makes the APFS inside the image read and update its
metadata for every file, which keeps the disk head moving. With `--via` the HDD only
receives one sequential copy of the finished image, so it is almost never read from.

## Edge cases

- `ditto` silently overwrites files when merging into an existing folder, so `--merge`
  copies file by file with `copyfile(3)` and never overwrites.
- `ditto` does not preserve symlink modification dates; `restore` sets them too.
- Setting a modification date older than the creation date drags the creation date down
  with it, so the modification date is always written first.
- macOS adds `com.apple.provenance` to copies; `verify` ignores it so it is not reported
  as a difference. The system's own `tracked` flag is ignored too.
- The dates and ACL of a locked item cannot be changed, so the copy is unlocked for a moment
  and locked again.
- `ditto` stops at a file whose ACL denies delete, so ACLs are left out of the copy and set at
  the end.
- Hard links become separate files (Finder does the same).
- HFS+ stores timestamps in whole seconds (and only until February 2040); APFS stores
  nanoseconds. This is why `verify` compares whole seconds.

## License

MIT
