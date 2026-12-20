#!/usr/bin/env python3
"""Copies the PS3_GAME folder of a PS3 disc dump into a folder, the way
gt5-recomp's Linux setup wants it (GT5/vfs/PS3_GAME):

    extract-ps3-iso.py GAME DEST [--dkey KEY] [--title-ids ID,ID]

GAME  a disc image (.iso), decrypted or a Redump image with its disc key,
      or a folder dump of the disc (the folder with PS3_GAME in it)
DEST  the folder PS3_GAME goes into

A Redump image is encrypted: its files read as noise without the disc's
key. The key is the image's .dkey file (32 hex digits; found by itself next
to the image, with the same name and .dkey instead of .iso) or --dkey with
the 32 digits or a file's path. The image itself is never changed: each
sector is decrypted as it is copied.

Files already in DEST with the right size are kept, so a copy that was
stopped carries on where it stopped. Needs only Python's standard library
and, for a Redump image, OpenSSL's libcrypto (SteamOS has it).

Exit status: 0 done, 1 bad command line, 2 not a PS3 game, 3 encrypted and
no (right) key, 4 not enough space or a write failed.
"""
import argparse
import ctypes
import ctypes.util
import os
import shutil
import struct
import sys
import time
from pathlib import Path

SECTOR = 2048
CHUNK = 4096  # sectors per read: 8 MiB


class Fail(Exception):
    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code = code


# --- AES through OpenSSL's libcrypto ----------------------------------------------------
class AesEcbDecrypt:
    """AES-128-ECB decryption of whole blocks (CBC is built on it below)."""

    def __init__(self, key: bytes):
        names = [ctypes.util.find_library("crypto"), "libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so"]
        self.c = None
        for name in filter(None, names):
            try:
                self.c = ctypes.CDLL(name)
                break
            except OSError:
                continue
        if self.c is None:
            raise Fail(3, "decrypting needs OpenSSL's libcrypto, which isn't installed here")
        c = self.c
        c.EVP_CIPHER_CTX_new.restype = ctypes.c_void_p
        c.EVP_aes_128_ecb.restype = ctypes.c_void_p
        c.EVP_DecryptInit_ex.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p,
                                         ctypes.c_char_p]
        c.EVP_CIPHER_CTX_set_padding.argtypes = [ctypes.c_void_p, ctypes.c_int]
        c.EVP_DecryptUpdate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_int),
                                        ctypes.c_char_p, ctypes.c_int]
        self.ctx = c.EVP_CIPHER_CTX_new()
        if not self.ctx or c.EVP_DecryptInit_ex(self.ctx, c.EVP_aes_128_ecb(), None, key, None) != 1:
            raise Fail(3, "OpenSSL could not set up AES")
        c.EVP_CIPHER_CTX_set_padding(self.ctx, 0)

    def __call__(self, data: bytes) -> bytes:
        out = ctypes.create_string_buffer(len(data))
        n = ctypes.c_int()
        if self.c.EVP_DecryptUpdate(self.ctx, out, ctypes.byref(n), data, len(data)) != 1 or n.value != len(data):
            raise Fail(3, "OpenSSL could not decrypt")
        return out.raw


def xor(a: bytes, b: bytes) -> bytes:
    return (int.from_bytes(a, "little") ^ int.from_bytes(b, "little")).to_bytes(len(a), "little")


