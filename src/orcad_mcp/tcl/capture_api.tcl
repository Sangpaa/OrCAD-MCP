# OrCAD-MCP Capture API: JSON-returning helpers over the Capture Dbo Tcl API.
# Loaded into Capture by capture_bridge.tcl. Every public proc returns a JSON string.
namespace eval ::orcadMcp::api {}

# ---------- JSON helpers ----------
proc ::orcadMcp::api::js {s} {
    set m [list \\ \\\\ \" \\\" \n \\n \r \\r \t \\t \b \\b \f \\f]
    set s [string map $m $s]
    regsub -all {[\x00-\x1f]} $s {} s
    return "\"$s\""
}
# jo k1 v1 k2 v2 ... (values already JSON)
proc ::orcadMcp::api::jo {args} {
    set parts {}
    foreach {k v} $args { lappend parts "[js $k]: $v" }
    return "\{[join $parts {, }]\}"
}
proc ::orcadMcp::api::ja {items} { return "\[[join $items {, }]\]" }
proc ::orcadMcp::api::jsa {items} { set o {}; foreach i $items { lappend o [js $i] }; return [ja $o] }
proc ::orcadMcp::api::jnum {n} { if {[string is double -strict $n]} { return $n } ; return [js $n] }
proc ::orcadMcp::api::jbool {b} { expr {$b ? "true" : "false"} }

# ---------- Dbo helpers ----------
proc ::orcadMcp::api::dget {d k} { if {[dict exists $d $k]} { return [dict get $d $k] }; return "" }
proc ::orcadMcp::api::cstr {} { return [DboTclHelper_sMakeCString] }
proc ::orcadMcp::api::str {cs} { return [DboTclHelper_sGetConstCharPtr $cs] }
proc ::orcadMcp::api::getName {obj} { set c [cstr]; $obj GetName $c; return [str $c] }

proc ::orcadMcp::api::design {path} {
    set st [DboState]
    if {$path eq ""} {
        set d [GetActivePMDesign]
        if {$d eq "NULL" || $d eq ""} { error "no active design in Capture: open one (capture_open_design) or pass design=<path to .dsn>" }
        return $d
    }
    if {![file exists $path]} {
        set dropped [dropStaleDesign $path]
        error "no design file at $path[expr {$dropped ? { (Capture still held a copy of the deleted file; it was dropped from the session)} : {}}]"
    }
    set d [DboSession_GetDesignAndSchematics $::DboSession_s_pDboSession [DboTclHelper_sMakeCString $path] $st]
    if {$d eq "NULL" || $d eq ""} { error "could not open design $path" }
    return $d
}

# A design stays in the Dbo session after its .dsn is deleted from disk; creating or opening that path again then
# fails ("could not open design"). Drop such a copy; returns 1 if one was dropped.
proc ::orcadMcp::api::dropStaleDesign {path} {
    set st [DboState]
    set s $::DboSession_s_pDboSession
    DboSession -this $s
    set want [string tolower [file normalize $path]]
    set hit {}
    set it [$s NewDesignsIter $st]
    set d [$it NextDesign $st]
    while {$d ne "NULL"} {
        if {[string tolower [file normalize [getName $d]]] eq $want} { lappend hit $d }
        set d [$it NextDesign $st]
    }
    delete_DboSessionDesignsIter $it
    foreach d $hit { $s RemoveDesign $d }
    expr {[llength $hit] > 0}
}

# Every design in the Dbo session (GUI projects and ones opened with design=), with its modified flag.
proc ::orcadMcp::api::sessionDesigns {} {
    set st [DboState]
    set s $::DboSession_s_pDboSession
    DboSession -this $s
    set out {}
    set it [$s NewDesignsIter $st]
    set d [$it NextDesign $st]
    while {$d ne "NULL"} {
        set m 0
        catch { set m [$d IsModified] }
        lappend out [jo path [js [getName $d]] modified [jbool $m]]
        set d [$it NextDesign $st]
    }
    delete_DboSessionDesignsIter $it
    ja $out
}

# Before closing Capture: save (save=1) the modified session designs, then drop every design that has no GUI
# project window, so Capture has nothing of ours left to hold on exit. Returns {saved, released}.
proc ::orcadMcp::api::releaseSession {save} {
    set st [DboState]
    set s $::DboSession_s_pDboSession
    DboSession -this $s
    set active ""
    set a [GetActivePMDesign]
    if {$a ne "NULL" && $a ne ""} { set active [string tolower [getName $a]] }
    set all {}
    set it [$s NewDesignsIter $st]
    set d [$it NextDesign $st]
    while {$d ne "NULL"} { lappend all $d; set d [$it NextDesign $st] }
    delete_DboSessionDesignsIter $it
    set saved {}; set released {}
    foreach d $all {
        set n [getName $d]
        set m 0
        catch { set m [$d IsModified] }
        if {$save && $m} { DboSession_SaveDesign $s $d; lappend saved $n }
        if {[string tolower $n] ne $active} { $s RemoveDesign $d; lappend released $n }
    }
    jo saved [jsa $saved] released [jsa $released]
}

# Calls body for every page: vars sch (name), pg (page object), pgName
proc ::orcadMcp::api::forPages {d schVar pgVar pgNameVar body} {
    upvar $schVar sch $pgVar pg $pgNameVar pgName
    set st [DboState]
    set it [$d NewViewsIter $st $::IterDefs_SCHEMATICS]
    set v [$it NextView $st]
    while {$v ne "NULL"} {
        set schObj [DboViewToDboSchematic $v]
        set sch [getName $schObj]
        set pit [$schObj NewPagesIter $st]
        set pg [$pit NextPage $st]
        while {$pg ne "NULL"} {
            set pgName [getName $pg]
            set code [catch {uplevel 1 $body} res opts]
            if {$code == 1} { delete_DboSchematicPagesIter $pit; delete_DboLibViewsIter $it; return -options $opts $res }
            if {$code == 3} { break }
            set pg [$pit NextPage $st]
        }
        delete_DboSchematicPagesIter $pit
        set v [$it NextView $st]
    }
    delete_DboLibViewsIter $it
}

proc ::orcadMcp::api::forInsts {pg instVar body} {
    upvar $instVar inst
    set st [DboState]
    set iit [$pg NewPartInstsIter $st]
    set inst [$iit NextPartInst $st]
    while {$inst ne "NULL"} {
        # continue/break in body must not skip advancing the iterator (that loops forever inside Capture)
        set code [catch {uplevel 1 $body} res opts]
        if {$code == 1} { delete_DboPagePartInstsIter $iit; return -options $opts $res }
        if {$code == 3} { break }
        set inst [$iit NextPartInst $st]
    }
    delete_DboPagePartInstsIter $iit
}

proc ::orcadMcp::api::effProps {obj} {
    set st [DboState]
    set n [cstr]; set v [cstr]; set t [DboTclHelper_sMakeDboValueType]; set e [DboTclHelper_sMakeInt]
    set it [$obj NewEffectivePropsIter $st]
    set out {}
    set s [$it NextEffectiveProp $n $v $t $e]
    while {[$s OK] == 1} {
        lappend out [str $n] [str $v]
        set s [$it NextEffectiveProp $n $v $t $e]
    }
    delete_DboEffectivePropsIter $it
    return $out
}

proc ::orcadMcp::api::prop {obj name} {
    set v [cstr]
    $obj GetEffectivePropStringValue [DboTclHelper_sMakeCString $name] $v
    return [str $v]
}

proc ::orcadMcp::api::instRef {inst} { set c [cstr]; $inst GetReferenceDesignator $c; return [str $c] }

proc ::orcadMcp::api::instPins {inst} {
    # returns list of {number name net}
    set st [DboState]; set c [cstr]; set out {}
    set pi [$inst NewPinsIter $st]
    set pin [$pi NextPin $st]
    while {$pin ne "NULL"} {
        $pin GetPinNumber $c; set num [str $c]
        $pin GetPinName $c; set nm [str $c]
        set net [$pin GetNet $st]
        set nn ""
        if {$net ne "NULL"} { $net GetNetName $c; set nn [str $c] }
        lappend out [list $num $nm $nn]
        set pin [$pi NextPin $st]
    }
    delete_DboPartInstPinsIter $pi
    return $out
}

# ---------- public API ----------
proc ::orcadMcp::api::status {} {
    set d [GetActivePMDesign]
    set path [capGetActiveDocumentPathName]
    set active "null"
    if {$d ne "NULL" && $d ne ""} { set active [js [getName $d]] }
    jo version [js [GetProductVersion]] tcl [js [info patchlevel]] active_design $active active_document [js $path] pid [pid]
}

proc ::orcadMcp::api::designInfo {path} {
    set d [design $path]
    set st [DboState]
    set schs {}
    array set pages {}
    forPages $d sch pg pgName {
        set np 0; forInsts $pg inst { incr np }
        lappend pages($sch) [jo name [js $pgName] parts $np wires [$pg GetWireCount $st] \
            width_in [jnum [expr {[$pg GetPageWidth] / 1000.0}]] height_in [jnum [expr {[$pg GetPageHeight] / 1000.0}]]]
    }
    foreach s [array names pages] { lappend schs [jo name [js $s] pages [ja $pages($s)]] }
    set root ""
    catch { set c [cstr]; $d GetRootName $c; set root [str $c] }
    jo name [js [getName $d]] root [js $root] schematics [ja $schs]
}

proc ::orcadMcp::api::listParts {path withProps withPins} {
    set d [design $path]
    set st [DboState]
    set out {}
    forPages $d sch pg pgName {
        set upi [$pg GetDocUnitsPerInch]
        forInsts $pg inst {
            set loc [$inst GetLocation $st]
            set p [effProps $inst]
            set pd [dict create {*}$p]
            set fields [list ref [js [instRef $inst]] \
                value [js [dget $pd Value]] \
                part_reference [js [dget $pd {Part Reference}]] \
                source_part [js [dget $pd {Source Part}]] \
                source_library [js [dget $pd {Source Library}]] \
                footprint [js [dget $pd {PCB Footprint}]] \
                schematic [js $sch] page [js $pgName] \
                x_in [jnum [expr {double([DboTclHelper_sGetCPointX $loc]) / $upi}]] \
                y_in [jnum [expr {double([DboTclHelper_sGetCPointY $loc]) / $upi}]] \
                rotation [expr {[$inst GetRotation $st] * 90}]]
            if {$withProps} {
                set pl {}
                foreach {k v} $p { lappend pl $k [js $v] }
                lappend fields properties [jo {*}$pl]
            }
            if {$withPins} {
                set pins {}
                foreach pn [instPins $inst] { lassign $pn num nm net; lappend pins [jo number [js $num] name [js $nm] net [js $net]] }
                lappend fields pins [ja $pins]
            }
            lappend out [jo {*}$fields]
        }
    }
    ja $out
}

proc ::orcadMcp::api::listNets {path} {
    # Schematic-level connectivity: nets are keyed by schematic, because the same
    # name in two schematics of a hierarchy is not the same net until flattened.
    # Pins are REF.NUMBER (REF.NAME for hierarchical-block pins, which have no number).
    set d [design $path]
    array set nets {}
    set unconnected {}
    forPages $d sch pg pgName {
        forInsts $pg inst {
            set r [instRef $inst]
            foreach pn [instPins $inst] {
                lassign $pn num nm net
                set id [expr {$num ne "" ? "$r.$num" : "$r.$nm"}]
                if {$net eq ""} { lappend unconnected [js "$sch/$id"] } else { lappend nets([list $sch $net]) [js $id] }
            }
        }
    }
    set items {}
    foreach k [lsort -dictionary [array names nets]] {
        lassign $k sch n
        lappend items [jo schematic [js $sch] name [js $n] pins [ja [lsort -unique $nets($k)]]]
    }
    jo nets [ja $items] unconnected_pins [ja $unconnected] note [js "schematic-level nets: names are not merged across hierarchy levels"]
}

proc ::orcadMcp::api::setPartProperty {path ref name value} {
    set d [design $path]
    set st [DboState]
    set n 0
    set cn [DboTclHelper_sMakeCString $name]
    set cv [DboTclHelper_sMakeCString $value]
    forPages $d sch pg pgName {
        set hit 0
        forInsts $pg inst {
            if {[instRef $inst] eq $ref} {
                $inst SetEffectivePropStringValue $cn $cv
                incr n; incr hit
            }
        }
        # instance edits are only written with the page (DboSession_SaveDesign alone did not keep them)
        if {$hit} { savePage $d $sch $pg }
    }
    # Occurrences carry their own values in a hierarchical design (the netlist reads these): set those whose
    # occurrence reference (U4A) or package reference (U4) matches.
    set no 0
    foreach o [occList [$d GetRootOccurrence $st]] {
        set r [occRef $o]
        if {$r eq $ref || [occPkgRef $o] eq $ref} {
            $o SetEffectivePropStringValue $cn $cv
            incr no
        }
    }
    if {$n == 0 && $no == 0} { error "no part with reference $ref" }
    catch {$d MarkModified}
    jo ref [js $ref] property [js $name] value [js $value] instances_changed $n occurrences_changed $no saved false
}

# ---- hierarchy occurrences (the flattened design)
proc ::orcadMcp::api::occList {occ} {
    set st [DboState]
    set out {}
    if {$occ eq "NULL" || $occ eq ""} { return {} }
    set it [$occ NewChildrenIter $st $::IterDefs_INSTS]
    set c [$it NextOccurrence $st]
    while {$c ne "NULL"} {
        set c [DboOccurrenceToDboInstOccurrence $c]
        lappend out $c
        lappend out {*}[occList $c]
        set c [$it NextOccurrence $st]
    }
    delete_DboOccurrenceChildrenIter $it
    return $out
}
proc ::orcadMcp::api::occRef {o} { set c [cstr]; $o GetReferenceDesignator $c; str $c }
proc ::orcadMcp::api::occPkgRef {o} { set c [cstr]; if {[catch {$o GetReference $c}]} { return "" }; str $c }
proc ::orcadMcp::api::occProp {o name} {
    set c [cstr]; $o GetEffectivePropStringValue [DboTclHelper_sMakeCString $name] $c; str $c
}
proc ::orcadMcp::api::occurrences {path {withProps 0}} {
    set d [design $path]
    set st [DboState]
    set out {}
    foreach o [occList [$d GetRootOccurrence $st]] {
        set pn [cstr]; $o GetPathName $pn
        set f [list ref [js [occRef $o]] package [js [occPkgRef $o]] path [js [str $pn]] \
            value [js [occProp $o Value]] footprint [js [occProp $o {PCB Footprint}]]]
        if {$withProps} {
            set pl {}
            foreach {k v} [effProps $o] { lappend pl $k [js $v] }
            lappend f properties [jo {*}$pl]
        }
        lappend out [jo {*}$f]
    }
    ja $out
}

proc ::orcadMcp::api::saveDesign {path} {
    set d [design $path]
    set s [DboSession_SaveDesign $::DboSession_s_pDboSession $d]
    jo saved [jbool [$s OK]] name [js [getName $d]]
}

proc ::orcadMcp::api::selection {} {
    set out {}
    if {[catch {GetSelectedObjects} sel]} { return [jo selected [ja {}] note [js "no schematic page is open in Capture ($sel)"]] }
    foreach o $sel {
        set t [$o GetObjectType]
        set f [list type $t]
        catch { lappend f ref [js [instRef [DboBaseObjectToDboPartInst $o]]] }
        catch { set c [cstr]; $o GetName $c; lappend f name [js [str $c]] }
        lappend out [jo {*}$f]
    }
    ja $out
}

# ================================================================ editing (Dbo, no UI)
# Pages are written with DboSchematic_SavePage: DboSession_SaveDesign alone did not write new page objects.
proc ::orcadMcp::api::libPath {lib} {
    if {[file exists $lib]} { return [file normalize $lib] }
    set base [file join [file dirname [file dirname [file dirname [info nameofexecutable]]]] tools capture library]
    foreach cand [list $lib $lib.olb [string tolower $lib].olb] {
        foreach dir [list $base [file join $base pspice]] {
            set f [file join $dir $cand]
            if {[file exists $f]} { return [file normalize $f] }
            foreach g [glob -nocomplain -directory $dir *] { if {[string equal -nocase [file tail $g] $cand]} { return [file normalize $g] } }
        }
    }
    error "library not found: $lib (give a path to the .olb)"
}
proc ::orcadMcp::api::openLib {lib} {
    set st [DboState]
    set l [DboSession_GetLib $::DboSession_s_pDboSession [DboTclHelper_sMakeCString [libPath $lib]] $st]
    if {$l eq "NULL"} { error "could not open library $lib" }
    return $l
}
proc ::orcadMcp::api::libParts {lib {pattern *}} {
    set st [DboState]
    set l [openLib $lib]
    set out {}
    set it [$l NewPartsIter $st]
    set p [$it Next $st]
    while {$p ne "NULL"} {
        set c [cstr]; $p GetName $c; set n [str $c]
        if {[string match -nocase $pattern $n]} { lappend out [js $n] }
        set p [$it Next $st]
    }
    jo library [js [libPath $lib]] parts [ja $out]
}
proc ::orcadMcp::api::findPage {d schName pageName} {
    set found {}
    forPages $d sch pg pn {
        if {($schName eq "" || [string equal -nocase $sch $schName]) && ($pageName eq "" || [string equal -nocase $pn $pageName])} {
            lappend found [list $sch $pn $pg]
        }
    }
    if {[llength $found] == 0} { error "no page '$pageName' in schematic '$schName'" }
    if {[llength $found] > 1} {
        set names {}; foreach f $found { lappend names "[lindex $f 0]/[lindex $f 1]" }
        error "several pages match; give schematic and page: [join $names {, }]"
    }
    return [lindex $found 0]
}
proc ::orcadMcp::api::savePage {d sch pg} {
    set st [DboState]
    $pg MarkModified
    set s [$d GetSchematic [DboTclHelper_sMakeCString $sch] $st]
    DboSchematic_SavePage $s $pg
    $d SaveSchematic $s
}
proc ::orcadMcp::api::pt {x y upi} { DboTclHelper_sMakeCPoint [expr {int(round($x * $upi))}] [expr {int(round($y * $upi))}] }
proc ::orcadMcp::api::pinInfo {inst upi} {
    set st [DboState]
    set out {}
    set it [$inst NewPinsIter $st]
    set p [$it NextPin $st]
    while {$p ne "NULL"} {
        set a [cstr]; $p GetPinNumber $a
        set b [cstr]; $p GetPinName $b
        set h [$p GetOffsetHotSpot $st]
        set n [$p GetNet $st]; set net ""
        if {$n ne "NULL"} { set c [cstr]; $n GetNetName $c; set net [str $c] }
        lappend out [jo number [js [str $a]] name [js [str $b]] net [js $net] \
            x_in [jnum [expr {double([DboTclHelper_sGetCPointX $h]) / $upi}]] y_in [jnum [expr {double([DboTclHelper_sGetCPointY $h]) / $upi}]]]
        set p [$it NextPin $st]
    }
    delete_DboPartInstPinsIter $it
    ja $out
}
proc ::orcadMcp::api::partPins {path ref} {
    set d [design $path]
    set out {}
    forPages $d sch pg pn {
        set upi [$pg GetDocUnitsPerInch]
        forInsts $pg inst {
            if {[instRef $inst] eq $ref} {
                set p [dict create {*}[effProps $inst]]
                lappend out [jo ref [js $ref] part_reference [js [dget $p {Part Reference}]] schematic [js $sch] page [js $pn] pins [pinInfo $inst $upi]]
            }
        }
    }
    if {$out eq ""} { error "no part with reference $ref" }
    ja $out
}
proc ::orcadMcp::api::placePart {path lib part ref x y rot mirror unit schName pageName props {allowTouching 0}} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    checkInPage $pg $x $y
    set l [openLib $lib]
    set pkgName [lindex [split $part .] 0]
    set view [expr {[string first . $part] >= 0 ? $part : "$part.Normal"}]
    set pkg [DboLib_GetPackage $l [DboTclHelper_sMakeCString $pkgName] $st]
    if {$pkg eq "NULL"} { error "no package '$pkgName' in [libPath $lib] (see capture_list_library_parts)" }
    set dev [DboPackage_GetDevice $pkg $unit $st]
    if {$dev eq "NULL"} { error "package $pkgName has no unit $unit" }
    set cell [$dev GetCell $st]
    set lp [$cell GetPart [DboTclHelper_sMakeCString $view] $st]
    if {$lp eq "NULL"} { error "no part view '$view' for package $pkgName" }
    set inst [$pg NewPlacedInst $st [DboTclHelper_sMakeCString ""] [DboTclHelper_sMakeCString $pkgName] $lp $dev [pt $x $y $upi] [expr {int($rot / 90) % 4}] [expr {$mirror ? 1 : 0}]]
    if {$inst eq "NULL" || [$st OK] != 1} { error "NewPlacedInst failed" }
    if {$ref ne ""} { $inst SetReference [DboTclHelper_sMakeCString $ref] }
    foreach {k v} $props { $inst SetEffectivePropStringValue [DboTclHelper_sMakeCString $k] [DboTclHelper_sMakeCString $v] }
    if {!$allowTouching} {
        # a pin placed on a wire or on another pin joins that net silently
        set t [placedTouches $pg $inst]
        if {[llength $t]} {
            $pg DeletePartInst $inst
            error "part not placed: its pins would connect to [join $t {; }]. Move it, or pass allow_touching to connect them on purpose."
        }
    }
    savePage $d $sch $pg
    set c [cstr]; $inst GetName $c
    jo ref [js [instRef $inst]] instance [js [str $c]] schematic [js $sch] page [js $pn] pins [pinInfo $inst $upi] saved false
}
proc ::orcadMcp::api::addWire {path coords schName pageName {allowed {}} {force 0}} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    if {[llength $coords] < 4 || [llength $coords] % 2} { error "points must be x1 y1 x2 y2 ... (inches)" }
    set du {}
    foreach {x y} $coords { checkInPage $pg $x $y; lappend du [expr {int(round($x * $upi))}] [expr {int(round($y * $upi))}] }
    if {!$force} {
        # pins at the two ends are what the wire is for; anything else it touches would join the net
        set ends {}
        foreach h [pageHotspots $pg] {
            lassign $h name hx hy
            if {([list $hx $hy] eq [lrange $du 0 1]) || ([list $hx $hy] eq [lrange $du end-1 end])} { lappend ends $name }
        }
        set t [routeTouches $pg $du [concat $allowed $ends]]
        if {[llength $t]} { error "the wire would also connect: [join $t {; }]. Route around, or pass allow_touching to connect them on purpose." }
    }
    set segs {}
    for {set i 0} {$i + 3 < [llength $coords]} {incr i 2} {
        lassign [lrange $coords $i [expr {$i+3}]] x1 y1 x2 y2
        if {$x1 != $x2 && $y1 != $y2} { error "segment $x1,$y1 -> $x2,$y2 is diagonal: wires must be horizontal or vertical" }
        set w [$pg NewWireScalar $st [pt $x1 $y1 $upi] [pt $x2 $y2 $upi]]
        if {$w eq "NULL"} { error "NewWireScalar failed" }
        lappend segs [ja [list [jnum $x1] [jnum $y1] [jnum $x2] [jnum $y2]]]
    }
    savePage $d $sch $pg
    jo schematic [js $sch] page [js $pn] segments [ja $segs] saved false
}
proc ::orcadMcp::api::pinXY {d ref num} {
    set st [DboState]
    set hits {}
    forPages $d sch pg pn {
        forInsts $pg inst {
            if {[instRef $inst] eq $ref} {
            set it [$inst NewPinsIter $st]
            set p [$it NextPin $st]
            while {$p ne "NULL"} {
                set a [cstr]; $p GetPinNumber $a; set b [cstr]; $p GetPinName $b
                if {[str $a] eq $num || [str $b] eq $num} {
                    set h [$p GetOffsetHotSpot $st]
                    set upi [$pg GetDocUnitsPerInch]
                    lappend hits [list $sch $pn [expr {double([DboTclHelper_sGetCPointX $h]) / $upi}] [expr {double([DboTclHelper_sGetCPointY $h]) / $upi}]]
                }
                set p [$it NextPin $st]
            }
            delete_DboPartInstPinsIter $it
            }
        }
    }
    if {[llength $hits] != 1} { error "pin $ref.$num: [llength $hits] matches" }
    return [lindex $hits 0]
}
proc ::orcadMcp::api::connectPins {path refA pinA refB pinB via} {
    set d [design $path]
    lassign [pinXY $d $refA $pinA] s1 p1 x1 y1
    lassign [pinXY $d $refB $pinB] s2 p2 x2 y2
    if {$s1 ne $s2 || $p1 ne $p2} { error "$refA.$pinA and $refB.$pinB are on different pages: use net labels" }
    lassign [findPage $d $s1 $p1] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    # candidate routes: straight, both L shapes, and Z shapes through a free middle line
    set cands {}
    if {$x1 == $x2 || $y1 == $y2} { lappend cands [list $x1 $y1 $x2 $y2] }
    set hf [list $x1 $y1 $x2 $y1 $x2 $y2]; set vf [list $x1 $y1 $x1 $y2 $x2 $y2]
    if {$via eq "vertical_first"} { lappend cands $vf $hf } else { lappend cands $hf $vf }
    foreach k {0.5 0.3 0.7 0.2 0.8} {
        set mx [expr {round(($x1 + ($x2 - $x1) * $k) * 10) / 10.0}]
        set my [expr {round(($y1 + ($y2 - $y1) * $k) * 10) / 10.0}]
        lappend cands [list $x1 $y1 $mx $y1 $mx $y2 $x2 $y2] [list $x1 $y1 $x1 $my $x2 $my $x2 $y2]
    }
    set allowed [list "$refA.$pinA" "$refB.$pinB"]
    foreach h [pageHotspots $pg] {
        lassign $h name hx hy
        if {abs($hx/double($upi) - $x1) < 1e-6 && abs($hy/double($upi) - $y1) < 1e-6} { lappend allowed $name }
        if {abs($hx/double($upi) - $x2) < 1e-6 && abs($hy/double($upi) - $y2) < 1e-6} { lappend allowed $name }
    }
    set why {}
    foreach pts $cands {
        set du {}; set ok 1
        foreach {x y} $pts { lappend du [expr {int(round($x * $upi))}] [expr {int(round($y * $upi))}] }
        # drop zero-length segments
        set clean [lrange $du 0 1]
        foreach {x y} [lrange $du 2 end] { if {[list $x $y] ne [lrange $clean end-1 end]} { lappend clean $x $y } }
        set t [routeTouches $pg $clean $allowed]
        if {[llength $t] == 0} {
            set inch {}; foreach v $clean { lappend inch [expr {$v / double($upi)}] }
            return [addWire $path $inch $s1 $p1 $allowed 1]
        }
        lappend why [join $t {; }]
    }
    error "no clean L/Z route between $refA.$pinA and $refB.$pinB (each would also connect: [lindex $why 0]). Use capture_add_wire with your own points, or net labels."
}
proc ::orcadMcp::api::addPower {path name symbol x y rot schName pageName} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    checkInPage $pg $x $y
    set l [openLib capsym]
    set sym [DboLib_GetGlobalSymbol $l [DboTclHelper_sMakeCString $symbol] $st]
    if {$sym eq "NULL"} { error "no power symbol '$symbol' in capsym.olb (VCC, VCC_ARROW, VCC_BAR, VCC_CIRCLE, GND, GND_POWER, GND_SIGNAL, GND_EARTH ...)" }
    set px [expr {int(round($x * $upi))}]; set py [expr {int(round($y * $upi))}]
    set g [$pg NewGlobal $st [DboTclHelper_sMakeCString $name] $sym [DboTclHelper_sMakeCPoint $px $py] [expr {int($rot / 90) % 4}]]
    if {$g eq "NULL"} { error "NewGlobal failed" }
    # x,y is where the symbol must connect: its hotspot sits away from its origin, so place it again shifted by that.
    set h [$g GetOffsetHotSpot $st]
    set dx [expr {$px - [DboTclHelper_sGetCPointX $h]}]; set dy [expr {$py - [DboTclHelper_sGetCPointY $h]}]
    if {$dx != 0 || $dy != 0} {
        $pg DeleteGlobal $g
        set g [$pg NewGlobal $st [DboTclHelper_sMakeCString $name] $sym [DboTclHelper_sMakeCPoint [expr {$px + $dx}] [expr {$py + $dy}]] [expr {int($rot / 90) % 4}]]
        if {$g eq "NULL"} { error "NewGlobal failed" }
    }
    savePage $d $sch $pg
    set h [$g GetOffsetHotSpot $st]
    jo net [js $name] symbol [js $symbol] schematic [js $sch] page [js $pn] \
        connects_at [ja [list [jnum [expr {double([DboTclHelper_sGetCPointX $h]) / $upi}]] [jnum [expr {double([DboTclHelper_sGetCPointY $h]) / $upi}]]]] saved false
}
proc ::orcadMcp::api::addNetLabel {path name x y schName pageName} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    set px [expr {int(round($x * $upi))}]; set py [expr {int(round($y * $upi))}]
    set hit ""
    set it [$pg NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w ne "NULL"} {
        set a [$w GetStartPoint $st]; set b [$w GetEndPoint $st]
        set ax [DboTclHelper_sGetCPointX $a]; set ay [DboTclHelper_sGetCPointY $a]
        set bx [DboTclHelper_sGetCPointX $b]; set by [DboTclHelper_sGetCPointY $b]
        if {($ax == $bx && $px == $ax && $py >= min($ay,$by) && $py <= max($ay,$by)) ||
            ($ay == $by && $py == $ay && $px >= min($ax,$bx) && $px <= max($ax,$bx))} { set hit $w; break }
        set w [$it NextWire $st]
    }
    delete_DboPageWiresIter $it
    if {$hit eq ""} { error "no wire passes through ($x, $y) on $sch/$pn" }
    set a [$hit NewAlias $st [DboTclHelper_sMakeCString $name] [DboTclHelper_sMakeCPoint $px [expr {$py - 5}]] [DboTclHelper_sMakeLOGFONT] 0 48]
    if {$a eq "NULL"} { error "NewAlias failed" }
    savePage $d $sch $pg
    jo net [js $name] schematic [js $sch] page [js $pn] saved false
}
proc ::orcadMcp::api::deletePart {path ref} {
    set st [DboState]
    set d [design $path]
    set n 0
    forPages $d sch pg pn {
        set del {}
        forInsts $pg inst { if {[instRef $inst] eq $ref} { lappend del $inst } }
        foreach inst $del { $pg DeletePartInst $inst; incr n }
        if {[llength $del]} { savePage $d $sch $pg }
    }
    if {$n == 0} { error "no part with reference $ref" }
    jo ref [js $ref] deleted $n saved false
}

