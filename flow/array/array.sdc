# SPDX-License-Identifier: Apache-2.0
source $::env(SCRIPTS_DIR)/base.sdc

# The array is a block inside the accelerator: its neighbours hang on the same
# clock tree. Port delays are therefore relative to the clock pin of a register
# in the array and not to the root of the tree.
set ref ""
foreach pin [all_registers -clock_pins] {
    if { ![string match "*u_tile*" [get_full_name $pin]] } { set ref $pin; break }
}
if { $ref == "" } { error "no reference register found" }
puts "\[INFO\] port delays refer to [get_full_name $ref]"
set clk [get_clocks $clock_port]
unset_input_delay -clock $clk $all_inputs_wo_clk
unset_output_delay -clock $clk [all_outputs]
set_input_delay $input_delay_value -clock $clk -reference_pin $ref $all_inputs_wo_clk
set_output_delay $output_delay_value -clock $clk -reference_pin $ref [all_outputs]

# Reset only clears the control bits that travel through the array, and nothing
# enters the array for two cycles after its release (checked in exec_unit).
set_multicycle_path 2 -setup -from [get_ports rst_ni]
set_multicycle_path 1 -hold -from [get_ports rst_ni]
