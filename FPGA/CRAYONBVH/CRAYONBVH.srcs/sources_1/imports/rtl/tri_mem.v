`timescale 1ns / 1ps
// Table store with a wide read port: one whole record per clock, which is
// what the II=1 pipelines need. One narrow bank per 32-bit word, synchronous
// read (1-cycle latency) so Vivado infers block RAM.
//
// [BVH] Generalised: the same module now holds three tables, each written
// straight from the packet parser's word stream:
//   tri_i  : NW = 9,  BASE = 0  -> V0, E1, E2                (intersect)
//   tri_s  : NW = 12, BASE = 9  -> N0, N1, N2, OFS          (shade)
//   node   : NW = 7,  BASE = 0  -> min, max, link           (BVH traversal)
// Bank i stores packet word BASE+i of every record; r_data word i is at [32*i +: 32].
//
// Triangle record (22 words, see packet_parser.v):
//   0- 2 V0   3- 5 E1   6- 8 E2   9-11 N0   12-14 N1   15-17 N2
//   18-20 OFS = normalize(E1 x E2) * 1e-4f      21 material id (u32)
module tri_mem #(
    parameter integer MAX_TRIANGLES = 128,    // depth (number of records)
    parameter integer AW            = 7,      // clog2(depth)
    parameter integer NW            = 15,     // words kept per record
    parameter integer BASE          = 0       // first packet word kept
)(
    input  wire           clk,
    input  wire           we,
    input  wire [AW-1:0]  w_tri,
    input  wire [4:0]     w_slot,             // word index inside the packet record
    input  wire [31:0]    w_data,
    input  wire [AW-1:0]  r_tri,
    output wire [32*NW-1:0] r_data
);
    genvar i;
    generate for (i = 0; i < NW; i = i + 1) begin : bank
        (* ram_style = "block" *) reg [31:0] mem [0:MAX_TRIANGLES-1];
        reg [31:0] q;
        always @(posedge clk) begin
            if (we && w_slot == BASE + i) mem[w_tri] <= w_data;
            q <= mem[r_tri];
        end
        assign r_data[32*i +: 32] = q;
    end endgenerate
endmodule
