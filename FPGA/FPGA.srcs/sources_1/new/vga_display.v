`timescale 1ns / 1ps
// Shows rendered frames on the Nexys A7 VGA port (12-bit color), so a frame does
// not have to cross the UART to be seen.
//   Frame buffer: frame_width x frame_height pixels of 12 bits (4 per channel)
//   in block RAM. Finished pixel records {index, RGB float} come in with
//   valid/ready; the index is split into (x, y) with x_resolution (an iterative
//   divider, so ready is low for DIVIDE_CLOCKS clocks per pixel). Pixels outside
//   the buffer are dropped. Row 0 of a frame is the bottom (Unity's texture
//   order), so rows are flipped on the way in.
//   Color: each channel clamped to [0, 1) and floored to 4 bits (v * 16),
//   linear, like Unity's display of accum_col.
//   Scan-out: 640x480 at 60 Hz from a pixel enable every 4th clock (25 MHz from
//   100 MHz), one clock domain. The frame sits centered at (WINDOW_X, WINDOW_Y),
//   the rest is black. Syncs are negative.
module vga_display #(
    parameter integer float_bytes       = 4,                // IEEE-754 single
    parameter integer color_bytes       = 3*4,              // float3 accumulated color
    parameter integer pixel_index_bytes = 4,                // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes       = 4+(3*4),          // u32 pixel index, float3 accumulated color
    parameter integer resolution_bytes  = 2,                // u16 pixel count / pixel coordinate
    parameter integer frame_width       = 250,
    parameter integer frame_height      = 250
)(
    input  wire                          clk,
    input  wire                          rst,
    input  wire [pixel_bytes*8-1:0]      pixel_data,
    input  wire                          pixel_valid,
    output wire                          pixel_ready,
    input  wire [resolution_bytes*8-1:0] x_resolution,

    output reg  [3:0]                    vga_red,
    output reg  [3:0]                    vga_green,
    output reg  [3:0]                    vga_blue,
    output reg                           vga_horizontal_sync,
    output reg                           vga_vertical_sync
);

    localparam integer FLOAT_BITS    = float_bytes*8;
    localparam integer INDEX_BITS    = pixel_index_bytes*8;
    localparam integer FRAME_PIXELS  = frame_width*frame_height;
    localparam integer ADDRESS_BITS  = $clog2(FRAME_PIXELS);

    // 640x480 @ 60 Hz
    localparam integer VISIBLE_WIDTH = 640, HORIZONTAL_FRONT = 16, HORIZONTAL_SYNC = 96, HORIZONTAL_BACK = 48;
    localparam integer VISIBLE_HEIGHT = 480, VERTICAL_FRONT = 10, VERTICAL_SYNC = 2, VERTICAL_BACK = 33;
    localparam integer HORIZONTAL_TOTAL = VISIBLE_WIDTH + HORIZONTAL_FRONT + HORIZONTAL_SYNC + HORIZONTAL_BACK;  // 800
    localparam integer VERTICAL_TOTAL   = VISIBLE_HEIGHT + VERTICAL_FRONT + VERTICAL_SYNC + VERTICAL_BACK;       // 525
    localparam integer WINDOW_X = (VISIBLE_WIDTH - frame_width) / 2;
    localparam integer WINDOW_Y = (VISIBLE_HEIGHT - frame_height) / 2;

    // ---- float -> 4 bits: floor(clamp(v, 0, 1) * 16), 15 at 1 and above ------------------
    function [3:0] to_nibble(input [FLOAT_BITS-1:0] value);
        reg [7:0] exponent;
        begin
            exponent = value[30:23];
            if (value[31] || exponent < 123)        // negative, zero or below 1/16
                to_nibble = 4'd0;
            else if (exponent >= 127)               // 1 or more (and inf / NaN)
                to_nibble = 4'd15;
            else                                    // v * 16 = 1.m * 2^(exponent - 123), exponent - 123 in 0..3
                to_nibble = {1'b1, value[22:20]} >> (126 - exponent);
        end
    endfunction

    // ---- pixel sink: index -> (x, y) by restoring division ---------------------------------
    localparam integer DIVIDE_CLOCKS = INDEX_BITS;
    reg                  dividing;
    reg [$clog2(INDEX_BITS+1)-1:0] divide_step;
    reg [INDEX_BITS-1:0] quotient;                 // y
    reg [INDEX_BITS:0]   remainder;                // x at the end
    reg [11:0]           pending_color;
    reg [resolution_bytes*8-1:0] divisor;

    reg                    write_enable;
    reg [ADDRESS_BITS-1:0] write_address;
    reg [11:0]             write_color;

    assign pixel_ready = !dividing;

    wire [INDEX_BITS:0] shifted   = {remainder[INDEX_BITS-1:0], quotient[INDEX_BITS-1]};
    wire                subtracts = shifted >= divisor;

    always @(posedge clk) begin
        write_enable <= 1'b0;
        if (rst) begin
            dividing <= 1'b0;
        end else if (!dividing) begin
            if (pixel_valid) begin
                quotient      <= pixel_data[0 +: INDEX_BITS];
                remainder     <= 0;
                divisor       <= x_resolution;
                divide_step   <= 0;
                pending_color <= {to_nibble(pixel_data[INDEX_BITS + 0*FLOAT_BITS +: FLOAT_BITS]),
                                  to_nibble(pixel_data[INDEX_BITS + 1*FLOAT_BITS +: FLOAT_BITS]),
                                  to_nibble(pixel_data[INDEX_BITS + 2*FLOAT_BITS +: FLOAT_BITS])};   // {R, G, B}
                dividing      <= 1'b1;
            end
        end else if (divide_step != DIVIDE_CLOCKS) begin
            remainder   <= subtracts ? shifted - divisor : shifted;
            quotient    <= {quotient[INDEX_BITS-2:0], subtracts};
            divide_step <= divide_step + 1'b1;
        end else begin
            // remainder = x, quotient = y; row 0 is the bottom of the frame
            dividing <= 1'b0;
            if (divisor != 0 && remainder < frame_width && quotient < frame_height) begin
                write_enable  <= 1'b1;
                write_address <= (frame_height - 1 - quotient) * frame_width + remainder;
                write_color   <= pending_color;
            end
        end
    end

    // ---- frame buffer --------------------------------------------------------------------------
    (* ram_style = "block" *) reg [11:0] frame_memory [0:FRAME_PIXELS-1];
    integer clear_index;
    initial
        for (clear_index = 0; clear_index < FRAME_PIXELS; clear_index = clear_index + 1)
            frame_memory[clear_index] = 12'd0;

    reg [ADDRESS_BITS-1:0] read_address;
    reg [11:0]             read_color;
    always @(posedge clk) begin
        if (write_enable)
            frame_memory[write_address] <= write_color;
        read_color <= frame_memory[read_address];
    end

    // ---- scan-out -------------------------------------------------------------------------------
    reg [1:0]  pixel_divider;
    reg [9:0]  horizontal, vertical;
    reg [ADDRESS_BITS-1:0] line_start;   // frame address of the window row being scanned
    wire pixel_tick = pixel_divider == 2'd3;

    wire in_window = horizontal >= WINDOW_X && horizontal < WINDOW_X + frame_width
                  && vertical   >= WINDOW_Y && vertical   < WINDOW_Y + frame_height;

    // Delayed one clock to line up with read_color (the RAM's registered read)
    reg window_delayed, horizontal_sync_delayed, vertical_sync_delayed, tick_delayed;

    always @(posedge clk) begin
        if (rst) begin
            pixel_divider       <= 0;
            horizontal          <= 0;
            vertical            <= 0;
            line_start          <= 0;
            tick_delayed        <= 1'b0;
            window_delayed      <= 1'b0;
            vga_red             <= 0;
            vga_green           <= 0;
            vga_blue            <= 0;
            vga_horizontal_sync <= 1'b1;
            vga_vertical_sync   <= 1'b1;
        end else begin
            pixel_divider <= pixel_divider + 1'b1;
            // Present this pixel's address; its color arrives in the next clock
            read_address            <= line_start + (horizontal - WINDOW_X);
            tick_delayed            <= pixel_tick;
            window_delayed          <= in_window;
            horizontal_sync_delayed <= !(horizontal >= VISIBLE_WIDTH + HORIZONTAL_FRONT
                                         && horizontal < VISIBLE_WIDTH + HORIZONTAL_FRONT + HORIZONTAL_SYNC);
            vertical_sync_delayed   <= !(vertical >= VISIBLE_HEIGHT + VERTICAL_FRONT
                                         && vertical < VISIBLE_HEIGHT + VERTICAL_FRONT + VERTICAL_SYNC);
            if (tick_delayed) begin
                // Outputs change once per pixel, two clocks after the counters
                {vga_red, vga_green, vga_blue} <= window_delayed ? read_color : 12'd0;
                vga_horizontal_sync <= horizontal_sync_delayed;
                vga_vertical_sync   <= vertical_sync_delayed;
            end
            if (pixel_tick) begin
                if (horizontal == HORIZONTAL_TOTAL - 1) begin
                    horizontal <= 0;
                    if (vertical >= WINDOW_Y && vertical < WINDOW_Y + frame_height)
                        line_start <= line_start + frame_width;
                    if (vertical == VERTICAL_TOTAL - 1) begin
                        vertical   <= 0;
                        line_start <= 0;
                    end else
                        vertical <= vertical + 1'b1;
                end else
                    horizontal <= horizontal + 1'b1;
            end
        end
    end

endmodule
