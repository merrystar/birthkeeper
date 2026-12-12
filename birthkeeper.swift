// birthkeeper: copy folders into/out of sparse disk images without losing creation dates.
//
// ditto, cp and hdiutil -srcfolder all reset a file's creation (birth) time to its
// modification time. birthkeeper copies with ditto and then writes the original
// creation times back with setattrlist, and verifies the result.
//
// Commands:
//   pack    <srcdir> <image.sparseimage> [--via <stagedir>] [--verify-content]
//           folder -> new APFS sparse image (optionally built in stagedir, then copied).
//   unpack  <image.sparseimage> <destparent> [--merge]
//           image -> folder inside destparent (--merge: add into an existing folder,
//           never overwrite).
//   restore <src> <dst>
//           copy creation times from the src tree onto the dst tree.
//   verify  <src> <dst> [--verify-content]
//           compare trees (type, size, mode, flags, mtime, birth, xattr names).
//
// --verify-content also byte-compares every file, bypassing the cache.

import Darwin
import Foundation

// MARK: - helpers

func die(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(code)
}

func log(_ msg: String) {
    FileHandle.standardError.write(("birthkeeper: " + msg + "\n").data(using: .utf8)!)
}

@discardableResult
func run(_ args: [String], capture: Bool = false) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    let pipe = Pipe()
    if capture { p.standardOutput = pipe }

    do { try p.run() } catch { die("cannot run \(args[0]): \(error)") }
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()

    if p.terminationStatus != 0 {
        die("command failed (\(p.terminationStatus)): \(args.joined(separator: " "))")
    }
    return String(decoding: data, as: UTF8.self)
}

struct Entry {
    var type: mode_t  // S_IFREG, S_IFDIR, S_IFLNK ...
    var size: off_t
    var mode: mode_t
    var flags: UInt32
    var mtime: timespec
    var birth: timespec
    var xattrs: [String]
}

func lstatEntry(_ path: String) -> Entry? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return Entry(
        type: st.st_mode & S_IFMT, size: st.st_size, mode: st.st_mode & 0o7777,
        flags: st.st_flags, mtime: st.st_mtimespec, birth: st.st_birthtimespec,
        xattrs: xattrNames(path))
}

func xattrNames(_ path: String) -> [String] {
    let n = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard n > 0 else { return [] }

    var buf = [CChar](repeating: 0, count: n)
    let m = listxattr(path, &buf, n, XATTR_NOFOLLOW)
    guard m > 0 else { return [] }

    // com.apple.provenance is added by the system on copy; it is not user data.
    return buf.split(separator: 0).map { String(cString: Array($0) + [0]) }
        .filter { $0 != "com.apple.provenance" }.sorted()
}

/// Relative paths of every entry under root (root itself is "").
func walk(_ root: String) -> [String] {
    var out = [""]
    guard let en = FileManager.default.enumerator(atPath: root) else { die("cannot read \(root)") }
    while let rel = en.nextObject() as? String { out.append(rel) }
    return out
}

func join(_ root: String, _ rel: String) -> String { rel.isEmpty ? root : root + "/" + rel }

/// Set one common time attribute (ATTR_CMN_CRTIME or ATTR_CMN_MODTIME) without following
/// symlinks.
func setTime(_ path: String, _ attr: Int32, _ ts: timespec) -> Bool {
    var attrs = attrlist()
    attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    attrs.commonattr = attrgroup_t(attr)
    var t = ts
    return setattrlist(path, &attrs, &t, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) == 0
}

/// Copy times from s onto path. ditto keeps file mtimes but not symlink mtimes, so links get
/// their mtime set too. The mtime goes first: an mtime older than the birth time drags the
/// birth time down with it, so the birth time is written last.
func setBirth(_ path: String, _ s: Entry) -> Bool {
    if s.type == S_IFLNK && !setTime(path, ATTR_CMN_MODTIME, s.mtime) { return false }
    return setTime(path, ATTR_CMN_CRTIME, s.birth)
}

func folderBytes(_ root: String) -> Int64 {
    var total: Int64 = 0
    for rel in walk(root) {
        if let e = lstatEntry(join(root, rel)), e.type == S_IFREG { total += Int64(e.size) }
    }
    return total
}

func fileSize(_ path: String) -> Int64 {
    var st = stat()
    return lstat(path, &st) == 0 ? Int64(st.st_size) : -1
}

// MARK: - commands

func restore(_ src: String, _ dst: String) {
    var ok = 0
    var failed = 0
    var missing = 0

    for rel in walk(src) {
        guard let s = lstatEntry(join(src, rel)) else { continue }
        let d = join(dst, rel)
        guard lstatEntry(d) != nil else {
            missing += 1
            continue
        }

        if setBirth(d, s) {
            ok += 1
        } else {
            failed += 1
            log("cannot set birth: \(d)")
        }
    }

    log("restore: set \(ok), failed \(failed), missing in dst \(missing)")
    if failed > 0 || missing > 0 { exit(1) }
}

