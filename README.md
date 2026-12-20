# gt5-recomp-arm64

Scripts that set up [GT5 Recomp](https://github.com/MormonFTP-hub/gt5-recomp), the native PC port of
Gran Turismo 5 (PlayStation 3) made by static recompilation, on Linux handhelds, built on the handheld
from your own disc.

**Now:** x86_64 handhelds with SteamOS (ROG Ally, Steam Deck, Legion Go), with gt5-recomp's own native
Linux build (Vulkan, SDL2) in a distrobox, the way upstream builds it on a Steam Deck, with one command
that also works over SSH. An ARM64 build for handhelds such as the Retroid Pocket 6 may follow, as the
name says.

This repository holds scripts and tests only. It never contains the game, files from your disc, or the
code and programs generated from them, and none may be published here.

## On a SteamOS handheld

You need your own GT5 disc dump, one of the discs gt5-recomp knows (Europe BCES00569, North America
BCUS98114, Asia BCAS20108), as any of:

- a decrypted `.iso`;
- a Redump `.iso` (encrypted) with its `.dkey` file next to it, same name: each sector is decrypted as it
  is copied, the image itself is not changed;
- a folder dump of the disc (the folder with `PS3_GAME` in it).

About 50 GB free in your home folder (the game's files about 17 GB, the build about 30 GB), and an hour or
two: the first build takes 30 to 90 minutes. Keep the handheld plugged in.

In Konsole (Desktop Mode) or over SSH:

```bash
mkdir -p ~/Games && cd ~/Games
git clone https://github.com/Ken5998/gt5-recomp-arm64
bash gt5-recomp-arm64/steamos/install-gt5.sh ~/Downloads/"Gran Turismo 5 (Europe).iso"
```

The script:

1. makes an Ubuntu 24.04 distrobox called `gt5` (SteamOS's system files are read-only) and installs the
   build tools gt5-recomp's `setup.sh` lists;
2. clones gt5-recomp into `~/Games/gt5-recomp` (a second argument picks another folder), or updates it;
3. copies the disc's `PS3_GAME` folder into `~/Games/gt5-recomp/GT5/vfs`;
4. runs upstream's `setup.sh` in the box: it unlocks the game's executable from your disc, generates the
   game code from it and builds `GT5/build-linux/gt5`;
5. adds **Gran Turismo 5** to Steam, Game Mode included: through Decky Loader without restarting Steam, or
   by closing and restarting Steam when Decky isn't there.

It runs as a systemd user service, so a dropped SSH connection doesn't stop the build: the script only
follows the log, `~/Games/gt5-recomp-install.log`. Ctrl+C stops following, not the install; the same command
follows it again. `systemctl --user stop gt5-recomp-install` stops it.

**Updating:** the same command without the disc (`bash gt5-recomp-arm64/steamos/install-gt5.sh`). It pulls
the newest gt5-recomp and rebuilds only what changed.

**Settings:** upstream's settings program, in the box:

```bash
distrobox enter gt5 -- bash ~/Games/gt5-recomp/GT5/play.sh settings
```

Words in the Steam entry's launch options go to `play.sh`: `deck` starts with upstream's Steam Deck
settings (30 frames a second, light detail). More: upstream's
[Linux and Steam Deck](https://github.com/MormonFTP-hub/gt5-recomp/blob/main/docs/LINUX.md) page.

**Optional,** lets the game raise its busiest threads' priority (asks for your password; again after each
update): `sudo setcap cap_sys_nice+ep ~/Games/gt5-recomp/GT5/build-linux/gt5`

### Options

| Variable | What it does |
| --- | --- |
| `GT5_DKEY=KEY` | a Redump image's disc key (32 hex digits or a `.dkey` file) when it isn't next to the image |
| `GT5_SETUP_ARGS="..."` | more options for upstream's `setup.sh`, for example `--game-version 2.17` (Sony's update, downloaded from Sony) or `--deck` |
| `GT5_LINUX_FULL=1` | upstream's build with the Detail settings, mirrors and reflections (not yet tried in a race upstream) |
| `GT5_REF=REF` | a gt5-recomp branch or tag instead of the newest `main` |
| `GT5_BOX=NAME` | another name for the distrobox (default `gt5`) |
| `GT5_ADD_TO_STEAM=0` | no Steam entry |
| `GT5_FOREGROUND=1` | run in the terminal instead of as a service |

### Expectations

gt5-recomp's Linux build is newer than its Windows one and less tested; upstream lists what isn't on Linux
yet (the launcher window, the F1 menu, steering wheels, ultrawide). The game is limited by the processor:
upstream measured about 8 to 10 frames a second in races on a Steam Deck before its native SPU code reached
Linux, and much better since. A ROG Ally's Z1 Extreme has about twice the Deck's speed per core.

## Tests

```bash
bash tests/extract-tests.sh             # the disc copy: decrypted and Redump images, folders, resuming
bash tests/extract-tests.sh --big       # also a file over 4 GB (two ISO 9660 extents; about 30 GB free)
bash tests/steamos-install-test.sh      # the install with a stand-in gt5-recomp (Ubuntu 24.04, sudo)
bash tests/steamos-install-test.sh upstream   # with the real gt5-recomp, up to its executable check
```

They need xorriso and Python's cryptography package. CI runs them on every push.

## Credits

[GT5 Recomp](https://github.com/MormonFTP-hub/gt5-recomp) by MormonFTP-hub and contributors (MIT), built on
[ps3recomp](https://github.com/sp00nznet/ps3recomp) by sp00nznet (MIT). See [NOTICE](NOTICE).
Gran Turismo is a trademark of Sony Interactive Entertainment; this project is not affiliated with Sony
Interactive Entertainment or Polyphony Digital.
