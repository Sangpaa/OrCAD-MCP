"""Allegro (PCB Editor) netlist and BOM from a Capture design, via pstswp (no Capture needed).

pstswp reads the .dsn on disk, so unsaved edits in an open Capture are not included: save first.
Its outputs (pstchip.dat / pstxprt.dat / pstxnet.dat) are what PCB Editor imports, and they are flat:
hierarchical blocks are expanded and every part carries its occurrence reference (U4A, ...).
"""
from __future__ import annotations

import re
import subprocess
import tempfile
import time
from pathlib import Path

from . import cadence
from .errors import OrcadError


def generate(design: str, out_dir: str | None = None, footprint_prop: str = "PCB Footprint",
             timeout: float = 600, long_names: bool = True) -> dict:
    dsn = Path(design).resolve()
    if dsn.suffix.lower() == ".opj":
        cands = list(dsn.parent.glob("*.dsn")) + list(dsn.parent.glob("*.DSN"))
        if len({c.resolve() for c in cands}) != 1:
            raise OrcadError(f"give the .dsn: {dsn.parent} holds {len(cands)} design files")
        dsn = cands[0].resolve()
    if not dsn.exists():
        raise OrcadError(f"design not found: {dsn}")
    out = Path(out_dir).resolve() if out_dir else Path(tempfile.gettempdir()) / "orcad_mcp_netlist" / dsn.stem
    out.mkdir(parents=True, exist_ok=True)
    for f in ("pstchip.dat", "pstxprt.dat", "pstxnet.dat"):
        (out / f).unlink(missing_ok=True)
    cfg = cadence.install_root() / "tools" / "capture" / "allegro.cfg"
    cmd = [str(cadence.tool("pstswp")), "-pst", "-d", str(dsn), "-n", str(out), "-c", str(cfg),
           "-v", "3", "-l", "255" if long_names else "31", "-s", "", "-j", footprint_prop, "-hpath", "HPathForCollision"]
    t0 = time.time()
    p = subprocess.run(cmd, env=cadence.env(), stdin=subprocess.DEVNULL, capture_output=True, text=True,
                       errors="replace", timeout=timeout)
    log = (p.stdout or "") + (p.stderr or "")
    errors = [ln.strip() for ln in log.splitlines() if "ERROR(" in ln]
    warnings = [ln.strip() for ln in log.splitlines() if "WARNING(" in ln]
    res = {"ok": p.returncode == 0 and (out / "pstxnet.dat").exists(), "exit_code": p.returncode,
           "seconds": round(time.time() - t0, 1), "design": str(dsn), "netlist_dir": str(out),
           "errors": errors, "warnings": warnings[:50]}
    if not res["ok"]:
        if not errors:
            res["log"] = log[-3000:]
        if any("SPCODD-228" in e or "SPCODD-53" in e for e in errors):
            res["hint"] = ("pins wired with the drawing tools went missing from pstxnet.dat. Seen when a schematic "
                           "has 2+ pages drawn through the tools: pstswp kept one page's nets. Put the circuit on "
                           "one page (capture_new_design) and netlist again.")
        if any("SPCODD-434" in e or "SPCODD-409" in e for e in errors):
            res["hint"] = ("a pin name pstswp cannot parse, typically a vendor symbol's leading apostrophe ('+IN, "
                           "'-IN from Ultra Librarian): run capture_fix_library_pin_names on the library, then "
                           "replace the placed parts (the design keeps its own copy of the symbol).")
        if any("ORCAP-36071" in e for e in errors):
            res["hint"] = (f"'{footprint_prop}' values may not contain '.' (e.g. IC_SOP8_3X3_0.65): rename the "
                           "footprint (0P65) in the part or with capture_set_part_property, and in the PCB library.")
        if any("ORCAP-36002" in e for e in errors):
            res["hint"] = (f"parts lack '{footprint_prop}'. In a hierarchical design each occurrence (U4A, ...) "
                           "needs it: capture_set_part_property sets instances and occurrences; then save.")
        return res
    res.update(parse(out))
    return res


def _q(s: str) -> str:
    s = s.strip()
    return s[1:-1] if len(s) >= 2 and s[0] == s[-1] == "'" else s


