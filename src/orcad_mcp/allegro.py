"""PCB Editor (Allegro) side: a folder-based SKILL bridge into a running PCB Editor.

skill/allegro_bridge.il is loaded from %HOME%/pcbenv/allegro.ilinit at PCB Editor
start. It polls <state>/inbox every 250 ms with axlUIWTimerAdd: a request is a
SKILL source file req_<id>.il; the reply is res_<id>.txt ("OK"/"ERR" line, then
the value printed with %L) followed by an empty res_<id>.done marker.
"""

import os
import re
import time
import uuid
from importlib import resources
from pathlib import Path

from . import cadence, winutil
from .errors import OrcadError

ILINIT_TAG = "; OrCAD-MCP"


def _inbox() -> Path:
    return cadence.state_dir() / "inbox"


def _ilinit() -> Path:
    return cadence.cadence_home() / "pcbenv" / "allegro.ilinit"


def install() -> dict:
    state = cadence.state_dir()
    state.mkdir(parents=True, exist_ok=True)
    src = (resources.files("orcad_mcp") / "skill" / "allegro_bridge.il").read_text(encoding="utf-8")
    il = state / "allegro_bridge.il"
    il.write_text(src.replace("@DIR@", state.as_posix()), encoding="utf-8")
    ini = _ilinit()
    ini.parent.mkdir(parents=True, exist_ok=True)
    text = ini.read_text(encoding="utf-8", errors="replace") if ini.exists() else ""
    line = f'when(isFile("{il.as_posix()}") load("{il.as_posix()}"))'
    if line not in text:
        text = text.rstrip("\n") + ("\n" if text else "") + f"{ILINIT_TAG}: load the PCB Editor bridge (remove to disable)\n{line}\n"
        ini.write_text(text, encoding="utf-8")
    return {"installed": True, "ilinit": str(ini), "bridge": str(il),
            "note": "PCB Editor loads it at its next start; a running one can load it with allegro_skill('load(\"...\")')."}


def uninstall() -> dict:
    ini = _ilinit()
    removed = []
    if ini.exists():
        lines = ini.read_text(encoding="utf-8", errors="replace").splitlines()
        keep = [l for l in lines if not (l.startswith(ILINIT_TAG) or "allegro_bridge.il" in l)]
        if len(keep) != len(lines):
            if any(l.strip() for l in keep):
                ini.write_text("\n".join(keep) + "\n", encoding="utf-8")
            else:
                ini.unlink()
            removed.append(str(ini))
    for name in ("allegro_bridge.il", "allegro_session.txt"):
        p = cadence.state_dir() / name
        if p.exists():
            p.unlink()
            removed.append(str(p))
    inbox = _inbox()
    if inbox.is_dir():
        for p in inbox.glob("re[qs]_*"):
            p.unlink(missing_ok=True)
        try:
            inbox.rmdir()
            removed.append(str(inbox))
        except OSError:
            pass
    return {"removed": removed}


def install_status() -> dict:
    ini = _ilinit()
    return {"ilinit_has_bridge": ini.exists() and "allegro_bridge.il" in ini.read_text(errors="replace"),
            "bridge_file": (cadence.state_dir() / "allegro_bridge.il").exists()}


def allegro_pids() -> list[int]:
    return winutil.pids_of("allegro.exe")


