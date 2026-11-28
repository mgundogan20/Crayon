`timescale 1ns / 1ps
// Accumulating frame buffer: N samples per pixel are summed on the chip, and the frame is read
// back once as the rounded average.
//
//   Write side (during a render): the scheduler writes each finished pixel's 8-bit {B, G, R}.
//   On the first pass the value is stored; on later passes it is added to the stored sums
//   (read-modify-write, 3 clocks). Each pixel is written once per pass and passes run one after
//   another, so the same address never has two writes in flight.
//   Read side (READ_FRAME): avg = (sum + N/2) / N per channel, as FpgaExport.AverageSamples.
//   The division is a multiply by recip = ceil(2^24 / N): exact for every sum <= 255 N when
//   2 <= N <= 256 (checked exhaustively); N = 1 bypasses it. Latency: 5 clocks from raddr.
//
// One block RAM read port serves both sides: the accumulator while a render runs (render_active),
// the UART otherwise. 16 bits per channel holds 256 samples of 255.
module rt_frame_accum #(
    parameter integer AW = 14
)(
    input  wire          clk,
    input  wire          render_active,   // read port belongs to the accumulator
    input  wire          first_pass,      // store instead of add
    input  wire          we,
    input  wire [AW-1:0] waddr,
    input  wire [23:0]   wdata,           // {B, G, R}
    output wire          idle,            // no accumulate in flight

    input  wire [8:0]    samples,         // N, 1..256
    input  wire [23:0]   recip,           // ceil(2^24 / N) for N >= 2
    input  wire [AW-1:0] raddr,
    output reg  [23:0]   rdata            // averaged {B, G, R}
);
    (* ram_style = "block" *) reg [47:0] memory [0:(1<<AW)-1];
    integer i;
    initial for (i = 0; i < (1<<AW); i = i + 1) memory[i] = 48'd0;

    // ---- shared read port (2 clocks, like rt_dpram)
    wire [AW-1:0] mem_raddr = render_active ? waddr : raddr;
    reg  [47:0]   read_r, read_q;
    always @(posedge clk) begin
        read_r <= memory[mem_raddr];
        read_q <= read_r;
    end

    // ---- accumulate: issue (read) -> wait -> add -> write
    reg          a1_v, a2_v, w_v;
    reg [AW-1:0] a1_addr, a2_addr, w_addr;
    reg [23:0]   a1_rgb, a2_rgb;
    reg          a1_first, a2_first;
    reg [47:0]   w_data;
    always @(posedge clk) begin
        a1_v <= we;           a1_addr <= waddr;   a1_rgb <= wdata; a1_first <= first_pass;
        a2_v <= a1_v;         a2_addr <= a1_addr; a2_rgb <= a1_rgb; a2_first <= a1_first;
        w_v  <= a2_v;         w_addr  <= a2_addr;
        w_data <= a2_first
            ? {8'd0, a2_rgb[23:16], 8'd0, a2_rgb[15:8], 8'd0, a2_rgb[7:0]}
            : {read_q[47:32] + a2_rgb[23:16], read_q[31:16] + a2_rgb[15:8], read_q[15:0] + a2_rgb[7:0]};
        if (w_v) memory[w_addr] <= w_data;
    end
    assign idle = !we && !a1_v && !a2_v && !w_v;

    // ---- readout: (sum + N/2) * recip >> 24, one DSP per channel
    wire [7:0]  half = samples[8:1];
    reg  [16:0] x0, x1, x2;
    reg  [40:0] p0, p1, p2;
    reg  [7:0]  o0, o1, o2;
    reg         one_r, one_rr;
    always @(posedge clk) begin
        x0 <= read_q[15:0]  + half;
        x1 <= read_q[31:16] + half;
        x2 <= read_q[47:32] + half;
        one_r <= samples == 9'd1;
        p0 <= x0 * recip;
        p1 <= x1 * recip;
        p2 <= x2 * recip;
        o0 <= x0[7:0];
        o1 <= x1[7:0];
        o2 <= x2[7:0];
        one_rr <= one_r;
        rdata <= one_rr ? {o2, o1, o0} : {p2[31:24], p1[31:24], p0[31:24]};
    end
endmodule
