// birthkeeper: copy folders into/out of sparse disk images without losing creation dates.
//
// ditto, cp and hdiutil -srcfolder all reset a file's creation (birth) time to its
// modification time, and Finder's "Date Added" to now. birthkeeper copies with ditto and then
// writes the original creation and added times back with setattrlist, and verifies the result.
//
// Commands:
//   pack    <srcdir> <image.sparseimage> [--via <stagedir>] [--verify-content]
//           folder -> new APFS sparse image (optionally built in stagedir, then copied).
//   unpack  <image.sparseimage> <destparent> [--merge]
//           image -> folder inside destparent (--merge: add into an existing folder,
//           never overwrite).
//   mount   <image.sparseimage> [--shadow [<file>]] [--verify]
//           mount an image in Finder (--shadow: mount read-write with changes written to a
//           shadow file on the local disk, leaving the original image untouched; --verify:
//           let hdiutil verify the image instead of passing -noverify).
//   unmount <image.sparseimage> [--rm-shadow]
//           detach a mounted image found via `hdiutil info` (--rm-shadow: also delete its
//           shadow file if it was mounted with one).
//   restore <src> <dst>
//           copy creation and added times from the src tree onto the dst tree.
//   verify  <src> <dst> [--verify-content]
//           compare trees (type, size, mode, flags, mtime, birth, added, xattr names, ACL).
//
// --verify-content also byte-compares every file, bypassing the cache.

import Darwin
import Foundation

// MARK: - helpers

/// Mount point of the image attached by attach(), so that die() does not leave it mounted.
var attachedMount: String? = nil

func die(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    if let mnt = attachedMount {
        attachedMount = nil  // detach() may call die() again
        detach(mnt)
    }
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
    var added: timespec?  // Finder's "Date Added"; nil if the file system has none
    var xattrs: [String]
    var acl: String  // empty: no ACL
}

/// Finder's "Date Added" (ATTR_CMN_ADDEDTIME): when the item was put into its folder. ditto and
/// cp set it to now; Finder keeps it for everything inside the item it copies.
func addedTime(_ path: String) -> timespec? {
    var attrs = attrlist()
    attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    attrs.commonattr =
        attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(bitPattern: ATTR_CMN_ADDEDTIME)
    var buf = [UInt8](repeating: 0, count: 64)
    guard getattrlist(path, &attrs, &buf, buf.count, UInt32(FSOPT_NOFOLLOW)) == 0 else {
        return nil
    }
    // Layout: u_int32_t length, attribute_set_t returned, then the time if it was returned.
    let returned = buf.withUnsafeBytes { $0.load(fromByteOffset: 4, as: attribute_set_t.self) }
    guard returned.commonattr & attrgroup_t(bitPattern: ATTR_CMN_ADDEDTIME) != 0 else {
        return nil
    }
    return buf.withUnsafeBytes {
        $0.load(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: timespec.self)
    }
}

func lstatEntry(_ path: String) -> Entry? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return Entry(
        type: st.st_mode & S_IFMT, size: st.st_size, mode: st.st_mode & 0o7777,
        flags: st.st_flags, mtime: st.st_mtimespec, birth: st.st_birthtimespec,
        added: addedTime(path), xattrs: xattrNames(path), acl: aclText(path))
}

func aclText(_ path: String) -> String {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return "" }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let text = acl_to_text(acl, nil) else { return "" }
    defer { acl_free(text) }
    return String(cString: text)
}

/// Copy the ACL of from (if it has one) onto to, without following symlinks.
func copyACL(_ from: String, _ to: String) -> Bool {
    guard let acl = acl_get_link_np(from, ACL_TYPE_EXTENDED) else { return true }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    return acl_set_link_np(to, ACL_TYPE_EXTENDED, acl) == 0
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

/// Set one common time attribute (ATTR_CMN_CRTIME, ATTR_CMN_MODTIME or ATTR_CMN_ADDEDTIME)
/// without following symlinks.
func setTime(_ path: String, _ attr: Int32, _ ts: timespec) -> Bool {
    var attrs = attrlist()
    attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    attrs.commonattr = attrgroup_t(attr)
    var t = ts
    return setattrlist(path, &attrs, &t, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) == 0
}

/// Run body with the lock flags (uchg, uappnd) of path cleared, then put them back. A locked
/// item refuses changes to its times and ACL.
func withUnlocked(_ path: String, _ body: () -> Bool) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    let locks = st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)
    guard locks != 0 else { return body() }

    guard lchflags(path, st.st_flags & ~locks) == 0 else { return false }
    let ok = body()
    return lchflags(path, st.st_flags) == 0 && ok
}

