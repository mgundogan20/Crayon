`timescale 1ns / 1ps
// Queue of ray slots between stage engines (roadmap step 5). Each entry is
// {slot, entry PC}: the consumer engine starts that slot at that program entry.
// The FIFO holds ray_slot_count entries. A slot is in exactly one place at a
// time, so a queue can always take every slot, and a push never waits on a full
// queue.
//
// Producers: producer_count valid/ready ports, merged round-robin, one push per
// clock (a producer's ready is its grant). The consumer side is a plain
// valid/ready port that matches the engine's start port; the head entry is read
// combinationally.
//
// initialize_full = 1 makes this the free list: after reset it hands out
// slots 0 .. ray_slot_count-1 (with entry initial_entry) before any pushed entry.
module slot_queue #(
    parameter integer ray_slot_count  = 64,
    parameter integer program_depth   = 256,
    parameter integer producer_count  = 1,
    parameter integer initialize_full = 0,
    parameter integer initial_entry   = 0
)(
    input  wire                                                   clk,
    input  wire                                                   rst,

    input  wire [producer_count-1:0]                              producer_valid,
    output reg  [producer_count-1:0]                              producer_ready,
    input  wire [producer_count*$clog2(ray_slot_count)-1:0]       producer_slot,
    input  wire [producer_count*$clog2(program_depth)-1:0]        producer_entry,

    output wire                                                   consumer_valid,
    input  wire                                                   consumer_ready,
    output wire [$clog2(ray_slot_count)-1:0]                      consumer_slot,
    output wire [$clog2(program_depth)-1:0]                       consumer_entry,

    output wire [$clog2(ray_slot_count):0]                        occupancy   // entries held (for tbs and tuning)
);

    localparam integer SLOT_BITS     = $clog2(ray_slot_count);
    localparam integer PC_BITS       = $clog2(program_depth);
    localparam integer PRODUCER_BITS = (producer_count > 1) ? $clog2(producer_count) : 1;

    (* ram_style = "distributed" *) reg [SLOT_BITS+PC_BITS-1:0] memory [0:ray_slot_count-1];
    reg [SLOT_BITS-1:0] write_pointer, read_pointer;
    reg [SLOT_BITS:0]   count;         // pushed entries held
    reg [SLOT_BITS:0]   fresh_next;    // free list: next never-used slot (ray_slot_count = none left)

    wire fresh_available = initialize_full && fresh_next < ray_slot_count;
    wire full            = count == ray_slot_count;

    assign consumer_valid = fresh_available || count != 0;
    assign consumer_slot  = fresh_available ? fresh_next[SLOT_BITS-1:0] : memory[read_pointer][PC_BITS +: SLOT_BITS];
    assign consumer_entry = fresh_available ? initial_entry[PC_BITS-1:0] : memory[read_pointer][0 +: PC_BITS];
    assign occupancy      = count + (initialize_full ? ray_slot_count - fresh_next : 0);

    // Round-robin grant among the valid producers
    reg [PRODUCER_BITS-1:0] round_robin;
    reg                     grant_valid;
    reg [PRODUCER_BITS-1:0] granted;
    integer offset;
    always @* begin
        grant_valid    = 1'b0;
        granted        = 0;
        producer_ready = 0;
        for (offset = producer_count - 1; offset >= 0; offset = offset - 1)
            if (producer_valid[(round_robin + offset) % producer_count]) begin
                grant_valid = 1'b1;
                granted     = (round_robin + offset) % producer_count;
            end
        if (grant_valid && !full)
            producer_ready[granted] = 1'b1;
    end

    wire push = grant_valid && !full;
    wire pop  = consumer_valid && consumer_ready;

    always @(posedge clk) begin
        if (rst) begin
            write_pointer <= 0;
            read_pointer  <= 0;
            count         <= 0;
            fresh_next    <= 0;
            round_robin   <= 0;
        end else begin
            if (push) begin
                memory[write_pointer] <= {producer_slot[granted*SLOT_BITS +: SLOT_BITS],
                                          producer_entry[granted*PC_BITS +: PC_BITS]};
                write_pointer <= write_pointer + 1'b1;
                round_robin   <= (granted + 1) % producer_count;
            end
            if (pop) begin
                if (fresh_available)
                    fresh_next <= fresh_next + 1'b1;
                else
                    read_pointer <= read_pointer + 1'b1;
            end
            count <= count + push - (pop && !fresh_available);
        end
    end

    // synthesis translate_off
    always @(posedge clk)
        if (!rst && grant_valid && full)
            $display("ERROR: slot_queue %m: push to a full queue at %t (a slot is in two places)", $time);
    // synthesis translate_on

endmodule
