"""Prepare one registry candidate per library in workspace dependency order."""

import json
import subprocess
import sys
import tomllib
from pathlib import Path
from tempfile import TemporaryDirectory


def package(tag: str, output: Path) -> None:
    members = tomllib.loads(Path("Cone.toml").read_text())["workspace"][
        "default-members"
    ]
    order = []
    with TemporaryDirectory() as target:
        subprocess.run(
            ["scoop", "pm", "package", "--offline", "--target-dir", target], check=True
        )
        for member in members:
            cone = tomllib.loads((Path(member) / "Cone.toml").read_text())["cone"]
            group, name, version = cone["group"], cone["name"], cone["version"]
            if tag and not tag.startswith("v") and tag != f"{group}/{name}/v{version}":
                continue
            if tag.startswith("v") and tag != f"v{version}":
                raise SystemExit(f"{tag} does not match {name} version {version}")
            archive = Path(target, "package", group, name, f"{version}.tar.zst")
            root = output / name
            registry = ["scoop-pm", "registry"]
            subprocess.run([*registry, "init", "--root", root], check=True)
            subprocess.run([*registry, "add", "--root", root, archive], check=True)
            detail = root / "metadata" / group / name / f"{version}.json"
            metadata = json.loads(detail.read_bytes())["metadata"]
            for key in (
                "description",
                "categories",
                "keywords",
                "authors",
                "repository",
            ):
                if not metadata.get(key):
                    raise SystemExit(f"Missing {key} in {name}")
            order.append(name)
    if not order:
        raise SystemExit(f"No matching library for {tag}")
    (output / "order.txt").write_text("".join(f"{name}\n" for name in order))


if __name__ == "__main__":
    package(sys.argv[1], Path(sys.argv[2]))
