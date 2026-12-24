"""Generate the website catalog from the exact artifacts staged for publication."""
import hashlib
import json
import pathlib
import plistlib
import sys
import zipfile

root = pathlib.Path(__file__).resolve().parents[1]
info = plistlib.loads((root / "apps/zun-mac/Info.plist").read_bytes())
version = info["CFBundleGetInfoString"].removeprefix("ZUN ")
folder, notes = map(pathlib.Path, sys.argv[1:])
filename = f"ZUN-{version}-macos-arm64.zip"
legacy = f"ZUN-Studio-{version}-macos-arm64.zip"
if (folder / legacy).read_bytes() != (folder / filename).read_bytes():
    raise SystemExit("Both updater names must point to byte-identical packages")
with zipfile.ZipFile(folder / filename) as archive:
    if (plistlib.loads(archive.read("ZUN.app/Contents/Info.plist")) != info
            or "ZUNPersonalBuild" in info or info.get("ZUNWorkspaceProtocol") != 1
            or not archive.getinfo("ZUN.app/Contents/Helpers/zun-qwen4").file_size):
        raise SystemExit("Expected the common ZUN release with Qwen4")
checksums = (folder / "SHA256SUMS.txt").read_text().splitlines()
assets = []
for name in (filename, "SHA256SUMS.txt"):
    data = (folder / name).read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if name == filename and f"{digest}  {name}" not in checksums:
        raise SystemExit("Package does not match SHA256SUMS.txt")
    assets.append(dict(name=name, size=len(data), digest="sha256:" + digest, state="uploaded"))

preview = "-alpha." in version
release = dict(tag_name="v" + version, draft=False, prerelease=preview,
               body=notes.read_text(), assets=assets)
path = root / "docs/releases.json"
catalog = [release]
if preview and path.exists():
    # Stable clients must still see the latest stable build during alpha cycles.
    catalog.extend(item for item in json.loads(path.read_text()) if not item["prerelease"])
payload = json.dumps(catalog, indent=2, ensure_ascii=False) + "\n"
if len(payload.encode()) > 131072:
    raise SystemExit("Release feed exceeds the Mac client's limit")
path.write_text(payload)
