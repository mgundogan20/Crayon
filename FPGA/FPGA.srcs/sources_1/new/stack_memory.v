`timescale 1ns / 1ps
// Per-slot traversal stacks for the Box engine (roadmap step 5): stack_depth
// entries of {node, entry distance} per ray slot, in one block RAM. The stack
// pointers are registers. Ports match the engine's stack interface:
//   push        stores {node, distance}. With push_reset (PUSH.reset) the stack
//               is emptied first, so a new traversal never sees leftovers (an
//               any-hit traversal can end with entries still on the stack).
//   pop         returns the top entry one clock later, or pop_empty when the
//               stack was empty (the data is then meaningless; the engine
//               writes nothing for an empty pop).
// Ready is always high; one push or pop per clock (one engine owns the stack).
// A push to a full stack is dropped (simulation prints an ERROR); the C# tracer
// has the same fixed 64-entry stack.
module stack_memory #(
    parameter integer float_bytes    = 4,    // IEEE-754 single; also the node index width
    parameter integer ray_slot_count = 64,
    parameter integer stack_depth    = 64
)(
    input  wire                              clk,
    input  wire                              rst,

    input  wire                              push_valid,
    output wire                              push_ready,
    input  wire [$clog2(ray_slot_count)-1:0] push_slot,
    input  wire [float_bytes*8-1:0]          push_node,
    input  wire [float_bytes*8-1:0]          push_distance,
    input  wire                              push_reset,

    input  wire                              pop_valid,
    output wire                              pop_ready,
    input  wire [$clog2(ray_slot_count)-1:0] pop_slot,
    output wire [float_bytes*8-1:0]          pop_node,       // one clock after the request
    output wire [float_bytes*8-1:0]          pop_distance,
    output reg                               pop_empty
);

    localparam integer FLOAT_BITS  = float_bytes*8;
    localparam integer SLOT_BITS   = $clog2(ray_slot_count);
    localparam integer INDEX_BITS  = $clog2(stack_depth);

    assign push_ready = 1'b1;
    assign pop_ready  = 1'b1;

    (* ram_style = "block" *) reg [2*FLOAT_BITS-1:0] entries [0:ray_slot_count*stack_depth-1];
    reg [INDEX_BITS:0]   pointer [0:ray_slot_count-1];   // entries on each slot's stack
    reg [2*FLOAT_BITS-1:0] popped;

    assign pop_node     = popped[FLOAT_BITS +: FLOAT_BITS];
    assign pop_distance = popped[0 +: FLOAT_BITS];

    wire [INDEX_BITS:0] push_index = push_reset ? 0 : pointer[push_slot];
    wire                push_fits  = push_index < stack_depth;
    wire [INDEX_BITS:0] pop_index  = pointer[pop_slot];

    integer reset_index;
    always @(posedge clk) begin
        if (rst) begin
            for (reset_index = 0; reset_index < ray_slot_count; reset_index = reset_index + 1)
                pointer[reset_index] <= 0;
            pop_empty <= 1'b0;
        end else begin
            if (push_valid && push_fits) begin
                entries[{push_slot, push_index[INDEX_BITS-1:0]}] <= {push_node, push_distance};
                pointer[push_slot] <= push_index + 1'b1;
            end
            if (pop_valid) begin
                pop_empty <= pop_index == 0;
                if (pop_index != 0)
                    pointer[pop_slot] <= pop_index - 1'b1;
            end
        end
    end

    // Block RAM read port (kept out of the reset branch so it maps to the RAM's output register)
    wire [INDEX_BITS-1:0] read_index = pop_index[INDEX_BITS-1:0] - 1'b1;
    always @(posedge clk)
        if (pop_valid)
            popped <= entries[{pop_slot, read_index}];

    // synthesis translate_off
    always @(posedge clk)
        if (!rst && push_valid && !push_fits)
            $display("ERROR: stack_memory %m: stack overflow on slot %0d at %t", push_slot, $time);
        else if (!rst && push_valid && pop_valid)
            $display("ERROR: stack_memory %m: push and pop in the same clock at %t", $time);
    // synthesis translate_on

endmodule
