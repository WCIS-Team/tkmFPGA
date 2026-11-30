`timescale 1ns/1ps
// plnet_mdio_master -- Clause-22 MDIO master, one bounded transaction at a time.
//
// Carried over from wcis_mdio_clause22 (board-verified on the FMQL30TAI YT8521)
// with the interface renamed to the generic plnet register-bank shape. Driven
// data changes on MDC falling edges; PHY read data is sampled mid-high phase
// after two synchronisers (YT8521 t6 = 20 ns at HALF_PERIOD=25/100 MHz).
module plnet_mdio_master #(
    parameter integer HALF_PERIOD = 25
)(
    input  wire        clk, reset,
    input  wire        cmd_go, cmd_read,
    input  wire [4:0]  phy_addr, reg_addr,
    input  wire [15:0] write_data,
    output wire        cmd_ready,
    output reg         done, error,
    output reg  [15:0] read_data,
    output reg         mdc,
    output wire        mdio_out, mdio_tristate,
    input  wire        mdio_in
);
    reg       busy, read_mode;
    reg [63:0] bits;
    reg [6:0]  position;
    reg [$clog2(HALF_PERIOD+1)-1:0] divider;
    (* ASYNC_REG="TRUE" *) reg [1:0] mdio_sync;

    assign cmd_ready = !busy;
    assign mdio_out  = bits[63];
    assign mdio_tristate = !busy || (read_mode && position >= 46);

    always @(posedge clk) begin
        if (reset) begin
            busy <= 0; read_mode <= 0; bits <= 64'hffffffffffffffff;
            position <= 0; divider <= 0; mdc <= 0; done <= 0; error <= 0;
            read_data <= 0; mdio_sync <= 3;
        end else begin
            mdio_sync <= {mdio_sync[0], mdio_in};
            done <= 0;
            if (cmd_go && cmd_ready) begin
                bits <= {32'hffffffff, 2'b01, cmd_read ? 2'b10 : 2'b01,
                         phy_addr, reg_addr, 2'b10, write_data};
                busy <= 1; read_mode <= cmd_read; position <= 0;
                divider <= 0; mdc <= 0; read_data <= 0; error <= 0;
            end else if (busy) begin
                if (mdc && divider == HALF_PERIOD/2) begin
                    if (read_mode && position == 47 && mdio_sync[1] !== 1'b0)
                        error <= 1;
                    if (read_mode && position >= 48)
                        read_data <= {read_data[14:0], mdio_sync[1]};
                end
                if (divider == HALF_PERIOD-1) begin
                    divider <= 0; mdc <= !mdc;
                    if (mdc) begin
                        if (position == 63) begin busy <= 0; done <= 1; mdc <= 0; end
                        else begin position <= position+1; bits <= {bits[62:0], 1'b1}; end
                    end
                end else divider <= divider+1;
            end
        end
    end
    initial if (HALF_PERIOD < 10)
        $error("MDIO divider leaves insufficient synchronized read settling time");
endmodule