/// Set by --verify-content (pack, verify): also byte-compare every file, uncached.
var verifyContent = false

@discardableResult
func verify(_ src: String, _ dst: String) -> Bool {
    let srcList = walk(src)
    let dstSet = Set(walk(dst))
    var problems: [String] = []
    var files = 0
    var dirs = 0
    var links = 0
    var bytes: Int64 = 0

    for rel in srcList {
        guard let s = lstatEntry(join(src, rel)) else { continue }
        guard let d = lstatEntry(join(dst, rel)) else {
            problems.append("missing: \(rel)")
            continue
        }
        let name = rel.isEmpty ? "." : rel

        switch s.type {
        case S_IFDIR: dirs += 1
        case S_IFLNK: links += 1
        default:
            files += 1
            bytes += Int64(s.size)
        }

        if s.type != d.type {
            problems.append("type: \(name)")
            continue
        }

        if s.type == S_IFREG && s.size != d.size {
            problems.append("size: \(name)")
        } else if verifyContent && s.type == S_IFREG
            && !sameContent(join(src, rel), join(dst, rel), noCache: true)
        {
            problems.append("content: \(name)")
        }
        if s.mode != d.mode { problems.append("mode: \(name)") }

        // Directory flags and mtime change while children are written; only check them on
        // files and links.
        if s.type != S_IFDIR {
            if (s.flags & UInt32(UF_SETTABLE)) != (d.flags & UInt32(UF_SETTABLE)) {
                problems.append("flags: \(name)")
            }
            // Compare whole seconds: HFS+ keeps only seconds.
            if s.mtime.tv_sec != d.mtime.tv_sec { problems.append("mtime: \(name)") }
        }

        if s.birth.tv_sec != d.birth.tv_sec { problems.append("birth: \(name)") }
        if s.xattrs != d.xattrs { problems.append("xattr: \(name) \(s.xattrs) vs \(d.xattrs)") }
    }

    // Volume housekeeping folders exist only in the image.
    let extra = dstSet.subtracting(srcList).filter {
        !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Spotlight") && !$0.hasPrefix(".Trashes")
    }
    for rel in extra.sorted() { problems.append("extra in dst: \(rel)") }

    let gb = String(format: "%.2f GB", Double(bytes) / 1e9)
    log("verify: files \(files), dirs \(dirs), links \(links), \(gb), problems \(problems.count)")
    for p in problems.prefix(30) { log("  " + p) }
    if problems.count > 30 { log("  ... and \(problems.count - 30) more") }
    return problems.isEmpty
}

func attach(_ image: String, readonly: Bool) -> String {
    let tmp = FileManager.default.temporaryDirectory
    let mnt = tmp.appendingPathComponent("birthkeeper-\(getpid())").path
    try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)

    var args = ["/usr/bin/hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", mnt]
    if readonly { args.append("-readonly") }
    run(args + [image], capture: true)
    return mnt
}

func detach(_ mnt: String) {
    run(["/usr/bin/hdiutil", "detach", mnt], capture: true)
    try? FileManager.default.removeItem(atPath: mnt)
}