# Give every part occurrence a unique reference: occurrences of one instance in a schematic used several times
# share the instance's reference (pstswp: "Duplicate Reference Designator"); unannotated ones end in '?'.
# Single-section parts only (R12, C3): multi-section packages (U2A/U2B) are left alone and reported.
proc ::orcadMcp::api::annotate {path dryRun {refresh 1}} {
    set st [DboState]
    set d [design $path]
    set refreshed ""
    if {$refresh && !$dryRun} { set refreshed [refreshOccurrences $path] }
    set occs {}
    foreach o [occList [$d GetRootOccurrence $st]] {
        set v [occProp $o Value]
        if {[string match -nocase *.SCH $v]} continue
        set pn [cstr]; $o GetPathName $pn
        lappend occs [list $o [occRef $o] [str $pn]]
    }
    set used [dict create]
    set seen [dict create]
    foreach x $occs { dict set used [lindex $x 1] 1 }
    set changes {}; set skipped {}
    foreach x $occs {
        lassign $x o ref p
        set dup [dict exists $seen $ref]
        dict set seen $ref 1
        if {!$dup && [string first ? $ref] < 0} continue
        if {![regexp {^([A-Za-z_]+)(\d*)\??$} $ref -> pre num]} { lappend skipped [jo path [js $p] ref [js $ref]]; continue }
        set n 1
        while {[dict exists $used $pre$n]} { incr n }
        set new $pre$n
        dict set used $new 1
        if {!$dryRun} { $o SetReference [DboTclHelper_sMakeCString $new] }
        lappend changes [jo path [js $p] old [js $ref] new [js $new]]
    }
    if {!$dryRun && [llength $changes]} { catch {$d MarkModified [$d GetRootOccurrence $st]} }
    if {$refreshed eq ""} { set refreshed null }
    jo changes [ja $changes] skipped_multi_section [ja $skipped] applied [jbool [expr {!$dryRun}]] occurrences $refreshed saved false
}