/// Copy times from s onto path. ditto keeps file mtimes but not symlink mtimes, so links get
/// their mtime set too. The mtime goes first: an mtime older than the birth time drags the
/// birth time down with it, so the birth time is written last.
func setBirth(_ path: String, _ s: Entry) -> Bool {
    withUnlocked(path) {
        if s.type == S_IFLNK && !setTime(path, ATTR_CMN_MODTIME, s.mtime) { return false }
        if let added = s.added, !setTime(path, ATTR_CMN_ADDEDTIME, added) { return false }
        return setTime(path, ATTR_CMN_CRTIME, s.birth)
    }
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

/// Copy a whole tree with ditto, then write back what ditto cannot: birth times, and ACLs.
/// ditto renames every file into place, which an ACL that denies delete forbids, so ACLs are
/// left out of the copy and set at the end, deepest entries first (a parent's ACL may close it).
func copyTree(_ src: String, _ dst: String) -> Bool {
    run(["/usr/bin/ditto", "--noacl", src, dst])
    var good = restore(src, dst)
    for rel in walk(src).reversed() {
        let from = join(src, rel)
        let to = join(dst, rel)
        guard !aclText(from).isEmpty else { continue }
        if !withUnlocked(to, { copyACL(from, to) }) {
            good = false
            log("cannot set ACL: \(to)")
        }
    }
    return good
}

@discardableResult
func restore(_ src: String, _ dst: String) -> Bool {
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
    return failed == 0 && missing == 0
}

/// Set by --verify-content (pack, verify): also byte-compare every file, uncached.
var verifyContent = false

/// Metadata differences between a source entry and its copy, one line each.
func differences(_ s: Entry, _ d: Entry, _ name: String) -> [String] {
    guard s.type == d.type else { return ["type: \(name)"] }

    var out: [String] = []
    if s.type == S_IFREG && s.size != d.size { out.append("size: \(name)") }
    if s.mode != d.mode { out.append("mode: \(name)") }

    // UF_TRACKED is the system's own document-tracking mark; copyfile leaves it out on purpose.
    let flagMask = UInt32(UF_SETTABLE) & ~UInt32(UF_TRACKED)
    if (s.flags & flagMask) != (d.flags & flagMask) { out.append("flags: \(name)") }

    // A folder's mtime changes whenever something is written in it; only check files and links.
    // Compare whole seconds: HFS+ keeps only seconds.
    if s.type != S_IFDIR && s.mtime.tv_sec != d.mtime.tv_sec { out.append("mtime: \(name)") }
    if s.birth.tv_sec != d.birth.tv_sec { out.append("birth: \(name)") }
    if let a = s.added, let b = d.added, a.tv_sec != b.tv_sec { out.append("added: \(name)") }
    if s.xattrs != d.xattrs { out.append("xattr: \(name) \(s.xattrs) vs \(d.xattrs)") }
    if s.acl != d.acl { out.append("acl: \(name)") }
    return out
}

func logProblems(_ problems: [String]) {
    for p in problems.prefix(30) { log("  " + p) }
    if problems.count > 30 { log("  ... and \(problems.count - 30) more") }
}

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

        problems += differences(s, d, name)
        if verifyContent && s.type == S_IFREG && s.type == d.type && s.size == d.size
            && !sameContent(join(src, rel), join(dst, rel), noCache: true)
        {
            problems.append("content: \(name)")
        }
    }

    // Volume housekeeping folders exist only in the image.
    let extra = dstSet.subtracting(srcList).filter {
        !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Spotlight") && !$0.hasPrefix(".Trashes")
    }
    for rel in extra.sorted() { problems.append("extra in dst: \(rel)") }

    let gb = String(format: "%.2f GB", Double(bytes) / 1e9)
    log("verify: files \(files), dirs \(dirs), links \(links), \(gb), problems \(problems.count)")
    logProblems(problems)
    return problems.isEmpty
}

