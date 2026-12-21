"""Count public ZUN package downloads, including legacy names, not users."""
import json
import re
import urllib.request


def totals(releases):
    for release in releases:
        if release.get("draft"):
            continue
        assets = [a for a in release["assets"] if re.fullmatch(
            r"ZUN-(?:Studio-)?\d+\.\d+\.\d+(?:-alpha\.\d+)?-macos-arm64\.(?:zip|dmg)", a["name"])]
        if assets:
            yield release["tag_name"], sum(a["download_count"] for a in assets)


def public_releases():
    page = 1
    while True:
        url = f"https://api.github.com/repos/NESHTAT/zun/releases?per_page=100&page={page}"
        with urllib.request.urlopen(url, timeout=15) as response:
            batch = json.load(response)
        yield from batch
        if len(batch) < 100:
            return
        page += 1


if __name__ == "__main__":
    counts = list(totals(public_releases()))
    for tag, count in counts:
        print(f"{tag}: {count}")
    print("Скачиваний ZUN:", sum(count for _, count in counts))
