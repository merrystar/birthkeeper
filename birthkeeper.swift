// birthkeeper: copy folders into/out of sparse disk images without losing creation dates.
//
// ditto, cp and hdiutil -srcfolder all reset a file's creation (birth) time to its
// modification time, and Finder's "Date Added" to now. birthkeeper copies item by item with
// copyfile, writes every other piece of metadata back, and verifies the result.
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
//           compare trees (type, size, holes, mode, group, flags, mtime, birth, added, xattrs,
//           ACL, hard links).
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
    var allocated: Int64  // bytes on disk; less than size for sparse and compressed files
    var mode: mode_t
    var gid: gid_t
    var flags: UInt32
    var mtime: timespec
    var birth: timespec
    var added: timespec?  // Finder's "Date Added"; nil if the file system has none
    var xattrs: [String]
    var acl: String  // empty: no ACL
    var inode: UInt64
    var linkCount: UInt32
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
        type: st.st_mode & S_IFMT, size: st.st_size, allocated: Int64(st.st_blocks) * 512,
        mode: st.st_mode & 0o7777, gid: st.st_gid, flags: st.st_flags, mtime: st.st_mtimespec,
        birth: st.st_birthtimespec, added: addedTime(path), xattrs: xattrNames(path),
        acl: aclText(path), inode: UInt64(st.st_ino), linkCount: UInt32(st.st_nlink))
}

func aclText(_ path: String) -> String {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return "" }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    var first: acl_entry_t? = nil
    guard acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &first) == 0 else { return "" }
    guard let text = acl_to_text(acl, nil) else { return "" }
    defer { acl_free(text) }
    return String(cString: text)
}

/// Make the ACL of to the same as that of from, without following symlinks. If from has none,
/// one that to inherited from its new parent folder is removed.
func copyACL(_ from: String, _ to: String) -> Bool {
    if aclText(from).isEmpty {
        guard !aclText(to).isEmpty else { return true }
        guard let none = acl_init(1) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(none)) }
        return acl_set_link_np(to, ACL_TYPE_EXTENDED, none) == 0
    }
    guard let acl = acl_get_link_np(from, ACL_TYPE_EXTENDED) else { return false }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    return acl_set_link_np(to, ACL_TYPE_EXTENDED, acl) == 0
}

/// True if the volume of path ignores ownership (the default for disk images): every item then
/// seems to belong to the current user and group.
func ignoresOwners(_ path: String) -> Bool {
    var fs = statfs()
    return statfs(path, &fs) != 0 || fs.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
}

/// Without root, an item can only be given to a group the user is a member of.
let ownGroups: Set<gid_t> = {
    var list = [gid_t](repeating: 0, count: Int(max(getgroups(0, nil), 1)))
    let n = getgroups(Int32(list.count), &list)
    return Set(list.prefix(Int(max(n, 0)))).union([getegid()])
}()

func xattrValue(_ path: String, _ name: String) -> Data? {
    let n = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
    guard n >= 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: max(n, 1))
    let m = getxattr(path, name, &buf, n, 0, XATTR_NOFOLLOW)
    return m == n ? Data(buf.prefix(n)) : nil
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

/// Relative paths of every entry under root (root itself is ""), folders before their contents.
/// Stops with an error if a folder cannot be read: skipping it would lose files silently.
func walk(_ rootIn: String) -> [String] {
    var root = rootIn
    while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
    let cRoot = strdup(root)
    defer { free(cRoot) }
    var argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
    guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nil) else {
        die("cannot read \(root)")
    }
    defer { fts_close(fts) }

    var out: [String] = []
    while let e = fts_read(fts) {
        let path = String(cString: e.pointee.fts_path)
        switch Int32(e.pointee.fts_info) {
        case FTS_DP: continue  // second visit of a folder, after its contents
        case FTS_DNR, FTS_ERR, FTS_NS:
            die("cannot read \(path): \(String(cString: strerror(e.pointee.fts_errno)))")
        default:
            // Cut by bytes: a name may start with a combining mark, which joins the "/".
            let rel = path.utf8.dropFirst(root.utf8.count + 1)
            out.append(e.pointee.fts_level == 0 ? "" : String(decoding: rel, as: UTF8.self))
        }
    }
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

