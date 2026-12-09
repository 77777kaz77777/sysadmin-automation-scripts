"""Regenerate the file tables between the tree markers in README.md.

Each top-level folder gets a table of its files. A file's description is its
first comment line (or a "# Description:" line) within the first five lines.
Run from the repository root: python3 .github/scripts/update_readme_tree.py
"""

import re
from pathlib import Path

FOLDER_DESCS = {
    "networking": "Networking Automation",
    "provisioning": "User Provisioning & Bootstrapping",
    "proxmox": "Proxmox Virtual Environment Scripts",
}

IGNORE = {"README.md", "tree_output.txt"}
START, END = "<!-- START_SECTION:tree -->", "<!-- END_SECTION:tree -->"


def file_description(path: Path) -> str:
    try:
        with path.open(encoding="utf-8", errors="ignore") as f:
            for _ in range(5):
                line = f.readline().strip()
                if line.startswith("# Description:"):
                    return line.removeprefix("# Description:").strip()
                if line.startswith("#") and not line.startswith(("#!", "#Requires")):
                    return line.lstrip("#").strip().replace("|", "\\|")
    except OSError:
        pass
    return ""


def build_tables(root: Path) -> str:
    out = []
    folders = sorted(
        p for p in root.iterdir() if p.is_dir() and not p.name.startswith(".")
    )
    for folder in folders:
        desc = FOLDER_DESCS.get(folder.name)
        out.append(f"### 📁 {folder.name}/" + (f" ({desc})" if desc else "") + "\n")
        out.append("| File | Description |")
        out.append("|---|---|")
        files = sorted(
            p for p in folder.iterdir() if p.is_file() and p.name not in IGNORE
        )
        if not files:
            out.append("| *(Empty)* | |")
        for f in files:
            rel = f"{folder.name}/{f.name}"
            out.append(
                f'| <a href="{rel}"><code>{f.name}</code></a> | {file_description(f)} |'
            )
        out.append("\n")
    return "\n".join(out).strip()


def main() -> None:
    root = Path(".")
    readme = root / "README.md"
    text = readme.read_text(encoding="utf-8")
    if START not in text or END not in text:
        raise SystemExit("README.md is missing the tree markers")
    pattern = re.compile(re.escape(START) + ".*?" + re.escape(END), re.DOTALL)
    updated = pattern.sub(
        lambda _: f"{START}\n{build_tables(root)}\n{END}", text, count=1
    )
    if updated != text:
        readme.write_text(updated, encoding="utf-8")
        print("README.md tables updated")
    else:
        print("README.md tables already up to date")


if __name__ == "__main__":
    main()
