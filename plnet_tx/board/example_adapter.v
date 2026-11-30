`timescale 1ns/1ps
// example_adapter.v -- Layer 2 board adapter TEMPLATE (compilable, no vendor IP).
//
// This is the ONLY place that is board-specific. Copy it into your board's
// project and fill in the four marked spots. The Layer-1 core (../rtl/) and
// the PS helper (../ps/) do NOT change.
//
// What this wrapper does:
//   * clock: takes a 125 MHz `net_clk` from a board PLL/MMCM (spot 1). For RGMII,
//     the same PLL must also produce 250 MHz for ../rtl/plnet_rgmii_tx_serdes.v.
//   * reset: async-assert / sync-deassert, with a 2-ff local synchroniser. Each
//     sub-block in the core further syncs its own resets -- never fan out a
//     raw global reset into the datapath (see the feasibility study: a 150 MHz
//     high-fanout reset/CE tree cost -0.140 ns WNS; -directive Explore and an
//     extra register both made it WORSE).
//   * input CDC: if your video source is in another clock domain, insert a
//     dual-clock FIFO or async handshake HERE (spot 2) -- the core is single-
//     clock 125 MHz and deliberately has no CDC logic.
//   * GMII -> PHY: connect gmii_* directly for GMII; for RGMII instantiate
//     plnet_rgmii_tx_serdes.v here (spot 3) and mind the single-side TX delay.
//   * MDIO: mdio_out + mdio_tristate drive an external tri-state buffer at the
//     top level (spot 4); mdio_in comes back from the PHY.
//   * AXI4-Lite: pass s_axi_* straight through to the PS M_AXI_GP / interconnect.
module example_adapter #(
    parameter integer USE_UDP    = 0,       // 0=bare L2 0x88B5, 1=IPv4/UDP
    parameter integer ETH_TYPE   = 16'h88B5,
    parameter integer CHUNK_BYTES= 1400
)(
    // ---- board clocks / reset ------------------------------------------------
    input  wire        net_clk,             // SPOT 1: 125 MHz from board PLL
    input  wire        board_rst_n,         // board-level async reset (active low)
    // ---- AXI4-Lite from PS ---------------------------------------------------
    input  wire [15:0] s_axi_awaddr, input wire s_axi_awvalid, output wire s_axi_awready,
    input  wire [31:0] s_axi_wdata,  input wire s_axi_wvalid,  output wire s_axi_wready,
    output wire        s_axi_bvalid, input  wire s_axi_bready,
    input  wire [15:0] s_axi_araddr, input wire s_axi_arvalid, output wire s_axi_arready,
    output wire [31:0] s_axi_rdata,  output wire s_axi_rvalid, input  wire s_axi_rready,
    // ---- byte stream (assumed already in net_clk domain) ---------------------
    input  wire [7:0]  in_tdata,
    input  wire        in_tvalid, in_tlast, in_tsof,
    input  wire [31:0] in_frame_id,
    output wire        in_tready,
    // ---- GMII to PHY (or feed to RGMII serdes, spot 3) -----------------------
    output wire [7:0]  gmii_txd,
    output wire        gmii_tx_en, gmii_tx_er,
    // ---- MDIO pads (external tri-state buffer, spot 4) -----------------------
    output wire        mdc, mdio_out, mdio_tristate,
    input  wire        mdio_in,
    // ---- diagnostics ---------------------------------------------------------
    output wire        tx_underflow, wdog_stall, busy,
    output wire [31:0] frames_done, packets_sent, frames_aborted
);
    // ---- reset: async assert, sync deassert (local 2-ff) ---------------------
    reg rst_meta, rst_sync;
    always @(posedge net_clk or negedge board_rst_n) begin
        if (!board_rst_n) begin rst_meta <= 1'b1; rst_sync <= 1'b1; end
        else begin rst_meta <= 1'b0; rst_sync <= rst_meta; end
    end
    wire core_reset = rst_sync;

    // SPOT 2: insert input CDC here if in_* is not in the net_clk domain.
    // (e.g. xpm_cdc_* / async FIFO; do NOT cross a 150 MHz bus combinational.)

    plnet_tx_core #(
        .CHUNK_BYTES(CHUNK_BYTES), .USE_UDP(USE_UDP), .ETH_TYPE(ETH_TYPE)
    ) u_core (
        .clk(net_clk), .reset(core_reset),
        .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
        .s_axi_wdata(s_axi_wdata),   .s_axi_wvalid(s_axi_wvalid),   .s_axi_wready(s_axi_wready),
        .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
        .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
        .s_axi_rdata(s_axi_rdata),   .s_axi_rvalid(s_axi_rvalid),   .s_axi_rready(s_axi_rready),
        .s_axis_tdata(in_tdata), .s_axis_tvalid(in_tvalid),
        .s_axis_tlast(in_tlast), .s_axis_tsof(in_tsof),
        .s_frame_id(in_frame_id), .s_axis_tready(in_tready),
        .gmii_txd(gmii_txd), .gmii_tx_en(gmii_tx_en), .gmii_tx_er(gmii_tx_er),
        .mdc(mdc), .mdio_out(mdio_out), .mdio_tristate(mdio_tristate), .mdio_in(mdio_in),
        .tx_underflow(tx_underflow), .wdog_stall(wdog_stall), .busy(busy),
        .frames_done(frames_done), .packets_sent(packets_sent), .frames_aborted(frames_aborted)
    );

    // SPOT 3: RGMII boards -- instantiate ../rtl/plnet_rgmii_tx_serdes.v here,
    // drive it with (net_clk=125M CLKDIV, a 250M CLK), and route its ODDR/OSERDES
    // outputs to the RGMII TX pins. Keep PHY TX delay = 0 (single-side).

    // SPOT 4: at the top-level (outside this module), instantiate a tri-state
    // buffer:  assign mdio_pad = mdio_tristate ? 1'bz : mdio_out;
    //          assign mdio_in  = mdio_pad;
endmodule
