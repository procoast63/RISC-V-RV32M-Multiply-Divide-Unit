# vivado_synth.tcl -- out-of-context synthesis + implementation on Artix-7
# Usage (Vivado Tcl shell, from the repo root):
#   vivado -mode batch -source scripts/vivado_synth.tcl
# Reports land in results/vivado_*.txt
set part xc7a100tcsg324-1
read_verilog rtl/rv32m_mdu.v
synth_design -top rv32m_mdu -part $part -mode out_of_context
create_clock -name clk -period 10.000 [get_ports clk]
opt_design
place_design
route_design
report_utilization     -file results/vivado_utilization.txt
report_timing_summary  -file results/vivado_timing.txt
puts "Done: see results/vivado_utilization.txt and results/vivado_timing.txt"
