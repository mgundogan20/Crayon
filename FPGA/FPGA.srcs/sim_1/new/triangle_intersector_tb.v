`timescale 1ns / 1ps
// Unit test of triangle_intersector against the unit right triangle
// V0 = (0,0,0), E1 = (1,0,0), E2 = (0,1,0), with rays pointing down -z.
module triangle_intersector_tb;

    `include "testbench_checks.vh"

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg          start = 1'b0;
    reg  [95:0]  ray_origin, ray_direction;
    reg  [607:0] triangle;
    wire         done, hit;
    wire [31:0]  distance, barycentric_u, barycentric_v;

    triangle_intersector triangle_intersector (
        .clk(clk), .rst(rst), .start(start),
        .ray_origin(ray_origin), .ray_direction(ray_direction), .triangle(triangle),
        .done(done), .hit(hit), .distance(distance),
        .barycentric_u(barycentric_u), .barycentric_v(barycentric_v)
    );

    task intersect(input [95:0] origin, input [95:0] direction);
        begin
            @(posedge clk);
            ray_origin    <= origin;
            ray_direction <= direction;
            start         <= 1'b1;
            @(posedge clk);
            start         <= 1'b0;
            @(posedge clk);
            while (!done) @(posedge clk);
        end
    endtask

    initial begin
        // {N3, N2, N1, E2, E1, V0, material_id}
        triangle = {vector_bits(0, 0, 1), vector_bits(0, 0, 1), vector_bits(0, 0, 1),
                    vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(0, 0, 0), 32'd7};
        repeat (5) @(posedge clk);
        rst = 1'b0;

        intersect(vector_bits(0.25, 0.25, 1), vector_bits(0, 0, -1));
        check_condition("inside: hit", hit);
        check_float("inside: t", 1.0, distance, 1e-6);
        check_float("inside: u", 0.25, barycentric_u, 1e-6);
        check_float("inside: v", 0.25, barycentric_v, 1e-6);

        intersect(vector_bits(0.25, 0.5, 3), vector_bits(0, 0, -1));
        check_condition("farther: hit", hit);
        check_float("farther: t", 3.0, distance, 1e-6);
        check_float("farther: u", 0.25, barycentric_u, 1e-6);
        check_float("farther: v", 0.5, barycentric_v, 1e-6);

        intersect(vector_bits(0, 0.5, 1), vector_bits(0, 0, -1));
        check_condition("edge u = 0: hit", hit);

        intersect(vector_bits(0.25, 0.25, -1), vector_bits(0, 0, -1));
        check_condition("behind: hit reported", hit);
        check_float("behind: t negative", -1.0, distance, 1e-6);

        intersect(vector_bits(2, 0.25, 1), vector_bits(0, 0, -1));
        check_condition("u > 1: miss", !hit);

        intersect(vector_bits(-0.5, 0.25, 1), vector_bits(0, 0, -1));
        check_condition("u < 0: miss", !hit);

        intersect(vector_bits(0.25, -0.5, 1), vector_bits(0, 0, -1));
        check_condition("v < 0: miss", !hit);

        intersect(vector_bits(0.6, 0.6, 1), vector_bits(0, 0, -1));
        check_condition("u + v > 1: miss", !hit);

        intersect(vector_bits(0.25, 0.25, 1), vector_bits(1, 0, 0));
        check_condition("parallel: miss", !hit);

        // Oblique ray from (0.5, 0.5, 2) towards (0.1, 0.2, 0): t = 1 with this direction
        intersect(vector_bits(0.5, 0.5, 2), vector_bits(-0.4, -0.3, -2));
        check_condition("oblique: hit", hit);
        check_float("oblique: t", 1.0, distance, 1e-6);
        check_float("oblique: u", 0.1, barycentric_u, 1e-6);
        check_float("oblique: v", 0.2, barycentric_v, 1e-6);

        report_results;
        $finish;
    end

endmodule
