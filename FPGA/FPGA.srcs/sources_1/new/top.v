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
    parameter integer CLK_HZ             = 100_000_000, // shared by uart_rx/uart_tx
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
    wire       rx_valid;
    wire [7:0] rx_data;
    uart_rx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_rx_inst(
        .clk(clk), .rst(rst), .uart_rx(uart_rx), .rx_valid(rx_valid), .rx_data(rx_data));

    wire       tx_start;
    wire [7:0] tx_data;
    wire       tx_ready;
    uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_tx_inst(
        .clk(clk), .rst(rst), .start(tx_start), .data(tx_data), .ready(tx_ready), .tx(uart_tx));

    wire [7:0] status;
    rt_system #(
        .mat_bytes(mat_bytes), .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes), .max_tri_count(max_tri_count),
        .node_bytes(node_bytes), .max_tree_depth(max_tree_depth),
        .mat_address_bytes(mat_address_bytes), .tri_address_bytes(tri_address_bytes),
        .node_address_bytes(node_address_bytes),
        .ray_slots(ray_slots), .ray_slot_bits(ray_slot_bits), .fb_address_bits(fb_address_bits)
    ) system (
        .clk(clk), .rst(rst),
        .rx_valid(rx_valid), .rx_data(rx_data),
        .tx_start(tx_start), .tx_data(tx_data), .tx_ready(tx_ready),
        .load_done(load_done), .render_busy(), .status(status), .cycles(),
        .box_steps(), .tri_steps(), .shadow_rays(), .primary_rays());

    // LED: scene loading / light-list build / render in progress
    assign busy = status[1];
endmodule