# ---- route checks: in Capture a wire connects every pin hotspot and wire end lying on it (crossings do not)
proc ::orcadMcp::api::pageBounds {pg} {
    # page width/height are in mils; coordinates are in doc units (100 per inch)
    list [expr {double([$pg GetPageWidth]) / 1000.0}] [expr {double([$pg GetPageHeight]) / 1000.0}]
}
proc ::orcadMcp::api::checkInPage {pg x y} {
    lassign [pageBounds $pg] w h
    if {$x < 0 || $y < 0 || $x > $w || $y > $h} { error "($x, $y) is outside the page (0..$w x 0..$h in)" }
}
proc ::orcadMcp::api::pageHotspots {pg} {
    set st [DboState]
    set upi [$pg GetDocUnitsPerInch]
    set out {}
    forInsts $pg inst {
        set r [instRef $inst]
        set it [$inst NewPinsIter $st]
        set p [$it NextPin $st]
        while {$p ne "NULL"} {
            set a [cstr]; $p GetPinNumber $a
            set h [$p GetOffsetHotSpot $st]
            lappend out [list "$r.[str $a]" [DboTclHelper_sGetCPointX $h] [DboTclHelper_sGetCPointY $h]]
            set p [$it NextPin $st]
        }
        delete_DboPartInstPinsIter $it
    }
    set it [$pg NewGlobalsIter $st]
    set g [$it NextGlobal $st]
    while {$g ne "NULL"} {
        set c [cstr]; $g GetName $c; set h [$g GetOffsetHotSpot $st]
        lappend out [list "power:[str $c]" [DboTclHelper_sGetCPointX $h] [DboTclHelper_sGetCPointY $h]]
        set g [$it NextGlobal $st]
    }
    delete_DboPageGlobalsIter $it
    return $out
}
proc ::orcadMcp::api::pageWires {pg} {
    set st [DboState]
    set out {}
    set it [$pg NewWiresIter $st]
    set w [$it NextWire $st]
    while {$w ne "NULL"} {
        set a [$w GetStartPoint $st]; set b [$w GetEndPoint $st]
        lappend out [list [DboTclHelper_sGetCPointX $a] [DboTclHelper_sGetCPointY $a] [DboTclHelper_sGetCPointX $b] [DboTclHelper_sGetCPointY $b]]
        set w [$it NextWire $st]
    }
    delete_DboPageWiresIter $it
    return $out
}
# What the pins of a just-placed instance land on: existing wires, or other pins / power symbols.
proc ::orcadMcp::api::placedTouches {pg inst} {
    set st [DboState]
    set upi [$pg GetDocUnitsPerInch]
    set r [instRef $inst]
    set own {}
    set it [$inst NewPinsIter $st]
    set p [$it NextPin $st]
    while {$p ne "NULL"} {
        set a [cstr]; $p GetPinNumber $a
        set h [$p GetOffsetHotSpot $st]
        lappend own [list "$r.[str $a]" [DboTclHelper_sGetCPointX $h] [DboTclHelper_sGetCPointY $h]]
        set p [$it NextPin $st]
    }
    delete_DboPartInstPinsIter $it
    set others {}
    foreach h [pageHotspots $pg] { if {[lsearch -exact $own $h] < 0} { lappend others $h } }
    set ws [pageWires $pg]
    set out {}
    foreach o $own {
        lassign $o name px py
        foreach h $others {
            lassign $h hn hx hy
            if {$hx == $px && $hy == $py} { lappend out "$hn (at $name)" }
        }
        foreach w $ws {
            lassign $w a b c e
            if {[onSeg $px $py $a $b $c $e]} { lappend out "a wire at [expr {$px/$upi}],[expr {$py/$upi}] (at $name)" }
        }
    }
    lsort -unique $out
}
proc ::orcadMcp::api::onSeg {px py x1 y1 x2 y2} {
    expr {($x1 == $x2 && $px == $x1 && $py >= min($y1,$y2) && $py <= max($y1,$y2)) ||
          ($y1 == $y2 && $py == $y1 && $px >= min($x1,$x2) && $px <= max($x1,$x2))}
}
# What a route (doc-unit points) would connect besides the allowed endpoints: pins/power on it, wire ends on it,
# and its own ends/corners landing on existing wires.
proc ::orcadMcp::api::routeTouches {pg pts allowed} {
    set upi [$pg GetDocUnitsPerInch]
    set hs [pageHotspots $pg]
    set ws [pageWires $pg]
    set first [lrange $pts 0 1]; set last [lrange $pts end-1 end]
    set touches {}
    for {set i 0} {$i + 3 < [llength $pts]} {incr i 2} {
        lassign [lrange $pts $i [expr {$i+3}]] x1 y1 x2 y2
        foreach h $hs {
            lassign $h name hx hy
            if {[lsearch -exact $allowed $name] >= 0} continue
            if {[onSeg $hx $hy $x1 $y1 $x2 $y2]} { lappend touches "$name at [expr {$hx/$upi}],[expr {$hy/$upi}]" }
        }
        foreach w $ws {
            lassign $w a b c e
            foreach {ex ey} [list $a $b $c $e] {
                if {[onSeg $ex $ey $x1 $y1 $x2 $y2] && !([list $ex $ey] eq $first || [list $ex $ey] eq $last)} {
                    lappend touches "wire end at [expr {$ex/$upi}],[expr {$ey/$upi}]"
                }
            }
            foreach {px py} [list $x1 $y1 $x2 $y2] {
                if {[onSeg $px $py $a $b $c $e]} { lappend touches "existing wire at [expr {$px/$upi}],[expr {$py/$upi}]" }
            }
        }
    }
    lsort -unique $touches
}

