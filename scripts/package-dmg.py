#!/usr/bin/env python3
"""Run from the verified release checkout: uv run scripts/package-dmg.py"""
# /// script
# requires-python = ">=3.10"
# dependencies = ["dmgbuild==1.6.7"]
# ///
import hashlib
import plistlib
from pathlib import Path
import subprocess
import tempfile

from dmgbuild import build_dmg


def main():
    app = Path("target/ZUN.app").resolve()
    subprocess.run(["python3", "-I", "scripts/verify-studio.py", app], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleGetInfoString"].removeprefix("ZUN ")
    output = app.parent / f"release-{version}" / f"ZUN-{version}-macos-arm64.dmg"
    if output.exists():
        raise FileExistsError(output)
    output.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=app.parent, suffix=".noindex") as folder:
        stage = Path(folder)
        artwork = Path(__file__).with_name("InstallArtwork.swift")
        subprocess.run(["swift", artwork, app, stage], check=True)
        image = stage / output.name
        build_dmg(str(image), "ZUN", settings={
            "format": "UDZO", "size": "200m", "filesystem": "APFS",
            "files": [str(app)], "symlinks": {"Applications": "/Applications"},
            "icon": str(app / "Contents/Resources/Studio.icns"),
            "background": str(stage / "Install.tiff"),
            "window_rect": ((160, 140), (660, 410)),
            "icon_size": 112, "text_size": 14,
            "icon_locations": {"ZUN.app": (176, 162), "Applications": (484, 162)},
        }, lookForHiDPI=False)
        subprocess.run(["hdiutil", "verify", image], check=True)
        mount = stage / "mounted"
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                        "-mountpoint", mount, image], check=True)
        try:
            if (mount / "Applications").readlink() != Path("/Applications"):
                raise ValueError("Invalid Applications link")
            subprocess.run(["python3", "-I", "scripts/verify-studio.py", mount / "ZUN.app"], check=True)
            subprocess.run(["diff", "-qr", app, mount / "ZUN.app"], check=True)
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)
        image.rename(output)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    output.with_suffix(".dmg.sha256").write_text(f"{digest}  {output.name}\n")
    print(output.name, digest)


if __name__ == "__main__":
    main()
