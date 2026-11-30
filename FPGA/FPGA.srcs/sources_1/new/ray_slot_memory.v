`timescale 1ns / 1ps
// Ray slot memory (roadmap step 5): slot_field_count float3 fields per ray slot.
//
// Reads: one private copy of the whole memory per reader (engine), so a read
// never waits. Ready is always high, and the data comes slot_read_latency = 1
// clock after the request.
//
// Writes: one shared write port, which updates every copy. Each writer (engine)
// has a small FIFO that holds its SSTOREs and its EXITs in issue order. Writes at
// the FIFO heads are granted round-robin, one per clock. An EXIT leaves on the
// writer's exit output only when it reaches its FIFO's head, so every write the
// slot made before it has already landed in all copies. The next engine therefore
// always reads the new values.
//
// Writer ports follow the engine's interface rule: `*_ready` high in clock S
// means a request in clock S+1 is accepted. The engine issues at most one SSTORE
// or EXIT per clock. Exit outputs are plain valid/ready (they go to a queue).
//
// A slot is in exactly one engine or queue at a time, so two engines never
// access the same slot in the same clock.
module ray_slot_memory #(
    parameter integer vector_bytes     = 3*4,   // float3 x, y, z (x in the low bytes)
    parameter integer ray_slot_count   = 64,
    parameter integer slot_field_count = 16,
    parameter integer queue_count      = 8,     // exit codes per engine (the engine's queue_count)
    parameter integer writer_count     = 1,
    parameter integer reader_count     = 1,
    parameter integer writer_depth     = 4      // entries per writer FIFO (at least 2)
)(
    input  wire                                                   clk,
    input  wire                                                   rst,

    // Writers: the engines' slot write and exit ports
    input  wire [writer_count-1:0]                                write_valid,
    output wire [writer_count-1:0]                                write_ready,
    input  wire [writer_count*$clog2(ray_slot_count)-1:0]         write_slot,
    input  wire [writer_count*$clog2(slot_field_count)-1:0]       write_field,
    input  wire [writer_count*vector_bytes*8-1:0]                 write_data,
    input  wire [writer_count-1:0]                                exit_valid,
    output wire [writer_count-1:0]                                exit_ready,
    input  wire [writer_count*$clog2(ray_slot_count)-1:0]         exit_slot,
    input  wire [writer_count*$clog2(queue_count)-1:0]            exit_queue,

    // Exits, in order behind their writes (to the queues)
    output wire [writer_count-1:0]                                exit_out_valid,
    input  wire [writer_count-1:0]                                exit_out_ready,
    output wire [writer_count*$clog2(ray_slot_count)-1:0]         exit_out_slot,
    output wire [writer_count*$clog2(queue_count)-1:0]            exit_out_queue,

    // Readers: the engines' slot read ports
    input  wire [reader_count-1:0]                                read_valid,
    output wire [reader_count-1:0]                                read_ready,
    input  wire [reader_count*$clog2(ray_slot_count)-1:0]         read_slot,
    input  wire [reader_count*$clog2(slot_field_count)-1:0]       read_field,
    output wire [reader_count*vector_bytes*8-1:0]                 read_data
);

    localparam integer VECTOR_BITS  = vector_bytes*8;
    localparam integer SLOT_BITS    = $clog2(ray_slot_count);
    localparam integer FIELD_BITS   = $clog2(slot_field_count);
    localparam integer QUEUE_BITS   = $clog2(queue_count);
    localparam integer ADDRESS_BITS = SLOT_BITS + FIELD_BITS;
    localparam integer WRITER_BITS  = (writer_count > 1) ? $clog2(writer_count) : 1;
    localparam integer DEPTH_BITS   = $clog2(writer_depth);
    // FIFO entry: {is_exit, slot, field, data}; an exit keeps its queue in the low data bits
    localparam integer ENTRY_BITS   = 1 + SLOT_BITS + FIELD_BITS + VECTOR_BITS;

    // synthesis translate_off
    initial begin
        if ((1 << SLOT_BITS) != ray_slot_count || (1 << FIELD_BITS) != slot_field_count
            || (1 << DEPTH_BITS) != writer_depth || writer_depth < 2)
            $display("ERROR: ray_slot_memory: ray_slot_count, slot_field_count and writer_depth must be powers of two (writer_depth >= 2)");
    end
    // synthesis translate_on

    // ---- writer FIFOs ------------------------------------------------------------------
    wire [writer_count-1:0]   head_valid;
    wire [writer_count-1:0]   head_is_exit;
    wire [ENTRY_BITS-1:0]     head_entry [0:writer_count-1];
    reg  [writer_count-1:0]   head_pop;

    genvar writer;
    generate
        for (writer = 0; writer < writer_count; writer = writer + 1) begin : writer_fifo
            (* ram_style = "distributed" *) reg [ENTRY_BITS-1:0] entries [0:writer_depth-1];
            reg [DEPTH_BITS-1:0] write_pointer, read_pointer;
            reg [DEPTH_BITS:0]   count;

            wire push_write = write_valid[writer];
            wire push_exit  = exit_valid[writer];
            wire push       = push_write || push_exit;
            // Room for a request two clocks from now (stage_engine's ready contract: a request
            // selected in the previous clock may still arrive in the next), counting the one arriving now
            assign write_ready[writer] = count + push + 1 < writer_depth;
            assign exit_ready[writer]  = write_ready[writer];

            assign head_valid[writer]   = count != 0;
            assign head_entry[writer]   = entries[read_pointer];
            assign head_is_exit[writer] = head_valid[writer] && entries[read_pointer][ENTRY_BITS-1];

            assign exit_out_valid[writer] = head_is_exit[writer];
            assign exit_out_slot[writer*SLOT_BITS +: SLOT_BITS]
                = entries[read_pointer][FIELD_BITS + VECTOR_BITS +: SLOT_BITS];
            assign exit_out_queue[writer*QUEUE_BITS +: QUEUE_BITS] = entries[read_pointer][0 +: QUEUE_BITS];

            always @(posedge clk) begin
                if (rst) begin
                    write_pointer <= 0;
                    read_pointer  <= 0;
                    count         <= 0;
                end else begin
                    if (push) begin
                        entries[write_pointer] <= push_exit
                            ? {1'b1, exit_slot[writer*SLOT_BITS +: SLOT_BITS], {FIELD_BITS{1'b0}},
                               {(VECTOR_BITS - QUEUE_BITS){1'b0}}, exit_queue[writer*QUEUE_BITS +: QUEUE_BITS]}
                            : {1'b0, write_slot[writer*SLOT_BITS +: SLOT_BITS], write_field[writer*FIELD_BITS +: FIELD_BITS],
                               write_data[writer*VECTOR_BITS +: VECTOR_BITS]};
                        write_pointer <= write_pointer + 1'b1;
                    end
                    if (head_pop[writer])
                        read_pointer <= read_pointer + 1'b1;
                    count <= count + push - head_pop[writer];
                end
            end

            // synthesis translate_off
            always @(posedge clk)
                if (!rst && push && count == writer_depth)
                    $display("ERROR: ray_slot_memory %m: writer FIFO overflow at %t", $time);
                else if (!rst && push_write && push_exit)
                    $display("ERROR: ray_slot_memory %m: a write and an exit in the same clock at %t", $time);
            // synthesis translate_on
        end
    endgenerate

    // ---- shared write port: round-robin over the heads that hold a write -------------
    reg [WRITER_BITS-1:0] round_robin;
    reg                   port_valid;
    reg [WRITER_BITS-1:0] port_writer;
    integer offset, pop_index;
    always @* begin
        port_valid  = 1'b0;
        port_writer = 0;
        for (offset = writer_count - 1; offset >= 0; offset = offset - 1)
            if (head_valid[(round_robin + offset) % writer_count] && !head_is_exit[(round_robin + offset) % writer_count]) begin
                port_valid  = 1'b1;
                port_writer = (round_robin + offset) % writer_count;
            end
        for (pop_index = 0; pop_index < writer_count; pop_index = pop_index + 1)
            head_pop[pop_index] = (head_is_exit[pop_index] && exit_out_ready[pop_index])
                               || (port_valid && port_writer == pop_index);
    end

    wire [ENTRY_BITS-1:0]   port_entry   = head_entry[port_writer];
    wire [ADDRESS_BITS-1:0] port_address = port_entry[VECTOR_BITS +: ADDRESS_BITS];   // {slot, field}
    wire [VECTOR_BITS-1:0]  port_data    = port_entry[0 +: VECTOR_BITS];

    always @(posedge clk)
        if (rst)
            round_robin <= 0;
        else if (port_valid)
            round_robin <= (port_writer + 1) % writer_count;

    // ---- read copies --------------------------------------------------------------------
    genvar reader;
    generate
        for (reader = 0; reader < reader_count; reader = reader + 1) begin : read_copy
            (* ram_style = "block" *) reg [VECTOR_BITS-1:0] fields [0:ray_slot_count*slot_field_count-1];
            reg [VECTOR_BITS-1:0] data;
            integer clear_index;
            initial
                for (clear_index = 0; clear_index < ray_slot_count*slot_field_count; clear_index = clear_index + 1)
                    fields[clear_index] = 0;

            always @(posedge clk) begin
                if (port_valid)
                    fields[port_address] <= port_data;
                if (read_valid[reader])
                    data <= fields[{read_slot[reader*SLOT_BITS +: SLOT_BITS], read_field[reader*FIELD_BITS +: FIELD_BITS]}];
            end
            assign read_data[reader*VECTOR_BITS +: VECTOR_BITS] = data;
            assign read_ready[reader] = 1'b1;
        end
    endgenerate

endmodule
