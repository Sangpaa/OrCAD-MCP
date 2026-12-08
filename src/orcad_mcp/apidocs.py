"""Search the Capture Tcl API reference that ships with OrCAD (copilot data CSVs)."""

import csv
import re
from functools import lru_cache
from pathlib import Path

from . import cadence

FILES = {"database": "Database.csv", "snippets": "TclCode_Snippets.csv", "pspice": "PspiceCommands.csv"}


@lru_cache(maxsize=None)
def _load(kind: str) -> list[tuple[str, str]]:
    p = cadence.install_root() / "tools" / "capture" / "tclscripts" / "copilot" / "data" / FILES[kind]
    if not p.exists():
        return []
    csv.field_size_limit(1 << 24)
    with open(p, encoding="utf-8", errors="replace", newline="") as f:
        r = csv.reader(f)
        next(r, None)
        return [(row[0], row[1]) for row in r if len(row) >= 2]


def _clean(s: str) -> str:
    s = s.replace("<br>", "\n")
    s = re.sub(r"/\*\*|\*/", "", s)
    s = re.sub(r"\s*\*\s+", " ", s)
    return s.strip()


def search(query: str, kind: str = "all", limit: int = 15) -> list[dict]:
    words = [w.lower() for w in query.split() if w]
    kinds = list(FILES) if kind == "all" else [kind]
    hits = []
    for k in kinds:
        for name, desc in _load(k):
            hay = (name + " " + desc).lower()
            if all(w in hay for w in words):
                score = sum(3 for w in words if w in name.lower())
                hits.append((score, k, name, desc))
    hits.sort(key=lambda h: -h[0])
    return [{"source": k, "name": n, "text": _clean(d)[:1200]} for _, k, n, d in hits[:limit]]
