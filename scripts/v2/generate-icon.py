"""Rebuild the bundled macOS .icns icons from assets/lanes-helper-icon.png using sips and iconutil."""

from pathlib import Path
import shutil
import subprocess
import tempfile


def main():
    root = Path(__file__).resolve().parents[2]
    source = root / "assets/lanes-helper-icon.png"
    if not source.is_file():
        raise FileNotFoundError(f"Missing source icon: {source}")
    with tempfile.TemporaryDirectory() as temp:
        iconset = Path(temp) / "Lanes.iconset"
        iconset.mkdir()
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                pixels = str(size * scale)
                name = f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
                subprocess.run(
                    ["/usr/bin/sips", "-z", pixels, pixels, str(source), "--out", str(iconset / name)],
                    stdout=subprocess.DEVNULL,
                    check=True,
                )
        out = Path(temp) / "AppIcon.icns"
        subprocess.run(["/usr/bin/iconutil", "-c", "icns", str(iconset), "-o", str(out)], check=True)
        for target in (root / "packaging/AppIcon.icns", root / "helper/AppIcon.icns"):
            shutil.copy2(out, target)


if __name__ == "__main__":
    main()
