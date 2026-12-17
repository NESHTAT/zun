"""Include the Rust standard library and linked crate notices before signing."""
import json
from pathlib import Path
import shutil
import subprocess
import sys


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def main(destination):
    destination.mkdir()
    sysroot = Path(output("rustc", "+stable", "--print", "sysroot"))
    docs = sysroot / "share/doc/rust"
    shutil.copyfile(docs / "COPYRIGHT-library.html", destination / "COPYRIGHT-library.html")
    shutil.copytree(docs / "licenses", destination / "licenses")
    metadata = json.loads(output(
        "cargo", "+stable", "metadata", "--locked", "--offline",
        "--format-version", "1", "--filter-platform", "aarch64-apple-darwin",
    ))
    packages = {p["id"]: p for p in metadata["packages"]}
    graph = {node["id"]: node["deps"] for node in metadata["resolve"]["nodes"]}
    pending = [p for p in metadata["workspace_members"] if packages[p]["name"] == "zun-cli"]
    if len(pending) != 1:
        raise ValueError("missing CLI package")
    seen = set()
    notices = []
    while pending:
        key = pending.pop()
        package = packages[key]
        if key in seen or any("proc-macro" in t["kind"] for t in package["targets"]):
            continue
        seen.add(key)
        pending.extend(dep["pkg"] for dep in graph[key]
                       if any(edge["kind"] is None for edge in dep["dep_kinds"]))
        if key in metadata["workspace_members"]:
            continue
        if "MIT" not in (package["license"] or "").split(" OR "):
            raise ValueError(f"review license for {package['name']}")
        license_file = Path(package["manifest_path"]).parent / "LICENSE-MIT"
        notices.append(f"{package['name']} {package['version']}\n\n{license_file.read_text()}")
    (destination / "Rust-crates.txt").write_text("\n\n".join(sorted(notices)))


if __name__ == "__main__":
    main(Path(sys.argv[1]))