# --- The disc image ---------------------------------------------------------------------
class Image:
    """A PS3 disc image: its sectors, decrypted where the disc encrypts them
    (AES-128-CBC with the disc key; each sector's IV is its number)."""

    def __init__(self, path: Path):
        self.path = path
        self.file = open(path, "rb")
        self.size = path.stat().st_size
        self.aes = None
        # Sector 0: the number of plain regions, then each plain region's first and last sector;
        # the sectors between two plain regions are encrypted on the disc.
        head = self.raw(0, 1)
        count = struct.unpack_from(">I", head, 0)[0]
        self.plain = []
        if 0 < count <= 64:
            pairs = struct.unpack_from(f">{count * 2}I", head, 8)
            self.plain = [(pairs[i], pairs[i + 1]) for i in range(0, len(pairs), 2)]
        self.encrypted = []
        for (_, end), (start, _) in zip(self.plain, self.plain[1:]):
            if start > end + 1:
                self.encrypted.append((end + 1, start - 1))

    def raw(self, lba: int, count: int) -> bytes:
        self.file.seek(lba * SECTOR)
        data = self.file.read(count * SECTOR)
        if len(data) < count * SECTOR:
            raise Fail(2, f"{self.path.name} ends early (sector {lba + len(data) // SECTOR}): is the image complete?")
        return data

    def use_key(self, key: bytes) -> None:
        self.aes = AesEcbDecrypt(key)

    def decrypt(self, lba: int, data: bytes) -> bytes:
        """data: whole sectors from lba on, all of them encrypted."""
        count = len(data) // SECTOR
        chained = []
        for i in range(count):
            at = i * SECTOR
            chained.append((lba + i).to_bytes(16, "big"))
            chained.append(data[at:at + SECTOR - 16])
        return xor(self.aes(data), b"".join(chained))

    def read(self, lba: int, count: int) -> bytes:
        data = self.raw(lba, count)
        if self.aes is None:
            return data
        parts, at = [], lba
        end = lba + count
        while at < end:
            region = next(((s, e) for s, e in self.encrypted if s <= at <= e), None)
            if region:
                stop = min(end, region[1] + 1)
                piece = data[(at - lba) * SECTOR:(stop - lba) * SECTOR]
                parts.append(self.decrypt(at, piece))
            else:
                following = [s for s, _ in self.encrypted if s > at]
                stop = min([end] + following)
                parts.append(data[(at - lba) * SECTOR:(stop - lba) * SECTOR])
            at = stop
        return b"".join(parts)


class Entry:
    def __init__(self, name: str, is_dir: bool):
        self.name, self.is_dir = name, is_dir
        self.extents: list[tuple[int, int]] = []  # (first sector, bytes)

    @property
    def size(self) -> int:
        return sum(length for _, length in self.extents)


def volume_root(image: Image) -> tuple[bytes, bool]:
    """The root directory record: Joliet's when the image has it (full names),
    else the primary volume's."""
    primary = joliet = None
    for lba in range(16, 64):
        sector = image.raw(lba, 1)
        if sector[1:6] != b"CD001":
            raise Fail(2, f"{image.path.name} is not a disc image (no ISO 9660 file system)")
        kind = sector[0]
        if kind == 1 and primary is None:
            primary = sector[156:190]
        elif kind == 2 and sector[88:91] in (b"%/@", b"%/C", b"%/E"):
            joliet = sector[156:190]
        elif kind == 255:
            break
    if joliet is not None:
        return joliet, True
    if primary is None:
        raise Fail(2, f"{image.path.name} has no primary volume descriptor")
    return primary, False


