"""Capture side: install the Tcl bridge and talk to a running Capture through it.

The bridge (tcl/capture_bridge.tcl) is sourced by Capture at startup from the
per-user autoload folder. It listens on 127.0.0.1 only and needs the random token
it writes to capture_session.json next to itself. Every request is one Tcl script
evaluated at global level in Capture's interpreter, on Capture's UI thread.
"""

import json
import shutil
import socket
import subprocess
import time
from importlib import resources
from pathlib import Path

from . import cadence, winutil
from .errors import OrcadError

AUTOLOAD_NAME = "orcad_mcp_autoload.tcl"
BRIDGE_FILES = ("capture_bridge.tcl", "capture_api.tcl")


# ---------------------------------------------------------------- install
def install() -> dict:
    """Copy the bridge into %HOME%/cdssetup/orcad_mcp and add the autoload stub."""
    state = cadence.state_dir()
    state.mkdir(parents=True, exist_ok=True)
    pkg = resources.files("orcad_mcp") / "tcl"
    for name in BRIDGE_FILES:
        (state / name).write_bytes((pkg / name).read_bytes())
    auto = cadence.capture_autoload_dir()
    auto.mkdir(parents=True, exist_ok=True)
    bridge = (state / "capture_bridge.tcl").as_posix()
    (auto / AUTOLOAD_NAME).write_text(
        "# OrCAD-MCP: start the localhost Tcl bridge. Remove this file to disable it.\n"
        f"if {{![info exists ::orcadMcp::server]}} {{ catch {{source {{{bridge}}}}} }}\n",
        encoding="utf-8")
    return {"installed": True, "bridge_dir": str(state), "autoload": str(auto / AUTOLOAD_NAME),
            "note": "Capture loads it at its next start; a running Capture can load it now with capture_reload_bridge."}


def uninstall() -> dict:
    auto = cadence.capture_autoload_dir() / AUTOLOAD_NAME
    removed = []
    if auto.exists():
        auto.unlink()
        removed.append(str(auto))
    state = cadence.state_dir()
    for name in (*BRIDGE_FILES, "capture_session.json", "capture_bridge_error.txt"):
        p = state / name
        if p.exists():
            p.unlink()
            removed.append(str(p))
    return {"removed": removed}


def install_status() -> dict:
    auto = cadence.capture_autoload_dir() / AUTOLOAD_NAME
    state = cadence.state_dir()
    pkg = resources.files("orcad_mcp") / "tcl"
    stale = [n for n in BRIDGE_FILES
             if not (state / n).exists() or (state / n).read_bytes() != (pkg / n).read_bytes()]
    return {"autoload_installed": auto.exists(), "bridge_dir": str(state), "outdated_files": stale}


# ---------------------------------------------------------------- client
def _session() -> dict:
    p = cadence.state_dir() / "capture_session.json"
    if not p.exists():
        raise OrcadError(_not_running_hint())
    info = json.loads(p.read_text(encoding="utf-8"))
    if not winutil.pid_alive(int(info["pid"])):
        raise OrcadError("the Capture that wrote the bridge session has exited. " + _not_running_hint())
    return info


def _not_running_hint() -> str:
    pids = winutil.pids_of("Capture.exe")
    st = install_status()
    if not st["autoload_installed"]:
        return "the Capture bridge is not installed: call orcad_install_bridges, then (re)start Capture."
    if pids:
        return ("Capture is running but its bridge is not up (it starts when Capture finishes loading; "
                "a Capture started before the install needs a restart). Check capture_dialogs for a dialog "
                "holding it, or wait and retry.")
    return "Capture is not running: start it with capture_launch (licence checkout can take ~2 minutes)."


def tcl(script: str, timeout: float = 60.0) -> str:
    """Evaluate a Tcl script in the running Capture and return its result string."""
    info = _session()
    body = script.encode("utf-8")
    try:
        with socket.create_connection(("127.0.0.1", int(info["port"])), timeout=5) as s:
            s.settimeout(timeout)
            s.sendall(f"{info['token']} {len(body)}\n".encode() + body)
            data = b""
            while True:
                chunk = s.recv(1 << 16)
                if not chunk:
                    break
                data += chunk
    except socket.timeout:
        raise OrcadError(f"Capture did not answer within {timeout:.0f} s. "
                         f"Open dialogs: {json.dumps(_dialog_summary(int(info['pid'])), ensure_ascii=False)}. "
                         "Answer a modal dialog with capture_answer_dialog; the held call then finishes inside Capture.")
    except ConnectionRefusedError:
        raise OrcadError("the Capture bridge refused the connection (Capture restarting?). " + _not_running_hint())
    head, _, rest = data.partition(b"\n")
    try:
        status, n = head.decode().split()
    except ValueError:
        raise OrcadError(f"bad reply from the Capture bridge: {data[:200]!r}")
    text = rest[: int(n)].decode("utf-8", errors="replace")
    if status != "OK":
        raise OrcadError("Tcl error in Capture: " + text)
    return text