/// pack: folder -> sparse image.
/// Case 1 (no --via): the image is built at its final path. Simplest; the final disk gets the
///   image's writes as they happen.
/// Case 2 (--via <dir>): the image is built in <dir> (e.g. on the internal SSD), checked there,
///   then copied to the final path as one sequential file. Needs free space in <dir> about the
///   size of the folder.
/// Both cases check metadata against the source. With --verify-content they also byte-compare
/// every file (uncached), and case 2 also byte-compares the final copy with the staged image.
func pack(_ srcIn: String, _ image: String, via: String?) {
    let src = URL(fileURLWithPath: srcIn).standardizedFileURL.path
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: src, isDirectory: &isDir), isDir.boolValue else {
        die("not a folder: \(src)")
    }
    guard image.hasSuffix(".sparseimage") else { die("image name must end with .sparseimage") }
    guard !FileManager.default.fileExists(atPath: image) else { die("already exists: \(image)") }

    let name = (src as NSString).lastPathComponent
    let work = via.map { $0 + "/" + (image as NSString).lastPathComponent } ?? image
    if via != nil {
        guard !FileManager.default.fileExists(atPath: work) else { die("already exists: \(work)") }
    }

    // Sparse images only take the space actually written; the size is just a ceiling.
    let bytes = folderBytes(src)
    let sizeGB = max(1, Int((Double(bytes) * 1.2) / 1e9) + 2)
    let gb = String(format: "%.2f GB", Double(bytes) / 1e9)
    let then = via == nil ? "" : ", then copy to \(image)"
    log("pack: \(src) (\(gb)) -> \(work) (max \(sizeGB) GB)\(then)")

    // Build the image and copy the folder into it.
    run([
        "/usr/bin/hdiutil", "create", "-quiet", "-type", "SPARSE", "-fs", "APFS",
        "-size", "\(sizeGB)g", "-volname", name, work,
    ])
    let mnt = attach(work, readonly: false)
    let dst = mnt + "/" + name
    log("copying with ditto ...")
    run(["/usr/bin/ditto", src, dst])
    restore(src, dst)
    let good = verify(src, dst)
    detach(mnt)
    run(["/usr/bin/hdiutil", "compact", "-quiet", work])
    if !good {
        die("pack finished but verify found problems; source left untouched (image: \(work))")
    }

    if via != nil {
        log("copying image to \(image) ...")
        run(["/usr/bin/ditto", work, image])
        if fileSize(work) != fileSize(image) {
            die("final image size differs from staged image; staged image kept at \(work)")
        }
        if verifyContent {
            // Check the final copy itself: byte-for-byte against the staged image (which already
            // passed verify), read past the cache so the bytes really come off the final disk.
            log("comparing final image with staged image (uncached read) ...")
            guard sameContent(work, image, noCache: true, progress: true) else {
                die("final image bytes differ from staged image; staged image kept at \(work)")
            }
        }
        try? FileManager.default.removeItem(atPath: work)
    }

    // Lock the finished image (Finder "Locked", uchg): a locked image mounts read-only even on a
    // plain double-click, so the archive cannot be changed by accident. chflags nouchg to unlock.
    var st = stat()
    if lstat(image, &st) == 0 && chflags(image, st.st_flags | UInt32(UF_IMMUTABLE)) == 0 {
        log("locked (mounts read-only): \(image)")
    } else {
        log("warning: could not lock \(image)")
    }
    log("pack OK: \(image)")
}

/// Pick "name (from archive).ext", then "name (from archive 2).ext", ... that does not exist
/// yet.
func keepBothName(_ path: String) -> String {
    let dir = (path as NSString).deletingLastPathComponent
    let base = (path as NSString).lastPathComponent
    let ext = (base as NSString).pathExtension
    let stem = ext.isEmpty ? base : (base as NSString).deletingPathExtension

    var n = 1
    while true {
        let tag = n == 1 ? "from archive" : "from archive \(n)"
        let cand = dir + "/" + stem + " (\(tag))" + (ext.isEmpty ? "" : "." + ext)
        if lstatEntry(cand) == nil { return cand }
        n += 1
    }
}

/// Byte-compare two files. With noCache, reads bypass the unified buffer cache (F_NOCACHE),
/// so a file that was just written is read back from the disk itself, not from memory.
func sameContent(_ a: String, _ b: String, noCache: Bool = false, progress: Bool = false) -> Bool {
    let fa = open(a, O_RDONLY)
    let fb = open(b, O_RDONLY)
    defer {
        if fa >= 0 { close(fa) }
        if fb >= 0 { close(fb) }
    }
    guard fa >= 0, fb >= 0 else { return false }
    if noCache {
        _ = fcntl(fa, F_NOCACHE, 1)
        _ = fcntl(fb, F_NOCACHE, 1)
    }

    let n = 8 << 20
    // F_NOCACHE wants page-aligned buffers.
    let x = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16384)
    let y = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16384)
    defer {
        x.deallocate()
        y.deallocate()
    }

    var total: Int64 = 0
    var nextReport: Int64 = 1 << 30
    while true {
        let rx = read(fa, x, n)
        let ry = read(fb, y, n)
        if rx < 0 || ry < 0 || rx != ry { return false }
        if rx == 0 { return true }
        if memcmp(x, y, rx) != 0 { return false }

        total += Int64(rx)
        if progress && total >= nextReport {
            log(String(format: "  compared %.0f GB", Double(total) / 1e9))
            nextReport += 4 << 30
        }
    }
}

/// Copy one file or symlink with all metadata (data, xattrs, ACL, mode, flags, mtime), then the
/// birth time.
func copyItem(_ from: String, _ to: String, _ s: Entry) -> Bool {
    let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
    guard copyfile(from, to, nil, flags) == 0 else {
        log("copy failed: \(to) (\(String(cString: strerror(errno))))")
        return false
    }
    return setBirth(to, s)
}

/// Same type and same data: identical bytes for files, same target for symlinks.
func isSame(_ from: String, _ s: Entry, _ to: String, _ d: Entry) -> Bool {
    guard s.type == d.type else { return false }
    switch s.type {
    case S_IFREG:
        return s.size == d.size && sameContent(from, to)
    case S_IFLNK:
        let fm = FileManager.default
        return (try? fm.destinationOfSymbolicLink(atPath: from))
            == (try? fm.destinationOfSymbolicLink(atPath: to))
    default:
        return true
    }
}

