"""OrCAD MCP server: Capture (live, Tcl bridge), PSpice (batch), PCB Editor (batch reports + live SKILL bridge)."""

import argparse
import functools
import json
import re
import sys
from importlib import resources

import anyio
from mcp.server.fastmcp import FastMCP

from . import allegro, apidocs, cadence, capture, netlist, pcb, pspice, winutil
from .errors import OrcadError

INSTRUCTIONS = """Drives Cadence OrCAD 25.1 on this PC.

Capture (schematics): talks to a RUNNING Capture through a localhost Tcl bridge that Capture loads at startup.
- First use: orcad_install_bridges, then capture_launch (licence checkout takes 1-3 minutes; it answers the
  post-crash prompts itself). Capture keeps running after this server stops.
- Read: capture_design_info, capture_list_parts, capture_list_nets (nets of the saved file), capture_list_occurrences
  (flattened hierarchy) - active design, or design=<path to .dsn>.
- Edit: capture_set_part_property (instances and hierarchy occurrences). Every editing tool saves the design
  afterwards (save=False to batch several edits, then capture_save_design), so Capture is never left holding
  unsaved work and capture_quit closes it without prompts.
- Netlist / BOM: capture_netlist and capture_bom run pstswp on the SAVED .dsn (no Capture needed): flat nets with
  pin numbers, and a grouped BOM. Every part needs a PCB Footprint.
- Anything else: capture_tcl with the Capture Tcl API; look commands up first with capture_api_search.
- New work: capture_new_design makes a .dsn with ONE large page; capture_create_part adds a box symbol with
  numbered pins and a PCB Footprint to a .olb (made if missing). Downloaded vendor libraries: run
  capture_fix_library_pin_names first (Ultra Librarian's '+IN pin names break the netlist). Draw each design on a single page: drawing on
  2+ pages of one schematic gave netlists that kept only one page's nets (the tools warn when that applies).
- Draw: capture_list_library_parts -> capture_place_part (returns pin coordinates) -> capture_connect_pins /
  capture_add_wire, capture_add_power, capture_add_net_label, capture_delete_part -> capture_part_pins /
  capture_list_nets / capture_check_design to confirm the connections. These edit the database; an open page
  window may not show the change until it is reopened.
- Avoid through capture_tcl: SelectPMItem + OPage (followed by Capture crashes), DboTclBom_GetBOMJSON and
  CloseProject (each made Capture exit once), page UpdatePageState / pin GetWire (one crash), and continue/break
  inside your own Dbo iterator loops without advancing the iterator (Capture hangs).
- design=<path to .dsn> opens a design in the database session without a GUI window. Use it when opening in
  the GUI crashes Capture (the lowpass.opj sample did, in constraint-manager code); reading, placing, property edits, save and BOM were
  tested so.
- Hierarchy: parts placed in a schematic used several times share one reference until capture_annotate,
  which builds their occurrences and numbers them (no restart needed).
- A modal dialog holds every call: the error names it; answer with capture_answer_dialog.

PSpice: pspice_simulate runs psp_cmd on netlist text or a .cir (each run checks out a licence, ~100 s here);
pspice_waveform reads traces from the resulting .csd (mag/db/phase, decimated or at given x values).

PCB Editor: pcb_read_board / pcb_report / pcb_extract read a .brd in batch (no GUI, ~30 s per call).
allegro_launch / allegro_open_board / allegro_skill drive a running PCB Editor through a SKILL bridge
(loaded from allegro.ilinit).
"""

MULTI_PAGE_WARNING = (
    "this schematic has several pages: designs drawn with these tools on 2+ pages of one schematic netlisted wrong "
    "(pstswp kept one page's nets; SPCODD-228). Draw on one page (capture_new_design makes a large single-page "
    "design) and check with capture_netlist.")

mcp = FastMCP("orcad-mcp", instructions=INSTRUCTIONS)
_register = mcp.tool


