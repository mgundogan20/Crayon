`timescale 1ns / 1ps
// UART protocol parser: bridges the host byte stream to the scene memories and the accelerator.
// Every command starts with the sync byte A5 (A5 A5 <cmd> still syncs). Multi-byte fields are
// little-endian. See FpgaProtocol.cs for the host-side encoder.
//
//   A5 5A  load      node count, triangle count, material count, then the records
//   A5 5B  fetch node     <address>   -> node record
//   A5 5C  fetch triangle <address>   -> triangle record
//   A5 5D  fetch material <address>   -> material record
//   A5 5E  render    64-byte camera/render block (accepted or rejected by the core)
//   A5 5F  read frame                 -> pixels * {R, G, B}, pixel index y * xRes + x
//   A5 60  status                     -> status byte, uint32 cycles of the last render
module uart_parser #(
    parameter integer mat_bytes          = 1+(3*4)+(3*4),                        // byte smoothness, float3 emission, float3 diffuse
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_bytes          = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, V0, E1, E2, N0, N1, N2
    parameter integer tri_address_bytes  = 2,
    parameter integer node_bytes         = 4+4+4+4+(3*4)+(3*4),                  // int left, right, id, morton, min[3], max[3]
    parameter integer node_address_bytes = 2,
    parameter integer render_bytes       = 64,
    parameter integer fb_address_bits    = 14
)(
    input  wire                            clk,
    input  wire                            rst,
    input  wire                            rx_valid,
    input  wire [7:0]                      rx_data,
    output reg                             tx_start,
    output reg  [7:0]                      tx_data,
    input  wire                            tx_ready,
    output reg  [mat_bytes*8-1:0]          mat_in,
    output reg  [tri_bytes*8-1:0]          tri_in,
    output reg  [node_bytes*8-1:0]         node_in,
    input  wire [mat_bytes*8-1:0]          mat_out,
    input  wire [tri_bytes*8-1:0]          tri_out,
    input  wire [node_bytes*8-1:0]         node_out,
    output reg  [mat_address_bytes*8-1:0]  mat_address,
    output reg  [tri_address_bytes*8-1:0]  tri_address,
    output reg  [node_address_bytes*8-1:0] node_address,
    output reg  [2:0]                      write_mat_tri_node, // [2]=mat, [1]=tri, [0]=node
    output reg                             load_done,
    // Accelerator interface
    output reg                             load_start,        // pulse: a load command began
    output reg  [node_address_bytes*8-1:0] node_count,
    output reg  [tri_address_bytes*8-1:0]  tri_count,
    output reg  [mat_address_bytes*8-1:0]  mat_count,
    output reg                             render_start,      // pulse with render_params valid
    output reg  [render_bytes*8-1:0]       render_params,
    output reg  [fb_address_bits-1:0]      fb_address,
    input  wire [23:0]                     fb_data,           // {B, G, R}, 2-cycle read
    input  wire [15:0]                     frame_pixels,
    input  wire [7:0]                      status,
    input  wire [31:0]                     cycles
);

    // ------------------------------------------------------------------
    // Sizes
    // ------------------------------------------------------------------
    localparam integer MAX_REC =
        (tri_bytes > node_bytes) ? ((tri_bytes  > mat_bytes) ? tri_bytes  : mat_bytes)
                                 : ((node_bytes > mat_bytes) ? node_bytes : mat_bytes);
    localparam integer MAX_BYTES = (MAX_REC > render_bytes) ? MAX_REC : render_bytes;
    localparam integer IDX_W = $clog2(MAX_BYTES);

    localparam integer MAX_ADDR_BYTES =
        (tri_address_bytes > node_address_bytes)
            ? ((tri_address_bytes  > mat_address_bytes) ? tri_address_bytes  : mat_address_bytes)
            : ((node_address_bytes > mat_address_bytes) ? node_address_bytes : mat_address_bytes);
    localparam integer REC_W = 8*MAX_ADDR_BYTES;

    // ------------------------------------------------------------------
    // Commands and states
    // ------------------------------------------------------------------
    localparam [7:0] CMD_LOAD       = 8'h5A;
    localparam [7:0] CMD_FETCH_BVH  = 8'h5B;
    localparam [7:0] CMD_FETCH_TRI  = 8'h5C;
    localparam [7:0] CMD_FETCH_MAT  = 8'h5D;
    localparam [7:0] CMD_RENDER     = 8'h5E;
    localparam [7:0] CMD_READ_FRAME = 8'h5F;
    localparam [7:0] CMD_STATUS     = 8'h60;

    localparam IDLE       = 4'd0;
    localparam START      = 4'd1;
    localparam COUNT_BVH  = 4'd2;
    localparam COUNT_TRI  = 4'd3;
    localparam COUNT_MAT  = 4'd4;
    localparam BVH        = 4'd5;
    localparam TRI        = 4'd6;
    localparam MAT        = 4'd7;
    localparam FETCH_BVH  = 4'd8;  // receive node address
    localparam FETCH_TRI  = 4'd9;  // receive tri address
    localparam FETCH_MAT  = 4'd10; // receive mat address
    localparam FETCH_WAIT = 4'd11; // wait for memory read
    localparam FETCH_SEND = 4'd12; // send record bytes
    localparam RENDER     = 4'd13; // receive render parameters
    localparam FRAME_READ = 4'd14; // address the next frame-buffer pixel

    localparam [1:0] SEL_BVH = 2'd0;
    localparam [1:0] SEL_TRI = 2'd1;
    localparam [1:0] SEL_MAT = 2'd2;
    localparam [1:0] SEL_FB  = 2'd3;

    reg [3:0] state;

    reg [8*MAX_BYTES-1:0]        data_buffer;  // record being received, or being sent back
    reg [IDX_W-1:0]              byte_index;   // which byte of the field/record is next
    reg [REC_W-1:0]              rec_index;    // which record of the section is next

    reg [1:0]       fetch_sel;    // which memory the fetch reads
    reg [IDX_W-1:0] fetch_last;   // index of the last byte to send
    reg [2:0]       mem_wait;     // memory read latency counter
    reg             frame_mode;   // FETCH_SEND streams frame-buffer pixels
    reg [15:0]      frame_index;

    // ------------------------------------------------------------------
    // Parser
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            state              <= IDLE;
            data_buffer        <= 0;
            byte_index         <= 0;
            rec_index          <= 0;
            node_count         <= 0;
            tri_count          <= 0;
            mat_count          <= 0;
            mat_in             <= 0;
            tri_in             <= 0;
            node_in            <= 0;
            mat_address        <= 0;
            tri_address        <= 0;
            node_address       <= 0;
            write_mat_tri_node <= 3'b000;
            load_done          <= 1'b0;
            load_start         <= 1'b0;
            render_start       <= 1'b0;
            render_params      <= 0;
            fb_address         <= 0;
            tx_start           <= 1'b0;
            tx_data            <= 8'h00;
            fetch_sel          <= SEL_BVH;
            fetch_last         <= 0;
            mem_wait           <= 3'd0;
            frame_mode         <= 1'b0;
            frame_index        <= 0;
        end else begin
            // Pulses default low; set for one clock below.
            write_mat_tri_node <= 3'b000;
            load_done          <= 1'b0;
            load_start         <= 1'b0;
            render_start       <= 1'b0;

            case (state)

                IDLE: begin
                    if (rx_valid && rx_data == 8'hA5)
                        state <= START;
                end

                START: begin
                    if (rx_valid) begin
                        byte_index <= 0;
                        rec_index  <= 0;
                        frame_mode <= 1'b0;
                        case (rx_data)
                            CMD_LOAD: begin
                                load_start <= 1'b1;
                                state <= COUNT_BVH;
                            end
                            CMD_FETCH_BVH:  state <= FETCH_BVH;
                            CMD_FETCH_TRI:  state <= FETCH_TRI;
                            CMD_FETCH_MAT:  state <= FETCH_MAT;
                            CMD_RENDER:     state <= RENDER;
                            CMD_READ_FRAME: begin
                                frame_index <= 0;
                                frame_mode  <= 1'b1;
                                state <= (frame_pixels == 0) ? IDLE : FRAME_READ;
                            end
                            CMD_STATUS: begin
                                data_buffer[39:0] <= {cycles, status};
                                fetch_last <= 4;
                                byte_index <= 0;
                                state <= FETCH_SEND;
                            end
                            8'hA5:          state <= START;   // A5 A5 5A still syncs
                            default:        state <= IDLE;
                        endcase
                    end
                end

                // ---- counts ------------------------------------------------
                COUNT_BVH: begin
                    if (rx_valid) begin
                        node_count[8*byte_index +: 8] <= rx_data;
                        if (byte_index == node_address_bytes-1) begin
                            byte_index <= 0;
                            state      <= COUNT_TRI;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                COUNT_TRI: begin
                    if (rx_valid) begin
                        tri_count[8*byte_index +: 8] <= rx_data;
                        if (byte_index == tri_address_bytes-1) begin
                            byte_index <= 0;
                            state      <= COUNT_MAT;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                COUNT_MAT: begin
                    if (rx_valid) begin
                        mat_count[8*byte_index +: 8] <= rx_data;
                        if (byte_index == mat_address_bytes-1) begin
                            byte_index <= 0;
                            state      <= BVH;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                // ---- records -----------------------------------------------
                // Every section is guaranteed to hold at least one record.
                BVH: begin
                    if (rx_valid) begin
                        if (byte_index == node_bytes-1) begin
                            // Last byte: assemble the record directly so it is
                            // ready on the same edge as the write pulse.
                            node_in            <= {rx_data, data_buffer[8*(node_bytes-1)-1:0]};
                            node_address       <= rec_index[node_address_bytes*8-1:0];
                            write_mat_tri_node <= 3'b001;
                            byte_index         <= 0;
                            if (rec_index == node_count - 1) begin
                                rec_index <= 0;
                                state     <= TRI;
                            end else
                                rec_index <= rec_index + 1'b1;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                TRI: begin
                    if (rx_valid) begin
                        if (byte_index == tri_bytes-1) begin
                            tri_in             <= {rx_data, data_buffer[8*(tri_bytes-1)-1:0]};
                            tri_address        <= rec_index[tri_address_bytes*8-1:0];
                            write_mat_tri_node <= 3'b010;
                            byte_index         <= 0;
                            if (rec_index == tri_count - 1) begin
                                rec_index <= 0;
                                state     <= MAT;
                            end else
                                rec_index <= rec_index + 1'b1;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                MAT: begin
                    if (rx_valid) begin
                        if (byte_index == mat_bytes-1) begin
                            mat_in             <= {rx_data, data_buffer[8*(mat_bytes-1)-1:0]};
                            mat_address        <= rec_index[mat_address_bytes*8-1:0];
                            write_mat_tri_node <= 3'b100;
                            byte_index         <= 0;
                            if (rec_index == mat_count - 1) begin
                                rec_index <= 0;
                                load_done <= 1'b1;
                                state     <= IDLE;
                            end else
                                rec_index <= rec_index + 1'b1;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                // ---- render parameters ---------------------------------------
                RENDER: begin
                    if (rx_valid) begin
                        if (byte_index == render_bytes-1) begin
                            render_params <= {rx_data, data_buffer[8*(render_bytes-1)-1:0]};
                            render_start  <= 1'b1;
                            byte_index    <= 0;
                            state         <= IDLE;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                // ---- fetch: receive address --------------------------------
                FETCH_BVH: begin
                    if (rx_valid) begin
                        node_address[8*byte_index +: 8] <= rx_data;
                        if (byte_index == node_address_bytes-1) begin
                            fetch_sel  <= SEL_BVH;
                            fetch_last <= node_bytes-1;
                            mem_wait   <= 3'd2;
                            state      <= FETCH_WAIT;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                FETCH_TRI: begin
                    if (rx_valid) begin
                        tri_address[8*byte_index +: 8] <= rx_data;
                        if (byte_index == tri_address_bytes-1) begin
                            fetch_sel  <= SEL_TRI;
                            fetch_last <= tri_bytes-1;
                            mem_wait   <= 3'd2;
                            state      <= FETCH_WAIT;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                FETCH_MAT: begin
                    if (rx_valid) begin
                        mat_address[8*byte_index +: 8] <= rx_data;
                        if (byte_index == mat_address_bytes-1) begin
                            fetch_sel  <= SEL_MAT;
                            fetch_last <= mat_bytes-1;
                            mem_wait   <= 3'd2;
                            state      <= FETCH_WAIT;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                FRAME_READ: begin
                    fb_address <= frame_index[fb_address_bits-1:0];
                    fetch_sel  <= SEL_FB;
                    fetch_last <= 2;
                    mem_wait   <= 3'd5;     // rt_frame_accum: 2 RAM + 3 averaging clocks
                    state      <= FETCH_WAIT;
                end

                // ---- fetch: read memory ------------------------------------
                // The address register is valid on the first wait clock; the
                // scene memories return data two clocks later, the frame buffer five.
                FETCH_WAIT: begin
                    if (mem_wait != 3'd0)
                        mem_wait <= mem_wait - 1'b1;
                    else begin
                        case (fetch_sel)
                            SEL_BVH: data_buffer[node_bytes*8-1:0] <= node_out;
                            SEL_TRI: data_buffer[tri_bytes*8-1:0]  <= tri_out;
                            SEL_MAT: data_buffer[mat_bytes*8-1:0]  <= mat_out;
                            default: data_buffer[23:0]             <= fb_data;
                        endcase
                        byte_index <= 0;
                        state      <= FETCH_SEND;
                    end
                end

                // ---- fetch: send bytes -------------------------------------
                // Present a byte with tx_start high, hold it until the
                // transmitter accepts it (tx_start && tx_ready), then move on.
                FETCH_SEND: begin
                    if (!tx_start) begin
                        tx_data  <= data_buffer[8*byte_index +: 8];
                        tx_start <= 1'b1;
                    end else if (tx_ready) begin
                        // Accepted on this edge.
                        tx_start <= 1'b0;
                        if (byte_index == fetch_last) begin
                            byte_index <= 0;
                            if (frame_mode && frame_index + 1'b1 < frame_pixels) begin
                                frame_index <= frame_index + 1'b1;
                                state <= FRAME_READ;
                            end else begin
                                frame_mode <= 1'b0;
                                state <= IDLE;
                            end
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
