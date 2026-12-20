"""Prepare a candidate for a single release tag, or check each library in CI."""

import json
import subprocess
import sys
import tomllib
from pathlib import Path
from tempfile import TemporaryDirectory


def libraries(tag: str):
    workspace = tomllib.loads(Path("Cone.toml").read_text())["workspace"]
    for member in workspace["default-members"]:
        cone = tomllib.loads((Path(member) / "Cone.toml").read_text())["cone"]
        group, name, version = cone["group"], cone["name"], cone["version"]
        if not tag:
            yield group, name, version
        elif tag == f"{group}/{name}/v{version}":
            yield group, name, version
            return
    if tag:
        raise SystemExit(f"No matching library for {tag}, expected group/name/vVERSION")


def package(group: str, name: str, version: str, root: Path) -> None:
    with TemporaryDirectory() as target:
        subprocess.run(
            [
                "scoop",
                "pm",
                "package",
                "--offline",
                "-p",
                f"{group}:{name}",
                "--target-dir",
                target,
            ],
            check=True,
        )
        archive = Path(target, "package", group, name, f"{version}.tar.zst")
        registry = ["scoop-pm", "registry"]
        subprocess.run([*registry, "init", "--root", root], check=True)
        subprocess.run([*registry, "add", "--root", root, archive], check=True)
    detail = root / "metadata" / group / name / f"{version}.json"
    metadata = json.loads(detail.read_bytes())["metadata"]
    for key in ("description", "categories", "keywords", "authors", "repository"):
        if not metadata.get(key):
            raise SystemExit(f"Missing {key} in {name}")


if __name__ == "__main__":
    for group, name, version in libraries(sys.argv[1]):
        package(group, name, version, Path(sys.argv[2]) / name)
