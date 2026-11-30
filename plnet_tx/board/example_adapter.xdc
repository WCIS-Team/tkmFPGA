# example_adapter.xdc -- Layer 2 board adapter TIMING/PIN TEMPLATE.
#
# Copy into your board's Vivado project, then replace every `SPOT` value with
# the real pin/IO standard/clock from that board's schematic. These numbers are
# EXAMPLES, not measured board data. The OOC core timing gate lives in
# ../scripts/synth_plnet.tcl and is independent of this file.
#
# SPOT 1: board clock -> PLL -> 125 MHz net_clk (8.000 ns). If RGMII, the same
#         PLL must also produce 250 MHz (4.000 ns) for the serdes. Set the real
#         input period from your board's oscillator, not this example.
create_clock -name board_clk -period 10.000 [get_ports board_clk]  ;# SPOT 1: 100 MHz example
create_clock -name net_clk   -period  8.000 [get_nets net_clk]     ;# SPOT 1: 125 MHz core

# SPOT 2: pin locations and IO standards. Bank VCCO must match the PHY interface
# level. KNOWN TRAP: FMQL30TAI Bank13 VCCO is unverified; at 3.3 V that bank only
# does ~100 M -- 1G needs 1.8/2.5 V. Confirm VCCO before committing pins.
# set_property PACKAGE_PIN <pin> [get_ports gmii_txd[0]]   ;# SPOT 2
# set_property IOSTANDARD  LVCMOS18 [get_ports gmii_txd[*]] ;# SPOT 2 (1G example)

# SPOT 3: GMII/RGMII TX output delays. If using RGMII, these are the measured
# values from the 方案C feasibility study on xc7z030 (setup +0.326 / hold +0.351);
# re-measure on your own board. For pure GMII set delays from PHY datasheet.
# set_output_delay -clock net_clk -max 0.326 [get_ports {rgmii_txd[*]}]  ;# SPOT 3
# set_output_delay -clock net_clk -min 0.351 [get_ports {rgmii_txd[*]}]  ;# SPOT 3
set_output_delay -clock net_clk -max 1.000 [get_ports {gmii_txd[*]}]     ;# SPOT 3 example
set_output_delay -clock net_clk -min 0.000 [get_ports {gmii_txd[*]}]     ;# SPOT 3 example

# SPOT 4: MDIO is bidirectional -- top-level tri-state buffer, not an FPGA
# internal net. Pin belongs to the same bank as the PHY MDIO.
# set_property PACKAGE_PIN <pin> [get_ports mdio_pad]  ;# SPOT 4

# False paths: asynchronous board reset is already synchronised in
# example_adapter.v; no need to constrain it as a timing path.
set_false_path -from [get_ports board_rst_n]
