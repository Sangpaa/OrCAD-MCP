"""PSpice in batch: run psp_cmd on a netlist and read the waveforms back as text.

The run forces .PROBE/CSDF so results land in <name>.csd (a text format) next to
the .cir; parse_csdf reads every analysis section of it. A run takes the PSpice
licence each time; on a network licence the checkout alone can take ~100 s.
"""

import cmath
import math
import re
import subprocess
import tempfile
import time
from pathlib import Path

from . import cadence
from .errors import OrcadError

RUN_TIMEOUT_S = 900


def work_dir() -> Path:
    d = Path(tempfile.gettempdir()) / "orcad_mcp_pspice"
    d.mkdir(parents=True, exist_ok=True)
    return d


def _force_csdf(text: str) -> str:
    lines = text.splitlines()
    out, has_probe = [], False
    for ln in lines:
        m = re.match(r"(?i)^\s*\.probe(64)?(/\w+)?(.*)$", ln)
        if m:
            has_probe = True
            ln = ".PROBE" + (m.group(1) or "") + "/CSDF" + m.group(3)
        out.append(ln)
    if not has_probe:
        for i in range(len(out) - 1, -1, -1):
            if re.match(r"(?i)^\s*\.end\s*$", out[i]):
                out.insert(i, ".PROBE/CSDF")
                break
        else:
            out += [".PROBE/CSDF", ".END"]
    return "\n".join(out) + "\n"


def simulate(netlist: str | None = None, cir_path: str | None = None, name: str = "circuit",
             timeout_s: int = RUN_TIMEOUT_S) -> dict:
    """Run PSpice on netlist text (written to a work folder) or on an existing .cir file."""
    if bool(netlist) == bool(cir_path):
        raise OrcadError("give exactly one of netlist (text) or cir_path")
    if netlist:
        if not re.match(r"^[A-Za-z0-9_-]+$", name):
            raise OrcadError("name may only hold letters, digits, _ and -")
        cir = work_dir() / f"{name}.cir"
        cir.write_text(_force_csdf(netlist), encoding="utf-8")
    else:
        src = Path(cir_path).resolve()
        if not src.exists():
            raise OrcadError(f"{src} does not exist")
        text = src.read_text(encoding="utf-8", errors="replace")
        forced = _force_csdf(text)
        cir = src
        if forced != text.rstrip("\n") + "\n" and not re.search(r"(?im)^\s*\.probe(64)?/csdf", text):
            cir = src.with_name(src.stem + "_csdf.cir")
            cir.write_text(forced, encoding="utf-8")
    for ext in (".out", ".csd", ".dat"):
        p = cir.with_suffix(ext)
        if p.exists():
            p.unlink()
    t0 = time.time()
    try:
        proc = subprocess.run([str(cadence.tool("psp_cmd.exe")), cir.name], cwd=str(cir.parent),
                              capture_output=True, stdin=subprocess.DEVNULL, env=cadence.env(), text=True, errors="replace", timeout=timeout_s)
    except subprocess.TimeoutExpired:
        raise OrcadError(f"PSpice did not finish within {timeout_s} s")
    out_file = cir.with_suffix(".out")
    out_text = out_file.read_text(encoding="utf-8", errors="replace") if out_file.exists() else ""
    errors = [l.strip() for l in out_text.splitlines() if re.search(r"ERROR", l)]
    warnings = [l.strip() for l in out_text.splitlines() if re.search(r"WARNING", l)]
    lic = re.search(r"License check-out time\s*=\s*([\d.]+)", proc.stdout)
    csd = cir.with_suffix(".csd")
    result = {
        "ok": proc.returncode == 0 and not errors,
        "exit_code": proc.returncode,
        "cir": str(cir), "out": str(out_file) if out_file.exists() else None,
        "csd": str(csd) if csd.exists() else None,
        "seconds": round(time.time() - t0, 1),
        "licence_checkout_s": float(lic.group(1)) if lic else None,
        "errors": errors[:30], "warnings": warnings[:30],
        "console": proc.stdout[-1500:],
    }
    if csd.exists():
        result["analyses"] = [{k: a[k] for k in ("index", "analysis", "sweep_var", "points", "traces", "complex")}
                              for a in parse_csdf(csd)]
    return result