def tcl_json(script: str, timeout: float = 60.0):
    return json.loads(tcl(script, timeout))


def tcl_quote(s: str) -> str:
    """Quote a Python string as one Tcl word (double quotes, special characters escaped)."""
    s = str(s)
    for a, b in (('\\', '\\\\'), ('"', '\\"'), ('$', '\\$'), ('[', '\\['), (']', '\\]')):
        s = s.replace(a, b)
    return '"' + s + '"'


def _dialog_summary(pid: int) -> list[dict]:
    return [{k: d.get(k) for k in ("title", "texts", "buttons")} for d in winutil.dialogs(pid)]


def capture_pid() -> int | None:
    pids = winutil.pids_of("Capture.exe")
    return pids[0] if pids else None


# ---------------------------------------------------------------- launch
def _frame(pid: int) -> dict | None:
    f = [w for w in winutil.windows(pid) if w["class"] == "OrCaptureFrame"]
    return f[0] if f else None


def _clean_cycle() -> dict:
    """Start Capture in automation mode (answering crash prompts) and close it normally: this clears the
    "did not launch properly" flag a kill or a crash on exit leaves, so the next manual start shows no prompt."""
    try:
        lr = launch(None, 300.0, True, True)
    except OrcadError as e:
        return {"error": str(e)}
    out = {"launch": {k: lr.get(k) for k in ("ok", "seconds", "recovered")}}
    if lr.get("ok"):
        out["quit"] = quit(False, True, 60.0, recover_after_kill=False)
    return out


