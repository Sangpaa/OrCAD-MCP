"""Windows of the OrCAD processes, read and answered through Win32 only.

A Tcl call into Capture runs on Capture's UI thread, so a modal dialog holds it
until someone answers. These helpers work while Capture is blocked: they list
the visible top-level windows of a process (title, static texts, buttons) and
press a button by caption.
"""

import time

try:
    import win32api
    import win32con
    import win32gui
    import win32process
except ImportError:  # pragma: no cover - non-Windows
    win32gui = None


def pids_of(image: str) -> list[int]:
    """PIDs of running processes whose image name matches (case-insensitive)."""
    import subprocess

    out = subprocess.run(["tasklist", "/FI", f"IMAGENAME eq {image}", "/FO", "CSV", "/NH"],
                         capture_output=True, text=True, errors="replace").stdout
    pids = []
    for line in out.splitlines():
        parts = [p.strip('"') for p in line.split('","')]
        if len(parts) > 1 and parts[0].lower() == image.lower():
            try:
                pids.append(int(parts[1]))
            except ValueError:
                pass
    return pids


def pid_alive(pid: int) -> bool:
    if win32api is None:
        return True
    try:
        h = win32api.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    except Exception:
        return False
    try:
        import win32process as wp
        return wp.GetExitCodeProcess(h) == 259  # STILL_ACTIVE
    finally:
        win32api.CloseHandle(h)


def _children(hwnd):
    out = []
    def cb(h, _):
        try:
            out.append((h, win32gui.GetClassName(h), win32gui.GetWindowText(h)))
        except Exception:
            pass
        return True
    try:
        win32gui.EnumChildWindows(hwnd, cb, None)
    except Exception:
        pass
    return out


def windows(pid: int) -> list[dict]:
    """Visible titled top-level windows and dialogs of a process."""
    if win32gui is None:
        return []
    found = []
    def cb(h, _):
        try:
            if not win32gui.IsWindowVisible(h):
                return True
            _, p = win32process.GetWindowThreadProcessId(h)
            if p != pid:
                return True
            cls = win32gui.GetClassName(h)
            title = win32gui.GetWindowText(h)
            if not title and cls != "#32770":
                return True
            item = {"hwnd": h, "class": cls, "title": title,
                    "enabled": bool(win32gui.IsWindowEnabled(h))}
            if cls == "#32770":
                kids = _children(h)
                item["texts"] = [t for _, c, t in kids if c == "Static" and t.strip()]
                item["buttons"] = [t.replace("&", "") for _, c, t in kids if c == "Button" and t.strip()]
            found.append(item)
        except Exception:
            pass
        return True
    win32gui.EnumWindows(cb, None)
    return found


def dialogs(pid: int) -> list[dict]:
    """Dialog windows (class #32770) of the process, plus any window titled like a login."""
    return [w for w in windows(pid) if w["class"] == "#32770"]


def click(pid: int, button: str, title: str | None = None) -> dict:
    """Press the button whose caption matches (case-insensitive, & ignored) on a dialog of pid."""
    want = button.replace("&", "").strip().lower()
    for w in dialogs(pid):
        if title and title.lower() not in w["title"].lower():
            continue
        for h, cls, text in _children(w["hwnd"]):
            if cls == "Button" and text.replace("&", "").strip().lower() == want:
                ctrl_id = win32gui.GetDlgCtrlID(h)
                win32gui.PostMessage(w["hwnd"], win32con.WM_COMMAND, ctrl_id, h)
                time.sleep(0.5)
                return {"ok": True, "dialog": w["title"], "button": text.replace("&", "")}
    return {"ok": False, "error": f"no dialog button '{button}'", "dialogs": dialogs(pid)}


def close_window(pid: int, title: str) -> dict:
    for w in windows(pid):
        if title.lower() in w["title"].lower():
            win32gui.PostMessage(w["hwnd"], win32con.WM_CLOSE, 0, 0)
            return {"ok": True, "closed": w["title"]}
    return {"ok": False, "error": f"no window titled like '{title}'"}
