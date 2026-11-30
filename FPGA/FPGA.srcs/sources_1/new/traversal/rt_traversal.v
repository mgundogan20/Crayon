`timescale 1ns / 1ps
// Multithreaded closest-hit BVH traversal engine (BvhCore.ClosestHit in hardware).
//
// Up to NS rays are in flight, one per slot. Each slot has its own ray registers, closest-hit
// state, current node and a private traversal stack in block RAM. Every cycle the engine can
// issue one step of each kind from different slots, so the pipelines stay full while individual
// rays wait on memory and arithmetic latency:
//
//   box step  both children of the current node are read in one cycle (node memory port A and B)
//             and slab-tested by two aabb_intersect_q16 units against the slot's current best t;
//             the nearer hit child becomes current and the farther one is pushed.
//   tri step  the current leaf's triangle is read (triangle memory port A) and tested by
//             moller_trumbore_q16; closest_hit_q16 updates the slot's best hit.
//   pop step  the top of the slot's stack is read; entries farther than the best hit are culled.
//
// Per-ray constants (the inverse direction for the slab tests) are computed once when the ray
// starts and reused by every box test. Stack entries hold the child pointers decoded from the
// node record, so a pop never re-reads node memory. The material id is captured with the hit, so
// shadow rays need no extra triangle fetch.
module rt_traversal #(
    parameter integer NS  = 32,   // ray slots (power of two)
    parameter integer SW  = 5,    // log2(NS)
    parameter integer SD  = 32,   // stack entries per slot (power of two)
    parameter integer SDW = 5,    // log2(SD)
    parameter integer NAW = 12,   // node address width
    parameter integer TAW = 11    // triangle address width
)(
    input  wire                 clk,
    input  wire                 rst,
    input  wire [NAW-1:0]       root,

    input  wire                 start_valid,
    input  wire [SW-1:0]        start_slot,
    input  wire signed [31:0]   start_ox, start_oy, start_oz,
    input  wire signed [17:0]   start_dx, start_dy, start_dz,
    input  wire signed [31:0]   start_tmax,

    output reg                  done_valid,
    output reg  [SW-1:0]        done_slot,
    output reg                  done_hit,
    output reg  signed [31:0]   done_t,
    output reg  signed [17:0]   done_u,
    output reg  signed [17:0]   done_v,
    output reg  [TAW-1:0]       done_tri,
    output reg  [7:0]           done_mat,

    output reg  [NAW-1:0]       node_addr_a,
    output reg  [NAW-1:0]       node_addr_b,
    input  wire [319:0]         node_a,
    input  wire [319:0]         node_b,
    output reg  [TAW-1:0]       tri_addr,
    input  wire [607:0]         tri_data,

    input  wire                 clear_stats,
    output reg                  stack_overflow,
    output reg  [31:0]          box_steps,
    output reg  [31:0]          tri_steps
);
    localparam [2:0] S_IDLE = 3'd0, S_SETUP = 3'd1, S_BOX = 3'd2, S_TRI = 3'd3,
                     S_POP = 3'd4, S_BUSY = 3'd5, S_DONE = 3'd6;
    localparam integer SEW = 1 + NAW + NAW + 32;   // stack entry {leaf, a, b, t}

    // ---------------------------------------------------------------- slot table
    reg [2:0]          st   [0:NS-1];
    reg signed [31:0]  r_ox [0:NS-1], r_oy [0:NS-1], r_oz [0:NS-1];
    reg signed [17:0]  r_dx [0:NS-1], r_dy [0:NS-1], r_dz [0:NS-1];
    reg [30:0]         r_ix [0:NS-1], r_iy [0:NS-1], r_iz [0:NS-1];
    reg signed [31:0]  b_t  [0:NS-1];
    reg signed [31:0]  b_u  [0:NS-1], b_v [0:NS-1];
    reg [TAW-1:0]      b_tri[0:NS-1];
    reg [7:0]          b_mat[0:NS-1];
    reg                b_hit[0:NS-1];
    reg [NAW-1:0]      c_a  [0:NS-1], c_b [0:NS-1];
    reg                c_one[0:NS-1];  // root step: only child a is real
    reg [SDW:0]        sp   [0:NS-1];

    reg [NS-1:0] req_box, req_tri, req_pop, req_done;
    integer k;
    always @* begin
        for (k = 0; k < NS; k = k + 1) begin
            req_box[k]  = st[k] == S_BOX;
            req_tri[k]  = st[k] == S_TRI;
            req_pop[k]  = st[k] == S_POP;
            req_done[k] = st[k] == S_DONE;
        end
    end

    wire any_box, any_tri, any_pop, any_done;
    wire [SW-1:0] g_box, g_tri, g_pop, g_done;
    wire [NS-1:0] oh_box, oh_tri, oh_pop, oh_done;
    rt_rr_arb #(.N(NS), .SW(SW)) arb_box (.clk(clk), .rst(rst), .req(req_box),  .take(1'b1), .any(any_box),  .onehot(oh_box), .grant(g_box));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_tri (.clk(clk), .rst(rst), .req(req_tri),  .take(1'b1), .any(any_tri),  .onehot(oh_tri), .grant(g_tri));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_pop (.clk(clk), .rst(rst), .req(req_pop),  .take(1'b1), .any(any_pop),  .onehot(oh_pop), .grant(g_pop));
    rt_rr_arb #(.N(NS), .SW(SW)) arb_done(.clk(clk), .rst(rst), .req(req_done), .take(1'b1), .any(any_done), .onehot(oh_done), .grant(g_done));

    // ---------------------------------------------------------------- ray setup
    wire          inv_valid;
    wire [SW-1:0] inv_slot;
    wire [30:0]   inv_x, inv_y, inv_z;
    rt_ray_inv #(.TAGW(SW)) ray_inv(
        .clk(clk), .rst(rst), .in_valid(start_valid),
        .dir_x({{14{start_dx[17]}}, start_dx}), .dir_y({{14{start_dy[17]}}, start_dy}),
        .dir_z({{14{start_dz[17]}}, start_dz}),
        .in_tag(start_slot), .out_valid(inv_valid), .inv_x(inv_x), .inv_y(inv_y), .inv_z(inv_z),
        .out_tag(inv_slot));

    // ---------------------------------------------------------------- box path
    // I1: selected slot registered; I2: payload and node addresses; I4: node data
    reg          box_go1;
    reg [SW-1:0] box_slot1;
    reg          box_go2, box_one2;
    reg [SW-1:0] box_slot2;
    reg signed [31:0] box_ox2, box_oy2, box_oz2, box_t2;
    reg [30:0]   box_ix2, box_iy2, box_iz2;
    always @(posedge clk) begin
        box_go1   <= !rst && any_box;
        box_slot1 <= g_box;
        box_go2   <= !rst && box_go1;
        box_slot2 <= box_slot1;
        box_one2  <= c_one[box_slot1];
        node_addr_a <= c_a[box_slot1];
        node_addr_b <= c_b[box_slot1];
        box_ox2 <= r_ox[box_slot1]; box_oy2 <= r_oy[box_slot1]; box_oz2 <= r_oz[box_slot1];
        box_ix2 <= r_ix[box_slot1]; box_iy2 <= r_iy[box_slot1]; box_iz2 <= r_iz[box_slot1];
        box_t2  <= b_t[box_slot1];
    end

    wire          box_go4, box_one4;
    wire [SW-1:0] box_slot4;
    wire signed [31:0] box_ox4, box_oy4, box_oz4, box_t4;
    wire [30:0]   box_ix4, box_iy4, box_iz4;
    rt_vdelay #(.N(2)) d_box_go(.clk(clk), .rst(rst), .d(box_go2), .q(box_go4));
    rt_delay #(.W(1 + SW + 32*4 + 31*3), .N(2)) d_box(.clk(clk),
        .d({box_one2, box_slot2, box_ox2, box_oy2, box_oz2, box_t2, box_ix2, box_iy2, box_iz2}),
        .q({box_one4, box_slot4, box_ox4, box_oy4, box_oz4, box_t4, box_ix4, box_iy4, box_iz4}));

    // Child record fields that travel with the slab tests
    wire leaf_a4 = (node_a[31:0] == 32'hFFFFFFFF) && (node_a[63:32] == 32'hFFFFFFFF);
    wire leaf_b4 = (node_b[31:0] == 32'hFFFFFFFF) && (node_b[63:32] == 32'hFFFFFFFF);
    localparam integer CHW = 1 + 3*NAW;   // {leaf, left, right, id}
    wire [CHW-1:0] ch_a4 = {leaf_a4, node_a[NAW-1:0], node_a[32+NAW-1:32], node_a[64+NAW-1:64]};
    wire [CHW-1:0] ch_b4 = {leaf_b4, node_b[NAW-1:0], node_b[32+NAW-1:32], node_b[64+NAW-1:64]};

    localparam integer BTW = SW + 1 + 2*CHW;
    wire          box_done;
    wire          hit_a, hit_b;
    wire signed [31:0] t_a, t_b;
    wire [BTW-1:0] box_tag;
    aabb_intersect_q16 #(.TAGW(BTW)) box_unit_a(
        .clk(clk), .rst(rst), .in_valid(box_go4),
        .min_x(node_a[159:128]), .min_y(node_a[191:160]), .min_z(node_a[223:192]),
        .max_x(node_a[255:224]), .max_y(node_a[287:256]), .max_z(node_a[319:288]),
        .origin_x(box_ox4), .origin_y(box_oy4), .origin_z(box_oz4),
        .inv_x(box_ix4), .inv_y(box_iy4), .inv_z(box_iz4), .t_max(box_t4),
        .in_tag({box_slot4, box_one4, ch_a4, ch_b4}),
        .out_valid(box_done), .hit(hit_a), .t_entry(t_a), .out_tag(box_tag));
    // Same valid as box_unit_a (its out_valid is unused): no constant-tied control input, so
    // synthesis has no reason to treat it as a special copy of box_unit_a
    aabb_intersect_q16 #(.TAGW(1)) box_unit_b(
        .clk(clk), .rst(rst), .in_valid(box_go4),
        .min_x(node_b[159:128]), .min_y(node_b[191:160]), .min_z(node_b[223:192]),
        .max_x(node_b[255:224]), .max_y(node_b[287:256]), .max_z(node_b[319:288]),
        .origin_x(box_ox4), .origin_y(box_oy4), .origin_z(box_oz4),
        .inv_x(box_ix4), .inv_y(box_iy4), .inv_z(box_iz4), .t_max(box_t4),
        .in_tag(1'b0), .out_valid(), .hit(hit_b), .t_entry(t_b), .out_tag());

    wire [SW-1:0]  bd_slot = box_tag[BTW-1 -: SW];
    wire           bd_one  = box_tag[2*CHW];
    wire [CHW-1:0] bd_ca   = box_tag[2*CHW-1 -: CHW];
    wire [CHW-1:0] bd_cb   = box_tag[CHW-1:0];
    wire bd_ha = hit_a;
    wire bd_hb = hit_b && !bd_one;
    wire bd_a_near = !bd_hb || (bd_ha && (t_a <= t_b));
    wire [CHW-1:0] bd_near = bd_a_near ? bd_ca : bd_cb;
    wire [CHW-1:0] bd_far  = bd_a_near ? bd_cb : bd_ca;
    wire signed [31:0] bd_tfar = bd_a_near ? t_b : t_a;
    wire bd_push = bd_ha && bd_hb;

    // ---------------------------------------------------------------- triangle path
    reg          tri_go1;
    reg [SW-1:0] tri_slot1;
    reg          tri_go2;
    reg [SW-1:0] tri_slot2;
    reg [TAW-1:0] tri_id2;
    reg signed [31:0] tri_ox2, tri_oy2, tri_oz2;
    reg signed [17:0] tri_dx2, tri_dy2, tri_dz2;
    always @(posedge clk) begin
        tri_go1   <= !rst && any_tri;
        tri_slot1 <= g_tri;
        tri_go2   <= !rst && tri_go1;
        tri_slot2 <= tri_slot1;
        tri_id2   <= c_a[tri_slot1][TAW-1:0];
        tri_addr  <= c_a[tri_slot1][TAW-1:0];
        tri_ox2 <= r_ox[tri_slot1]; tri_oy2 <= r_oy[tri_slot1]; tri_oz2 <= r_oz[tri_slot1];
        tri_dx2 <= r_dx[tri_slot1]; tri_dy2 <= r_dy[tri_slot1]; tri_dz2 <= r_dz[tri_slot1];
    end

    wire          tri_go4;
    wire [SW-1:0] tri_slot4;
    wire [TAW-1:0] tri_id4;
    wire signed [31:0] tri_ox4, tri_oy4, tri_oz4;
    wire signed [17:0] tri_dx4, tri_dy4, tri_dz4;
    rt_vdelay #(.N(2)) d_tri_go(.clk(clk), .rst(rst), .d(tri_go2), .q(tri_go4));
    rt_delay #(.W(SW + TAW + 32*3 + 18*3), .N(2)) d_tri(.clk(clk),
        .d({tri_slot2, tri_id2, tri_ox2, tri_oy2, tri_oz2, tri_dx2, tri_dy2, tri_dz2}),
        .q({tri_slot4, tri_id4, tri_ox4, tri_oy4, tri_oz4, tri_dx4, tri_dy4, tri_dz4}));

    localparam integer TTW = SW + TAW + 8;
    wire          tri_done, tri_hit;
    wire signed [31:0] tri_t, tri_u, tri_v;
    wire [TTW-1:0] tri_tag;
    moller_trumbore_q16 #(.TAGW(TTW)) tri_unit(
        .clk(clk), .rst(rst), .in_valid(tri_go4),
        .v0_x(tri_data[63:32]),   .v0_y(tri_data[95:64]),   .v0_z(tri_data[127:96]),
        .e1_x(tri_data[159:128]), .e1_y(tri_data[191:160]), .e1_z(tri_data[223:192]),
        .e2_x(tri_data[255:224]), .e2_y(tri_data[287:256]), .e2_z(tri_data[319:288]),
        .origin_x(tri_ox4), .origin_y(tri_oy4), .origin_z(tri_oz4),
        .direction_x({{14{tri_dx4[17]}}, tri_dx4}), .direction_y({{14{tri_dy4[17]}}, tri_dy4}),
        .direction_z({{14{tri_dz4[17]}}, tri_dz4}),
        .in_tag({tri_slot4, tri_id4, tri_data[7:0]}),
        .out_valid(tri_done), .hit(tri_hit), .t(tri_t), .u(tri_u), .v(tri_v), .out_tag(tri_tag));

    wire [SW-1:0]  td_slot = tri_tag[TTW-1 -: SW];
    wire [TAW-1:0] td_tri  = tri_tag[TAW+7:8];
    wire [7:0]     td_mat  = tri_tag[7:0];

    // Closest-hit update in two stages for timing: R1 registers the candidate and the slot's best
    // hit (the slot is busy, so the best hit cannot change meanwhile); R2 compares and writes
    reg               cr_valid, cr_hit;
    reg [SW-1:0]      cr_slot;
    reg [TAW-1:0]     cr_tri, cr_btri;
    reg [7:0]         cr_mat;
    reg signed [31:0] cr_t, cr_u, cr_v, cr_bt, cr_bu, cr_bv;
    always @(posedge clk) begin
        cr_valid <= !rst && tri_done;
        cr_slot <= td_slot; cr_hit <= tri_hit; cr_t <= tri_t; cr_u <= tri_u; cr_v <= tri_v;
        cr_tri <= td_tri; cr_mat <= td_mat;
        cr_bt <= b_t[td_slot]; cr_bu <= b_u[td_slot]; cr_bv <= b_v[td_slot]; cr_btri <= b_tri[td_slot];
    end

    wire        cu_updated;
    wire signed [31:0] cu_t, cu_u, cu_v, cu_tri;
    closest_hit_q16 closest(
        .candidate_hit(cr_hit), .candidate_t(cr_t), .candidate_u(cr_u), .candidate_v(cr_v),
        .candidate_triangle({{(32-TAW){1'b0}}, cr_tri}),
        .best_t_in(cr_bt), .best_u_in(cr_bu), .best_v_in(cr_bv),
        .best_triangle_in({{(32-TAW){1'b0}}, cr_btri}),
        .updated(cu_updated), .best_t_out(cu_t), .best_u_out(cu_u), .best_v_out(cu_v),
        .best_triangle_out(cu_tri));

    // ---------------------------------------------------------------- stack
    reg [SEW-1:0] stack_mem [0:NS*SD-1];
    reg           stk_we;
    reg [SW+SDW-1:0] stk_waddr;
    reg [SEW-1:0] stk_wdata;
    reg [SW+SDW-1:0] stk_raddr;
    reg [SEW-1:0] stk_rdata;
    always @(posedge clk) begin
        if (stk_we) stack_mem[stk_waddr] <= stk_wdata;
        stk_rdata <= stack_mem[stk_raddr];
    end

    // Pop: I1 registered slot, read issued if the stack is not empty; I2 entry available
    reg          pop_go1;
    reg [SW-1:0] pop_slot1;
    reg          pop_go2;
    reg [SW-1:0] pop_slot2;
    always @(posedge clk) begin
        pop_go1   <= !rst && any_pop;
        pop_slot1 <= g_pop;
        pop_go2   <= !rst && pop_go1 && (sp[pop_slot1] != 0);
        pop_slot2 <= pop_slot1;
    end
    always @* stk_raddr = {pop_slot1, sp[pop_slot1][SDW-1:0] - 1'b1};

    wire              pe_leaf = stk_rdata[SEW-1];
    wire [NAW-1:0]    pe_a    = stk_rdata[SEW-2 -: NAW];
    wire [NAW-1:0]    pe_b    = stk_rdata[SEW-2-NAW -: NAW];
    wire signed [31:0] pe_t   = stk_rdata[31:0];

    // ---------------------------------------------------------------- slot updates
    reg          done_go1;
    reg [SW-1:0] done_sel1;
    integer i;
    always @(posedge clk) begin
        stk_we <= 1'b0;
        done_valid <= 1'b0;
        if (rst) begin
            for (i = 0; i < NS; i = i + 1) st[i] <= S_IDLE;
            done_go1 <= 1'b0;
            stack_overflow <= 1'b0;
            box_steps <= 0;
            tri_steps <= 0;
        end else begin
            if (clear_stats) begin
                stack_overflow <= 1'b0;
                box_steps <= 0;
                tri_steps <= 0;
            end

            // Issue: the slot is busy until its step completes
            for (i = 0; i < NS; i = i + 1)
                if (oh_box[i] || oh_tri[i] || oh_pop[i] || oh_done[i]) st[i] <= S_BUSY;
            if (any_box) box_steps <= box_steps + 1;
            if (any_tri) tri_steps <= tri_steps + 1;

            // Report one finished ray per cycle: arbitrate, then read the slot next cycle
            done_go1 <= any_done;
            if (any_done) done_sel1 <= g_done;
            if (done_go1) begin
                st[done_sel1] <= S_IDLE;
                done_valid  <= 1'b1;
                done_slot   <= done_sel1;
                done_hit    <= b_hit[done_sel1];
                done_t      <= b_t[done_sel1];
                done_u      <= b_u[done_sel1][17:0];
                done_v      <= b_v[done_sel1][17:0];
                done_tri    <= b_tri[done_sel1];
                done_mat    <= b_mat[done_sel1];
            end

            // New ray: wait for its inverse direction
            if (start_valid) begin
                st[start_slot]   <= S_SETUP;
                r_ox[start_slot] <= start_ox; r_oy[start_slot] <= start_oy; r_oz[start_slot] <= start_oz;
                r_dx[start_slot] <= start_dx; r_dy[start_slot] <= start_dy; r_dz[start_slot] <= start_dz;
                b_t[start_slot]  <= start_tmax;
                b_hit[start_slot] <= 1'b0;
                sp[start_slot]   <= 0;
            end
            if (inv_valid) begin
                st[inv_slot]   <= S_BOX;
                r_ix[inv_slot] <= inv_x; r_iy[inv_slot] <= inv_y; r_iz[inv_slot] <= inv_z;
                c_a[inv_slot]  <= root;
                c_b[inv_slot]  <= root;
                c_one[inv_slot] <= 1'b1;
            end

            // Box step finished: descend into the nearer hit child, push the farther one
            if (box_done) begin
                if (!bd_ha && !bd_hb) begin
                    st[bd_slot] <= S_POP;
                end else begin
                    c_one[bd_slot] <= 1'b0;
                    if (bd_near[CHW-1]) begin
                        c_a[bd_slot] <= bd_near[NAW-1:0];          // leaf: its triangle id
                        st[bd_slot]  <= S_TRI;
                    end else begin
                        c_a[bd_slot] <= bd_near[3*NAW-1 -: NAW];   // left
                        c_b[bd_slot] <= bd_near[2*NAW-1 -: NAW];   // right
                        st[bd_slot]  <= S_BOX;
                    end
                    if (bd_push) begin
                        if (sp[bd_slot] == SD) begin
                            stack_overflow <= 1'b1;               // far child dropped
                        end else begin
                            stk_we    <= 1'b1;
                            stk_waddr <= {bd_slot, sp[bd_slot][SDW-1:0]};
                            stk_wdata <= {bd_far[CHW-1],
                                          bd_far[CHW-1] ? bd_far[NAW-1:0] : bd_far[3*NAW-1 -: NAW],
                                          bd_far[2*NAW-1 -: NAW], bd_tfar};
                            sp[bd_slot] <= sp[bd_slot] + 1'b1;
                        end
                    end
                end
            end

            // Triangle step finished: keep the closer hit, then pop
            if (cr_valid) begin
                if (cu_updated) begin
                    b_t[cr_slot]   <= cu_t;
                    b_u[cr_slot]   <= cu_u;
                    b_v[cr_slot]   <= cu_v;
                    b_tri[cr_slot] <= cu_tri[TAW-1:0];
                    b_mat[cr_slot] <= cr_mat;
                    b_hit[cr_slot] <= 1'b1;
                end
                st[cr_slot] <= S_POP;
            end

            // Pop issued: empty stack ends the ray, otherwise the entry arrives next cycle
            if (pop_go1) begin
                if (sp[pop_slot1] == 0) st[pop_slot1] <= S_DONE;
                else sp[pop_slot1] <= sp[pop_slot1] - 1'b1;
            end
            if (pop_go2) begin
                if (pe_t > b_t[pop_slot2]) begin
                    st[pop_slot2] <= S_POP;                         // behind the closest hit
                end else if (pe_leaf) begin
                    c_a[pop_slot2] <= pe_a;
                    st[pop_slot2]  <= S_TRI;
                end else begin
                    c_a[pop_slot2]  <= pe_a;
                    c_b[pop_slot2]  <= pe_b;
                    c_one[pop_slot2] <= 1'b0;
                    st[pop_slot2]   <= S_BOX;
                end
            end
        end
    end
endmodule