def list_dir(image: Image, record: bytes, joliet: bool) -> list[Entry]:
    lba, length = struct.unpack_from("<I", record, 2)[0], struct.unpack_from("<I", record, 10)[0]
    data = image.read(lba, (length + SECTOR - 1) // SECTOR)[:length]
    entries: list[Entry] = []
    at, pending = 0, None
    while at < len(data):
        size = data[at]
        if size == 0:  # records don't cross sectors: the rest of this one is padding
            at = (at // SECTOR + 1) * SECTOR
            continue
        rec = data[at:at + size]
        at += size
        name_len = rec[32]
        raw_name = rec[33:33 + name_len]
        if raw_name in (b"\0", b"\1"):
            continue
        name = raw_name.decode("utf-16-be" if joliet else "latin-1", errors="replace")
        flags = rec[25]
        if not flags & 0x02:
            name = name.split(";", 1)[0]
            if name.endswith("."):
                name = name[:-1]
        extent = (struct.unpack_from("<I", rec, 2)[0], struct.unpack_from("<I", rec, 10)[0])
        if pending is not None and pending.name == name:
            pending.extents.append(extent)
        else:
            pending = Entry(name, bool(flags & 0x02))
            pending.extents.append(extent)
            pending.record = rec
            entries.append(pending)
        if not flags & 0x80:  # the last (or only) extent of this file
            pending = None
    return entries


def find(entries: list[Entry], name: str) -> "Entry | None":
    return next((e for e in entries if e.name.upper() == name.upper()), None)


def walk(image: Image, entry: Entry, joliet: bool, prefix: str = ""):
    """(relative path, Entry) for every file under a directory entry."""
    for child in list_dir(image, entry.record, joliet):
        path = f"{prefix}{child.name}"
        if child.is_dir:
            yield from walk(image, child, joliet, path + "/")
        else:
            yield path, child


def read_file_start(image: Image, entry: Entry, size: int) -> bytes:
    lba, length = entry.extents[0]
    count = max(1, (min(size, length) + SECTOR - 1) // SECTOR)
    return image.read(lba, count)[:size]


def title_id(sfo: bytes) -> str:
    """TITLE_ID from a PARAM.SFO, or ''."""
    if sfo[:4] != b"\0PSF" or len(sfo) < 20:
        return ""
    keys, values, count = struct.unpack_from("<III", sfo, 8)
    for i in range(count):
        key_at, _, length, _, value_at = struct.unpack_from("<HHIII", sfo, 20 + i * 16)
        key = sfo[keys + key_at:sfo.index(b"\0", keys + key_at)]
        if key == b"TITLE_ID":
            return sfo[values + value_at:values + value_at + length].split(b"\0", 1)[0].decode(errors="replace")
    return ""


def load_key(value: str) -> bytes:
    text = value
    path = Path(value)
    if path.is_file():
        data = path.read_bytes()
        if len(data) == 16:
            return data
        text = data.decode("ascii", errors="replace")
    text = "".join(text.split())
    try:
        key = bytes.fromhex(text)
    except ValueError:
        key = b""
    if len(key) != 16:
        raise Fail(1, "the disc key must be 32 hex digits (a Redump .dkey file holds them)")
    return key


class Progress:
    def __init__(self, total: int):
        self.total, self.done, self.last = total, 0, 0.0

    def add(self, count: int, force: bool = False) -> None:
        self.done += count
        now = time.monotonic()
        if force or now - self.last >= 5:
            self.last = now
            gib = 1024 ** 3
            print(f"  {self.done / gib:5.1f} of {self.total / gib:.1f} GB", flush=True)


def check_space(dest: Path, todo: int) -> None:
    free = shutil.disk_usage(dest).free
    if free < todo + 512 * 1024 * 1024:
        raise Fail(4, f"not enough free space in {dest}: {todo / 1024 ** 3:.1f} GB to copy, "
                      f"{free / 1024 ** 3:.1f} GB free")


def write_file(dest: Path, size: int, chunks) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    try:
        with open(part, "wb") as out:
            for chunk in chunks:
                out.write(chunk)
        if part.stat().st_size != size:
            raise Fail(4, f"{dest} came out at {part.stat().st_size} bytes instead of {size}")
        part.replace(dest)
    except OSError as error:
        raise Fail(4, f"writing {dest} failed: {error}") from error


def extract_image(path: Path, dest: Path, key_arg: "str | None", wanted: list[str]) -> None:
    image = Image(path)
    root_record, joliet = volume_root(image)
    game = find(list_dir(image, root_record, joliet), "PS3_GAME")
    if game is None or not game.is_dir:
        raise Fail(2, f"{path.name} has no PS3_GAME folder: is it a PS3 game disc?")
    files = list(walk(image, game, joliet))
    eboot = next((e for p, e in files if p.upper() == "USRDIR/EBOOT.BIN"), None)
    sfo = next((e for p, e in files if p.upper() == "PARAM.SFO"), None)
    if eboot is None or sfo is None:
        raise Fail(2, f"{path.name} has no PS3_GAME/USRDIR/EBOOT.BIN or PS3_GAME/PARAM.SFO")

    # A plain image's EBOOT.BIN starts with "SCE": else the image is encrypted (Redump).
    if read_file_start(image, eboot, 4) != b"SCE\0":
        key_source = key_arg
        if key_source is None:
            for candidate in (path.with_suffix(".dkey"), path.with_name(path.name + ".dkey")):
                if candidate.is_file():
                    key_source = str(candidate)
                    break
        if key_source is None:
            raise Fail(3, f"{path.name} is an encrypted disc image (Redump): its files can only be read with the "
                          f"disc key. Put its .dkey file next to it ({path.with_suffix('.dkey').name}) or give "
                          f"the 32 hex digits with --dkey.")
        if not image.encrypted:
            raise Fail(3, f"{path.name}'s files don't read as a PS3 game, and its first sector lists no "
                          f"encrypted part: the image may be damaged")
        image.use_key(load_key(key_source))
        if read_file_start(image, eboot, 4) != b"SCE\0":
            raise Fail(3, f"the disc key doesn't fit {path.name} (the decrypted EBOOT.BIN isn't a PS3 executable)")
        print(f"Encrypted image (Redump): decrypting with the disc key from {key_source if Path(key_source).is_file() else '--dkey'}")
    else:
        print("Decrypted image")

    tid = title_id(read_file_start(image, sfo, sfo.size))
    print(f"Game: {tid or 'unknown title ID'}")
    if wanted and tid not in wanted:
        raise Fail(2, f"{path.name} is {tid or 'an unknown game'}, not one of {', '.join(wanted)}")

    target = dest / "PS3_GAME"
    todo = [(p, e) for p, e in files if not ((target / p).is_file() and (target / p).stat().st_size == e.size)]
    total = sum(e.size for _, e in todo)
    if not todo:
        print(f"{target} is complete already ({len(files)} files)")
        return
    dest.mkdir(parents=True, exist_ok=True)
    check_space(dest, total)
    print(f"Copying {len(todo)} of {len(files)} files ({total / 1024 ** 3:.1f} GB) to {target}")
    progress = Progress(total)

    def chunks(entry: Entry):
        for lba, length in entry.extents:
            left, at = length, lba
            while left > 0:
                count = min(CHUNK, (left + SECTOR - 1) // SECTOR)
                data = image.read(at, count)[:left]
                left -= len(data)
                at += count
                progress.add(len(data))
                yield data

    for rel, entry in todo:
        write_file(target / rel, entry.size, chunks(entry))
    progress.add(0, force=True)


def copy_folder(source: Path, dest: Path, wanted: list[str]) -> None:
    game = source if source.name.upper() == "PS3_GAME" else next(
        (p for p in source.iterdir() if p.is_dir() and p.name.upper() == "PS3_GAME"), None)
    if game is None:
        raise Fail(2, f"{source} has no PS3_GAME folder: choose the folder of your disc dump that holds it")
    sfo = game / "PARAM.SFO"
    if not sfo.is_file() or not (game / "USRDIR" / "EBOOT.BIN").is_file():
        raise Fail(2, f"{game} has no PARAM.SFO or USRDIR/EBOOT.BIN")
    tid = title_id(sfo.read_bytes())
    print(f"Game: {tid or 'unknown title ID'}")
    if wanted and tid not in wanted:
        raise Fail(2, f"{source} is {tid or 'an unknown game'}, not one of {', '.join(wanted)}")
    target = dest / "PS3_GAME"
    if game.resolve() == target.resolve():
        print(f"{target} is the game folder itself: nothing to copy")
        return
    files = [p for p in sorted(game.rglob("*")) if p.is_file()]
    todo = [p for p in files if not ((target / p.relative_to(game)).is_file()
                                     and (target / p.relative_to(game)).stat().st_size == p.stat().st_size)]
    total = sum(p.stat().st_size for p in todo)
    if not todo:
        print(f"{target} is complete already ({len(files)} files)")
        return
    dest.mkdir(parents=True, exist_ok=True)
    check_space(dest, total)
    print(f"Copying {len(todo)} of {len(files)} files ({total / 1024 ** 3:.1f} GB) to {target}")
    progress = Progress(total)

    def chunks(path: Path):
        with open(path, "rb") as source_file:
            while True:
                data = source_file.read(CHUNK * SECTOR)
                if not data:
                    return
                progress.add(len(data))
                yield data

    for path in todo:
        write_file(target / path.relative_to(game), path.stat().st_size, chunks(path))
    progress.add(0, force=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("game", type=Path)
    parser.add_argument("dest", type=Path)
    parser.add_argument("--dkey", help="the disc key: 32 hex digits or a .dkey file")
    parser.add_argument("--title-ids", default="", help="accept only these title IDs (commas between them)")
    args = parser.parse_args(argv[1:])
    wanted = [t.strip().upper() for t in args.title_ids.split(",") if t.strip()]
    try:
        if args.dkey is not None:
            load_key(args.dkey)  # a wrong key's format is reported before anything else
        if args.game.is_dir():
            copy_folder(args.game, args.dest, wanted)
        elif args.game.is_file():
            extract_image(args.game, args.dest, args.dkey, wanted)
        else:
            raise Fail(1, f"{args.game} is neither a disc image nor a folder")
    except Fail as error:
        print(f"error: {error}", file=sys.stderr)
        return error.code
    except KeyboardInterrupt:
        print("stopped: run it again to carry on", file=sys.stderr)
        return 130
    print("Done")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
