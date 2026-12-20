#!/usr/bin/env bash
# Installs GT5 Recomp (https://github.com/MormonFTP-hub/gt5-recomp), the native PC port of Gran Turismo 5,
# on an x86_64 handheld with SteamOS (ROG Ally, Steam Deck, Legion Go...), from your own disc dump, with one
# command that also works over SSH:
#
#   1. makes an Ubuntu 24.04 distrobox (SteamOS's system files are read-only; upstream builds on a Deck the
#      same way) and installs the build tools in it;
#   2. clones gt5-recomp into DIR, or updates it;
#   3. copies your disc's PS3_GAME folder into DIR/GT5/vfs: from a decrypted .iso, from a Redump .iso (with
#      its .dkey: each sector is decrypted as it is copied, the image stays as it is) or from a folder dump;
#   4. runs upstream's setup.sh in the box: ps3recomp, the game's executable unlocked from your disc, the
#      game code generated from it and built (the first time 30 to 90 minutes);
#   5. adds "Gran Turismo 5" to Steam, Game Mode included, through Decky without restarting Steam (or by
#      closing and restarting Steam without Decky).
#
#   bash steamos/install-gt5.sh GAME [DIR]
#
# GAME  your GT5 disc dump: an .iso (decrypted, or Redump with its .dkey next to it) or the folder with
#       PS3_GAME in it. Once the game files are in DIR it can be left out (write - to give a DIR).
# DIR   where gt5-recomp goes (default ~/Games/gt5-recomp; about 50 GB with the game files)
#
# The work runs as a systemd user service, so it carries on when the SSH connection drops or Ctrl+C stops
# the log: the script only follows the log (~/Games/gt5-recomp-install.log). Run the same command again to
# follow it again; when it has finished, running it again updates gt5-recomp and builds what changed.
# Stop it: systemctl --user stop gt5-recomp-install
#
# Environment:
#   GT5_BOX=NAME          the distrobox's name (default gt5)
#   GT5_DKEY=KEY          a Redump image's disc key (32 hex digits or a .dkey file) if it isn't next to it
#   GT5_REF=REF           a gt5-recomp branch or tag instead of the newest main
#   GT5_SETUP_ARGS="..."  more options for upstream's setup.sh, for example "--game-version 2.17" (Sony's
#                         update, downloaded from Sony) or "--deck" (its Steam Deck settings)
#   GT5_LINUX_FULL=1      upstream's build with the Detail settings and mirrors (not yet tried in a race)
#   GT5_ADD_TO_STEAM=0    no Steam entry
#   GT5_FOREGROUND=1      run in this terminal instead of as a service (a dropped connection stops it)
set -euo pipefail

self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
repo="$(cd "$(dirname "$self")/.." && pwd)"
game_arg="${1:-}"
[ "$game_arg" != - ] || game_arg=""
dir="${2:-$HOME/Games/gt5-recomp}"
box="${GT5_BOX:-gt5}"
upstream="${GT5_UPSTREAM:-https://github.com/MormonFTP-hub/gt5-recomp.git}"
unit=gt5-recomp-install
name="Gran Turismo 5"
known_ids="BCES00569 BCUS98114 BCAS20108"

step() { echo "==> $*"; }
fail() { echo "error: $*" >&2; exit 1; }
trap 'status=$?; echo "error: stopped at line $LINENO (exit status $status): $BASH_COMMAND" >&2' ERR

