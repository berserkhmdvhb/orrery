"""Redacting diff of two clusters' Talos machine configs.

Usage: python3 -I scripts/compare_configs.py DIR_A DIR_B [--with-timestamps]
Each directory holds one file per node, <node>.yaml or <node>.json, from
`talosctl get machineconfig -o yaml` (the `spec` string is expanded into its documents).
Output: one line per difference, "<node> <path> <kind>", then a summary line.
Kinds: value differs, redacted value differs, only in A, only in B.
A value under a secret-looking key is never printed; two such values are compared by sha256 in memory.
Exit: 0 no structural difference (redacted differences alone do not count), 1 structural difference, 2 usage or input error.
Needs PyYAML (python3-yaml) for YAML input and for a `spec` held as a string (what talosctl prints).
"""

import hashlib
import json
import re
import sys
from pathlib import Path
from typing import Any

NAMES = {
    "key",
    "crt",
    "cert",
    "token",
    "secret",
    "ca",
    "id",
    "privatekey",
    "issuingca",
    "clusterid",
    "clustersecret",
    "aescbc",
    "secretbox",
    "secretboxencryptionsecret",
    "bootstraptoken",
    "encryptionkey",
    "acceptedcas",
}
SUFFIXES = ("secret", "token", "key", "ca")
B64 = re.compile(r"^[A-Za-z0-9+/=_-]+$")
TIMESTAMPS = {"/metadata/created", "/metadata/updated"}
Leaves = dict[str, tuple[str | None, object]]  # path -> (hash, value); see flatten


def secret_key(k: object) -> bool:
    k = str(k).lower()
    return k in NAMES or k.endswith(SUFFIXES)


def digest(v: object) -> str:
    return hashlib.sha256(json.dumps(v, sort_keys=True, default=str).encode()).hexdigest()


def flatten(o: object, path: str, out: Leaves) -> None:
    """out[path] = (hash or None, value); redacted leaves keep only the hash."""
    if isinstance(o, dict):
        for k, v in o.items():
            p = f"{path}/{k}"
            if secret_key(k):
                out[p] = (digest(v), None)
            else:
                flatten(v, p, out)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            flatten(v, f"{path}[{i}]", out)
    elif isinstance(o, str) and len(o) > 40 and B64.match(o):
        out[path] = (digest(o), None)
    else:
        out[path] = (None, o)


def yaml_docs(text: str) -> list[Any]:
    """Parse multi-document YAML; PyYAML is imported here, so JSON input with parsed specs needs none."""
    try:
        import yaml
    except ImportError:
        print("compare-configs: PyYAML is needed (python3-yaml)", file=sys.stderr)
        sys.exit(2)
    try:
        return [d for d in yaml.safe_load_all(text) if d is not None]
    except yaml.YAMLError as e:
        raise ValueError("invalid YAML") from e


def load(path: Path) -> Leaves:
    text = path.read_text()
    if path.suffix == ".json":
        dec, i, docs = json.JSONDecoder(), 0, []
        while True:
            while i < len(text) and text[i].isspace():
                i += 1
            if i >= len(text):
                break
            d, i = dec.raw_decode(text, i)
            docs.append(d)
    else:
        docs = yaml_docs(text)
    out: Leaves = {}
    for res in docs:
        rid = (res.get("metadata") or {}).get("id", "resource")
        res = dict(res)
        if isinstance(res.get("spec"), str):
            kinds: dict[str, int] = {}
            spec: dict[str, Any] = {}
            for d in yaml_docs(res["spec"]):
                if not isinstance(d, dict):
                    continue
                kind = d.get("kind", "v1alpha1")
                n = kinds.get(kind, 0)
                kinds[kind] = n + 1
                spec[kind if n == 0 else f"{kind}[{n}]"] = d
            res["spec"] = spec
        flatten(res, f"/{rid}", out)
    return out


def files(d: str) -> dict[str, Path]:
    return {p.stem: p for p in sorted(Path(d).glob("*")) if p.suffix in (".yaml", ".json")}


def main(argv: list[str]) -> int:
    ts = "--with-timestamps" in argv
    args = [a for a in argv if a != "--with-timestamps"]
    if len(args) != 2:
        print(__doc__.split("\n")[2], file=sys.stderr)
        return 2
    try:
        fa, fb = files(args[0]), files(args[1])
        if not fa or set(fa) != set(fb):
            print("compare-configs: both directories need the same, non-empty set of node files", file=sys.stderr)
            return 2
        counts = {"value differs": 0, "redacted value differs": 0, "only in A": 0, "only in B": 0}
        for node in sorted(fa):
            a, b = load(fa[node]), load(fb[node])
            for p in sorted(set(a) | set(b)):
                if not ts and p.split("/", 2)[-1] in ("metadata/created", "metadata/updated"):
                    continue
                if p not in b:
                    kind = "only in A"
                elif p not in a:
                    kind = "only in B"
                elif a[p] == b[p]:
                    continue
                else:
                    kind = "redacted value differs" if a[p][0] else "value differs"
                counts[kind] += 1
                print(f"{node} {p} {kind}")
    except (OSError, ValueError, AttributeError) as e:
        print(f"compare-configs: cannot read the configs: {type(e).__name__}", file=sys.stderr)
        return 2
    structural = counts["value differs"] + counts["only in A"] + counts["only in B"]
    print(f"summary: {structural} structural differences, {counts['redacted value differs']} redacted value differs ({len(fa)} nodes)")
    return 1 if structural else 0


sys.exit(main(sys.argv[1:]))
