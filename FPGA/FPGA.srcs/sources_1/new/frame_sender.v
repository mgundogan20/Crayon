`timescale 1ns / 1ps
// Sends finished pixels to the PC. Accepts one pixel (pixel_valid &&
// pixel_ready), copies it into its own buffer and transmits it LSB byte
// first through uart_tx, so the next pixel can be computed meanwhile.
// pixel_ready is high whenever the buffer is free.
// done_request (a pulse at the end of a VGA-only frame, whose pixels are not
// sent) queues the one-byte reply DONE_BYTE, sent when the buffer is free.
module frame_sender #(
    parameter integer pixel_bytes = 4+(3*4)   // u32 pixel index, float3 accumulated color
)(
    input  wire                     clk,
    input  wire                     rst,
    input  wire [pixel_bytes*8-1:0] pixel_data,
    input  wire                     pixel_valid,
    output wire                     pixel_ready,
    input  wire                     done_request,
    output reg                      tx_start,
    output reg  [7:0]               tx_data,
    input  wire                     tx_ready
);

    reg [pixel_bytes*8-1:0]         buffer;
    reg [$clog2(pixel_bytes)-1:0]   byte_index;
    reg                             sending;
    reg                             done_pending;
    reg [$clog2(pixel_bytes)-1:0]   last_byte;    // pixel_bytes - 1, or 0 for the done byte

    localparam [7:0] DONE_BYTE = 8'hD0;

    assign pixel_ready = !sending;

    always @(posedge clk) begin
        if (rst) begin
            buffer     <= 0;
            byte_index <= 0;
            sending    <= 1'b0;
            tx_start   <= 1'b0;
            tx_data    <= 8'h00;
            done_pending <= 1'b0;
            last_byte  <= pixel_bytes - 1;
        end else if (!sending) begin
            if (done_request)
                done_pending <= 1'b1;
            if (pixel_valid) begin
                buffer     <= pixel_data;
                byte_index <= 0;
                last_byte  <= pixel_bytes - 1;
                sending    <= 1'b1;
            end else if (done_pending || done_request) begin
                buffer       <= {{(pixel_bytes-1)*8{1'b0}}, DONE_BYTE};
                byte_index   <= 0;
                last_byte    <= 0;
                sending      <= 1'b1;
                done_pending <= 1'b0;
            end
        end else begin
            if (done_request)
                done_pending <= 1'b1;
            // Present a byte with tx_start high, hold it until the
            // transmitter accepts it (tx_start && tx_ready), then move on.
            if (!tx_start) begin
                tx_data  <= buffer[8*byte_index +: 8];
                tx_start <= 1'b1;
            end else if (tx_ready) begin
                tx_start <= 1'b0;
                if (byte_index == last_byte)
                    sending <= 1'b0;
                else
                    byte_index <= byte_index + 1'b1;
            end
        end
    end

endmodule