def _threaded_tool():
    """Register a sync tool so it runs in a worker thread: PSpice and extracta calls take minutes
    and would otherwise block the server's event loop (and with it every other request)."""
    def deco(fn):
        @functools.wraps(fn)
        async def wrapper(*args, **kwargs):
            return await anyio.to_thread.run_sync(functools.partial(fn, *args, **kwargs))
        return _register()(wrapper)
    return deco


mcp.tool = _threaded_tool


def _ok(data) -> str:
    return json.dumps(data, ensure_ascii=False, indent=1, default=str)


def _run(fn, *a, **k) -> str:
    try:
        return _ok(fn(*a, **k))
    except OrcadError as e:
        return _ok({"ok": False, "error": str(e)})


# ------------------------------------------------------------------ setup
@mcp.tool()
def orcad_status() -> str:
    """Install location, bridge install state, and whether Capture / PCB Editor are running and reachable."""
    def f():
        out = {"install_root": str(cadence.install_root()), "release": cadence.release(),
               "cadence_home": str(cadence.cadence_home()),
               "capture_bridge": capture.install_status(), "allegro_bridge": allegro.install_status(),
               "capture_pids": winutil.pids_of("Capture.exe"), "allegro_pids": allegro.allegro_pids()}
        try:
            out["capture"] = capture.tcl_json("::orcadMcp::api::status", 10)
        except OrcadError as e:
            out["capture"] = {"reachable": False, "why": str(e)}
        if out["allegro_pids"]:
            try:
                out["allegro"] = {"design": allegro.skill("axlCurrentDesign()", 10)}
            except OrcadError as e:
                out["allegro"] = {"reachable": False, "why": str(e)}
        return out
    return _run(f)


@mcp.tool()
def orcad_install_bridges() -> str:
    """Install (or refresh) the Capture Tcl bridge and the PCB Editor SKILL bridge for this user.
    Writes only under %HOME%/cdssetup and %HOME%/pcbenv (not the Cadence install). Takes effect at the next start
    of each program; a running Capture can pick it up with capture_reload_bridge."""
    return _run(lambda: {"capture": capture.install(), "allegro": allegro.install()})


@mcp.tool()
def orcad_uninstall_bridges() -> str:
    """Remove both bridges (autoload stub, bridge files, allegro.ilinit lines added by this server)."""
    return _run(lambda: {"capture": capture.uninstall(), "allegro": allegro.uninstall()})


# ------------------------------------------------------------------ Capture
@mcp.tool()
def capture_launch(design: str = "", wait_s: int = 300, recover: bool = True, automation: bool = True) -> str:
    """Start Capture (optionally opening a .opj/.dsn) and wait until its bridge answers (1-3 min: licence checkout).
    Capture runs independently of this server. With recover, the prompts Capture shows after a crash
    ("did not launch properly" -> No, crash report -> Close, then it exits) are answered and Capture is started
    again. Other dialogs (licence choice, ...) stop the wait and are listed. automation sets Cadence's
    ENABLE_CAPTURE_AUTOMATION: no Cadence Login window, start page or live BOM on save."""
    return _run(capture.launch, design or None, wait_s, recover, automation)


@mcp.tool()
def capture_quit(save: bool = False, discard: bool = False) -> str:
    """Close Capture normally (about 3 s): save=True saves the active design and every modified design opened
    with design= first; unsaved changes without save or discard are refused. Those session designs are released
    before closing. Terminates it only if it does not close within 60 s; then it removes the designs' lock files
    and starts Capture once more to answer the crash prompts and close it cleanly (about 2-3 min more), so the
    next start shows no recovery prompt."""
    return _run(capture.quit, save, discard)


@mcp.tool()
def capture_close_design(save: bool = False, discard: bool = False) -> str:
    """Close the active project and keep Capture running (then capture_open_design another, or the same one to
    reload it from disk). save=True saves first; unsaved changes without save or discard are refused."""
    return _run(capture.close_design, save, discard)


