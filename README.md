# OrCAD-MCP

MCP server for Cadence OrCAD 25.1 on Windows: Capture schematics (live), PSpice simulation (batch) and PCB Editor boards (batch reports + live SKILL).

| Part | How it connects | Needs |
|---|---|---|
| Capture | Tcl bridge loaded by Capture at startup, 127.0.0.1 only, random token per session | a running Capture |
| PSpice | `psp_cmd.exe` on a netlist, results forced to `.PROBE/CSDF` text | nothing running |
| PCB Editor (read) | `extracta.exe` / `report.exe` on the .brd | nothing running |
| PCB Editor (live) | SKILL bridge loaded from `allegro.ilinit`, polls a request folder every 250 ms | a running PCB Editor |

## Install

```powershell
cd C:\Users\<you>\Desktop\OrCAD-MCP
uv venv; uv pip install -e .
.venv\Scripts\python -m orcad_mcp.server --install     # writes only under %HOME%\cdssetup and %HOME%\pcbenv
claude mcp add --scope user orcad -- C:\Users\<you>\Desktop\OrCAD-MCP\.venv\Scripts\python.exe -m orcad_mcp.server
```

`--install` writes:
- `%HOME%\cdssetup\orcad_mcp\` — `capture_bridge.tcl`, `capture_api.tcl`, `allegro_bridge.il`, session files, `inbox\`
- `%HOME%\cdssetup\OrCAD_Capture\25.1.0\tclscripts\capAutoLoad\orcad_mcp_autoload.tcl` (Capture's per-user autoload folder)
- two lines appended to `%HOME%\pcbenv\allegro.ilinit`

`--uninstall` removes them. OrCAD sets `HOME=C:\SPB_Data`; the server reads HOME from the environment or the registry.

## Notes from bring-up (OrCAD 25.1 P001)

- MCP clients may start the server with a trimmed environment (no `CDS_LIC_FILE`). `psp_cmd` then hangs forever and `extracta` fails its licence check, so the server fills missing Cadence variables (`CDS_LIC_FILE`, `CDS_LIC_ONLY`, `HOME`, ...) from the registry for every child process.

- Licence checkout is slow on a network licence (~96 s for PSpice, 1–3 min for Capture start). Tools wait accordingly.
- Capture's per-user autoload folder is `%HOME%\cdssetup\OrCAD_Capture\<release>\tclscripts\capAutoLoad` (`%HOME%\cdssetup\capture\...` is not read).
- A standalone `tclsh` / Python Dbo session (`DboTclHelper_sCreateSession`) did not open within 90 s; likely the same licence wait, untested beyond that.
- `SelectPMItem` + `OPage` (returning 0) on the legacy FULLADD sample was followed by a Capture crash 4 out of 4 times (paced 4 s apart, and with the eval deferred out of the socket callback; the Cadence Login window was open each time). The cause is not isolated, so UI placement (`OPage`, `PlacePart`, `PlaceWire`) is not exposed as a tool; the typed tools use the Dbo database API.
- Parts and properties are per instance: a multi-part package (U1A, U1B) is two instances with reference U1, and hierarchical blocks are listed as parts.
- The PCB Editor bridge's request folder has no token (anyone who can write to %HOME%\\cdssetup\\orcad_mcp\\inbox can run SKILL); it is meant for a single-user PC. Stale requests are purged when PCB Editor starts.
- Capture nets are reported per schematic (not flattened across hierarchy).
