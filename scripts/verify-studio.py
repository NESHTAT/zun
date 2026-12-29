"""Verify a packaged Studio against this checkout without executing the app."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
EXECUTABLES = ("MacOS/ZunStudio", "Helpers/zun", "Helpers/zun-metal-worker")
COPIES = {
    "Info.plist": "apps/zun-mac/Info.plist",
    "Resources/LICENSE": "LICENSE",
    "Resources/model_profiles.json": "scripts/model_profiles.json",
    "Resources/mlx_worker.py": "apps/zun-mac/mlx_worker.py",
    "Resources/Web/mark.svg": "apps/zun-web/mark.svg",
    "Resources/Web/onyx.svg": "apps/zun-web/onyx.svg",
    "Resources/Web/Inter.ttf": "apps/zun-web/Inter.ttf",
    "Resources/inter-LICENSE.txt": "docs/inter-LICENSE.txt",
    **{f"Resources/Web/{name}": f"apps/zun-web/{name}" for name in ("index.html", "chat.css", "chat.js")},
}
GENERATED = {
    "Resources/llama-b13521-bin-macos-arm64.tar.gz", "Resources/Notices/llama.cpp.txt",
    "_CodeSignature/CodeResources", "Resources/Fox.png", "Resources/Studio.icns",
    "Resources/Notices/Rust-crates.txt", "Resources/Notices/COPYRIGHT-library.html",
}


def scan(file):
    digest = hashlib.sha256()
    markers = (b"/Users/", b"/private/var/folders/", b"-----BEGIN PRIVATE KEY-----",
               b"-----BEGIN OPENSSH PRIVATE KEY-----")
    overlap = max(map(len, markers)) - 1
    tail = b""
    with file.open("rb") as stream:
        while chunk := stream.read(256 * 1024):
            digest.update(chunk)
            data = tail + chunk
            if any(marker in data for marker in markers):
                raise ValueError("private path or key marker in package")
            tail = data[-overlap:]
    return digest.digest()


def verify(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError("expected an application directory")
    contents = app / "Contents"
    executables = list(EXECUTABLES)
    additional = {}
    if source := os.environ.get("ZUN_QWEN4_WORKER"):
        executables.append("Helpers/zun-qwen4")
        for name in ("Dependencies.txt", "LICENSE.txt", "COPYRIGHT-library.html",
                     "licenses/Apache-2.0.txt", "licenses/MIT.txt"):
            additional["Resources/Notices/Qwen4/" + name] = Path(source) / "Notices" / name
        for license in (Path(source) / "Notices/licenses").glob("*.txt"):
            additional["Resources/Notices/Qwen4/licenses/" + license.name] = license
    required = set(COPIES) | GENERATED | set(executables) | set(additional)
    licenses = set()
    for file in app.rglob("*"):
        if file.is_symlink() or not file.is_relative_to(contents):
            raise ValueError("unexpected link or top-level entry")
        if file.is_dir():
            continue
        if not file.is_file() or file.stat().st_size == 0:
            raise ValueError("empty or non-regular file")
        rel = file.relative_to(contents).as_posix()
        if file.parent == contents / "Resources/Notices/licenses" and file.suffix == ".txt":
            licenses.add(file.name)
        elif rel not in required:
            raise ValueError("unexpected file in application")
        required.discard(rel)
        actual = scan(file)
        if rel == "Helpers/zun-qwen4" and actual.hex() != (ROOT / "scripts/qwen4-worker.sha256").read_text().strip():
            raise ValueError("unexpected packaged Qwen4 worker")
        if rel == "Resources/llama-b13521-bin-macos-arm64.tar.gz" and actual.hex() != "a39493159cef2d01ed895a337104afaa774d7f57fc2d93097a0f0469fa2aa506":
            raise ValueError("incorrect bundled GGUF runtime")
        if rel == "Resources/Notices/llama.cpp.txt" and actual.hex() != "94f29bbed6a22c35b992c5c6ebf0e7c92f13b836b90f36f461c9cf2f0f1d010d":
            raise ValueError("incorrect GGUF license")
        if rel in additional and actual != scan(additional[rel]):
            raise ValueError(f"incorrect Qwen4 notice: {rel}")
        if rel in COPIES and actual != scan(ROOT / COPIES[rel]):
            raise ValueError(f"resource differs from checkout: {rel}")
    if required:
        raise ValueError("missing package files: " + ", ".join(sorted(required)))
    if not {"Apache-2.0.txt", "MIT.txt"} <= licenses:
        raise ValueError("missing Rust licenses")
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if "ZUNPersonalBuild" in info or info.get("ZUNWorkspaceProtocol") != 1:
        raise ValueError("expected the common ZUN build and workspace protocol")
    if info.get("CFBundleIdentifier") != "ru.neshtat.zun.studio" or info.get("CFBundleExecutable") != "ZunStudio":
        raise ValueError("unexpected Studio identity")
    if app.name != "ZUN.app" or any(info.get(k) != "ZUN" for k in ("CFBundleName", "CFBundleDisplayName")):
        raise ValueError("unexpected Finder or Dock name")
    version = next(line.split('"')[1] for line in (ROOT / "Cargo.toml").read_text().splitlines()
                   if line.startswith("version = "))
    if info.get("CFBundleGetInfoString") != "ZUN " + version:
        raise ValueError("bundle and workspace versions differ")
    for rel in executables:
        file = contents / rel
        if not os.access(file, os.X_OK):
            raise ValueError(f"not executable: {rel}")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", file], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 -I scripts/verify-studio.py <Studio.app>")
    try:
        verify(Path(sys.argv[1]).absolute())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Studio verification failed: {error}")
    print("Studio: package layout, resources, privacy markers and code signatures OK")