def skill(code: str, timeout: float = 60.0) -> str:
    """Evaluate SKILL in the running PCB Editor; returns the value printed with %L."""
    if not allegro_pids():
        raise OrcadError("PCB Editor (allegro.exe) is not running: start it with allegro_launch.")
    inbox = _inbox()
    if not inbox.is_dir():
        raise OrcadError("the PCB Editor bridge is not up: call allegro_install_bridge and restart PCB Editor.")
    rid = uuid.uuid4().hex[:10]
    tmp = inbox / f"req_{rid}.tmp"
    tmp.write_text(code, encoding="utf-8")
    os.replace(tmp, inbox / f"req_{rid}.il")
    done, res = inbox / f"res_{rid}.done", inbox / f"res_{rid}.txt"
    t0 = time.time()
    while time.time() - t0 < timeout:
        if done.exists():
            text = res.read_text(encoding="utf-8", errors="replace")
            for p in (res, done):
                try:
                    p.unlink()
                except OSError:
                    pass
            status, _, value = text.partition("\n")
            if status == "OK":
                return value
            raise OrcadError("SKILL error in PCB Editor: " + value)
        time.sleep(0.05)
    req = inbox / f"req_{rid}.il"
    picked = not req.exists()
    if not picked:
        req.unlink(missing_ok=True)
    dl = [{k: d.get(k) for k in ("title", "texts", "buttons")} for p in allegro_pids() for d in winutil.dialogs(p)]
    raise OrcadError(f"PCB Editor did not answer within {timeout:.0f} s "
                     f"({'it is still running the request' if picked else 'the request was never picked up: bridge not loaded, or PCB Editor busy'}). "
                     f"Open dialogs: {dl}")


def skill_str(s: str) -> str:
    """A Python string as a SKILL string literal."""
    return '"' + str(s).replace("\\", "\\\\").replace('"', '\\"') + '"'


def open_board(board: str, wait_s: float = 120.0) -> dict:
    """Open another .brd in the running PCB Editor. axlOpenDesign is run from a one-shot timer: called directly
    inside the bridge's poll callback it made PCB Editor exit."""
    p = Path(board).resolve()
    if not p.exists():
        raise OrcadError(f"board not found: {p}")
    path = str(p).replace("\\", "/")
    skill("procedure( orcadMcpOpenLater(w id tm) axlOpenDesign(?design orcadMcpPendingBoard ?mode \"wf\"))\n"
          f"orcadMcpPendingBoard = {skill_str(path)}\n"
          "axlUIWTimerAdd(nil 300 t 'orcadMcpOpenLater)", 30)
    t0 = time.time()
    while time.time() - t0 < wait_s:
        time.sleep(2)
        if not allegro_pids():
            return {"ok": False, "error": "PCB Editor exited while opening the board"}
        for pid in allegro_pids():
            dl = [d for d in winutil.dialogs(pid) if d.get("buttons")]
            if dl:
                return {"ok": False, "error": "PCB Editor is waiting on a dialog (unsaved changes?); answer it with "
                        "allegro_answer_dialog, then check with allegro_skill('axlCurrentDesign()').",
                        "dialogs": [{k: d.get(k) for k in ("title", "texts", "buttons")} for d in dl]}
        try:
            cur = skill("axlCurrentDesign()", 10).strip().strip('"')
        except OrcadError:
            continue
        if cur.lower() == p.stem.lower():
            return {"ok": True, "seconds": round(time.time() - t0), "design": cur}
    return {"ok": False, "error": f"{p.name} was not open after {wait_s:.0f} s"}


def launch(board: str | None = None, wait_s: float = 300.0) -> dict:
    import subprocess

    if allegro_pids():
        raise OrcadError("PCB Editor is already running.")
    sess = cadence.state_dir() / "allegro_session.txt"
    if sess.exists():
        sess.unlink()
    exe = cadence.tool("allegro.exe")
    args = [str(exe)] + ([str(Path(board).resolve())] if board else [])
    cwd = str(Path(board).resolve().parent) if board else str(exe.parent)
    cadence.spawn(args, cwd)
    t0 = time.time()
    while time.time() - t0 < wait_s:
        time.sleep(3)
        if sess.exists():
            try:
                return {"ok": True, "seconds": round(time.time() - t0), "design": skill("axlCurrentDesign()", 30)}
            except OrcadError:
                pass
        for p in allegro_pids():
            dl = [d for d in winutil.dialogs(p) if d.get("buttons")]
            if dl:
                return {"ok": False, "error": "PCB Editor is waiting on a dialog; answer it with allegro_answer_dialog.",
                        "dialogs": [{k: d.get(k) for k in ("title", "texts", "buttons")} for d in dl]}
    return {"ok": False, "error": f"the bridge did not answer within {wait_s:.0f} s"}
