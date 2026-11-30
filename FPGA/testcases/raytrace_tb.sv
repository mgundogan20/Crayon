`timescale 1ns / 1ps
// End-to-end accelerator test on rt_system's byte interface (everything but the UART PHY, which
// sceneloading_tb covers). Uses files written by `RtReference scene <dir>`:
//   load.hex    UART load stream (scene from the shared BVH builder)
//   render.hex  render command (camera, resolution, bounces, seed)
//   params.txt  width height nodes triangles materials lights [samples]
// Sends both, waits for the render (all samples run on the chip: rt_core repeats the frame with
// seeds seed..seed+N-1 and rt_frame_accum averages them), reads the averaged frame back once with
// READ_FRAME, checks the STATUS response, and writes <dir>/fpga_rgb.hex for `RtReference compare`.
module raytrace_tb;
    localparam integer MAX_STREAM = 1 << 18;

    reg clk = 1'b0;
    always #5 clk = ~clk;   // 100 MHz
    reg rst = 1'b1;

    reg        rx_valid = 1'b0;
    reg [7:0]  rx_data = 8'h00;
    wire       tx_start;
    wire [7:0] tx_data;
    wire       load_done, render_busy;
    wire [7:0] status;
    wire [31:0] cycles, box_steps, tri_steps, shadow_rays, primary_rays;

    rt_system dut(
        .clk(clk), .rst(rst), .rx_valid(rx_valid), .rx_data(rx_data),
        .tx_start(tx_start), .tx_data(tx_data), .tx_ready(1'b1),
        .load_done(load_done), .render_busy(render_busy), .status(status), .cycles(cycles),
        .box_steps(box_steps), .tri_steps(tri_steps), .shadow_rays(shadow_rays), .primary_rays(primary_rays));

    // Host-side receive queue
    reg [7:0] rxq [0:MAX_STREAM-1];
    integer   rxq_n = 0;
    always @(posedge clk) begin
        if (tx_start) begin   // tx_ready is tied high: every presented byte is accepted
            rxq[rxq_n] <= tx_data;
            rxq_n <= rxq_n + 1;
        end
    end

    reg [7:0] stream [0:MAX_STREAM-1];
    integer   stream_n;

    task automatic send_byte(input [7:0] b);
        begin
            @(posedge clk);
            rx_valid <= 1'b1;
            rx_data  <= b;
            @(posedge clk);
            rx_valid <= 1'b0;
        end
    endtask

    task automatic load_hex(input [8191:0] path);
        integer f, r;
        reg [7:0] b;
        begin
            f = $fopen(path, "r");
            if (f == 0) $fatal(1, "Cannot open %0s", path);
            stream_n = 0;
            while (!$feof(f)) begin
                r = $fscanf(f, "%h\n", b);
                if (r == 1) begin
                    stream[stream_n] = b;
                    stream_n = stream_n + 1;
                end
            end
            $fclose(f);
        end
    endtask

    task automatic send_stream;
        integer i;
        begin
            for (i = 0; i < stream_n; i = i + 1) send_byte(stream[i]);
        end
    endtask

    // Debug: +trace=<pixel> prints that pixel's jobs and results (compare with RtReference --trace-pixel)
    integer trace_pixel = -1;
    reg [15:0] slot_pixel [0:31];
    initial if (!$value$plusargs("trace=%d", trace_pixel)) trace_pixel = -1;
    always @(posedge clk) begin
        if (dut.core.sh_valid) slot_pixel[dut.core.sh_slot] = dut.core.sh_pixel;
        if (trace_pixel >= 0) begin
            if (dut.core.sh_valid && dut.core.sh_pixel == trace_pixel)
                $display("[rtl] pixel %0d: shade job mode=%0d bounce=%0d hit=%0d t=%0d u=%0d v=%0d tri=%0d",
                         trace_pixel, dut.core.sh_mode, dut.core.sh_bounce, dut.core.sh_hit, dut.core.sh_t,
                         dut.core.sh_u, dut.core.sh_v, dut.core.sh_tri);
            if (dut.core.sr_valid && slot_pixel[dut.core.sr_slot] == trace_pixel)
                $display("[rtl]   result: o=(%0d,%0d,%0d) d=(%0d,%0d,%0d) rc=(%0d,%0d,%0d) acc=(%0d,%0d,%0d) shadow=%0d sd=(%0d,%0d,%0d) tmax=%0d contrib=(%0d,%0d,%0d)",
                         dut.core.sr_ox, dut.core.sr_oy, dut.core.sr_oz, dut.core.sr_dx, dut.core.sr_dy, dut.core.sr_dz,
                         dut.core.sr_rcx, dut.core.sr_rcy, dut.core.sr_rcz, dut.core.sr_ax, dut.core.sr_ay, dut.core.sr_az,
                         dut.core.sr_shadow, dut.core.sr_sdx, dut.core.sr_sdy, dut.core.sr_sdz, dut.core.sr_stmax,
                         dut.core.sr_cx, dut.core.sr_cy, dut.core.sr_cz);
            if (dut.core.td_valid && slot_pixel[dut.core.td_slot] == trace_pixel)
                $display("[rtl]   trace done: shadow=%0d hit=%0d t=%0d u=%0d v=%0d tri=%0d mat=%0d",
                         dut.core.scheduler.shw[dut.core.td_slot], dut.core.td_hit, dut.core.td_t,
                         dut.core.td_u, dut.core.td_v, dut.core.td_tri, dut.core.td_mat);
        end
    end

    reg [8191:0] dir;
    reg [8191:0] path;

`ifdef RECORD_TRAV
    // RECORD_TRAV (run_netlist_replay.ps1): writes <dir>/trav_io.txt, one line per clock of the first
    // render: every input of rt_traversal as its flops sample it, then its outputs before the edge.
    // trav_replay_tb.sv drives a synthesized rt_traversal with these inputs and compares its outputs.
    integer trav_f = 0, trav_done = 0;
    reg [8191:0] trav_path;
    always @(posedge clk) begin
        if (trav_f == 0 && trav_done == 0 && dut.core.render_busy) begin
            $sformat(trav_path, "%0s/trav_io.txt", dir);
            trav_f = $fopen(trav_path, "w");
        end
        if (trav_f != 0) begin
            if (!dut.core.render_busy) begin $fclose(trav_f); trav_f = 0; trav_done = 1; end
            else begin
                $fwrite(trav_f, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h ",
                    dut.core.traversal.rst, dut.core.traversal.root, dut.core.traversal.start_valid,
                    dut.core.traversal.start_slot, dut.core.traversal.start_ox, dut.core.traversal.start_oy,
                    dut.core.traversal.start_oz, dut.core.traversal.start_dx, dut.core.traversal.start_dy,
                    dut.core.traversal.start_dz, dut.core.traversal.start_tmax, dut.core.traversal.node_a,
                    dut.core.traversal.node_b, dut.core.traversal.tri_data, dut.core.traversal.clear_stats, 1'b0);
                $fwrite(trav_f, "%h %h %h %h %h %h %h %h %h %h %h %h\n",
                    dut.core.traversal.done_valid, dut.core.traversal.done_slot, dut.core.traversal.done_hit,
                    dut.core.traversal.done_t, dut.core.traversal.done_u, dut.core.traversal.done_v,
                    dut.core.traversal.done_tri, dut.core.traversal.done_mat, dut.core.traversal.node_addr_a,
                    dut.core.traversal.node_addr_b, dut.core.traversal.tri_addr, dut.core.traversal.stack_overflow);
            end
        end
    end
`endif

    integer width, height, nodes, tris, mats, lights, samples, avg_sum;
    integer f, r, i, start_cycle, render_cycles, timeout, expected;
    reg [7:0] st;
    reg [31:0] cyc;
    real seconds, steps_per_cycle;
    integer renders, rk;
    reg [31:0] frame_sum;
    integer traced = 0;
    always @(posedge clk) if (dut.core.tr_valid) traced <= traced + 1;

    initial begin
        if (!$value$plusargs("dir=%s", dir)) $fatal(1, "Missing +dir=<scene directory>");

        $sformat(path, "%0s/params.txt", dir);
        f = $fopen(path, "r");
        if (f == 0) $fatal(1, "Cannot open %0s", path);
        samples = 1;
        r = $fscanf(f, "%d %d %d %d %d %d %d", width, height, nodes, tris, mats, lights, samples);
        $fclose(f);
        if (r < 7) samples = 1;
        $display("Scene: %0d nodes, %0d triangles, %0d materials, %0d light triangles; %0dx%0d, %0d sample(s)",
                 nodes, tris, mats, lights, width, height, samples);

        repeat (5) @(posedge clk);
        rst <= 1'b0;
        repeat (5) @(posedge clk);

        // ---- load
        $sformat(path, "%0s/load.hex", dir);
        load_hex(path);
        send_stream();
        timeout = 0;
        while (!status[0] && timeout < 2_000_000) begin @(posedge clk); timeout = timeout + 1; end
        if (!status[0]) $fatal(1, "Scene never became ready (status %02h)", status);
        $display("Scene loaded (%0d bytes); light list built", stream_n);
        if (dut.core.light_count != lights)
            $fatal(1, "Light list has %0d entries, reference has %0d", dut.core.light_count, lights);

        // ---- render (every sample on the chip); +renders=N repeats render + readback N times
        // without a reset, as the board does between BTNC presses. Render k > 0 writes fpga_rgb_<k>.hex
        if (!$value$plusargs("renders=%d", renders)) renders = 1;
        for (rk = 0; rk < renders; rk = rk + 1) begin
        $sformat(path, "%0s/render.hex", dir);
        load_hex(path);
        send_stream();
        repeat (4) @(posedge clk);
        if (status[4]) $fatal(1, "Render command rejected (status %02h)", status);
        traced = 0;
        timeout = 0;
        while (!status[2] && timeout < 2_000_000_000) begin @(posedge clk); timeout = timeout + 1; end
        if (!status[2]) $fatal(1, "Render did not finish (status %02h)", status);
        if (status[3]) $fatal(1, "Traversal stack overflowed");
        render_cycles = cycles;

        // ---- read the averaged frame back over the protocol
        rxq_n = 0;
        send_byte(8'hA5);
        send_byte(8'h5F);
        expected = width * height * 3;
        timeout = 0;
        while (rxq_n < expected && timeout < 10_000_000) begin @(posedge clk); timeout = timeout + 1; end
        if (rxq_n != expected) $fatal(1, "READ_FRAME returned %0d of %0d bytes", rxq_n, expected);
        // The averaging divider must return exactly (sum + N/2) / N of the on-chip sums
        for (i = 0; i < expected; i = i + 1) begin
            avg_sum = dut.core.frame_buffer.memory[i / 3][16 * (i % 3) +: 16];
            if (rxq[i] != (avg_sum + samples / 2) / samples)
                $fatal(1, "Frame byte %0d is %0d; sum %0d / %0d samples should give %0d", i, rxq[i], avg_sum,
                       samples, (avg_sum + samples / 2) / samples);
        end
        if (rk == 0) $sformat(path, "%0s/fpga_rgb.hex", dir);
        else         $sformat(path, "%0s/fpga_rgb_%0d.hex", dir, rk);
        f = $fopen(path, "w");
        frame_sum = 0;
        for (i = 0; i < width * height; i = i + 1) begin
            $fwrite(f, "%02X%02X%02X\n", rxq[3*i], rxq[3*i+1], rxq[3*i+2]);
            frame_sum = frame_sum * 31 + {rxq[3*i], rxq[3*i+1], rxq[3*i+2]};
        end
        $fclose(f);
        $display("Render %0d: %0d cycles, frame checksum %08h -> %0s", rk, render_cycles, frame_sum, path);
        repeat (20) @(posedge clk);
        end
        $sformat(path, "%0s/fpga_rgb.hex", dir);

        // ---- status over the protocol
        repeat (20) @(posedge clk);
        rxq_n = 0;
        send_byte(8'hA5);
        send_byte(8'h60);
        timeout = 0;
        while (rxq_n < 5 && timeout < 1000) begin @(posedge clk); timeout = timeout + 1; end
        st  = rxq[0];
        cyc = {rxq[4], rxq[3], rxq[2], rxq[1]};
        if (rxq_n != 5 || st !== status || cyc !== cycles)
            $fatal(1, "STATUS returned %0d bytes: %02h / %0d (expected %02h / %0d)", rxq_n, st, cyc, status, cycles);

        seconds = render_cycles / 100.0e6;
        steps_per_cycle = (box_steps + tri_steps) * 1.0 / render_cycles;
        $display("Render: %0d cycles (%0.3f ms at 100 MHz) for %0d pixels x %0d sample(s), %0d cycles per sample",
                 render_cycles, seconds * 1000.0, width * height, samples, render_cycles / samples);
        $display("  traversal: %0d box steps + %0d triangle steps = %0.2f steps/cycle",
                 box_steps, tri_steps, steps_per_cycle);
        $display("  rays traced: %0d (%0d shadow), %0d primary rays generated; %0.1f Mrays/s; %0.1f triangle tests/pixel/sample",
                 traced, shadow_rays, primary_rays, traced / 1.0e6 / seconds, tri_steps * 1.0 / (width * height * samples));
        $display("PASS: frame rendered and read back (%0d bytes); wrote %0s", expected, path);
        $finish;
    end
endmodule
