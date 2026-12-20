#!/usr/bin/env bash
# shellcheck disable=SC2015 # (pass and fail never fail)
# Tests scripts/extract-ps3-iso.py on stand-in discs made by tests/make-test-disc.py.
#   bash tests/extract-tests.sh [--big]
# --big also tests a file over 4 GB (two ISO 9660 extents; needs about 13 GB free).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
extract="$here/../scripts/extract-ps3-iso.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 "$here/make-test-disc.py" "$work" "$@"
game="$work/tree/PS3_GAME"
failures=0
pass() { echo "ok: $1"; }
fail() { echo "FAILED: $1"; failures=$((failures + 1)); }
expect() {  # expect STATUS NAME -- command...
    local want="$1" name="$2" status=0
    shift 3
    "$@" > "$work/out.log" 2>&1 || status=$?
    if [ "$status" = "$want" ]; then pass "$name (exit $status)"; else fail "$name: exit $status, wanted $want"; cat "$work/out.log"; fi
}
same() {  # same NAME DIR
    if diff -r "$game" "$2/PS3_GAME" > /dev/null; then pass "$1: files match"; else fail "$1: files differ"; diff -rq "$game" "$2/PS3_GAME" || true; fi
}

expect 0 "decrypted image" -- python3 -I "$extract" "$work/plain.iso" "$work/a" --title-ids BCES00569,BCUS98114
same "decrypted image" "$work/a"
grep -q "^Game: BCES00569$" "$work/out.log" && pass "title ID read" || fail "title ID not read"

mv "$work/redump.dkey" "$work/redump.key.txt"
expect 3 "encrypted image without its key" -- python3 -I "$extract" "$work/redump.iso" "$work/b"
grep -q "encrypted disc image (Redump)" "$work/out.log" && pass "says it is encrypted" || fail "no encrypted note"
expect 3 "wrong key" -- python3 -I "$extract" "$work/redump.iso" "$work/b" --dkey 000102030405060708090a0b0c0d0e0f
expect 1 "malformed key" -- python3 -I "$extract" "$work/redump.iso" "$work/b" --dkey 1234
expect 0 "encrypted image, key as file" -- python3 -I "$extract" "$work/redump.iso" "$work/b" --dkey "$work/redump.key.txt"
same "encrypted image, key as file" "$work/b"
mv "$work/redump.key.txt" "$work/redump.dkey"
rm -rf "$work/b"
expect 0 "encrypted image, .dkey next to it" -- python3 -I "$extract" "$work/redump.iso" "$work/b"
same "encrypted image, .dkey next to it" "$work/b"

expect 0 "folder dump" -- python3 -I "$extract" "$work/tree" "$work/c"
same "folder dump" "$work/c"
expect 0 "PS3_GAME folder itself" -- python3 -I "$extract" "$work/tree/PS3_GAME" "$work/d"
same "PS3_GAME folder itself" "$work/d"

rm "$work/a/PS3_GAME/PARAM.SFO"
truncate -s 1000 "$work/a/PS3_GAME/USRDIR/GT.VOL"
expect 0 "carrying on after a stop" -- python3 -I "$extract" "$work/plain.iso" "$work/a"
grep -q "^Copying 2 of " "$work/out.log" && pass "copies only what is missing" || { fail "copied more than needed"; cat "$work/out.log"; }
same "carrying on after a stop" "$work/a"
expect 0 "nothing to do" -- python3 -I "$extract" "$work/plain.iso" "$work/a"
grep -q "complete already" "$work/out.log" && pass "says complete" || fail "no complete note"

expect 2 "another game" -- python3 -I "$extract" "$work/plain.iso" "$work/e" --title-ids BCUS98114
head -c 100000 /dev/urandom > "$work/noise.iso"
expect 2 "not a disc image" -- python3 -I "$extract" "$work/noise.iso" "$work/e"
expect 1 "no such file" -- python3 -I "$extract" "$work/missing.iso" "$work/e"

[ "$failures" = 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
