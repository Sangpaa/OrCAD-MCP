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
    set d [DboSession_GetDesignAndSchematics $::DboSession_s_pDboSession [DboTclHelper_sMakeCString $path] $st]
    if {$d eq "NULL" || $d eq ""} { error "could not open design $path" }
    return $d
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
            width [$pg GetPageWidth] height [$pg GetPageHeight] units_per_inch [jnum [$pg GetDocUnitsPerInch]]]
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
proc ::orcadMcp::api::placePart {path lib part ref x y rot mirror unit schName pageName props} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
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
    savePage $d $sch $pg
    set c [cstr]; $inst GetName $c
    jo ref [js [instRef $inst]] instance [js [str $c]] schematic [js $sch] page [js $pn] pins [pinInfo $inst $upi] saved false
}
proc ::orcadMcp::api::addWire {path coords schName pageName} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
    if {[llength $coords] < 4 || [llength $coords] % 2} { error "points must be x1 y1 x2 y2 ... (inches)" }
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
    if {$s1 ne $s2 || $p1 ne $p2} { error "$refA.$pinA and $refB.$pinB are on different pages: use net labels / off-page connectors" }
    if {$x1 == $x2 || $y1 == $y2} {
        set pts [list $x1 $y1 $x2 $y2]
    } elseif {$via eq "vertical_first"} {
        set pts [list $x1 $y1 $x1 $y2 $x2 $y2]
    } else {
        set pts [list $x1 $y1 $x2 $y1 $x2 $y2]
    }
    addWire $path $pts $s1 $p1
}
proc ::orcadMcp::api::addPower {path name symbol x y rot schName pageName} {
    set st [DboState]
    set d [design $path]
    lassign [findPage $d $schName $pageName] sch pn pg
    set upi [$pg GetDocUnitsPerInch]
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
proc ::orcadMcp::api::annotate {path dryRun} {
    set st [DboState]
    set d [design $path]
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
    jo changes [ja $changes] skipped_multi_section [ja $skipped] applied [jbool [expr {!$dryRun}]] saved false
}
