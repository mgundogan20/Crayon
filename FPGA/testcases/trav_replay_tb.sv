`timescale 1ns / 1ps
// Replays a recording of rt_traversal's ports (raytrace_tb compiled with RECORD_TRAV writes
// trav_io.txt) into a standalone rt_traversal, normally a post-synthesis netlist, and compares its
// outputs with the recording cycle by cycle. Reports the first cycles where they differ.
// Driven by run_netlist_replay.ps1.
//   +io=<path to trav_io.txt>
// done_* are compared only when done_valid is set; the memory addresses are compared every cycle.
module trav_replay_tb;
    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg               rst = 1'b1;
    reg  [11:0]       root = 0;
    reg               start_valid = 0;
    reg  [4:0]        start_slot = 0;
    reg  signed [31:0] start_ox = 0, start_oy = 0, start_oz = 0, start_tmax = 0;
    reg  signed [17:0] start_dx = 0, start_dy = 0, start_dz = 0;
    reg  [319:0]      node_a = 0, node_b = 0;
    reg  [607:0]      tri_data = 0;
    reg               clear_stats = 0, pad;

    wire              done_valid, done_hit, stack_overflow;
    wire [4:0]        done_slot;
    wire signed [31:0] done_t;
    wire signed [17:0] done_u, done_v;
    wire [10:0]       done_tri, tri_addr;
    wire [7:0]        done_mat;
    wire [11:0]       node_addr_a, node_addr_b;
    wire [31:0]       box_steps, tri_steps;

    rt_traversal #(.NS(32), .SW(5), .NAW(12), .TAW(11)) dut(
        .clk(clk), .rst(rst), .root(root),
        .start_valid(start_valid), .start_slot(start_slot),
        .start_ox(start_ox), .start_oy(start_oy), .start_oz(start_oz),
        .start_dx(start_dx), .start_dy(start_dy), .start_dz(start_dz), .start_tmax(start_tmax),
        .done_valid(done_valid), .done_slot(done_slot), .done_hit(done_hit), .done_t(done_t),
        .done_u(done_u), .done_v(done_v), .done_tri(done_tri), .done_mat(done_mat),
        .node_addr_a(node_addr_a), .node_addr_b(node_addr_b), .node_a(node_a), .node_b(node_b),
        .tri_addr(tri_addr), .tri_data(tri_data),
        .clear_stats(clear_stats), .stack_overflow(stack_overflow),
        .box_steps(box_steps), .tri_steps(tri_steps));

    // recorded outputs
    reg              e_valid, e_hit, e_ovf;
    reg [4:0]        e_slot;
    reg [31:0]       e_t;
    reg [17:0]       e_u, e_v;
    reg [10:0]       e_tri, e_taddr;
    reg [7:0]        e_mat;
    reg [11:0]       e_na, e_nb;
    reg              i_rst;

    reg [8191:0] io;
    integer f, r, cycle, done_ok, done_bad, addr_bad, first_bad;
    initial begin
        if (!$value$plusargs("io=%s", io)) $fatal(1, "Missing +io=<trav_io.txt>");
        f = $fopen(io, "r");
        if (f == 0) $fatal(1, "Cannot open %0s", io);
        // Reset, as after BTNC: the engine is idle in its reset state when the render starts
        repeat (30) @(posedge clk);   // past the netlist's 100 ns global set/reset (glbl)
        @(negedge clk) rst = 1'b0;
        repeat (5) @(posedge clk);
        cycle = 0; done_ok = 0; done_bad = 0; addr_bad = 0; first_bad = -1;
        while (!$feof(f)) begin
            @(negedge clk);
            r = $fscanf(f, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                i_rst, root, start_valid, start_slot, start_ox, start_oy, start_oz, start_dx, start_dy, start_dz,
                start_tmax, node_a, node_b, tri_data, clear_stats, pad,
                e_valid, e_slot, e_hit, e_t, e_u, e_v, e_tri, e_mat, e_na, e_nb, e_taddr, e_ovf);
            if (r != 28) begin
                if (r > 0) $display("Short line at cycle %0d (%0d fields)", cycle, r);
                break;
            end
            // Outputs now hold what the previous edge produced: compare with the recording
            if (done_valid !== e_valid || (e_valid && (done_slot !== e_slot || done_hit !== e_hit ||
                (e_hit && (done_t !== e_t || done_u !== e_u || done_v !== e_v || done_tri !== e_tri || done_mat !== e_mat))))) begin
                done_bad = done_bad + 1;
                if (done_bad <= 10)
                    $display("cycle %0d: done got valid=%0d slot=%0d hit=%0d t=%0d u=%0d v=%0d tri=%0d mat=%0d | expected valid=%0d slot=%0d hit=%0d t=%0d u=%0d v=%0d tri=%0d mat=%0d",
                             cycle, done_valid, done_slot, done_hit, done_t, done_u, done_v, done_tri, done_mat,
                             e_valid, e_slot, e_hit, e_t, e_u, e_v, e_tri, e_mat);
                if (first_bad < 0) first_bad = cycle;
            end else if (e_valid) done_ok = done_ok + 1;
            if (node_addr_a !== e_na || node_addr_b !== e_nb || tri_addr !== e_taddr) begin
                addr_bad = addr_bad + 1;
                if (addr_bad <= 10)
                    $display("cycle %0d: addresses got node %0d/%0d tri %0d | expected %0d/%0d tri %0d",
                             cycle, node_addr_a, node_addr_b, tri_addr, e_na, e_nb, e_taddr);
                if (first_bad < 0) first_bad = cycle;
            end
            cycle = cycle + 1;
        end
        $display("Replayed %0d cycles: %0d results match, %0d results differ, %0d cycles with different addresses; first difference at cycle %0d",
                 cycle, done_ok, done_bad, addr_bad, first_bad);
        if (done_bad == 0 && addr_bad == 0) $display("MATCH: rt_traversal behaves like the RTL");
        else $display("DIFFERS: rt_traversal does not behave like the RTL");
        $finish;
    end
endmodule
