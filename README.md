# OrCAD-MCP

MCP server for Cadence OrCAD 25.1 on Windows: Capture schematics (live), PSpice simulation (batch) and PCB Editor boards (batch reports + live SKILL).

| Part | How it connects | Needs |
|---|---|---|
| Capture | Tcl bridge loaded by Capture at startup, 127.0.0.1 only, random token per session | a running Capture |
| PSpice | `psp_cmd.exe` on a netlist, results forced to `.PROBE/CSDF` text | nothing running |
| Netlist / BOM | `pstswp.exe` on the saved .dsn (the netlister Capture runs for PCB Editor) | nothing running |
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

## Tools

- **Setup:** `orcad_status`, `orcad_install_bridges`, `orcad_uninstall_bridges`
- **Capture (live):** `capture_launch`, `capture_quit`, `capture_status`, `capture_dialogs`, `capture_answer_dialog`, `capture_open_design`, `capture_design_info`, `capture_list_parts`, `capture_list_occurrences`, `capture_list_nets`, `capture_set_part_property`, `capture_save_design`, `capture_selection`, `capture_tcl`, `capture_api_search`, `capture_reload_bridge`
- **Capture drawing (live, database edits):** `capture_list_library_parts`, `capture_place_part`, `capture_part_pins`, `capture_add_wire`, `capture_connect_pins`, `capture_add_power`, `capture_add_net_label`, `capture_delete_part`, `capture_annotate`
- **Checks (batch):** `capture_check_design`
- **Netlist / BOM (batch):** `capture_netlist`, `capture_bom`
- **PSpice (batch):** `pspice_simulate`, `pspice_waveform`
- **PCB (batch):** `pcb_read_board`, `pcb_report`, `pcb_extract`
- **PCB Editor (live):** `allegro_launch`, `allegro_open_board`, `allegro_skill`, `allegro_dialogs`, `allegro_answer_dialog`

Capture's built-in DRC is not wrapped (see below); `capture_check_design` covers missing footprints, unannotated parts, unconnected pins and single-pin nets.

## Notes from bring-up (OrCAD 25.1 P001)

- MCP clients may start the server with a trimmed environment (no `CDS_LIC_FILE`). `psp_cmd` then hangs forever and `extracta` fails its licence check, so the server fills missing Cadence variables (`CDS_LIC_FILE`, `CDS_LIC_ONLY`, `HOME`, ...) from the registry for every child process.