func attach(_ image: String, readonly: Bool) -> String {
    let tmp = FileManager.default.temporaryDirectory
    let mnt = tmp.appendingPathComponent("birthkeeper-\(getpid())").path
    try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)

    var args = ["/usr/bin/hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", mnt]
    if readonly { args.append("-readonly") }
    run(args + [image], capture: true)
    attachedMount = mnt
    return mnt
}

func detach(_ mnt: String) {
    attachedMount = nil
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
    let copied = copyTree(src, dst)
    let good = verify(src, dst) && copied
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

/// Copy one file or symlink with its data, xattrs, mode, flags and mtime, then the birth time and
/// the ACL. The ACL goes last because it may forbid the other changes.
func copyItem(_ from: String, _ to: String, _ s: Entry) -> Bool {
    let flags = copyfile_flags_t(
        COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
    guard copyfile(from, to, nil, flags) == 0 else {
        log("copy failed: \(to) (\(String(cString: strerror(errno))))")
        return false
    }
    guard setBirth(to, s), withUnlocked(to, { copyACL(from, to) }) else {
        log("copied, but cannot set birth or ACL: \(to)")
        return false
    }
    return true
}

/// Give a new folder everything the original has: xattrs (tags, Finder info, quarantine ...),
/// mode, flags, times and ACL. Call it after the children are written: they change the folder's
/// mtime, and the mode, a lock or the ACL may forbid adding them.
func finishFolder(_ from: String, _ to: String, _ s: Entry) -> Bool {
    let flags = copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW)
    guard copyfile(from, to, nil, flags) == 0 else { return false }
    return withUnlocked(to) {
        setTime(to, ATTR_CMN_MODTIME, s.mtime) && setBirth(to, s) && copyACL(from, to)
    }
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
/// Everything this run wrote is checked against the image at the end. What was already in dest
/// is not: its metadata belongs to the user.
func merge(_ src: String, _ dst: String) -> Bool {
    var copied = 0
    var same = 0
    var kept: [String] = []
    var failed = 0
    var newDirs: [(from: String, to: String, entry: Entry)] = []
    var written: [(to: String, entry: Entry)] = []

    for rel in walk(src) where !rel.isEmpty {
        guard let s = lstatEntry(join(src, rel)) else { continue }
        let from = join(src, rel)
        let to = join(dst, rel)
        let d = lstatEntry(to)

        if s.type == S_IFDIR {
            if d == nil {
                // Writable for now, even if the original is not; finishFolder sets the real mode.
                guard mkdir(to, 0o700) == 0 else {
                    failed += 1
                    log("mkdir failed: \(to)")
                    continue
                }
                newDirs.append((from, to, s))
                written.append((to, s))
            } else if d!.type != S_IFDIR {
                failed += 1
                log("folder in image but a file in dest, skipped: \(rel)")
            }
            continue
        }

        // case 1
        guard let d = d else {
            if copyItem(from, to, s) {
                copied += 1
                written.append((to, s))
            } else {
                failed += 1
            }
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
            written.append((alt, s))
        } else {
            failed += 1
        }
    }

    // Deepest folders first: finishing a parent may close it.
    for dir in newDirs.reversed() where !finishFolder(dir.from, dir.to, dir.entry) {
        failed += 1
        log("cannot set folder metadata: \(dir.to)")
    }

    log(
        "merge: copied \(copied), identical (left alone) \(same), kept both \(kept.count), "
            + "failed \(failed)")
    for k in kept.prefix(50) { log("  kept both: \(k)") }
    if kept.count > 50 { log("  ... and \(kept.count - 50) more") }

    var problems: [String] = []
    for item in written {
        let name = String(item.to.dropFirst(dst.count + 1))
        if let d = lstatEntry(item.to) {
            problems += differences(item.entry, d, name)
        } else {
            problems.append("missing: \(name)")
        }
    }
    log("merge check: \(written.count) new files and folders, problems \(problems.count)")
    logProblems(problems)
    return failed == 0 && problems.isEmpty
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
        let copied = copyTree(src, dst)
        good = verify(src, dst) && copied
    }

    detach(mnt)
    if !good { die("unpack finished with problems") }
    log("unpack OK: \(dst)")
}

/// Default shadow path under ~/Library/Caches/birthkeeper/<stem>.shadow (on the internal SSD).
func defaultShadowPath(for image: String) -> String {
    let base = (image as NSString).lastPathComponent
    let stem =
        base.hasSuffix(".sparseimage")
        ? String(base.dropLast(".sparseimage".count))
        : (base as NSString).deletingPathExtension
    let cacheDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/birthkeeper").path
    return cacheDir + "/" + stem + ".shadow"
}

/// Extract mount points from `hdiutil attach -plist` output.
func parseMountPoints(_ plistXML: String) -> [String] {
    guard let data = plistXML.data(using: .utf8),
        let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any],
        let entities = plist["system-entities"] as? [[String: Any]]
    else { return [] }
    return entities.compactMap { $0["mount-point"] as? String }
}

