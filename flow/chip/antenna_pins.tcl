# SPDX-License-Identifier: Apache-2.0
# Antenna report of a routed chip and the pins that violate, as input for eco_diodes.py.
#   ODB=<odb> REPORT=<rpt> PINS=<txt> openroad -exit antenna_pins.tcl
read_db $::env(ODB)
check_antennas -report_file $::env(REPORT)

set fh [open $::env(REPORT)]
while { [gets $fh line] >= 0 } {
    if { [regexp {^\s+Pin:\s+(\S+)/(\S+) \(} $line -> inst pin] } {
        set current [list $inst $pin]
    } elseif { [string match *VIOLATED* $line] } {
        set violating($current) 1
    }
}
close $fh

set block [ord::get_db_block]
set out [open $::env(PINS) w]
foreach key [array names violating] {
    lassign $key name pin
    set inst [$block findInst $name]
    if { $inst eq "NULL" } { puts "\[WARNING\] instance $name not found"; continue }
    set term [$inst findITerm $pin]
    set box [$term getBBox]
    puts $out "$name $pin [[$inst getMaster] getName] [expr {[$box xMin] / 1000.0}] [expr {[$box yMin] / 1000.0}] [[$term getNet] getName]"
}
close $out
puts "\[INFO\] [array size violating] violating pins"