- Licence checkout is slow on a network licence (~96 s for PSpice, 1–3 min for Capture start). Tools wait accordingly.
- Capture's per-user autoload folder is `%HOME%\cdssetup\OrCAD_Capture\<release>\tclscripts\capAutoLoad` (`%HOME%\cdssetup\capture\...` is not read).
- A standalone `tclsh` / Python Dbo session (`DboTclHelper_sCreateSession`) did not open within 90 s; likely the same licence wait, untested beyond that.
- `SelectPMItem` + `OPage` (returning 0) on the legacy FULLADD sample was followed by a Capture crash 4 out of 4 times (paced 4 s apart, and with the eval deferred out of the socket callback; the Cadence Login window was open each time). The cause is not isolated, so UI placement (`OPage`, `PlacePart`, `PlaceWire`) is not exposed as a tool; the typed tools use the Dbo database API.
- Parts and properties are per instance: a multi-part package (U1A, U1B) is two instances with reference U1, and hierarchical blocks are listed as parts.
- In a hierarchical design every occurrence (U4A in the second use of a schematic) carries its own property values, and the netlister reads those. Setting `PCB Footprint` on the instances alone left pstswp reporting it missing; `capture_set_part_property` therefore sets instances and occurrences.
- Placing through the Dbo API (`DboPage::NewPlacedInst`, `NewWireScalar`, `NewGlobal`, `DboWire::NewAlias`) needs the page written explicitly: `DboSchematic_SavePage` + `DboDesign::SaveSchematic`, then `DboSession_SaveDesign`. With `DboSession_SaveDesign` alone the new objects, and instance property edits, were lost on reopen. With the page saves, parts, wires, net labels, power symbols and deletions all appear in the netlist read from disk, with no reload.
- Power symbols (`capsym.olb` globals) connect at a hotspot offset from their origin (VCC_ARROW 0.1,0.1; GND 0.1,0); `capture_add_power` measures it and places the symbol so the hotspot lands on the given point.
- In a schematic used more than once, a new part gets hierarchy occurrences only after Capture reloads the design, and all of them share the instance reference (pstswp: Duplicate Reference Designator). Flow, verified on FULLADD through MCP calls only: place, `capture_save_design`, `capture_quit`, `capture_launch`, `capture_annotate`, `capture_save_design`. `ExpandSubTreeOccurrences` on the root, the in-memory alternative, reset the annotation of the existing occurrences (U3C became U3A) and is not used.
- Wire connectivity (tested): every pin hotspot or wire end lying anywhere on a wire joins its net, as does a wire end on another wire's middle (T). Wires that merely cross do not connect. `capture_add_wire` refuses a route that touches anything besides its end pins (unless `allow_touching`); `capture_connect_pins` tries straight/L/Z routes and takes the first clean one. Placement and drawing outside the page (page size in `capture_design_info`, mils → inches) are refused.
- `capture_quit`: the Cadence Login window, when open, disables the main window and ignores WM_CLOSE and IDCANCEL, so the tool then terminates Capture (after saving if asked); the next `capture_launch` answers the recovery prompts.
- Nets reported by `capture_part_pins` / `capture_list_nets` are Capture's in-memory nets and do not show new wires until a reload; `capture_netlist` / `capture_check_design` read the saved file.
- Appearance of placed parts and labels (reference/value text, label font) has not been checked by eye; connectivity has.
- Capture's DRC (`COrSpecificProjectManagerWrapper_PerformDRC`) returned 0 and wrote nothing; its results (`capGetDRCList`) need an `OrTclAdvancedDrc::Type` value the Tcl API does not expose.
- A probe of `DboTclBom_GetBOMJSON` (four argument variants in one call, one of them a plain string where a std::string pointer was expected) crashed Capture; cause not isolated. `capture_bom` is built from the pstswp netlist instead. `CloseProject` made Capture exit once, after discarding edits that included the occurrence expansion below.
- Opening `lowpass.opj` (PSpice advanced-analysis sample) in the GUI crashed Capture three times at the same address in `COrCMSysUtilsAdaptor` (constraint-manager code), from a Korean-named and an ASCII path. Passing `design=<path to .dsn>` instead opens it in the database session without a GUI window; reading, placing a part, a property edit, saving and the BOM were tried that way (from the Korean-named folder). Wires, power, labels and annotate were not tried on that path.
- pstswp's `-l` is the name-length limit: with 31, part names longer than 31 characters were truncated (`ORCAP-36006 ... is renamed`); the tools pass 255 by default.
- Started as a child of the MCP server, Capture and PCB Editor exited when the MCP client shut the server down. They are now started through WMI (`Win32_Process.Create`) and run independently.
- After a crash, Capture's next start asks "did not launch properly" (No), then shows a crash report (Close) and exits; `capture_launch` answers both and starts it again. It also opens the requested design through the bridge, since Capture ignored a design given on its command line.
- `axlOpenDesign` called inside the SKILL bridge's poll callback made PCB Editor exit; `allegro_open_board` runs it from a one-shot `axlUIWTimerAdd` timer instead.
- The PCB Editor bridge's request folder has no token (anyone who can write to %HOME%\\cdssetup\\orcad_mcp\\inbox can run SKILL); it is meant for a single-user PC. Stale requests are purged when PCB Editor starts.
- `capture_list_nets` reports nets per schematic (not flattened); `capture_netlist` gives the flat nets with occurrence-level pin references.
