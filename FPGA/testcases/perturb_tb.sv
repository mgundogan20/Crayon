`timescale 1ns / 1ps
// Differential test of rt_perturb (cone sampling around a unit axis) against
// RtSampling.PerturbDirection, the jitter FakePGA applies to primary and reflected rays.
// One case per clock; the result for case i is checked 42 clocks later.
module perturb_tb;
    localparam integer MAX_CASES = 4096;
    localparam integer LAT = 42;
    localparam integer TOL = 40;   // Q16.16 LSB per component (~6e-4)

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg signed [31:0] ax [0:MAX_CASES-1], ay [0:MAX_CASES-1], az [0:MAX_CASES-1];
    reg [31:0] omc [0:MAX_CASES-1];
    reg [15:0] rc [0:MAX_CASES-1];
    reg [9:0]  ph [0:MAX_CASES-1];
    reg signed [31:0] ex [0:MAX_CASES-1], ey [0:MAX_CASES-1], ez [0:MAX_CASES-1];

    integer idx = 0;
    wire signed [17:0] ox, oy, oz;
    rt_perturb dut(.clk(clk), .rst(rst), .nx(ax[idx][17:0]), .ny(ay[idx][17:0]), .nz(az[idx][17:0]),
        .omc(omc[idx]), .rcos(rc[idx]), .phi(ph[idx]), .ox(ox), .oy(oy), .oz(oz));

    function automatic integer absd(input signed [31:0] a, input signed [31:0] b);
        absd = (a > b) ? a - b : b - a;
    endfunction

    reg [8191:0] vector_path;
    integer f, r, n, i, failed, worst, e;
    initial begin
        if (!$value$plusargs("vectors=%s", vector_path)) $fatal(1, "Missing +vectors=<path>");
        f = $fopen(vector_path, "r");
        if (f == 0) $fatal(1, "Cannot open %0s", vector_path);
        n = 0;
        while (!$feof(f) && n < MAX_CASES) begin
            r = $fscanf(f, "%h %h %h %h %h %h %h %h %h\n", ax[n], ay[n], az[n], omc[n], rc[n], ph[n], ex[n], ey[n], ez[n]);
            if (r == 9) n = n + 1;
        end
        $fclose(f);
        if (n == 0) $fatal(1, "No vectors");
        failed = 0; worst = 0;
        repeat (3) @(posedge clk);
        rst <= 1'b0;
        for (i = 0; i < n + LAT; i = i + 1) begin
            if (i < n) idx = i;
            @(posedge clk);
            #1;
            if (i >= LAT - 1 && i - (LAT - 1) < n) begin
                e = absd(ox, ex[i-(LAT-1)]);
                if (absd(oy, ey[i-(LAT-1)]) > e) e = absd(oy, ey[i-(LAT-1)]);
                if (absd(oz, ez[i-(LAT-1)]) > e) e = absd(oz, ez[i-(LAT-1)]);
                if (e > worst) worst = e;
                if (e > TOL) begin
                    failed = failed + 1;
                    if (failed <= 10)
                        $display("FAIL case %0d: axis (%0d,%0d,%0d) omc %0d r %0d phi %0d: got (%0d,%0d,%0d) expected (%0d,%0d,%0d)",
                                 i-(LAT-1), ax[i-(LAT-1)], ay[i-(LAT-1)], az[i-(LAT-1)], omc[i-(LAT-1)], rc[i-(LAT-1)],
                                 ph[i-(LAT-1)], ox, oy, oz, ex[i-(LAT-1)], ey[i-(LAT-1)], ez[i-(LAT-1)]);
                end
            end
        end
        if (failed != 0) $fatal(1, "%0d of %0d perturbation cases failed (worst %0d LSB)", failed, n, worst);
        $display("PASS: %0d perturbation cases match RtSampling.PerturbDirection (worst component error %0d Q16.16 LSB)", n, worst);
        $finish;
    end
endmodule
