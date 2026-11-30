`timescale 1ns/1ps
// plnet_sync_fifo -- single-clock first-word-fall-through FIFO,
// device-independent (infers BRAM/LUTRAM on any target).
//
// TRUE FWFT: the memory head word is presented combinationally whenever the
// output register is empty (m_valid = out_valid || head_present, m_data =
// out_valid ? out_reg : mem[rd_ptr]). A word is consumed on m_valid && m_ready:
// if it came from out_reg we just clear out_valid; if it came from memory we
// advance rd_ptr. This is a standard AXIS-style FWFT and has no prefetch
// race (the earlier do_pull scheme dropped the first word and repeated the
// last -- found by xsim 2018.3 during offline RTL simulation).
module plnet_sync_fifo #(
    parameter integer DATA_WIDTH = 8,
    parameter integer DEPTH      = 2048   // power of two, >= 2
)(
    input  wire                  clk, reset,
    input  wire                  s_valid,
    output wire                  s_ready,
    input  wire [DATA_WIDTH-1:0] s_data,
    output wire                  m_valid,
    input  wire                  m_ready,
    output wire [DATA_WIDTH-1:0] m_data
);
    localparam ADDR_W = $clog2(DEPTH);
    reg [DATA_WIDTH-1:0] mem [0:DEPTH-1];
    reg [ADDR_W:0]       count;          // words held in memory (out_reg excluded)
    reg [ADDR_W-1:0]     wr_ptr, rd_ptr;
    reg [DATA_WIDTH-1:0] out_reg;
    reg                  out_valid;

    wire full        = (count == DEPTH[ADDR_W:0]);
    wire head_present= (count != {ADDR_W+1{1'b0}});
    wire do_wr       = s_valid && !full;
    wire do_pop      = m_valid && m_ready;
    wire pop_from_mem= do_pop && !out_valid;   // consume mem[rd_ptr] head

    assign s_ready   = !full;
    assign m_valid   = out_valid || head_present;
    assign m_data    = out_valid ? out_reg : mem[rd_ptr];

    always @(posedge clk) begin
        if (reset) begin
            count     <= {ADDR_W+1{1'b0}};
            wr_ptr    <= {ADDR_W{1'b0}};
            rd_ptr    <= {ADDR_W{1'b0}};
            out_reg   <= {DATA_WIDTH{1'b0}};
            out_valid <= 1'b0;
        end else begin
            if (do_wr) begin
                mem[wr_ptr] <= s_data;
                wr_ptr      <= wr_ptr + 1'b1;
            end
            if (do_pop && out_valid) begin
                out_valid <= 1'b0;            // consumed registered word
            end
            if (pop_from_mem) begin
                rd_ptr    <= rd_ptr + 1'b1;   // consumed memory head directly
            end
            // count: +1 on write, -1 only when the memory head is consumed
            // (out_reg consumption does not touch count).
            if (do_wr && pop_from_mem)
                count <= count;              // +1 -1
            else if (do_wr)
                count <= count + 1'b1;
            else if (pop_from_mem)
                count <= count - 1'b1;
        end
    end
endmodule
