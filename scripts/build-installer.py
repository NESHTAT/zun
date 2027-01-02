"""Build a standalone macOS installer from a previously verified ZUN release ZIP."""
import hashlib
import plistlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile


def payload_version(info):
    # Match StudioUpdate.key and Install.version before generating Swift literals.
    label = info.get("CFBundleGetInfoString")
    build = info.get("CFBundleVersion")
    if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]{0,18}", build) or int(build) > sys.maxsize:
        raise ValueError("Invalid ZUN build number")
    if not isinstance(label, str) or not label.startswith("ZUN "):
        raise ValueError("Invalid ZUN version label")
    version = label.removeprefix("ZUN ")
    component = r"(0|[1-9][0-9]*)"
    match = re.fullmatch(rf"{component}\.{component}\.{component}(?:-alpha\.{component})?", version)
    if not match or len(version) + 1 >= 64 or any(int(n) > sys.maxsize for n in match.groups("0")):
        raise ValueError("Invalid ZUN version")
    return version, int(build)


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
            version, number = payload_version(info)
            for name in ("Studio.icns", "Web/mark.svg", "Web/onyx.svg"):
                (resources / Path(name).name).write_bytes(package.read(root + "Resources/" + name))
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
