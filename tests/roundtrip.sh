#!/bin/zsh
# End-to-end test: pack (direct and --via), unpack, verify, and unpack --merge.
# Builds birthkeeper into a temp dir and works only inside a temp dir.
set -euo pipefail

HERE=${0:A:h}
T=$(mktemp -d -t birthkeeper-test)
trap 'for m in $T/mnt*(N); do hdiutil detach -quiet $m 2>/dev/null || true; done; chflags -R nouchg $T 2>/dev/null; rm -rf $T' EXIT
B=$T/birthkeeper
swiftc -O -o $B $HERE/../birthkeeper.swift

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

# 1. pack directly, unpack, verify
$B pack "$S" $T/direct.sparseimage
[[ $(ls -lO $T/direct.sparseimage) == *uchg* ]] || fail "image not locked"
mkdir $T/out1
$B unpack $T/direct.sparseimage $T/out1
$B verify --verify-content "$S" "$T/out1/테스트 폴더"
[[ $(birth "$T/out1/테스트 폴더/a b.txt") == 2020-01-02 ]] || fail "file birth date lost"
[[ $(birth "$T/out1/테스트 폴더/하위 폴더") == 2019-03-04 ]] || fail "folder birth date lost"
[[ $(stat -f %Sf "$T/out1/테스트 폴더/하위 폴더/한글 파일.sh") == *hidden* ]] || fail "hidden flag lost"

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

# 5. verify catches a changed creation date
SetFile -d '01/01/2025 00:00:00' "$D/하위 폴더/한글 파일.sh"
if $B verify "$S" "$D" 2>/dev/null; then fail "verify missed a changed birth date"; fi

print "all tests passed"