@mcp.tool()
def capture_status() -> str:
    """Capture version, active design and document, as seen through the bridge."""
    return _run(capture.tcl_json, "::orcadMcp::api::status", 20)


@mcp.tool()
def capture_dialogs() -> str:
    """Dialogs Capture shows right now (title, texts, buttons). A modal one blocks every bridge call."""
    def f():
        pid = capture.capture_pid()
        if not pid:
            raise OrcadError("Capture is not running")
        return [{k: d.get(k) for k in ("title", "texts", "buttons", "enabled")} for d in winutil.dialogs(pid)]
    return _run(f)


@mcp.tool()
def capture_answer_dialog(button: str, title: str = "") -> str:
    """Press a button (by caption, e.g. 'OK', 'No', 'Close') on a Capture dialog, optionally the one whose title contains title."""
    def f():
        pid = capture.capture_pid()
        if not pid:
            raise OrcadError("Capture is not running")
        return winutil.click(pid, button, title or None)
    return _run(f)


@mcp.tool()
def capture_open_design(path: str) -> str:
    """Open a Capture project (.opj) or design (.dsn) in the running Capture's GUI and make it active."""
    q = capture.tcl_quote(str(path))
    return _run(lambda: {"opened": capture.tcl(f"Open {q}", 120) , "status": capture.tcl_json("::orcadMcp::api::status", 20)})


@mcp.tool()
def capture_design_info(design: str = "") -> str:
    """Schematics and pages of the active design (or design=<path to .dsn>): part and wire counts, page size."""
    return _run(capture.tcl_json, f"::orcadMcp::api::designInfo {capture.tcl_quote(design)}", 60)


@mcp.tool()
def capture_list_parts(design: str = "", with_properties: bool = False, with_pins: bool = False) -> str:
    """Placed parts per page: reference, value, source part/library, footprint, location (inches), rotation.
    with_properties adds every effective property; with_pins adds each pin's number, name and net."""
    return _run(capture.tcl_json,
                f"::orcadMcp::api::listParts {capture.tcl_quote(design)} {int(with_properties)} {int(with_pins)}", 120)


@mcp.tool()
def capture_list_nets(design: str = "", source: str = "saved") -> str:
    """Connectivity: each net with its pins (REF.PIN) plus unconnected pins. source="saved" reads the design file
    through the netlister (flat, hierarchy expanded, current after any edit tool since they save); "memory" asks
    Capture per schematic, which misses wires drawn since the design was loaded."""
    if source != "saved":
        return _run(capture.tcl_json, f"::orcadMcp::api::listNets {capture.tcl_quote(design)}", 120)

    def f():
        res, _ = _saved_nets(design)
        nets = [{"name": n, "pins": p} for n, p in res["nets"].items() if n.upper() != "NC"]
        unsaved = None
        if not design:
            unsaved = capture.tcl_json("::orcadMcp::api::modifiedState", 20).get("modified")
        return {"source": "saved file", "design": res.get("design"), "unsaved_changes_in_capture": unsaved,
                "nets": nets, "unconnected": res["nets"].get("NC", [])}
    return _run(f)


@mcp.tool()
def capture_set_part_property(ref: str, name: str, value: str, design: str = "", save: bool = True) -> str:
    """Set a property (e.g. 'PCB Footprint', 'Value') on the part(s) with reference ref, on both the schematic
    instances and their hierarchy occurrences. ref may be a package (U2), an instance reference, or one occurrence
    (U4A: only that occurrence). The netlist reads occurrence values, so in a hierarchical design setting only the
    instance is not enough. Saved to disk unless save=False."""
    q = capture.tcl_quote
    return _run(_edit, f"::orcadMcp::api::setPartProperty {q(design)} {q(ref)} {q(name)} {q(value)}", 60, design, save)


@mcp.tool()
def capture_save_design(design: str = "") -> str:
    """Save the active design (or design=<path>) to disk."""
    return _run(capture.tcl_json, f"::orcadMcp::api::saveDesign {capture.tcl_quote(design)}", 120)


