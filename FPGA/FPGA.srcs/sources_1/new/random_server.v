`timescale 1ns / 1ps
// Global random stream for the stage engines (roadmap step 5): one xorshift32
// sequence, handed out one value per request in issue order. Requests that
// arrive in the same clock are served in port order (port 0 first) by chaining
// xorshift steps, so ready is always high. Each value comes back one clock
// after its request, on that port's random_value, matching the engine's random
// interface (random_latency = 1). Results therefore depend on the scheduling of
// the engines, which the frame testbenches allow for (roadmap decision 8).
// 'load' reseeds the stream (zero becomes 1); requests in that clock already
// draw from the new seed. The shifts are xorshift32's: seed_bytes must stay 4.
module random_server #(
    parameter integer seed_bytes      = 4,   // u32 random seed / random value
    parameter integer requester_count = 1
)(
    input  wire                                   clk,
    input  wire                                   rst,
    input  wire                                   load,
    input  wire [seed_bytes*8-1:0]                seed,

    input  wire [requester_count-1:0]             random_valid,
    output wire [requester_count-1:0]             random_ready,
    output reg  [requester_count*seed_bytes*8-1:0] random_value   // one clock after the request
);

    `include "xorshift.vh"

    localparam integer SEED_BITS = seed_bytes*8;

    assign random_ready = {requester_count{1'b1}};

    reg [SEED_BITS-1:0] state;
    reg [SEED_BITS-1:0] chain;
    reg [SEED_BITS-1:0] chained_values [0:requester_count-1];
    integer requester;
    always @* begin
        chain = load ? ((seed == 0) ? 1 : seed) : state;
        for (requester = 0; requester < requester_count; requester = requester + 1) begin
            if (random_valid[requester])
                chain = xorshift32_next(chain);
            chained_values[requester] = chain;
        end
    end

    integer output_index;
    always @(posedge clk) begin
        if (rst)
            state <= 1;
        else
            state <= chain;
        for (output_index = 0; output_index < requester_count; output_index = output_index + 1)
            if (random_valid[output_index])
                random_value[output_index*SEED_BITS +: SEED_BITS] <= chained_values[output_index];
    end

endmodule
