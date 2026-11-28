`timescale 1ns / 1ps
// Everything except the UART bit-level PHY: protocol parser, scene memories, and the ray-tracing
// core, on a byte interface. top.v adds uart_rx/uart_tx; system-level tests drive bytes directly.
module rt_system #(
    parameter integer mat_bytes          = 1+(3*4)+(3*4),
    parameter integer max_mat_count      = 16,
    parameter integer tri_bytes          = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4),
    parameter integer max_tri_count      = (2**11)-1,
    parameter integer node_bytes         = 4+4+4+4+(3*4)+(3*4),
    parameter integer max_tree_depth     = 12,
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_address_bytes  = 2,
    parameter integer node_address_bytes = 2,
    parameter integer ray_slots          = 32,
    parameter integer ray_slot_bits      = 5,
    parameter integer fb_address_bits    = 14   // frame buffer holds 2^bits pixels
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    output wire        tx_start,
    output wire [7:0]  tx_data,
    input  wire        tx_ready,
    output wire        load_done,
    output wire        render_busy,
    output wire [7:0]  status,
    output wire [31:0] cycles,
    output wire [31:0] box_steps,
    output wire [31:0] tri_steps,
    output wire [31:0] shadow_rays,
    output wire [31:0] primary_rays
);
    localparam integer NAW = max_tree_depth;
    localparam integer TAW = $clog2(max_tri_count);
    localparam integer MAW = $clog2(max_mat_count);

    // ------------------------------------------------------------------ parser
    wire [mat_bytes*8-1:0]          mat_in, mat_out;
    wire [tri_bytes*8-1:0]          tri_in, tri_out;
    wire [node_bytes*8-1:0]         node_in, node_out;
    wire [mat_address_bytes*8-1:0]  p_mat_address;
    wire [tri_address_bytes*8-1:0]  p_tri_address;
    wire [node_address_bytes*8-1:0] p_node_address;
    wire [2:0]                      write_mat_tri_node;
    wire                            load_start, render_start;
    wire [node_address_bytes*8-1:0] node_count;
    wire [tri_address_bytes*8-1:0]  tri_count;
    wire [mat_address_bytes*8-1:0]  mat_count;
    wire [511:0]                    render_params;
    wire [fb_address_bits-1:0]      fb_raddr;
    wire [23:0]                     fb_rdata;
    wire [15:0]                     frame_pixels;

    uart_parser #(
        .mat_bytes(mat_bytes), .tri_bytes(tri_bytes), .node_bytes(node_bytes),
        .mat_address_bytes(mat_address_bytes), .tri_address_bytes(tri_address_bytes),
        .node_address_bytes(node_address_bytes), .fb_address_bits(fb_address_bits)
    ) parser (
        .clk(clk), .rst(rst), .rx_valid(rx_valid), .rx_data(rx_data),
        .tx_start(tx_start), .tx_data(tx_data), .tx_ready(tx_ready),
        .mat_in(mat_in), .tri_in(tri_in), .node_in(node_in),
        .mat_out(mat_out), .tri_out(tri_out), .node_out(node_out),
        .mat_address(p_mat_address), .tri_address(p_tri_address), .node_address(p_node_address),
        .write_mat_tri_node(write_mat_tri_node), .load_done(load_done),
        .load_start(load_start), .node_count(node_count), .tri_count(tri_count), .mat_count(mat_count),
        .render_start(render_start), .render_params(render_params),
        .fb_address(fb_raddr), .fb_data(fb_rdata), .frame_pixels(frame_pixels),
        .status(status), .cycles(cycles));

    // ------------------------------------------------------------------ scene memories
    // The core owns node ports A/B and triangle port A during a render; the loader otherwise.
    wire [NAW-1:0] c_node_a, c_node_b;
    wire [TAW-1:0] c_tri_a, c_tri_b;
    wire [node_bytes*8-1:0] node_out_b;
    wire [tri_bytes*8-1:0]  tri_out_b;

    bvh_mem #(.node_bytes(node_bytes), .max_tree_depth(max_tree_depth)) node_mem(
        .clk(clk), .node_in(node_in), .writing(write_mat_tri_node[0] && !render_busy),
        .address(render_busy ? c_node_a : p_node_address[NAW-1:0]), .node_out(node_out),
        .address_b(c_node_b), .node_out_b(node_out_b));

    tri_mem #(.tri_bytes(tri_bytes), .max_tri_count(max_tri_count)) triangle_mem(
        .clk(clk), .tri_in(tri_in), .writing(write_mat_tri_node[1] && !render_busy),
        .address(render_busy ? c_tri_a : p_tri_address[TAW-1:0]), .tri_out(tri_out),
        .address_b(c_tri_b), .tri_out_b(tri_out_b));

    mat_mem #(.mat_bytes(mat_bytes), .max_mat_count(max_mat_count)) material_mem(
        .clk(clk), .mat_in(mat_in), .writing(write_mat_tri_node[2]),
        .address(p_mat_address[MAW-1:0]), .mat_out(mat_out));

    wire [15:0] node_count16 = node_count;
    wire [15:0] tri_count16  = tri_count;
    wire [7:0]  mat_waddr8   = p_mat_address;

    // ------------------------------------------------------------------ accelerator
    rt_core #(.NS(ray_slots), .SW(ray_slot_bits), .NAW(NAW), .TAW(TAW), .LAW(TAW),
              .FBAW(fb_address_bits), .NM(max_mat_count)) core(
        .clk(clk), .rst(rst),
        .load_start(load_start), .load_done(load_done),
        .node_count(node_count16), .tri_count(tri_count16),
        .mat_we(write_mat_tri_node[2]), .mat_waddr(mat_waddr8),
        .mat_wdata(mat_in),
        .render_start(render_start), .render_params(render_params),
        .node_addr_a(c_node_a), .node_addr_b(c_node_b), .node_a(node_out), .node_b(node_out_b),
        .tri_addr_a(c_tri_a), .tri_a(tri_out), .tri_addr_b(c_tri_b), .tri_b(tri_out_b),
        .fb_raddr(fb_raddr), .fb_rdata(fb_rdata),
        .render_busy(render_busy), .status(status), .cycles(cycles), .frame_pixels(frame_pixels),
        .box_steps(box_steps), .tri_steps(tri_steps), .shadow_rays(shadow_rays), .primary_rays(primary_rays));
endmodule
