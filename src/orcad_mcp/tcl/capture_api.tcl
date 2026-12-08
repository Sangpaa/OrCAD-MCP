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
            uplevel 1 $body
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
        uplevel 1 $body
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
    forPages $d sch pg pgName {
        forInsts $pg inst {
            if {[instRef $inst] eq $ref} {
                set s [$inst SetEffectivePropStringValue [DboTclHelper_sMakeCString $name] [DboTclHelper_sMakeCString $value]]
                incr n
            }
        }
    }
    if {$n == 0} { error "no part with reference $ref" }
    catch {$d MarkModified}
    jo ref [js $ref] property [js $name] value [js $value] instances_changed $n saved false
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
