`timescale 1ns / 1ps
// Unit test of bounce_ray (and through it direction_perturber): colors,
// hit position/offset, normal interpolation, mirror reflection at smoothness
// 255, unit-length perturbed directions inside the cone, and a miss.
module bounce_ray_tb;

    `include "testbench_checks.vh"

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg          start = 1'b0;
    reg  [95:0]  ray_origin, ray_direction, ray_color, accumulated_color;
    reg          hit;
    reg  [31:0]  distance, barycentric_u, barycentric_v, random_value;
    reg  [607:0] triangle;
    reg  [199:0] material;
    wire         done;
    wire [95:0]  next_origin, next_direction, next_ray_color, next_accumulated_color, shading_normal;

    bounce_ray dut (
        .clk(clk), .rst(rst), .start(start),
        .ray_origin(ray_origin), .ray_direction(ray_direction),
        .ray_color(ray_color), .accumulated_color(accumulated_color),
        .hit(hit), .distance(distance), .barycentric_u(barycentric_u), .barycentric_v(barycentric_v),
        .triangle(triangle), .material(material), .random_value(random_value),
        .done(done), .next_origin(next_origin), .next_direction(next_direction),
        .next_ray_color(next_ray_color), .next_accumulated_color(next_accumulated_color),
        .shading_normal(shading_normal)
    );

    task shade;
        begin
            @(posedge clk);
            start <= 1'b1;
            @(posedge clk);
            start <= 1'b0;
            @(posedge clk);
            while (!done) @(posedge clk);
        end
    endtask

    function real component(input [95:0] vector, input integer index);
        component = single_to_real(vector[32*index +: 32]);
    endfunction

    function real dot(input [95:0] first, input [95:0] second);
        dot = component(first, 0) * component(second, 0) + component(first, 1) * component(second, 1)
            + component(first, 2) * component(second, 2);
    endfunction

    function [199:0] make_material(input [95:0] diffuse, input [95:0] emission, input [7:0] smoothness);
        make_material = {smoothness, emission, diffuse};
    endfunction

    integer trial;
    reg [95:0] mirror;
    real cosine_limit;

    initial begin
        // Unit triangle at z = 0, flat normals (0, 0, 1)
        triangle = {vector_bits(0, 0, 1), vector_bits(0, 0, 1), vector_bits(0, 0, 1),
                    vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(0, 0, 0), 32'd1};
        repeat (5) @(posedge clk);
        rst = 1'b0;

        // ---- hit, mirror ---------------------------------------------------
        ray_origin        = vector_bits(0.25, 0.25, 1);
        ray_direction     = vector_bits(0.70710678, 0, -0.70710678);
        ray_color         = vector_bits(1, 0.5, 0.25);
        accumulated_color = vector_bits(0.1, 0.1, 0.1);
        hit               = 1'b1;
        distance          = float_bits(1.41421356);
        barycentric_u     = float_bits(0.25);
        barycentric_v     = float_bits(0.25);
        material          = make_material(vector_bits(0.5, 0.5, 0.5), vector_bits(1, 2, 3), 8'd255);
        random_value      = 32'h1234ABCD;
        shade;
        check_vector("mirror: accumulated", 1.1, 1.1, 0.85, next_accumulated_color, 1e-6);
        check_vector("mirror: ray color", 0.5, 0.25, 0.125, next_ray_color, 1e-6);
        check_vector("mirror: origin", 1.25, 0.25, 1e-4, next_origin, 1e-6);
        check_vector("mirror: shading normal", 0, 0, 1, shading_normal, 1e-6);
        check_vector("mirror: direction", 0.70710678, 0, 0.70710678, next_direction, 1e-6);

        // ---- interpolated normal -----------------------------------------
        triangle = {vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(0, 0, 1),
                    vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(0, 0, 0), 32'd1};
        ray_direction = vector_bits(0, 0, -1);
        distance      = float_bits(1);
        shade;
        // (0.5 N1 + 0.25 N2 + 0.25 N3) normalized
        check_vector("smooth: shading normal", 0.40824829, 0.40824829, 0.81649658, shading_normal, 1e-5);
        check_vector("smooth: direction", 0.66666667, 0.66666667, 0.33333333, next_direction, 1e-5);
        check_vector("smooth: origin", 0.25, 0.25, 1e-4, next_origin, 1e-6);

        // ---- rough: unit length, inside the cone ---------------------------
        triangle = {vector_bits(0, 0, 1), vector_bits(0, 0, 1), vector_bits(0, 0, 1),
                    vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(0, 0, 0), 32'd1};
        ray_direction = vector_bits(0.6, 0, -0.8);
        distance      = float_bits(1.25);
        mirror        = vector_bits(0.6, 0, 0.8);
        material      = make_material(vector_bits(0.5, 0.5, 0.5), vector_bits(0, 0, 0), 8'd200);
        cosine_limit  = $cos((3.14159265 / 256) * (255 - 200));
        for (trial = 0; trial < 6; trial = trial + 1) begin
            random_value = 32'h9E3779B9 * (trial + 1);
            shade;
            check_float("rough: unit length", 1.0, float_bits(dot(next_direction, next_direction)), 1e-5);
            check_condition("rough: inside the cone", dot(next_direction, mirror) >= cosine_limit - 1e-5);
            check_condition("rough: not the mirror", dot(next_direction, mirror) < 1.0 - 1e-7);
        end

        // ---- miss: material 0, ray unchanged ------------------------------
        hit               = 1'b0;
        ray_origin        = vector_bits(1, 2, 3);
        ray_direction     = vector_bits(0, 1, 0);
        ray_color         = vector_bits(0.5, 0.5, 0.5);
        accumulated_color = vector_bits(0, 0.25, 0);
        material          = make_material(vector_bits(0, 0, 0), vector_bits(0.5, 0.6, 0.7), 8'd0);
        shade;
        check_vector("miss: accumulated", 0.25, 0.55, 0.35, next_accumulated_color, 1e-6);
        check_vector("miss: ray color", 0, 0, 0, next_ray_color, 1e-6);
        check_vector("miss: origin", 1, 2, 3, next_origin, 0);
        check_vector("miss: direction", 0, 1, 0, next_direction, 0);

        report_results;
        $finish;
    end

    initial begin
        #5_000_000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
