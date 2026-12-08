"""PCB Editor boards read in batch: extracta (data views) and report (legacy reports).

Both tools open the .brd read-only and need no running PCB Editor. Each run
takes ~30 s on this setup, so read_board extracts components, pins and nets
in a single extracta call and caches the result per board file version.
"""

import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from . import cadence
from .errors import OrcadError

VIEWS = {
    "components": ["COMPONENT", "REFDES", "COMP_DEVICE_TYPE", "COMP_VALUE", "COMP_PACKAGE",
                   "COMP_PART_NUMBER", "SYM_X", "SYM_Y", "SYM_ROTATE", "SYM_MIRROR"],
    "pins": ["COMPONENT_PIN", "NET_NAME", "REFDES", "PIN_NUMBER", "PIN_NAME", "PIN_X", "PIN_Y"],
    "nets": ["NET", "NET_NAME", "NET_STATUS", "NET_ETCH_LENGTH", "NET_MANHATTEN_LENGTH", "NET_VIA_COUNT",
             "NET_PHYSICAL_TYPE", "NET_ELECTRICAL_CONSTRAINT_SET"],
}
_cache: dict = {}


def _board(path: str) -> Path:
    p = Path(path).resolve()
    if not p.exists():
        raise OrcadError(f"{p} does not exist")
    if p.suffix.lower() not in (".brd", ".mcm", ".sip", ".dra"):
        raise OrcadError(f"{p.name} is not a PCB Editor database (.brd)")
    return p


def _work() -> Path:
    return Path(tempfile.mkdtemp(prefix="orcad_mcp_brd_"))


def _parse(text: str) -> tuple[dict, list[dict]]:
    header, rows, cols = {}, [], []
    for line in text.splitlines():
        f = line.split("!")
        if f[0] == "A":
            cols = [c for c in f[1:] if c]
        elif f[0] == "J":
            header = {"file": f[1], "extents": [float(x) for x in f[3:7]] if len(f) > 6 else None,
                      "accuracy": f[7] if len(f) > 7 else None, "units": f[8] if len(f) > 8 else None,
                      "name": f[9] if len(f) > 9 else None}
        elif f[0] == "S" and cols:
            rows.append(dict(zip(cols, f[1:1 + len(cols)])))
    return header, rows


def extract(board: str, views: list[list[str]], timeout_s: int = 600) -> list[tuple[dict, list[dict]]]:
    """Run extracta with one or more views (each [VIEW_NAME, FIELD, ...]); returns (header, rows) per view."""
    b = _board(board)
    w = _work()
    try:
        vf = w / "views.txt"
        vf.write_text("".join(v[0] + "\n" + "".join(x + "\n" for x in v[1:]) + "END\n" for v in views))
        outs = [w / f"out{i}.txt" for i in range(len(views))]
        proc = subprocess.run([str(cadence.tool("extracta.exe")), "-q", str(b), str(vf), *map(str, outs)],
                              cwd=str(w), capture_output=True, stdin=subprocess.DEVNULL, env=cadence.env(), text=True, errors="replace", timeout=timeout_s)
        log = (w / "extract.log").read_text(errors="replace") if (w / "extract.log").exists() else proc.stdout
        errs = [l for l in log.splitlines() if "ERROR" in l]
        if errs:
            hint = ""
            if any("License" in e for e in errs):
                hint = (" (check CDS_LIC_FILE and the licence server; the server fills Cadence variables from the "
                        "registry when its client starts it with a trimmed environment)")
            raise OrcadError("extracta: " + " | ".join(errs[:8]) + hint)
        return [_parse(o.read_text(errors="replace")) if o.exists() else ({}, []) for o in outs]
    finally:
        shutil.rmtree(w, ignore_errors=True)


def _num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return s


def read_board(board: str) -> dict:
    b = _board(board)
    key = (str(b), b.stat().st_mtime_ns)
    if key in _cache:
        return _cache[key]
    (hdr, comps), (_, pins), (_, nets) = extract(str(b), [VIEWS["components"], VIEWS["pins"], VIEWS["nets"]])
    pins_by_net: dict[str, list[str]] = {}
    for p in pins:
        if p.get("NET_NAME"):
            pins_by_net.setdefault(p["NET_NAME"], []).append(f"{p['REFDES']}.{p['PIN_NUMBER']}")
    data = {
        "board": hdr,
        "components": [{"refdes": c["REFDES"], "device": c["COMP_DEVICE_TYPE"], "value": c["COMP_VALUE"],
                        "package": c["COMP_PACKAGE"], "part_number": c["COMP_PART_NUMBER"],
                        "x": _num(c["SYM_X"]), "y": _num(c["SYM_Y"]), "rotation": _num(c["SYM_ROTATE"]),
                        "mirrored": c["SYM_MIRROR"] == "YES", "placed": c["SYM_X"] != ""} for c in comps],
        "nets": [{"name": n["NET_NAME"], "status": n["NET_STATUS"], "etch_length": _num(n["NET_ETCH_LENGTH"]),
                  "manhattan_length": _num(n["NET_MANHATTEN_LENGTH"]), "vias": _num(n["NET_VIA_COUNT"]),
                  "physical_cset": n["NET_PHYSICAL_TYPE"], "electrical_cset": n["NET_ELECTRICAL_CONSTRAINT_SET"],
                  "pins": sorted(set(pins_by_net.get(n["NET_NAME"], [])))} for n in nets],
        "unconnected_pins": [f"{p['REFDES']}.{p['PIN_NUMBER']}" for p in pins if not p.get("NET_NAME")],
    }
    _cache.clear()
    _cache[key] = data
    return data


REPORT_CODES = ["bom", "cbm", "cmp", "cpn", "drc", "drc_shorts", "eln", "ell", "net", "netloop", "pad", "psu",
                "pcp", "npr", "slp", "sum", "spn", "ucn", "upc", "waived_drc", "vialist_net", "x-section",
                "asf", "fcn", "fpn", "dpg", "elp", "elw", "eld", "jcp", "slt", "spf", "uaf", "vfb"]


def report(board: str, code: str, timeout_s: int = 600) -> str:
    """A legacy PCB Editor report (report.exe -v <code>) as text."""
    b = _board(board)
    if code not in REPORT_CODES:
        raise OrcadError(f"unknown report '{code}'; one of {REPORT_CODES}")
    w = _work()
    try:
        out = w / f"{code}.rpt"
        proc = subprocess.run([str(cadence.tool("report.exe")), "-v", code, str(b), str(out)], cwd=str(w),
                              capture_output=True, stdin=subprocess.DEVNULL, env=cadence.env(), text=True, errors="replace", timeout=timeout_s)
        if not out.exists():
            raise OrcadError(f"report {code} failed: {proc.stdout[-800:]}")
        return out.read_text(errors="replace")
    finally:
        shutil.rmtree(w, ignore_errors=True)