@mcp.tool()
def capture_selection() -> str:
    """The objects selected in Capture's schematic editor."""
    return _run(capture.tcl_json, "::orcadMcp::api::selection", 20)


@mcp.tool()
def capture_tcl(script: str, timeout_s: int = 60) -> str:
    """Evaluate Tcl in the running Capture (global level) and return the result string.
    Use the Dbo database API (DboSession_*, $design NewViewsIter ...). Avoid page/placement UI commands
    (OPage, PlacePart): an OPage sequence crashed Capture 25.1 in testing, losing unsaved work.
    The current session is $::DboSession_s_pDboSession; GetActivePMDesign gives the active design."""
    return _run(lambda: {"result": capture.tcl(script, timeout_s)})


@mcp.tool()
def capture_api_search(query: str, source: str = "all", limit: int = 15) -> str:
    """Search the Capture Tcl API reference shipped with OrCAD. source: all | database | snippets | pspice.
    All words must match (method name or description)."""
    return _run(apidocs.search, query, source, limit)


@mcp.tool()
def capture_reload_bridge() -> str:
    """Re-copy the bridge files and reload capture_api.tcl in the running Capture (after an upgrade)."""
    def f():
        capture.install()
        return {"reloaded": capture.tcl("::orcadMcp::reload", 20)}
    return _run(f)


@mcp.tool()
def capture_list_occurrences(design: str = "", with_properties: bool = False) -> str:
    """Flattened hierarchy: every part occurrence with its occurrence reference (U4A), hierarchy path
    (halfadd_B/U4), value and footprint. A schematic used twice appears once per use. Hierarchical blocks are
    listed too (value = the child schematic)."""
    q = capture.tcl_quote
    return _run(capture.tcl_json, f"::orcadMcp::api::occurrences {q(design)} {1 if with_properties else 0}", 120)


@mcp.tool()
def capture_netlist(design: str, out_dir: str = "", footprint_prop: str = "PCB Footprint",
                    include_nets: bool = True, long_names: bool = True) -> str:
    """Create the PCB Editor (Allegro) netlist of a .dsn with pstswp and return flat parts and nets
    (net -> ["U1.6", ...], pin numbers). Runs from the file on disk, so save edits first (capture_save_design).
    out_dir defaults to a temp folder; point it at <project>/allegro to feed a board. Every part needs footprint_prop.
    long_names: pstswp's -l name limit 255 (default) instead of 31; with 31, longer part names were truncated
    ("renamed") and could merge distinct parts."""
    def f():
        r = netlist.generate(design, out_dir or None, footprint_prop, long_names=long_names)
        if not include_nets:
            r.pop("nets", None)
        return r
    return _run(f)


@mcp.tool()
def capture_bom(design: str, footprint_prop: str = "PCB Footprint") -> str:
    """Bill of materials of a .dsn (saved file), grouped by part / value / footprint with quantities and
    occurrence references, built from the flat netlist."""
    return _run(netlist.bom, design, footprint_prop)


@mcp.tool()
def capture_list_library_parts(library: str, pattern: str = "*") -> str:
    """Parts in a Capture library (.olb path, or a name under the install's library folder such as 'Discrete',
    'Connector', 'pspice/analog'). pattern is a glob on the part name ('R*', '*LS08*')."""
    q = capture.tcl_quote
    return _run(capture.tcl_json, f"::orcadMcp::api::libParts {q(library)} {q(pattern)}", 120)


@mcp.tool()
def capture_new_design(path: str, width_in: float = 44.0, height_in: float = 34.0) -> str:
    """Create a new design (.dsn) with one schematic (SCHEMATIC1) and one page (PAGE1) of the given size in inches
    (default 44 x 34, size E), saved at once; then draw with design=<path>. One page on purpose: designs drawn
    with these tools on several pages of one schematic netlisted with only one page's nets. Refuses an existing
    path. No .opj is written; netlist, BOM and the drawing tools work on the .dsn."""
    q = capture.tcl_quote
    return _run(capture.tcl_json, f"::orcadMcp::api::newDesign {q(path)} {float(width_in)} {float(height_in)}", 120)


