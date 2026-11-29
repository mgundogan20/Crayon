`timescale 1ns / 1ps
// Unit test of ray_generator: origin passes through, directions are unit
// length and within angle_step/2 of the unjittered GeneratePrimaries direction.
module ray_generator_tb;

    `include "testbench_checks.vh"

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg         start = 1'b0;
    reg  [15:0] pixel_x, pixel_y;
    reg  [15:0] x_resolution = 16'd16;
    reg  [15:0] y_resolution = 16'd9;
    reg  [95:0] camera_origin, camera_forward, camera_right, camera_up;
    reg  [31:0] angle_step, random_value;
    wire        ray_valid;
    wire [95:0] ray_origin, ray_direction;

    ray_generator dut (
        .clk(clk), .rst(rst), .start(start),
        .pixel_x(pixel_x), .pixel_y(pixel_y), .x_resolution(x_resolution), .y_resolution(y_resolution),
        .camera_origin(camera_origin), .camera_forward(camera_forward),
        .camera_right(camera_right), .camera_up(camera_up),
        .angle_step(angle_step), .random_value(random_value),
        .ray_valid(ray_valid), .ray_origin(ray_origin), .ray_direction(ray_direction)
    );

    function real component(input [95:0] vector, input integer index);
        component = single_to_real(vector[32*index +: 32]);
    endfunction

    real step_real, delta_x, delta_y, expected_x, expected_y, expected_z, length, cosine;
    integer x, y;

    initial begin
        camera_origin  = vector_bits(1, 2, 3);
        camera_forward = vector_bits(0, 0, 1);
        camera_right   = vector_bits(1, 0, 0);
        camera_up      = vector_bits(0, 1, 0);
        step_real      = (3.14159265 * 60 / 180) / 9;   // 60 degree field of view
        angle_step     = float_bits(step_real);
        repeat (5) @(posedge clk);
        rst = 1'b0;

        for (y = 0; y < 9; y = y + 4) begin
            for (x = 0; x < 16; x = x + 5) begin
                @(posedge clk);
                pixel_x      <= x;
                pixel_y      <= y;
                random_value <= 32'h2545F491 * (x + 16 * y + 1);
                start        <= 1'b1;
                @(posedge clk);
                start <= 1'b0;
                @(posedge clk);
                while (!ray_valid) @(posedge clk);

                delta_x    = (x - 16 / 2) * step_real;
                delta_y    = (y - 9 / 2) * step_real;
                length     = $sqrt(delta_x * delta_x + delta_y * delta_y + 1);
                expected_x = delta_x / length;
                expected_y = delta_y / length;
                expected_z = 1 / length;
                cosine = component(ray_direction, 0) * expected_x + component(ray_direction, 1) * expected_y
                       + component(ray_direction, 2) * expected_z;
                check_vector("origin", 1, 2, 3, ray_origin, 0);
                check_float("unit length", 1.0, float_bits(component(ray_direction, 0) * component(ray_direction, 0)
                            + component(ray_direction, 1) * component(ray_direction, 1)
                            + component(ray_direction, 2) * component(ray_direction, 2)), 1e-5);
                check_condition("within angle_step/2", cosine >= $cos(step_real / 2) - 1e-6);
            end
        end

        report_results;
        $finish;
    end

endmodule
