`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 11/25/2026 01:09:19 PM
// Design Name: 
// Module Name: uart_parser
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////


module uart_parser #(
    parameter integer mat_bytes      = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer tri_address_bytes  = 2,
    parameter integer node_bytes     = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer node_address_bytes  = 2,
    parameter integer light_bytes         = 4+(3*4),                                // int material_id, float3 V0 of an emissive triangle
    parameter integer light_address_bytes = 2,                                // u16 light count
    parameter integer camera_bytes   = 2+2+4+(4*3*4)+4,                      // u16 x_resolution, y_resolution, u32 seed, float3 origin, forward, right, up, float angle_step
    parameter integer loader_data_bytes    = (tri_bytes > node_bytes) ? ((tri_bytes > mat_bytes) ? tri_bytes : mat_bytes) : ((node_bytes > mat_bytes) ? node_bytes : mat_bytes),    // widest scene record
    parameter integer loader_address_bytes = (tri_address_bytes > node_address_bytes) ? ((tri_address_bytes > mat_address_bytes) ? tri_address_bytes : mat_address_bytes) : ((node_address_bytes > mat_address_bytes) ? node_address_bytes : mat_address_bytes) // widest record address
)(
    input  wire                            clk,
    input  wire                            rst,
    input  wire                            rx_valid,
    input  wire [7:0]                      rx_data,
    output reg                             memory_write,       // one-clock pulse per received scene record
    output reg  [1:0]                      memory_select,      // 0 = node, 1 = triangle, 2 = material, 3 = light
    output reg  [loader_address_bytes*8-1:0] memory_address,
    output reg  [loader_data_bytes*8-1:0]  memory_data,        // record in the low bytes
    output reg                             load_done,
    output wire [node_address_bytes*8-1:0] scene_node_count,   // of the last load; the root is node count - 1
    output wire [light_address_bytes*8-1:0] scene_light_count, // of the last load; 0 = no shadow rays
    output reg  [camera_bytes*8-1:0]       camera_record,
    output reg                             camera_write,       // one-clock pulse when camera_record is complete
    output reg                             camera_vga_only     // the camera came with A5 5F: show on VGA only, no pixel records
);
    // ------------------------------------------------------------------
    // Sizes
    // ------------------------------------------------------------------
    localparam integer MAX_BYTES = (loader_data_bytes > camera_bytes) ? loader_data_bytes : camera_bytes;
    localparam integer IDX_W = $clog2(MAX_BYTES);

    localparam integer REC_W = 8*loader_address_bytes;

    // ------------------------------------------------------------------
    // Commands and states
    // ------------------------------------------------------------------
    localparam [7:0] CMD_LOAD   = 8'h5A;
    localparam [7:0] CMD_RENDER = 8'h5E;
    localparam [7:0] CMD_RENDER_VGA = 8'h5F;   // same camera record; pixels go to the VGA frame buffer only

    localparam [1:0] SELECT_NODE     = 2'd0;   // same encoding in memory_arbiter
    localparam [1:0] SELECT_TRIANGLE = 2'd1;
    localparam [1:0] SELECT_MATERIAL = 2'd2;
    localparam [1:0] SELECT_LIGHT    = 2'd3;

    localparam IDLE       = 4'd0;
    localparam START      = 4'd1;
    localparam COUNT_BVH  = 4'd2;
    localparam COUNT_TRI  = 4'd3;
    localparam COUNT_MAT  = 4'd4;
    localparam BVH        = 4'd5;
    localparam TRI        = 4'd6;
    localparam MAT        = 4'd7;
    localparam CAMERA     = 4'd8;  // receive the camera record of a render command
    localparam COUNT_LIGHT = 4'd9;
    localparam LIGHT      = 4'd10;

    reg [3:0] state;

    reg [8*MAX_BYTES-1:0]        data_buffer;  // record being received
    reg [IDX_W-1:0]              byte_index;   // which byte of the field/record is next
    reg [REC_W-1:0]              rec_index;    // which record of the section is next

    reg [node_address_bytes*8-1:0] node_count;
    reg [tri_address_bytes*8-1:0]  tri_count;
    reg [mat_address_bytes*8-1:0]  mat_count;
    reg [light_address_bytes*8-1:0] light_count;

    assign scene_node_count  = node_count;
    assign scene_light_count = light_count;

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
            light_count        <= 0;
            memory_write       <= 1'b0;
            memory_select      <= SELECT_NODE;
            memory_address     <= 0;
            memory_data        <= 0;
            load_done          <= 1'b0;
            camera_record      <= 0;
            camera_write       <= 1'b0;
            camera_vga_only    <= 1'b0;
        end else begin
            // Pulses default low; set for one clock below.
            memory_write       <= 1'b0;
            load_done          <= 1'b0;
            camera_write       <= 1'b0;

            case (state)

                IDLE: begin
                    if (rx_valid && rx_data == 8'hA5)
                        state <= START;
                end

                START: begin
                    if (rx_valid) begin
                        byte_index <= 0;
                        rec_index  <= 0;
                        case (rx_data)
                            CMD_LOAD:   state <= COUNT_BVH;
                            CMD_RENDER: begin
                                state           <= CAMERA;
                                camera_vga_only <= 1'b0;
                            end
                            CMD_RENDER_VGA: begin
                                state           <= CAMERA;
                                camera_vga_only <= 1'b1;
                            end
                            8'hA5:      state <= START;   // A5 A5 5A still syncs
                            default:    state <= IDLE;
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
                            state      <= COUNT_LIGHT;
                        end else
                            byte_index <= byte_index + 1'b1;
                    end
                end

                COUNT_LIGHT: begin
                    if (rx_valid) begin
                        light_count[8*byte_index +: 8] <= rx_data;
                        if (byte_index == light_address_bytes-1) begin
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
                            memory_data        <= {rx_data, data_buffer[8*(node_bytes-1)-1:0]};
                            memory_address     <= rec_index;
                            memory_select      <= SELECT_NODE;
                            memory_write       <= 1'b1;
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
                            memory_data        <= {rx_data, data_buffer[8*(tri_bytes-1)-1:0]};
                            memory_address     <= rec_index;
                            memory_select      <= SELECT_TRIANGLE;
                            memory_write       <= 1'b1;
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
                            memory_data        <= {rx_data, data_buffer[8*(mat_bytes-1)-1:0]};
                            memory_address     <= rec_index;
                            memory_select      <= SELECT_MATERIAL;
                            memory_write       <= 1'b1;
                            byte_index         <= 0;
                            if (rec_index == mat_count - 1) begin
                                rec_index <= 0;
                                if (light_count == 0) begin
                                    load_done <= 1'b1;
                                    state     <= IDLE;
                                end else
                                    state     <= LIGHT;
                            end else
                                rec_index <= rec_index + 1'b1;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                LIGHT: begin
                    if (rx_valid) begin
                        if (byte_index == light_bytes-1) begin
                            memory_data        <= {rx_data, data_buffer[8*(light_bytes-1)-1:0]};
                            memory_address     <= rec_index;
                            memory_select      <= SELECT_LIGHT;
                            memory_write       <= 1'b1;
                            byte_index         <= 0;
                            if (rec_index == light_count - 1) begin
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

                // ---- render: camera record ---------------------------------
                CAMERA: begin
                    if (rx_valid) begin
                        if (byte_index == camera_bytes-1) begin
                            camera_record <= {rx_data, data_buffer[8*(camera_bytes-1)-1:0]};
                            camera_write  <= 1'b1;
                            byte_index    <= 0;
                            state         <= IDLE;
                        end else begin
                            data_buffer[8*byte_index +: 8] <= rx_data;
                            byte_index <= byte_index + 1'b1;
                        end
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