@mcp.tool()
def capture_create_part(library: str, name: str, reference: str, footprint: str, pins_left: list[list[str]],
                        pins_right: list[list[str]] | None = None, body_width_in: float = 0.6) -> str:
    """Add a single-section part to a Capture library (.olb path; created if missing): a box with pins_left down
    its left edge and pins_right down its right edge at 0.1 in pitch, each pin [number, name], all passive;
    reference prefix ('U', 'J', ...) and PCB Footprint set on the package. Refuses a name already in the library.
    Check the pin numbers after placing it (capture_place_part returns them) and with capture_netlist."""
    q = capture.tcl_quote

    def plist(pins):
        return "[list " + " ".join("[list " + " ".join(q(str(x)) for x in p[:2]) + "]" for p in (pins or [])) + "]"
    body = max(1, int(round(body_width_in * 100)))
    return _run(capture.tcl_json, f"::orcadMcp::api::createPart {q(library)} {q(name)} {q(reference)} {q(footprint)} "
                f"{plist(pins_left)} {plist(pins_right)} {body}", 120)


@mcp.tool()
def capture_fix_library_pin_names(library: str) -> str:
    """Strip a leading apostrophe from pin names in every part of a Capture library (.olb) and save it.
    Vendor symbols (Ultra Librarian: '+IN, '-IN) carry it, and pstswp then fails with SPCODD-434 / SPCODD-409.
    Run it on downloaded libraries before placing their parts; returns the renamed pins."""
    return _run(capture.tcl_json, f"::orcadMcp::api::cleanPinNames {capture.tcl_quote(library)}", 120)


def _edit(script: str, timeout: float, design: str, save: bool):
    """Run an editing command, then save the design so the file on disk, the netlist and Capture agree (an
    unsaved design leaves save prompts behind and is lost if Capture is terminated)."""
    res = capture.tcl_json(script, timeout)
    if save and isinstance(res, dict):
        res["saved"] = bool(capture.tcl_json(f"::orcadMcp::api::saveDesign {capture.tcl_quote(design)}", 120).get("saved"))
    if isinstance(res, dict) and res.get("schematic"):
        try:
            counts = capture.tcl_json(f"::orcadMcp::api::pageCounts {capture.tcl_quote(design)}", 60)
        except OrcadError:
            counts = {}
        if counts.get(res["schematic"], 1) > 1:
            res["warning"] = MULTI_PAGE_WARNING
    return res


def _saved_nets(design: str) -> tuple[dict, dict]:
    """(net -> pins, pin -> net) of the design as saved, plus whether Capture holds unsaved changes."""
    path = design or capture.active_design_path()
    res = netlist.connectivity(path)
    if not res.get("ok"):
        raise OrcadError("netlisting the saved design failed: " + "; ".join(res.get("errors", [])[:5]))
    return res, {p: n for n, pins in res["nets"].items() for p in pins}


def _tcl_list(items) -> str:
    return "[list " + " ".join(capture.tcl_quote(i) for i in items) + "]"


