"""Verify the Pages download and planner in an isolated Chromium profile."""
from pathlib import Path
import json
import hashlib
import os
import sys
import re
import shutil
import subprocess
import tempfile

chrome = os.environ.get("CHROME_BIN", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
docs = Path(__file__).resolve().parents[1] / "docs"
feed = (docs / "releases.json").read_bytes()
release = json.loads(feed)[0]
version = release["tag_name"].removeprefix("v")
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-alpha\.[0-9]+)?", version):
    raise SystemExit("Invalid release version")
assets = {item["name"]: item for item in release["assets"] if item["state"] == "uploaded"}
package = assets[f"ZUN-{version}-macos-arm64.zip"]
if (len(feed) > 131072 or release["draft"] or release["tag_name"] != "v" + version
        or release["prerelease"] != ("-alpha." in version) or "SHA256SUMS.txt" not in assets
        or not 0 < package["size"] <= 536870912 or not re.fullmatch("sha256:[0-9a-f]{64}", package["digest"])):
    raise SystemExit("Invalid ZUN update feed")
tag = release["tag_name"]
for name in ("README.md", "README.ru.md"):
    if f"(https://github.com/NESHTAT/zun/releases/tag/{tag})" not in (docs.parent / name).read_text():
        raise SystemExit(f"{name}: download link does not match the update feed")
if "--published" in sys.argv:
    # Check the anonymous download path directly, without shared API quotas.
    base = f"https://github.com/NESHTAT/zun/releases/download/{tag}"
    legacy = f"ZUN-Studio-{version}-macos-arm64.zip"
    for name, expected in [(package["name"], package), (legacy, package), ("SHA256SUMS.txt", assets["SHA256SUMS.txt"])]:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / name
            subprocess.run(["curl", "-q", "-fsSL", "--retry", "2", "--max-time", "60",
                            "--max-filesize", str(min(expected["size"], 536870912)),
                            "-o", str(path), f"{base}/{name}"], check=True)
            digest = hashlib.sha256()
            with path.open("rb") as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(block)
            if path.stat().st_size != expected["size"] or "sha256:" + digest.hexdigest() != expected["digest"]:
                raise SystemExit(f"Mismatched public asset: {name}")
    print("Public GitHub assets match:", tag)
