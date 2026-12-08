; OrCAD-MCP PCB Editor bridge: evaluates SKILL requests dropped into a folder.
; Loaded from %HOME%/pcbenv/allegro.ilinit. Requests: <dir>/inbox/req_<id>.il (SKILL source);
; replies: <dir>/inbox/res_<id>.txt ("OK\n<value %L>" or "ERR\n<message>") then res_<id>.done.
unless(boundp('orcadMcpDir) orcadMcpDir = "@DIR@")
orcadMcpInbox = strcat(orcadMcpDir "/inbox")
unless(boundp('orcadMcpBusy) orcadMcpBusy = nil)
unless(boundp('orcadMcpTimer) orcadMcpTimer = nil)

procedure( orcadMcpReadFile(path)
  let((p line (acc ""))
    p = infile(path)
    when(p
      while(gets(line p) acc = strcat(acc line))
      close(p))
    acc))

procedure( orcadMcpWrite(path text)
  let((p)
    p = outfile(path "w")
    when(p fprintf(p "%s" text) close(p))
    t))

procedure( orcadMcpHandle(name)
  let((id src res msg reply base)
    base = strcat(orcadMcpInbox "/")
    id = substring(name 5 strlen(name) - 7)
    src = orcadMcpReadFile(strcat(base name))
    deleteFile(strcat(base name))
    res = errsetstring(strcat("progn(\n" src "\n)") t)
    if( res then
      reply = strcat("OK\n" sprintf(nil "%L" car(res)))
    else
      msg = errset.errset
      reply = strcat("ERR\n" sprintf(nil "%L" msg)))
    orcadMcpWrite(strcat(base "res_" id ".txt") reply)
    orcadMcpWrite(strcat(base "res_" id ".done") "")
    t))

procedure( orcadMcpPoll(window timerId elapsed)
  unless(orcadMcpBusy
    orcadMcpBusy = t
    errset(
      foreach(f getDirFiles(orcadMcpInbox)
        when(rexMatchp("^req_.*\\.il$" f) orcadMcpHandle(f))) t)
    orcadMcpBusy = nil)
  t)

procedure( orcadMcpStart()
  unless(isDir(orcadMcpInbox) createDir(orcadMcpInbox))
  ; drop requests/replies left by an earlier session so they never run against a newly opened board
  foreach(f getDirFiles(orcadMcpInbox)
    when(rexMatchp("^\\(req\\|res\\)_" f) deleteFile(strcat(orcadMcpInbox "/" f))))
  when(orcadMcpTimer axlUIWTimerRemove(orcadMcpTimer))
  orcadMcpTimer = axlUIWTimerAdd(nil 250 nil 'orcadMcpPoll)
  orcadMcpWrite(strcat(orcadMcpDir "/allegro_session.txt") sprintf(nil "started %L" getCurrentTime()))
  t)

orcadMcpStart()
