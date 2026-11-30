`timescale 1ns/1ps
// tb_plnet_tx -- self-checking testbench for plnet_tx_core (bare-L2 default).
//
// Reads test_frame.hex (byte stream), programs the register bank over AXI4-Lite,
// streams the frame in, and captures every GMII cycle {gmii_tx_en, gmii_txd}
// into gmii_capture.hex. plnet_ref_check.py then validates the capture against
// the real WJP1 reference model. No Xilinx primitives: runs on iverilog/Verilator.
module tb_plnet_tx;
    reg clk = 0, reset = 1;
    always #4 clk = ~clk;            // 125 MHz (8 ns)

    // ---- DUT --------------------------------------------------------------
    reg  [15:0] awaddr; reg awvalid=0;
    wire        awready;
    reg  [31:0] wdata;  reg wvalid=0;
    wire        wready;
    wire        bvalid; reg bready=0;
    reg  [15:0] araddr; reg arvalid=0;
    wire        arready;
    wire [31:0] rdata;  wire rvalid; reg rready=0;

    reg  [7:0]  st_data; reg st_valid=0, st_sof=0, st_last=0;
    wire        st_ready;
    reg  [31:0] st_frame_id = 32'hA5;

    wire [7:0]  gmii_txd; wire gmii_tx_en, gmii_tx_er;
    wire        tx_underflow, wdog_stall, busy;
    wire [31:0] frames_done, packets_sent, frames_aborted;

    // USE_UDP is a compile-time parameter. Define TB_USE_UDP=1 via xelab -d
    // (or iverilog +define+TB_USE_UDP=1) to exercise the IPv4/UDP path; default
    // 0 keeps the bare-L2 0x88B5 datapath under test.
`ifdef TB_USE_UDP
    localparam TB_UDP = 1;
`else
    localparam TB_UDP = 0;
`endif
    plnet_tx_core #(
        .CHUNK_BYTES(1400), .IMAGE_WIDTH(192), .IMAGE_HEIGHT(108),
        .MAX_FRAME_BYTES(8*1024*1024), .USE_UDP(TB_UDP), .ETH_TYPE(16'h88B5)
    ) dut (
        .clk(clk), .reset(reset),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .s_axis_tdata(st_data), .s_axis_tvalid(st_valid),
        .s_axis_tlast(st_last), .s_axis_tsof(st_sof),
        .s_frame_id(st_frame_id), .s_axis_tready(st_ready),
        .gmii_txd(gmii_txd), .gmii_tx_en(gmii_tx_en), .gmii_tx_er(gmii_tx_er),
        .mdc(), .mdio_out(), .mdio_tristate(), .mdio_in(1'b0),
        .tx_underflow(tx_underflow), .wdog_stall(wdog_stall), .busy(busy),
        .frames_done(frames_done), .packets_sent(packets_sent),
        .frames_aborted(frames_aborted)
    );

    // ---- GMII capture ------------------------------------------------------
    integer cap;
    always @(posedge clk) begin
        if (reset === 0) $fwrite(cap, "%01x%02x\n", gmii_tx_en, gmii_txd);
    end

    // ---- AXI4-Lite helpers -------------------------------------------------
    task axi_write(input [15:0] addr, input [31:0] data);
        begin
            awaddr = addr; wdata = data;
            awvalid = 1; wvalid = 1;
            while (!(awready && wready)) @(posedge clk);
            @(posedge clk);           // acceptance
            awvalid = 0; wvalid = 0;
            while (!bvalid) @(posedge clk);
            bready = 1;
            @(posedge clk);
            bready = 0;
        end
    endtask

    task axi_read(input [15:0] addr, output [31:0] data);
        begin
            araddr = addr; arvalid = 1;
            while (!arready) @(posedge clk);
            @(posedge clk);
            arvalid = 0;
            while (!rvalid) @(posedge clk);
            data = rdata; rready = 1;
            @(posedge clk);
            rready = 0;
        end
    endtask

    // ---- frame memory ------------------------------------------------------
    reg [7:0] frame_mem [0:1048575];
    integer frame_len;
    integer f;
    reg [31:0] dummy;

    // ---- AXI-Stream driver -------------------------------------------------
    task stream_frame;
        integer i;
        begin
            st_valid = 0; st_sof = 0; st_last = 0;
            @(posedge clk); #1;               // settle after enable
            for (i = 0; i < frame_len; i = i + 1) begin
                st_data = frame_mem[i];
                st_valid = 1; st_sof = (i == 0); st_last = (i == frame_len-1);
                #1;                            // let combinational s_ready settle
                while (!st_ready) begin
                    @(posedge clk); #1;
                end
                @(posedge clk);                // DUT samples valid & data here
                #1;
                st_valid = 0; st_sof = 0; st_last = 0;
            end
        end
    endtask

    // ---- test --------------------------------------------------------------
    integer i;
    reg [31:0] rv;
    initial begin
        cap = $fopen("gmii_capture.hex", "w");
        // read frame length from gen_test_jpeg output
        f = $fopen("test_frame.len", "r");
        $fscanf(f, "%d", frame_len);
        $fclose(f);
        $readmemh("test_frame.hex", frame_mem);

        reset = 1;
        repeat (20) @(posedge clk);
        reset = 0;
        repeat (10) @(posedge clk);

        // program the register bank
        axi_write(16'h0020, 32'hccddeeff);   // src_mac[31:0]  = aabbccddeeff low
        axi_write(16'h0024, 32'h0000aabb);   // src_mac[47:32] = aabbccddeeff high
        axi_write(16'h0028, 32'h33445566);   // dst_mac[31:0]  = 112233445566 low
        axi_write(16'h002c, 32'h00001122);   // dst_mac[47:32] = 112233445566 high
        axi_write(16'h0014, 32'd192);        // width
        axi_write(16'h0018, 32'd108);        // height
        axi_write(16'h001c, 32'h12345678);   // session
        axi_write(16'h0030, 32'h000088b5);   // eth_type
        axi_write(16'h000c, 32'h00000001);   // enable

        // sanity read-back
        axi_read(16'h0000, rv);
        $display("ID = %08h", rv);
        if (rv !== 32'h504c4e54) $display("ERROR: bad ID");

        repeat (20) @(posedge clk);
        stream_frame;
        $display("frame streamed, waiting for completion...");
        while (frames_done < 1) @(posedge clk);
        repeat (100) @(posedge clk);

        $display("TB: frames_done=%0d packets=%0d aborted=%0d underflow=%0d",
                 frames_done, packets_sent, frames_aborted, tx_underflow);
        axi_write(16'h000c, 32'h00000000);   // disable
        repeat (10) @(posedge clk);
        $fclose(cap);
        $finish;
    end

    initial begin
        $dumpfile("tb_plnet_tx.vcd");
        $dumpvars(0, tb_plnet_tx);
    end
endmodule