proc ::orcadMcp::api::modifiedState {} {
    set d [GetActivePMDesign]
    if {$d eq "NULL" || $d eq ""} { return [jo active false modified false] }
    set m 0
    catch { set m [$d IsModified] }
    jo active true modified [jbool $m] name [js [getName $d]]
}

# Build hierarchy occurrences for instances added since the design was loaded, without reloading Capture.
# ExpandOccurrences rebuilds a block's occurrences from its schematic, which resets the references, sections and
# occurrence-level properties of every later use of that schematic (halfadd_B: U1C became U1B); so everything is
# recorded per occurrence (path + part instance id) first and put back afterwards.
# Occurrences keyed by the path of their block plus their part instance id: path names contain references
# (halfadd_B/R1), which are what the expansion resets, so they cannot serve as keys.
proc ::orcadMcp::api::occKeyed {occ parent} {
    set st [DboState]
    set out {}
    if {$occ eq "NULL" || $occ eq ""} { return {} }
    set it [$occ NewChildrenIter $st $::IterDefs_INSTS]
    set c [$it NextOccurrence $st]
    while {$c ne "NULL"} {
        set c [DboOccurrenceToDboInstOccurrence $c]
        set id ""; catch { set id [$c GetPartInstId $st] }
        set pn [cstr]; $c GetPathName $pn
        if {[$c IsPrimitive $st]} {
            lappend out "$parent|$id" $c
        } else {
            lappend out "[str $pn]|block" $c
            lappend out {*}[occKeyed $c [str $pn]]
        }
        set c [$it NextOccurrence $st]
    }
    delete_DboOccurrenceChildrenIter $it
    return $out
}
proc ::orcadMcp::api::refreshOccurrences {path} {
    set st [DboState]
    set d [design $path]
    set root [$d GetRootOccurrence $st]
    set skip {Name Reference {Part Reference} Designator Graphic {Location X-Coordinate} {Location Y-Coordinate}
              {Source Library} {Source Part} {Source Package} Primitive {Power Pins Visible} Implementation
              {Implementation Path} {Implementation Type} ID}
    set before [dict create]
    foreach {k o} [occKeyed $root ""] {
        set des [cstr]; catch { $o GetDesignator $des }
        dict set before $k [list [occPkgRef $o] [str $des] [effProps $o]]
    }
    set it [$root NewChildrenIter $st $::IterDefs_INSTS]
    set c [$it NextOccurrence $st]
    set blocks {}
    while {$c ne "NULL"} {
        set io [DboOccurrenceToDboInstOccurrence $c]
        if {![$io IsPrimitive $st]} { lappend blocks $io }
        set c [$it NextOccurrence $st]
    }
    delete_DboOccurrenceChildrenIter $it
    foreach io $blocks { $io ExpandOccurrences 1 }
    set restored 0; set new {}
    foreach {k o} [occKeyed $root ""] {
        if {![dict exists $before $k]} { set pn [cstr]; $o GetPathName $pn; lappend new [js [str $pn]]; continue }
        lassign [dict get $before $k] pref des props
        set fix 0
        if {[occPkgRef $o] ne $pref} { $o SetReference [DboTclHelper_sMakeCString $pref]; set fix 1 }
        set cd [cstr]; catch { $o GetDesignator $cd }
        if {$des ne "" && [str $cd] ne $des} { $o SetDesignator [DboTclHelper_sMakeCString $des]; set fix 1 }
        set now [effProps $o]
        foreach {n v} $props {
            if {$n in $skip} continue
            set i [lsearch -exact $now $n]
            if {$i >= 0 && $i % 2 == 0 && [lindex $now [expr {$i+1}]] eq $v} continue
            $o SetEffectivePropStringValue [DboTclHelper_sMakeCString $n] [DboTclHelper_sMakeCString $v]
            set fix 1
        }
        incr restored $fix
    }
    catch {$d MarkModified}
    jo blocks [llength $blocks] restored $restored new_occurrences [ja $new]
}


