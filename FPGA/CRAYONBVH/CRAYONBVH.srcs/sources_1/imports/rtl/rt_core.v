`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// rt_core -- frame controller + datapath.
//
// Two ways to start a frame:
//  * ray packet    : rays come from the PC (<= MAX_RAYS), one batch.
//  * camera packet : rays are generated on the FPGA (raygen + perturb),
//                    any resolution up to 65535 x 65535, processed in batches
//                    of MAX_RAYS rays (the ray memory size).
//
//  IDLE -> [GEN -> GENWAIT] -> TRACE -> DRAIN (x bounces) -> SEND -> WAITTX
//          '------------- next batch (camera mode) ---------------------'
//
//  GEN    : feed pixels to raygen (one per ~140 clocks, 4 DSP48); rays are jittered by
//           perturb (narrow mode) and written into the ray memories.
//  TRACE  : start bvh_trav for this bounce (FakePGA.BounceBVH -> BVH.ClosestHit):
//             bvh_trav (box tests + triangle tests + culling) -> hit FIFO -> shade
//             -> perturb -> write back.  DRAIN waits until every ray is written back or skipped.
//  SEND   : result packet (A5 5D) with this batch's accum_col values.
//
// Pixel order is x-major (x outer, y inner), like FakePGA.GeneratePrimaries,
// so batch b holds pixels b*MAX_RAYS ... in that order.
// RNG draws (one xorshift pair per draw): per batch, first one per generated
// ray (pixel order), then per bounce one per live ray in ray-index order,
// taken when the ray enters the traversal. FpgaReference does the same.
//
// [BVH] summary of the datapath changes (see the modules for details):
//  * nested (ray x triangle) loop replaced by bvh_trav (+ aabb_test, 18 DSP48)
//  * [CULL] bvh_trav now contains intersect and does the closest-hit reduction
//    itself (closest_hit.v removed); material = any triangle taken ? its material : 0
//  * shade: material table, PC-precomputed surface offset, smooth shading normal
//    (snorm_interp, lane-serial) -> shade accepts one ray every 3 cycles, a
//    FIFO absorbs bursts and the inflight counter throttles injection
//  * materials (<= 16) live in LUT RAM, not BRAM; the RNG state moved here
//////////////////////////////////////////////////////////////////////////////////
module rt_core #(
    parameter integer MAX_TRIANGLES = 128,
    parameter integer TAW           = 7,
    parameter integer MAX_RAYS      = 4096,
    parameter integer RAW           = 12,
    parameter integer LAT_DIV       = 28,
    parameter integer LAT_SQRT      = 28
)(
    input  wire           clk,
    input  wire           rst,

    // from packet_parser
    input  wire           tri_we,
    input  wire           node_we,
    input  wire           mat_we,
    input  wire [7:0]     tbl_idx,
    input  wire [4:0]     tbl_slot,
    input  wire [31:0]    tbl_wdata,
    input  wire [15:0]    tri_count,
    input  wire [15:0]    node_count,
    input  wire           ray_we,
    input  wire [RAW-1:0] ray_addr,
    input  wire [191:0]   ray_wdata,
    input  wire [15:0]    ray_count,
    input  wire           rays_done,
    input  wire [15:0]    cam_xres,
    input  wire [15:0]    cam_yres,
    input  wire [31:0]    cam_fov,
    input  wire [95:0]    cam_pos,
    input  wire [95:0]    cam_fwd,
    input  wire [95:0]    cam_right,
    input  wire [95:0]    cam_up,
    input  wire           cam_done,
    input  wire [7:0]     bounces,
    input  wire [7:0]     flags,
    input  wire [31:0]    seed,

    // to uart_tx
    output wire           tx_start,
    output wire [7:0]     tx_data,
    input  wire           tx_ready,

    // status
    output wire           busy,
    output reg            frame_done,
    output reg            overrun,
    output wire [7:0]     bounce_dbg
);
    localparam [31:0] FP_ONE = 32'h3F80_0000;
    localparam integer NAW = 8;                       // BVH nodes <= 255 = 2*MAX_TRIANGLES-1
    localparam integer MAT_AW = 4, MAX_MATERIALS = 16;
    localparam integer SLOT_W = 7;                    // bvh_trav slots (100)  [CULL]
    localparam integer HIT_DEPTH = 256, HIT_AW = 8;   // hit FIFO = max rays in flight  [CULL]
    localparam [31:0] FP_1E9 = 32'h4E6E_6B28;
    localparam integer STAG_W = 32 + MAT_AW + RAW;       // shade tag {r1, material, ray}

    localparam [2:0] S_IDLE = 3'd0, S_GEN = 3'd1, S_GENWAIT = 3'd2, S_TRACE = 3'd3,
                     S_DRAIN = 3'd4, S_SEND = 3'd5, S_WAITTX = 3'd6;
    reg [2:0] state;
    assign busy = (state != S_IDLE);

    // ---------------- frame / batch parameters ---------------------------------
    reg [15:0]    n_rays;            // rays in the current batch
    reg [RAW-1:0] last_ray;
    reg [NAW-1:0] n_nodes;           // 0 = no triangles
    reg [7:0]     n_bounces, bounce;
    reg           perturb_en, jitter_en;
    reg  [1:0]    dbg_sel;           // [DBG] flags[3:2]: 0 accum_col, 1 ray_col, 2 direction, 3 origin
    reg           dbg_pert;          // [DBG] flags[4]: origin <- {f, st, ct}, ray_col <- {a, q, p} of generated rays
    reg           seed_load;
    reg           cam_mode;
    assign bounce_dbg = bounce;

    // camera (latched at frame start, the parser may be overwritten later)
    reg [15:0]    xres, yres;
    reg [31:0]    fov;
    reg [95:0]    c_pos, c_fwd, c_right, c_up;
    reg [15:0]    gx, gy;            // next pixel to generate
    reg           pix_done;          // every pixel of the frame has been generated
    reg [RAW:0]   gen_cnt;

    // ---------------- counters ------------------------------------------------
    reg [15:0]    wb_count;          // rays finished this bounce (written back or skipped)
    reg           tx_go;
    reg           trav_go;
    wire          tx_busy;

    // ---------------- memories ------------------------------------------------
    wire           wb_valid;
    wire [RAW-1:0] wb_addr;
    wire [383:0]   wb_data;
    wire           wb_dead = (wb_data[222:192] == 0) && (wb_data[254:224] == 0) && (wb_data[286:256] == 0);

    wire           rmem_we    = busy ? wb_valid : ray_we;
    wire [RAW-1:0] rmem_waddr = busy ? wb_addr  : ray_addr;
    wire [383:0]   rmem_wdata = busy ? wb_data
                              : {96'd0, FP_ONE, FP_ONE, FP_ONE, ray_wdata};   // accum = 0, ray_col = 1
    wire           rmem_dead  = busy & wb_dead;   // ray_col == 0: BounceBVH skips the ray
    wire           tmem_we    = tri_we  & ~busy;
    wire           nmem_we    = node_we & ~busy;
    wire           mmem_we    = mat_we  & ~busy;

    wire [287:0]   tri_i_q;          // V0, E1, E2
    wire [383:0]   tri_s_q;          // N0, N1, N2, OFS
    wire [223:0]   node_q;           // min, max, link
    wire [192:0]   ray_i_q;          // {dead, dir, origin}
    wire [383:0]   ray_s_q;
    wire [31:0]    rng_q;
    wire [TAW-1:0] tri_i_addr, tri_s_addr;
    wire [NAW-1:0] node_addr;
    wire [RAW-1:0] ray_i_addr, ray_s_addr, rng_addr;

    tri_mem #(.MAX_TRIANGLES(MAX_TRIANGLES), .AW(TAW), .NW(9), .BASE(0)) u_tri_i (.clk(clk),
        .we(tmem_we), .w_tri(tbl_idx[TAW-1:0]), .w_slot(tbl_slot), .w_data(tbl_wdata), .r_tri(tri_i_addr), .r_data(tri_i_q));
    tri_mem #(.MAX_TRIANGLES(MAX_TRIANGLES), .AW(TAW), .NW(12), .BASE(9)) u_tri_s (.clk(clk),
        .we(tmem_we), .w_tri(tbl_idx[TAW-1:0]), .w_slot(tbl_slot), .w_data(tbl_wdata), .r_tri(tri_s_addr), .r_data(tri_s_q));
    tri_mem #(.MAX_TRIANGLES(256), .AW(NAW), .NW(7), .BASE(0)) u_node (.clk(clk),
        .we(nmem_we), .w_tri(tbl_idx), .w_slot(tbl_slot), .w_data(tbl_wdata), .r_tri(node_addr), .r_data(node_q));
    ray_mem #(.W(193), .DEPTH(MAX_RAYS), .AW(RAW)) u_ray_i (.clk(clk),
        .we(rmem_we), .waddr(rmem_waddr), .wdata({rmem_dead, rmem_wdata[191:0]}), .raddr(ray_i_addr), .rdata(ray_i_q));
    ray_mem #(.W(384), .DEPTH(MAX_RAYS), .AW(RAW)) u_ray_s (.clk(clk),
        .we(rmem_we), .waddr(rmem_waddr), .wdata(rmem_wdata), .raddr(ray_s_addr), .rdata(ray_s_q));

    // material id per triangle and the material table: LUT RAM (few entries, async read)
    (* ram_style = "distributed" *) reg [MAT_AW-1:0] tri_mat [0:MAX_TRIANGLES-1];
    always @(posedge clk) if (tmem_we && tbl_slot == 5'd21) tri_mat[tbl_idx[TAW-1:0]] <= tbl_wdata[MAT_AW-1:0];
    // banks: 0-2 diffuse, 3-5 emission, 6 K, 7 C
    wire [MAT_AW-1:0] mat_rd_a, mat_rd_b;            // a: shade input, b: perturb input
    wire [191:0]      mat_a;                         // {emission, diffuse}
    wire [63:0]       mat_b;                         // {C, K}
    genvar gm;
    generate for (gm = 0; gm < 8; gm = gm + 1) begin : g_mat
        (* ram_style = "distributed" *) reg [31:0] m [0:MAX_MATERIALS-1];
        always @(posedge clk) if (mmem_we && tbl_slot == gm) m[tbl_idx[MAT_AW-1:0]] <= tbl_wdata;
        if (gm < 6) begin : g_a assign mat_a[32*gm +: 32]     = m[mat_rd_a]; end
        else        begin : g_b assign mat_b[32*(gm-6) +: 32] = m[mat_rd_b]; end
    end endgenerate

    // ---------------- raygen / traversal signals used above their instances ----
    // [FIX] declared before first use (Vivado Synth 8-6901 "used before its declaration")
    reg               g_start;
    reg signed [17:0] g_ix, g_iy;
    reg [RAW-1:0]     g_in_tag;
    wire              g_ready, g_v;
    wire [95:0]       g_dir;
    wire [RAW-1:0]    g_tag;
    wire              trav_inj, stk_ovf;

    // ---------------- RNG (xorshift32, one pair per draw) -----------------------
    wire        trav_draw;
    wire [RAW-1:0] trav_draw_ray;
    reg  [31:0] rng;
    wire [31:0] rng_r1, rng_r2;
    xorshift32 x1 (.s(rng),    .y(rng_r1));
    xorshift32 x2 (.s(rng_r1), .y(rng_r2));
    always @(posedge clk) begin
        if (rst)                   rng <= 32'd1;
        else if (seed_load)        rng <= (seed == 32'd0) ? 32'd1 : seed;
        else if (g_v | trav_draw)  rng <= rng_r2;     // never both: GEN and TRACE don't overlap
    end
    // r1 of every traced ray, read back when the ray reaches shade
    ray_mem #(.W(32), .DEPTH(MAX_RAYS), .AW(RAW)) u_rng (.clk(clk),
        .we(trav_draw), .waddr(trav_draw_ray), .wdata(rng_r1), .raddr(rng_addr), .rdata(rng_q));

    // ---------------- FSM -----------------------------------------------------
    wire last_pix = (gx == xres - 1'b1) && (gy == yres - 1'b1);
    wire trav_skip;

    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; frame_done <= 1'b0; overrun <= 1'b0;
            seed_load <= 1'b0; tx_go <= 1'b0; trav_go <= 1'b0; bounce <= 0; cam_mode <= 1'b0;
            wb_count <= 0; g_start <= 1'b0;
        end else begin
            seed_load <= 1'b0;
            tx_go     <= 1'b0;
            trav_go   <= 1'b0;
            g_start   <= 1'b0;
            if (busy && (ray_we || tri_we || node_we || mat_we)) overrun <= 1'b1;
            if (stk_ovf) overrun <= 1'b1;            // [CULL] LED5 also flags a BVH stack overflow
            // resets below only happen when nothing is in flight
            wb_count <= wb_count + wb_valid + trav_skip;

            case (state)
                S_IDLE: begin
                    n_nodes   <= (tri_count == 0) ? {NAW{1'b0}} : node_count[NAW-1:0];
                    n_bounces <= bounces;
                    perturb_en <= flags[0];
                    jitter_en  <= flags[1];
                    dbg_sel    <= flags[3:2];               // [DBG] field sent back
                    dbg_pert   <= flags[4];                 // [DBG] generated rays store perturb internals
                    bounce    <= 0;
                    wb_count <= 0; gen_cnt <= 0;
                    if (rays_done) begin                      // rays from the PC
                        cam_mode   <= 1'b0;
                        n_rays     <= ray_count;
                        last_ray   <= ray_count[RAW-1:0] - 1'b1;
                        seed_load  <= 1'b1;
                        frame_done <= 1'b0; overrun <= 1'b0;
                        if (ray_count == 0 || bounces == 0) begin tx_go <= 1'b1; state <= S_SEND; end
                        else state <= S_TRACE;
                    end else if (cam_done) begin              // rays generated here
                        cam_mode <= 1'b1;
                        xres <= cam_xres; yres <= cam_yres; fov <= cam_fov;
                        c_pos <= cam_pos; c_fwd <= cam_fwd; c_right <= cam_right; c_up <= cam_up;
                        gx <= 0; gy <= 0;
                        pix_done   <= 1'b0;
                        seed_load  <= 1'b1;
                        frame_done <= 1'b0; overrun <= 1'b0;
                        if (cam_xres == 0 || cam_yres == 0) frame_done <= 1'b1;   // nothing to do
                        else state <= S_GEN;
                    end
                end

                S_GEN: if (g_ready && !g_start) begin        // one pixel per raygen slot
                    g_start  <= 1'b1;
                    g_ix     <= $signed({2'b00, gx}) - $signed({3'b000, xres[15:1]});   // x - X_res/2
                    g_iy     <= $signed({2'b00, gy}) - $signed({3'b000, yres[15:1]});   // y - Y_res/2
                    g_in_tag <= gen_cnt[RAW-1:0];
                    gen_cnt  <= gen_cnt + 1'b1;
                    if (gy == yres - 1'b1) begin gy <= 0; gx <= gx + 1'b1; end
                    else gy <= gy + 1'b1;
                    if (last_pix) pix_done <= 1'b1;
                    if (last_pix || gen_cnt == MAX_RAYS - 1) begin
                        n_rays   <= gen_cnt + 1'b1;
                        last_ray <= gen_cnt[RAW-1:0];
                        state    <= S_GENWAIT;
                    end
                end

                S_GENWAIT: if (wb_count == n_rays) begin
                    wb_count <= 0;
                    bounce   <= 0;
                    if (n_bounces == 0) begin tx_go <= 1'b1; state <= S_SEND; end
                    else state <= S_TRACE;
                end

                S_TRACE: begin                                // start this bounce's traversal
                    trav_go <= 1'b1;
                    state   <= S_DRAIN;
                end

                S_DRAIN: if (wb_count == n_rays) begin
                    wb_count <= 0;
                    if (bounce + 1'b1 == n_bounces) begin tx_go <= 1'b1; state <= S_SEND; end
                    else begin bounce <= bounce + 1'b1; state <= S_TRACE; end
                end

                S_SEND:   state <= S_WAITTX;
                S_WAITTX: if (!tx_busy) begin
                    if (cam_mode && !pix_done) begin           // next batch
                        gen_cnt <= 0; wb_count <= 0; bounce <= 0;
                        state <= S_GEN;
                    end else begin
                        frame_done <= 1'b1; state <= S_IDLE;
                    end
                end
                default: state <= S_IDLE;
            endcase
        end
    end

    // ---------------- ray generation (shared cores, 4 DSP48) -------------------
    raygen #(.TAG_W(RAW), .LAT_DIV(LAT_DIV), .LAT_SQRT(LAT_SQRT)) u_gen (
        .clk(clk), .rst(rst), .start(g_start), .ready(g_ready),
        .ix(g_ix), .iy(g_iy), .in_tag(g_in_tag),
        .fov(fov), .fwd(c_fwd), .right(c_right), .up(c_up),
        .out_valid(g_v), .out_dir(g_dir), .out_tag(g_tag));

    // ---------------- BVH traversal + intersection (BVH.ClosestHit) ------------
    reg  [HIT_AW:0] inflight;        // rays between traversal entry and shade issue
    wire            ch_valid, ch_any;
    wire [31:0]     ch_t, ch_u, ch_v;
    wire [TAW-1:0]  ch_tri;
    wire [RAW-1:0]  ch_ray;
    bvh_trav #(.RAW(RAW), .TAW(TAW), .NAW(NAW), .SLOT_W(SLOT_W), .LAT_DIV(LAT_DIV)) u_trav (
        .clk(clk), .rst(rst), .start(trav_go), .last_ray(last_ray), .n_nodes(n_nodes),
        .ray_raddr(ray_i_addr), .ray_q(ray_i_q), .node_raddr(node_addr), .node_q(node_q),
        .tri_raddr(tri_i_addr), .tri_q(tri_i_q),
        .skip(trav_skip), .draw(trav_draw), .draw_ray(trav_draw_ray),
        .inj_allow(inflight < HIT_DEPTH), .inj(trav_inj),
        .res_valid(ch_valid), .res_ray(ch_ray), .res_any(ch_any), .res_t(ch_t), .res_u(ch_u), .res_v(ch_v),
        .res_tri(ch_tri), .stk_ovf(stk_ovf));
    wire ch_found;                   // first_hit.distance < 1e9f
    fp_lt c_found (.a(ch_t), .b(FP_1E9), .y(ch_found));

    // ---------------- hit FIFO -> shade (one ray every 3 cycles) ---------------
    // material: MakeHit sets it whenever a triangle was taken; else material 0 (background)
    wire [MAT_AW-1:0] ch_mat = ch_any ? tri_mat[ch_tri] : {MAT_AW{1'b0}};
    localparam integer HW = MAT_AW + 96 + TAW + 1 + RAW;   // {mat, v, u, t, tri, found, ray}
    wire [HW-1:0] hf_q;
    wire          hf_empty;
    reg  [1:0]    iss_gap;
    wire          hf_pop = ~hf_empty & (iss_gap == 2'd0);
    fifo_fwft #(.W(HW), .DEPTH(HIT_DEPTH), .AW(HIT_AW)) u_hf (.clk(clk), .rst(rst),
        .push(ch_valid), .din({ch_mat, ch_v, ch_u, ch_t, ch_tri, ch_found, ch_ray}),
        .pop(hf_pop), .dout(hf_q), .empty(hf_empty));
    wire [RAW-1:0]    hf_ray   = hf_q[RAW-1:0];
    wire              hf_found = hf_q[RAW];
    wire [TAW-1:0]    hf_tri   = hf_q[RAW+1 +: TAW];
    wire [95:0]       hf_tuv   = hf_q[RAW+1+TAW +: 96];      // {v, u, t}
    wire [MAT_AW-1:0] hf_mat   = hf_q[HW-1 -: MAT_AW];

    always @(posedge clk) begin
        iss_gap  <= rst ? 2'd0 : (hf_pop ? 2'd2 : (iss_gap != 2'd0 ? iss_gap - 1'b1 : 2'd0));
        inflight <= rst ? 0 : inflight + trav_inj - hf_pop;
    end

    // ---------------- fetch ray + triangle + material + r1 ---------------------
    wire [RAW-1:0] tx_addr;
    assign tri_s_addr = hf_tri;
    assign rng_addr   = hf_ray;
    assign ray_s_addr = (state == S_SEND || state == S_WAITTX) ? tx_addr : hf_ray;
    assign mat_rd_a   = hf_mat;

    reg              sh_v, sh_found;
    reg [95:0]       sh_tuv;
    reg [RAW-1:0]    sh_r;
    reg [MAT_AW-1:0] sh_mat;
    reg [191:0]      sh_mat_a;
    always @(posedge clk) begin
        sh_v     <= rst ? 1'b0 : hf_pop;
        sh_found <= hf_found;
        sh_tuv   <= hf_tuv;
        sh_r     <= hf_ray;
        sh_mat   <= hf_mat;
        sh_mat_a <= mat_a;
    end

    // ---------------- shade ---------------------------------------------------
    wire              s_valid, s_found;
    wire [STAG_W-1:0] s_tag;
    wire [95:0]       s_o, s_d, s_rc, s_ac;
    shade #(.TAG_W(STAG_W), .LAT_DIV(LAT_DIV), .LAT_SQRT(LAT_SQRT)) u_shade (
        .clk(clk), .rst(rst), .in_valid(sh_v), .in_tag({rng_q, sh_mat, sh_r}), .found(sh_found),
        .t(sh_tuv[31:0]), .u(sh_tuv[63:32]), .v(sh_tuv[95:64]),
        .origin(ray_s_q[95:0]), .dir(ray_s_q[191:96]), .ray_col(ray_s_q[287:192]), .accum_col(ray_s_q[383:288]),
        .n0(tri_s_q[95:0]), .n1(tri_s_q[191:96]), .n2(tri_s_q[287:192]), .ofs(tri_s_q[383:288]),
        .diffuse(sh_mat_a[95:0]), .emission(sh_mat_a[191:96]),
        .out_valid(s_valid), .out_tag(s_tag), .out_found(s_found),
        .out_origin(s_o), .out_dir(s_d), .out_ray_col(s_rc), .out_accum_col(s_ac));
    assign mat_rd_b = s_tag[RAW +: MAT_AW];

    // ---------------- perturb (shared by raygen and shade) + write-back -------
    // raygen and shade are never active at the same time.
    wire [95:0]  p_dir;
    wire [287:0] p_pay;   // {accum, ray_col, origin}
    wire         p_narrow;
    wire [191:0] p_dbg;   // [DBG] {a, q, p, f, st, ct}
    perturb #(.TAG_W(RAW), .PAY_W(288), .LAT_DIV(LAT_DIV), .LAT_SQRT(LAT_SQRT)) u_pert (
        .clk(clk), .rst(rst),
        .en(g_v ? jitter_en : perturb_en),
        .in_valid(g_v | s_valid),
        .in_narrow(g_v),
        .in_found(g_v | s_found),
        .in_r1(g_v ? rng_r1 : s_tag[STAG_W-1 -: 32]),
        .in_k(mat_b[31:0]), .in_c(mat_b[63:32]),
        .in_dir(g_v ? g_dir : s_d),
        .in_tag(g_v ? g_tag : s_tag[RAW-1:0]),
        .in_payload(g_v ? {96'd0, FP_ONE, FP_ONE, FP_ONE, c_pos} : {s_ac, s_rc, s_o}),
        .out_valid(wb_valid), .out_dir(p_dir), .out_tag(wb_addr), .out_payload(p_pay),
        .out_narrow(p_narrow), .out_dbg(p_dbg));
    // [DBG] with flags[4], a generated ray's origin / ray_col hold perturb's internal values
    wire         wb_dbg  = dbg_pert & p_narrow;
    assign wb_data = {p_pay[287:192], wb_dbg ? p_dbg[191:96] : p_pay[191:96], p_dir,
                      wb_dbg ? p_dbg[95:0] : p_pay[95:0]};

    // ---------------- result transmitter (one packet per batch) ---------------
    // [DBG] debug readback: send another per-ray field instead of accum_col
    reg [95:0] dbg_field;
    always @* case (dbg_sel)
        2'd1:    dbg_field = ray_s_q[287:192];   // ray_col
        2'd2:    dbg_field = ray_s_q[191:96];    // direction
        2'd3:    dbg_field = ray_s_q[95:0];      // origin
        default: dbg_field = ray_s_q[383:288];   // accum_col
    endcase
    result_tx #(.RAW(RAW)) u_rtx (
        .clk(clk), .rst(rst), .start(tx_go), .count(n_rays), .busy(tx_busy),
        .mem_addr(tx_addr), .mem_accum(dbg_field),
        .tx_start(tx_start), .tx_data(tx_data), .tx_ready(tx_ready));
endmodule
