`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// packet_parser -- one state machine for all packet types (payload bytes can
// never be mistaken for a header). All fields little-endian.
//
// Triangles: A5 5A | count u16 | count x 22 words                    [BVH: was 15]
//            V0, E1, E2, N0, N1, N2, OFS (3 float32 each), material id (u32)
// Rays     : A5 5B | count u16 | bounces u8 | flags u8 | seed u32 |
//            count x 6 float32 (origin, direction)                -> starts a frame
// Camera   : A5 5C | X_res u16 | Y_res u16 | bounces u8 | flags u8 | seed u32 |
//            fov f32 | position 3f | forward 3f | right 3f | up 3f -> starts a frame
// BVH      : A5 5E | count u16 | count x 7 words                     [BVH: new]
//            min 3f, max 3f, link u32 = {tri u16 (FFFF = inner node), skip u16}
// Materials: A5 5F | count u16 | count x 8 words                     [BVH: new]
//            diffuse 3f, emission 3f, K f32, C f32 (perturb cone constants)
// flags: bit0 = perturb after each bounce, bit1 = primary-ray jitter (camera only),
//        bits3:2 = debug readback field (0 accum_col, 1 ray_col, 2 direction, 3 origin),
//        bit4 = generated rays store perturb internals: origin = (cosT, sinT, f), ray_col = (p, q, a)
//
// The three table packets share one word assembler (S_TDATA) and one write
// port (tbl_*); tri_we / node_we / mat_we say which table the word is for.
//////////////////////////////////////////////////////////////////////////////////
module packet_parser #(
    parameter integer MAX_TRIANGLES = 128,
    parameter integer TAW           = 7,
    parameter integer MAX_RAYS      = 4096,
    parameter integer RAW           = 12,
    parameter integer MAX_NODES     = 255,      // [BVH] 2*MAX_TRIANGLES-1
    parameter integer MAX_MATERIALS = 16        // [BVH]
)(
    input  wire           clk,
    input  wire           rst,
    input  wire [7:0]     rx_data,
    input  wire           rx_valid,

    // table writes (triangles, BVH nodes, materials)
    output reg            tri_we,
    output reg            node_we,
    output reg            mat_we,
    output reg  [7:0]     tbl_idx,       // record index
    output reg  [4:0]     tbl_slot,      // word index inside the record
    output reg  [31:0]    tbl_wdata,
    output reg  [15:0]    tri_count,
    output reg  [15:0]    node_count,
    output reg  [15:0]    mat_count,
    output reg            tris_done,
    output reg            nodes_done,
    output reg            mats_done,

    // rays
    output reg            ray_we,
    output reg  [RAW-1:0] ray_addr,
    output reg  [191:0]   ray_wdata,     // {dir, origin}
    output reg  [15:0]    ray_count,
    output reg            rays_done,

    // camera
    output reg  [15:0]    cam_xres,
    output reg  [15:0]    cam_yres,
    output wire [31:0]    cam_fov,
    output wire [95:0]    cam_pos,
    output wire [95:0]    cam_fwd,
    output wire [95:0]    cam_right,
    output wire [95:0]    cam_up,
    output reg            cam_done,

    // shared by ray and camera packets
    output reg  [7:0]     bounces,
    output reg  [7:0]     flags,
    output reg  [31:0]    seed,

    output reg            packet_error
);
    localparam [2:0] S_SYNC = 3'd0, S_TYPE = 3'd1, S_HDR = 3'd2, S_HDRDONE = 3'd3,
                     S_TDATA = 3'd4, S_RDATA = 3'd5, S_CDATA = 3'd6;
    localparam [2:0] P_TRI = 3'd0, P_RAY = 3'd1, P_CAM = 3'd2, P_BVH = 3'd3, P_MAT = 3'd4;
    localparam [4:0] TRI_WORDS = 5'd22, NODE_WORDS = 5'd7, MAT_WORDS = 5'd8;

    reg [2:0]   state;
    reg [2:0]   ptype;
    reg [3:0]   hdr_i, hdr_last;
    reg [79:0]  hbuf;
    reg [1:0]   byte_in_word;
    reg [23:0]  word_lo;
    reg [4:0]   slot;
    reg [4:0]   slot_last;     // words per record - 1 of the current table packet
    reg [15:0]  item;
    reg [15:0]  tbl_count;     // records in the current table packet
    reg [159:0] ray_acc;
    reg [415:0] cam_buf;       // {up, right, fwd, pos, fov}
    reg         done_t, done_n, done_m, done_r, done_c;

    wire [31:0] word = {rx_data, word_lo};

    assign cam_fov   = cam_buf[31:0];
    assign cam_pos   = cam_buf[127:32];
    assign cam_fwd   = cam_buf[223:128];
    assign cam_right = cam_buf[319:224];
    assign cam_up    = cam_buf[415:320];

    // table packet: record limit and words per record
    reg [15:0] tbl_max;
    reg [4:0]  tbl_words;
    always @* begin
        case (ptype)
            P_BVH:   begin tbl_max = MAX_NODES;     tbl_words = NODE_WORDS; end
            P_MAT:   begin tbl_max = MAX_MATERIALS; tbl_words = MAT_WORDS;  end
            default: begin tbl_max = MAX_TRIANGLES; tbl_words = TRI_WORDS;  end
        endcase
    end

    always @(posedge clk) begin
        if (rst) begin
            state <= S_SYNC; tri_we <= 0; node_we <= 0; mat_we <= 0; ray_we <= 0;
            tris_done <= 0; nodes_done <= 0; mats_done <= 0; rays_done <= 0; cam_done <= 0;
            packet_error <= 0;
            done_t <= 0; done_n <= 0; done_m <= 0; done_r <= 0; done_c <= 0;
            tri_count <= 0; node_count <= 0; mat_count <= 0; ray_count <= 0;
            cam_xres <= 0; cam_yres <= 0;
            bounces <= 0; flags <= 0; seed <= 0;
            byte_in_word <= 0; slot <= 0; slot_last <= 0; item <= 0; tbl_count <= 0;
            hdr_i <= 0; hdr_last <= 0; ptype <= P_TRI;
        end else begin
            tri_we       <= 1'b0;
            node_we      <= 1'b0;
            mat_we       <= 1'b0;
            ray_we       <= 1'b0;
            packet_error <= 1'b0;
            tris_done    <= done_t;  done_t <= 1'b0;   // one cycle after the last write
            nodes_done   <= done_n;  done_n <= 1'b0;
            mats_done    <= done_m;  done_m <= 1'b0;
            rays_done    <= done_r;  done_r <= 1'b0;
            cam_done     <= done_c;  done_c <= 1'b0;

            if (state == S_HDRDONE) begin              // header complete (no byte consumed)
                byte_in_word <= 0; slot <= 0; item <= 0;
                case (ptype)
                    P_RAY: begin
                        ray_count <= hbuf[15:0];
                        bounces   <= hbuf[23:16];
                        flags     <= hbuf[31:24];
                        seed      <= hbuf[63:32];
                        if (hbuf[15:0] > MAX_RAYS)    begin packet_error <= 1'b1; state <= S_SYNC; end
                        else if (hbuf[15:0] == 16'd0) begin done_r <= 1'b1;       state <= S_SYNC; end
                        else                                state <= S_RDATA;
                    end
                    P_CAM: begin
                        cam_xres <= hbuf[15:0];
                        cam_yres <= hbuf[31:16];
                        bounces  <= hbuf[39:32];
                        flags    <= hbuf[47:40];
                        seed     <= hbuf[79:48];
                        state    <= S_CDATA;
                    end
                    default: begin                     // P_TRI, P_BVH, P_MAT
                        tbl_count <= hbuf[15:0];
                        slot_last <= tbl_words - 1'b1;
                        if (hbuf[15:0] > tbl_max) begin packet_error <= 1'b1; state <= S_SYNC; end
                        else begin
                            case (ptype)
                                P_BVH:   node_count <= hbuf[15:0];
                                P_MAT:   mat_count  <= hbuf[15:0];
                                default: tri_count  <= hbuf[15:0];
                            endcase
                            if (hbuf[15:0] == 16'd0) begin
                                case (ptype)
                                    P_BVH:   done_n <= 1'b1;
                                    P_MAT:   done_m <= 1'b1;
                                    default: done_t <= 1'b1;
                                endcase
                                state <= S_SYNC;
                            end else
                                state <= S_TDATA;
                        end
                    end
                endcase
            end else if (rx_valid) begin
                case (state)
                    S_SYNC: if (rx_data == 8'hA5) state <= S_TYPE;

                    S_TYPE: begin
                        hdr_i <= 0;
                        if      (rx_data == 8'h5A) begin ptype <= P_TRI; hdr_last <= 4'd1; state <= S_HDR; end
                        else if (rx_data == 8'h5B) begin ptype <= P_RAY; hdr_last <= 4'd7; state <= S_HDR; end
                        else if (rx_data == 8'h5C) begin ptype <= P_CAM; hdr_last <= 4'd9; state <= S_HDR; end
                        else if (rx_data == 8'h5E) begin ptype <= P_BVH; hdr_last <= 4'd1; state <= S_HDR; end
                        else if (rx_data == 8'h5F) begin ptype <= P_MAT; hdr_last <= 4'd1; state <= S_HDR; end
                        else if (rx_data != 8'hA5) state <= S_SYNC;
                    end

                    S_HDR: begin
                        hbuf[8*hdr_i +: 8] <= rx_data;
                        hdr_i <= hdr_i + 1'b1;
                        if (hdr_i == hdr_last) state <= S_HDRDONE;
                    end

                    S_TDATA: begin
                        if (byte_in_word != 2'd3) begin
                            word_lo[8*byte_in_word +: 8] <= rx_data;
                            byte_in_word <= byte_in_word + 1'b1;
                        end else begin
                            byte_in_word <= 0;
                            tri_we    <= (ptype == P_TRI);
                            node_we   <= (ptype == P_BVH);
                            mat_we    <= (ptype == P_MAT);
                            tbl_idx   <= item[7:0];
                            tbl_slot  <= slot;
                            tbl_wdata <= word;
                            if (slot == slot_last) begin
                                slot <= 0;
                                if (item == tbl_count - 1'b1) begin
                                    case (ptype)
                                        P_BVH:   done_n <= 1'b1;
                                        P_MAT:   done_m <= 1'b1;
                                        default: done_t <= 1'b1;
                                    endcase
                                    state <= S_SYNC;
                                end else item <= item + 1'b1;
                            end else
                                slot <= slot + 1'b1;
                        end
                    end

                    S_RDATA: begin
                        if (byte_in_word != 2'd3) begin
                            word_lo[8*byte_in_word +: 8] <= rx_data;
                            byte_in_word <= byte_in_word + 1'b1;
                        end else begin
                            byte_in_word <= 0;
                            if (slot == 5'd5) begin
                                slot      <= 0;
                                ray_we    <= 1'b1;
                                ray_addr  <= item[RAW-1:0];
                                ray_wdata <= {word, ray_acc};
                                if (item == ray_count - 1'b1) begin done_r <= 1'b1; state <= S_SYNC; end
                                else item <= item + 1'b1;
                            end else begin
                                ray_acc <= {word, ray_acc[159:32]};
                                slot    <= slot + 1'b1;
                            end
                        end
                    end

                    S_CDATA: begin
                        if (byte_in_word != 2'd3) begin
                            word_lo[8*byte_in_word +: 8] <= rx_data;
                            byte_in_word <= byte_in_word + 1'b1;
                        end else begin
                            byte_in_word <= 0;
                            cam_buf <= {word, cam_buf[415:32]};
                            if (slot == 5'd12) begin done_c <= 1'b1; state <= S_SYNC; end
                            else slot <= slot + 1'b1;
                        end
                    end

                    default: state <= S_SYNC;
                endcase
            end
        end
    end
endmodule