script = """
<script>
window.addEventListener("load", () => {
  const lang = new URLSearchParams(location.search).get("lang");
  const zip = [...document.querySelectorAll("a.studio-zip")];
  const capacity = () => document.querySelector('#capacities [aria-pressed="true"]').value;
  const ok = document.documentElement.lang === lang &&
    document.documentElement.scrollWidth <= innerWidth + 1 &&
    zip.length === 2 && zip.every(a => a.offsetWidth > 0 && a.href ===
      "https://github.com/NESHTAT/zun/releases/download/v@VERSION@/ZUN-@VERSION@-macos-arm64.zip") &&
    document.querySelector('.release-links a[href="https://github.com/NESHTAT/zun/releases/tag/v@VERSION@"]') !== null &&
    document.querySelector('.release-links a[href="https://github.com/NESHTAT/zun/releases/download/v@VERSION@/SHA256SUMS.txt"]') !== null &&
    document.body.innerText.includes(lang === "ru" ? "На Mac" : "On this Mac") &&
    !document.body.innerText.includes("ZUN Studio") &&
    document.body.innerText.includes("Smart Select") &&
    !document.getElementById("ram") && capacity() === "36";
  const rows = document.querySelectorAll("#fit-list button");
  const choose = (id, value) => {
    const node = document.getElementById(id);
    node.value = value;
    node.dispatchEvent(new Event("input", {bubbles:true}));
  };
  choose("device", "MacBook Air");
  choose("chip", "M1");
  const small = capacity() === "8" && !document.querySelector("#fit-list .fits");
  choose("available", 8);
  const limited = rows[2].classList.contains("fits") && !rows[3].classList.contains("fits");
  choose("device", "MacBook Pro");
  choose("chip", "M5 Max");
  choose("available", 22);
  const preview = rows[6].classList.contains("fits") && document.getElementById("advanced").hidden &&
    !document.getElementById("all-models").open;
  choose("available", 21);
  document.getElementById("fit-count").click();
  rows[4].click();
  document.querySelector("#advanced summary").click();
  document.querySelector('#context [value="4"]').click();
  document.querySelector('#prompt-cache [value="1024"]').click();
  const metrics = () => [...document.querySelectorAll("#metrics strong")].map(n => n.innerText.replace(/[^0-9]/g, ""));
  const fixed = metrics().join() === "4,1438,662" && !document.getElementById("advanced").hidden;
  document.getElementById("optimize").click();
  const auto = metrics().join() === "32,1776,324" &&
    document.querySelector("#reference span:nth-child(2)").innerText.replace(/[^0-9]/g, "") === "409632768";
  document.querySelector('#prompt-cache [value="auto"]').click();
  document.querySelector('#kv-format [value="q8"]').click();
  const withCache = metrics().join() === "32,1876,224" &&
    document.getElementById("cache-policy").textContent.includes("1024") &&
    document.getElementById("kv-policy").textContent.replace(/,/g, ".").includes("2.66") &&
    document.getElementById("parts").textContent.includes("KV Q8_0");
  choose("available", 19);
  const noCache = metrics().join() === "32,1776,124";
  choose("available", 21);
  document.querySelector('#kv-format [value="fp16"]').click();
  document.querySelector('#prompt-cache [value="0"]').click();
  const blocked = !rows[6].classList.contains("fits");
  const mac = document.getElementById("device-picker");
  const chip = document.getElementById("chip-picker");
  const press = (node, key) => node.dispatchEvent(new KeyboardEvent("keydown", {key, bubbles:true}));
  mac.scrollIntoView({block:"center", behavior:"instant"});
  mac.click();
  const popup = document.getElementById("device-list");
  const bounds = popup.getBoundingClientRect();
  const fits = !popup.hidden && bounds.left >= 0 && bounds.right <= innerWidth &&
    bounds.bottom <= innerHeight && bounds.height > 100 && popup.scrollWidth <= popup.clientWidth;
  press(mac, "End");
  press(mac, "ArrowUp");
  press(mac, "Enter");
  const studio = mac.innerText.includes("Mac Studio") && popup.hidden && chip.innerText.includes("M5 Ultra");
  chip.click();
  press(chip, "Home");
  press(chip, "Escape");
  const cancelled = chip.innerText.includes("M5 Ultra") && document.getElementById("chip-list").hidden;
  chip.click();
  document.querySelector("#chip-list [role=option]").click();
  const firstChip = capacity() === "32";
  chip.click();
  document.querySelector("#chip-list [role=option]:last-child").click();
  const sizes = [...document.querySelectorAll("#capacities button")].map(b => b.value).join();
  document.querySelector("#capacities button:last-child").click();
  const verified = capacity() === "512" && document.getElementById("available").max === "512" &&
    document.querySelectorAll("#top-models button").length === 3 && !rows[12].offsetWidth;
  document.getElementById("include-external").click();
  const largest = document.querySelector("#top-models strong").innerText.includes("480B");
  document.querySelector('#ranking [value="context"]').click();
  const longest = document.querySelector("#top-models strong").innerText.includes("Qwen4");
  zip[0].focus();
  if (ok && fits && studio && cancelled && firstChip && small && limited && preview && blocked && fixed && auto && withCache && noCache && verified && largest && longest && sizes === "96,256,512" &&
      document.documentElement.scrollWidth <= innerWidth + 1 && document.activeElement === zip[0]) document.body.dataset.accepted = "yes";
});
</script>
"""
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    shutil.copytree(docs, root / "site")
    page = root / "site/index.html"
    page.write_text(page.read_text().replace("</body>", script.replace("@VERSION@", version) + "</body>"))
    for language in ("ru", "en"):
        for width in (375, 1280):
            output = subprocess.check_output([
                chrome, "--headless", "--disable-gpu", "--disable-background-networking",
                "--no-first-run", "--no-default-browser-check", f"--user-data-dir={root}/profile",
                f"--window-size={width},800", "--dump-dom", page.as_uri() + "?lang=" + language
            ], timeout=45)
            if b'data-accepted="yes"' not in output:
                raise SystemExit(f"Site check failed: {language} {width}")
            print("Download, focus, layout and RAM bounds:", language, width)