/// Mount an image for interactive use in Finder / apps.
/// Case 1 (no --shadow): mounts normally (read-only if the image is locked).
/// Case 2 (--shadow [file]): mounts read-write while keeping the original image untouched;
///   all writes go to the shadow file (defaults to ~/Library/Caches/birthkeeper/<name>.shadow).
///   If the shadow file already exists, hdiutil reuses it and preserves previous changes.
func mountImage(_ imageIn: String, shadow: String?, verifyImage: Bool) {
    let image = URL(fileURLWithPath: imageIn).standardizedFileURL.path
    guard FileManager.default.fileExists(atPath: image) else { die("not found: \(image)") }

    var args = ["/usr/bin/hdiutil", "attach", "-plist"]
    if !verifyImage { args.append("-noverify") }
    if let shadowPath = shadow {
        let resolved = URL(fileURLWithPath: shadowPath).standardizedFileURL.path
        let parent = (resolved as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true)
        } catch {
            die("cannot create shadow directory \(parent): \(error)")
        }
        let reusing = FileManager.default.fileExists(atPath: resolved)
        args += ["-shadow", resolved]
        log("mount (read-write via shadow): \(image)")
        log("\(reusing ? "reusing existing shadow file" : "shadow file"): \(resolved)")
    } else {
        log("mount: \(image)")
    }

    let xml = run(args + [image], capture: true)
    let points = parseMountPoints(xml)
    for mp in points {
        log("mounted at: \(mp)")
        print(mp)
    }
    if let shadowPath = shadow {
        let resolved = URL(fileURLWithPath: shadowPath).standardizedFileURL.path
        log("when done: birthkeeper unmount \"\(image)\" --rm-shadow")
        log("  (or manually: hdiutil detach \"\(points.first ?? image)\" && rm \"\(resolved)\")")
    }
}

struct AttachedImage {
    var imagePath: String
    var shadowPath: String?
    var devEntry: String
}

/// Normalize a path for reliable comparison across NFC/NFD (e.g. Japanese/Korean filenames)
/// and symlinks.
func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        .precomposedStringWithCanonicalMapping
}

/// Parse currently attached disk images from `hdiutil info -plist`.
func attachedImages() -> [AttachedImage] {
    let xml = run(["/usr/bin/hdiutil", "info", "-plist"], capture: true)
    guard let data = xml.data(using: .utf8),
        let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any],
        let images = plist["images"] as? [[String: Any]]
    else { return [] }

    var out: [AttachedImage] = []
    for img in images {
        guard let imgPath = img["image-path"] as? String else { continue }
        let entities = img["system-entities"] as? [[String: Any]] ?? []
        guard let dev = entities.compactMap({ $0["dev-entry"] as? String }).first else { continue }
        out.append(
            AttachedImage(
                imagePath: imgPath, shadowPath: img["shadow-path"] as? String,
                devEntry: dev))
    }
    return out
}