@mcp.tool()
def capture_place_part(library: str, part: str, x_in: float, y_in: float, ref: str = "", rotation: int = 0,
                       mirror: bool = False, unit: int = 0, properties: dict[str, str] | None = None,
                       schematic: str = "", page: str = "", design: str = "", save: bool = True,
                       allow_touching: bool = False) -> str:
    """Place a library part on a schematic page (database edit, no GUI): part is the package name ('R', '74LS08')
    or a view ('R.Normal'); x_in/y_in in inches from the page origin (top-left, y down); rotation 0/90/180/270;
    unit = section index for multi-part packages (0 = A). properties e.g. {"Value": "10k", "PCB Footprint": "0603"}.
    Returns the pins with their coordinates (wire to those). schematic/page are needed when the design has several.
    Refused (nothing placed) when a pin would land on a wire or on another pin, which would join it to that net,
    unless allow_touching. The origin is not the symbol's corner: pins can sit left of / above x_in, y_in (the
    Discrete R and CAP are vertical at rotation 0), so leave room and use the returned coordinates.
    An open page window may not show it until reopened. Saved to disk unless save=False."""
    q = capture.tcl_quote
    props = [x for kv in (properties or {}).items() for x in kv]
    return _run(_edit, f"::orcadMcp::api::placePart {q(design)} {q(library)} {q(part)} {q(ref)} {float(x_in)} "
                f"{float(y_in)} {int(rotation)} {1 if mirror else 0} {int(unit)} {q(schematic)} {q(page)} {_tcl_list(props)} "
                f"{1 if allow_touching else 0}", 120, design, save)


@mcp.tool()
def capture_part_pins(ref: str, design: str = "", net_source: str = "saved") -> str:
    """Pins of a part (every section): number, name, net, and connection point in inches. net_source="saved"
    takes nets from the design file (current after any edit tool, which saves); "memory" asks Capture, whose
    in-memory nets miss wires drawn since the design was loaded."""
    q = capture.tcl_quote

    def f():
        secs = capture.tcl_json(f"::orcadMcp::api::partPins {q(design)} {q(ref)}", 60)
        if net_source != "saved":
            return secs
        res, pin_net = _saved_nets(design)
        for s in secs:
            cands = [s.get("ref", ""), s.get("part_reference", ""), re.sub(r"[A-Z]$", "", s.get("ref", ""))]
            for p in s.get("pins", []):
                p["net"] = next((pin_net[f"{c}.{p['number']}"] for c in cands if f"{c}.{p['number']}" in pin_net), "")
        return secs
    return _run(f)


@mcp.tool()
def capture_add_wire(points: list[list[float]], allow_touching: bool = False, schematic: str = "", page: str = "",
                     design: str = "", save: bool = True) -> str:
    """Draw a wire through points [[x,y], ...] in inches (page origin top-left, y down; page size in
    capture_design_info); each segment horizontal or vertical. Capture joins into the net every pin connection
    point (capture_part_pins) or wire end lying anywhere on the wire, and an end landing on another wire's middle
    (a T); wires that merely cross do not connect. The wire is refused if it would touch anything besides the pins
    at its two ends, unless allow_touching."""
    q = capture.tcl_quote
    flat = [float(c) for p in points for c in p]
    return _run(_edit, f"::orcadMcp::api::addWire {q(design)} {_tcl_list(flat)} {q(schematic)} {q(page)} "
                f"{{}} {1 if allow_touching else 0}", 120, design, save)


@mcp.tool()
def capture_connect_pins(ref_a: str, pin_a: str, ref_b: str, pin_b: str, route: str = "horizontal_first",
                         design: str = "", save: bool = True) -> str:
    """Wire pin_a of ref_a to pin_b of ref_b (pin number or name) on the same page. Tries a straight, L
    (route: horizontal_first | vertical_first first) and Z routes and uses the first that touches no other pin,
    power symbol or wire (touching would join them to the net); errors if none is clean."""
    q = capture.tcl_quote
    return _run(_edit, f"::orcadMcp::api::connectPins {q(design)} {q(ref_a)} {q(pin_a)} {q(ref_b)} {q(pin_b)} "
                f"{q(route)}", 120, design, save)


