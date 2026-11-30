`timescale 1ns / 1ps
// Nexys 4 DDR / Nexys A7-100T top level: USB-UART PHY plus the ray-tracing system.
// The host loads a scene, starts renders, and reads frames back over the UART (see uart_parser.v).
module top #(
    parameter integer mat_bytes          = 1+(3*4)+(3*4),                        // byte smoothness, Q16.16 emission[3], diffuse[3]
    parameter integer max_mat_count      = 16,
    parameter integer tri_bytes          = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, Q16.16 V0, E1, E2, N0, N1, N2
    parameter integer max_tri_count      = (2**11)-1,
    parameter integer node_bytes         = 4+4+4+4+(3*4)+(3*4),                  // int left, right, id, morton, Q16.16 min[3], max[3]
    parameter integer max_tree_depth     = 12,                                   // node address bits
    // Core clock, shared by uart_rx/uart_tx. 100 MHz runs straight from the board oscillator; any
    // other value comes from an MMCM (VCO 900 MHz, so 900 MHz / CLK_HZ must be a multiple of 0.125
    // between 1 and 128: 75, 60, 50 MHz...). Keep CLK_HZ / BAUD close to an integer for the UART:
    // 75 MHz / 3 Mbaud = 25 exactly; 50 MHz would be 16.67 (4% baud error, too much).
    parameter integer CLK_HZ             = 75_000_000,
    parameter integer BAUD               = 3_000_000,
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_address_bytes  = 2,
    parameter integer node_address_bytes = 2,
    parameter integer ray_slots          = 32,
    parameter integer ray_slot_bits      = 5,
    parameter integer fb_address_bits    = 14   // 16384-pixel frame buffer, e.g. 128x128
)(
    input  wire clk,
    input  wire rst,
    input  wire uart_rx,
    output wire uart_tx,
    output wire load_done,
    output wire busy
);
    // ---- core clock
    wire clk_sys, clk_locked;
    generate
        if (CLK_HZ == 100_000_000) begin : g_clk_direct
            assign clk_sys    = clk;
            assign clk_locked = 1'b1;
        end else begin : g_clk_mmcm
`ifndef VERILATOR
            wire clk_fb, clk_out;
            MMCME2_BASE #(
                .CLKIN1_PERIOD(10.0), .DIVCLK_DIVIDE(1), .CLKFBOUT_MULT_F(9.0),
                .CLKOUT0_DIVIDE_F(900.0e6 / CLK_HZ)
            ) mmcm (
                .CLKIN1(clk), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), .CLKFBOUTB(),
                .CLKOUT0(clk_out), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(),
                .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
                .LOCKED(clk_locked), .PWRDWN(1'b0), .RST(1'b0));
            BUFG clk_buf(.I(clk_out), .O(clk_sys));
`else
            initial $fatal(1, "top: CLK_HZ != 100 MHz needs the Xilinx MMCM; simulate with CLK_HZ = 100_000_000");
`endif
        end
    endgenerate

    // ---- reset: BTNC (asynchronous, bouncy) or MMCM not locked, synchronized to clk_sys, so
    // every register leaves reset on the same edge
    (* ASYNC_REG = "TRUE" *) reg [2:0] rst_sync = 3'b111;
    always @(posedge clk_sys) rst_sync <= {rst_sync[1:0], rst || !clk_locked};
    wire rst_sys = rst_sync[2];

    wire       rx_valid;
    wire [7:0] rx_data;
    uart_rx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_rx_inst(
        .clk(clk_sys), .rst(rst_sys), .uart_rx(uart_rx), .rx_valid(rx_valid), .rx_data(rx_data));

    wire       tx_start;
    wire [7:0] tx_data;
    wire       tx_ready;
    uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_tx_inst(
        .clk(clk_sys), .rst(rst_sys), .start(tx_start), .data(tx_data), .ready(tx_ready), .tx(uart_tx));

    wire [7:0] status;
    rt_system #(
        .mat_bytes(mat_bytes), .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes), .max_tri_count(max_tri_count),
        .node_bytes(node_bytes), .max_tree_depth(max_tree_depth),
        .mat_address_bytes(mat_address_bytes), .tri_address_bytes(tri_address_bytes),
        .node_address_bytes(node_address_bytes),
        .ray_slots(ray_slots), .ray_slot_bits(ray_slot_bits), .fb_address_bits(fb_address_bits)
    ) system (
        .clk(clk_sys), .rst(rst_sys),
        .rx_valid(rx_valid), .rx_data(rx_data),
        .tx_start(tx_start), .tx_data(tx_data), .tx_ready(tx_ready),
        .load_done(load_done), .render_busy(), .status(status), .cycles(),
        .box_steps(), .tri_steps(), .shadow_rays(), .primary_rays());

    // LED: scene loading / light-list build / render in progress
    assign busy = status[1];
endmodule
