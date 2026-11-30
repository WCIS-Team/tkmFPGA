`timescale 1ns/1ps
// plnet_mac_tx -- Ethernet transmit on GMII, self-contained FCS and IFG.
//
// Consumes a byte FIFO of [WJP1 + chunk] payload (tlast-tagged) and emits
//   bare-L2  : [DST6][SRC6][ETH_TYPE2][payload][FCS4]
//   UDP path : [DST6][SRC6][0x0800][IP20][UDP8][payload][FCS4]
// FCS = ~CRC-32 (same primitive as WJP1.crc), emitted LSB-first per IEEE 802.3
// (matches axis_gmii_tx.v STATE_FCS byte order). The IPv4 header checksum is the
// one's-complement sum over the 20-byte header. A frame is never truncated once
// its payload has begun; IFG_BYTES of idle follow. The frag always has room
// because the payload FIFO sits between it and this block.
module plnet_mac_tx #(
    parameter integer USE_UDP   = 0,
    parameter integer IFG_BYTES = 12
)(
    input  wire        clk, reset,
    input  wire [47:0] dst_mac, src_mac,
    input  wire [15:0] eth_type,
    input  wire [31:0] local_ip, next_hop_ip,
    input  wire [15:0] src_port, dst_port,
    // payload FIFO master side (WJP1 + chunk), tlast tags the packet's last byte
    input  wire        fifo_m_valid,
    output wire        fifo_m_ready,
    input  wire [7:0]  fifo_m_data,
    input  wire        fifo_m_last,
    input  wire [15:0] udp_length,        // 8 + HEADER_BYTES + chunk, from frag
    // GMII 125 MHz
    output reg  [7:0]  gmii_txd,
    output reg         gmii_tx_en,
    output reg         gmii_tx_er,
    output reg         tx_underflow,
    output reg  [31:0] frames_tx
);
    localparam IDLE = 0, HEADER = 1, PAYLOAD = 2, FCS = 3, IFG = 4;
    reg [2:0]  state;
    reg [5:0]  hdr_idx;
    reg [1:0]  fcs_idx;
    reg [7:0]  hdr_bytes [0:41];
    reg [5:0]  hdr_len;
    reg [31:0] crc;
    reg [15:0] ip_id;

    wire [31:0] crc_next;
    reg  [7:0]  crc_data;
    plnet_crc32 crc_unit (.crc_in(crc), .data_in(crc_data), .crc_out(crc_next));

    // UDP header helpers: bind expression part-selects to named wires so the
    // code is accepted by strict tools (xsim 2018.3 rejects (expr)[15:8]).
    wire [15:0] udp_total_len = 16'd20 + udp_length;
    wire [15:0] udp_ip_chksum = ipv4_checksum(udp_total_len, ip_id,
                                              local_ip, next_hop_ip);

    assign fifo_m_ready = (state == PAYLOAD);

    // The CRC covers every byte of the frame from the destination MAC through
    // the payload, but not the FCS itself.
    always @* begin
        crc_data = 8'd0;
        if (state == HEADER)      crc_data = hdr_bytes[hdr_idx];
        else if (state == PAYLOAD) crc_data = fifo_m_data;
    end

    function [15:0] ipv4_checksum;
        input [15:0] total_length;
        input [15:0] identification;
        input [31:0] src_ip, dst_ip;
        reg [31:0] sum;
        begin
            sum = 32'h00004500 + {16'h0000,total_length}
                + {16'h0000,identification} + 32'h00004000
                + 32'h00004011 + src_ip + dst_ip;
            sum = (sum & 32'h0000ffff) + (sum >> 16);
            sum = (sum & 32'h0000ffff) + (sum >> 16);
            ipv4_checksum = ~sum[15:0];
        end
    endfunction

    always @(posedge clk) begin
        if (reset) begin
            state <= IDLE; hdr_idx <= 0; fcs_idx <= 0; hdr_len <= 0;
            crc <= 32'hffffffff; ip_id <= 0; gmii_txd <= 0; gmii_tx_en <= 0;
            gmii_tx_er <= 0; tx_underflow <= 0; frames_tx <= 0;
        end else begin
            gmii_tx_er <= 1'b0;
            case (state)
                IDLE: begin
                    gmii_txd <= 8'd0; gmii_tx_en <= 1'b0;
                    if (fifo_m_valid) begin
                        hdr_len <= USE_UDP ? 6'd42 : 6'd14;
                        crc <= 32'hffffffff;
                        hdr_bytes[0]  <= dst_mac[47:40];
                        hdr_bytes[1]  <= dst_mac[39:32];
                        hdr_bytes[2]  <= dst_mac[31:24];
                        hdr_bytes[3]  <= dst_mac[23:16];
                        hdr_bytes[4]  <= dst_mac[15:8];
                        hdr_bytes[5]  <= dst_mac[7:0];
                        hdr_bytes[6]  <= src_mac[47:40];
                        hdr_bytes[7]  <= src_mac[39:32];
                        hdr_bytes[8]  <= src_mac[31:24];
                        hdr_bytes[9]  <= src_mac[23:16];
                        hdr_bytes[10] <= src_mac[15:8];
                        hdr_bytes[11] <= src_mac[7:0];
                        hdr_bytes[12] <= USE_UDP ? 8'h08 : eth_type[15:8];
                        hdr_bytes[13] <= USE_UDP ? 8'h00 : eth_type[7:0];
                        if (USE_UDP) begin
                            // IPv4 header: 20 bytes at hdr_bytes[14..33].
                            // [20]=flags(DF), [21]=frag offset, [22]=TTL(64),
                            // [23]=protocol(17=UDP); old code put protocol at
                            // [21] and omitted TTL, shifting the whole UDP
                            // header 2 bytes early and leaving [40..41] as X.
                            hdr_bytes[14] <= 8'h45;
                            hdr_bytes[15] <= 8'h00;
                            hdr_bytes[16] <= udp_total_len[15:8];
                            hdr_bytes[17] <= udp_total_len[7:0];
                            hdr_bytes[18] <= ip_id[15:8];
                            hdr_bytes[19] <= ip_id[7:0];
                            hdr_bytes[20] <= 8'h40;
                            hdr_bytes[21] <= 8'h00;
                            hdr_bytes[22] <= 8'h40;
                            hdr_bytes[23] <= 8'h11;
                            hdr_bytes[24] <= udp_ip_chksum[15:8];
                            hdr_bytes[25] <= udp_ip_chksum[7:0];
                            hdr_bytes[26] <= local_ip[31:24];
                            hdr_bytes[27] <= local_ip[23:16];
                            hdr_bytes[28] <= local_ip[15:8];
                            hdr_bytes[29] <= local_ip[7:0];
                            hdr_bytes[30] <= next_hop_ip[31:24];
                            hdr_bytes[31] <= next_hop_ip[23:16];
                            hdr_bytes[32] <= next_hop_ip[15:8];
                            hdr_bytes[33] <= next_hop_ip[7:0];
                            // UDP header: 8 bytes at hdr_bytes[34..41].
                            hdr_bytes[34] <= src_port[15:8];
                            hdr_bytes[35] <= src_port[7:0];
                            hdr_bytes[36] <= dst_port[15:8];
                            hdr_bytes[37] <= dst_port[7:0];
                            hdr_bytes[38] <= udp_length[15:8];
                            hdr_bytes[39] <= udp_length[7:0];
                            hdr_bytes[40] <= 8'h00;
                            hdr_bytes[41] <= 8'h00;
                        end
                        hdr_idx <= 6'd0;
                        state <= HEADER;
                    end
                end
                HEADER: begin
                    gmii_txd <= hdr_bytes[hdr_idx]; gmii_tx_en <= 1'b1;
                    crc <= crc_next;
                    if (hdr_idx == hdr_len - 1) state <= PAYLOAD;
                    else hdr_idx <= hdr_idx + 1;
                end
                PAYLOAD: begin
                    if (fifo_m_valid) begin
                        gmii_txd <= fifo_m_data; gmii_tx_en <= 1'b1;
                        crc <= crc_next;
                        if (fifo_m_last) begin
                            state <= FCS; fcs_idx <= 2'd0;
                        end
                    end else begin
                        // Underflow: the frame can no longer be valid. Flag it
                        // and hold an error marker until the FIFO resumes.
                        gmii_txd <= 8'd0; gmii_tx_en <= 1'b1; gmii_tx_er <= 1'b1;
                        tx_underflow <= 1'b1;
                    end
                end
                FCS: begin
                    gmii_tx_en <= 1'b1;
                    case (fcs_idx)
                        2'd0: gmii_txd <= ~crc[7:0];
                        2'd1: gmii_txd <= ~crc[15:8];
                        2'd2: gmii_txd <= ~crc[23:16];
                        2'd3: gmii_txd <= ~crc[31:24];
                    endcase
                    if (fcs_idx < 3) fcs_idx <= fcs_idx + 1;
                    else begin
                        frames_tx <= frames_tx + 1;
                        ip_id <= ip_id + 1;
                        hdr_idx <= 6'd0;
                        state <= IFG;
                    end
                end
                IFG: begin
                    gmii_txd <= 8'd0; gmii_tx_en <= 1'b0;
                    if (hdr_idx == IFG_BYTES - 1) state <= IDLE;
                    else hdr_idx <= hdr_idx + 1;
                end
            endcase
        end
    end

    initial begin
        if (IFG_BYTES < 1) $error("IFG must be >= 1 byte");
    end
endmodule