@mcp.tool()
def capture_add_power(net: str, x_in: float, y_in: float, symbol: str = "", rotation: int = 0,
                      schematic: str = "", page: str = "", design: str = "", save: bool = True) -> str:
    """Place a power / ground symbol whose connection point is at (x_in, y_in) (put it on a pin or wire end);
    net is the global net name (VCC, +3V3, GND). symbol from capsym.olb: VCC, VCC_ARROW, VCC_BAR, VCC_CIRCLE,
    VCC_WAVE, GND, GND_POWER, GND_SIGNAL, GND_EARTH (default: GND for nets starting with GND, else VCC_ARROW)."""
    q = capture.tcl_quote
    sym = symbol or ("GND" if net.upper().startswith(("GND", "VSS", "0")) else "VCC_ARROW")
    return _run(_edit, f"::orcadMcp::api::addPower {q(design)} {q(net)} {q(sym)} {float(x_in)} {float(y_in)} "
                f"{int(rotation)} {q(schematic)} {q(page)}", 120, design, save)


@mcp.tool()
def capture_add_net_label(net: str, x_in: float, y_in: float, schematic: str = "", page: str = "",
                          design: str = "", save: bool = True) -> str:
    """Name the wire passing through (x_in, y_in) (a net alias). Wires on one page with the same label are one net.
    Keep the design on one page: labels across pages of one schematic did not netlist (see capture_new_design)."""
    q = capture.tcl_quote
    return _run(_edit, f"::orcadMcp::api::addNetLabel {q(design)} {q(net)} {float(x_in)} {float(y_in)} "
                f"{q(schematic)} {q(page)}", 120, design, save)


@mcp.tool()
def capture_delete_part(ref: str, design: str = "", save: bool = True) -> str:
    """Delete every placed instance with this reference (wires stay)."""
    q = capture.tcl_quote
    return _run(_edit, f"::orcadMcp::api::deletePart {q(design)} {q(ref)}", 120, design, save)


@mcp.tool()
def capture_annotate(dry_run: bool = False, design: str = "", save: bool = True) -> str:
    """Give part occurrences unique references. Parts placed in a schematic used several times first get their
    hierarchy occurrences built (existing references, sections and occurrence properties are kept), then every
    duplicate or 'R?' occurrence gets the next free number. Single-section parts only (multi-section ones are
    reported). Saved unless save=False or dry_run."""
    return _run(_edit, f"::orcadMcp::api::annotate {capture.tcl_quote(design)} {1 if dry_run else 0}", 120, design, save and not dry_run)


@mcp.tool()
def capture_check_design(design: str, footprint_prop: str = "PCB Footprint") -> str:
    """Design-rule check of a saved .dsn from its flat netlist: missing footprints, unannotated references (R?),
    unconnected pins, single-pin nets. (Capture's built-in DRC returns results only through types the Tcl API
    does not expose.)"""
    return _run(netlist.check, design, footprint_prop)


# ------------------------------------------------------------------ PSpice
@mcp.tool()
def pspice_simulate(netlist: str = "", cir_path: str = "", name: str = "circuit", timeout_s: int = 900) -> str:
    """Run PSpice in batch on SPICE netlist text (saved as <name>.cir in a work folder) or an existing .cir.
    .PROBE is forced to .PROBE/CSDF so results are readable with pspice_waveform. Returns errors, warnings,
    and the analyses with their trace names. Expect ~100 s of licence checkout per run."""
    return _run(pspice.simulate, netlist or None, cir_path or None, name, timeout_s)


@mcp.tool()
def pspice_waveform(csd: str, traces: list[str], analysis: str = "", form: str = "mag",
                    max_points: int = 200, at: list[float] | None = None) -> str:
    """Trace values from a PSpice .csd file. analysis: substring like 'AC' or 'Transient' (first section by default).
    form: mag | db | phase | real | imag. at: x values (s or Hz) to interpolate at instead of returning the curve."""
    return _run(pspice.waveform, csd, traces, analysis or None, form, max_points, at)


