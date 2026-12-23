# SPDX-License-Identifier: Apache-2.0
# Writes placement and connectivity for scripts/render_floorplan.py:
#   ODB=<file.odb> OUT=<file.txt> openroad -exit flow/chip/dump_place.tcl
# Line: name master x0 y0 x1 y1 (um), then the signal nets, the driven one marked with ">".
read_db $::env(ODB)
set block [ord::get_db_block]
set dbu [$block getDbUnitsPerMicron]
set f [open $::env(OUT) w]
set box [$block getDieArea]
puts $f "DIE [expr {[$box xMax] / double($dbu)}] [expr {[$box yMax] / double($dbu)}]"
foreach inst [$block getInsts] {
  set master [[$inst getMaster] getName]
  if {[regexp {tapvpwrvgnd|decap|fill|diode} $master]} { continue }
  set b [$inst getBBox]
  set line "[$inst getName] $master"
  foreach v [list [$b xMin] [$b yMin] [$b xMax] [$b yMax]] { append line " [expr {$v / double($dbu)}]" }
  foreach t [$inst getITerms] {
    set net [$t getNet]
    if {$net eq "NULL" || [[$t getMTerm] getSigType] ne "SIGNAL"} { continue }
    append line " [expr {[$t isOutputSignal] ? {>} : {}}][$net getName]"
  }
  puts $f $line
}
close $f