def _num(tok: str) -> float | complex:
    if "/" in tok:
        re_, im = tok.split("/", 1)
        return complex(float(re_), float(im))
    return float(tok)


def parse_csdf(path) -> list[dict]:
    """Every analysis section of a .csd file: {analysis, sweep_var, traces, x, y{trace: [..]}}."""
    text = Path(path).read_text(encoding="utf-8", errors="replace")
    sections = []
    for i, block in enumerate(re.split(r"(?m)^#H\s*$", text)[1:]):
        head, _, rest = block.partition("#N")
        hdr = dict(re.findall(r"(\w+)='([^']*)'", head))
        names_part, _, data = rest.partition("#C")
        traces = re.findall(r"'([^']*)'", names_part)
        data = "#C" + data
        x, cols = [], {t: [] for t in traces}
        for m in re.finditer(r"#C\s+(\S+)\s+(\d+)\s+(.*?)(?=#C|#;|\Z)", data, re.S):
            x.append(float(m.group(1)))
            row = {}
            for tok in m.group(3).split():
                if ":" in tok:
                    v, idx = tok.rsplit(":", 1)
                    try:
                        row[int(idx)] = _num(v)
                    except ValueError:
                        row[int(idx)] = v
            for j, t in enumerate(traces, start=1):
                cols[t].append(row.get(j))
        sections.append({"index": i, "analysis": hdr.get("ANALYSIS", "?"), "sweep_var": hdr.get("SWEEPVAR", ""),
                         "complex": hdr.get("COMPLEXVALUES") == "YES", "points": len(x), "traces": traces,
                         "x": x, "y": cols, "title": hdr.get("TITLE", "")})
    return sections


def _convert(v, form: str):
    if v is None or isinstance(v, str):
        return v
    if isinstance(v, complex):
        if form == "db":
            return 20 * math.log10(abs(v)) if abs(v) > 0 else float("-inf")
        if form == "phase":
            return math.degrees(cmath.phase(v))
        if form == "real":
            return v.real
        if form == "imag":
            return v.imag
        return abs(v)
    if form == "db":
        return 20 * math.log10(abs(v)) if v else float("-inf")
    return v


def _interp(xs, ys, x0):
    for i in range(1, len(xs)):
        if (xs[i - 1] - x0) * (xs[i] - x0) <= 0 and ys[i] is not None and ys[i - 1] is not None:
            if xs[i] == xs[i - 1]:
                return ys[i]
            t = (x0 - xs[i - 1]) / (xs[i] - xs[i - 1])
            return ys[i - 1] + t * (ys[i] - ys[i - 1])
    return None


def waveform(csd: str, traces: list[str], analysis: str | None = None, form: str = "mag",
             max_points: int = 200, at: list[float] | None = None) -> dict:
    """Trace values from a .csd: decimated to max_points, or interpolated at given x values.
    form: mag | db | phase | real | imag (complex AC data); real data passes through (db works too)."""
    secs = parse_csdf(csd)
    if analysis:
        secs = [s for s in secs if analysis.lower() in s["analysis"].lower()] or secs
    if not secs:
        raise OrcadError("no analysis data in " + csd)
    s = secs[0]
    missing = [t for t in traces if t not in s["y"]]
    if missing:
        raise OrcadError(f"traces {missing} not in '{s['analysis']}'; available: {s['traces']}")
    out = {"analysis": s["analysis"], "sweep_var": s["sweep_var"], "form": form, "points_total": s["points"]}
    conv = {t: [_convert(v, form) for v in s["y"][t]] for t in traces}
    if at:
        out["at"] = [{"x": x0, **{t: _interp(s["x"], conv[t], x0) for t in traces}} for x0 in at]
        return out
    step = max(1, math.ceil(s["points"] / max_points))
    idx = list(range(0, s["points"], step))
    if idx[-1] != s["points"] - 1:
        idx.append(s["points"] - 1)
    out["x"] = [s["x"][i] for i in idx]
    out["y"] = {t: [conv[t][i] for i in idx] for t in traces}
    out["summary"] = {t: {"min": min(v for v in conv[t] if v is not None), "max": max(v for v in conv[t] if v is not None)}
                      for t in traces}
    return out
