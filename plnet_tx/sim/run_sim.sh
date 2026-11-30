#!/usr/bin/env bash
# run_sim.sh -- offline self-check for the plnet_tx core.
#
# Generates a test JPEG, compiles and runs the iverilog testbench, then validates
# the GMII capture against the real WJP1 reference model. Exit 0 on PASS.
#
#   bash run_sim.sh [workdir]
# Defaults to the sim/ directory. Requires: iverilog, python3 (Pillow).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
WORKDIR="${1:-.}"

echo "== generating test frame =="
python3 gen_test_jpeg.py "$WORKDIR"

echo "== compiling testbench =="
iverilog -g2012 -o "$WORKDIR/tb_plnet_tx.out" \
    -I ../rtl \
    ../rtl/plnet_crc32.v \
    ../rtl/plnet_sync_fifo.v \
    ../rtl/plnet_mdio_master.v \
    ../rtl/plnet_frame_frag.v \
    ../rtl/plnet_mac_tx.v \
    ../rtl/plnet_reg_bank.v \
    ../rtl/plnet_tx_core.v \
    tb_plnet_tx.v

echo "== running simulation =="
(cd "$WORKDIR" && vvp tb_plnet_tx.out)

echo "== validating against WJP1 reference model =="
python3 plnet_ref_check.py \
    --capture "$WORKDIR/gmii_capture.hex" \
    --input "$WORKDIR/test_frame.hex" \
    --config "$WORKDIR/test_config.json"

echo "PASS"
