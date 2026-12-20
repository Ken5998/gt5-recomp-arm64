#!/usr/bin/env bash
# Tests steamos/install-gt5.sh on an Ubuntu 24.04 machine that stands in for both SteamOS and its Ubuntu 24.04
# distrobox: tests/shims has stand-ins for distrobox, systemd-run, systemctl and systemd-inhibit that run
# everything here. Two ways:
#
#   bash tests/steamos-install-test.sh            a stand-in gt5-recomp: the whole install as a service and in
#                                                 the foreground, the game copied from a Redump image, the Steam
#                                                 entry, an update, a second start while one runs, failures
#   bash tests/steamos-install-test.sh upstream   the real gt5-recomp: the build tools from its own list,
#                                                 ps3recomp patched, its Python packages, the game files found;
#                                                 its setup then stops at the stand-in disc's executable, which
#                                                 can't be unlocked (no real game here)
#
# Needs passwordless sudo (apt-get), xorriso and Python's cryptography package (tests/make-test-disc.py).
set -euo pipefail
mode="${1:-fake}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" SHIM_STATE="$work/shim" PATH="$here/shims:$PATH"
mkdir -p "$HOME/Downloads" "$HOME/.local/share/Steam/steamapps" "$HOME/.local/share/Steam/userdata/12345/config" "$SHIM_STATE"
for var in $(compgen -e | grep '^GT5_' || true); do unset "$var"; done
python3 "$here/make-test-disc.py" "$work/disc" > /dev/null
iso="$HOME/Downloads/Gran Turismo 5 (Europe).iso"
cp "$work/disc/redump.iso" "$iso"
cp "$work/disc/redump.dkey" "${iso%.iso}.dkey"
dir="$HOME/Games/gt5-recomp"
failures=0
pass() { echo "ok: $1"; }
fail() { echo "FAILED: $1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
run() {  # run WANTED-STATUS NAME [ENV=VALUE...] -- ARGS: the install script, its output in $work/out.log
    local want="$1" name="$2" status=0
    shift 2
    local envs=()
    while [ "$1" != -- ]; do envs+=("$1"); shift; done
    shift
    env "${envs[@]}" bash "$repo/steamos/install-gt5.sh" "$@" > "$work/out.log" 2>&1 || status=$?
    if [ "$status" = "$want" ]; then pass "$name (exit $status)"; else fail "$name: exit $status, wanted $want"; cat "$work/out.log"; fi
}
has() { grep -qF -- "$1" "$work/out.log"; }

if [ "$mode" = upstream ]; then
    run 1 "real gt5-recomp up to its executable check" GT5_FOREGROUND=1 -- "$iso"
    for line in "ps3recomp, patched" "Python environment and packages" "GT5/vfs/PS3_GAME (your disc's game data)" \
                "[missing] GT5/input/EBOOT.elf" "upstream's setup stopped"; do
        check "setup says: $line" "has \"$line\""
    done
    check "game files in place" "diff -r '$work/disc/tree/PS3_GAME' '$dir/GT5/vfs/PS3_GAME' > /dev/null"
    [ "$failures" = 0 ] || { tail -40 "$work/out.log"; echo "$failures failed"; exit 1; }
    echo "all passed"
    exit 0
fi

# A stand-in gt5-recomp: its setup.sh lists the same kind of apt packages and makes GT5/build-linux/gt5.
upstream="$work/upstream"
mkdir -p "$upstream/GT5"
cat > "$upstream/setup.sh" <<'EOF'
#!/usr/bin/env bash
have() { command -v "$1" > /dev/null 2>&1; }
if have apt-get; then
    PM="sudo apt-get install -y"
    PKGS="git python3 python3-venv"
elif have dnf; then
    PKGS="something-else"
fi
echo "stand-in setup: args=[$*] full=[${GT5_LINUX_FULL:-}]"
[ -z "${GT5_TEST_SLEEP:-}" ] || sleep "$GT5_TEST_SLEEP"
[ -z "${GT5_TEST_FAIL:-}" ] || { echo "stand-in setup: failing"; exit 1; }
[ -f GT5/vfs/PS3_GAME/USRDIR/GT.VOL ] || { echo "[missing] game"; exit 1; }
mkdir -p GT5/build-linux
printf '#!/bin/sh\necho game\n' > GT5/build-linux/gt5
chmod +x GT5/build-linux/gt5
EOF
printf '#!/usr/bin/env bash\necho "play.sh: $*"\n' > "$upstream/GT5/play.sh"
printf 'GT5/vfs/\nGT5/build-linux/\n' > "$upstream/.gitignore"
git -C "$upstream" init -q -b main
git -C "$upstream" add -A
git -C "$upstream" -c user.name=test -c user.email=test@example.com commit -qm one
export GT5_UPSTREAM="$upstream"

run 0 "first install, as a service, from a Redump image with its .dkey" -- "$iso"
check "followed the service's log" "has 'Following $HOME/Games/gt5-recomp-install.log'"
check "made the box" "has '(stand-in) box made'"
check "decrypted with the .dkey" "has 'Encrypted image (Redump)'"
check "game files copied" "diff -r '$work/disc/tree/PS3_GAME' '$dir/GT5/vfs/PS3_GAME' > /dev/null"
check "setup ran" "has 'stand-in setup: args=[]'"
check "start script runs play.sh with its words" "[ \"\$('$dir/steam/gt5.sh' deck)\" = 'play.sh: deck' ]"
check "start script hidden from git" "[ -z \"\$(git -C '$dir' status --porcelain)\" ]"
check "added to Steam" "has 'Added Gran Turismo 5 to Steam'"
check "Steam entry points at the start script" \
    "grep -qaF '\"$dir/steam/gt5.sh\"' '$HOME/.local/share/Steam/userdata/12345/config/shortcuts.vdf'"
check "says it is ready" "has 'Gran Turismo 5 is ready'"

echo "# two" >> "$upstream/setup.sh"
git -C "$upstream" -c user.name=test -c user.email=test@example.com commit -qam two
run 0 "update, without the disc" GT5_SETUP_ARGS="--deck" GT5_LINUX_FULL=1 --
check "gt5-recomp updated" "[ \"\$(git -C '$dir' rev-parse HEAD)\" = \"\$(git -C '$upstream' rev-parse HEAD)\" ]"
check "game files kept" "has 'already there'"
check "options reach setup" "has 'stand-in setup: args=[--deck] full=[1]'"
check "Steam entry kept" "has 'Gran Turismo 5 is already in Steam'"
check "previous log kept" "[ -f '$HOME/Games/gt5-recomp-install.log.prev' ]"

GT5_TEST_SLEEP=6 bash "$repo/steamos/install-gt5.sh" > "$work/first.log" 2>&1 &
first=$!
sleep 2
run 0 "a second start while one runs" --
check "says it is running and follows it" "has 'The install is already running.' && has 'Gran Turismo 5 is ready'"
if wait "$first"; then pass "the first one finished"; else fail "the first one failed"; fi

run 1 "a failing setup" GT5_TEST_FAIL=1 --
check "says the install stopped" "has 'The install stopped (exit status 1)'"
run 1 "a failing setup, in the foreground" GT5_TEST_FAIL=1 GT5_FOREGROUND=1 --
check "says which step" "has \"upstream's setup stopped\""

run 1 "no disc and no game files" -- - "$HOME/Games/other"
check "lists the dumps it found" "has 'Found here:' && has 'Gran Turismo 5 (Europe).iso'"
run 1 "a disc that isn't there" -- "$HOME/Downloads/missing.iso"
mv "${iso%.iso}.dkey" "$work/key"
run 1 "a Redump image without its key" GT5_FOREGROUND=1 -- "$iso" "$HOME/Games/third"
check "asks for the .dkey" "has 'its .dkey file next to it'"
run 0 "the key given in GT5_DKEY" GT5_FOREGROUND=1 GT5_DKEY="$work/key" GT5_ADD_TO_STEAM=0 -- "$iso" "$HOME/Games/third"
run 0 "a folder dump" GT5_FOREGROUND=1 GT5_ADD_TO_STEAM=0 -- "$work/disc/tree" "$HOME/Games/fourth"
check "folder dump copied" "diff -r '$work/disc/tree/PS3_GAME' '$HOME/Games/fourth/GT5/vfs/PS3_GAME' > /dev/null"

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
