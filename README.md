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
- **Capture (live):** `capture_launch`, `capture_quit`, `capture_close_design`, `capture_status`, `capture_dialogs`, `capture_answer_dialog`, `capture_open_design`, `capture_design_info`, `capture_list_parts`, `capture_list_occurrences`, `capture_list_nets`, `capture_set_part_property`, `capture_save_design`, `capture_selection`, `capture_tcl`, `capture_api_search`, `capture_reload_bridge`
- **Capture drawing (live, database edits):** `capture_new_design`, `capture_create_part`, `capture_fix_library_pin_names`, `capture_list_library_parts`, `capture_place_part`, `capture_part_pins`, `capture_add_wire`, `capture_connect_pins`, `capture_add_power`, `capture_add_net_label`, `capture_delete_part`, `capture_annotate`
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
- In a schematic used more than once, a new part has no hierarchy occurrences until they are rebuilt, and then all of them share the instance reference (pstswp: Duplicate Reference Designator). `capture_annotate` rebuilds them in place: `ExpandOccurrences` on each hierarchical block, which resets the references, sections and occurrence-level properties of the later uses of the schematic (halfadd_B: U1C became U1B), so these are recorded first, keyed by block path + part instance id (path names contain the references and change), and restored. Verified on a fresh FULLADD copy: existing references and an occurrence-only footprint (U4A) kept, the new part numbered, netlist clean, no Capture restart. `ExpandSubTreeOccurrences` on the root without the restore is what lost the annotation earlier.
- Wire connectivity (tested): every pin hotspot or wire end lying anywhere on a wire joins its net, as does a wire end on another wire's middle (T). Wires that merely cross do not connect. `capture_add_wire` refuses a route that touches anything besides its end pins (unless `allow_touching`); `capture_connect_pins` tries straight/L/Z routes and takes the first clean one. Placement and drawing outside the page (page size in `capture_design_info`, mils → inches) are refused.
- Cadence Login: a modal web dialog that disables the main window and ignores WM_CLOSE / IDCANCEL. Capture's own scripts skip it when `ENABLE_CAPTURE_AUTOMATION=TRUE` (Cadence's switch for scripted runs; it also skips the start page and the live BOM on save), so `capture_launch` sets it. Started that way, Capture also skipped the post-crash recovery prompts, and `capture_quit` closed it normally (WM_CLOSE, about 3 s, save prompt answered). For a Capture started otherwise, `capture_quit` closes the Login widget through Tcl (`orPrm::DestroyWidget`) first and terminates the process only as a last resort.
- Exit leftovers: designs opened with `design=` sit only in the Dbo session, so the active-design check missed them; `capture_quit` now saves (save=True) or refuses their unsaved changes and releases them before closing (a long session holding several was once killed after 60 s). A kill, and closing a Capture started without automation (it crashes on exit after the Login widget is destroyed), make the next start ask "did not launch properly" and, without automation, "projects that were not properly closed ... re-loaded". `capture_quit` then removes the designs' `.DSNlck` files and runs one automation start + normal close, which clears that flag (checked: the following manual start showed only Cadence Login); `capture_launch` answers the reload prompt with Cancel.
- Every editing tool saves the design afterwards (`save=False` to batch), so the file, the netlist and Capture agree and no unsaved work is left for a close prompt.
- Capture's in-memory nets (`DboPage` net objects) do not pick up wires added through the API until the design is reloaded; `StartDBBatchUpdate`/`EndDBBatchUpdate` did not change that. `capture_part_pins` and `capture_list_nets` therefore read nets from the saved file through pstswp (under a second; Value stands in for missing footprints); `source="memory"` gives Capture's view.
- `capture_close_design` runs `capClosePM [capGetActivePMDoc]` from Capture's event loop after the bridge call returns: `CloseProject` refuses while the Session Log has focus (and once made Capture exit when run inside the bridge call). Reopening in the same Capture reuses the design still held in the Dbo session; removing it with `DboSession_RemoveDesign` and then reopening crashed Capture, so that is not done.
- Appearance of placed parts and labels (reference/value text, label font) has not been checked by eye; connectivity has.
- Capture's DRC (`COrSpecificProjectManagerWrapper_PerformDRC`) returned 0 and wrote nothing; its results (`capGetDRCList`) need an `OrTclAdvancedDrc::Type` value the Tcl API does not expose.
- `DboTclBom_GetBOMJSON` takes and returns `std::string`, which neither Cadence's Tcl binding nor its Python binding (`_DboPyWriteBasic.pyd`, Python 3.9) converts: `GetBOMOptionsJSON` returned an opaque `_p_std__string` handle in Tcl and a `SwigPyObject` in Python, and passing a Tcl string where the pointer is expected is the likely cause of the earlier crash. `capture_bom` is built from the pstswp netlist instead.
- Opening `lowpass.opj` (PSpice advanced-analysis sample) in the GUI crashed Capture three times at the same address in `COrCMSysUtilsAdaptor` (constraint-manager code), from a Korean-named and an ASCII path. Passing `design=<path to .dsn>` instead opens it in the database session without a GUI window; reading, placing a part, a property edit, saving and the BOM were tried that way (from the Korean-named folder). Wires, power, labels and annotate were not tried on that path.
- pstswp's `-l` is the name-length limit: with 31, part names longer than 31 characters were truncated (`ORCAP-36006 ... is renamed`); the tools pass 255 by default.
- Started as a child of the MCP server, Capture and PCB Editor exited when the MCP client shut the server down. They are now started through WMI (`Win32_Process.Create`) and run independently.
- After a crash, Capture's next start asks "did not launch properly" (No), then shows a crash report (Close) and exits; `capture_launch` answers both and starts it again. It also opens the requested design through the bridge, since Capture ignored a design given on its command line.
- `axlOpenDesign` called inside the SKILL bridge's poll callback made PCB Editor exit; `allegro_open_board` runs it from a one-shot `axlUIWTimerAdd` timer instead.
- Footprint authoring through `allegro_skill` (no dedicated tool yet): `axlDBCreatePadStack(name drill pads)` takes three arguments, with drill = `make_axlPadStackDrill(?drillDiameter ?plating "PLATED"/"NON_PLATED" ?holeType "circle_drill" ?figure "CIRCLE" ?figureSize w:h ?drillChar)` and pads a list of `make_axlPadStackPad(?layer "TOP"/"BOTTOM"/"DEFAULT_INTERNAL"/"SOLDERMASK_TOP" ?type "REGULAR" ?figure "CIRCLE" ?figureSize w:h)` (or nil). `axlDBCreatePin(padstack xy pinText)` wants nil or a `make_axlPinText(?number ...)` struct as the third argument; a plain string returns nil without an error. `arglist('fn)` shows a lambda's formal arguments. `axlOpenDesign(?design "x.dra" ?mode "wf")` makes a new package drawing, `axlPadstackToDisk(name path)` writes a .pad, and `padpath`/`psmpath` set with `axlSetVariable` last for the session only.
- `axlSaveDesign(?noConfirm t)` without `?design` returned the design name but did not write the file (the .brd kept its earlier timestamp and lost the later edits); pass `?design <full path>`.
- Capture's Place > Search Providers (Unified Search) is a web panel behind Cadence Pulse: under `ENABLE_CAPTURE_AUTOMATION` (no Cadence login) Pulse returns no search URL, and part selection happens in the embedded browser, so it is not scriptable here.
- After changing `capture_api.tcl`, run `orcad_install_bridges`: Capture loads the installed copy, and `/mcp reconnect` alone leaves the old one (`orcad_status` lists it under `outdated_files`).
- The PCB Editor bridge's request folder has no token (anyone who can write to %HOME%\\cdssetup\\orcad_mcp\\inbox can run SKILL); it is meant for a single-user PC. Stale requests are purged when PCB Editor starts.
- Several pages in one schematic: with parts and wires drawn through the tools on two or three pages (in a design made by Dbo calls and in one made by Capture's own `capNewDesign`), pstswp kept the nets of one page only; the other pages' wired pins vanished from `pstxnet.dat` and packaging failed with SPCODD-228 / SPCODD-53 ("null object ID"). Reloading the saved file showed the right connectivity in Capture, so the file holds it and pstswp does not read it. Re-saving every page and `DboSchematic::UpdateFlatNetsOfAllInstantiatingDesigns` did not help; the same circuits on one page netlisted correctly (custom part, labels, power). Hierarchical designs with one page per schematic (FULLADD) are not affected. Hence `capture_new_design` makes single-page designs, the drawing tools return a `warning` when the schematic has more pages, and `capture_netlist` adds a hint to SPCODD-228.
- `DboSchematic::NewPage` takes (status, name) and leaves the page 0 x 0 until `SetPageWidth` / `SetPageHeight` (mils); the drawing tools then refuse every point as outside the page.
- `capture_create_part` follows Cadence's own Dbo recipe (`tclscripts/capPSpiceModelApp/.../MdlANDSymbolCreate.tcl`: NewPackage, NewCell, NewPart "X.Normal", NewSymbolPinScalar, Package NewDevice + Device NewPinNumber, SavePackageAll, SaveLib) but raises a Tcl error where that script calls `exit`, which would quit Capture. Pins are passive: in the multi-page test above, wired power and output pins were the ones missing, before the page count turned out to be the cause.
- A `PCB Footprint` containing `.` (common in PADS decal names such as `IC_SOP8_3X3_0.65`) stops the PCB Editor netlist with ORCAP-36071; `capture_create_part` refuses such names and `capture_netlist` adds a hint.
- Ultra Librarian symbols (e.g. TI OPA189IDGKR) name pins `'+IN` / `'-IN`; pstswp then fails with SPCODD-434 "Offset must be an integer number" and SPCODD-409. `capture_fix_library_pin_names` strips the apostrophe (DboLibPart pins `SetPinName`, `SavePackageAll`, `SaveLib`); `capture_netlist` points to it.
- `capture_place_part` placed parts whose pins landed on an existing wire or pin, and they silently joined that net (a feedback capacitor ended up shorted to the output). It now refuses such a placement unless `allow_touching`. Placement origins are not symbol corners: the Discrete `R` (pins 0.5 in apart) and `CAP` (0.3 in) are vertical at rotation 0.
- A `.dsn` deleted from disk stays in the Dbo session, and creating or opening that path again failed with "could not open design". `capture_new_design` and `design=` now drop that stale copy first (`DboSession RemoveDesign`; only for files that no longer exist, unlike the reopen case above).
- A net label named `GND` (or any power net name) joins the power symbols' net of that name; dense connector pins can take labels instead of power symbols.
- `capture_list_nets` reports nets per schematic (not flattened); `capture_netlist` gives the flat nets with occurrence-level pin references.