def quit(save: bool = False, discard: bool = False, timeout: float = 60.0, recover_after_kill: bool = True) -> dict:
    """Close Capture so it can be started again (e.g. to reload a design from disk).

    save=True saves the active design first; unsaved changes without save or discard are refused. A Cadence Login
    window (Capture started without automation mode) is closed through Capture's own Tcl first, since it disables
    the main window. Designs opened with design= (session only, no project window) are checked for unsaved changes
    too, saved with save=True, and released from the session first. Then the main window is closed normally and save
    prompts are answered. Only if Capture is still running after timeout is it terminated; then the lock files of
    its designs are removed and, with recover_after_kill, Capture is started once more (answering the crash
    prompts) and closed normally, so the next start shows no recovery prompt."""
    import win32con
    import win32gui

    pid = capture_pid()
    if not pid:
        return {"ok": True, "note": "Capture was not running"}
    steps: list[str] = []
    try:
        st = tcl_json("::orcadMcp::api::modifiedState", 20)
    except OrcadError:
        st = None
    try:
        session = tcl_json("::orcadMcp::api::sessionDesigns", 20)
    except OrcadError:
        session = []
    # Designs opened with design= live only in the Dbo session (no project window): the active-design check
    # misses them, and Capture was seen to hang on exit holding several of them (then killed, leaving lock files
    # and a recovery prompt). Save or refuse like the active design, then release them before closing.
    dirty = [d["path"] for d in session if d.get("modified")]
    if dirty and not (save or discard):
        raise OrcadError(f"unsaved changes in {dirty}: pass save=True or discard=True")
    saved = None
    if save and st and st.get("active"):
        saved = tcl_json("::orcadMcp::api::saveDesign {}", 120)
        steps.append("saved active design")
    elif st and st.get("modified") and not discard:
        raise OrcadError("the active design has unsaved changes: pass save=True or discard=True")
    if session:
        try:
            rel = tcl_json(f"::orcadMcp::api::releaseSession {1 if save else 0}", 120)
            if rel.get("saved"):
                steps.append(f"saved {rel['saved']}")
            if rel.get("released"):
                steps.append(f"released {len(rel['released'])} session design(s)")
        except OrcadError as e:
            steps.append(f"release failed: {e}")
    design_paths = [d["path"] for d in session] + ([st["name"]] if st and st.get("name") else [])
    if any(w["title"] == "Cadence Login" for w in winutil.windows(pid)):
        try:
            tcl("catch {::orPrm::DestroyWidget $::orcad::capCadenceLoginUI::id}", 15)
            steps.append("closed Cadence Login")
        except OrcadError:
            pass
        time.sleep(1)
    t0 = time.time()
    posted = False
    crashed = False
    while time.time() - t0 < timeout:
        if not winutil.pid_alive(pid):
            (cadence.state_dir() / "capture_session.json").unlink(missing_ok=True)
            out = {"ok": True, "how": "closed", "seconds": round(time.time() - t0), "saved": saved, "steps": steps}
            if crashed and recover_after_kill:
                # Seen when closing a Capture started without automation: after its Cadence Login is destroyed,
                # Capture crashes on exit (crash report), which makes the next start prompt for recovery.
                out["crashed_on_exit"] = True
                out["recovery_run"] = _clean_cycle()
                q = out["recovery_run"].get("quit") or {}
                out["note"] = ("Capture crashed while exiting; it was restarted once and closed normally so the next "
                               "start is clean" if q.get("how") == "closed" else "Capture crashed while exiting; the recovery restart did not close cleanly")
            return out
        fr = _frame(pid)
        if fr and fr["enabled"] and not posted:
            win32gui.PostMessage(fr["hwnd"], win32con.WM_CLOSE, 0, 0)
            posted = True
            steps.append("WM_CLOSE")
        rec = _recovery_dialog(pid)
        if rec:
            winutil.click(pid, rec[1], rec[0] or None)
            steps.append(f"{rec[0] or '(untitled)'} -> {rec[1]}")
            if posted and rec[1] == "Close":
                crashed = True
            if not posted:
                continue
        for d in winutil.dialogs(pid):
            btns = d.get("buttons") or []
            texts = " ".join(d.get("texts") or [])
            if "save" in texts.lower() or "save" in (d.get("title") or "").lower():
                for b in (("Yes to All", "Yes") if save else ("No to All", "No")):
                    if b in btns:
                        winutil.click(pid, b, d.get("title") or None)
                        steps.append(f"{d.get('title') or '(untitled)'} -> {b}")
                        break
        time.sleep(1)
    left = [{k: w.get(k) for k in ("title", "class", "texts", "buttons")} for w in winutil.windows(pid)]
    subprocess.run(["taskkill", "/F", "/PID", str(pid)], capture_output=True)
    for _ in range(20):
        if not winutil.pid_alive(pid):
            break
        time.sleep(0.5)
    (cadence.state_dir() / "capture_session.json").unlink(missing_ok=True)
    out = {"ok": not winutil.pid_alive(pid), "how": "terminated", "saved": saved, "steps": steps,
           "windows_at_kill": left}
    if winutil.pid_alive(pid):
        return out
    # A killed Capture leaves <design>.DSNlck files (the next open asks about a locked design) and makes the
    # next start show "did not launch properly" + a crash report. Remove our lock files, and start Capture
    # once more with recover (it answers those prompts) and close it normally, so a person starting Capture
    # next sees neither.
    removed = []
    for p in design_paths:
        lck = Path(p).with_suffix(Path(p).suffix + "lck")
        for cand in (lck, Path(str(p) + "lck")):
            if cand.exists():
                try:
                    cand.unlink()
                    removed.append(str(cand))
                except OSError:
                    pass
    out["removed_lock_files"] = removed
    if recover_after_kill:
        out["recovery_run"] = _clean_cycle()
        q = out["recovery_run"].get("quit") or {}
        out["note"] = ("Capture was killed, then restarted once and closed normally so the next start is clean"
                       if q.get("how") == "closed" else "Capture was killed; the recovery restart did not close normally either")
    return out


def close_design(save: bool = False, discard: bool = False, timeout: float = 30.0) -> dict:
    """Close the active project, leaving Capture running. CloseProject applies to the focused window (it errored
    with the Session Log focused, and once made Capture exit when run inside the bridge call), so this runs
    capClosePM on the active project document from Capture's event loop, after the bridge call has returned."""
    st = tcl_json("::orcadMcp::api::modifiedState", 20)
    if not st.get("active"):
        return {"ok": True, "note": "no project was open"}
    saved = None
    if save:
        saved = tcl_json("::orcadMcp::api::saveDesign {}", 120)
    elif st.get("modified") and not discard:
        raise OrcadError("the active design has unsaved changes: pass save=True or discard=True")
    tcl("set ::orcadMcp::closeRes {}; after 200 {set ::orcadMcp::closeRes [list [catch {capClosePM [capGetActivePMDoc]} e] $e]}", 15)
    pid = capture_pid()
    t0 = time.time()
    answered = []
    while time.time() - t0 < timeout:
        time.sleep(0.5)
        for d in winutil.dialogs(pid) if pid else []:
            btns = d.get("buttons") or []
            if "save" in " ".join(d.get("texts") or []).lower():
                for b in (("Yes to All", "Yes") if save else ("No to All", "No")):
                    if b in btns:
                        winutil.click(pid, b, d.get("title") or None)
                        answered.append(b)
                        break
        try:
            res = tcl("set ::orcadMcp::closeRes", 5)
        except OrcadError:
            continue
        if res:
            code, _, msg = res.partition(" ")
            now = tcl_json("::orcadMcp::api::modifiedState", 20)
            if code == "0" and not now.get("active"):
                return {"ok": True, "closed": st.get("name"), "saved": saved, "answered": answered}
            raise OrcadError(f"closing the project failed: {msg or 'project still open'}")
    raise OrcadError(f"the project did not close within {timeout:.0f} s")


