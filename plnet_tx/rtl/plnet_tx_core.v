`timescale 1ns/1ps
// plnet_tx_core -- portable PL network-port transmitter (Layer 1 core).
//
// Single-clock (125 MHz) v1. Streams a byte-typed AXI-Stream in, fragments it
// into WJP1 packets, wraps them in Ethernet frames and drives GMII out. AXI4-Lite
// programs geometry/session/MACs/ethertype/chunk and polls status/stats; MDIO is
// exposed for Clause-22 PHY bring-up. The payload FIFO between the fragmenter and
// the MAC absorbs the MAC's own header so the fragmenter never sees its timing.
//
// CDC (video 150 MHz -> 125 MHz net clock), RGMII serdes, and the receiver path
// are deliberately out of scope for v1; see the core README for the deferred list.
module plnet_tx_core #(
    parameter integer CHUNK_BYTES    = 1400,
    parameter integer IMAGE_WIDTH    = 1920,
    parameter integer IMAGE_HEIGHT   = 1080,
    parameter integer MAX_FRAME_BYTES= 8*1024*1024,
    parameter integer USE_UDP        = 0,
    parameter integer HAS_MDIO       = 1,
    parameter integer HAS_RGMII      = 0,
    parameter integer ETH_TYPE       = 16'h88B5,
    parameter integer IFG_BYTES      = 12
)(
    input  wire        clk, reset,
    // AXI4-Lite (addresses in plnet_reg_bank.v)
    input  wire [15:0] s_axi_awaddr, input wire s_axi_awvalid, output wire s_axi_awready,
    input  wire [31:0] s_axi_wdata,  input wire s_axi_wvalid,  output wire s_axi_wready,
    output wire        s_axi_bvalid, input  wire s_axi_bready,
    input  wire [15:0] s_axi_araddr, input wire s_axi_arvalid, output wire s_axi_arready,
    output wire [31:0] s_axi_rdata,  output wire s_axi_rvalid, input  wire s_axi_rready,
    // AXI4-Stream video/byte stream in
    input  wire [7:0]  s_axis_tdata,
    input  wire        s_axis_tvalid, s_axis_tlast, s_axis_tsof,
    input  wire [31:0] s_frame_id,
    output wire        s_axis_tready,
    // GMII out (125 MHz)
    output wire [7:0]  gmii_txd,
    output wire        gmii_tx_en, gmii_tx_er,
    // MDIO pads (Clause-22)
    output wire        mdc, mdio_out, mdio_tristate,
    input  wire        mdio_in,
    // Diagnostics
    output wire        tx_underflow, wdog_stall, busy,
    output wire [31:0] frames_done, packets_sent, frames_aborted
);
    // ---- register bank -----------------------------------------------------
    wire        reg_enable, reg_wdog_en;
    wire [15:0] geometry_w, geometry_h;
    wire [31:0] session_id;
    wire [47:0] src_mac, dst_mac;
    wire [15:0] eth_type, chunk_bytes, wdog_period;
    wire        protocol_err, tx_uf;
    wire        conf_err = 1'b0;   // no config-error detector in v1
    wire        mdio_cmd_go, mdio_cmd_read;
    wire [4:0]  mdio_phy_addr, mdio_reg_addr;
    wire [15:0] mdio_write_data;
    wire        mdio_busy, mdio_done, mdio_error;
    wire [15:0] mdio_read_data;
    wire [31:0] wdog_cnt;
    reg  [31:0] wdog_cnt_r, frames_done_prev;

    plnet_reg_bank #(
        .IMAGE_WIDTH(IMAGE_WIDTH), .IMAGE_HEIGHT(IMAGE_HEIGHT),
        .CHUNK_BYTES(CHUNK_BYTES), .USE_UDP(USE_UDP), .HAS_MDIO(HAS_MDIO),
        .HAS_RGMII(HAS_RGMII), .HAS_WDOG(1), .ETH_TYPE(ETH_TYPE),
        .VERSION(32'h0001_0000)
    ) reg_bank (
        .clk(clk), .reset(reset),
        .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid),
        .s_axi_awready(s_axi_awready), .s_axi_wdata(s_axi_wdata),
        .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
        .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
        .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid),
        .s_axi_arready(s_axi_arready), .s_axi_rdata(s_axi_rdata),
        .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
        .enable(reg_enable), .wdog_en(reg_wdog_en),
        .geometry_w(geometry_w), .geometry_h(geometry_h),
        .session_id(session_id), .src_mac(src_mac), .dst_mac(dst_mac),
        .eth_type(eth_type), .chunk_bytes(chunk_bytes),
        .wdog_period(wdog_period),
        .busy(busy), .protocol_err(protocol_err), .conf_err(conf_err),
        .tx_underflow(tx_uf), .frames_done(frames_done),
        .frames_aborted(frames_aborted), .packets_sent(packets_sent),
        .wdog_cnt(wdog_cnt),
        .mdio_cmd_go(mdio_cmd_go), .mdio_cmd_read(mdio_cmd_read),
        .mdio_phy_addr(mdio_phy_addr), .mdio_reg_addr(mdio_reg_addr),
        .mdio_write_data(mdio_write_data),
        .mdio_busy(mdio_busy), .mdio_done(mdio_done), .mdio_error(mdio_error),
        .mdio_read_data(mdio_read_data)
    );

    // ---- watchdog ----------------------------------------------------------
    assign wdog_stall = reg_wdog_en && (wdog_period != 0) &&
                        (wdog_cnt_r >= wdog_period);
    always @(posedge clk) begin
        if (reset || !reg_enable || !reg_wdog_en) wdog_cnt_r <= 0;
        else if (frames_done != frames_done_prev) wdog_cnt_r <= 0;
        else wdog_cnt_r <= wdog_cnt_r + 1;
        frames_done_prev <= frames_done;
    end
    assign wdog_cnt = wdog_cnt_r;
    assign tx_underflow = tx_uf;

    // ---- fragmenter + payload FIFO + MAC -----------------------------------
    wire        frag_s_ready, frag_m_pkt_valid, frag_m_pkt_ready, frag_m_valid, frag_m_last;
    wire [7:0]  frag_m_data;
    wire [15:0] frag_m_pkt_udp_length;
    reg  [15:0] udp_length_latched;
    wire        frag_busy, mac_busy;

    assign busy = frag_busy || mac_busy;

    wire [8:0] fifo_s_data = {frag_m_last, frag_m_data};
    wire [8:0] fifo_m_data9;
    wire       fifo_m_valid, fifo_m_ready;
    wire [7:0] fifo_m_data = fifo_m_data9[7:0];
    wire       fifo_m_last = fifo_m_data9[8];

    plnet_frame_frag #(
        .CHUNK_BYTES(CHUNK_BYTES), .FIFO_DEPTH(2048),
        .MAX_FRAME_BYTES(MAX_FRAME_BYTES)
    ) frag (
        .clk(clk), .reset(reset || !reg_enable),
        .chunk_size(chunk_bytes),
        .image_width(geometry_w), .image_height(geometry_h),
        .session_id(session_id), .s_frame_id(s_frame_id),
        .s_data(s_axis_tdata), .s_valid(s_axis_tvalid && reg_enable),
        .s_sof(s_axis_tsof), .s_last(s_axis_tlast),
        .s_ready(frag_s_ready), .abort_frame(1'b0),
        .m_pkt_valid(frag_m_pkt_valid), .m_pkt_ready(frag_m_pkt_ready),
        .m_pkt_udp_length(frag_m_pkt_udp_length),
        .m_data(frag_m_data), .m_valid(frag_m_valid), .m_ready(frag_m_pkt_ready),
        .m_last(frag_m_last), .busy(frag_busy),
        .protocol_error(protocol_err), .frames_done(frames_done),
        .frames_aborted(frames_aborted), .packets_sent(packets_sent)
    );
    assign s_axis_tready = reg_enable && frag_s_ready;

    plnet_sync_fifo #(.DATA_WIDTH(9), .DEPTH(2048)) payload_fifo (
        .clk(clk), .reset(reset || !reg_enable),
        .s_valid(frag_m_valid), .s_ready(frag_m_pkt_ready),
        .s_data(fifo_s_data), .m_valid(fifo_m_valid),
        .m_ready(fifo_m_ready), .m_data(fifo_m_data9)
    );

    // Latch the packet's UDP length at the fragmenter's header handshake; the
    // MAC samples it when the frame actually starts.
    always @(posedge clk) begin
        if (reset) udp_length_latched <= 0;
        else if (frag_m_pkt_valid && frag_m_pkt_ready)
            udp_length_latched <= frag_m_pkt_udp_length;
    end

    wire [31:0] frames_tx;
    plnet_mac_tx #(.USE_UDP(USE_UDP), .IFG_BYTES(IFG_BYTES)) mac_tx (
        .clk(clk), .reset(reset),
        .dst_mac(dst_mac), .src_mac(src_mac), .eth_type(eth_type),
        .local_ip(32'h0), .next_hop_ip(32'h0),
        .src_port(16'h0), .dst_port(16'h0),
        .fifo_m_valid(fifo_m_valid), .fifo_m_ready(fifo_m_ready),
        .fifo_m_data(fifo_m_data), .fifo_m_last(fifo_m_last),
        .udp_length(udp_length_latched),
        .gmii_txd(gmii_txd), .gmii_tx_en(gmii_tx_en), .gmii_tx_er(gmii_tx_er),
        .tx_underflow(tx_uf), .frames_tx(frames_tx)
    );
    assign mac_busy = (gmii_tx_en == 1'b1);

    // ---- MDIO --------------------------------------------------------------
    plnet_mdio_master #(.HALF_PERIOD(25)) mdio (
        .clk(clk), .reset(reset),
        .cmd_go(mdio_cmd_go), .cmd_read(mdio_cmd_read),
        .phy_addr(mdio_phy_addr), .reg_addr(mdio_reg_addr),
        .write_data(mdio_write_data), .cmd_ready(),
        .done(mdio_done), .error(mdio_error), .read_data(mdio_read_data),
        .mdc(mdc), .mdio_out(mdio_out), .mdio_tristate(mdio_tristate),
        .mdio_in(mdio_in)
    );
endmodule
