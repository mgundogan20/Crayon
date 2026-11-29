`timescale 1ns / 1ps
// Unit test of bvh_traversal on a hand-built tree laid out like BVH.cs builds
// it (leaves first, root last):
//   triangle 0: unit right triangle at z = 0     leaf node 0
//   triangle 1: the same at z = -1               leaf node 1
//   triangle 2: the same moved to x = 5, z = 0   leaf node 2
//   node 3 = (0, 1), node 4 = root = (3, 2)
// Memories are local models with the same 1-clock registered read as scene_memory.
module bvh_traversal_tb;

    `include "testbench_checks.vh"

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg          start = 1'b0;
    reg          any_hit;
    reg  [95:0]  ray_origin, ray_direction;
    reg  [31:0]  max_distance;
    wire [11:0]  node_address;
    reg  [255:0] node_data;
    wire [10:0]  triangle_address;
    reg  [607:0] triangle_data;
    wire         done, hit;
    wire [10:0]  triangle_index;
    wire [31:0]  distance, barycentric_u, barycentric_v;

    bvh_traversal dut (
        .clk(clk), .rst(rst), .start(start), .any_hit(any_hit),
        .ray_origin(ray_origin), .ray_direction(ray_direction), .max_distance(max_distance),
        .root_node(12'd4),
        .node_address(node_address), .node_data(node_data),
        .triangle_address(triangle_address), .triangle_data(triangle_data),
        .done(done), .hit(hit), .triangle_index(triangle_index), .distance(distance),
        .barycentric_u(barycentric_u), .barycentric_v(barycentric_v)
    );

    reg [255:0] node_memory     [0:4];
    reg [607:0] triangle_memory [0:2];
    always @(posedge clk) begin
        node_data     <= node_memory[node_address];
        triangle_data <= triangle_memory[triangle_address];
    end

    // Leaf triangle tests started by the current traversal
    integer intersections;
    always @(posedge clk)
        if (dut.intersector_start) intersections = intersections + 1;

    function [255:0] node(input integer left, input integer right,
                          input [95:0] minimum, input [95:0] maximum);
        node = {maximum, minimum, right[31:0], left[31:0]};
    endfunction

    function [607:0] triangle_at(input real x, input real z);
        triangle_at = {vector_bits(0, 0, 1), vector_bits(0, 0, 1), vector_bits(0, 0, 1),
                       vector_bits(0, 1, 0), vector_bits(1, 0, 0), vector_bits(x, 0, z), 32'd0};
    endfunction

    task traverse(input closest_or_any, input [95:0] origin, input [95:0] direction,
                  input real limit);
        begin
            @(posedge clk);
            intersections = 0;
            any_hit       <= closest_or_any;
            ray_origin    <= origin;
            ray_direction <= direction;
            max_distance  <= float_bits(limit);
            start         <= 1'b1;
            @(posedge clk);
            start         <= 1'b0;
            @(posedge clk);
            while (!done) @(posedge clk);
        end
    endtask

    localparam CLOSEST = 1'b0, ANY = 1'b1;

    initial begin
        triangle_memory[0] = triangle_at(0, 0);
        triangle_memory[1] = triangle_at(0, -1);
        triangle_memory[2] = triangle_at(5, 0);
        node_memory[0] = node(0, -1, vector_bits(0, 0, 0),  vector_bits(1, 1, 0));
        node_memory[1] = node(1, -1, vector_bits(0, 0, -1), vector_bits(1, 1, -1));
        node_memory[2] = node(2, -1, vector_bits(5, 0, 0),  vector_bits(6, 1, 0));
        node_memory[3] = node(0, 1,  vector_bits(0, 0, -1), vector_bits(1, 1, 0));
        node_memory[4] = node(3, 2,  vector_bits(0, 0, -1), vector_bits(6, 1, 0));

        repeat (5) @(posedge clk);
        rst = 1'b0;

        // From above: triangle 0 is nearer; triangle 1 (behind it) is culled
        traverse(CLOSEST, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, -1), 1e10);
        check_condition("above: hit", hit);
        check_condition("above: triangle 0", triangle_index == 0);
        check_float("above: t", 5, distance, 1e-6);
        check_float("above: u", 0.25, barycentric_u, 1e-6);
        check_float("above: v", 0.25, barycentric_v, 1e-6);
        check_condition("above: triangle 1 culled", intersections == 1);

        // From below: triangle 1 is nearer
        traverse(CLOSEST, vector_bits(0.25, 0.5, -5), vector_bits(0, 0, 1), 1e10);
        check_condition("below: hit", hit);
        check_condition("below: triangle 1", triangle_index == 1);
        check_float("below: t", 4, distance, 1e-6);
        check_condition("below: triangle 0 culled", intersections == 1);

        // The other subtree
        traverse(CLOSEST, vector_bits(5.5, 0.25, 5), vector_bits(0, 0, -1), 1e10);
        check_condition("right: hit", hit);
        check_condition("right: triangle 2", triangle_index == 2);
        check_float("right: t", 5, distance, 1e-6);

        // Inside the root box but between the leaves
        traverse(CLOSEST, vector_bits(3, 0.5, 5), vector_bits(0, 0, -1), 1e10);
        check_condition("gap: miss", !hit);
        check_float("gap: distance = max", 1e10, distance, 1e-6);
        check_condition("gap: no triangle tested", intersections == 0);

        // Misses the root box
        traverse(CLOSEST, vector_bits(10, 10, 10), vector_bits(0, 1, 0), 1e10);
        check_condition("outside: miss", !hit);

        // Oblique ray with a zero component (SafeInv) into triangle 2
        traverse(CLOSEST, vector_bits(5.25, 5, 0.25), vector_bits(0, -1, -0.05), 1e10);
        check_condition("oblique: hit", hit);
        check_condition("oblique: triangle 2", triangle_index == 2);

        // Closest-hit limited to closer than the hit
        traverse(CLOSEST, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, -1), 4.9);
        check_condition("limited closest: miss", !hit);

        // Any-hit
        traverse(ANY, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, -1), 100);
        check_condition("any: hit", hit);
        check_condition("any: a front triangle", triangle_index == 0 || triangle_index == 1);

        traverse(ANY, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, -1), 4.9);
        check_condition("any short: miss", !hit);

        traverse(ANY, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, -1), 5.5);
        check_condition("any between: hit", hit);
        check_condition("any between: triangle 0", triangle_index == 0);
        check_float("any between: t", 5, distance, 1e-6);

        traverse(ANY, vector_bits(3, 0.5, 5), vector_bits(0, 0, -1), 100);
        check_condition("any gap: miss", !hit);

        // Start beyond the scene, looking away
        traverse(ANY, vector_bits(0.25, 0.25, 5), vector_bits(0, 0, 1), 100);
        check_condition("any away: miss", !hit);

        report_results;
        $finish;
    end

    initial begin
        #5_000_000;
        $display("TIMEOUT");
        $finish;
    end

endmodule