/// Detach an attached image identified by its .sparseimage path.
/// Case 1 (no --rm-shadow): detaches the volume and leaves any shadow file intact.
/// Case 2 (--rm-shadow): detaches the volume and deletes its shadow file. If the image is
///   already detached, still deletes the default shadow file if one exists.
func unmountImage(_ imageIn: String, removeShadow: Bool) {
    let target = canonicalPath(imageIn)
    let matches = attachedImages().filter { canonicalPath($0.imagePath) == target }
    let defShadow = defaultShadowPath(for: imageIn)

    guard let match = matches.first else {
        if removeShadow && FileManager.default.fileExists(atPath: defShadow) {
            do {
                try FileManager.default.removeItem(atPath: defShadow)
                log("already detached; removed shadow file: \(defShadow)")
                return
            } catch {
                die("already detached, and failed to remove shadow file \(defShadow): \(error)")
            }
        }
        die("not mounted: \(imageIn)")
    }

    log("unmount: \(match.imagePath) (\(match.devEntry))")
    run(["/usr/bin/hdiutil", "detach", match.devEntry], capture: true)

    if let sp = match.shadowPath {
        if removeShadow {
            do {
                try FileManager.default.removeItem(atPath: sp)
                log("removed shadow file: \(sp)")
            } catch {
                die("detached, but failed to remove shadow file \(sp): \(error)")
            }
        } else if canonicalPath(sp) == canonicalPath(defShadow) {
            log("shadow file kept: \(sp)  (re-run with --rm-shadow to delete it)")
        } else {
            log("shadow file kept: \(sp)  (delete with: rm \"\(sp)\")")
        }
    }
    log("unmount OK")
}

// MARK: - main

let usage = """
    usage: birthkeeper pack    <srcdir> <image.sparseimage> [--via <stagedir>] [--verify-content]
           birthkeeper unpack  <image.sparseimage> <destparent> [--merge]
           birthkeeper mount   <image.sparseimage> [--shadow [<file>]] [--verify]
           birthkeeper unmount <image.sparseimage> [--rm-shadow]
           birthkeeper restore <src> <dst>
           birthkeeper verify  <src> <dst> [--verify-content]
    """

var a = Array(CommandLine.arguments.dropFirst())
var via: String? = nil
var merging = false
var useShadow = false
var shadowFile: String? = nil
var verifyMount = false
var removeShadow = false
if let i = a.firstIndex(of: "--via") {
    guard i + 1 < a.count else { die(usage, code: 2) }
    via = a[i + 1]
    a.removeSubrange(i...(i + 1))
}
if let i = a.firstIndex(of: "--merge") {
    merging = true
    a.remove(at: i)
}
if let i = a.firstIndex(of: "--verify") {
    verifyMount = true
    a.remove(at: i)
}
if let i = a.firstIndex(of: "--shadow") {
    useShadow = true
    if i + 1 < a.count && !a[i + 1].hasPrefix("-") && a.count >= 4 {
        shadowFile = a[i + 1]
        a.removeSubrange(i...(i + 1))
    } else {
        a.remove(at: i)
    }
}
if let i = a.firstIndex(of: "--rm-shadow") {
    removeShadow = true
    a.remove(at: i)
}
if let i = a.firstIndex(of: "--verify-content") {
    guard a.first == "verify" || a.first == "pack" else {
        die("--verify-content is only for pack and verify", code: 2)
    }
    verifyContent = true
    a.remove(at: i)
}

if via != nil && a.first != "pack" { die("--via is only for pack", code: 2) }
if merging && a.first != "unpack" { die("--merge is only for unpack", code: 2) }
if useShadow && a.first != "mount" { die("--shadow is only for mount", code: 2) }
if verifyMount && a.first != "mount" { die("--verify is only for mount", code: 2) }
if removeShadow && a.first != "unmount" { die("--rm-shadow is only for unmount", code: 2) }

switch a.first {
case "mount":
    guard a.count == 2 else { die(usage, code: 2) }
    let shadow = useShadow ? (shadowFile ?? defaultShadowPath(for: a[1])) : nil
    mountImage(a[1], shadow: shadow, verifyImage: verifyMount)
case "unmount":
    guard a.count == 2 else { die(usage, code: 2) }
    unmountImage(a[1], removeShadow: removeShadow)
case "pack":
    guard a.count == 3 else { die(usage, code: 2) }
    pack(a[1], a[2], via: via)
case "unpack":
    guard a.count == 3 else { die(usage, code: 2) }
    unpack(a[1], a[2], merging: merging)
case "restore":
    guard a.count == 3 else { die(usage, code: 2) }
    exit(restore(a[1], a[2]) ? 0 : 1)
case "verify":
    guard a.count == 3 else { die(usage, code: 2) }
    exit(verify(a[1], a[2]) ? 0 : 1)
default:
    die(usage, code: 2)
}
