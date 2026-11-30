`timescale 1ns / 1ps
// Frame control of the ray pipeline (roadmap step 7), the counterpart of
// render_controller. On camera_valid (with a non-zero resolution) a frame starts:
// random_load pulses (the parent reseeds random_server with the camera's seed)
// and frame_busy goes high.
//   admit   pixels in order (y outer, x inner): take a slot from the free list,
//           write its pixel field (x, y, index), then EXIT it (code 0, routed to
//           Generate). The writes follow the engines' rule: a request in clock
//           S+1 only if write_ready / exit_ready was high in S.
//   retire  take a finished slot from the output queue, read its pixel and
//           accumulated fields (reader port, one clock each), hand the record
//           {color, index} to frame_sender, return the slot to the free list.
// frame_busy falls when the last pixel of the frame has been handed over.
// Pixels leave in the order they finish; each record carries its index.
module ray_pipeline_controller #(
    parameter integer vector_bytes      = 3*4,    // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes  = 2,      // u16 pixel count / pixel coordinate
    parameter integer color_bytes       = 3*4,    // float3 accumulated color
    parameter integer pixel_index_bytes = 4,      // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes       = 4+(3*4),// u32 pixel index, float3 accumulated color
    parameter integer ray_slot_count    = 64,
    parameter integer slot_field_count  = 16,
    parameter integer pixel_field       = 7,      // microcode_isa SLOT_FIELDS["pixel"]
    parameter integer accumulated_field = 10      // microcode_isa SLOT_FIELDS["accumulated"]
)(
    input  wire                                  clk,
    input  wire                                  rst,

    input  wire                                  camera_valid,
    input  wire [resolution_bytes*8-1:0]         x_resolution,
    input  wire [resolution_bytes*8-1:0]         y_resolution,
    output reg                                   frame_busy,
    output reg                                   random_load,

    // Free list (consumer side) and slot memory writer port
    input  wire                                  free_valid,
    output wire                                  free_ready,
    input  wire [$clog2(ray_slot_count)-1:0]     free_slot,
    output reg                                   write_valid,
    input  wire                                  write_ready,
    output reg  [$clog2(ray_slot_count)-1:0]     write_slot,
    output wire [$clog2(slot_field_count)-1:0]   write_field,
    output reg  [vector_bytes*8-1:0]             write_data,
    output reg                                   exit_valid,
    input  wire                                  exit_ready,
    output reg  [$clog2(ray_slot_count)-1:0]     exit_slot,

    // Output queue (consumer side), slot memory reader port, free list (producer side)
    input  wire                                  output_valid,
    output wire                                  output_ready,
    input  wire [$clog2(ray_slot_count)-1:0]     output_slot,
    output reg                                   read_valid,
    output reg  [$clog2(ray_slot_count)-1:0]     read_slot,
    output reg  [$clog2(slot_field_count)-1:0]   read_field,
    input  wire [vector_bytes*8-1:0]             read_data,      // one clock after the request
    output reg                                   release_valid,
    input  wire                                  release_ready,
    output reg  [$clog2(ray_slot_count)-1:0]     release_slot,

    // To frame_sender
    output reg  [pixel_bytes*8-1:0]              pixel_data,
    output reg                                   pixel_valid,
    input  wire                                  pixel_ready,

    // For testbenches: a pixel is admitted (its slot and index) in this clock
    output wire                                  admit_fire,
    output wire [$clog2(ray_slot_count)-1:0]     admit_slot,
    output wire [pixel_index_bytes*8-1:0]        admit_index
);

    localparam integer RESOLUTION_BITS = resolution_bytes*8;
    localparam integer INDEX_BITS      = pixel_index_bytes*8;
    localparam integer SLOT_BITS       = $clog2(ray_slot_count);
    localparam integer FIELD_BITS      = $clog2(slot_field_count);

    assign write_field = pixel_field[FIELD_BITS-1:0];

    // ---- frame counters ----------------------------------------------------------------
    reg [RESOLUTION_BITS-1:0] width, height, pixel_x, pixel_y;
    reg [INDEX_BITS-1:0]      pixel_index, pixel_total, sent_count;
    reg                       admitting;

    // ---- admit: take a slot, write its pixel field, exit it -----------------------------------
    localparam [1:0] ADMIT_TAKE = 2'd0, ADMIT_WRITE = 2'd1, ADMIT_EXIT = 2'd2, ADMIT_SETTLE = 2'd3;
    reg [1:0] admit_state;
    assign free_ready  = admitting && admit_state == ADMIT_TAKE;
    assign admit_fire  = free_valid && free_ready;
    assign admit_slot  = free_slot;
    assign admit_index = pixel_index;

    // ---- retire ---------------------------------------------------------------------------------
    localparam [2:0] RETIRE_TAKE = 3'd0, RETIRE_READ_PIXEL = 3'd1, RETIRE_READ_COLOR = 3'd2,
                     RETIRE_LATCH = 3'd3, RETIRE_SEND = 3'd4, RETIRE_RELEASE = 3'd5;
    reg [2:0] retire_state;
    assign output_ready = retire_state == RETIRE_TAKE;
    reg [INDEX_BITS-1:0] retire_index;

    always @(posedge clk) begin
        if (rst) begin
            frame_busy    <= 1'b0;
            random_load   <= 1'b0;
            admitting     <= 1'b0;
            admit_state   <= ADMIT_TAKE;
            retire_state  <= RETIRE_TAKE;
            write_valid   <= 1'b0;
            exit_valid    <= 1'b0;
            read_valid    <= 1'b0;
            release_valid <= 1'b0;
            pixel_valid   <= 1'b0;
            pixel_x       <= 0;
            pixel_y       <= 0;
            pixel_index   <= 0;
            sent_count    <= 0;
            pixel_total   <= 0;
        end else begin
            random_load <= 1'b0;
            write_valid <= 1'b0;
            exit_valid  <= 1'b0;
            read_valid  <= 1'b0;

            // Frame start
            if (!frame_busy && camera_valid && x_resolution != 0 && y_resolution != 0) begin
                frame_busy  <= 1'b1;
                random_load <= 1'b1;
                admitting   <= 1'b1;
                width       <= x_resolution;
                height      <= y_resolution;
                pixel_x     <= 0;
                pixel_y     <= 0;
                pixel_index <= 0;
                sent_count  <= 0;
                pixel_total <= x_resolution * y_resolution;
                admit_state <= ADMIT_TAKE;
            end

            // Admit (write_ready / exit_ready are the previous clock's values here)
            if (admitting) begin
                case (admit_state)
                    ADMIT_TAKE: if (admit_fire) begin
                        write_slot  <= free_slot;
                        exit_slot   <= free_slot;
                        // (x, y, index) as ints; pixel_index_bytes is 4, one full lane
                        write_data  <= {pixel_index, {{(32-RESOLUTION_BITS){1'b0}}, pixel_y},
                                        {{(32-RESOLUTION_BITS){1'b0}}, pixel_x}};
                        admit_state <= ADMIT_WRITE;
                    end
                    ADMIT_WRITE: if (write_ready) begin
                        write_valid <= 1'b1;
                        admit_state <= ADMIT_SETTLE;
                    end
                    ADMIT_SETTLE: admit_state <= ADMIT_EXIT;   // the exit goes in a later clock than the write
                    default: if (exit_ready) begin            // ADMIT_EXIT
                        exit_valid  <= 1'b1;
                        admit_state <= ADMIT_TAKE;
                        pixel_index <= pixel_index + 1'b1;
                        if (pixel_x == width - 1) begin
                            pixel_x <= 0;
                            pixel_y <= pixel_y + 1'b1;
                            if (pixel_y == height - 1)
                                admitting <= 1'b0;
                        end else
                            pixel_x <= pixel_x + 1'b1;
                    end
                endcase
            end

            // Retire
            case (retire_state)
                RETIRE_TAKE: if (output_valid) begin
                    read_slot    <= output_slot;
                    release_slot <= output_slot;
                    read_field   <= pixel_field[FIELD_BITS-1:0];
                    read_valid   <= 1'b1;
                    retire_state <= RETIRE_READ_PIXEL;
                end
                RETIRE_READ_PIXEL: begin
                    read_field   <= accumulated_field[FIELD_BITS-1:0];
                    read_valid   <= 1'b1;
                    retire_state <= RETIRE_READ_COLOR;
                end
                RETIRE_READ_COLOR: begin   // the pixel field is on read_data now
                    retire_index <= read_data[2*32 +: INDEX_BITS];
                    retire_state <= RETIRE_LATCH;
                end
                RETIRE_LATCH: begin        // and the color now
                    pixel_data   <= {read_data[0 +: color_bytes*8], retire_index};
                    pixel_valid  <= 1'b1;
                    retire_state <= RETIRE_SEND;
                end
                RETIRE_SEND: if (pixel_ready) begin
                    pixel_valid   <= 1'b0;
                    release_valid <= 1'b1;
                    retire_state  <= RETIRE_RELEASE;
                end
                default: if (release_ready) begin   // RETIRE_RELEASE
                    release_valid <= 1'b0;
                    retire_state  <= RETIRE_TAKE;
                    sent_count    <= sent_count + 1'b1;
                    if (sent_count + 1'b1 == pixel_total)
                        frame_busy <= 1'b0;
                end
            endcase
        end
    end

endmodule
