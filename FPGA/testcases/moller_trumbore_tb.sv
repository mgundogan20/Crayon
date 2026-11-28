`timescale 1ns / 1ps
// Differential test of the pipelined Moller-Trumbore unit against MollerTrumboreMath (the
// intersection BvhCore/FakePGA call at BVH leaves). One case enters per clock; results are
// matched by tag. Hit/miss must match exactly; on hits t, u, v must match within 8 Q16.16 LSB.
module moller_trumbore_tb;
    localparam integer MAX_CASES = 4096;

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg signed [31:0] vec [0:MAX_CASES-1][0:14];
    reg [31:0]        v_hit [0:MAX_CASES-1];
    reg signed [31:0] v_t [0:MAX_CASES-1];
    reg signed [31:0] v_u [0:MAX_CASES-1];
    reg signed [31:0] v_v [0:MAX_CASES-1];

    reg        in_valid = 1'b0;
    reg [11:0] idx = 0;
    wire       out_valid, hit;
    wire signed [31:0] t, u, v;
    wire [11:0] out_idx;

    moller_trumbore_q16 #(.TAGW(12)) dut(
        .clk(clk), .rst(rst), .in_valid(in_valid),
        .v0_x(vec[idx][0]), .v0_y(vec[idx][1]), .v0_z(vec[idx][2]),
        .e1_x(vec[idx][3]), .e1_y(vec[idx][4]), .e1_z(vec[idx][5]),
        .e2_x(vec[idx][6]), .e2_y(vec[idx][7]), .e2_z(vec[idx][8]),
        .origin_x(vec[idx][9]), .origin_y(vec[idx][10]), .origin_z(vec[idx][11]),
        .direction_x(vec[idx][12]), .direction_y(vec[idx][13]), .direction_z(vec[idx][14]),
        .in_tag(idx), .out_valid(out_valid), .hit(hit), .t(t), .u(u), .v(v), .out_tag(out_idx));

    function automatic [63:0] absdiff(input signed [31:0] a, input signed [31:0] b);
        reg signed [63:0] d;
        begin
            d = {{32{a[31]}}, a} - {{32{b[31]}}, b};
            absdiff = d < 0 ? -d : d;
        end
    endfunction

    reg [8191:0] vector_path;
    integer vector_file, scan_count, case_count, checked, failed_count, i;
    reg [63:0] et, eu, ev, max_error;

    always @(posedge clk) begin
        if (out_valid) begin
            checked = checked + 1;
            et = absdiff(t, v_t[out_idx]);
            eu = absdiff(u, v_u[out_idx]);
            ev = absdiff(v, v_v[out_idx]);
            if (hit && v_hit[out_idx][0]) begin
                if (et > max_error) max_error = et;
                if (eu > max_error) max_error = eu;
                if (ev > max_error) max_error = ev;
            end
            if (hit !== v_hit[out_idx][0] || (hit && (et > 8 || eu > 8 || ev > 8))) begin
                failed_count = failed_count + 1;
                $display("FAIL case %0d: hit=%0d/%0d t=%0d/%0d u=%0d/%0d v=%0d/%0d", out_idx + 1,
                         hit, v_hit[out_idx][0], t, v_t[out_idx], u, v_u[out_idx], v, v_v[out_idx]);
            end
        end
    end

    initial begin
        if (!$value$plusargs("vectors=%s", vector_path)) $fatal(1, "Missing +vectors=<path> argument");
        vector_file = $fopen(vector_path, "r");
        if (vector_file == 0) $fatal(1, "Could not open vector file: %0s", vector_path);
        case_count = 0;
        while (!$feof(vector_file) && case_count < MAX_CASES) begin
            scan_count = $fscanf(vector_file, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                vec[case_count][0], vec[case_count][1], vec[case_count][2],
                vec[case_count][3], vec[case_count][4], vec[case_count][5],
                vec[case_count][6], vec[case_count][7], vec[case_count][8],
                vec[case_count][9], vec[case_count][10], vec[case_count][11],
                vec[case_count][12], vec[case_count][13], vec[case_count][14],
                v_hit[case_count], v_t[case_count], v_u[case_count], v_v[case_count]);
            if (scan_count == 19) case_count = case_count + 1;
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
            idx <= i[11:0];
        end
        @(posedge clk);
        in_valid <= 1'b0;
        repeat (60) @(posedge clk);

        if (checked != case_count) $fatal(1, "Only %0d of %0d results came out of the pipeline", checked, case_count);
        if (failed_count != 0)
            $fatal(1, "%0d of %0d cases failed; maximum Q16.16 error on hits was %0d LSB", failed_count, case_count, max_error);
        $display("PASS: %0d Moller-Trumbore cases match FakePGA (max hit error %0d Q16.16 LSB, 1 triangle/clock)",
                 case_count, max_error);
        $finish;
    end
endmodule