# ------------------------------------------------------------------ PCB (batch)
@mcp.tool()
def pcb_read_board(board: str, section: str = "summary") -> str:
    """Read a PCB Editor .brd without the GUI (extracta). section: summary | components | nets | all.
    summary: board header, counts, unrouted/unplaced hints; nets include etch length, vias and pins."""
    def f():
        d = pcb.read_board(board)
        if section == "components":
            return d["components"]
        if section == "nets":
            return {"nets": d["nets"], "unconnected_pins": d["unconnected_pins"]}
        if section == "all":
            return d
        return {"board": d["board"], "components": len(d["components"]),
                "unplaced": [c["refdes"] for c in d["components"] if not c["placed"]],
                "nets": len(d["nets"]), "nets_without_etch": [n["name"] for n in d["nets"]
                                                               if n["etch_length"] in ("", 0, 0.0) and len(n["pins"]) > 1],
                "unconnected_pins": len(d["unconnected_pins"])}
    return _run(f)


@mcp.tool()
def pcb_report(board: str, code: str, max_chars: int = 20000) -> str:
    """A PCB Editor report as text (report.exe -v code), e.g. drc, bom, net, ucn (unconnected pins),
    upc (unplaced), eln (etch length by net), sum (summary/dangling), x-section."""
    def f():
        t = pcb.report(board, code)
        return {"code": code, "chars": len(t), "text": t[:max_chars], "truncated": len(t) > max_chars}
    return _run(f)


@mcp.tool()
def pcb_extract(board: str, view: str, fields: list[str]) -> str:
    """Raw extracta query: view (COMPONENT, COMPONENT_PIN, NET, SYMBOL, PADSTACK, LAYER, RAT_PIN, ...) and its fields
    (see C:/Cadence/SPB_25.1/share/pcb/text/views/*.txt for names). Returns header and rows."""
    def f():
        (hdr, rows), = pcb.extract(board, [[view, *fields]])
        return {"header": hdr, "rows": rows[:5000], "total": len(rows)}
    return _run(f)


# ------------------------------------------------------------------ PCB Editor (live)
@mcp.tool()
def allegro_launch(board: str = "", wait_s: int = 300) -> str:
    """Start PCB Editor (optionally opening a .brd) and wait for its SKILL bridge. It runs independently of this
    server (closing Claude does not close it)."""
    return _run(allegro.launch, board or None, wait_s)


@mcp.tool()
def allegro_open_board(board: str, wait_s: int = 120) -> str:
    """Open another .brd in the running PCB Editor (replacing the current one; save it first with
    allegro_skill('axlSaveDesign()') if it has changes)."""
    return _run(allegro.open_board, board, wait_s)


@mcp.tool()
def allegro_skill(code: str, timeout_s: int = 60) -> str:
    """Evaluate SKILL in the running PCB Editor; returns the value printed with %L.
    E.g. axlCurrentDesign(), axlDBGetDesign()->components, axlShell("zoom fit")."""
    return _run(lambda: {"result": allegro.skill(code, timeout_s)})


@mcp.tool()
def allegro_dialogs() -> str:
    """Dialogs PCB Editor shows right now."""
    return _run(lambda: [{k: d.get(k) for k in ("title", "texts", "buttons")}
                         for p in allegro.allegro_pids() for d in winutil.dialogs(p)])


@mcp.tool()
def allegro_answer_dialog(button: str, title: str = "") -> str:
    """Press a button on a PCB Editor dialog by caption."""
    def f():
        pids = allegro.allegro_pids()
        if not pids:
            raise OrcadError("PCB Editor is not running")
        return winutil.click(pids[0], button, title or None)
    return _run(f)


def main() -> None:
    ap = argparse.ArgumentParser(prog="orcad-mcp")
    ap.add_argument("--install", action="store_true", help="install the Capture and PCB Editor bridges and exit")
    ap.add_argument("--uninstall", action="store_true", help="remove the bridges and exit")
    a = ap.parse_args()
    if a.install:
        print(_ok({"capture": capture.install(), "allegro": allegro.install()}))
        return
    if a.uninstall:
        print(_ok({"capture": capture.uninstall(), "allegro": allegro.uninstall()}))
        return
    mcp.run()


if __name__ == "__main__":
    main()