# ---------- new designs and library parts ----------
# A design with ONE schematic and ONE page. Drawing tools on several pages of one schematic produced
# designs whose netlist (pstswp) kept only one page's nets (SPCODD-228 / SPCODD-53), so one big page is the
# supported layout. Pages made with DboSchematic::NewPage are 0 x 0 until SetPageWidth/Height (mils).
proc ::orcadMcp::api::newDesign {path widthIn heightIn} {
    set st [DboState]
    set path [file normalize $path]
    if {[file exists $path]} { error "$path exists: open it with design=<path>, or choose a new name" }
    file mkdir [file dirname $path]
    dropStaleDesign $path
    set s $::DboSession_s_pDboSession
    set d [DboSession_CreateDesign $s [DboTclHelper_sMakeCString $path] $st]
    if {$d eq "NULL" || [$st OK] != 1} { error "CreateDesign failed for $path" }
    set sch [$d NewSchematic [DboTclHelper_sMakeCString SCHEMATIC1] $st]
    if {$sch eq "NULL" || [$st OK] != 1} { error "NewSchematic failed" }
    set pg [$sch NewPage $st [DboTclHelper_sMakeCString PAGE1]]
    if {$pg eq "NULL" || [$st OK] != 1} { error "NewPage failed" }
    $pg SetPageWidth [expr {int(round($widthIn * 1000))}]
    $pg SetPageHeight [expr {int(round($heightIn * 1000))}]
    DboSchematic_SavePage $sch $pg
    $d SetRoot $sch
    $d SaveSchematic $sch
    set s2 [DboSession_SaveDesign $s $d]
    if {[$s2 OK] != 1} { error "SaveDesign failed for $path" }
    jo design [js $path] schematic [js SCHEMATIC1] page [js PAGE1] width_in [jnum $widthIn] height_in [jnum $heightIn]
}