/// Copy the creation and added times from s onto path, and with mtime also the modification time.
/// The mtime goes first: an mtime older than the birth time drags the birth time down with it,
/// so the birth time is written last.
func setTimes(_ path: String, _ s: Entry, mtime: Bool) -> Bool {
    withUnlocked(path) {
        if mtime && !setTime(path, ATTR_CMN_MODTIME, s.mtime) { return false }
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

        // Tools that keep file mtimes often lose those of symlinks.
        if setTimes(d, s, mtime: s.type == S_IFLNK) {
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

/// Metadata differences between a source item and its copy, one line each.
func differences(_ from: String, _ s: Entry, _ to: String, _ d: Entry, _ name: String)
    -> [String]
{
    guard s.type == d.type else { return ["type: \(name)"] }

    var out: [String] = []
    if s.type == S_IFREG {
        if s.size != d.size { out.append("size: \(name)") }
        // Holes filled with real zeros: same bytes, but the copy takes the full size on disk.
        // Allocation differs a little between volumes, so only look for a clear loss.
        let holes = Int64(s.size) - s.allocated
        if holes > 1 << 20 && Int64(d.size) - d.allocated < holes / 2
            && pathconf(to, _PC_MIN_HOLE_SIZE) > 0
        {
            out.append("holes: \(name)")
        }
    }
    if s.mode != d.mode { out.append("mode: \(name)") }
    if s.gid != d.gid && ownGroups.contains(s.gid) && !ignoresOwners(from) && !ignoresOwners(to) {
        out.append("group: \(name)")
    }

    // UF_TRACKED is the system's own document-tracking mark; copyfile leaves it out on purpose.
    let flagMask = UInt32(UF_SETTABLE) & ~UInt32(UF_TRACKED)
    if (s.flags & flagMask) != (d.flags & flagMask) { out.append("flags: \(name)") }

    // A folder's mtime changes whenever something is written in it; only check files and links.
    // Compare whole seconds: HFS+ keeps only seconds.
    if s.type != S_IFDIR && s.mtime.tv_sec != d.mtime.tv_sec { out.append("mtime: \(name)") }
    if s.birth.tv_sec != d.birth.tv_sec { out.append("birth: \(name)") }
    if let a = s.added, let b = d.added, a.tv_sec != b.tv_sec { out.append("added: \(name)") }
    if s.xattrs != d.xattrs {
        out.append("xattr: \(name) \(s.xattrs) vs \(d.xattrs)")
    } else {
        for x in s.xattrs where xattrValue(from, x) != xattrValue(to, x) {
            out.append("xattr value: \(name) \(x)")
        }
    }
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
    // Hard links: the first name seen for each inode. Names that share a file in src must share
    // one in dst too, and no others may.
    var srcFirst: [UInt64: String] = [:]
    var dstFirst: [UInt64: String] = [:]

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

        problems += differences(join(src, rel), s, join(dst, rel), d, name)
        if s.type == S_IFREG && d.type == S_IFREG && (s.linkCount > 1 || d.linkCount > 1) {
            let a = srcFirst[s.inode, default: rel]
            let b = dstFirst[d.inode, default: rel]
            srcFirst[s.inode] = a
            dstFirst[d.inode] = b
            if a != b { problems.append("hard link: \(name)") }
        }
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

/// Attach an image at a private mount point. Disk images ignore ownership by default, which also
/// loses the group and the sticky bit of what is written, so ask for real owners. If the image
/// belongs to another user (made on another Mac), that would lock us out of its private files:
/// then ignore ownership after all.
func attach(_ image: String, readonly: Bool) -> String {
    let tmp = FileManager.default.temporaryDirectory
    let mnt = tmp.appendingPathComponent("birthkeeper-\(getpid())").path
    try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)

    var args = ["/usr/bin/hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", mnt]
    if readonly { args.append("-readonly") }
    run(args + ["-owners", "on", image], capture: true)
    attachedMount = mnt

    var st = stat()
    let foreign = topFolders(mnt).contains {
        lstat(mnt + "/" + $0, &st) == 0 && st.st_uid != geteuid()
    }
    if foreign {
        run(["/usr/bin/hdiutil", "detach", mnt], capture: true)
        attachedMount = nil
        try? FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
        run(args + ["-owners", "off", image], capture: true)
        attachedMount = mnt
    }
    return mnt
}

/// What the user put at the top of an image: everything but the volume's housekeeping folders.
func topFolders(_ mnt: String) -> [String] {
    let housekeeping: Set = [
        ".fseventsd", ".Spotlight-V100", ".Trashes", ".TemporaryItems",
        ".DocumentRevisions-V100", ".DS_Store",
    ]
    return ((try? FileManager.default.contentsOfDirectory(atPath: mnt)) ?? [])
        .filter { !housekeeping.contains($0) }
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
    log("copying ...")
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

/// Write xattrs whose value did not survive the copy. copyfile (and ditto) let the system rewrite
/// com.apple.quarantine, which erases the download time and the app that downloaded the item.
func repairXattrs(_ from: String, _ to: String, _ s: Entry) -> Bool {
    let changed = s.xattrs.compactMap { name -> (String, Data)? in
        guard let v = xattrValue(from, name), v != xattrValue(to, name) else { return nil }
        return (name, v)
    }
    guard !changed.isEmpty else { return true }

    // xattrs of a read-only item cannot be written, not even by its owner.
    guard lchmod(to, s.mode | S_IWUSR) == 0 else { return false }
    var ok = true
    for (name, v) in changed {
        let r = v.withUnsafeBytes { setxattr(to, name, $0.baseAddress, v.count, 0, XATTR_NOFOLLOW) }
        if r != 0 { ok = false }
    }
    return lchmod(to, s.mode) == 0 && ok
}

/// Give a copied item the metadata copyfile leaves out: exact xattr values, group, times and
/// ACL. The ACL goes last because it may forbid the other changes.
func finishItem(_ from: String, _ to: String, _ s: Entry) -> Bool {
    withUnlocked(to) {
        guard repairXattrs(from, to, s) else { return false }
        if ownGroups.contains(s.gid) && !ignoresOwners(from) && !ignoresOwners(to) {
            // Changing the group clears setuid and setgid, so write the mode again.
            guard lchown(to, uid_t.max, s.gid) == 0, lchmod(to, s.mode) == 0 else { return false }
        }
        return setTimes(to, s, mtime: true) && copyACL(from, to)
    }
}

/// Copy one file, symlink or fifo with everything it has.
func copyItem(_ from: String, _ to: String, _ s: Entry) -> Bool {
    var what = COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW
    switch s.type {
    case S_IFREG, S_IFLNK:
        // DATA_SPARSE keeps holes; with DATA too, it falls back to a plain copy.
        what |= COPYFILE_DATA | COPYFILE_DATA_SPARSE | COPYFILE_EXCL
    case S_IFIFO:
        // Opening a fifo to copy it would wait forever.
        guard mkfifo(to, 0o600) == 0, lchmod(to, s.mode) == 0, lchflags(to, s.flags) == 0 else {
            log("copy failed: \(to) (\(String(cString: strerror(errno))))")
            return false
        }
        return finishItem(from, to, s)
    default:
        log("cannot copy a socket or device: \(from)")
        return false
    }
    guard copyfile(from, to, nil, copyfile_flags_t(what)) == 0 else {
        log("copy failed: \(to) (\(String(cString: strerror(errno))))")
        return false
    }
    guard finishItem(from, to, s) else {
        log("copied, but cannot set all metadata: \(to)")
        return false
    }
    return true
}

/// Give a new folder everything the original has: xattrs (tags, Finder info, quarantine ...),
/// mode, flags, group, times and ACL. Call it after the children are written: they change the
/// folder's mtime, and the mode, a lock or the ACL may forbid adding them.
func finishFolder(_ from: String, _ to: String, _ s: Entry) -> Bool {
    let flags = copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT | COPYFILE_NOFOLLOW)
    return copyfile(from, to, nil, flags) == 0 && finishItem(from, to, s)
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

/// Copy a folder to a new place (pack, unpack), or into an existing folder (unpack --merge).
/// Never overwrites:
/// case 1: missing in dest -> copied.
/// case 2: same path, same type and identical bytes -> left alone.
/// case 3: same path but different (content or type) -> the copy from the image is saved next
///         to it as "(from archive)".
/// Names of the same file (hard links) become names of one new file.
/// After a merge, everything this run wrote is checked against the image. What was already in
/// dest is not: its metadata belongs to the user. (A new folder is checked by verify instead.)
func copyTree(_ src: String, _ dst: String) -> Bool {
    let merging = lstatEntry(dst) != nil
    var copied = 0
    var same = 0
    var kept: [String] = []
    var failed = 0
    var newDirs: [(from: String, to: String, entry: Entry)] = []
    var written: [(from: String, to: String, entry: Entry)] = []
    var linked: [UInt64: String] = [:]  // inode in src -> first copy made of it

    /// Copy one item, or link it to the copy already made of the same file.
    func write(_ from: String, _ to: String, _ s: Entry) -> Bool {
        if s.type == S_IFREG && s.linkCount > 1 {
            if let first = linked[s.inode] {
                guard withUnlocked(first, { link(first, to) == 0 }) else {
                    log("cannot link: \(to) (\(String(cString: strerror(errno))))")
                    return false
                }
                written.append((from, to, s))
                return finishItem(from, to, s)  // link() resets the added time
            }
            guard copyItem(from, to, s) else { return false }
            linked[s.inode] = to
        } else {
            guard copyItem(from, to, s) else { return false }
        }
        written.append((from, to, s))
        return true
    }

    for rel in walk(src) {
        guard let s = lstatEntry(join(src, rel)) else {
            failed += 1
            log("disappeared while copying: \(rel)")
            continue
        }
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
                written.append((from, to, s))
            } else if d!.type != S_IFDIR {
                failed += 1
                log("folder in image but a file in dest, skipped: \(rel)")
            }
            continue
        }

        // case 1
        guard let d = d else {
            if write(from, to, s) { copied += 1 } else { failed += 1 }
            continue
        }

        // case 2
        if isSame(from, s, to, d) {
            same += 1
            continue
        }

        // case 3
        let alt = keepBothName(to)
        if write(from, alt, s) {
            kept.append(String(alt.dropFirst(dst.count + 1)))
        } else {
            failed += 1
        }
    }

    // Deepest folders first: finishing a parent may close it.
    for dir in newDirs.reversed() where !finishFolder(dir.from, dir.to, dir.entry) {
        failed += 1
        log("cannot set folder metadata: \(dir.to)")
    }

    guard merging else { return failed == 0 }

    log(
        "merge: copied \(copied), identical (left alone) \(same), kept both \(kept.count), "
            + "failed \(failed)")
    for k in kept.prefix(50) { log("  kept both: \(k)") }
    if kept.count > 50 { log("  ... and \(kept.count - 50) more") }

    var problems: [String] = []
    for item in written {
        let name = String(item.to.dropFirst(dst.count + 1))
        if let d = lstatEntry(item.to) {
            problems += differences(item.from, item.entry, item.to, d, name)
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
    let names = topFolders(mnt)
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
        good = copyTree(src, dst)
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
