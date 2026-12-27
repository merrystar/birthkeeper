#!/bin/zsh
# End-to-end test: pack (direct and --via), unpack, verify, and unpack --merge.
# Builds birthkeeper into a temp dir and works only inside a temp dir.
set -euo pipefail

HERE=${0:A:h}
T=$(mktemp -d -t birthkeeper-test)
trap 'for m in $T/mnt*(N); do hdiutil detach -quiet $m 2>/dev/null || true; done; chflags -R nouchg $T 2>/dev/null; chmod -RN $T 2>/dev/null; chmod -R u+w $T 2>/dev/null; rm -rf $T' EXIT
B=$T/birthkeeper
swiftc -O -o $B $HERE/../birthkeeper.swift

# Helpers for Finder's "Date Added", which no stock tool reads or writes.
cat > $T/added.swift <<'EOF'
import Darwin
import Foundation
let a = CommandLine.arguments
var attrs = attrlist()
attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
attrs.commonattr = attrgroup_t(bitPattern: ATTR_CMN_ADDEDTIME)
if a.count == 3 {  // added <path> <epoch>: set
    var t = timespec(tv_sec: Int(a[2])!, tv_nsec: 0)
    exit(setattrlist(a[1], &attrs, &t, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)))
}
var buf = [UInt8](repeating: 0, count: 32)  // added <path>: print the epoch
guard getattrlist(a[1], &attrs, &buf, buf.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { exit(1) }
print(buf.withUnsafeBytes { $0.load(fromByteOffset: 4, as: timespec.self) }.tv_sec)
EOF
swiftc -O -o $T/added $T/added.swift

fail() { print -u2 "FAIL: $*"; exit 1 }
birth() { stat -f %SB -t %Y-%m-%d "$1" }

# Source tree: non-ASCII names, spaces, a Finder tag, a hidden flag, an executable,
# a symlink, and creation dates older than the modification dates.
S="$T/src/테스트 폴더"
mkdir -p "$S/하위 폴더"
print hello > "$S/a b.txt"
print exec > "$S/하위 폴더/한글 파일.sh"; chmod 750 "$S/하위 폴더/한글 파일.sh"
chflags hidden "$S/하위 폴더/한글 파일.sh"
ln -s "a b.txt" "$S/link"
xattr -w com.apple.metadata:_kMDItemUserTags '("Red\n6")' "$S/a b.txt"
touch -mt 202105060708.09 "$S/a b.txt"
SetFile -d '01/02/2020 03:04:05' "$S/a b.txt"
SetFile -d '03/04/2019 05:06:07' "$S/하위 폴더"
SetFile -d '05/06/2018 07:08:09' "$S"
for p in "a b.txt" "하위 폴더" "하위 폴더/한글 파일.sh"; do $T/added "$S/$p" 1577840400; done

# 1. pack directly, unpack, verify
$B pack "$S" $T/direct.sparseimage
[[ $(ls -lO $T/direct.sparseimage) == *uchg* ]] || fail "image not locked"
mkdir $T/out1
$B unpack $T/direct.sparseimage $T/out1
$B verify --verify-content "$S" "$T/out1/테스트 폴더"
[[ $(birth "$T/out1/테스트 폴더/a b.txt") == 2020-01-02 ]] || fail "file birth date lost"
[[ $(birth "$T/out1/테스트 폴더/하위 폴더") == 2019-03-04 ]] || fail "folder birth date lost"
[[ $(stat -f %Sf "$T/out1/테스트 폴더/하위 폴더/한글 파일.sh") == *hidden* ]] || fail "hidden flag lost"
for p in "a b.txt" "하위 폴더" "하위 폴더/한글 파일.sh"; do
  [[ $($T/added "$T/out1/테스트 폴더/$p") == 1577840400 ]] || fail "date added lost: $p"
done

# 2. pack --via a staging dir, with byte-for-byte checks
mkdir $T/stage $T/final
$B pack "$S" $T/final/via.sparseimage --via $T/stage --verify-content
[[ -z $(ls $T/stage) ]] || fail "staged image left behind"

# 3. a locked image mounts read-only
mkdir $T/mnt1
hdiutil attach -nobrowse -mountpoint $T/mnt1 $T/direct.sparseimage >/dev/null
mount | grep -F "$T/mnt1" | grep -q read-only || fail "locked image mounted read-write"
hdiutil detach -quiet $T/mnt1

# 4. unpack into an existing folder: refuse without --merge, never overwrite with it
D="$T/out1/테스트 폴더"
print changed > "$D/a b.txt"
print mine > "$D/new-local.txt"
rm "$D/하위 폴더/한글 파일.sh"
if $B unpack $T/direct.sparseimage $T/out1 2>/dev/null; then fail "unpack overwrote an existing folder"; fi
$B unpack $T/direct.sparseimage $T/out1 --merge
[[ $(cat "$D/a b.txt") == changed ]] || fail "merge overwrote a changed file"
[[ $(cat "$D/a b (from archive).txt") == hello ]] || fail "merge did not keep the archived copy"
[[ $(cat "$D/new-local.txt") == mine ]] || fail "merge touched a local-only file"
[[ -f "$D/하위 폴더/한글 파일.sh" ]] || fail "merge did not restore a missing file"
[[ $(birth "$D/a b (from archive).txt") == 2020-01-02 ]] || fail "merge lost the birth date"
[[ $($T/added "$D/하위 폴더/한글 파일.sh") == 1577840400 ]] || fail "merge lost the date added"

# 5. verify catches a changed creation date
SetFile -d '01/01/2025 00:00:00' "$D/하위 폴더/한글 파일.sh"
if $B verify "$S" "$D" 2>/dev/null; then fail "verify missed a changed birth date"; fi

# 6. metadata of folders, locked items and ACLs survives pack, unpack and unpack --merge
S2=$T/src/meta
mkdir -p $S2/{tagged,mode/readonly,locked,acl}
for d in tagged mode mode/readonly locked acl; do print data > $S2/$d/f.txt; done
xattr -w com.apple.metadata:_kMDItemUserTags '("Red\n6")' $S2/tagged
xattr -w com.apple.quarantine '0081;5f000000;Safari;' $S2/tagged
chflags hidden $S2/tagged
chmod +a "everyone deny delete" $S2/acl/f.txt
chmod +a "everyone deny delete,writeattr,add_file" $S2/acl
for p in locked/f.txt locked mode; do SetFile -d '01/02/2020 03:04:05' $S2/$p; done
chmod 555 $S2/mode/readonly; chmod 775 $S2/mode
chflags uchg $S2/locked/f.txt $S2/locked
$B pack $S2 $T/meta.sparseimage
mkdir -p $T/out2 $T/out3/meta
$B unpack $T/meta.sparseimage $T/out2
$B unpack $T/meta.sparseimage $T/out3 --merge
for o in $T/out2/meta $T/out3/meta; do
  # Checked without birthkeeper's own verify.
  [[ $(xattr $o/tagged) == *_kMDItemUserTags*quarantine* ]] || fail "folder xattrs lost: $o"
  [[ $(stat -f %Sf $o/tagged) == *hidden* ]] || fail "folder hidden flag lost: $o"
  [[ $(stat -f %Lp $o/mode) == 775 ]] || fail "folder mode lost: $o"
  [[ $(stat -f %Lp $o/mode/readonly) == 555 ]] || fail "read-only folder mode lost: $o"
  [[ $(stat -f %Sf $o/locked) == *uchg* && $(stat -f %Sf $o/locked/f.txt) == *uchg* ]] || fail "lock lost: $o"
  [[ $(birth $o/locked) == 2020-01-02 && $(birth $o/locked/f.txt) == 2020-01-02 ]] || fail "birth date of locked item lost: $o"
  [[ $(ls -lde $o/acl) == *"deny add_file,delete,writeattr"* && $(ls -le $o/acl/f.txt) == *"deny delete"* ]] || fail "ACL lost: $o"
done

# 7. a failed command does not leave its image mounted
mkdir $T/two; mkdir $T/two/{a,b}
hdiutil create -quiet -srcfolder $T/two -fs APFS -format UDRO $T/two.dmg
if $B unpack $T/two.dmg $T/out1 2>/dev/null; then fail "unpack accepted an image with two folders"; fi
if hdiutil info | grep -qF $T/; then fail "image left mounted"; fi

print "all tests passed"
