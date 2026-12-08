# OrCAD-MCP Capture bridge: localhost-only, token-authenticated Tcl eval server.
# Installed by orcad-mcp; sourced by an autoload stub in
#   %HOME%/cdssetup/OrCAD_Capture/<ver>/tclscripts/capAutoLoad/orcad_mcp_autoload.tcl
# Protocol (binary, UTF-8):  client -> "<token> <nbytes>\n<script bytes>"
#                            server -> "OK <nbytes>\n<result>" | "ERR <nbytes>\n<errorInfo>"
namespace eval ::orcadMcp {
    variable port 47321
    variable dir [file dirname [file normalize [info script]]]
    variable token ""
    variable server ""
    variable buf
}

proc ::orcadMcp::randomToken {} {
    set t ""
    for {set i 0} {$i < 4} {incr i} { append t [format %08x [expr {int(rand() * 0xffffffff) ^ ([clock clicks] & 0xffffffff)}]] }
    return $t
}

proc ::orcadMcp::start {} {
    variable port; variable dir; variable token; variable server
    if {$server ne ""} { return $port }
    expr {srand([clock clicks] ^ [pid])}
    set token [::orcadMcp::randomToken]
    if {[catch {set server [socket -server ::orcadMcp::accept -myaddr 127.0.0.1 $port]}]} {
        set server [socket -server ::orcadMcp::accept -myaddr 127.0.0.1 0]
    }
    set port [lindex [fconfigure $server -sockname] 2]
    set f [open [file join $dir capture_session.json] w]
    puts $f "{\"port\": $port, \"token\": \"$token\", \"pid\": [pid], \"started\": [clock seconds]}"
    close $f
    return $port
}

proc ::orcadMcp::stop {} {
    variable server; variable dir
    if {$server ne ""} { catch {close $server}; set server "" }
    catch {file delete [file join $dir capture_session.json]}
}

proc ::orcadMcp::reload {} {
    variable dir
    uplevel #0 [list source [file join $dir capture_api.tcl]]
    return reloaded
}

proc ::orcadMcp::accept {sock addr cport} {
    variable buf
    if {$addr ne "127.0.0.1"} { close $sock; return }
    fconfigure $sock -translation binary -blocking 0 -buffering none
    set buf($sock) ""
    fileevent $sock readable [list ::orcadMcp::readable $sock]
}

proc ::orcadMcp::readable {sock} {
    if {[catch {::orcadMcp::handle $sock} err]} {
        catch {::orcadMcp::reply $sock ERR "bridge error: $err"}
    }
}

proc ::orcadMcp::handle {sock} {
    variable buf; variable token
    if {[catch {read $sock} data] || ([eof $sock] && $data eq "")} {
        catch {close $sock}; unset -nocomplain buf($sock); return
    }
    append buf($sock) $data
    set nl [string first "\n" $buf($sock)]
    if {$nl < 0} { return }
    set header [string range $buf($sock) 0 [expr {$nl-1}]]
    if {[llength $header] != 2} { ::orcadMcp::reply $sock ERR "bad header"; return }
    lassign $header tok n
    if {$tok ne $token} { ::orcadMcp::reply $sock ERR "bad token"; return }
    set body [string range $buf($sock) [expr {$nl+1}] end]
    if {[string length $body] < $n} { return }
    set script [encoding convertfrom utf-8 [string range $body 0 [expr {$n-1}]]]
    set buf($sock) ""
    fileevent $sock readable {}
    # Evaluate outside the socket event callback (after a short delay), as Capture's own comm
    # server hands requests to its message loop rather than running them inside fileevent.
    after 20 [list ::orcadMcp::execute $sock $script]
}

proc ::orcadMcp::execute {sock script} {
    set code [catch {uplevel #0 $script} res opts]
    if {$code == 0 || $code == 2} {
        ::orcadMcp::reply $sock OK $res
    } elseif {[dict exists $opts -errorinfo]} {
        ::orcadMcp::reply $sock ERR [dict get $opts -errorinfo]
    } else {
        ::orcadMcp::reply $sock ERR "Tcl returned code $code: $res"
    }
}

proc ::orcadMcp::reply {sock status text} {
    variable buf
    set bytes [encoding convertto utf-8 $text]
    catch {
        fconfigure $sock -blocking 1
        puts -nonewline $sock "$status [string length $bytes]\n$bytes"
        flush $sock
    }
    catch {close $sock}
    unset -nocomplain buf($sock)
}

if {[catch {::orcadMcp::start} ::orcadMcp::startError]} {
    catch {set f [open [file join $::orcadMcp::dir capture_bridge_error.txt] w]; puts $f $::orcadMcp::startError; close $f}
}
catch {::orcadMcp::reload}
catch {RegisterAction "_cdnOrAtCaptureExit" "::capCommServer::capTrue" "" "::orcadMcp::stop" ""}