# A single-section part: a box with pinsL down the left and pinsR down the right edge (0.1 in pitch), every pin
# passive, PCB Footprint on the package. Pins are lists of {number name}. Follows Cadence's own Dbo recipe
# (capPSpiceModelApp ... MdlANDSymbolCreate.tcl) without its "exit" on failure, which would quit Capture.
proc ::orcadMcp::api::createPart {lib name ref footprint pinsL pinsR bodyW} {
    set st [DboState]
    set s $::DboSession_s_pDboSession
    set path [file normalize $lib]
    if {[file extension $path] eq ""} { append path .olb }
    set cpath [DboTclHelper_sMakeCString $path]
    set l [DboSession_GetOpenLib $s $cpath $st]
    set wasOpen [expr {$l ne "NULL"}]
    if {!$wasOpen} {
        if {[file exists $path]} { set l [DboSession_GetLib $s $cpath $st] } else { file mkdir [file dirname $path]; set l [DboSession_CreateLib $s $cpath $st] }
    }
    if {$l eq "NULL" || [$st OK] != 1} { error "could not open or create library $path" }
    if {[string first . $footprint] >= 0} {
        if {!$wasOpen} { DboSession_RemoveLib $s $l }
        error "footprint '$footprint' contains '.', which the PCB Editor netlist refuses (ORCAP-36071); use e.g. [string map {. P} $footprint]"
    }
    if {[$l PackageExists [DboTclHelper_sMakeCString $name] $st]} { error "package '$name' already exists in $path" }
    set seen {}
    foreach p [concat $pinsL $pinsR] {
        set n [lindex $p 0]
        if {$n eq "" || [llength $p] < 2} { error "pin '$p': give {number name}" }
        if {[lsearch -exact $seen $n] >= 0} { error "pin number $n used twice" }
        lappend seen $n
    }
    set pkg [$l NewPackage [DboTclHelper_sMakeCString $name] $st]
    if {$pkg eq "NULL" || [$st OK] != 1} { error "NewPackage failed" }
    $pkg SetReferenceTemplate [DboTclHelper_sMakeCString $ref]
    $pkg SetPCBLib [DboTclHelper_sMakeCString ""]
    $pkg SetPCBFootprint [DboTclHelper_sMakeCString $footprint]
    set cell [$l NewCell [DboTclHelper_sMakeCString $name] $st]
    set sym [$l NewPart [DboTclHelper_sMakeCString "$name.Normal"] $st]
    if {$cell eq "NULL" || $sym eq "NULL"} { error "NewCell/NewPart failed" }
    $cell AddPart $sym
    set n [expr {max([llength $pinsL], [llength $pinsR])}]
    set h [expr {($n + 1) * 10}]
    $sym SetBoundingBox [DboTclHelper_sMakeCRect 0 0 $bodyW $h]
    $sym SetReference [DboTclHelper_sMakeCString $ref]
    $sym SetCellPtr $cell
    $sym SetPackagePtr $pkg
    $sym SetColor 48
    $sym SetPinNumbersAreVisible 1
    $sym SetPinNamesAreVisible 1
    $sym SetPinNamesAreRotated 1
    $sym SetPartValue [DboTclHelper_sMakeCString $name]
    set f [DboTclHelper_sMakeLOGFONT {Arial} -10 0 0 0 400 0 0 0 0 7 0 1 16]
    foreach {pn px py} [list {Part Reference} 0 -12 Value 0 [expr {$h + 2}]] {
        set dp [$sym NewDisplayProp $st [DboTclHelper_sMakeCString $pn] [DboTclHelper_sMakeCPoint $px $py] 0 $f 48]
        $dp SetDisplayType 1
    }
    foreach {a b c e} [list 0 0 $bodyW 0  $bodyW 0 $bodyW $h  $bodyW $h 0 $h  0 $h 0 0] {
        $sym NewLine $st [DboTclHelper_sMakeCPoint $a $b] [DboTclHelper_sMakeCPoint $c $e] 0 0
    }
    set pos 0
    set nums {}
    foreach side {L R} pins [list $pinsL $pinsR] {
        set i 1
        foreach p $pins {
            lassign $p num pname
            set y [expr {$i * 10}]
            if {$side eq "L"} { set x0 0; set x1 -10 } else { set x0 $bodyW; set x1 [expr {$bodyW + 10}] }
            # type 4 = passive: power/output pin types left some wired pins out of the pstswp netlist in testing
            set pin [$sym NewSymbolPinScalar $st [DboTclHelper_sMakeCString $pname] 4 [DboTclHelper_sMakeCPoint $x0 $y] [DboTclHelper_sMakeCPoint $x1 $y] 1 $pos]
            if {$pin eq "NULL" || [$st OK] != 1} { error "pin $num failed" }
            $pin SetIsLong 0
            $pin SetIsNumberVisible 1
            $pin SetIsGlobal 0
            lappend nums $num $pos
            incr pos; incr i
        }
    }
    set dev [$pkg NewDevice [DboTclHelper_sMakeCString ""] 0 $cell $st]
    if {$dev eq "NULL" || [$st OK] != 1} { error "NewDevice failed" }
    foreach {num p} $nums { $dev NewPinNumber [DboTclHelper_sMakeCString $num] [DboTclHelper_sMakeInt $p] }
    set s1 [$l SavePackageAll $pkg]
    if {[$s1 OK] != 1} { error "SavePackageAll failed" }
    set s2 [DboSession_SaveLib $s $l]
    if {[$s2 OK] != 1} { error "SaveLib failed for $path" }
    if {!$wasOpen} { DboSession_RemoveLib $s $l }
    jo library [js $path] part [js $name] reference [js $ref] footprint [js $footprint] pins $pos
}

