`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// bvh_trav -- BVH.ClosestHit() for every ray of a bounce  [CULL: rewritten]
//
// C# (per ray):  inv = SafeInv(d); bestT = 1e10
//   if !Box(root, bestT) -> miss ; push root
//   while (sp > 0) { pop (node, tE); if (tE > bestT) continue;          // cull
//     leaf : IntersectTriangle; if (hit && t > 1e-7 && t < bestT) best = (t, u, v, tri)
//     inner: hitL = Box(left, bestT); hitR = Box(right, bestT); push far, push near }
// Every decision depends on bestT, i.e. on the triangle tests before it, so the
// triangle test now happens INSIDE the traversal loop.
//
// 1) feeder : rays in index order (one live ray / 3 clk), dead rays skipped,
//             RNG draw, SafeInv on one shared divide core, queued.
// 2) loop   : NSLOT = intersect latency + 3 = 100 slots. Every pass a ray does ONE
//             operation, either one box test (aabb_test, 24 clk, padded) or one
//             triangle test (intersect, 97 clk); the result is back when the slot
//             comes round again. Operations per ray:
//               ROOT : box(root)                    LEAF : triangle(cur)
//               EXPL : box(cur.left)                EXPR : box(cur.right), then
//                      push far, continue with near (the near child is never culled:
//                      its tEntry <= tMax = bestT and bestT has not changed since)
//               POP  : top of stack; culled (tE > bestT) -> nothing, else its
//                      first operation (triangle, or box of its left child)
//             Per-slot stack (BRAM, 64 deep = BVH.STACK_SIZE) holds {tE, link}.
// 3) result : when the stack runs empty: {ray, any, bestT, u, v, tri} -> rt_core.
//
// Node link word (from the PC): leaf = 0x8000_0000 | tri, inner = left | right << 16.
// Inside: clink = {leaf, right[7:0], left_or_tri[7:0]}.
// Throughput: one operation (box OR triangle test) per clock with 100 rays in flight.
//////////////////////////////////////////////////////////////////////////////////
module bvh_trav #(
    parameter integer RAW       = 12,
    parameter integer TAW       = 7,
    parameter integer NAW       = 8,
    parameter integer SLOT_W    = 7,
    parameter integer STK_AW    = 6,          // 64 = BVH.STACK_SIZE
    parameter integer LAT_DIV   = 28,
    parameter integer INJ_DEPTH = 16,
    parameter integer INJ_AW    = 4
)(
    input  wire              clk,
    input  wire              rst,
    input  wire              start,          // one pulse per bounce
    input  wire [RAW-1:0]    last_ray,
    input  wire [NAW-1:0]    n_nodes,        // 0 = empty scene, every ray misses

    output wire [RAW-1:0]    ray_raddr,      // ray memory (intersect copy), 1-cycle read
    input  wire [192:0]      ray_q,          // {dead, dir, origin}
    output reg  [NAW-1:0]    node_raddr,     // BVH node memory, 1-cycle read
    input  wire [223:0]      node_q,         // {link, max, min}
    output reg  [TAW-1:0]    tri_raddr,      // triangle memory (intersect copy), 1-cycle read
    input  wire [287:0]      tri_q,          // {E2, E1, V0}

    output reg               skip,           // a dead ray was skipped (counts as finished)
    output reg               draw,           // take the RNG draw of ray draw_ray
    output reg  [RAW-1:0]    draw_ray,
    input  wire              inj_allow,      // rt_core flow control
    output wire              inj,            // a ray entered the loop

    output reg               res_valid,      // ray finished: closest hit
    output reg  [RAW-1:0]    res_ray,
    output reg               res_any,        // a triangle was taken (MakeHit was called)
    output reg  [31:0]       res_t,
    output reg  [31:0]       res_u,
    output reg  [31:0]       res_v,
    output reg  [TAW-1:0]    res_tri,
    output reg               stk_ovf         // sticky: a ray needed more than 64 entries
);
    localparam [31:0] FP_ONE = 32'h3F80_0000, FP_1E10 = 32'h5015_02F9;
    localparam [31:0] FP_1EM8 = 32'h322B_CC77, FP_N1EM8 = 32'hB22B_CC77, FP_ZERO = 32'h0;
    localparam [31:0] FP_1E30 = 32'h7149_F2CA, FP_N1E30 = 32'hF149_F2CA;
    localparam integer ISECT_LAT = 69 + LAT_DIV;      // intersect LATENCY (97)
    localparam integer AABB_LAT  = 24;                // aabb_test LATENCY
    localparam integer NSLOT     = ISECT_LAT + 3;     // head + stage 1 + stage 2 + ISECT_LAT

    generate if (NSLOT > (1 << SLOT_W)) begin : g_chk
        ERROR_SLOT_W_too_small u_err ();
    end endgenerate

    // ======================= 1) feeder =========================================
    localparam [2:0] F_IDLE = 3'd0, F_RD = 3'd1, F_CHK = 3'd2, F_DY = 3'd3, F_DZ = 3'd4;
    reg [2:0]      fs;
    reg [RAW-1:0]  rd;
    reg            fin;
    reg [95:0]     d_hold;
    reg [INJ_AW:0] pend;                              // queued + in the divider
    assign ray_raddr = rd;

    wire        dead = ray_q[192];
    wire [95:0] q_o  = ray_q[95:0], q_d = ray_q[191:96];
    wire        go   = (fs == F_CHK) && !dead && (pend < INJ_DEPTH);

    always @(posedge clk) begin
        skip <= 1'b0;
        draw <= 1'b0;
        if (rst) fs <= F_IDLE;
        else case (fs)
            F_IDLE: if (start) begin rd <= 0; fs <= F_RD; end
            F_RD:   fs <= F_CHK;                          // address out, data next cycle
            F_CHK:  if (dead) begin
                        skip <= 1'b1;
                        if (rd == last_ray) fs <= F_IDLE;
                        else begin rd <= rd + 1'b1; fs <= F_RD; end
                    end else if (go) begin
                        d_hold <= q_d; fin <= (rd == last_ray);
                        draw <= 1'b1; draw_ray <= rd;
                        fs <= F_DY;
                    end
            F_DY:   begin if (!fin) rd <= rd + 1'b1; fs <= F_DZ; end   // prefetch next ray
            F_DZ:   fs <= fin ? F_IDLE : F_CHK;
            default: fs <= F_IDLE;
        endcase
    end

    // shared reciprocal: x at F_CHK, y at F_DY, z at F_DZ
    reg dv; reg [31:0] d_in;
    always @* begin
        dv = 1'b1;
        if      (go)         d_in = q_d[31:0];
        else if (fs == F_DY) d_in = d_hold[63:32];
        else if (fs == F_DZ) d_in = d_hold[95:64];
        else begin dv = 1'b0; d_in = q_d[31:0]; end
    end
    wire [31:0] dr;
    divide u_rcp (.aclk(clk), .s_axis_a_tvalid(dv), .s_axis_a_tdata(FP_ONE),
        .s_axis_b_tvalid(dv), .s_axis_b_tdata(d_in), .m_axis_result_tvalid(), .m_axis_result_tdata(dr));

    // SafeInv: d > -1e-8 && d < 1e-8 -> (d < 0 ? -1e30 : 1e30)
    wire [2:0] d_tiny, neg;
    genvar a;
    generate for (a = 0; a < 3; a = a + 1) begin : g_si
        wire gt, lt;
        fp_lt c0 (.a(FP_N1EM8), .b(q_d[32*a +: 32]), .y(gt));
        fp_lt c1 (.a(q_d[32*a +: 32]), .b(FP_1EM8), .y(lt));
        fp_lt c2 (.a(q_d[32*a +: 32]), .b(FP_ZERO), .y(neg[a]));
        assign d_tiny[a] = gt & lt;
    end endgenerate

    localparam integer RECW = RAW + 6 + 192;          // {ray, d_tiny, neg, d, o}
    wire [RECW-1:0] rec_q;
    delay #(.W(RECW), .N(LAT_DIV + 2)) d_rec (.clk(clk), .d({rd, d_tiny, neg, q_d, q_o}), .q(rec_q));
    wire [2:0] sm_q = rec_q[RECW-RAW-1 -: 3], ng_q = rec_q[RECW-RAW-4 -: 3];
    wire vx, vy, vz;
    valid_delay #(.N(LAT_DIV))     d_vx (.clk(clk), .rst(rst), .d(go), .q(vx));
    valid_delay #(.N(LAT_DIV + 1)) d_vy (.clk(clk), .rst(rst), .d(go), .q(vy));
    valid_delay #(.N(LAT_DIV + 2)) d_vz (.clk(clk), .rst(rst), .d(go), .q(vz));
    reg [31:0] ix, iy;
    always @(posedge clk) begin
        if (vx) ix <= dr;
        if (vy) iy <= dr;
    end
    wire [95:0] inv_raw = {dr, iy, ix};
    wire [95:0] inv_safe;
    generate for (a = 0; a < 3; a = a + 1) begin : g_inv
        assign inv_safe[32*a +: 32] = sm_q[a] ? (ng_q[a] ? FP_N1E30 : FP_1E30) : inv_raw[32*a +: 32];
    end endgenerate

    localparam integer QW = RAW + 288;                // {ray, d, o, inv}
    wire [QW-1:0] q_rec;
    wire          q_empty;
    fifo_fwft #(.W(QW), .DEPTH(INJ_DEPTH), .AW(INJ_AW)) u_q (.clk(clk), .rst(rst),
        .push(vz), .din({rec_q[RECW-1 -: RAW], rec_q[191:0], inv_safe}), .pop(inj), .dout(q_rec), .empty(q_empty));

    always @(posedge clk)
        if (rst) pend <= 0;
        else     pend <= pend + go - inj;

    // ======================= 2) loop ===========================================
    localparam [2:0] M_ROOT = 3'd0, M_LEAF = 3'd1, M_EXPL = 3'd2, M_EXPR = 3'd3, M_POP = 3'd4;
    localparam [2:0] OP_NONE = 3'd0, OP_ROOT = 3'd1, OP_TRI = 3'd2, OP_BOXL = 3'd3, OP_BOXR = 3'd4;
    localparam integer LW = 17;                        // clink {leaf, right, left_or_tri}
    localparam integer SPW = STK_AW + 1;
    // token = {slot, ray, mode, sp, cur, hitL, tL, linkL, bestT, bestU, bestV, bestTri, any}
    localparam integer O_ANY = 0, O_BTRI = 1, O_BV = O_BTRI + TAW, O_BU = O_BV + 32, O_BT = O_BU + 32,
                       O_LL = O_BT + 32, O_TL = O_LL + LW, O_HL = O_TL + 32, O_CUR = O_HL + 1,
                       O_SP = O_CUR + LW, O_MODE = O_SP + SPW, O_RAY = O_MODE + 3, O_SL = O_RAY + RAW,
                       TOKW = O_SL + SLOT_W;

    function [LW-1:0] clink(input [31:0] link);
        clink = link[31] ? {1'b1, 8'd0, link[7:0]} : {1'b0, link[23:16], link[7:0]};
    endfunction

    // ---- per-slot ray data (o, d, inv), written when the ray enters ---------------
    (* ram_style = "block" *) reg [287:0] ctx [0:(1 << SLOT_W) - 1];
    reg [287:0] ctx_q;
    // ---- per-slot stack {tE, clink} ------------------------------------------------
    (* ram_style = "block" *) reg [31+LW:0] stk [0:(1 << (SLOT_W + STK_AW)) - 1];
    reg [31+LW:0] stk_q;
    wire             stk_we;                              // driven by the tail (same-cycle write,
    wire [SLOT_W+STK_AW-1:0] stk_wa;                     // so the next head read sees it)
    wire [31+LW:0]   stk_wd;

    // ---- stage 0: head ----------------------------------------------------------------
    reg            h_v;
    reg [TOKW-1:0] h_tok;
    wire [SPW-1:0] h_sp = h_tok[O_SP +: SPW];
    always @(posedge clk) begin
        stk_q <= stk[{h_tok[O_SL +: SLOT_W], h_sp[STK_AW-1:0] - 1'b1}];   // top of stack (used by POP)
        if (stk_we) stk[stk_wa] <= stk_wd;
    end

    // ---- stage 1: choose the operation --------------------------------------------------
    reg            s1_v;
    reg [TOKW-1:0] s1_tok;
    always @(posedge clk) begin
        s1_v   <= rst ? 1'b0 : h_v;
        s1_tok <= h_tok;
    end
    wire [2:0]    s1_mode = s1_tok[O_MODE +: 3];
    wire [LW-1:0] s1_cur  = s1_tok[O_CUR +: LW];
    wire [31:0]   s1_bt   = s1_tok[O_BT +: 32];
    wire [31:0]   e_t     = stk_q[31+LW -: 32];
    wire [LW-1:0] e_link  = stk_q[LW-1:0];
    wire          culled;
    fp_lt c_cull (.a(s1_bt), .b(e_t), .y(culled));       // stackT > bestT

    reg [2:0]      op1;
    reg [TOKW-1:0] tok1;                                  // token after stage 1 (pop applied)
    always @* begin
        tok1 = s1_tok;
        op1  = OP_NONE;
        node_raddr = s1_cur[7:0];
        tri_raddr  = s1_cur[TAW-1:0];
        case (s1_mode)
            M_ROOT: begin op1 = OP_ROOT; node_raddr = n_nodes - 1'b1; end
            M_LEAF: op1 = OP_TRI;
            M_EXPL: op1 = OP_BOXL;
            M_EXPR: begin op1 = OP_BOXR; node_raddr = s1_cur[15:8]; end
            default: begin                                // M_POP
                tok1[O_SP +: SPW] = s1_tok[O_SP +: SPW] - 1'b1;
                tok1[O_CUR +: LW] = e_link;
                node_raddr = e_link[7:0];
                tri_raddr  = e_link[TAW-1:0];
                if (!culled) op1 = e_link[LW-1] ? OP_TRI : OP_BOXL;
            end
        endcase
    end
    always @(posedge clk) ctx_q <= ctx[s1_tok[O_SL +: SLOT_W]];

    // ---- stage 2: launch ------------------------------------------------------------------
    reg            s2_v;
    reg [TOKW-1:0] s2_tok;
    reg [2:0]      s2_op;
    always @(posedge clk) begin
        s2_v   <= rst ? 1'b0 : s1_v;
        s2_tok <= tok1;
        s2_op  <= op1;
    end
    wire          s2_box  = s2_v && (s2_op == OP_ROOT || s2_op == OP_BOXL || s2_op == OP_BOXR);
    wire          s2_tri  = s2_v && (s2_op == OP_TRI);
    wire [LW-1:0] s2_link = clink(node_q[223:192]);
    wire [95:0]   c_inv = ctx_q[95:0], c_o = ctx_q[191:96], c_d = ctx_q[287:192];   // ctx = {d, o, inv}

    wire        a_hit; wire [31:0] a_tn;
    aabb_test #(.TAG_W(1)) u_box (.clk(clk), .rst(rst), .in_valid(s2_box),
        .bmin(node_q[95:0]), .bmax(node_q[191:96]), .ray_o(c_o), .inv_d(c_inv),
        .t_max(s2_tok[O_BT +: 32]), .in_tag(1'b0),
        .out_valid(), .out_hit(a_hit), .out_tnear(a_tn), .out_tag());
    wire        b_hit; wire [31:0] b_tn;                  // aligned with the triangle result
    delay #(.W(33), .N(ISECT_LAT - AABB_LAT)) d_box (.clk(clk), .d({a_hit, a_tn}), .q({b_hit, b_tn}));

    wire        x_hit; wire [31:0] x_t, x_u, x_v;
    intersect #(.TAG_W(1), .LAT_DIV(LAT_DIV)) u_isect (.clk(clk), .rst(rst), .in_valid(s2_tri),
        .ray_o(c_o), .ray_d(c_d), .v0(tri_q[95:0]), .e1(tri_q[191:96]), .e2(tri_q[287:192]), .in_tag(1'b0),
        .out_valid(), .out_hit(x_hit), .out_t(x_t), .out_u(x_u), .out_v(x_v), .out_tag());

    wire            t_v;
    wire [TOKW-1:0] tt;
    wire [2:0]      t_op;
    wire [LW-1:0]   t_link;
    valid_delay #(.N(ISECT_LAT)) d_tv (.clk(clk), .rst(rst), .d(s2_v), .q(t_v));
    delay #(.W(TOKW + 3 + LW), .N(ISECT_LAT)) d_tok (.clk(clk), .d({s2_tok, s2_op, s2_link}), .q({tt, t_op, t_link}));

    // ---- tail: apply the result -------------------------------------------------------------
    wire [31:0]   t_bt   = tt[O_BT +: 32];
    wire [31:0]   t_tl   = tt[O_TL +: 32];
    wire [LW-1:0] t_cur  = tt[O_CUR +: LW];
    wire [LW-1:0] t_ll   = tt[O_LL +: LW];
    wire [SPW-1:0] t_sp  = tt[O_SP +: SPW];
    wire          no_nodes = (n_nodes == {NAW{1'b0}});
    wire          x_lt, r_lt_l;
    fp_lt c_xt (.a(x_t), .b(t_bt), .y(x_lt));            // t < bestT
    fp_lt c_rl (.a(b_tn), .b(t_tl), .y(r_lt_l));         // tR < tL  (else: tL <= tR, left is near)

    reg [TOKW-1:0] nt;
    reg            done, push;
    reg [31+LW:0]  push_d;
    reg            need_pop;
    always @* begin
        nt = tt; done = 1'b0; push = 1'b0; need_pop = 1'b0;
        push_d = {b_tn, t_link};
        case (t_op)
            OP_ROOT: if (!b_hit || no_nodes) done = 1'b1;
                     else begin nt[O_CUR +: LW] = t_link; nt[O_MODE +: 3] = t_link[LW-1] ? M_LEAF : M_EXPL; end
            OP_TRI: begin
                if (x_hit && x_lt) begin
                    nt[O_BT +: 32] = x_t; nt[O_BU +: 32] = x_u; nt[O_BV +: 32] = x_v;
                    nt[O_BTRI +: TAW] = t_cur[TAW-1:0]; nt[O_ANY] = 1'b1;
                end
                need_pop = 1'b1;
            end
            OP_BOXL: begin
                nt[O_HL] = b_hit; nt[O_TL +: 32] = b_tn; nt[O_LL +: LW] = t_link;
                nt[O_MODE +: 3] = M_EXPR;
            end
            OP_BOXR: begin
                if (tt[O_HL] && b_hit) begin
                    push = 1'b1;
                    if (r_lt_l) begin push_d = {t_tl, t_ll};   nt[O_CUR +: LW] = t_link; end   // right is near
                    else        begin push_d = {b_tn, t_link}; nt[O_CUR +: LW] = t_ll;   end   // left is near
                    nt[O_SP +: SPW] = t_sp + 1'b1;
                end
                else if (tt[O_HL]) nt[O_CUR +: LW] = t_ll;
                else if (b_hit)    nt[O_CUR +: LW] = t_link;
                else               need_pop = 1'b1;
                nt[O_MODE +: 3] = nt[O_CUR + LW - 1] ? M_LEAF : M_EXPL;
            end
            default: need_pop = 1'b1;                     // OP_NONE: culled pop
        endcase
        if (need_pop) begin
            if (t_sp == 0) done = 1'b1;
            else nt[O_MODE +: 3] = M_POP;
        end
    end

    assign stk_we = t_v && push && (t_sp != (1 << STK_AW));
    assign stk_wa = {tt[O_SL +: SLOT_W], t_sp[STK_AW-1:0]};
    assign stk_wd = push_d;

    wire free = ~t_v | done;
    assign inj = free & ~q_empty & inj_allow;

    reg [SLOT_W-1:0] slot_cnt;                            // slot passing the tail
    always @(posedge clk) begin
        if (rst) slot_cnt <= 0;
        else     slot_cnt <= (slot_cnt == NSLOT - 1) ? {SLOT_W{1'b0}} : slot_cnt + 1'b1;

        stk_ovf <= rst ? 1'b0 : (stk_ovf | (t_v && push && t_sp == (1 << STK_AW)));

        if (inj) ctx[slot_cnt] <= q_rec[287:0];

        if (rst) h_v <= 1'b0;
        else if (inj) begin
            h_v   <= 1'b1;
            h_tok <= 0;
            h_tok[O_SL +: SLOT_W] <= slot_cnt;
            h_tok[O_RAY +: RAW]   <= q_rec[QW-1 -: RAW];
            h_tok[O_MODE +: 3]    <= M_ROOT;
            h_tok[O_BT +: 32]     <= FP_1E10;          // first_hit.distance
        end else if (t_v && !done) begin
            h_v   <= 1'b1;
            h_tok <= nt;
        end else
            h_v <= 1'b0;

        res_valid <= rst ? 1'b0 : (t_v & done);
        res_ray   <= tt[O_RAY +: RAW];
        res_any   <= nt[O_ANY];
        res_t     <= nt[O_BT +: 32];
        res_u     <= nt[O_BU +: 32];
        res_v     <= nt[O_BV +: 32];
        res_tri   <= nt[O_BTRI +: TAW];
    end

`ifdef BVH_TRACE
    always @(posedge clk) if (t_v && tt[O_RAY +: RAW] == 0)
        $display("TR op %0d sp %0d bhit %0d btn %08x link %05x xhit %0d xt %08x bestT %08x cur %05x",
                 t_op, t_sp, b_hit, b_tn, t_link, x_hit, x_t, t_bt, t_cur);
`endif
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && t_v && tt[O_SL +: SLOT_W] != slot_cnt)
        $display("ERROR bvh_trav: token of slot %0d passed the tail at slot %0d @%0t",
                 tt[O_SL +: SLOT_W], slot_cnt, $time);
`endif
endmodule
