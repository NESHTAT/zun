"""Build a standalone macOS installer from a previously verified ZUN release ZIP."""
import hashlib
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


def build(archive, digest):
    data = archive.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("Unexpected release ZIP")
    target = Path("target")
    target.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target, suffix=".noindex") as folder:
        stage = Path(folder)
        app = stage / "Install ZUN.app"
        resources = app / "Contents/Resources"
        binary = app / "Contents/MacOS/Installer"
        resources.mkdir(parents=True)
        binary.parent.mkdir()
        payload = resources / "ZUN.zip"
        payload.write_bytes(data)
        with zipfile.ZipFile(payload) as package:
            root = "ZUN.app/Contents/"
            info = plistlib.loads(package.read(root + "Info.plist"))
            if info["CFBundleIdentifier"] != "ru.neshtat.zun.studio" or package.testzip():
                raise ValueError("Invalid archive")
            for name in ("Studio.icns", "Web/mark.svg", "Web/onyx.svg"):
                (resources / Path(name).name).write_bytes(package.read(root + "Resources/" + name))
        version = info["CFBundleGetInfoString"].removeprefix("ZUN ")
        number = int(info["CFBundleVersion"])
        if not version.isascii() or not all(c in "0123456789.alpha-" for c in version):
            raise ValueError("Invalid version")
        metadata = dict(CFBundleName="Install ZUN", CFBundleIdentifier="ru.neshtat.zun.installer",
                        CFBundleVersion=str(number), CFBundleExecutable="Installer",
                        CFBundleShortVersionString=info["CFBundleShortVersionString"],
                        CFBundleIconFile="Studio.icns", CFBundlePackageType="APPL",
                        LSMinimumSystemVersion=info["LSMinimumSystemVersion"], NSHighResolutionCapable=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(metadata))
        pins = stage / "Payload.swift"
        pins.write_text(f'enum Payload {{ static let sha = "{digest}", tag = "v{version}", build = {number} }}\n')
        subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-target", "arm64-apple-macosx14.0",
                        "apps/zun-mac/StudioUpdate.swift", "scripts/installer/Install.swift",
                        "scripts/installer/Window.swift", pins, "-o", binary], check=True)
        subprocess.run(["codesign", "--sign", "-", app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        app.rename(target / app.name)


if __name__ == "__main__":
    build(Path(sys.argv[1]), sys.argv[2])
