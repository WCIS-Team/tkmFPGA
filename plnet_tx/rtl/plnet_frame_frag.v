`timescale 1ns/1ps
// plnet_frame_frag -- WJP1 fragmentation of a byte stream into bounded packets.
//
// This is the portable rewrite of the board packetizer (wcis_jpeg_udp_packetizer),
// bit-exact against the software reference model pl_jpeg_protocol.py:
//   * 40-byte big-endian header  !4sBBHIIIIHHHHI4s : "WJP1",1,flags,hlen=40,
//     session,fid,offset,total,length,width,height,reserved=0,crc,fmt="JPEG"
//   * crc field == ~(reflected CRC-32 over the chunk) == zlib.crc32(chunk)
//   * CHUNK_BYTES default 1400; flags START=1, END=2, ABORT=4
//
// A packet is announced by m_pkt_valid/m_pkt_ready before its WJP1 header, so
// the MAC can emit its own Ethernet (and optional IPv4/UDP) header first. The
// payload stream (WJP1 + chunk) is then produced on m_valid/m_data/m_last.
// No output packet exceeds HEADER_BYTES+CHUNK_BYTES; an abort is emitted after
// the in-flight datagram, never by truncating an already-advertised length.
module plnet_frame_frag #(
    parameter integer CHUNK_BYTES    = 1400,  // build-time default/upper bound
    parameter integer FIFO_DEPTH     = 2048,  // >= maximum runtime chunk_size
    parameter integer MAX_FRAME_BYTES= 8*1024*1024
)(
    input  wire        clk, reset,
    input  wire [15:0] chunk_size,
    input  wire [15:0] image_width, image_height,
    input  wire [31:0] session_id,
    input  wire [31:0] s_frame_id,
    input  wire [7:0]  s_data,
    input  wire        s_valid, s_sof, s_last,
    output wire        s_ready,
    input  wire        abort_frame,
    output wire        m_pkt_valid,
    input  wire        m_pkt_ready,
    output wire [15:0] m_pkt_udp_length,
    output reg  [7:0]  m_data,
    output wire        m_valid,
    input  wire        m_ready,
    output wire        m_last,
    output wire        busy,
    output reg         protocol_error,
    output reg  [31:0] frames_done, frames_aborted, packets_sent
);
    localparam integer HEADER_BYTES = 40;
    localparam integer COLLECT = 0, PKT_HEADER = 1, APP_HEADER = 2, PAYLOAD = 3;
    reg [1:0] state;
    reg [15:0] count, position;
    reg [5:0]  header_position;
    reg [31:0] current_session, current_frame, offset;
    reg [31:0] packet_offset, packet_total, packet_crc;
    reg [31:0] crc;
    reg [7:0]  flags;
    reg        active, abort_pending, packet_end;

    wire push = s_valid && s_ready;
    wire output_pop = m_valid && m_ready;
    wire last_byte = (state == PAYLOAD) && (position == count-1);
    wire last_header = (state == APP_HEADER) && (header_position == HEADER_BYTES-1);
    wire chunk_ready, chunk_valid;
    wire [7:0] chunk_data;
    wire malformed_input = (!active && (!s_sof || session_id == 0)) ||
                           (active && s_sof) || (offset + count >= MAX_FRAME_BYTES);
    // An already-advertised packet must finish before an abort flushes the
    // partial next chunk. Never reset the FIFO during PAYLOAD.
    wire discard_partial = (state == COLLECT) && (abort_pending || (abort_frame && active));

    plnet_sync_fifo #(.DATA_WIDTH(8), .DEPTH(FIFO_DEPTH)) chunk_storage (
        .clk(clk), .reset(reset || discard_partial),
        .s_valid(s_valid && state==COLLECT && !abort_pending && !abort_frame && !malformed_input),
        .s_ready(chunk_ready),
        .s_data(s_data),
        .m_valid(chunk_valid),
        .m_ready(state == PAYLOAD && m_ready),
        .m_data(chunk_data));

    wire [31:0] crc_next;
    plnet_crc32 crc_unit (.crc_in(crc), .data_in(s_data), .crc_out(crc_next));

    assign s_ready = (state == COLLECT) && !abort_pending && !abort_frame && chunk_ready;
    assign m_pkt_valid = (state == PKT_HEADER);
    // UDP length includes its own 8-byte header.
    assign m_pkt_udp_length = 8 + HEADER_BYTES + count;
    assign m_valid = (state == APP_HEADER) || (state == PAYLOAD && chunk_valid);
    assign m_last = (last_header && count == 0) || last_byte;
    assign busy = active || (state != COLLECT) || abort_pending;

    always @* begin
        m_data = 8'd0;
        if (state == PAYLOAD) begin
            m_data = chunk_data;
        end else begin
            case (header_position)
                0:m_data="W"; 1:m_data="J"; 2:m_data="P"; 3:m_data="1";
                4:m_data=8'd1; 5:m_data=flags; 6:m_data=8'd0;
                7:m_data=HEADER_BYTES;
                8:m_data=current_session[31:24]; 9:m_data=current_session[23:16];
                10:m_data=current_session[15:8]; 11:m_data=current_session[7:0];
                12:m_data=current_frame[31:24]; 13:m_data=current_frame[23:16];
                14:m_data=current_frame[15:8]; 15:m_data=current_frame[7:0];
                16:m_data=packet_offset[31:24]; 17:m_data=packet_offset[23:16];
                18:m_data=packet_offset[15:8]; 19:m_data=packet_offset[7:0];
                20:m_data=packet_total[31:24]; 21:m_data=packet_total[23:16];
                22:m_data=packet_total[15:8]; 23:m_data=packet_total[7:0];
                24:m_data=count[15:8]; 25:m_data=count[7:0];
                26:m_data=image_width[15:8]; 27:m_data=image_width[7:0];
                28:m_data=image_height[15:8]; 29:m_data=image_height[7:0];
                30:m_data=8'd0; 31:m_data=8'd0;
                32:m_data=packet_crc[31:24]; 33:m_data=packet_crc[23:16];
                34:m_data=packet_crc[15:8]; 35:m_data=packet_crc[7:0];
                36:m_data="J"; 37:m_data="P"; 38:m_data="E"; 39:m_data="G";
                default:m_data=8'd0;
            endcase
        end
    end

    always @(posedge clk) begin
        if (reset) begin
            state <= COLLECT; count <= 0; position <= 0; header_position <= 0;
            current_session <= 0; current_frame <= 0; offset <= 0;
            packet_offset <= 0; packet_total <= 0; packet_crc <= 0;
            crc <= 32'hffffffff; flags <= 0;
            active <= 0; abort_pending <= 0; packet_end <= 0;
            protocol_error <= 0; frames_done <= 0; frames_aborted <= 0;
            packets_sent <= 0;
        end else begin
            // A later SOF cannot replace an in-flight frame. The producer must
            // issue abort_frame first; malformed input fails closed.
            if (abort_frame && active) abort_pending <= 1;
            case (state)
                COLLECT: begin
                    if (abort_pending || (abort_frame && active)) begin
                        count <= 0; packet_offset <= offset; packet_total <= 0;
                        packet_crc <= 0; flags <= 4; packet_end <= 0;
                        abort_pending <= 0; state <= PKT_HEADER;
                        frames_aborted <= frames_aborted + 1;
                    end else if (push) begin
                        if (malformed_input) begin
                            protocol_error <= 1;
                            if (active) abort_pending <= 1;
                        end else begin
                            if (!active) begin
                                current_session <= session_id;
                                current_frame <= s_frame_id;
                                active <= 1; offset <= 0;
                            end
                            crc <= crc_next;
                            count <= count + 1;
                            if (count == chunk_size-1 || s_last) begin
                                packet_offset <= active ? offset : 0;
                                packet_total <= s_last ? ((active ? offset : 0) + count + 1) : 0;
                                packet_crc <= ~crc_next;
                                flags <= ((!active || offset == 0) ? 1 : 0) | (s_last ? 2 : 0);
                                packet_end <= s_last;
                                state <= PKT_HEADER;
                            end
                        end
                    end
                end
                PKT_HEADER: if (m_pkt_ready) begin
                    state <= APP_HEADER; header_position <= 0;
                end
                APP_HEADER: if (output_pop) begin
                    if (last_header) begin
                        position <= 0;
                        if (count != 0) state <= PAYLOAD;
                        else begin
                            packets_sent <= packets_sent + 1;
                            active <= 0; offset <= 0;
                            count <= 0; crc <= 32'hffffffff; state <= COLLECT;
                        end
                    end else header_position <= header_position + 1;
                end
                PAYLOAD: if (output_pop) begin
                    if (last_byte) begin
                        packets_sent <= packets_sent + 1;
                        offset <= packet_offset + count;
                        count <= 0; crc <= 32'hffffffff; state <= COLLECT;
                        if (packet_end) begin
                            active <= 0; offset <= 0; frames_done <= frames_done + 1;
                        end
                    end else position <= position + 1;
                end
            endcase
        end
    end
    initial begin
        if (CHUNK_BYTES < 1 || CHUNK_BYTES + HEADER_BYTES > 1472 ||
            MAX_FRAME_BYTES < CHUNK_BYTES || CHUNK_BYTES > FIFO_DEPTH)
            $error("Invalid packetizer fragmentation bounds (chunk must fit FIFO)");
    end
endmodule