# Number of pages in each schematic of a design ({name count ...}), for the multi-page warning.
proc ::orcadMcp::api::pageCounts {path} {
    set d [design $path]
    array set c {}
    forPages $d sch pg pgName { if {[info exists c($sch)]} { incr c($sch) } else { set c($sch) 1 } }
    set o {}
    foreach s [array names c] { lappend o [js $s] $c($s) }
    set parts {}
    foreach {k v} $o { lappend parts "$k: $v" }
    return "\{[join $parts {, }]\}"
}

# Vendor symbols (Ultra Librarian) can name pins with a leading apostrophe ('+IN, '-IN) so Capture keeps the
# sign; pstswp then fails (SPCODD-434 "Offset must be an integer number", SPCODD-409). Strip it in every part.
proc ::orcadMcp::api::cleanPinNames {lib} {
    set st [DboState]
    set s $::DboSession_s_pDboSession
    set path [libPath $lib]
    set wasOpen [expr {[DboSession_GetOpenLib $s [DboTclHelper_sMakeCString $path] $st] ne "NULL"}]
    set l [openLib $lib]
    set changed {}
    set pkgs {}
    set names {}
    set it [$l NewPartsIter $st]
    set o [$it Next $st]
    while {$o ne "NULL"} { set c [cstr]; $o GetName $c; lappend names [str $c]; set o [$it Next $st] }
    foreach partName $names {
        set lp [$l GetPart [DboTclHelper_sMakeCString $partName] $st]
        if {$lp eq "NULL"} continue
        set qi [$lp NewPinsIter $st]
        set p [$qi NextPin $st]
        while {$p ne "NULL"} {
            set c [cstr]; $p GetPinName $c; set nm [str $c]
            if {[string index $nm 0] eq "'"} {
                set new [string range $nm 1 end]
                $p SetPinName [DboTclHelper_sMakeCString $new]
                lappend changed "$partName: $nm -> $new"
                lappend pkgs [lindex [split $partName .] 0]
            }
            set p [$qi NextPin $st]
        }
    }
    foreach pn [lsort -unique $pkgs] {
        set pkg [$l GetPackage [DboTclHelper_sMakeCString $pn] $st]
        if {$pkg ne "NULL"} { $l SavePackageAll $pkg }
    }
    if {[llength $changed]} { DboSession_SaveLib $s $l }
    if {!$wasOpen} { DboSession_RemoveLib $s $l }
    jo library [js $path] renamed [jsa $changed]
}
