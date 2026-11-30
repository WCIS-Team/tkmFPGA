`timescale 1ns/1ps
// plnet_reg_bank -- AXI4-Lite control/status register bank for plnet_tx_core.
//
// Layout (byte addresses, AXI-Lite):
//   0x00 ID          RO   0x504C4E54 ("PLNT")
//   0x04 VERSION     RO   (major<<16)|minor
//   0x08 CAPABILITY  RO   bit0 USE_UDP, bit1 HAS_MDIO, bit2 RGMII, bit3 WDOG
//   0x0C CONTROL     RW   bit0 EN, bit1 WDOG_EN
//   0x10 STATUS      RO   bit0 BUSY, bit1 WDOG, bit2 CONF_ERR, bit3 UNDERFLOW,
//                         bit4 PROTOCOL_ERR
//   0x14 GEOMETRY_W  RW   width   (default IMAGE_WIDTH)
//   0x18 GEOMETRY_H  RW   height  (default IMAGE_HEIGHT)
//   0x1C SESSION     RW   deployment session, must be nonzero
//   0x20 SRC_MAC0    RW   src_mac[31:0]
//   0x24 SRC_MAC1    RW   src_mac[47:32] (low 16 bits only)
//   0x28 DST_MAC0    RW   dst_mac[31:0]
//   0x2C DST_MAC1    RW   dst_mac[47:32] (low 16 bits only)
//   0x30 ETH_TYPE    RW   default 0x88B5 (bare-L2); 0x0800 when USE_UDP
//   0x34 CHUNK_BYTES RW   default CHUNK_BYTES
//   0x38 WDOG_PERIOD RW   cycles until stall is reported; 0 disables
//   0x3C WDOG_CNT    RO   running watchdog counter
//   0x40 FRAME_CNT   RO   frames_done
//   0x44 PKT_CNT     RO   packets_sent
//   0x48 ABORT_CNT   RO   frames_aborted
//   0x4C ERR         RO   bit0 PROTOCOL, bit1 CONF, bit2 WDOG, bit3 UNDERFLOW
//   0x50 MDIO_CMD    RW   bit31 go, bit30 read, [29:25] phy, [24:20] reg
//   0x54 MDIO_DATA   RW   write data before go; read result
//   0x58 MDIO_STATUS RO   bit0 busy, bit1 done, bit2 error
//
// Configuration registers are latched on EN: once enable goes high, geometry,
// session, MACs, ethertype and chunk size are read-only until reset, so a
// running transmitter cannot be reconfigured underneath itself.
module plnet_reg_bank #(
    parameter integer IMAGE_WIDTH  = 1920,
    parameter integer IMAGE_HEIGHT = 1080,
    parameter integer CHUNK_BYTES  = 1400,
    parameter integer USE_UDP      = 0,
    parameter integer HAS_MDIO     = 1,
    parameter integer HAS_RGMII    = 0,
    parameter integer HAS_WDOG     = 1,
    parameter integer ETH_TYPE     = 16'h88B5,
    parameter [31:0] VERSION       = 32'h0001_0000
)(
    input  wire        clk, reset,
    // AXI4-Lite
    input  wire [15:0] s_axi_awaddr, input wire s_axi_awvalid, output wire s_axi_awready,
    input  wire [31:0] s_axi_wdata,  input wire s_axi_wvalid,  output wire s_axi_wready,
    output reg         s_axi_bvalid, input  wire s_axi_bready,
    input  wire [15:0] s_axi_araddr, input wire s_axi_arvalid, output wire s_axi_arready,
    output reg  [31:0] s_axi_rdata,  output reg  s_axi_rvalid, input  wire s_axi_rready,
    // configuration outputs (to core)
    output reg         enable, wdog_en,
    output reg  [15:0] geometry_w, geometry_h,
    output reg  [31:0] session_id,
    output reg  [47:0] src_mac, dst_mac,
    output reg  [15:0] eth_type, chunk_bytes, wdog_period,
    // status inputs (from core)
    input  wire        busy, protocol_err, conf_err, tx_underflow,
    input  wire [31:0] frames_done, frames_aborted, packets_sent,
    input  wire [31:0] wdog_cnt,
    // MDIO command/status (from plnet_mdio_master)
    output reg         mdio_cmd_go, mdio_cmd_read,
    output reg  [4:0]  mdio_phy_addr, mdio_reg_addr,
    output reg  [15:0] mdio_write_data,
    input  wire        mdio_busy, mdio_done, mdio_error,
    input  wire [15:0] mdio_read_data
);
    // write path
    reg aw_pending, w_pending;
    reg [15:0] awaddr;
    reg [31:0] wdata;
    assign s_axi_awready = !aw_pending && !w_pending;
    assign s_axi_wready  = !w_pending;
    always @(posedge clk) begin
        if (reset) begin aw_pending <= 0; w_pending <= 0; awaddr <= 0; wdata <= 0; end
        else begin
            if (s_axi_awvalid && s_axi_awready) begin aw_pending <= 1; awaddr <= s_axi_awaddr; end
            if (s_axi_wvalid && s_axi_wready)  begin w_pending <= 1; wdata <= s_axi_wdata; end
            if (s_axi_bvalid && s_axi_bready) begin aw_pending <= 0; w_pending <= 0; end
        end
    end
    wire do_write = aw_pending && w_pending && !s_axi_bvalid;

    // read path
    reg ar_pending;
    reg [15:0] araddr;
    assign s_axi_arready = !ar_pending;
    always @(posedge clk) begin
        if (reset) begin ar_pending <= 0; araddr <= 0; end
        else begin
            if (s_axi_arvalid && s_axi_arready) begin ar_pending <= 1; araddr <= s_axi_araddr; end
            if (s_axi_rvalid && s_axi_rready) ar_pending <= 0;
        end
    end

    // locked config after enable
    wire locked = enable;
    reg [31:0] id_reg, version_reg, capability;
    wire [31:0] status_val;
    wire [31:0] err_val;
    reg [31:0] wdog_period_reg;

    initial begin
        id_reg = 32'h504c4e54;              // "PLNT"
        version_reg = VERSION;
        capability = {28'd0, HAS_WDOG, HAS_RGMII, HAS_MDIO, USE_UDP};
    end

    wire wdog_stall;
    assign wdog_stall = wdog_en && (wdog_period_reg != 0) && (wdog_cnt >= wdog_period_reg);
    assign status_val = {27'd0, protocol_err, tx_underflow, conf_err, wdog_stall, busy};
    assign err_val = {28'd0, tx_underflow, wdog_stall, conf_err, protocol_err};

    // Register writes (masked while locked, except CONTROL)
    always @(posedge clk) begin
        if (reset) begin
            enable <= 0; wdog_en <= 0; geometry_w <= IMAGE_WIDTH;
            geometry_h <= IMAGE_HEIGHT; session_id <= 0;
            src_mac <= 48'h0; dst_mac <= 48'h0; eth_type <= ETH_TYPE;
            chunk_bytes <= CHUNK_BYTES; wdog_period_reg <= 0;
            mdio_cmd_go <= 0; mdio_cmd_read <= 0;
            mdio_phy_addr <= 0; mdio_reg_addr <= 0; mdio_write_data <= 0;
        end else begin
            mdio_cmd_go <= 0;
            if (do_write) begin
                case (awaddr)
                    16'h000c: begin
                        enable <= wdata[0]; wdog_en <= wdata[1];
                    end
                    16'h0014: if (!locked) geometry_w <= wdata[15:0];
                    16'h0018: if (!locked) geometry_h <= wdata[15:0];
                    16'h001c: if (!locked) session_id <= wdata;
                    16'h0020: if (!locked) src_mac[31:0] <= wdata;
                    16'h0024: if (!locked) src_mac[47:32] <= wdata[15:0];
                    16'h0028: if (!locked) dst_mac[31:0] <= wdata;
                    16'h002c: if (!locked) dst_mac[47:32] <= wdata[15:0];
                    16'h0030: if (!locked) eth_type <= wdata[15:0];
                    16'h0034: if (!locked) chunk_bytes <= wdata[15:0];
                    16'h0038: wdog_period_reg <= wdata;
                    16'h0050: begin
                        mdio_cmd_go <= wdata[31]; mdio_cmd_read <= wdata[30];
                        mdio_phy_addr <= wdata[29:25]; mdio_reg_addr <= wdata[24:20];
                    end
                    16'h0054: mdio_write_data <= wdata[15:0];
                    default: ;
                endcase
            end
        end
    end

    // Read mux
    always @* begin
        s_axi_rdata = 32'h0;
        case (araddr)
            16'h0000: s_axi_rdata = id_reg;
            16'h0004: s_axi_rdata = version_reg;
            16'h0008: s_axi_rdata = capability;
            16'h000c: s_axi_rdata = {30'd0, wdog_en, enable};
            16'h0010: s_axi_rdata = status_val;
            16'h0014: s_axi_rdata = {16'd0, geometry_w};
            16'h0018: s_axi_rdata = {16'd0, geometry_h};
            16'h001c: s_axi_rdata = session_id;
            16'h0020: s_axi_rdata = src_mac[31:0];
            16'h0024: s_axi_rdata = {16'd0, src_mac[47:32]};
            16'h0028: s_axi_rdata = dst_mac[31:0];
            16'h002c: s_axi_rdata = {16'd0, dst_mac[47:32]};
            16'h0030: s_axi_rdata = {16'd0, eth_type};
            16'h0034: s_axi_rdata = {16'd0, chunk_bytes};
            16'h0038: s_axi_rdata = wdog_period_reg;
            16'h003c: s_axi_rdata = wdog_cnt;
            16'h0040: s_axi_rdata = frames_done;
            16'h0044: s_axi_rdata = packets_sent;
            16'h0048: s_axi_rdata = frames_aborted;
            16'h004c: s_axi_rdata = err_val;
            16'h0050: s_axi_rdata = {mdio_cmd_go, mdio_cmd_read,
                                     mdio_phy_addr, mdio_reg_addr, 20'd0};
            16'h0054: s_axi_rdata = {16'd0, mdio_read_data};
            16'h0058: s_axi_rdata = {29'd0, mdio_error, mdio_done, mdio_busy};
            default: s_axi_rdata = 32'h0;
        endcase
    end

    always @(posedge clk) begin
        if (reset) begin s_axi_bvalid <= 0; s_axi_rvalid <= 0; end
        else begin
            s_axi_bvalid <= do_write;
            s_axi_rvalid <= ar_pending;
        end
    end
endmodule
