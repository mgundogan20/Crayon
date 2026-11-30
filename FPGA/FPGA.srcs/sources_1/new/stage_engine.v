`timescale 1ns / 1ps
// Multithreaded microcoded stage engine (roadmap step 4). Runs one microcode
// program (FPGA/microcode/*.asm, ISA in microcode_isa.vh) on up to
// context_count contexts at once. Each context works for one ray slot: started
// with {slot, entry PC}, it runs until EXIT hands the slot to a queue.
//
// Issue, one instruction per clock:
//   select (clock S)   pick a ready context round-robin. Ready: its prefetched
//                      instruction's register sources, destination and flag are
//                      not busy, its write-back clock is free in the reservation
//                      table, and the interface it needs is ready (busy/state
//                      checks registered one clock ahead, reservation and interface
//                      checked live). All bookkeeping (busy bits, reservation, PC,
//                      branch) happens here.
//   read   (clock S+1) read the operands (register file, record buffer, constants,
//                      uniforms; swizzle, negate) into the operand registers.
//   issue  (clock S+2) send the operation to its unit: the tagged Floating-Point
//                      IPs, the one-clock ALU, a compare (flag written at the end
//                      of S+2) or an interface port. The operand registers keep the
//                      LUTRAM read and the ALU/compare logic in separate clocks.
//   fetch              a context whose instruction was taken fetches its next one
//                      (decoding its reservation mask, interface port and write
//                      flags); one fetch per clock. With the registered part of the
//                      readiness (see select below) a context issues at most every
//                      third clock, and the other contexts fill the gaps.
// A register result is written in clock S+2+latency (ALU 1, IPs per
// float_latencies.vh, interfaces per their parameter). The reservation table
// lets only one result use the single register-file write port per clock. IP
// results find their register through the tag {mask, register, context} that
// travels on tuser; interface results through a delay line of the same length.
//
// Interface ports (all but start): `*_ready` high in clock S means a request in
// clock S+2 is accepted (a request selected in S-1 may still arrive in S+1); results come back exactly `*_latency` clocks after the
// request. start is a plain valid/ready handshake. Only one LOAD is in flight per
// engine; its record arrives after load_latency and is copied into the
// context's record buffer one row (3 words) per clock, while other contexts run.
module stage_engine #(
    parameter integer float_bytes       = 4,                      // IEEE-754 single
    parameter integer vector_bytes      = 3*4,                    // float3 x, y, z (x in the low bytes)
    parameter integer tag_bytes         = 2,                      // tuser tag on the *_tagged IPs
    parameter integer record_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // widest record this engine loads
    parameter integer ray_slot_count    = 32,
    parameter integer context_count     = 8,
    parameter integer program_depth     = 256,
    parameter         program_file      = "triangle_program.mem",
    parameter         constant_file     = "triangle_constants.mem",
    parameter integer has_divider       = 1,
    parameter integer has_square_root   = 1,
    parameter integer has_from_integer  = 0,
    parameter integer slot_field_count  = 32,
    parameter integer queue_count       = 8,
    parameter integer load_latency      = 1,
    parameter integer slot_read_latency = 1,
    parameter integer stack_latency     = 1,
    parameter integer random_latency    = 1,
    parameter integer uniform_count     = 32                      // words on uniforms (microcode_isa UNIFORM_COUNT)
)(
    input  wire                                  clk,
    input  wire                                  rst,
    input  wire [uniform_count*float_bytes*8-1:0] uniforms,      // scene-wide values ($name sources), word 0 in the low bits

    input  wire                                  start_valid,
    output wire                                  start_ready,
    input  wire [$clog2(ray_slot_count)-1:0]     start_slot,
    input  wire [$clog2(program_depth)-1:0]      start_entry,

    output wire                                  exit_valid,
    input  wire                                  exit_ready,
    output wire [$clog2(ray_slot_count)-1:0]     exit_slot,
    output wire [$clog2(queue_count)-1:0]        exit_queue,

    output wire                                  load_valid,
    input  wire                                  load_ready,
    output wire [2:0]                            load_kind,       // RECORD_* in microcode_isa.vh (RECORD_KIND_BITS)
    output wire [float_bytes*8-1:0]              load_index,
    input  wire [record_bytes*8-1:0]             load_record,     // load_latency clocks after the request

    output wire                                  slot_read_valid,
    input  wire                                  slot_read_ready,
    output wire [$clog2(ray_slot_count)-1:0]     slot_read_slot,
    output wire [$clog2(slot_field_count)-1:0]   slot_read_field,
    input  wire [vector_bytes*8-1:0]             slot_read_data,  // slot_read_latency clocks after the request

    output wire                                  slot_write_valid,
    input  wire                                  slot_write_ready,
    output wire [$clog2(ray_slot_count)-1:0]     slot_write_slot,
    output wire [$clog2(slot_field_count)-1:0]   slot_write_field,
    output wire [vector_bytes*8-1:0]             slot_write_data,

    output wire                                  stack_push_valid,
    input  wire                                  stack_push_ready,
    output wire [$clog2(ray_slot_count)-1:0]     stack_push_slot,
    output wire [float_bytes*8-1:0]              stack_push_node,
    output wire [float_bytes*8-1:0]              stack_push_distance,
    output wire                                  stack_push_reset,   // PUSH.reset: empty the stack, then push

    output wire                                  stack_pop_valid,
    input  wire                                  stack_pop_ready,
    output wire [$clog2(ray_slot_count)-1:0]     stack_pop_slot,
    input  wire [float_bytes*8-1:0]              stack_pop_node,     // stack_latency clocks after the request
    input  wire [float_bytes*8-1:0]              stack_pop_distance,
    input  wire                                  stack_pop_empty,

    output wire                                  random_valid,
    input  wire                                  random_ready,
    output wire [$clog2(ray_slot_count)-1:0]     random_slot,
    input  wire [float_bytes*8-1:0]              random_value     // random_latency clocks after the request
);

    `include "microcode_isa.vh"
    `include "float_latencies.vh"
    `include "float_functions.vh"

    localparam integer VECTOR_BITS   = vector_bytes*8;
    localparam integer TAG_BITS      = tag_bytes*8;
    localparam integer CONTEXT_BITS  = $clog2(context_count);
    localparam integer SLOT_BITS     = $clog2(ray_slot_count);
    localparam integer PC_BITS       = $clog2(program_depth);
    localparam integer FIELD_BITS    = $clog2(slot_field_count);
    localparam integer QUEUE_BITS    = $clog2(queue_count);
    localparam integer REGISTER_ADDRESS_BITS = CONTEXT_BITS + REGISTER_BITS;
    localparam integer RECORD_WORDS  = (record_bytes + float_bytes - 1) / float_bytes;
    localparam integer RECORD_ROWS   = (RECORD_WORDS + 2) / 3;
    localparam integer TAG_USED_BITS = MASK_BITS + REGISTER_BITS + CONTEXT_BITS;

    localparam integer IP_LATENCY_MAXIMUM =
        (DIVIDE_LATENCY > SQUARE_ROOT_LATENCY) ? DIVIDE_LATENCY : SQUARE_ROOT_LATENCY;
    localparam integer INTERFACE_LATENCY_MAXIMUM =
        ((slot_read_latency > stack_latency) ? slot_read_latency : stack_latency) > random_latency
        ? ((slot_read_latency > stack_latency) ? slot_read_latency : stack_latency) : random_latency;
    localparam integer LATENCY_MAXIMUM =
        (IP_LATENCY_MAXIMUM > INTERFACE_LATENCY_MAXIMUM) ? IP_LATENCY_MAXIMUM : INTERFACE_LATENCY_MAXIMUM;
    localparam integer RESERVATION_LENGTH = LATENCY_MAXIMUM + 3;

    localparam [1:0] CONTEXT_FREE    = 2'd0;
    localparam [1:0] CONTEXT_RUNNING = 2'd1;
    localparam [1:0] CONTEXT_LOADING = 2'd2;   // waiting for its LOAD's record

    // synthesis translate_off
    initial begin
        if (TAG_USED_BITS > TAG_BITS)
            $display("ERROR: stage_engine: tag needs %0d bits, the IP carries %0d", TAG_USED_BITS, TAG_BITS);
        if ((1 << CONTEXT_BITS) != context_count || (1 << SLOT_BITS) != ray_slot_count)
            $display("ERROR: stage_engine: context_count and ray_slot_count must be powers of two");
    end
    // synthesis translate_on

    // ---- instruction fields ---------------------------------------------
    function [OPCODE_BITS-1:0] opcode_of(input [INSTRUCTION_BITS-1:0] instruction);
        opcode_of = instruction[OPCODE_OFFSET +: OPCODE_BITS];
    endfunction
    function [REGISTER_BITS-1:0] destination_of(input [INSTRUCTION_BITS-1:0] instruction);
        destination_of = instruction[DESTINATION_OFFSET +: REGISTER_BITS];
    endfunction
    function [MASK_BITS-1:0] mask_of(input [INSTRUCTION_BITS-1:0] instruction);
        mask_of = instruction[MASK_OFFSET +: MASK_BITS];
    endfunction
    function [FLAG_BITS-1:0] flag_of(input [INSTRUCTION_BITS-1:0] instruction);
        flag_of = instruction[FLAG_OFFSET +: FLAG_BITS];
    endfunction
    function [FLAG_MODE_BITS-1:0] flag_mode_of(input [INSTRUCTION_BITS-1:0] instruction);
        flag_mode_of = instruction[FLAG_MODE_OFFSET +: FLAG_MODE_BITS];
    endfunction
    function [SOURCE_BITS-1:0] source_a_of(input [INSTRUCTION_BITS-1:0] instruction);
        source_a_of = instruction[SOURCE_A_OFFSET +: SOURCE_BITS];
    endfunction
    function [SOURCE_BITS-1:0] source_b_of(input [INSTRUCTION_BITS-1:0] instruction);
        source_b_of = instruction[SOURCE_B_OFFSET +: SOURCE_BITS];
    endfunction
    function [IMMEDIATE_BITS-1:0] immediate_of(input [INSTRUCTION_BITS-1:0] instruction);
        immediate_of = instruction[SOURCE_B_OFFSET +: IMMEDIATE_BITS];
    endfunction
    function source_is_register(input [SOURCE_BITS-1:0] source);
        source_is_register = source[SOURCE_KIND_OFFSET +: SOURCE_KIND_BITS] == SOURCE_REGISTER;
    endfunction
    function [REGISTER_BITS-1:0] source_register(input [SOURCE_BITS-1:0] source);
        source_register = source[SOURCE_INDEX_OFFSET +: REGISTER_BITS];
    endfunction

    // ---- opcode properties ----------------------------------------------
    function writes_register(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_ADD, OPCODE_SUB, OPCODE_MUL, OPCODE_DIV, OPCODE_SQRT, OPCODE_ITOF, OPCODE_MOV,
            OPCODE_MIN, OPCODE_MAX, OPCODE_SEL, OPCODE_IADD, OPCODE_IMULHI, OPCODE_SLOAD, OPCODE_POP,
            OPCODE_RAND, OPCODE_IAND, OPCODE_IOR: writes_register = 1'b1;
            default:     writes_register = 1'b0;
        endcase
    endfunction
    function reads_source_a(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_ADD, OPCODE_SUB, OPCODE_MUL, OPCODE_DIV, OPCODE_SQRT, OPCODE_ITOF, OPCODE_MOV,
            OPCODE_MIN, OPCODE_MAX, OPCODE_SEL, OPCODE_IADD, OPCODE_IMULHI, OPCODE_FLT, OPCODE_FLE,
            OPCODE_IEQ, OPCODE_VZERO, OPCODE_LOAD, OPCODE_SSTORE, OPCODE_PUSH, OPCODE_IAND,
            OPCODE_IOR: reads_source_a = 1'b1;
            default: reads_source_a = 1'b0;
        endcase
    endfunction
    function reads_source_b(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_ADD, OPCODE_SUB, OPCODE_MUL, OPCODE_DIV, OPCODE_MIN, OPCODE_MAX, OPCODE_SEL,
            OPCODE_IMULHI, OPCODE_FLT, OPCODE_FLE, OPCODE_IEQ, OPCODE_IAND, OPCODE_IOR: reads_source_b = 1'b1;
            default: reads_source_b = 1'b0;
        endcase
    endfunction
    function uses_flag(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_SEL, OPCODE_BR, OPCODE_BRN, OPCODE_FLT, OPCODE_FLE, OPCODE_IEQ, OPCODE_VZERO,
            OPCODE_POP: uses_flag = 1'b1;
            default:    uses_flag = 1'b0;
        endcase
    endfunction
    function writes_flag(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_FLT, OPCODE_FLE, OPCODE_IEQ, OPCODE_VZERO, OPCODE_POP: writes_flag = 1'b1;
            default: writes_flag = 1'b0;
        endcase
    endfunction
    function is_alu_write(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_MOV, OPCODE_MIN, OPCODE_MAX, OPCODE_SEL, OPCODE_IADD, OPCODE_IMULHI, OPCODE_IAND,
            OPCODE_IOR: is_alu_write = 1'b1;
            default: is_alu_write = 1'b0;
        endcase
    endfunction
    // Clocks from the issue clock to the clock the result is written
    function integer write_latency(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_ADD, OPCODE_SUB: write_latency = ADD_LATENCY;
            OPCODE_MUL:             write_latency = MULTIPLY_LATENCY;
            OPCODE_DIV:             write_latency = DIVIDE_LATENCY;
            OPCODE_SQRT:            write_latency = SQUARE_ROOT_LATENCY;
            OPCODE_ITOF:            write_latency = FROM_INTEGER_LATENCY;
            OPCODE_SLOAD:           write_latency = slot_read_latency;
            OPCODE_POP:             write_latency = stack_latency;
            OPCODE_RAND:            write_latency = random_latency;
            default:                write_latency = 1;   // ALU
        endcase
    endfunction

    // ---- memories ---------------------------------------------------------
    reg [INSTRUCTION_BITS-1:0] program_memory  [0:program_depth-1];
    reg [VECTOR_BITS-1:0]      constant_memory [0:CONSTANT_COUNT-1];
    integer constant_index;
    initial begin
        for (constant_index = 0; constant_index < CONSTANT_COUNT; constant_index = constant_index + 1)
            constant_memory[constant_index] = 0;
        $readmemh(program_file, program_memory);
        $readmemh(constant_file, constant_memory);
    end

    // ---- per-context state ------------------------------------------------
    reg [1:0]                  context_state     [0:context_count-1];
    reg [PC_BITS-1:0]          program_counter   [0:context_count-1];
    reg [INSTRUCTION_BITS-1:0] next_instruction  [0:context_count-1];
    reg [context_count-1:0]    instruction_valid;
    reg [FLAG_COUNT-1:0]       flags             [0:context_count-1];
    reg [REGISTER_COUNT-1:0]   register_busy     [0:context_count-1];
    reg [FLAG_COUNT-1:0]       flag_busy         [0:context_count-1];
    reg [SLOT_BITS-1:0]        context_slot      [0:context_count-1];
    // Decoded at fetch, so select only does a few AND/OR reductions
    reg [RESERVATION_LENGTH-1:0] next_reservation_mask [0:context_count-1]; // bit 2 + latency if it writes a register
    reg [6:0]                  next_port         [0:context_count-1];      // one-hot interface the instruction needs
    reg [context_count-1:0]    next_writes_register, next_writes_flag;
    reg [PC_BITS-1:0]          next_sequential_pc [0:context_count-1];     // program_counter + 1

    reg [RESERVATION_LENGTH-1:0] reservation;   // bit k: the write port is taken k clocks from now
    reg [CONTEXT_BITS-1:0]       round_robin;

    reg                    load_active;          // a LOAD is in flight or being copied
    reg [CONTEXT_BITS-1:0] load_context;

    // ---- select ---------------------------------------------------------------
    // Readiness has two parts.
    //   Registered (computed in S-1, used in S): running, instruction present, register
    //   sources/destination and flag not busy, EXIT with nothing in flight. Between S-1
    //   and S these can only get better (write-backs clear busy bits, a fetch or LOAD
    //   completes), except for the context selected in S-1, which is masked out.
    //   Live (in S): the write-back clock in the reservation table and the interface
    //   ready, from masks decoded at fetch.
    // A context therefore issues at most every third clock (select, fetch, re-qualify).
    localparam integer PORT_LOAD = 0, PORT_SLOT_READ = 1, PORT_SLOT_WRITE = 2, PORT_STACK_PUSH = 3,
                       PORT_STACK_POP = 4, PORT_RANDOM = 5, PORT_EXIT = 6;
    function [6:0] port_of(input [OPCODE_BITS-1:0] opcode);
        case (opcode)
            OPCODE_LOAD:   port_of = 7'b1 << PORT_LOAD;
            OPCODE_SLOAD:  port_of = 7'b1 << PORT_SLOT_READ;
            OPCODE_SSTORE: port_of = 7'b1 << PORT_SLOT_WRITE;
            OPCODE_PUSH:   port_of = 7'b1 << PORT_STACK_PUSH;
            OPCODE_POP:    port_of = 7'b1 << PORT_STACK_POP;
            OPCODE_RAND:   port_of = 7'b1 << PORT_RANDOM;
            OPCODE_EXIT:   port_of = 7'b1 << PORT_EXIT;
            default:       port_of = 7'b0;
        endcase
    endfunction
    wire [6:0] port_ready;
    assign port_ready[PORT_LOAD]       = load_ready && !load_active;
    assign port_ready[PORT_SLOT_READ]  = slot_read_ready;
    assign port_ready[PORT_SLOT_WRITE] = slot_write_ready;
    assign port_ready[PORT_STACK_PUSH] = stack_push_ready;
    assign port_ready[PORT_STACK_POP]  = stack_pop_ready;
    assign port_ready[PORT_RANDOM]     = random_ready;
    assign port_ready[PORT_EXIT]       = exit_ready;

    reg [context_count-1:0] static_ready_next, static_ready, last_selected_mask;
    reg [context_count-1:0] context_ready;
    integer context_index;
    reg [INSTRUCTION_BITS-1:0] candidate;
    reg [OPCODE_BITS-1:0]      candidate_opcode;
    reg                        candidate_blocked;
    always @* begin
        for (context_index = 0; context_index < context_count; context_index = context_index + 1) begin
            candidate         = next_instruction[context_index];
            candidate_opcode  = opcode_of(candidate);
            candidate_blocked = 1'b0;
            if (reads_source_a(candidate_opcode) && source_is_register(source_a_of(candidate))
                && register_busy[context_index][source_register(source_a_of(candidate))])
                candidate_blocked = 1'b1;
            if (reads_source_b(candidate_opcode) && source_is_register(source_b_of(candidate))
                && register_busy[context_index][source_register(source_b_of(candidate))])
                candidate_blocked = 1'b1;
            if (writes_register(candidate_opcode) && register_busy[context_index][destination_of(candidate)])
                candidate_blocked = 1'b1;
            if (uses_flag(candidate_opcode) && flag_busy[context_index][flag_of(candidate)])
                candidate_blocked = 1'b1;
            if (candidate_opcode == OPCODE_EXIT
                && (register_busy[context_index] != 0 || flag_busy[context_index] != 0))
                candidate_blocked = 1'b1;
            static_ready_next[context_index] = context_state[context_index] == CONTEXT_RUNNING
                                            && instruction_valid[context_index] && !candidate_blocked;
            // Live part
            context_ready[context_index] = static_ready[context_index] && !last_selected_mask[context_index]
                                        && (reservation & next_reservation_mask[context_index]) == 0
                                        && (next_port[context_index] & ~port_ready) == 0;
        end
    end

    reg                    select_valid;
    reg [CONTEXT_BITS-1:0] selected;
    integer offset;
    always @* begin
        select_valid = 1'b0;
        selected     = 0;
        for (offset = context_count - 1; offset >= 0; offset = offset - 1)
            if (context_ready[(round_robin + offset) % context_count]) begin
                select_valid = 1'b1;
                selected     = (round_robin + offset) % context_count;
            end
    end

    wire [INSTRUCTION_BITS-1:0] selected_instruction = next_instruction[selected];
    wire [OPCODE_BITS-1:0]      selected_opcode      = opcode_of(selected_instruction);
    wire                        selected_flag_value  = flags[selected][flag_of(selected_instruction)];
    wire                        branch_taken = (selected_opcode == OPCODE_JMP)
                                            || (selected_opcode == OPCODE_BR  &&  selected_flag_value)
                                            || (selected_opcode == OPCODE_BRN && !selected_flag_value);
    wire [PC_BITS-1:0]          selected_next_pc = branch_taken ? immediate_of(selected_instruction)
                                                                : next_sequential_pc[selected];

    // ---- fetch: one context without an instruction per clock --------------------
    reg                    fetch_valid;
    reg [CONTEXT_BITS-1:0] fetch_context;
    integer fetch_offset;
    always @* begin
        fetch_valid   = 1'b0;
        fetch_context = 0;
        for (fetch_offset = context_count - 1; fetch_offset >= 0; fetch_offset = fetch_offset - 1)
            if (context_state[fetch_offset] != CONTEXT_FREE && !instruction_valid[fetch_offset]) begin
                fetch_valid   = 1'b1;
                fetch_context = fetch_offset;
            end
    end

    wire [INSTRUCTION_BITS-1:0] fetched_instruction = program_memory[program_counter[fetch_context]];

    // ---- start: the lowest free context ------------------------------------------
    reg                    free_valid;
    reg [CONTEXT_BITS-1:0] free_context;
    integer free_offset;
    always @* begin
        free_valid   = 1'b0;
        free_context = 0;
        for (free_offset = context_count - 1; free_offset >= 0; free_offset = free_offset - 1)
            if (context_state[free_offset] == CONTEXT_FREE) begin
                free_valid   = 1'b1;
                free_context = free_offset;
            end
    end
    assign start_ready = free_valid;

    // ---- read stage registers (clock S+1) -------------------------------------------------
    reg                        read_valid;
    reg [CONTEXT_BITS-1:0]     read_context;
    reg [INSTRUCTION_BITS-1:0] read_instruction;
    reg [SLOT_BITS-1:0]        read_slot;
    wire [SOURCE_BITS-1:0]     read_source_a = source_a_of(read_instruction);
    wire [SOURCE_BITS-1:0]     read_source_b = source_b_of(read_instruction);

    // ---- issue stage registers (clock S+2) ------------------------------------------------
    reg                        issue_valid;
    reg [CONTEXT_BITS-1:0]     issue_context;
    reg [INSTRUCTION_BITS-1:0] issue_instruction;
    reg [SLOT_BITS-1:0]        issue_slot;
    reg [vector_bytes*8-1:0]   operand_a, operand_b;   // operand registers

    wire [OPCODE_BITS-1:0]    issue_opcode    = opcode_of(issue_instruction);
    wire [IMMEDIATE_BITS-1:0] issue_immediate = immediate_of(issue_instruction);
    wire [TAG_BITS-1:0]       issue_tag = {{(TAG_BITS - TAG_USED_BITS){1'b0}},
                                           mask_of(issue_instruction), destination_of(issue_instruction), issue_context};

    // ---- operand read -----------------------------------------------------------------
    wire [VECTOR_BITS-1:0] register_data_a, register_data_b;
    wire [VECTOR_BITS-1:0] record_data_a, record_data_b;

    // Register-file write port (driven by write-back below)
    reg                    write_valid;
    reg [TAG_USED_BITS-1:0] write_tag;
    reg [VECTOR_BITS-1:0]  write_data;
    wire [CONTEXT_BITS-1:0]  write_context  = write_tag[0 +: CONTEXT_BITS];
    wire [REGISTER_BITS-1:0] write_register = write_tag[CONTEXT_BITS +: REGISTER_BITS];
    wire [MASK_BITS-1:0]     write_mask     = write_tag[CONTEXT_BITS + REGISTER_BITS +: MASK_BITS];

    engine_register_file #(
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .context_count(context_count),
        .register_count(REGISTER_COUNT)
    ) register_file (
        .clk(clk),
        .write_mask(write_valid ? write_mask : 3'b000),
        .write_address({write_context, write_register}),
        .write_data(write_data),
        .read_address_a({read_context, source_register(read_source_a)}),
        .read_data_a(register_data_a),
        .read_address_b({read_context, source_register(read_source_b)}),
        .read_data_b(register_data_b)
    );

    // Record buffer fill (one row per clock after the LOAD's record arrives)
    reg                          filling;
    reg [7:0]                    fill_row;
    reg [RECORD_ROWS*3*FLOAT_BITS-1:0] fill_record;

    engine_record_buffer #(
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .context_count(context_count),
        .record_bytes(record_bytes),
        .word_index_bits(SOURCE_INDEX_BITS)
    ) record_buffer (
        .clk(clk),
        .write_enable(filling),
        .write_context(load_context),
        .write_row(fill_row),
        .write_words(fill_record[fill_row*3*FLOAT_BITS +: 3*FLOAT_BITS]),
        .read_context_a(read_context),
        .read_word_a(read_source_a[SOURCE_INDEX_OFFSET +: SOURCE_INDEX_BITS]),
        .read_data_a(record_data_a),
        .read_context_b(read_context),
        .read_word_b(read_source_b[SOURCE_INDEX_OFFSET +: SOURCE_INDEX_BITS]),
        .read_data_b(record_data_b)
    );

    // Uniform sources: the 96 bits from word k on; words past the bus read as zero
    wire [(uniform_count + (1 << SOURCE_INDEX_BITS) + 3)*FLOAT_BITS-1:0] uniform_words =
        {{((1 << SOURCE_INDEX_BITS) + 3)*FLOAT_BITS{1'b0}}, uniforms};

    // Kind, swizzle and negate of one source
    function [VECTOR_BITS-1:0] operand(input [SOURCE_BITS-1:0] source, input [VECTOR_BITS-1:0] register_value,
                                       input [VECTOR_BITS-1:0] record_value);
        reg [VECTOR_BITS-1:0] lanes;
        reg [SWIZZLE_BITS-1:0] swizzle;
        integer lane;
        begin
            case (source[SOURCE_KIND_OFFSET +: SOURCE_KIND_BITS])
                SOURCE_REGISTER: lanes = register_value;
                SOURCE_CONSTANT: lanes = constant_memory[source[SOURCE_INDEX_OFFSET +: SOURCE_INDEX_BITS]];
                SOURCE_RECORD:   lanes = record_value;
                default:         lanes = uniform_words[source[SOURCE_INDEX_OFFSET +: SOURCE_INDEX_BITS]*FLOAT_BITS +: VECTOR_BITS];
            endcase
            swizzle = source[SWIZZLE_OFFSET +: SWIZZLE_BITS];
            for (lane = 0; lane < 3; lane = lane + 1)
                operand[lane*FLOAT_BITS +: FLOAT_BITS] = lanes[swizzle[2*lane +: 2]*FLOAT_BITS +: FLOAT_BITS]
                                                      ^ {source[NEGATE_OFFSET], {(FLOAT_BITS-1){1'b0}}};
        end
    endfunction

    wire [VECTOR_BITS-1:0] read_operand_a = operand(read_source_a, register_data_a, record_data_a);
    wire [VECTOR_BITS-1:0] read_operand_b = operand(read_source_b, register_data_b, record_data_b);
    wire [FLOAT_BITS-1:0]  operand_a_x = vector_x(operand_a);
    wire [FLOAT_BITS-1:0]  operand_b_x = vector_x(operand_b);

    // ---- units ------------------------------------------------------------------------
    wire adder_valid        = issue_valid && (issue_opcode == OPCODE_ADD || issue_opcode == OPCODE_SUB);
    wire multiplier_valid   = issue_valid && issue_opcode == OPCODE_MUL;
    wire divider_valid      = issue_valid && issue_opcode == OPCODE_DIV;
    wire square_root_valid  = issue_valid && issue_opcode == OPCODE_SQRT;
    wire from_integer_valid = issue_valid && issue_opcode == OPCODE_ITOF;

    wire [2:0]             sum_valid, product_valid;
    wire [VECTOR_BITS-1:0] sum, product;
    wire [TAG_BITS-1:0]    sum_tag, product_tag;

    genvar lane;
    generate
        for (lane = 0; lane < 3; lane = lane + 1) begin : lane_unit
            wire [TAG_BITS-1:0] adder_tag, multiplier_tag;
            float_add_subtract_tagged adder (
                .aclk(clk),
                .s_axis_a_tvalid(adder_valid), .s_axis_a_tdata(operand_a[lane*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_a_tuser(issue_tag),
                .s_axis_b_tvalid(adder_valid), .s_axis_b_tdata(operand_b[lane*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_operation_tvalid(adder_valid),
                .s_axis_operation_tdata({7'd0, issue_opcode == OPCODE_SUB}),   // 0 add, 1 subtract
                .m_axis_result_tvalid(sum_valid[lane]), .m_axis_result_tdata(sum[lane*FLOAT_BITS +: FLOAT_BITS]),
                .m_axis_result_tuser(adder_tag)
            );
            float_multiply_tagged multiplier (
                .aclk(clk),
                .s_axis_a_tvalid(multiplier_valid), .s_axis_a_tdata(operand_a[lane*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_a_tuser(issue_tag),
                .s_axis_b_tvalid(multiplier_valid), .s_axis_b_tdata(operand_b[lane*FLOAT_BITS +: FLOAT_BITS]),
                .m_axis_result_tvalid(product_valid[lane]), .m_axis_result_tdata(product[lane*FLOAT_BITS +: FLOAT_BITS]),
                .m_axis_result_tuser(multiplier_tag)
            );
            if (lane == 0) begin : lane_x_tags
                assign sum_tag     = adder_tag;
                assign product_tag = multiplier_tag;
            end
        end
    endgenerate

    wire                  quotient_valid, root_valid, converted_valid;
    wire [FLOAT_BITS-1:0] quotient, root, converted;
    wire [TAG_BITS-1:0]   quotient_tag, root_tag, converted_tag;

    generate
        if (has_divider) begin : divider_unit
            float_divide_tagged divider (
                .aclk(clk),
                .s_axis_a_tvalid(divider_valid), .s_axis_a_tdata(operand_a_x), .s_axis_a_tuser(issue_tag),
                .s_axis_b_tvalid(divider_valid), .s_axis_b_tdata(operand_b_x),
                .m_axis_result_tvalid(quotient_valid), .m_axis_result_tdata(quotient),
                .m_axis_result_tuser(quotient_tag)
            );
        end else begin : no_divider
            assign quotient_valid = 1'b0;
            assign quotient       = 0;
            assign quotient_tag   = 0;
        end
        if (has_square_root) begin : square_root_unit
            float_square_root_tagged square_root (
                .aclk(clk),
                .s_axis_a_tvalid(square_root_valid), .s_axis_a_tdata(operand_a_x), .s_axis_a_tuser(issue_tag),
                .m_axis_result_tvalid(root_valid), .m_axis_result_tdata(root),
                .m_axis_result_tuser(root_tag)
            );
        end else begin : no_square_root
            assign root_valid = 1'b0;
            assign root       = 0;
            assign root_tag   = 0;
        end
        if (has_from_integer) begin : from_integer_unit
            float_from_integer_tagged converter (
                .aclk(clk),
                .s_axis_a_tvalid(from_integer_valid), .s_axis_a_tdata(operand_a_x), .s_axis_a_tuser(issue_tag),
                .m_axis_result_tvalid(converted_valid), .m_axis_result_tdata(converted),
                .m_axis_result_tuser(converted_tag)
            );
        end else begin : no_from_integer
            assign converted_valid = 1'b0;
            assign converted       = 0;
            assign converted_tag   = 0;
        end
    endgenerate

    // ---- one-clock ALU and compares ---------------------------------------------------
    wire [FLOAT_BITS-1:0] immediate_extended = {{(FLOAT_BITS - IMMEDIATE_BITS){issue_immediate[IMMEDIATE_BITS-1]}},
                                                issue_immediate};
    wire [2*16-1:0]       high_product = operand_a_x[15:0] * operand_b_x[15:0];
    wire                  issue_flag_value = flags[issue_context][flag_of(issue_instruction)];

    reg [VECTOR_BITS-1:0] alu_value;
    integer alu_lane;
    always @* begin
        case (issue_opcode)
            OPCODE_MIN:
                for (alu_lane = 0; alu_lane < 3; alu_lane = alu_lane + 1)
                    alu_value[alu_lane*FLOAT_BITS +: FLOAT_BITS] =
                        float_minimum(operand_a[alu_lane*FLOAT_BITS +: FLOAT_BITS], operand_b[alu_lane*FLOAT_BITS +: FLOAT_BITS]);
            OPCODE_MAX:
                for (alu_lane = 0; alu_lane < 3; alu_lane = alu_lane + 1)
                    alu_value[alu_lane*FLOAT_BITS +: FLOAT_BITS] =
                        float_maximum(operand_a[alu_lane*FLOAT_BITS +: FLOAT_BITS], operand_b[alu_lane*FLOAT_BITS +: FLOAT_BITS]);
            OPCODE_SEL:    alu_value = issue_flag_value ? operand_a : operand_b;
            OPCODE_IADD:
                for (alu_lane = 0; alu_lane < 3; alu_lane = alu_lane + 1)
                    alu_value[alu_lane*FLOAT_BITS +: FLOAT_BITS] =
                        operand_a[alu_lane*FLOAT_BITS +: FLOAT_BITS] + immediate_extended;
            OPCODE_IMULHI: alu_value = broadcast({16'd0, high_product[31:16]});
            OPCODE_IAND:   alu_value = operand_a & operand_b;
            OPCODE_IOR:    alu_value = operand_a | operand_b;
            default:       alu_value = operand_a;   // MOV
        endcase
    end

    reg compare_result;
    always @* begin
        case (issue_opcode)
            OPCODE_FLT: compare_result = float_less_than(operand_a_x, operand_b_x);
            OPCODE_FLE: compare_result = !float_less_than(operand_b_x, operand_a_x);
            OPCODE_IEQ: compare_result = operand_a_x == operand_b_x;
            default:    compare_result = vector_is_zero(operand_a);   // VZERO
        endcase
    end

    function combine_flag(input [FLAG_MODE_BITS-1:0] mode, input old_value, input condition);
        case (mode)
            FLAG_MODE_AND: combine_flag = old_value && condition;
            FLAG_MODE_OR:  combine_flag = old_value || condition;
            default:       combine_flag = condition;
        endcase
    endfunction

    wire compare_valid = issue_valid && (issue_opcode == OPCODE_FLT || issue_opcode == OPCODE_FLE
                                      || issue_opcode == OPCODE_IEQ || issue_opcode == OPCODE_VZERO);

    reg                     alu_valid;
    reg [TAG_USED_BITS-1:0] alu_tag;
    reg [VECTOR_BITS-1:0]   alu_result;

    // ---- interface requests (issue clock) ----------------------------------------------
    assign load_valid          = issue_valid && issue_opcode == OPCODE_LOAD;
    assign load_kind           = issue_immediate[RECORD_KIND_BITS-1:0];
    assign load_index          = operand_a_x;
    assign slot_read_valid     = issue_valid && issue_opcode == OPCODE_SLOAD;
    assign slot_read_slot      = issue_slot;
    assign slot_read_field     = issue_immediate[FIELD_BITS-1:0];
    assign slot_write_valid    = issue_valid && issue_opcode == OPCODE_SSTORE;
    assign slot_write_slot     = issue_slot;
    assign slot_write_field    = issue_immediate[FIELD_BITS-1:0];
    assign slot_write_data     = operand_a;
    assign stack_push_valid    = issue_valid && issue_opcode == OPCODE_PUSH;
    assign stack_push_slot     = issue_slot;
    assign stack_push_node     = operand_a_x;
    assign stack_push_distance = vector_y(operand_a);
    assign stack_push_reset    = issue_immediate[0];
    assign stack_pop_valid     = issue_valid && issue_opcode == OPCODE_POP;
    assign stack_pop_slot      = issue_slot;
    assign random_valid        = issue_valid && issue_opcode == OPCODE_RAND;
    assign random_slot         = issue_slot;
    assign exit_valid          = issue_valid && issue_opcode == OPCODE_EXIT;
    assign exit_slot           = issue_slot;
    assign exit_queue          = issue_immediate[QUEUE_BITS-1:0];

    // Delay lines: the tag of each interface request, until its result comes back
    reg [TAG_USED_BITS:0] slot_read_delay [0:slot_read_latency-1];   // {valid, tag}
    reg [TAG_USED_BITS + FLAG_BITS + FLAG_MODE_BITS:0] stack_pop_delay [0:stack_latency-1]; // {valid, mode, flag, tag}
    reg [TAG_USED_BITS:0] random_delay    [0:random_latency-1];
    reg                   load_delay      [0:load_latency-1];

    wire                     slot_read_returning = slot_read_delay[slot_read_latency-1][TAG_USED_BITS];
    wire                     stack_pop_returning = stack_pop_delay[stack_latency-1][TAG_USED_BITS + FLAG_BITS + FLAG_MODE_BITS];
    wire [TAG_USED_BITS-1:0] stack_pop_tag       = stack_pop_delay[stack_latency-1][0 +: TAG_USED_BITS];
    wire [FLAG_BITS-1:0]     stack_pop_flag      = stack_pop_delay[stack_latency-1][TAG_USED_BITS +: FLAG_BITS];
    wire [FLAG_MODE_BITS-1:0] stack_pop_mode     = stack_pop_delay[stack_latency-1][TAG_USED_BITS + FLAG_BITS +: FLAG_MODE_BITS];
    wire [CONTEXT_BITS-1:0]  stack_pop_context   = stack_pop_tag[0 +: CONTEXT_BITS];
    wire                     random_returning    = random_delay[random_latency-1][TAG_USED_BITS];
    wire                     load_returning      = load_delay[load_latency-1];

    // ---- write-back: at most one result per clock (the reservation table) -----------------
    reg [3:0] result_count;   // simulation check only
    always @* begin
        write_valid  = 1'b0;
        write_tag    = 0;
        write_data   = 0;
        result_count = sum_valid[0] + product_valid[0] + quotient_valid + root_valid + converted_valid
                     + alu_valid + slot_read_returning + stack_pop_returning + random_returning;
        if (sum_valid[0]) begin
            write_valid = 1'b1; write_tag = sum_tag[TAG_USED_BITS-1:0];      write_data = sum;
        end else if (product_valid[0]) begin
            write_valid = 1'b1; write_tag = product_tag[TAG_USED_BITS-1:0];  write_data = product;
        end else if (quotient_valid) begin
            write_valid = 1'b1; write_tag = quotient_tag[TAG_USED_BITS-1:0]; write_data = broadcast(quotient);
        end else if (root_valid) begin
            write_valid = 1'b1; write_tag = root_tag[TAG_USED_BITS-1:0];     write_data = broadcast(root);
        end else if (converted_valid) begin
            write_valid = 1'b1; write_tag = converted_tag[TAG_USED_BITS-1:0]; write_data = broadcast(converted);
        end else if (alu_valid) begin
            write_valid = 1'b1; write_tag = alu_tag;                         write_data = alu_result;
        end else if (slot_read_returning) begin
            write_valid = 1'b1; write_tag = slot_read_delay[slot_read_latency-1][0 +: TAG_USED_BITS];
            write_data  = slot_read_data;
        end else if (stack_pop_returning) begin
            // Lanes x, y only, and nothing when the stack was empty (the busy bit still clears)
            write_valid = 1'b1;
            write_tag   = {stack_pop_tag[TAG_USED_BITS-1 -: MASK_BITS] & (stack_pop_empty ? 3'b000 : 3'b011),
                           stack_pop_tag[0 +: REGISTER_BITS + CONTEXT_BITS]};
            write_data  = make_vector(stack_pop_node, stack_pop_distance, 0);
        end else if (random_returning) begin
            write_valid = 1'b1; write_tag = random_delay[random_latency-1][0 +: TAG_USED_BITS];
            write_data  = broadcast(random_value);
        end
    end

    // synthesis translate_off
    always @(posedge clk)
        if (!rst && result_count > 1)
            $display("ERROR: stage_engine %m: %0d results in one clock at %t", result_count, $time);
    // synthesis translate_on

    // ---- state updates ---------------------------------------------------------------------
    integer reset_index, delay_index;
    always @(posedge clk) begin
        if (rst) begin
            for (reset_index = 0; reset_index < context_count; reset_index = reset_index + 1) begin
                context_state[reset_index] <= CONTEXT_FREE;
                register_busy[reset_index] <= 0;
                flag_busy[reset_index]     <= 0;
                program_counter[reset_index] <= 0;
            end
            instruction_valid <= 0;
            static_ready      <= 0;
            last_selected_mask <= 0;
            reservation       <= 0;
            round_robin       <= 0;
            read_valid        <= 1'b0;
            issue_valid       <= 1'b0;
            alu_valid         <= 1'b0;
            load_active       <= 1'b0;
            load_context      <= 0;
            filling           <= 1'b0;
            fill_row          <= 0;
            for (delay_index = 0; delay_index < slot_read_latency; delay_index = delay_index + 1)
                slot_read_delay[delay_index] <= 0;
            for (delay_index = 0; delay_index < stack_latency; delay_index = delay_index + 1)
                stack_pop_delay[delay_index] <= 0;
            for (delay_index = 0; delay_index < random_latency; delay_index = delay_index + 1)
                random_delay[delay_index] <= 0;
            for (delay_index = 0; delay_index < load_latency; delay_index = delay_index + 1)
                load_delay[delay_index] <= 1'b0;
        end else begin
            // Write-back: the destination is no longer busy
            if (write_valid)
                register_busy[write_context][write_register] <= 1'b0;

            // Compares write their flag at the end of the issue clock
            if (compare_valid) begin
                flags[issue_context][flag_of(issue_instruction)] <=
                    combine_flag(flag_mode_of(issue_instruction), issue_flag_value, compare_result);
                flag_busy[issue_context][flag_of(issue_instruction)] <= 1'b0;
            end
            // POP writes its flag (set when the stack was empty) when its result returns
            if (stack_pop_returning) begin
                flags[stack_pop_context][stack_pop_flag] <=
                    combine_flag(stack_pop_mode, flags[stack_pop_context][stack_pop_flag], stack_pop_empty);
                flag_busy[stack_pop_context][stack_pop_flag] <= 1'b0;
            end

            // ALU result: written in the clock after the issue clock
            alu_valid  <= issue_valid && is_alu_write(issue_opcode);
            alu_tag    <= issue_tag[TAG_USED_BITS-1:0];
            alu_result <= alu_value;

            // Interface delay lines
            slot_read_delay[0] <= {slot_read_valid, issue_tag[TAG_USED_BITS-1:0]};
            stack_pop_delay[0] <= {stack_pop_valid, flag_mode_of(issue_instruction), flag_of(issue_instruction),
                                   issue_tag[TAG_USED_BITS-1:0]};
            random_delay[0]    <= {random_valid, issue_tag[TAG_USED_BITS-1:0]};
            load_delay[0]      <= load_valid;
            for (delay_index = 1; delay_index < slot_read_latency; delay_index = delay_index + 1)
                slot_read_delay[delay_index] <= slot_read_delay[delay_index-1];
            for (delay_index = 1; delay_index < stack_latency; delay_index = delay_index + 1)
                stack_pop_delay[delay_index] <= stack_pop_delay[delay_index-1];
            for (delay_index = 1; delay_index < random_latency; delay_index = delay_index + 1)
                random_delay[delay_index] <= random_delay[delay_index-1];
            for (delay_index = 1; delay_index < load_latency; delay_index = delay_index + 1)
                load_delay[delay_index] <= load_delay[delay_index-1];

            // LOAD: capture the record, then copy it one row per clock
            if (load_returning) begin
                fill_record <= load_record;
                fill_row    <= 0;
                filling     <= 1'b1;
            end else if (filling) begin
                if (fill_row == RECORD_ROWS - 1) begin
                    filling                     <= 1'b0;
                    load_active                 <= 1'b0;
                    context_state[load_context] <= CONTEXT_RUNNING;
                end else
                    fill_row <= fill_row + 1'b1;
            end

            // Reservation table: one clock later; reserve the selected op's write clock
            reservation <= (reservation >> 1) | (select_valid ? (next_reservation_mask[selected] >> 1) : 0);

            // Registered part of the readiness, and the context selected now (masked next clock)
            static_ready       <= static_ready_next;
            last_selected_mask <= select_valid ? ({{(context_count-1){1'b0}}, 1'b1} << selected) : 0;

            // Read stage -> issue stage, with the operands
            issue_valid       <= read_valid;
            issue_context     <= read_context;
            issue_instruction <= read_instruction;
            issue_slot        <= read_slot;
            operand_a         <= read_operand_a;
            operand_b         <= read_operand_b;

            // Select: all bookkeeping for the selected instruction
            read_valid        <= select_valid;
            read_context      <= selected;
            read_instruction  <= selected_instruction;
            read_slot         <= context_slot[selected];
            if (select_valid) begin
                round_robin                 <= selected + 1'b1;
                instruction_valid[selected] <= 1'b0;
                program_counter[selected]   <= selected_next_pc;
                if (next_writes_register[selected])
                    register_busy[selected][destination_of(selected_instruction)] <= 1'b1;
                if (next_writes_flag[selected])
                    flag_busy[selected][flag_of(selected_instruction)] <= 1'b1;
                if (selected_opcode == OPCODE_LOAD) begin
                    context_state[selected] <= CONTEXT_LOADING;
                    load_active             <= 1'b1;
                    load_context            <= selected;
                end
                if (selected_opcode == OPCODE_EXIT)
                    context_state[selected] <= CONTEXT_FREE;
            end

            // Fetch
            if (fetch_valid) begin
                next_instruction[fetch_context]  <= fetched_instruction;
                next_reservation_mask[fetch_context] <=
                    writes_register(opcode_of(fetched_instruction))
                    ? ({{(RESERVATION_LENGTH-1){1'b0}}, 1'b1} << (2 + write_latency(opcode_of(fetched_instruction)))) : 0;
                next_port[fetch_context]            <= port_of(opcode_of(fetched_instruction));
                next_writes_register[fetch_context] <= writes_register(opcode_of(fetched_instruction));
                next_writes_flag[fetch_context]     <= writes_flag(opcode_of(fetched_instruction));
                next_sequential_pc[fetch_context]   <= program_counter[fetch_context] + 1'b1;
                instruction_valid[fetch_context] <= 1'b1;
            end

            // Start a free context
            if (start_valid && free_valid) begin
                context_state[free_context]     <= CONTEXT_RUNNING;
                program_counter[free_context]   <= start_entry;
                instruction_valid[free_context] <= 1'b0;
                context_slot[free_context]      <= start_slot;
            end
        end
    end

    // For testbenches: contexts in use
    integer count_index;
    reg [CONTEXT_BITS:0] active_context_count;
    always @* begin
        active_context_count = 0;
        for (count_index = 0; count_index < context_count; count_index = count_index + 1)
            active_context_count = active_context_count + (context_state[count_index] != CONTEXT_FREE);
    end

endmodule
