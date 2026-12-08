"""Where OrCAD is installed and where its per-user setup lives."""

import glob
import os
import re
from pathlib import Path

from .errors import OrcadError


def install_root() -> Path:
    """The SPB install root (C:/Cadence/SPB_25.1). ORCAD_ROOT or CDSROOT override it."""
    for var in ("ORCAD_ROOT", "CDSROOT"):
        v = os.environ.get(var)
        if v and Path(v, "tools", "bin").is_dir():
            return Path(v)
    found = sorted(glob.glob(r"C:/Cadence/SPB_*"), key=_version_key, reverse=True)
    for f in found:
        if Path(f, "tools", "bin", "Capture.exe").exists():
            return Path(f)
    raise OrcadError("OrCAD install not found: set ORCAD_ROOT to the SPB folder (e.g. C:/Cadence/SPB_25.1)")


def _version_key(p: str):
    m = re.search(r"SPB_(\d+)\.(\d+)", p)
    return (int(m.group(1)), int(m.group(2))) if m else (0, 0)


def bin_dir() -> Path:
    return install_root() / "tools" / "bin"


def tool(name: str) -> Path:
    p = bin_dir() / name
    if not p.exists():
        raise OrcadError(f"{name} not found in {bin_dir()}")
    return p


def release() -> str:
    """'25.1.0' for SPB_25.1: the folder name Capture uses under cdssetup/OrCAD_Capture."""
    m = re.search(r"SPB_(\d+)\.(\d+)", str(install_root()))
    if not m:
        raise OrcadError(f"cannot read the release from {install_root()}")
    return f"{m.group(1)}.{m.group(2)}.0"


def cadence_home() -> Path:
    """Cadence tools read %HOME% (OrCAD sets HOME=C:/SPB_Data); fall back to the user profile."""
    home = os.environ.get("HOME")
    if home and Path(home).is_dir():
        return Path(home)
    try:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as k:
            v, _ = winreg.QueryValueEx(k, "HOME")
            if Path(v).is_dir():
                return Path(v)
    except OSError:
        pass
    return Path.home()


def state_dir() -> Path:
    """Where the bridge files and the session file live: %HOME%/cdssetup/orcad_mcp."""
    return cadence_home() / "cdssetup" / "orcad_mcp"


def capture_autoload_dir() -> Path:
    """The per-user folder whose *.tcl Capture sources at startup (verified on 25.1)."""
    return cadence_home() / "cdssetup" / "OrCAD_Capture" / release() / "tclscripts" / "capAutoLoad"


CDS_VARS = ("CDS_LIC_FILE", "CDS_LIC_ONLY", "LM_LICENSE_FILE", "CDSROOT", "CDS_SITE", "HOME")


def _registry_env(name: str) -> str | None:
    try:
        import winreg
    except ImportError:
        return None
    for root, key in ((winreg.HKEY_CURRENT_USER, "Environment"),
                      (winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment")):
        try:
            with winreg.OpenKey(root, key) as k:
                v, _ = winreg.QueryValueEx(k, name)
                if v:
                    return str(v)
        except OSError:
            continue
    return None


def env() -> dict:
    """Environment for Cadence child processes. An MCP client may start this server with a trimmed
    environment (no CDS_LIC_FILE): psp_cmd then waits forever and extracta fails its licence check.
    Missing Cadence variables are filled from the user/system registry environment."""
    e = dict(os.environ)
    for name in CDS_VARS:
        if not e.get(name):
            v = _registry_env(name)
            if v:
                e[name] = v
    return e
