`timescale 1ns / 1ps
// Ray-tracing accelerator core.
//
//   rt_scheduler     ray slots, pixel dispatch, bounce sequencing, frame-buffer writes
//   rt_shade         primary-ray generation and per-hit shading, one ray per clock
//   rt_traversal     multithreaded BVH traversal: box, triangle, and stack steps every clock
//   rt_light_builder light list with precomputed centroids, built after each scene load
//   rt_mat_cache     decoded materials with four read ports
//   rt_frame_accum   frame buffer that sums the samples and returns their average
//
// Samples: a render command asks for N samples per pixel (1..256). The core runs N passes over the
// frame with seeds seed, seed+1, ..., seed+N-1, each summed into rt_frame_accum, and sets
// frame_valid after the last one. The cycle count and statistics cover all passes.
//
// Scene memories live outside (rt_system) because the UART loader shares them. While a render
// runs, the core owns node ports A/B and triangle port A; triangle port B always belongs to the
// core (light builder, then shading).
module rt_core #(
    parameter integer NS   = 32,
    parameter integer SW   = 5,
    parameter integer NAW  = 12,
    parameter integer TAW  = 11,
    parameter integer LAW  = 11,
    parameter integer FBAW = 14,
    parameter integer NM   = 16
)(
    input  wire                clk,
    input  wire                rst,

    input  wire                load_start,
    input  wire                load_done,
    input  wire [15:0]         node_count,
    input  wire [15:0]         tri_count,
    input  wire                mat_we,
    input  wire [7:0]          mat_waddr,
    input  wire [199:0]        mat_wdata,

    input  wire                render_start,
    input  wire [511:0]        render_params,

    output wire [NAW-1:0]      node_addr_a,
    output wire [NAW-1:0]      node_addr_b,
    input  wire [319:0]        node_a,
    input  wire [319:0]        node_b,
    output wire [TAW-1:0]      tri_addr_a,
    input  wire [607:0]        tri_a,
    output wire [TAW-1:0]      tri_addr_b,
    input  wire [607:0]        tri_b,

    input  wire [FBAW-1:0]     fb_raddr,
    output wire [23:0]         fb_rdata,

    output wire                render_busy,
    output wire [7:0]          status,
    output reg  [31:0]         cycles,
    output reg  [15:0]         frame_pixels,
    output wire [31:0]         box_steps,
    output wire [31:0]         tri_steps,
    output wire [31:0]         shadow_rays,
    output wire [31:0]         primary_rays
);
    function automatic signed [17:0] sat18(input signed [31:0] v);
        if (v > 32'sd131071)       sat18 = 18'sd131071;
        else if (v < -32'sd131071) sat18 = -18'sd131071;
        else                       sat18 = v[17:0];
    endfunction

    // ------------------------------------------------------------------ scene state
    wire          lb_busy, lb_ready;
    wire [LAW:0]  light_count;
    reg           scene_loaded;
    always @(posedge clk) begin
        if (rst || load_start) scene_loaded <= 1'b0;
        else if (load_done)    scene_loaded <= 1'b1;
    end
    wire scene_ready = scene_loaded && lb_ready && !lb_busy;

    // ------------------------------------------------------------------ render parameters
    wire [15:0] p_xres    = render_params[431:416];
    wire [15:0] p_yres    = render_params[447:432];
    wire [7:0]  p_bounces = render_params[455:448];
    wire [31:0] p_pixels  = p_xres * p_yres;
    wire [15:0] p_samples = render_params[511:496];

    reg signed [31:0] cam_ox, cam_oy, cam_oz;
    reg signed [17:0] cam_fx, cam_fy, cam_fz, cam_rx, cam_ry, cam_rz, cam_ux, cam_uy, cam_uz;
    reg [31:0]        cam_delta, seed;
    reg [8:0]         xres, yres;
    reg [2:0]         bounces;
    reg               shadows_on;
    reg               bad_render, frame_valid, sched_start, stats_clear;
    reg               in_render, finishing;
    reg  [8:0]        samples, pass;
    wire              accum_idle;

    wire sched_busy, sched_done;
    assign render_busy = in_render || sched_busy || sched_start;

    wire params_ok = p_xres != 0 && p_xres <= 256 && p_yres != 0 && p_yres <= 256 &&
                     p_pixels <= (1 << FBAW) && p_bounces <= 7 && node_count != 0 &&
                     p_samples != 0 && p_samples <= 256;
    wire accept = render_start && params_ok && scene_ready && !render_busy;

    // recip = ceil(2^24 / samples) for the frame-buffer average: restoring division of
    // 2^24 + samples - 1, one quotient bit per clock (25 clocks, long before the first pass ends)
    reg  [23:0] recip;
    reg  [24:0] div_n;
    reg  [9:0]  div_r;
    reg  [4:0]  div_i;
    reg         div_busy;
    wire [9:0]  div_t  = {div_r[8:0], div_n[24]};
    wire        div_ge = div_t >= {1'b0, samples};
    always @(posedge clk) begin
        if (rst) div_busy <= 1'b0;
        else if (accept) begin
            div_n    <= 25'h1000000 + p_samples[8:0] - 1'b1;
            div_r    <= 0;
            div_i    <= 5'd24;
            div_busy <= 1'b1;
        end else if (div_busy) begin
            div_n <= {div_n[23:0], div_ge};
            div_r <= div_ge ? div_t - {1'b0, samples} : div_t;
            div_i <= div_i - 1'b1;
            if (div_i == 0) begin
                div_busy <= 1'b0;
                recip    <= {div_n[22:0], div_ge};
            end
        end
    end

    always @(posedge clk) begin
        sched_start <= 1'b0;
        stats_clear <= 1'b0;
        if (rst) begin
            bad_render   <= 1'b0;
            frame_valid  <= 1'b0;
            cycles       <= 0;
            frame_pixels <= 0;
            in_render    <= 1'b0;
            finishing    <= 1'b0;
            samples      <= 9'd1;
            pass         <= 0;
        end else begin
            if (render_start) begin
                if (accept) begin
                    cam_ox <= render_params[31:0];   cam_oy <= render_params[63:32];  cam_oz <= render_params[95:64];
                    cam_fx <= sat18(render_params[127:96]);  cam_fy <= sat18(render_params[159:128]);
                    cam_fz <= sat18(render_params[191:160]);
                    cam_rx <= sat18(render_params[223:192]); cam_ry <= sat18(render_params[255:224]);
                    cam_rz <= sat18(render_params[287:256]);
                    cam_ux <= sat18(render_params[319:288]); cam_uy <= sat18(render_params[351:320]);
                    cam_uz <= sat18(render_params[383:352]);
                    cam_delta  <= render_params[415:384];
                    xres       <= p_xres[8:0];
                    yres       <= p_yres[8:0];
                    bounces    <= p_bounces[2:0];
                    shadows_on <= render_params[456];
                    seed       <= render_params[495:464];
                    frame_pixels <= p_pixels[15:0];
                    samples     <= p_samples[8:0];
                    pass        <= 0;
                    bad_render  <= 1'b0;
                    frame_valid <= 1'b0;
                    cycles      <= 0;
                    in_render   <= 1'b1;
                    sched_start <= 1'b1;
                    stats_clear <= 1'b1;
                end else begin
                    bad_render <= 1'b1;
                end
            end
            if (in_render) cycles <= cycles + 1'b1;
            if (sched_done) begin
                if (pass + 1'b1 < samples) begin   // next sample: same view, next seed
                    pass        <= pass + 1'b1;
                    seed        <= seed + 1'b1;
                    sched_start <= 1'b1;
                end else
                    finishing <= 1'b1;
            end
            if (finishing && accum_idle) begin     // the last sums are written
                finishing   <= 1'b0;
                in_render   <= 1'b0;
                frame_valid <= 1'b1;
            end
            if (load_start) frame_valid <= 1'b0;
        end
    end

    wire stack_overflow;
    assign status = {3'b000, bad_render, stack_overflow, frame_valid, render_busy || lb_busy, scene_ready};

    // ------------------------------------------------------------------ materials
    wire [7:0]   mi_a, mi_b, mi_c, mi_d;
    wire [137:0] m_a, m_b, m_c, m_d;
    rt_mat_cache #(.NM(NM)) mats(.clk(clk), .we(mat_we), .waddr(mat_waddr), .wdata(mat_wdata),
        .idx_a(mi_a), .idx_b(mi_b), .idx_c(mi_c), .idx_d(mi_d),
        .mat_a(m_a), .mat_b(m_b), .mat_c(m_c), .mat_d(m_d));

    // ------------------------------------------------------------------ light list
    wire [TAW-1:0] lb_tri_addr;
    wire           lb_we;
    wire [LAW-1:0] lb_waddr;
    wire [103:0]   lb_wdata;
    rt_light_builder #(.TAW(TAW), .LAW(LAW)) lights(
        .clk(clk), .rst(rst), .start(load_done), .tri_count(tri_count),
        .tri_addr(lb_tri_addr), .tri_data(tri_b), .mat_idx(mi_d), .mat(m_d),
        .light_we(lb_we), .light_waddr(lb_waddr), .light_wdata(lb_wdata),
        .busy(lb_busy), .ready(lb_ready), .light_count(light_count));

    wire [LAW-1:0] light_raddr;
    wire [103:0]   light_rdata;
    rt_dpram #(.W(104), .AW(LAW)) light_mem(.clk(clk), .we(lb_we), .waddr(lb_waddr), .wdata(lb_wdata),
        .raddr(light_raddr), .rdata(light_rdata));

    // ------------------------------------------------------------------ scheduler <-> units
    wire               sh_valid, sh_mode, sh_hit;
    wire [SW-1:0]      sh_slot;
    wire [15:0]        sh_pixel;
    wire [7:0]         sh_px, sh_py;
    wire [2:0]         sh_bounce;
    wire signed [31:0] sh_ox, sh_oy, sh_oz, sh_ax, sh_ay, sh_az, sh_t;
    wire signed [17:0] sh_dx, sh_dy, sh_dz, sh_rcx, sh_rcy, sh_rcz, sh_u, sh_v;
    wire [TAW-1:0]     sh_tri;

    wire               sr_valid, sr_mode, sr_hit, sr_shadow;
    wire [SW-1:0]      sr_slot;
    wire signed [31:0] sr_ox, sr_oy, sr_oz, sr_ax, sr_ay, sr_az, sr_stmax, sr_cx, sr_cy, sr_cz;
    wire signed [17:0] sr_dx, sr_dy, sr_dz, sr_rcx, sr_rcy, sr_rcz, sr_sdx, sr_sdy, sr_sdz;

    wire               tr_valid;
    wire [SW-1:0]      tr_slot;
    wire signed [31:0] tr_ox, tr_oy, tr_oz, tr_tmax;
    wire signed [17:0] tr_dx, tr_dy, tr_dz;

    wire               td_valid, td_hit;
    wire [SW-1:0]      td_slot;
    wire signed [31:0] td_t;
    wire signed [17:0] td_u, td_v;
    wire [TAW-1:0]     td_tri;
    wire [7:0]         td_mat;

    wire               fb_we;
    wire [FBAW-1:0]    fb_waddr;
    wire [23:0]        fb_wdata;

    rt_scheduler #(.NS(NS), .SW(SW), .TAW(TAW), .FBAW(FBAW)) scheduler(
        .clk(clk), .rst(rst), .start(sched_start), .xres(xres), .yres(yres), .bounces(bounces),
        .busy(sched_busy), .done(sched_done), .clear_stats(stats_clear),
        .sh_valid(sh_valid), .sh_mode(sh_mode), .sh_slot(sh_slot), .sh_pixel(sh_pixel),
        .sh_px(sh_px), .sh_py(sh_py), .sh_bounce(sh_bounce),
        .sh_ox(sh_ox), .sh_oy(sh_oy), .sh_oz(sh_oz), .sh_dx(sh_dx), .sh_dy(sh_dy), .sh_dz(sh_dz),
        .sh_rcx(sh_rcx), .sh_rcy(sh_rcy), .sh_rcz(sh_rcz), .sh_ax(sh_ax), .sh_ay(sh_ay), .sh_az(sh_az),
        .sh_hit(sh_hit), .sh_t(sh_t), .sh_u(sh_u), .sh_v(sh_v), .sh_tri(sh_tri),
        .sr_valid(sr_valid), .sr_mode(sr_mode), .sr_slot(sr_slot), .sr_hit(sr_hit),
        .sr_ox(sr_ox), .sr_oy(sr_oy), .sr_oz(sr_oz), .sr_dx(sr_dx), .sr_dy(sr_dy), .sr_dz(sr_dz),
        .sr_rcx(sr_rcx), .sr_rcy(sr_rcy), .sr_rcz(sr_rcz), .sr_ax(sr_ax), .sr_ay(sr_ay), .sr_az(sr_az),
        .sr_shadow(sr_shadow), .sr_sdx(sr_sdx), .sr_sdy(sr_sdy), .sr_sdz(sr_sdz), .sr_stmax(sr_stmax),
        .sr_cx(sr_cx), .sr_cy(sr_cy), .sr_cz(sr_cz),
        .tr_valid(tr_valid), .tr_slot(tr_slot), .tr_ox(tr_ox), .tr_oy(tr_oy), .tr_oz(tr_oz),
        .tr_dx(tr_dx), .tr_dy(tr_dy), .tr_dz(tr_dz), .tr_tmax(tr_tmax),
        .td_valid(td_valid), .td_slot(td_slot), .td_hit(td_hit), .td_t(td_t), .td_u(td_u), .td_v(td_v),
        .td_tri(td_tri), .td_mat(td_mat), .mat_idx(mi_c), .mat_emissive(m_c[137]),
        .fb_we(fb_we), .fb_addr(fb_waddr), .fb_data(fb_wdata),
        .shadow_rays(shadow_rays), .primary_rays(primary_rays));

    wire [TAW-1:0] sh_tri_addr;
    assign tri_addr_b = lb_busy ? lb_tri_addr : sh_tri_addr;

    rt_shade #(.SW(SW), .TAW(TAW), .LAW(LAW)) shade(
        .clk(clk), .rst(rst),
        .cam_ox(cam_ox), .cam_oy(cam_oy), .cam_oz(cam_oz),
        .cam_fx(cam_fx), .cam_fy(cam_fy), .cam_fz(cam_fz),
        .cam_rx(cam_rx), .cam_ry(cam_ry), .cam_rz(cam_rz),
        .cam_ux(cam_ux), .cam_uy(cam_uy), .cam_uz(cam_uz),
        .cam_delta(cam_delta), .half_x({1'b0, xres[8:1]}), .half_y({1'b0, yres[8:1]}),
        .seed(seed), .shadows_on(shadows_on), .light_count(light_count),
        .in_valid(sh_valid), .in_mode(sh_mode), .in_slot(sh_slot), .in_pixel(sh_pixel),
        .in_px(sh_px), .in_py(sh_py), .in_bounce(sh_bounce),
        .in_ox(sh_ox), .in_oy(sh_oy), .in_oz(sh_oz), .in_dx(sh_dx), .in_dy(sh_dy), .in_dz(sh_dz),
        .in_rcx(sh_rcx), .in_rcy(sh_rcy), .in_rcz(sh_rcz), .in_ax(sh_ax), .in_ay(sh_ay), .in_az(sh_az),
        .in_hit(sh_hit), .in_t(sh_t), .in_u(sh_u), .in_v(sh_v), .in_tri(sh_tri),
        .tri_addr(sh_tri_addr), .tri_data(tri_b), .light_addr(light_raddr), .light_data(light_rdata),
        .mat_idx_a(mi_a), .mat_a(m_a), .mat_idx_b(mi_b), .mat_b(m_b),
        .out_valid(sr_valid), .out_mode(sr_mode), .out_slot(sr_slot), .out_hit(sr_hit),
        .out_ox(sr_ox), .out_oy(sr_oy), .out_oz(sr_oz), .out_dx(sr_dx), .out_dy(sr_dy), .out_dz(sr_dz),
        .out_rcx(sr_rcx), .out_rcy(sr_rcy), .out_rcz(sr_rcz), .out_ax(sr_ax), .out_ay(sr_ay), .out_az(sr_az),
        .out_shadow(sr_shadow), .out_sdx(sr_sdx), .out_sdy(sr_sdy), .out_sdz(sr_sdz), .out_stmax(sr_stmax),
        .out_cx(sr_cx), .out_cy(sr_cy), .out_cz(sr_cz));

    wire [15:0] root_index = node_count - 1'b1;
    rt_traversal #(.NS(NS), .SW(SW), .NAW(NAW), .TAW(TAW)) traversal(
        .clk(clk), .rst(rst), .root(root_index[NAW-1:0]),
        .start_valid(tr_valid), .start_slot(tr_slot),
        .start_ox(tr_ox), .start_oy(tr_oy), .start_oz(tr_oz),
        .start_dx(tr_dx), .start_dy(tr_dy), .start_dz(tr_dz), .start_tmax(tr_tmax),
        .done_valid(td_valid), .done_slot(td_slot), .done_hit(td_hit), .done_t(td_t),
        .done_u(td_u), .done_v(td_v), .done_tri(td_tri), .done_mat(td_mat),
        .node_addr_a(node_addr_a), .node_addr_b(node_addr_b), .node_a(node_a), .node_b(node_b),
        .tri_addr(tri_addr_a), .tri_data(tri_a),
        .clear_stats(stats_clear), .stack_overflow(stack_overflow),
        .box_steps(box_steps), .tri_steps(tri_steps));

    // ------------------------------------------------------------------ frame buffer
    rt_frame_accum #(.AW(FBAW)) frame_buffer(.clk(clk),
        .render_active(in_render), .first_pass(pass == 0),
        .we(fb_we), .waddr(fb_waddr), .wdata(fb_wdata), .idle(accum_idle),
        .samples(samples), .recip(recip), .raddr(fb_raddr), .rdata(fb_rdata));
endmodule