def parse(out_dir: str | Path) -> dict:
    out = Path(out_dir)
    prims: dict[str, dict] = {}
    cur = None
    for ln in (out / "pstchip.dat").read_text(errors="replace").splitlines():
        m = re.match(r"\s*primitive\s+'(.*)';", ln)
        if m:
            cur = prims.setdefault(m.group(1), {})
            continue
        m = re.match(r"\s*(PART_NAME|JEDEC_TYPE|VALUE)='(.*)';", ln)
        if m and cur is not None:
            cur.setdefault(m.group(1), m.group(2))
    parts: dict[str, dict] = {}
    for m in re.finditer(r"PART_NAME\s*\n\s*(\S+)\s+'([^']*)'", (out / "pstxprt.dat").read_text(errors="replace")):
        ref, prim = m.group(1), m.group(2)
        pr = prims.get(prim, {})
        parts[ref] = {"part": pr.get("PART_NAME", ""), "value": pr.get("VALUE", ""),
                      "footprint": pr.get("JEDEC_TYPE", ""), "primitive": prim}
    nets: dict[str, list[str]] = {}
    net = None
    lines = (out / "pstxnet.dat").read_text(errors="replace").splitlines()
    for i, ln in enumerate(lines):
        if ln.strip() == "NET_NAME" and i + 1 < len(lines):
            net = _q(lines[i + 1])
            nets.setdefault(net, [])
        elif ln.startswith("NODE_NAME") and net is not None:
            f = ln.split()
            if len(f) >= 3:
                nets[net].append(f"{f[1]}.{f[2]}")
    return {"parts": parts, "nets": nets, "part_count": len(parts), "net_count": len(nets)}


def bom(design: str, footprint_prop: str = "PCB Footprint") -> dict:
    """Bill of materials grouped by part/value/footprint, from the flat (occurrence-level) netlist."""
    res = generate(design, footprint_prop=footprint_prop)
    if not res.get("ok"):
        return res
    groups: dict[tuple, list[str]] = {}
    for ref, p in res["parts"].items():
        groups.setdefault((p["part"], p["value"], p["footprint"]), []).append(ref)

    def refkey(r):
        m = re.match(r"([A-Za-z_]*)(\d*)(.*)", r)
        return (m.group(1), int(m.group(2) or 0), m.group(3))

    rows = [{"item": 0, "quantity": len(refs), "references": sorted(refs, key=refkey), "part": k[0], "value": k[1],
             "footprint": k[2]} for k, refs in groups.items()]
    rows.sort(key=lambda r: refkey(r["references"][0]))
    for i, r in enumerate(rows, 1):
        r["item"] = i
    return {"ok": True, "design": res["design"], "lines": len(rows), "parts": len(res["parts"]), "bom": rows}


def check(design: str, footprint_prop: str = "PCB Footprint") -> dict:
    """Design-rule check from the flat netlist (Capture's own DRC is not reachable from Tcl):
    missing footprints, unannotated references, unconnected pins, nets with a single pin."""
    first = generate(design, footprint_prop=footprint_prop)
    issues: list[dict] = []
    for e in first.get("errors", []):
        if "ORCAP-36018" in e:
            continue
        m = re.search(r'missing from instance ([^:]+): ([^,]+), ([^ ]+) \(([\d.]+), ([\d.]+)\)', e)
        if "ORCAP-36002" in e and m:
            issues.append({"rule": "missing_footprint", "ref": m.group(1), "schematic": m.group(2),
                           "page": m.group(3), "x_in": float(m.group(4)), "y_in": float(m.group(5))})
        else:
            issues.append({"rule": "netlister_error", "message": e})
    res = first
    if not first.get("ok"):
        # connectivity checks still need a netlist: use a property every part has in place of the footprint
        res = generate(design, out_dir=str(Path(tempfile.gettempdir()) / "orcad_mcp_netlist" / "_check"),
                       footprint_prop="Value")
    if res.get("ok"):
        for ref in res["parts"]:
            if "?" in ref:
                issues.append({"rule": "unannotated", "ref": ref})
        for net, pins in res["nets"].items():
            if net.upper() == "NC":
                for p in pins:
                    issues.append({"rule": "unconnected_pin", "pin": p})
            elif len(pins) == 1:
                issues.append({"rule": "single_pin_net", "net": net, "pin": pins[0]})
    counts: dict[str, int] = {}
    for i in issues:
        counts[i["rule"]] = counts.get(i["rule"], 0) + 1
    return {"ok": bool(res.get("ok")), "design": first.get("design"), "parts": res.get("part_count"),
            "nets": res.get("net_count"), "counts": counts, "issues": issues[:500],
            "warnings": first.get("warnings", [])[:50],
            "note": "unconnected_pin lists pins pstswp put on its NC net; pins marked no-connect on purpose appear too."}


def connectivity(design: str) -> dict:
    """Nets of the design as saved on disk (pstswp, well under a second). When parts lack footprints the netlist is
    made with Value in place of the footprint, which does not change connectivity."""
    res = generate(design)
    if not res.get("ok"):
        alt = generate(design, out_dir=str(Path(tempfile.gettempdir()) / "orcad_mcp_netlist" / "_nets"),
                       footprint_prop="Value")
        if alt.get("ok"):
            return alt
    return res