def active_design_path() -> str:
    st = tcl_json("::orcadMcp::api::modifiedState", 20)
    if not st.get("active"):
        raise OrcadError("no active design in Capture: pass design=<path to .dsn>")
    return st["name"]


def _recovery_dialog(pid: int) -> tuple[str, str] | None:
    """(title, button) of a known post-crash prompt Capture shows at start, if one is open."""
    for d in winutil.dialogs(pid):
        texts = " ".join(d.get("texts") or [])
        if "did not launch properly" in texts and "No" in (d.get("buttons") or []):
            return d.get("title") or "", "No"
        if "quit unexpectedly" in texts and "Close" in (d.get("buttons") or []):
            return d.get("title") or "", "Close"
        if "not properly closed" in texts and "Cancel" in (d.get("buttons") or []):
            # "Capture has detected projects that were not properly closed. They will be automatically
            # re-loaded." (after a kill, in a start without automation): Cancel skips the reload.
            return d.get("title") or "", "Cancel"
    return None


AUTOMATION_ENV = {"ENABLE_CAPTURE_AUTOMATION": "TRUE"}


def launch(design: str | None = None, wait_s: float = 300.0, recover: bool = True, automation: bool = True) -> dict:
    """Start Capture (optionally opening a .opj/.dsn) and wait for the bridge to answer.

    automation sets ENABLE_CAPTURE_AUTOMATION=TRUE, Cadence's own switch for scripted runs: Capture's scripts
    then skip the Cadence Login window (a modal web dialog that blocks closing Capture), the start page and the
    live-BOM generation on save.

    After a crash or kill Capture asks "did not launch properly ... Yes/No" and then shows a crash report and
    exits; with recover=True those are answered (No, Close) and Capture is started once more. Started without
    automation after a kill it shows "projects that were not properly closed ... re-loaded" (OK/Cancel), also after
    the bridge is up; recover answers Cancel."""
    if capture_pid():
        raise OrcadError("Capture is already running; use capture_status, or close it first.")
    sess = cadence.state_dir() / "capture_session.json"
    exe = cadence.tool("Capture.exe")
    args = [str(exe)] + ([str(Path(design).resolve())] if design else [])
    t0 = time.time()
    answered: list[str] = []
    for attempt in range(3):
        if sess.exists():
            sess.unlink()
        cadence.spawn(args, str(exe.parent), AUTOMATION_ENV if automation else None)
        started = time.time()
        while time.time() - t0 < wait_s:
            time.sleep(3)
            pid = capture_pid()
            if not pid:
                if time.time() - started > 15:
                    break  # exited (e.g. after the crash report): start again
                continue
            if sess.exists():
                try:
                    st = tcl_json("::orcadMcp::api::status", 20)
                except OrcadError:
                    continue
                if recover and not automation:
                    for _ in range(10):  # the reload prompt can appear after the bridge is up
                        rec = _recovery_dialog(pid)
                        if rec:
                            winutil.click(pid, rec[1], rec[0] or None)
                            answered.append(f"{rec[0] or '(untitled)'} -> {rec[1]}")
                            break
                        time.sleep(1)
                out = {"ok": True, "seconds": round(time.time() - t0), "status": st}
                if answered:
                    out["recovered"] = answered
                if design and not st.get("active_design"):
                    # Capture ignores a design given on its command line here: open it through the bridge.
                    try:
                        tcl(f"Open {tcl_quote(str(Path(design).resolve()))}", 120)
                        out["status"] = tcl_json("::orcadMcp::api::status", 20)
                    except OrcadError as e:
                        out["note"] = f"Capture is up but opening the design failed: {e}"
                return out
            rec = _recovery_dialog(pid) if recover else None
            if rec:
                winutil.click(pid, rec[1], rec[0] or None)
                answered.append(f"{rec[0] or '(untitled)'} -> {rec[1]}")
                continue
            dl = [d for d in _dialog_summary(pid) if d["buttons"]]
            if dl:
                return {"ok": False, "seconds": round(time.time() - t0),
                        "error": "Capture is waiting on a dialog; answer it with capture_answer_dialog, then call capture_status.",
                        "dialogs": dl}
        else:
            break
        if not recover:
            break
    return {"ok": False, "error": f"the bridge did not come up within {wait_s:.0f} s (licence checkout is slow; call capture_status later)",
            "answered": answered, "dialogs": _dialog_summary(capture_pid()) if capture_pid() else []}
