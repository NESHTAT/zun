"""Generate the website catalog from the exact artifacts staged for publication."""
import hashlib
import json
import pathlib
import plistlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
info = plistlib.loads((root / "apps/zun-mac/Info.plist").read_bytes())
version = info["CFBundleGetInfoString"].removeprefix("ZUN ")
folder, notes = map(pathlib.Path, sys.argv[1:])
filename = f"ZUN-{version}-macos-arm64.zip"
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
