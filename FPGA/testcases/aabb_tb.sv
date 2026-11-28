`timescale 1ns / 1ps
// Differential test of the pipelined slab test against AabbRayMath (via AabbReference vectors).
// Vectors stream through rt_ray_inv (per-ray inverse direction, as the traversal engine computes
// it once per ray) and aabb_intersect_q16, one case per clock; results are matched by tag.
module aabb_tb;
    localparam integer MAX_CASES = 4096;

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg signed [31:0] v_min [0:MAX_CASES-1][0:2];
    reg signed [31:0] v_max [0:MAX_CASES-1][0:2];
    reg signed [31:0] v_org [0:MAX_CASES-1][0:2];
    reg signed [31:0] v_dir [0:MAX_CASES-1][0:2];
    reg signed [31:0] v_tmax [0:MAX_CASES-1];
    reg [31:0]        v_hit [0:MAX_CASES-1];
    reg signed [31:0] v_t [0:MAX_CASES-1];

    reg        in_valid = 1'b0;
    reg [11:0] in_index = 0;
    wire       inv_valid;
    wire [11:0] inv_index;
    wire [30:0] inv_x, inv_y, inv_z;

    rt_ray_inv #(.TAGW(12)) ray_inv(
        .clk(clk), .rst(rst), .in_valid(in_valid),
        .dir_x(v_dir[in_index][0]), .dir_y(v_dir[in_index][1]), .dir_z(v_dir[in_index][2]),
        .in_tag(in_index), .out_valid(inv_valid), .inv_x(inv_x), .inv_y(inv_y), .inv_z(inv_z),
        .out_tag(inv_index));

    wire        out_valid, hit;
    wire signed [31:0] t_entry;
    wire [11:0] out_index;

    aabb_intersect_q16 #(.TAGW(12)) dut(
        .clk(clk), .rst(rst), .in_valid(inv_valid),
        .min_x(v_min[inv_index][0]), .min_y(v_min[inv_index][1]), .min_z(v_min[inv_index][2]),
        .max_x(v_max[inv_index][0]), .max_y(v_max[inv_index][1]), .max_z(v_max[inv_index][2]),
        .origin_x(v_org[inv_index][0]), .origin_y(v_org[inv_index][1]), .origin_z(v_org[inv_index][2]),
        .inv_x(inv_x), .inv_y(inv_y), .inv_z(inv_z), .t_max(v_tmax[inv_index]),
        .in_tag(inv_index), .out_valid(out_valid), .hit(hit), .t_entry(t_entry), .out_tag(out_index));

    reg [8191:0] vector_path;
    integer vector_file, scan_count, case_count, checked, failed_count, i;
    reg signed [63:0] err, max_error;

    always @(posedge clk) begin
        if (out_valid) begin
            checked = checked + 1;
            err = {{32{t_entry[31]}}, t_entry} - {{32{v_t[out_index][31]}}, v_t[out_index]};
            if (err < 0) err = -err;
            if (hit && v_hit[out_index][0] && err > max_error) max_error = err;
            if (hit !== v_hit[out_index][0] || (hit && err > 8)) begin
                failed_count = failed_count + 1;
                $display("FAIL case %0d: hit=%0d/%0d t_entry=%0d/%0d", out_index + 1, hit,
                         v_hit[out_index][0], t_entry, v_t[out_index]);
            end
        end
    end

    initial begin
        if (!$value$plusargs("vectors=%s", vector_path)) $fatal(1, "Missing +vectors=<path> argument");
        vector_file = $fopen(vector_path, "r");
        if (vector_file == 0) $fatal(1, "Could not open vector file: %0s", vector_path);
        case_count = 0;
        while (!$feof(vector_file) && case_count < MAX_CASES) begin
            scan_count = $fscanf(vector_file, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                v_min[case_count][0], v_min[case_count][1], v_min[case_count][2],
                v_max[case_count][0], v_max[case_count][1], v_max[case_count][2],
                v_org[case_count][0], v_org[case_count][1], v_org[case_count][2],
                v_dir[case_count][0], v_dir[case_count][1], v_dir[case_count][2],
                v_tmax[case_count], v_hit[case_count], v_t[case_count]);
            if (scan_count == 15) case_count = case_count + 1;
            else if (!$feof(vector_file)) $fatal(1, "Malformed vector record near case %0d", case_count + 1);
        end
        $fclose(vector_file);
        if (case_count == 0) $fatal(1, "No test vectors were read");

        checked = 0; failed_count = 0; max_error = 0;
        repeat (3) @(posedge clk);
        rst <= 1'b0;
        for (i = 0; i < case_count; i = i + 1) begin
            @(posedge clk);
            in_valid <= 1'b1;
            in_index <= i[11:0];
        end
        @(posedge clk);
        in_valid <= 1'b0;
        repeat (40) @(posedge clk);

        if (checked != case_count) $fatal(1, "Only %0d of %0d results came out of the pipeline", checked, case_count);
        if (failed_count != 0)
            $fatal(1, "%0d of %0d AABB cases failed; maximum entry error %0d LSB", failed_count, case_count, max_error);
        $display("PASS: %0d AABB cases match the BVH slab test (max entry error %0d Q16.16 LSB, 1 box/clock)",
                 case_count, max_error);
        $finish;
    end
endmodule
