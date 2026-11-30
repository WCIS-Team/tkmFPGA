`timescale 1ns/1ps
// plnet_crc32 -- reflected CRC-32 (poly 0xEDB88320), one byte per cycle.
//
// This is the same primitive the WJP1 protocol and the Ethernet FCS both use.
// The running register is *not* inverted here: callers apply the final one's
// complement (~running) exactly where the protocol requires it, so that
//   WJP1.crc      == ~running == zlib.crc32(chunk)   (matched by pl_jpeg_protocol.py)
//   Ethernet FCS  == ~running, bytes LSB-first       (matched by axis_gmii_tx.v)
// Initialise crc_in to 32'hffffffff for a fresh frame/packet.
module plnet_crc32 (
    input  wire [31:0] crc_in,
    input  wire [7:0]  data_in,
    output wire [31:0] crc_out
);
    function [31:0] crc_byte;
        input [31:0] previous;
        input [7:0]  value;
        reg [31:0] c;
        integer i;
        begin
            c = previous ^ value;
            for (i = 0; i < 8; i = i + 1)
                c = c[0] ? (c >> 1) ^ 32'hedb88320 : (c >> 1);
            crc_byte = c;
        end
    endfunction
    assign crc_out = crc_byte(crc_in, data_in);
endmodule