[ "$(uname -m)" = x86_64 ] || fail "this is for x86_64 handhelds: gt5-recomp's Linux build is x86-64 only for now"
[[ "$box" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail "GT5_BOX must be a plain name (letters, numbers, _ . -)"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd)"
case "$dir" in *[!A-Za-z0-9/._-]*) fail "choose a folder whose path has only plain letters, numbers, . _ and - ($dir)" ;; esac
case "$dir" in "$HOME"/*) ;; *) fail "choose a folder in your home folder ($HOME): the distrobox sees only that" ;; esac
if [ -n "$game_arg" ]; then
    [ -e "$game_arg" ] || fail "$game_arg is not there"
    game_arg="$(cd "$(dirname "$game_arg")" && pwd)/$(basename "$game_arg")"
fi
log="$(dirname "$dir")/gt5-recomp-install.log"

# --- As a service, so a dropped SSH connection doesn't stop a build of an hour --------------------------------
follow() {  # follows the service's log until it ends; returns its exit status
    local tail_pid status
    echo "Following $log (Ctrl+C stops only this, the install carries on; same command to follow it again)"
    tail -n +1 -F "$log" 2>/dev/null &
    tail_pid=$!
    while systemctl --user is-active --quiet "$unit"; do sleep 2; done
    sleep 1
    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true
    status="$(cat "$log.status" 2>/dev/null || echo unknown)"
    if [ "$status" = 0 ]; then return 0; fi
    echo "The install stopped (exit status $status): see $log" >&2
    return 1
}
if [ -z "${GT5_IN_SERVICE:-}" ] && [ "${GT5_FOREGROUND:-0}" != 1 ] && command -v systemd-run > /dev/null &&
   systemctl --user show-environment > /dev/null 2>&1; then
    if systemctl --user is-active --quiet "$unit"; then
        echo "The install is already running."
        trap - ERR
        follow
        exit $?
    fi
    if [ -z "$game_arg" ] && [ ! -f "$dir/GT5/vfs/PS3_GAME/USRDIR/EBOOT.BIN" ]; then
        echo "usage: bash steamos/install-gt5.sh GAME [DIR]   (GAME: your GT5 .iso or disc folder)" >&2
        found="$(find "$HOME/Downloads" "$HOME/Games" -maxdepth 2 \( -iname '*.iso' -o -iname '*.dkey' \) 2>/dev/null |
                 grep -iE 'gran|turismo|gt5|bces00569|bcus98114' || true)"
        [ -z "$found" ] || printf 'Found here:\n%s\n' "$found" >&2
        exit 1
    fi
    [ ! -f "$log" ] || mv -f "$log" "$log.prev"
    rm -f "$log.status"
    : > "$log"
    env_args=(--setenv=GT5_IN_SERVICE=1 --setenv=PATH="$PATH" --setenv=USER="${USER:-$(id -un)}" --setenv=LANG="${LANG:-C.UTF-8}")
    while IFS= read -r var; do env_args+=(--setenv="$var=${!var}"); done < <(compgen -e | grep '^GT5_' || true)
    inhibit=()
    if command -v systemd-inhibit > /dev/null && systemd-inhibit --what=sleep:idle --who=gt5 --why=test true 2>/dev/null; then
        inhibit=(systemd-inhibit --what=sleep:idle --who="GT5 Recomp" --why="Installing Gran Turismo 5")
    fi
    systemd-run --user --quiet --collect --unit="$unit" --working-directory="$repo" \
        -p StandardOutput="append:$log" -p StandardError="append:$log" "${env_args[@]}" \
        "${inhibit[@]}" /usr/bin/env bash "$self" "${game_arg:--}" "$dir" ||
        fail "could not start the install as a service: run it with GT5_FOREGROUND=1 in front instead"
    trap - ERR
    follow
    exit $?
fi
if [ -n "${GT5_IN_SERVICE:-}" ]; then
    trap 'echo $? > "$log.status"' EXIT
fi

# --- The distrobox ---------------------------------------------------------------------------------------------
command -v distrobox > /dev/null || fail "distrobox is not installed: SteamOS 3.5 and newer have it (Desktop Mode, Konsole: distrobox --version)"
enter=(distrobox enter --name "$box" --no-tty --)
in_box() { "${enter[@]}" bash -c "$1"; }
boxes="$(distrobox list 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk -F'|' 'NR > 1 { gsub(/ /, "", $2); print $2 }' || true)"
if ! grep -qx "$box" <<< "$boxes"; then
    step "Making the distrobox $box (Ubuntu 24.04; a few minutes)"
    distrobox create --yes --name "$box" --image docker.io/library/ubuntu:24.04 \
        --additional-packages "git python3 python3-venv ca-certificates" ||
        fail "distrobox could not make the box $box (is podman working? podman info)"
fi
step "Starting the distrobox $box (the first start sets it up: a few minutes)"
# shellcheck disable=SC2016 # (expanded in the box)
in_box 'echo "box ready: $(. /etc/os-release && echo "$PRETTY_NAME")"' || fail "the distrobox $box does not start"
in_box 'sudo -n true' 2>/dev/null || fail "sudo inside the box $box asks for a password: this script needs a box made by distrobox (remove it with: distrobox rm $box)"

# --- gt5-recomp -------------------------------------------------------------------------------------------------
step "Getting gt5-recomp in $dir"
apt_get="sudo env DEBIAN_FRONTEND=noninteractive apt-get -q"
in_box "command -v git > /dev/null || { $apt_get update && $apt_get install -y git ca-certificates; }" ||
    fail "git could not be installed in the box (see above)"
if [ ! -d "$dir/.git" ]; then
    if [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
        fail "$dir is not empty and not a gt5-recomp folder: choose another DIR"
    fi
    in_box "git clone '$upstream' '$dir'"
fi
ref="${GT5_REF:-}"
[[ "$ref" =~ ^[A-Za-z0-9._/-]*$ ]] || fail "GT5_REF must be a plain branch or tag name"
in_box "cd '$dir' && git fetch --quiet --tags origin && if [ -n '$ref' ]; then git checkout --quiet '$ref'; else git checkout --quiet main && git merge --quiet --ff-only origin/main; fi" ||
    fail "could not update $dir (local changes? see git -C '$dir' status)"
# Our start script is no part of gt5-recomp: git leaves it alone.
grep -qsx '/steam/' "$dir/.git/info/exclude" || echo '/steam/' >> "$dir/.git/info/exclude"
echo "gt5-recomp $(git -C "$dir" describe --tags --always 2>/dev/null || true) ($(git -C "$dir" log -1 --format=%cs 2>/dev/null || true))"

# --- The build tools ----------------------------------------------------------------------------------------------
step "Installing the build tools in the box"
# The list setup.sh --install-deps would install with apt; installed here without questions (tzdata).
pkgs="$(sed -n '/^if have apt-get; then/,/^elif/ s/^[[:space:]]*PKGS="\(.*\)"$/\1/p' "$dir/setup.sh")"
[ -n "$pkgs" ] || pkgs="git python3 python3-venv python3-pip clang lld cmake ninja-build pkg-config libsdl2-dev libvulkan-dev glslang-dev glslang-tools libavcodec-dev libavformat-dev libvulkan1 mesa-vulkan-drivers"
[[ "$pkgs" =~ ^[A-Za-z0-9.+\ -]+$ ]] || fail "setup.sh's package list looks odd: $pkgs"
in_box "$apt_get update && $apt_get install -y $pkgs" ||
    fail "installing the build tools in the box failed (see above)"

# --- Your game ----------------------------------------------------------------------------------------------------
vfs="$dir/GT5/vfs"
if [ -n "$game_arg" ]; then
    step "Copying your game's PS3_GAME folder into $vfs (10 to 20 minutes)"
    extract=(python3 -I "$repo/scripts/extract-ps3-iso.py" "$game_arg" "$vfs")
    [ -z "${GT5_DKEY:-}" ] || extract+=(--dkey "$GT5_DKEY")
    # (SteamOS has python3; elsewhere the box's does it.)
    command -v python3 > /dev/null || extract=("${enter[@]}" "${extract[@]}")
    "${extract[@]}" | tee "$log.extract" || fail "your game could not be copied (see above)"
    id="$(sed -n 's/^Game: //p' "$log.extract" | head -1)"
    rm -f "$log.extract"
    case " $known_ids " in
        *" $id "*) ;;
        *) echo "warning: $id is not one of the discs gt5-recomp knows ($known_ids): setup will say whether it fits" ;;
    esac
elif [ ! -f "$vfs/PS3_GAME/USRDIR/EBOOT.BIN" ]; then
    fail "no game files in $vfs yet: give your GT5 .iso or disc folder (bash steamos/install-gt5.sh GAME)"
else
    echo "Game files: $vfs/PS3_GAME (already there)"
fi

# --- Build ----------------------------------------------------------------------------------------------------
free_gb=$(( $(df -Pk "$dir" | awk 'NR == 2 { print $4 }') / 1024 / 1024 ))
if [ ! -x "$dir/GT5/build-linux/gt5" ] && [ "$free_gb" -lt 25 ]; then
    fail "building needs about 30 GB free in $dir, there are $free_gb GB"
fi
step "Building Gran Turismo 5 with upstream's setup.sh (first time: 30 to 90 minutes; later only what changed)"
setup_env=""
[ -z "${GT5_LINUX_FULL:-}" ] || setup_env="GT5_LINUX_FULL='${GT5_LINUX_FULL//\'/}' "
setup_args="${GT5_SETUP_ARGS:-}"
[[ "$setup_args" =~ ^[A-Za-z0-9.=\ _-]*$ ]] || fail "GT5_SETUP_ARGS may hold only plain options"
in_box "cd '$dir' && ${setup_env}bash setup.sh $setup_args" || fail "upstream's setup stopped (see above)"
[ -x "$dir/GT5/build-linux/gt5" ] || fail "setup ended without $dir/GT5/build-linux/gt5"

# --- Steam ------------------------------------------------------------------------------------------------------
mkdir -p "$dir/steam"
enter_bin="$(command -v distrobox-enter || echo /usr/bin/distrobox-enter)"
cat > "$dir/steam/gt5.sh" <<SCRIPT
#!/usr/bin/env bash
# Starts Gran Turismo 5 (gt5-recomp) in the distrobox $box. Words after it go to play.sh: "deck" gives
# upstream's Steam Deck settings, "settings" its settings program (needs a terminal).
# Written by steamos/install-gt5.sh.
exec '$enter_bin' --name '$box' -- bash '$dir/GT5/play.sh' "\$@"
SCRIPT
chmod +x "$dir/steam/gt5.sh"
echo "Start script: $dir/steam/gt5.sh"
if [ "${GT5_ADD_TO_STEAM:-1}" = 1 ]; then
    step "Adding $name to Steam"
    python3 -I "$repo/scripts/add-to-steam.py" "$dir/steam" gt5.sh "$name" ||
        echo "$name was not added to Steam. Add it yourself: in Steam (Desktop Mode), Add a Game > Add a Non-Steam Game > Browse, pick $dir/steam/gt5.sh."
fi

echo
echo "Gran Turismo 5 is ready: play it from Steam."
echo "Settings (resolution, frame rate, detail): in the box, bash '$dir/GT5/play.sh' settings"
if ! getcap "$dir/GT5/build-linux/gt5" 2>/dev/null | grep -q cap_sys_nice; then
    echo "Optional, lets the game raise its busiest threads' priority (asks for your password; again after each update):"
    echo "  sudo setcap cap_sys_nice+ep '$dir/GT5/build-linux/gt5'"
fi
