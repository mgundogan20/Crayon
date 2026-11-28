`timescale 1ns / 1ps
// Builds the light list after a scene load (RtScene.FindLights): every triangle whose material is
// not the background (0) and has non-zero emission is appended, in triangle order, with its
// centroid v0 + (e1 + e2) / 3 precomputed once. Shading then reads one light-list entry per shadow
// ray instead of fetching and reducing the light triangle every time.
// The division by 3 is a bit-serial restoring divider (no DSPs; this runs once per load).
module rt_light_builder #(
    parameter integer TAW = 11,
    parameter integer LAW = 11
)(
    input  wire               clk,
    input  wire               rst,
    input  wire               start,         // scene load finished
    input  wire [15:0]        tri_count,
    output reg  [TAW-1:0]     tri_addr,      // triangle memory, 2-cycle read
    input  wire [607:0]       tri_data,
    output wire [7:0]         mat_idx,
    input  wire [137:0]       mat,
    output reg                light_we,
    output reg  [LAW-1:0]     light_waddr,
    output reg  [103:0]       light_wdata,   // {mat[7:0], cz, cy, cx}
    output reg                busy,
    output reg                ready,
    output reg  [LAW:0]       light_count
);
    localparam [2:0] IDLE = 3'd0, READ = 3'd1, WAIT = 3'd2, CHECK = 3'd3, DIV = 3'd4, WRITE = 3'd5, NEXT = 3'd6;
    reg [2:0]  state;
    reg [1:0]  wait_n;
    reg [15:0] index;
    reg [5:0]  bit_n;

    reg signed [31:0] v0x, v0y, v0z;
    reg [7:0]  mat_r;
    reg [32:0] ax, ay, az;      // |e1 + e2|
    reg        nx, ny, nz;
    reg [32:0] qx, qy, qz;
    reg [2:0]  rx, ry, rz;

    assign mat_idx = tri_data[7:0];
    wire is_light = (tri_data[31:0] != 0) && (tri_data[31:8] == 0) && mat[137];

    wire signed [32:0] sx = $signed({tri_data[159], tri_data[159:128]}) + $signed({tri_data[255], tri_data[255:224]});
    wire signed [32:0] sy = $signed({tri_data[191], tri_data[191:160]}) + $signed({tri_data[287], tri_data[287:256]});
    wire signed [32:0] sz = $signed({tri_data[223], tri_data[223:192]}) + $signed({tri_data[319], tri_data[319:288]});

    // One restoring-division step by 3
    function automatic [35:0] div3_step(input [2:0] r, input b, input [32:0] q);
        reg [2:0] t;
        begin
            t = {r[1:0], b};
            if (t >= 3) div3_step = {t - 3'd3, q[31:0], 1'b1};
            else        div3_step = {t, q[31:0], 1'b0};
        end
    endfunction

    wire [35:0] stepx = div3_step(rx, ax[bit_n], qx);
    wire [35:0] stepy = div3_step(ry, ay[bit_n], qy);
    wire [35:0] stepz = div3_step(rz, az[bit_n], qz);

    wire signed [32:0] cqx = nx ? -$signed(qx) : $signed(qx);
    wire signed [32:0] cqy = ny ? -$signed(qy) : $signed(qy);
    wire signed [32:0] cqz = nz ? -$signed(qz) : $signed(qz);

    always @(posedge clk) begin
        light_we <= 1'b0;
        if (rst) begin
            state <= IDLE;
            busy <= 1'b0;
            ready <= 1'b0;
            light_count <= 0;
            tri_addr <= 0;
        end else begin
            case (state)
                IDLE: if (start) begin
                    busy <= 1'b1;
                    ready <= 1'b0;
                    index <= 0;
                    light_count <= 0;
                    state <= (tri_count == 0) ? NEXT : READ;
                end
                READ: begin
                    tri_addr <= index[TAW-1:0];
                    wait_n <= 2'd3;
                    state <= WAIT;
                end
                WAIT: begin
                    // address register + 2-cycle memory
                    if (wait_n == 2'd1) state <= CHECK;
                    wait_n <= wait_n - 1'b1;
                end
                CHECK: begin
                    if (is_light && light_count < (1 << LAW)) begin
                        v0x <= tri_data[63:32]; v0y <= tri_data[95:64]; v0z <= tri_data[127:96];
                        mat_r <= tri_data[7:0];
                        ax <= sx[32] ? -sx : sx; nx <= sx[32];
                        ay <= sy[32] ? -sy : sy; ny <= sy[32];
                        az <= sz[32] ? -sz : sz; nz <= sz[32];
                        qx <= 0; qy <= 0; qz <= 0;
                        rx <= 0; ry <= 0; rz <= 0;
                        bit_n <= 6'd32;
                        state <= DIV;
                    end else begin
                        state <= NEXT;
                    end
                end
                DIV: begin
                    {rx, qx} <= stepx;
                    {ry, qy} <= stepy;
                    {rz, qz} <= stepz;
                    if (bit_n == 0) state <= WRITE;
                    else bit_n <= bit_n - 1'b1;
                end
                WRITE: begin
                    light_we    <= 1'b1;
                    light_waddr <= light_count[LAW-1:0];
                    light_wdata <= {mat_r, v0z + cqz[31:0], v0y + cqy[31:0], v0x + cqx[31:0]};
                    light_count <= light_count + 1'b1;
                    state <= NEXT;
                end
                NEXT: begin
                    if (index + 1 >= tri_count) begin
                        busy <= 1'b0;
                        ready <= 1'b1;
                        state <= IDLE;
                    end else begin
                        index <= index + 1'b1;
                        state <= READ;
                    end
                end
                default: state <= IDLE;
            endcase
            if (start && state != IDLE) begin
                // A new load restarts the scan
                busy <= 1'b1;
                ready <= 1'b0;
                index <= 0;
                light_count <= 0;
                state <= (tri_count == 0) ? NEXT : READ;
            end
        end
    end
endmodule
