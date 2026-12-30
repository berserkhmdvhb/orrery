"""Checks of the runbooks (tests/docs.bats runs them): links and anchors, make targets, scripts paths, record sections.

Usage: python3 -I tests/docs_check.py ROOT links|targets|scripts|records|kubectl-names|alert-runbooks
Prints one line per problem, and exits 1 if there is any. `scripts` also lists the script files the docs name when called as
`scripts-named`.
"""

import re
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
what = sys.argv[2]
FENCE = re.compile(r"^(```|~~~)")


def docs() -> list[Path]:
    files = [root / "README.md"] + sorted((root / "docs").rglob("*.md")) + sorted((root / "records").glob("*.md"))
    return [f for f in files if f.exists()]


def split(text: str) -> tuple[list[str], list[str]]:
    """(prose, code): the lines outside fenced blocks, and the fenced blocks plus inline code spans."""
    prose: list[str] = []
    code: list[str] = []
    fenced = False
    for line in text.splitlines():
        if FENCE.match(line.strip()):
            fenced = not fenced
            continue
        if fenced:
            code.append(line)
        else:
            prose.append(line)
            code.extend(re.findall(r"`([^`]+)`", line))
    return prose, code


def slug(heading: str) -> str:
    s = re.sub(r"`", "", heading.strip().lower())
    s = re.sub(r"[^\w\- ]", "", s)
    return s.replace(" ", "-")


def anchors(path: Path) -> set[str]:
    seen: dict[str, int] = {}
    out: set[str] = set()
    for line in split(path.read_text())[0]:
        m = re.match(r"^#{1,6}\s+(.*?)\s*#*$", line)
        if m:
            s = slug(m.group(1))
            n = seen.get(s, 0)
            seen[s] = n + 1
            out.add(s if n == 0 else f"{s}-{n}")
    return out


bad: list[str] = []
if what == "links":
    for f in docs():
        prose = " ".join(split(f.read_text())[0])
        prose = re.sub(r"`[^`]*`", "", prose)
        for target in re.findall(r"\]\(([^)\s]+)\)", prose):
            if re.match(r"^[a-z]+:", target):
                continue
            path, _, frag = target.partition("#")
            dest = (f.parent / path).resolve() if path else f
            rel = f.relative_to(root)
            if not dest.exists():
                bad.append(f"{rel}: broken link {target}")
            elif frag and dest.suffix == ".md" and frag not in anchors(dest):
                bad.append(f"{rel}: broken anchor {target}")
elif what == "targets":
    makefile = (root / "Makefile").read_text()
    have = set(re.findall(r"^([a-z][a-z0-9-]*):", makefile, re.M))
    for f in docs():
        for snippet in split(f.read_text())[1]:
            for t in re.findall(r"\bmake ([a-z][a-z0-9-]*)", snippet):
                if t not in have:
                    bad.append(f"{f.relative_to(root)}: unknown make target {t}")
elif what in ("scripts", "scripts-named"):
    named = set()
    for f in docs():
        for p in re.findall(r"scripts/[A-Za-z0-9_./-]+", f.read_text()):
            p = p.rstrip(".,:;")
            if "*" in p or p.endswith("/"):
                continue
            if not (root / p).exists():
                bad.append(f"{f.relative_to(root)}: no such path {p}")
            elif p.endswith(".sh"):
                named.add(p)
    if what == "scripts-named":
        print("\n".join(sorted(named)))
        sys.exit(0)
elif what == "records":
    need = re.findall(r"^## (.+)$", (root / "records/template.md").read_text(), re.M)
    for f in sorted((root / "records").glob("*.md")):
        if f.name in ("README.md", "template.md", "findings.md"):  # findings.md is a log of short entries, not an exercise
            continue
        have = {m.strip() for m in re.findall(r"^#{2,6} (.+)$", f.read_text(), re.M)}
        for n in need:
            if n not in have:
                bad.append(f"records/{f.name}: missing section {n}")
elif what == "kubectl-names":
    # `kubectl get backup` resolves to Longhorn's backups.longhorn.io, not CloudNativePG's: a resource word `backup` or `backups` after get,
    # describe, delete, edit, patch, wait or logs (alone, in a comma list, or as backup/NAME) must carry its group.
    verbs = {"get", "describe", "delete", "edit", "patch", "wait", "logs"}
    takes_value = {
        "-n",
        "--namespace",
        "-l",
        "--selector",
        "-o",
        "--output",
        "--kubeconfig",
        "-c",
        "--container",
        "--timeout",
        "--for",
        "-f",
        "--field-selector",
    }
    files = docs() + sorted((root / "gitops/app-db/restore").glob("*"))
    for f in files:
        fenced = f.suffix != ".md"  # a template's lines are all commands or comments; in a .md only fenced blocks run (prose may name the wrong form)
        for i, line in enumerate(f.read_text().splitlines(), 1):
            if f.suffix == ".md" and FENCE.match(line.strip()):
                fenced = not fenced
                continue
            if not fenced or "kubectl" not in line:
                continue
            words = line.split("kubectl", 1)[1].replace("`", " ").replace('"', " ").split()
            for j, w in enumerate(words):
                if w not in verbs:
                    continue
                k = j + 1
                while k < len(words) and words[k].startswith("-"):
                    k += 2 if words[k] in takes_value else 1
                if k < len(words):
                    for item in words[k].rstrip(",.;:)").split(","):
                        if item.split("/")[0] in ("backup", "backups"):
                            bad.append(f"{f.relative_to(root)}:{i}: bare resource word '{item}' (use backups.postgresql.cnpg.io or backups.longhorn.io)")
                break
elif what == "alert-runbooks":
    # stdin: one "alert<TAB>runbook_url" per line. Each link is a page of this repository and one of its headings.
    for line in sys.stdin.read().splitlines():
        alert, _, url = line.partition("\t")
        path, _, frag = url.partition("#")
        dest = root / path
        if not url:
            bad.append(f"{alert}: no runbook_url")
        elif not (path.endswith(".md") and dest.is_file() and frag in anchors(dest)):
            bad.append(f"{alert}: broken runbook_url {url}")
else:
    sys.exit(f"unknown check {what}")
print("\n".join(bad))
sys.exit(1 if bad else 0)