/// Merge the image's folder into an existing folder. Never overwrites:
/// case 1: missing in dest -> copied.
/// case 2: same path, same type and identical bytes -> left alone.
/// case 3: same path but different (content or type) -> the copy from the image is saved next
///         to it as "(from archive)".
func merge(_ src: String, _ dst: String) -> Bool {
    var copied = 0
    var same = 0
    var kept: [String] = []
    var failed = 0
    var newDirs: [(String, Entry)] = []

    for rel in walk(src) where !rel.isEmpty {
        guard let s = lstatEntry(join(src, rel)) else { continue }
        let from = join(src, rel)
        let to = join(dst, rel)
        let d = lstatEntry(to)

        if s.type == S_IFDIR {
            if d == nil {
                guard mkdir(to, s.mode) == 0 else {
                    failed += 1
                    log("mkdir failed: \(to)")
                    continue
                }
                newDirs.append((to, s))
            } else if d!.type != S_IFDIR {
                failed += 1
                log("folder in image but a file in dest, skipped: \(rel)")
            }
            continue
        }

        // case 1
        guard let d = d else {
            if copyItem(from, to, s) { copied += 1 } else { failed += 1 }
            continue
        }

        // case 2
        if isSame(from, s, to, d) {
            same += 1
            continue
        }

        // case 3
        let alt = keepBothName(to)
        if copyItem(from, alt, s) {
            kept.append(String(alt.dropFirst(dst.count + 1)))
        } else {
            failed += 1
        }
    }

    // Directory times last: writing children above changed their mtimes.
    for (path, s) in newDirs.reversed() {
        _ = setTime(path, ATTR_CMN_MODTIME, s.mtime)
        _ = setTime(path, ATTR_CMN_CRTIME, s.birth)
    }

    log(
        "merge: copied \(copied), identical (left alone) \(same), kept both \(kept.count), "
            + "failed \(failed)")
    for k in kept.prefix(50) { log("  kept both: \(k)") }
    if kept.count > 50 { log("  ... and \(kept.count - 50) more") }
    return failed == 0
}

func unpack(_ image: String, _ destParent: String, merging: Bool) {
    let mnt = attach(image, readonly: true)
    let names =
        (try? FileManager.default.contentsOfDirectory(atPath: mnt))?
        .filter { !$0.hasPrefix(".") } ?? []
    guard names.count == 1 else {
        detach(mnt)
        die("expected one top folder in image, found \(names)")
    }

    let src = mnt + "/" + names[0]
    let dst = destParent + "/" + names[0]
    let exists = FileManager.default.fileExists(atPath: dst)
    if exists && !merging {
        detach(mnt)
        die("already exists: \(dst)  (use --merge to add into it without overwriting)")
    }

    var good: Bool
    if exists {
        log("unpack --merge: \(src) -> \(dst)")
        good = merge(src, dst)
    } else {
        log("unpack: \(src) -> \(dst)")
        run(["/usr/bin/ditto", src, dst])
        restore(src, dst)
        good = verify(src, dst)
    }

    detach(mnt)
    if !good { die("unpack finished with problems") }
    log("unpack OK: \(dst)")
}

// MARK: - main

let usage = """
    usage: birthkeeper pack    <srcdir> <image.sparseimage> [--via <stagedir>] [--verify-content]
           birthkeeper unpack  <image.sparseimage> <destparent> [--merge]
           birthkeeper restore <src> <dst>
           birthkeeper verify  <src> <dst> [--verify-content]
    """

var a = Array(CommandLine.arguments.dropFirst())
var via: String? = nil
var merging = false
if let i = a.firstIndex(of: "--via") {
    guard i + 1 < a.count else { die(usage, code: 2) }
    via = a[i + 1]
    a.removeSubrange(i...(i + 1))
}
if let i = a.firstIndex(of: "--merge") {
    merging = true
    a.remove(at: i)
}
if let i = a.firstIndex(of: "--verify-content") {
    guard a.first == "verify" || a.first == "pack" else {
        die("--verify-content is only for pack and verify", code: 2)
    }
    verifyContent = true
    a.remove(at: i)
}

guard a.count == 3 else { die(usage, code: 2) }
if via != nil && a[0] != "pack" { die("--via is only for pack", code: 2) }
if merging && a[0] != "unpack" { die("--merge is only for unpack", code: 2) }

switch a[0] {
case "pack": pack(a[1], a[2], via: via)
case "unpack": unpack(a[1], a[2], merging: merging)
case "restore": restore(a[1], a[2])
case "verify": exit(verify(a[1], a[2]) ? 0 : 1)
default: die(usage, code: 2)
}
