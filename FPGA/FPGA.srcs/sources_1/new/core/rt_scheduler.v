`timescale 1ns / 1ps
// Ray scheduler: owns NS ray slots and moves each pixel's path through the accelerator, following
// FakePGACore.TracePixel:
//
//   GEN -> (TRACE -> SHADE [-> SHADOW]) x bounces -> WRITE
//
// Every cycle it can dispatch a new pixel, issue one job to the shading pipeline, start one ray in
// the traversal engine, and retire one pixel to the frame buffer. Slots wait in the pipelines in
// parallel, so traversal, shading, and the frame-buffer write of different pixels overlap.
//
// Exact shortcuts that skip work FakePGA would repeat with the same result:
//  - a ray that missed is unchanged, so later bounces would miss again: they are shaded as misses
//    without tracing;
//  - a path whose throughput became zero gains nothing from further bounces: it is retired.
module rt_scheduler #(
    parameter integer NS   = 32,
    parameter integer SW   = 5,
    parameter integer TAW  = 11,
    parameter integer FBAW = 14
)(
    input  wire                clk,
    input  wire                rst,
    input  wire                start,
    input  wire [8:0]          xres, yres,    // 1 .. 256
    input  wire [2:0]          bounces,
    output reg                 busy,
    output reg                 done,          // pulse

    // Shading pipeline job
    output reg                 sh_valid,
    output reg                 sh_mode,
    output reg  [SW-1:0]       sh_slot,
    output reg  [15:0]         sh_pixel,
    output reg  [7:0]          sh_px, sh_py,
    output reg  [2:0]          sh_bounce,
    output reg  signed [31:0]  sh_ox, sh_oy, sh_oz,
    output reg  signed [17:0]  sh_dx, sh_dy, sh_dz,
    output reg  signed [17:0]  sh_rcx, sh_rcy, sh_rcz,
    output reg  signed [31:0]  sh_ax, sh_ay, sh_az,
    output reg                 sh_hit,
    output reg  signed [31:0]  sh_t,
    output reg  signed [17:0]  sh_u, sh_v,
    output reg  [TAW-1:0]      sh_tri,

    // Shading result
    input  wire                sr_valid,
    input  wire                sr_mode,
    input  wire [SW-1:0]       sr_slot,
    input  wire                sr_hit,
    input  wire signed [31:0]  sr_ox, sr_oy, sr_oz,
    input  wire signed [17:0]  sr_dx, sr_dy, sr_dz,
    input  wire signed [17:0]  sr_rcx, sr_rcy, sr_rcz,
    input  wire signed [31:0]  sr_ax, sr_ay, sr_az,
    input  wire                sr_shadow,
    input  wire signed [17:0]  sr_sdx, sr_sdy, sr_sdz,
    input  wire signed [31:0]  sr_stmax,
    input  wire signed [31:0]  sr_cx, sr_cy, sr_cz,

    // Traversal engine
    output reg                 tr_valid,
    output reg  [SW-1:0]       tr_slot,
    output reg  signed [31:0]  tr_ox, tr_oy, tr_oz,
    output reg  signed [17:0]  tr_dx, tr_dy, tr_dz,
    output reg  signed [31:0]  tr_tmax,
    input  wire                td_valid,
    input  wire [SW-1:0]       td_slot,
    input  wire                td_hit,
    input  wire signed [31:0]  td_t,
    input  wire signed [17:0]  td_u, td_v,
    input  wire [TAW-1:0]      td_tri,
    input  wire [7:0]          td_mat,
    output wire [7:0]          mat_idx,       // emissive check of a shadow ray's blocker
    input  wire                mat_emissive,

    // Frame buffer
    input  wire                clear_stats,
    output reg                 fb_we,
    output reg  [FBAW-1:0]     fb_addr,
    output reg  [23:0]         fb_data,       // {B, G, R}

    output reg  [31:0]         shadow_rays,
    output reg  [31:0]         primary_rays
);
    localparam [2:0] P_FREE = 3'd0, P_GEN = 3'd1, P_SHADE = 3'd2, P_TRACE = 3'd3,
                     P_SHADOW = 3'd4, P_WRITE = 3'd5, P_WAIT = 3'd6;
    localparam signed [31:0] FAR = 32'sh7FFFFFFF;   // FakePGACore.FarDistance, saturated

    reg [2:0]          ph    [0:NS-1];
    reg                shw   [0:NS-1];    // the slot's ray in traversal is a shadow ray
    reg [15:0]         s_pix [0:NS-1];
    reg [7:0]          s_px  [0:NS-1], s_py [0:NS-1];
    reg [2:0]          s_b   [0:NS-1];
    reg signed [31:0]  s_ox  [0:NS-1], s_oy [0:NS-1], s_oz [0:NS-1];
    reg signed [17:0]  s_dx  [0:NS-1], s_dy [0:NS-1], s_dz [0:NS-1];
    reg signed [17:0]  s_rcx [0:NS-1], s_rcy[0:NS-1], s_rcz[0:NS-1];
    reg signed [31:0]  s_ax  [0:NS-1], s_ay [0:NS-1], s_az [0:NS-1];
    reg                s_hit [0:NS-1];
    reg                s_miss[0:NS-1];
    reg signed [31:0]  s_t   [0:NS-1];
    reg signed [17:0]  s_u   [0:NS-1], s_v  [0:NS-1];
    reg [TAW-1:0]      s_tri [0:NS-1];
    reg signed [17:0]  s_sdx [0:NS-1], s_sdy[0:NS-1], s_sdz[0:NS-1];
    reg signed [31:0]  s_stm [0:NS-1];
    reg signed [31:0]  s_cx  [0:NS-1], s_cy [0:NS-1], s_cz [0:NS-1];

    reg [NS-1:0] req_free, req_shade, req_trace, req_write;
    reg [NS-1:0] in_use, is_shade, is_shadow;
    integer k;
    always @* begin
        for (k = 0; k < NS; k = k + 1) begin
            req_free[k]  = ph[k] == P_FREE;
            req_shade[k] = ph[k] == P_GEN || ph[k] == P_SHADE;
            req_trace[k] = ph[k] == P_TRACE || ph[k] == P_SHADOW;
            req_write[k] = ph[k] == P_WRITE;
            in_use[k]    = ph[k] != P_FREE;
            is_shade[k]  = ph[k] == P_SHADE;
            is_shadow[k] = ph[k] == P_SHADOW;
        end
    end

    // Pixel dispatch order: x fastest, as pixel index y * xres + x
    reg [8:0]  nx, ny;
    reg [15:0] npix;
    wire dispatching = busy && (ny != yres);

    wire any_free, any_shade, any_trace, any_write;
    wire [SW-1:0] g_free, g_shade, g_trace, g_write;
    wire [NS-1:0] oh_free, oh_shade, oh_trace, oh_write;
    rt_rr_arb #(.N(NS), .SW(SW)) arb_free (.clk(clk), .rst(rst), .req(req_free),  .take(dispatching), .any(any_free),  .onehot(oh_free), .grant(g_free));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_shade(.clk(clk), .rst(rst), .req(req_shade), .take(1'b1), .any(any_shade), .onehot(oh_shade), .grant(g_shade));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_trace(.clk(clk), .rst(rst), .req(req_trace), .take(1'b1), .any(any_trace), .onehot(oh_trace), .grant(g_trace));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_write(.clk(clk), .rst(rst), .req(req_write), .take(1'b1), .any(any_write), .onehot(oh_write), .grant(g_write));

    assign mat_idx = td_mat;

    // Display quantization (FakePGACore.ToByte): clamp to [0, 1], round(c * 255)
    function automatic [7:0] to_byte(input signed [31:0] c);
        reg [40:0] scaled;
        begin
            if (c <= 0)                 to_byte = 8'd0;
            else if (c >= 32'sd65536)   to_byte = 8'd255;
            else begin
                scaled  = ({9'd0, c} << 8) - {9'd0, c} + 41'd32768;
                to_byte = scaled[23:16];
            end
        end
    endfunction

    function automatic signed [31:0] sat_add(input signed [31:0] a, input signed [31:0] b);
        reg signed [32:0] s;
        begin
            s = {a[31], a} + {b[31], b};
            if (s > 33'sd2147483647)       sat_add = 32'sh7FFFFFFF;
            else if (s < -33'sd2147483647) sat_add = -32'sh7FFFFFFF;
            else                           sat_add = s[31:0];
        end
    endfunction


    wire lit = !td_hit || mat_emissive;

    // Completion pipeline registers
    reg               td1_valid, td1_hit, td1_lit, td2_valid, td2_lit, eb1_valid, eb2_valid;
    reg [SW-1:0]      td1_slot, td2_slot, eb1_slot, eb2_slot;
    reg signed [31:0] td1_t;
    reg signed [17:0] td1_u, td1_v;
    reg [TAW-1:0]     td1_tri;
    reg signed [31:0] td2_ax, td2_ay, td2_az, td2_cx, td2_cy, td2_cz;
    reg               ea1_valid, ea2_valid;
    reg [SW-1:0]      ea1_slot, ea2_slot;
    reg [2:0]         ea2_b, eb2_b;
    reg               ea2_rc0, ea2_miss, eb2_rc0, eb2_miss;

    // Issue pipeline registers
    reg          sh_go1, sh_mode1, tr_go1, tr_shadow1, wr_go1, wr_go2, fr_go1;
    reg [SW-1:0] sh_sel1, tr_sel1, wr_sel1, fr_sel1;
    reg [7:0]    fr_px1, fr_py1;
    reg [15:0]   fr_pix1;
    reg [FBAW-1:0] wr_pix2;
    reg signed [31:0] wr_ax2, wr_ay2, wr_az2;
    // Quantized pixel, as separate wires: calling to_byte inside the nonblocking assignment is
    // mis-simulated by Verilator at -O2 (the frame buffer received zeros); synthesis is the same
    wire [7:0] wr_bx2 = to_byte(wr_ax2);
    wire [7:0] wr_by2 = to_byte(wr_ay2);
    wire [7:0] wr_bz2 = to_byte(wr_az2);

    integer i;
    always @(posedge clk) begin
        sh_valid <= 1'b0;
        tr_valid <= 1'b0;
        fb_we    <= 1'b0;
        done     <= 1'b0;
        if (rst) begin
            for (i = 0; i < NS; i = i + 1) ph[i] <= P_FREE;
            busy <= 1'b0;
            ny <= 0;
            sh_go1 <= 1'b0;
            tr_go1 <= 1'b0;
            fr_go1 <= 1'b0;
            td1_valid <= 1'b0;
            td2_valid <= 1'b0;
            eb1_valid <= 1'b0;
            eb2_valid <= 1'b0;
            ea1_valid <= 1'b0;
            ea2_valid <= 1'b0;
            wr_go1 <= 1'b0;
            wr_go2 <= 1'b0;
            shadow_rays <= 0;
            primary_rays <= 0;
        end else begin
            if (start && !busy) begin
                busy <= 1'b1;
                nx <= 0; ny <= 0; npix <= 0;
            end
            if (clear_stats) begin   // once per render command, not per sample pass
                shadow_rays <= 0;
                primary_rays <= 0;
            end

            // Retire when every pixel has been dispatched and every slot is free again
            if (busy && !start && ny == yres && in_use == 0 && !fr_go1 && !wr_go1 && !wr_go2 && !fb_we) begin
                busy <= 1'b0;
                done <= 1'b1;
            end

            // New pixel
            fr_go1 <= dispatching && any_free;
            if (dispatching && any_free) begin
                fr_sel1 <= g_free;
                fr_px1  <= nx[7:0];
                fr_py1  <= ny[7:0];
                fr_pix1 <= npix;
                npix <= npix + 1'b1;
                if (nx + 1'b1 == xres) begin
                    nx <= 0;
                    ny <= ny + 1'b1;
                end else begin
                    nx <= nx + 1'b1;
                end
            end

            // Issue is split for timing: cycle 1 arbitrates and parks the slot in P_WAIT, cycle 2
            // reads the slot's registers through the registered grant.

            if (fr_go1) begin
                ph[fr_sel1]    <= P_GEN;
                s_px[fr_sel1]  <= fr_px1;
                s_py[fr_sel1]  <= fr_py1;
                s_pix[fr_sel1] <= fr_pix1;
            end

            // Slots granted this cycle wait until their stage-2 read
            for (i = 0; i < NS; i = i + 1)
                if (oh_shade[i] || oh_trace[i] || oh_write[i] || (dispatching && oh_free[i])) ph[i] <= P_WAIT;

            // Shading / generation job
            sh_go1 <= any_shade;
            if (any_shade) begin
                sh_sel1  <= g_shade;
                sh_mode1 <= |(oh_shade & is_shade);
            end
            if (sh_go1) begin
                sh_valid  <= 1'b1;
                sh_mode   <= sh_mode1;
                sh_slot   <= sh_sel1;
                sh_pixel  <= s_pix[sh_sel1];
                sh_px     <= s_px[sh_sel1];
                sh_py     <= s_py[sh_sel1];
                sh_bounce <= s_b[sh_sel1];
                sh_ox <= s_ox[sh_sel1]; sh_oy <= s_oy[sh_sel1]; sh_oz <= s_oz[sh_sel1];
                sh_dx <= s_dx[sh_sel1]; sh_dy <= s_dy[sh_sel1]; sh_dz <= s_dz[sh_sel1];
                sh_rcx <= s_rcx[sh_sel1]; sh_rcy <= s_rcy[sh_sel1]; sh_rcz <= s_rcz[sh_sel1];
                sh_ax <= s_ax[sh_sel1]; sh_ay <= s_ay[sh_sel1]; sh_az <= s_az[sh_sel1];
                sh_hit <= s_hit[sh_sel1];
                sh_t   <= s_t[sh_sel1];
                sh_u   <= s_u[sh_sel1];
                sh_v   <= s_v[sh_sel1];
                sh_tri <= s_tri[sh_sel1];
                if (!sh_mode1) primary_rays <= primary_rays + 1'b1;
            end

            // Traversal job: the path ray, or the shadow ray from the same origin
            tr_go1 <= any_trace;
            if (any_trace) begin
                tr_sel1      <= g_trace;
                tr_shadow1   <= |(oh_trace & is_shadow);
            end
            if (tr_go1) begin
                shw[tr_sel1] <= tr_shadow1;
                tr_valid <= 1'b1;
                tr_slot  <= tr_sel1;
                tr_ox <= s_ox[tr_sel1]; tr_oy <= s_oy[tr_sel1]; tr_oz <= s_oz[tr_sel1];
                if (tr_shadow1) begin
                    tr_dx <= s_sdx[tr_sel1]; tr_dy <= s_sdy[tr_sel1]; tr_dz <= s_sdz[tr_sel1];
                    tr_tmax <= s_stm[tr_sel1];
                    shadow_rays <= shadow_rays + 1'b1;
                end else begin
                    tr_dx <= s_dx[tr_sel1]; tr_dy <= s_dy[tr_sel1]; tr_dz <= s_dz[tr_sel1];
                    tr_tmax <= FAR;
                end
            end

            // Finished pixel: arbitrate, read the slot, then quantize and write
            wr_go1 <= any_write;
            if (any_write) wr_sel1 <= g_write;
            wr_go2 <= wr_go1;
            if (wr_go1) begin
                ph[wr_sel1] <= P_FREE;
                wr_pix2 <= s_pix[wr_sel1][FBAW-1:0];
                wr_ax2  <= s_ax[wr_sel1];
                wr_ay2  <= s_ay[wr_sel1];
                wr_az2  <= s_az[wr_sel1];
            end
            if (wr_go2) begin
                fb_we   <= 1'b1;
                fb_addr <= wr_pix2;
                fb_data <= {wr_bz2, wr_by2, wr_bx2};
            end

            // Shading result
            if (sr_valid) begin
                s_ox[sr_slot] <= sr_ox; s_oy[sr_slot] <= sr_oy; s_oz[sr_slot] <= sr_oz;
                s_dx[sr_slot] <= sr_dx; s_dy[sr_slot] <= sr_dy; s_dz[sr_slot] <= sr_dz;
                s_rcx[sr_slot] <= sr_rcx; s_rcy[sr_slot] <= sr_rcy; s_rcz[sr_slot] <= sr_rcz;
                s_ax[sr_slot] <= sr_ax; s_ay[sr_slot] <= sr_ay; s_az[sr_slot] <= sr_az;
                if (!sr_mode) begin
                    s_b[sr_slot] <= 3'd0;
                    s_hit[sr_slot] <= 1'b0;
                    s_miss[sr_slot] <= 1'b0;
                    ph[sr_slot] <= (bounces == 0) ? P_WRITE : P_TRACE;
                end else begin
                    s_miss[sr_slot] <= !sr_hit;
                    s_sdx[sr_slot] <= sr_sdx; s_sdy[sr_slot] <= sr_sdy; s_sdz[sr_slot] <= sr_sdz;
                    s_stm[sr_slot] <= sr_stmax;
                    s_cx[sr_slot] <= sr_cx; s_cy[sr_slot] <= sr_cy; s_cz[sr_slot] <= sr_cz;
                    // Without a shadow ray the bounce ends; decided next cycle (slot stays in P_WAIT)
                    if (sr_shadow) ph[sr_slot] <= P_SHADOW;
                end
            end

            // Traversal result, staged for timing (the slot stays in P_WAIT throughout):
            // T1 registers the result and the blocker's emissive flag, T2 reads the slot,
            // T3 adds the light contribution and ends the bounce
            td1_valid <= td_valid;
            if (td_valid) begin
                td1_slot <= td_slot; td1_hit <= td_hit; td1_t <= td_t; td1_u <= td_u; td1_v <= td_v;
                td1_tri <= td_tri; td1_lit <= lit;
            end
            td2_valid <= 1'b0;
            if (td1_valid) begin
                if (!shw[td1_slot]) begin
                    s_hit[td1_slot] <= td1_hit;
                    s_t[td1_slot]   <= td1_t;
                    s_u[td1_slot]   <= td1_u;
                    s_v[td1_slot]   <= td1_v;
                    s_tri[td1_slot] <= td1_tri;
                    ph[td1_slot]    <= P_SHADE;
                end else begin
                    td2_valid <= 1'b1;
                    td2_slot  <= td1_slot;
                    td2_lit   <= td1_lit;
                    td2_ax <= s_ax[td1_slot]; td2_ay <= s_ay[td1_slot]; td2_az <= s_az[td1_slot];
                    td2_cx <= s_cx[td1_slot]; td2_cy <= s_cy[td1_slot]; td2_cz <= s_cz[td1_slot];
                end
            end
            if (td2_valid && td2_lit) begin
                // Lit unless the first thing on the way is a non-emissive surface
                s_ax[td2_slot] <= sat_add(td2_ax, td2_cx);
                s_ay[td2_slot] <= sat_add(td2_ay, td2_cy);
                s_az[td2_slot] <= sat_add(td2_az, td2_cz);
            end

            // End of bounce (from a shading result without shadow ray, or a finished shadow ray):
            // E1 reads the slot's bounce count, throughput and miss flag; E2 picks the next phase
            // Both sources can finish in the same cycle, so each has its own two stages
            ea1_valid <= sr_valid && sr_mode && !sr_shadow;
            ea1_slot  <= sr_slot;
            eb1_valid <= td2_valid;
            eb1_slot  <= td2_slot;
            ea2_valid <= ea1_valid;
            eb2_valid <= eb1_valid;
            if (ea1_valid) begin
                ea2_b    <= s_b[ea1_slot] + 1'b1;
                ea2_rc0  <= (s_rcx[ea1_slot] == 0) && (s_rcy[ea1_slot] == 0) && (s_rcz[ea1_slot] == 0);
                ea2_miss <= s_miss[ea1_slot];
                ea2_slot <= ea1_slot;
            end
            if (eb1_valid) begin
                eb2_b    <= s_b[eb1_slot] + 1'b1;
                eb2_rc0  <= (s_rcx[eb1_slot] == 0) && (s_rcy[eb1_slot] == 0) && (s_rcz[eb1_slot] == 0);
                eb2_miss <= s_miss[eb1_slot];
                eb2_slot <= eb1_slot;
            end
            if (ea2_valid) begin
                s_b[ea2_slot] <= ea2_b;
                ph[ea2_slot]  <= (ea2_b >= bounces || ea2_rc0) ? P_WRITE : (ea2_miss ? P_SHADE : P_TRACE);
            end
            if (eb2_valid) begin
                s_b[eb2_slot] <= eb2_b;
                ph[eb2_slot]  <= (eb2_b >= bounces || eb2_rc0) ? P_WRITE : (eb2_miss ? P_SHADE : P_TRACE);
            end
        end
    end
endmodule
