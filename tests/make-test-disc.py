#!/usr/bin/env python3
"""Makes a small stand-in for a PS3 game disc to test extract-ps3-iso.py:

    tests/make-test-disc.py WORK [--big]

WORK/tree        the disc's files (PS3_GAME with PARAM.SFO for BCES00569, an
                 EBOOT.BIN that starts like a PS3 executable, GT.VOL, ...)
WORK/plain.iso   the image built from them with xorriso (decrypted image)
WORK/redump.iso  the same image encrypted the way a PS3 disc is (Redump image)
WORK/redump.dkey its disc key, as Redump writes it (32 hex digits)

--big adds a 4.1 GB file, which ISO 9660 stores in two extents.
Needs xorriso and Python's cryptography package.
"""
import os
import struct
import subprocess
import sys
from pathlib import Path

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

SECTOR = 2048
KEY = bytes.fromhex("00112233445566778899aabbccddeeff")


def sfo(title_id: str) -> bytes:
    """A PARAM.SFO with TITLE_ID and TITLE."""
    items = [(b"TITLE", b"Gran Turismo 5\0", 0x0204, 128), (b"TITLE_ID", title_id.encode() + b"\0", 0x0204, 16)]
    keys = b"".join(k + b"\0" for k, *_ in items)
    keys += b"\0" * (-len(keys) % 4)
    index, values, key_at = b"", b"", 0
    for key, value, fmt, max_len in items:
        index += struct.pack("<HHIII", key_at, fmt, len(value), max_len, len(values))
        values += value + b"\0" * (max_len - len(value))
        key_at += len(key) + 1
    key_table = 20 + len(index)
    return b"\0PSF" + struct.pack("<IIII", 0x101, key_table, key_table + len(keys), len(items)) + index + keys + values


def main() -> int:
    work = Path(sys.argv[1])
    big = "--big" in sys.argv
    tree = work / "tree"
    usrdir = tree / "PS3_GAME" / "USRDIR"
    (usrdir / "MOVIE").mkdir(parents=True, exist_ok=True)
    (tree / "PS3_DISC.SFB").write_bytes(b".SFB" + os.urandom(1020))
    (tree / "PS3_GAME" / "PARAM.SFO").write_bytes(sfo("BCES00569"))
    (tree / "PS3_GAME" / "ICON0.PNG").write_bytes(os.urandom(5000))
    (usrdir / "EBOOT.BIN").write_bytes(b"SCE\0" + os.urandom(300_000))
    (usrdir / "GT.VOL").write_bytes(os.urandom(9 * 1024 * 1024 + 123))
    (usrdir / "MOVIE" / "OPENING_EU.PAM").write_bytes(os.urandom(2 * 1024 * 1024))
    (usrdir / "EMPTY.DAT").write_bytes(b"")
    if big:
        with open(usrdir / "HUGE.DAT", "wb") as huge:
            block = os.urandom(1024 * 1024)
            for i in range(4100):
                huge.write(block[i % 7:] + block[:i % 7])
    plain = work / "plain.iso"
    if plain.exists():
        plain.unlink()
    subprocess.run(["xorriso", "-as", "mkisofs", "-quiet", "-iso-level", "3", "-J", "-joliet-long", "-V", "PS3VOLUME",
                    "-o", str(plain), str(tree)], check=True)
    sectors = plain.stat().st_size // SECTOR
    # Where the file data starts: after the file system's tables, as on a disc.
    report = subprocess.run(["xorriso", "-indev", str(plain), "-find", "/", "-type", "f", "-exec", "report_lba", "--"],
                            capture_output=True, text=True, check=True).stdout
    first = min(int(line.split(",")[1]) for line in report.splitlines() if line.startswith("File data lba:"))
    plain_regions = [(0, first - 1), (sectors - 16, sectors - 1)]
    table = struct.pack(">II", len(plain_regions), 0) + b"".join(struct.pack(">II", *r) for r in plain_regions)

    redump = work / "redump.iso"
    with open(plain, "rb") as source, open(redump, "wb") as out:
        for lba in range(sectors):
            data = source.read(SECTOR)
            if lba == 0:
                data = table + data[len(table):]
            elif first <= lba < sectors - 16:
                encryptor = Cipher(algorithms.AES(KEY), modes.CBC(lba.to_bytes(16, "big"))).encryptor()
                data = encryptor.update(data) + encryptor.finalize()
            out.write(data)
    (work / "redump.dkey").write_text(KEY.hex().upper())
    # The plain image's sector 0 gets the same table: a decrypted image keeps it.
    with open(plain, "r+b") as image:
        image.write(table)
    print(f"{sectors} sectors, encrypted from {first} to {sectors - 17}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
