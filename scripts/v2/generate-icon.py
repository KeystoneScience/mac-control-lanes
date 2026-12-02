"""Rebuild the bundled icon with Python's standard library and Apple's iconutil."""

from pathlib import Path
import math
import struct
import subprocess
import tempfile
import zlib


def chunk(kind, data):
    return (struct.pack(">I", len(data)) + kind + data
            + struct.pack(">I", zlib.crc32(kind + data)))


def pixel(horizontal, vertical):
    edge = math.hypot(max(abs(horizontal - 512) - 276, 0), max(abs(vertical - 512) - 276, 0))
    alpha = max(0, min(255, round(255 * (164.5 - edge))))
    color = (26, 44 + vertical // 36, 74 + vertical // 30)
    for height, left, right, ink in ((351, 290, 634, (111, 227, 218)),
                                     (512, 382, 734, (245, 251, 255)),
                                     (673, 290, 634, (111, 227, 218))):
        distance = math.hypot(horizontal - min(max(horizontal, left), right), vertical - height)
        if distance <= 41:
            color = ink
            break
    return bytes((*color, alpha))


def main():
    root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory() as temp:
        source = Path(temp) / "original.png"
        iconset = Path(temp) / "Lanes.iconset"
        iconset.mkdir()
        rows = b"".join(b"\0" + b"".join(pixel(col, row) for col in range(1024)) for row in range(1024))
        source.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", 1024, 1024, 8, 6, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                pixels = str(size * scale)
                name = f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
                subprocess.run(["/usr/bin/sips", "-z", pixels, pixels, source, "--out", iconset / name],
                               stdout=subprocess.DEVNULL, check=True)
        subprocess.run(["/usr/bin/iconutil", "-c", "icns", iconset, "-o", root / "packaging/AppIcon.icns"], check=True)


if __name__ == "__main__":
    main()
