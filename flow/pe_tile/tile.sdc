# SPDX-License-Identifier: Apache-2.0
source $::env(SCRIPTS_DIR)/base.sdc

# The precision, sign and dataflow registers in the PEs only change while the
# array is empty and are not used for at least three cycles after a change
# (checked by an assertion in exec_unit). Two cycles are claimed here.
set cfg_cells [get_fanout -flat -endpoints_only -only_cells -from [get_ports cfg_*]]
puts "\[INFO\] multicycle path from [llength $cfg_cells] configuration registers"
set_multicycle_path 2 -setup -from $cfg_cells
set_multicycle_path 1 -hold -from $cfg_cells
