`timescale 1ns / 1ps
// Per-slot traversal stacks for the Box engines (roadmap step 5): stack_depth
// entries of {node, entry distance} per ray slot, in one true dual-port block
// RAM. The stack pointers are registers. Two engine ports, A and B (the second
// Box engine; tie its valids low when there is only one), each matching the
// engine's stack interface:
//   push        stores {node, distance}. With push_reset (PUSH.reset) the stack
//               is emptied first, so a new traversal never sees leftovers (an
//               any-hit traversal can end with entries still on the stack).
//   pop         returns the top entry one clock later, or pop_empty when the
//               stack was empty (the data is then meaningless; the engine
//               writes nothing for an empty pop).
// Ready is always high. Each port takes one push or pop per clock and uses its
// own side of the RAM. The two ports always work on different slots (a slot is
// in one engine at a time), so their pointer updates never collide.
// A push to a full stack is dropped (simulation prints an ERROR); the C# tracer
// has the same fixed 64-entry stack.
module stack_memory #(
    parameter integer float_bytes    = 4,    // IEEE-754 single; also the node index width
    parameter integer ray_slot_count = 64,
    parameter integer stack_depth    = 64
)(
    input  wire                              clk,
    input  wire                              rst,

    // Port A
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
    output reg                               pop_empty,

    // Port B
    input  wire                              push_valid_b,
    output wire                              push_ready_b,
    input  wire [$clog2(ray_slot_count)-1:0] push_slot_b,
    input  wire [float_bytes*8-1:0]          push_node_b,
    input  wire [float_bytes*8-1:0]          push_distance_b,
    input  wire                              push_reset_b,

    input  wire                              pop_valid_b,
    output wire                              pop_ready_b,
    input  wire [$clog2(ray_slot_count)-1:0] pop_slot_b,
    output wire [float_bytes*8-1:0]          pop_node_b,
    output wire [float_bytes*8-1:0]          pop_distance_b,
    output reg                               pop_empty_b
);

    localparam integer FLOAT_BITS  = float_bytes*8;
    localparam integer SLOT_BITS   = $clog2(ray_slot_count);
    localparam integer INDEX_BITS  = $clog2(stack_depth);

    assign push_ready   = 1'b1;
    assign pop_ready    = 1'b1;
    assign push_ready_b = 1'b1;
    assign pop_ready_b  = 1'b1;

    (* ram_style = "block" *) reg [2*FLOAT_BITS-1:0] entries [0:ray_slot_count*stack_depth-1];
    reg [INDEX_BITS:0]     pointer [0:ray_slot_count-1];   // entries on each slot's stack
    reg [2*FLOAT_BITS-1:0] popped, popped_b;

    assign pop_node       = popped[FLOAT_BITS +: FLOAT_BITS];
    assign pop_distance   = popped[0 +: FLOAT_BITS];
    assign pop_node_b     = popped_b[FLOAT_BITS +: FLOAT_BITS];
    assign pop_distance_b = popped_b[0 +: FLOAT_BITS];

    wire [INDEX_BITS:0] push_index   = push_reset ? 0 : pointer[push_slot];
    wire                push_fits    = push_index < stack_depth;
    wire [INDEX_BITS:0] pop_index    = pointer[pop_slot];
    wire [INDEX_BITS:0] push_index_b = push_reset_b ? 0 : pointer[push_slot_b];
    wire                push_fits_b  = push_index_b < stack_depth;
    wire [INDEX_BITS:0] pop_index_b  = pointer[pop_slot_b];

    integer reset_index;
    always @(posedge clk) begin
        if (rst) begin
            for (reset_index = 0; reset_index < ray_slot_count; reset_index = reset_index + 1)
                pointer[reset_index] <= 0;
            pop_empty   <= 1'b0;
            pop_empty_b <= 1'b0;
        end else begin
            if (push_valid && push_fits)
                pointer[push_slot] <= push_index + 1'b1;
            if (pop_valid) begin
                pop_empty <= pop_index == 0;
                if (pop_index != 0)
                    pointer[pop_slot] <= pop_index - 1'b1;
            end
            if (push_valid_b && push_fits_b)
                pointer[push_slot_b] <= push_index_b + 1'b1;
            if (pop_valid_b) begin
                pop_empty_b <= pop_index_b == 0;
                if (pop_index_b != 0)
                    pointer[pop_slot_b] <= pop_index_b - 1'b1;
            end
        end
    end

    // Block RAM: one side per port, one address per port and clock (the push address
    // when pushing, otherwise the pop address), write-else-read. Kept out of the reset
    // branch so it maps to the RAM.
    wire [INDEX_BITS-1:0] read_index   = pop_index[INDEX_BITS-1:0] - 1'b1;
    wire [INDEX_BITS-1:0] read_index_b = pop_index_b[INDEX_BITS-1:0] - 1'b1;
    wire                  write_a      = push_valid && push_fits;
    wire                  write_b      = push_valid_b && push_fits_b;
    wire [SLOT_BITS+INDEX_BITS-1:0] address_a = write_a ? {push_slot, push_index[INDEX_BITS-1:0]}
                                                        : {pop_slot, read_index};
    wire [SLOT_BITS+INDEX_BITS-1:0] address_b = write_b ? {push_slot_b, push_index_b[INDEX_BITS-1:0]}
                                                        : {pop_slot_b, read_index_b};
    always @(posedge clk) begin
        if (write_a || pop_valid) begin
            if (write_a)
                entries[address_a] <= {push_node, push_distance};
            else
                popped <= entries[address_a];
        end
    end
    always @(posedge clk) begin
        if (write_b || pop_valid_b) begin
            if (write_b)
                entries[address_b] <= {push_node_b, push_distance_b};
            else
                popped_b <= entries[address_b];
        end
    end

    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && push_valid && !push_fits)
            $display("ERROR: stack_memory %m: stack overflow on slot %0d at %t", push_slot, $time);
        if (!rst && push_valid_b && !push_fits_b)
            $display("ERROR: stack_memory %m: stack overflow on slot %0d at %t", push_slot_b, $time);
        if (!rst && push_valid && pop_valid)
            $display("ERROR: stack_memory %m: push and pop on port A in the same clock at %t", $time);
        if (!rst && push_valid_b && pop_valid_b)
            $display("ERROR: stack_memory %m: push and pop on port B in the same clock at %t", $time);
        if (!rst && (push_valid || pop_valid) && (push_valid_b || pop_valid_b)
            && (push_valid ? push_slot : pop_slot) == (push_valid_b ? push_slot_b : pop_slot_b))
            $display("ERROR: stack_memory %m: both ports on slot %0d at %t", push_valid ? push_slot : pop_slot, $time);
    end
    // synthesis translate_on

endmodule
