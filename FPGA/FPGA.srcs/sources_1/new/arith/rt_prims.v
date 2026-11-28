`timescale 1ns / 1ps
// Shared building blocks for the ray-tracing accelerator.
//
// Timing convention used by every pipelined unit: an operand registered at cycle T is presented on
// a unit's input, and the unit's result register is valid at T + LAT. rt_mul has LAT = 4 (input
// register, DSP M register, DSP P register, one fabric register).

// Signed pipelined multiplier, full-width product, latency 4. Operands up to 25x18 map to one
// DSP48E1; wider operands are split across a DSP cascade by synthesis.
module rt_mul #(
    parameter integer WA = 18,
    parameter integer WB = 18
)(
    input  wire                     clk,
    input  wire signed [WA-1:0]     a,
    input  wire signed [WB-1:0]     b,
    output wire signed [WA+WB-1:0]  p
);
    reg signed [WA-1:0]    a_r;
    reg signed [WB-1:0]    b_r;
    reg signed [WA+WB-1:0] m_r, p_r, q_r;
    always @(posedge clk) begin
        a_r <= a;
        b_r <= b;
        m_r <= a_r * b_r;
        p_r <= m_r;
        q_r <= p_r;
    end
    assign p = q_r;
endmodule

// Data delay line (no reset; long delays become SRLs). N = 0 is a wire.
module rt_delay #(
    parameter integer W = 1,
    parameter integer N = 1
)(
    input  wire         clk,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    generate
        if (N == 0) begin : g_wire
            assign q = d;
        end else begin : g_shift
            reg [W-1:0] r [0:N-1];
            integer i;
            initial for (i = 0; i < N; i = i + 1) r[i] = {W{1'b0}};
            always @(posedge clk) begin
                r[0] <= d;
                for (i = 1; i < N; i = i + 1) r[i] <= r[i-1];
            end
            assign q = r[N-1];
        end
    endgenerate
endmodule

// Valid-bit delay line with synchronous reset, so a reset drops everything in flight
module rt_vdelay #(
    parameter integer N = 1
)(
    input  wire clk,
    input  wire rst,
    input  wire d,
    output wire q
);
    generate
        if (N == 0) begin : g_wire
            assign q = d;
        end else begin : g_shift
            reg [N-1:0] r;
            always @(posedge clk) begin
                if (rst) r <= {N{1'b0}};
                else if (N == 1) r <= d;
                else r <= {r[N-2:0], d};
            end
            assign q = r[N-1];
        end
    endgenerate
endmodule

// Round-robin arbiter: grants the first requester above the last grant, wrapping around.
// The priority mask is kept in a register, so the grant is an AND, an OR-reduce, a mux and one
// carry chain. `onehot` is meant for per-slot write enables (no decoder); `grant` is the encoded
// index, meant to be registered for reading slot state in the following cycle.
module rt_rr_arb #(
    parameter integer N  = 32,
    parameter integer SW = 5
)(
    input  wire          clk,
    input  wire          rst,
    input  wire [N-1:0]  req,
    input  wire          take,     // the grant is used this cycle (advances the pointer)
    output reg           any,
    output reg  [N-1:0]  onehot,
    output reg  [SW-1:0] grant
);
    reg [N-1:0] above;   // slots strictly above the last grant
    reg [N-1:0] masked, pick;
    // Requests are registered for timing (slot state -> request -> grant -> slot state would
    // otherwise be one cycle). The slot granted last cycle is masked out, because its registered
    // request predates the state change the grant caused. Callers must only leave a requesting
    // state through a grant, which holds for every user in this design.
    reg [N-1:0] req_r, taken_r;
    wire [N-1:0] req_q = req_r & ~taken_r;
    integer i, b;
    always @* begin
        masked = req_q & above;
        pick   = (|masked) ? masked : req_q;
        onehot = pick & (~pick + 1'b1);      // lowest set bit
        any    = |req_q;
        grant  = {SW{1'b0}};
        for (b = 0; b < SW; b = b + 1)
            for (i = 0; i < N; i = i + 1)
                if (((i >> b) & 1) == 1) grant[b] = grant[b] | onehot[i];
    end
    always @(posedge clk) begin
        if (rst) begin
            above   <= {N{1'b1}};
            req_r   <= {N{1'b0}};
            taken_r <= {N{1'b0}};
        end else begin
            req_r   <= req;
            taken_r <= (take && any) ? onehot : {N{1'b0}};
            if (take && any) above <= ~(onehot | (onehot - 1'b1));
        end
    end
endmodule
