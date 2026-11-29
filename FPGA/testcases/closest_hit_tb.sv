module closest_hit_tb;
    reg candidate_hit;
    reg signed [31:0] candidate_t, candidate_u, candidate_v, candidate_triangle;
    reg signed [31:0] best_t_in, best_u_in, best_v_in, best_triangle_in;
    wire updated;
    wire signed [31:0] best_t_out, best_u_out, best_v_out, best_triangle_out;

    reg [31:0] expected_updated;
    reg signed [31:0] expected_best_t, expected_best_u, expected_best_v, expected_best_triangle;
    // $fscanf writes into these, then they are copied to the DUT inputs: some Verilator
    // versions do not re-evaluate combinational logic on variables written by $fscanf.
    reg [31:0] in_hit, in_t, in_u, in_v, in_tri, in_bt, in_bu, in_bv, in_btri;
    reg [8191:0] vector_path;
    integer vector_file;
    integer scan_count;
    integer case_count;
    integer failed_count;

    closest_hit_q16 dut(
        .candidate_hit(candidate_hit),
        .candidate_t(candidate_t), .candidate_u(candidate_u), .candidate_v(candidate_v),
        .candidate_triangle(candidate_triangle),
        .best_t_in(best_t_in), .best_u_in(best_u_in), .best_v_in(best_v_in),
        .best_triangle_in(best_triangle_in),
        .updated(updated), .best_t_out(best_t_out), .best_u_out(best_u_out),
        .best_v_out(best_v_out), .best_triangle_out(best_triangle_out)
    );

    initial begin
        if (!$value$plusargs("vectors=%s", vector_path)) begin
            $fatal(1, "Missing +vectors=<path> argument");
        end

        vector_file = $fopen(vector_path, "r");
        if (vector_file == 0) begin
            $fatal(1, "Could not open vector file: %0s", vector_path);
        end

        case_count = 0;
        failed_count = 0;
        while (!$feof(vector_file)) begin
            scan_count = $fscanf(
                vector_file,
                "%h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                in_hit, in_t, in_u, in_v, in_tri,
                in_bt, in_bu, in_bv, in_btri, expected_updated,
                expected_best_t, expected_best_u, expected_best_v, expected_best_triangle
            );
            if (scan_count == 14) begin
                candidate_hit = in_hit[0];
                candidate_t = in_t; candidate_u = in_u; candidate_v = in_v; candidate_triangle = in_tri;
                best_t_in = in_bt; best_u_in = in_bu; best_v_in = in_bv; best_triangle_in = in_btri;
                #1;
                case_count = case_count + 1;
                if (updated !== expected_updated[0] ||
                    best_t_out !== expected_best_t ||
                    best_u_out !== expected_best_u ||
                    best_v_out !== expected_best_v ||
                    best_triangle_out !== expected_best_triangle) begin
                    failed_count = failed_count + 1;
                    $display("FAIL closest-hit case %0d", case_count);
                end
            end else if (!$feof(vector_file)) begin
                $fatal(1, "Malformed vector record near case %0d (read %0d fields)", case_count + 1, scan_count);
            end
        end
        $fclose(vector_file);

        if (case_count == 0) begin
            $fatal(1, "No test vectors were read");
        end
        if (failed_count != 0) begin
            $fatal(1, "%0d of %0d closest-hit cases failed", failed_count, case_count);
        end

        $display("PASS: %0d closest-hit candidate updates match BVH reference logic", case_count);
        $finish;
    end
endmodule
