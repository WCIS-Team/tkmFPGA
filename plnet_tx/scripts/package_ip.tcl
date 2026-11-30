# package_ip.tcl -- package plnet_tx_core as a drop-in Vivado IP (out-of-context).
#
# Produces:
#   build/ip/plnet_tx_core/        the packaged IP directory (component.xml etc.)
#   build/ip/plnet_tx_core.xcix    the IP archive you copy to another machine
#
# Usage (Vivado batch):
#   vivado -mode batch -source scripts/package_ip.tcl
#
# The core is a plain Verilog module with no vendor primitives, so packaging is
# a file import -- no XCI of its own, no IP integrator wrapper required. The
# AXI4-Lite slave is described by hand in the port properties below rather than
# by an interface definition, which keeps the core usable from both a Block
# Design and plain RTL.
set TOP  plnet_tx_core
set VENDOR  user
set LIBRARY ip

set here   [file dirname [file normalize [info script]]]
set root   [file dirname $here]
set rtl    [file join $root rtl]
set ipdir  [file join $root build ip]
set core   [file join $ipdir $TOP]
file mkdir $core

puts "== packaging $TOP into $core"

# Exclude the optional board-level serdes adapter (OSERDESE2) from the core IP.
set rtl_files [lsearch -inline -not -all [glob [file join $rtl *.v]] *rgmii*]
read_verilog $rtl_files
synth_design -top $TOP -part xc7z030ffg676-2 -mode out_of_context

ipx::package_project -root_dir $core -vendor $VENDOR -library $LIBRARY \
    -taxonomy /UserIP -import_files -set_current true

set c [ipx::current_core]
set_property display_name        "PL Net-Port TX (WJP1)"           $c
set_property description         "Board-agnostic PL network-port transmitter: AXI4-Stream in, WJP1 fragmentation + CRC32, Ethernet MAC/FCS, GMII out, AXI4-Lite config, Clause-22 MDIO." $c
set_property vendor_display_name "WCIS"                            $c
set_property company_url         "https://github.com/WCIS-Team"     $c
set_property supported_families  {zynq Beta}                        $c
set_property version             "1.0"                              $c

# The core uses a single clk and flattened AXI port names (s_axi_*, s_axis_*).
# Only the clock is inferred as a bus interface; the AXI groups stay as plain
# ports so the core works from both a Block Design and hand-written RTL. All
# inference is catch-wrapped because the ipx API spelling varies by Vivado
# version and a failed interface hint must not block packaging.
catch { ipx::infer_bus_interface clk xilinx.com:signal:clock_rtl:1.0 $c }

ipx::create_xgui_files      $c
ipx::update_checksums       $c
# 2018.3's ipx::check_integrity has no -global flag (that option exists in
# newer Vivado); plain check_integrity is portable across versions.
ipx::check_integrity        $c
ipx::save_core              $c

# ---- archive ------------------------------------------------------------
# 2018.3's ipx::archive_core signature is:
#   ipx::archive_core [-encrypt <arg>] [-keyfile <arg>] <name> [<component>]
# i.e. the output name is a POSITIONAL argument, and the core object is an
# optional second positional argument (no -core / -output flags in 2018.3).
set xcix [file join $ipdir "$TOP.xcix"]
ipx::archive_core $xcix $c
puts "== wrote $xcix"
puts "== PASS: packaged"
