`timescale 1ns / 1ps
// Record buffer of a stage_engine: one scene record per context, as 32-bit
// words. Word w lives in bank w mod 3, row w / 3, so a record source (the 96
// bits from word k on: words k, k+1, k+2 in lanes x, y, z) reads each bank
// exactly once. Filled one row (3 words) per clock. Distributed RAM, each bank
// duplicated for the second read port. Words past the loaded record keep
// whatever an earlier record left there (programs must not read them).
module engine_record_buffer #(
    parameter integer float_bytes   = 4,                        // IEEE-754 single (one record word)
    parameter integer vector_bytes  = 3*4,                      // float3 x, y, z (x in the low bytes)
    parameter integer context_count = 8,
    parameter integer record_bytes  = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // widest record loaded (triangle)
    parameter integer word_index_bits = 5                       // record source index width (microcode_isa.vh SOURCE_INDEX_BITS)
)(
    input  wire                                   clk,
    // Fill: row `write_row` of context `write_context`, words 3 row .. 3 row + 2
    input  wire                                   write_enable,
    input  wire [$clog2(context_count)-1:0]       write_context,
    input  wire [7:0]                             write_row,
    input  wire [3*float_bytes*8-1:0]             write_words,   // word 3 row in the low bits
    // Reads: the 96 bits starting at word `read_word_*`
    input  wire [$clog2(context_count)-1:0]       read_context_a,
    input  wire [word_index_bits-1:0]             read_word_a,
    output wire [vector_bytes*8-1:0]              read_data_a,
    input  wire [$clog2(context_count)-1:0]       read_context_b,
    input  wire [word_index_bits-1:0]             read_word_b,
    output wire [vector_bytes*8-1:0]              read_data_b
);

    localparam integer WORD_BITS    = float_bytes*8;
    localparam integer RECORD_WORDS = (record_bytes + float_bytes - 1) / float_bytes;
    localparam integer ROWS         = (RECORD_WORDS + 2) / 3;
    localparam integer DEPTH        = context_count*ROWS;

    // Row and bank of word (start + lane)
    function integer word_row(input integer start, input integer lane);
        word_row = (start + lane) / 3;
    endfunction
    function integer word_bank(input integer start, input integer lane);
        word_bank = (start + lane) % 3;
    endfunction

    // Bank b's row for a read starting at `start`: the row of the lane that lands in bank b
    function integer bank_row(input integer start, input integer bank);
        integer lane;
        begin
            bank_row = 0;
            for (lane = 0; lane < 3; lane = lane + 1)
                if (word_bank(start, lane) == bank)
                    bank_row = word_row(start, lane);
        end
    endfunction

    wire [WORD_BITS-1:0] bank_data_a [0:2];
    wire [WORD_BITS-1:0] bank_data_b [0:2];

    genvar bank;
    generate
        for (bank = 0; bank < 3; bank = bank + 1) begin : record_bank
            (* ram_style = "distributed" *) reg [WORD_BITS-1:0] copy_a [0:DEPTH-1];
            (* ram_style = "distributed" *) reg [WORD_BITS-1:0] copy_b [0:DEPTH-1];
            always @(posedge clk) begin
                if (write_enable) begin
                    copy_a[write_context*ROWS + write_row] <= write_words[bank*WORD_BITS +: WORD_BITS];
                    copy_b[write_context*ROWS + write_row] <= write_words[bank*WORD_BITS +: WORD_BITS];
                end
            end
            assign bank_data_a[bank] = copy_a[read_context_a*ROWS + bank_row(read_word_a, bank)];
            assign bank_data_b[bank] = copy_b[read_context_b*ROWS + bank_row(read_word_b, bank)];
        end
    endgenerate

    genvar lane;
    generate
        for (lane = 0; lane < 3; lane = lane + 1) begin : record_lane
            assign read_data_a[lane*WORD_BITS +: WORD_BITS] = bank_data_a[word_bank(read_word_a, lane)];
            assign read_data_b[lane*WORD_BITS +: WORD_BITS] = bank_data_b[word_bank(read_word_b, lane)];
        end
    endgenerate

endmodule
