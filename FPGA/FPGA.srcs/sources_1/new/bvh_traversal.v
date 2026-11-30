`timescale 1ns / 1ps
// BVH traversal, mirroring BVH.cs:
//   any_hit = 0 (ClosestHit): the root box is tested first; for an inner node
//     both child boxes are tested and pushed far child first, so the nearer one
//     is popped next; a popped entry whose box starts beyond the closest hit so
//     far is skipped. Starts with closest = max_distance.
//   any_hit = 1 (Occluded): a box is tested (against max_distance) when it is
//     popped, children are pushed left then right, and traversal stops at the
//     first leaf hit.
// Stack: STACK_SIZE entries of node index + box entry distance;
// Inputs are latched on start; done pulses once and the results hold until the
// next start. On a miss, hit = 0 and distance = max_distance.
module bvh_traversal #(
    parameter integer tri_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count  = (2**11)-1,
    parameter integer node_bytes     = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth = 12,
    parameter integer float_bytes    = 4,                                    // IEEE-754 single
    parameter integer vector_bytes   = 3*4                                   // float3 x, y, z (x in the low bytes)
)(
    input  wire                             clk,
    input  wire                             rst,
    input  wire                             start,
    input  wire                             any_hit,
    input  wire [vector_bytes*8-1:0]        ray_origin,
    input  wire [vector_bytes*8-1:0]        ray_direction,
    input  wire [float_bytes*8-1:0]         max_distance,
    input  wire [max_tree_depth-1:0]        root_node,      // node_count - 1: the root is the last node
    output reg  [max_tree_depth-1:0]        node_address,
    input  wire [node_bytes*8-1:0]          node_data,
    output reg  [$clog2(max_tri_count)-1:0] triangle_address,
    input  wire [tri_bytes*8-1:0]           triangle_data,
    output reg                              done,
    output reg                              hit,
    output reg  [$clog2(max_tri_count)-1:0] triangle_index,
    output reg  [float_bytes*8-1:0]         distance,
    output reg  [float_bytes*8-1:0]         barycentric_u,
    output reg  [float_bytes*8-1:0]         barycentric_v
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS   = vector_bytes*8;
    localparam integer TRIANGLE_BITS = $clog2(max_tri_count);
    // Node fields: int left, int right, float3 min, float3 max
    localparam integer CHILD_BITS     = (node_bytes - 2*vector_bytes)*4;   // half of the integer part
    localparam integer RIGHT_OFFSET   = CHILD_BITS;
    localparam integer MINIMUM_OFFSET = 2*CHILD_BITS;
    localparam integer MAXIMUM_OFFSET = MINIMUM_OFFSET + VECTOR_BITS;

    localparam integer STACK_SIZE         = 64;   // same as BVH.STACK_SIZE
    localparam integer STACK_POINTER_BITS = $clog2(STACK_SIZE) + 1;

    localparam [FLOAT_BITS-1:0] EPSILON          = 32'h33D6BF95;   // 1e-7
    localparam [FLOAT_BITS-1:0] SAFE_INVERSE_MIN = 32'h322BCC77;   // 1e-8
    localparam [FLOAT_BITS-1:0] HUGE             = 32'h7149F2CA;   // 1e30

    localparam [2:0] SUBTRACT = 3'd1, MULTIPLY = 3'd2;

    localparam [4:0] IDLE             = 5'd0;
    localparam [4:0] INVERSE_ISSUE    = 5'd1;
    localparam [4:0] INVERSE_WAIT     = 5'd2;
    localparam [4:0] BEGIN_TRAVERSAL  = 5'd3;
    localparam [4:0] READ_WAIT        = 5'd4;
    localparam [4:0] READ_LATCH       = 5'd5;
    localparam [4:0] BOX_ISSUE        = 5'd6;
    localparam [4:0] BOX_WAIT         = 5'd7;
    localparam [4:0] BOX_LANES        = 5'd8;
    localparam [4:0] BOX_REDUCE       = 5'd9;
    localparam [4:0] AFTER_ROOT_BOX   = 5'd10;
    localparam [4:0] POP              = 5'd11;
    localparam [4:0] AFTER_POP_READ   = 5'd12;
    localparam [4:0] AFTER_POP_BOX    = 5'd13;
    localparam [4:0] NODE             = 5'd14;
    localparam [4:0] LEAF_START       = 5'd15;
    localparam [4:0] LEAF_WAIT        = 5'd16;
    localparam [4:0] AFTER_LEFT_READ  = 5'd17;
    localparam [4:0] AFTER_LEFT_BOX   = 5'd18;
    localparam [4:0] AFTER_RIGHT_READ = 5'd19;
    localparam [4:0] AFTER_RIGHT_BOX  = 5'd20;
    localparam [4:0] PUSH_SECOND      = 5'd21;
    localparam [4:0] FINISH           = 5'd22;

    reg [4:0] state;
    reg [4:0] return_state;   // where READ_LATCH / BOX_REDUCE continue
    reg [1:0] step;           // component of the inverse; operation of the box test

    reg                     mode_any_hit;
    reg [VECTOR_BITS-1:0]   origin, direction, inverse_direction;
    reg [FLOAT_BITS-1:0]    closest;          // bestT / maxDistance
    reg                     found;

    reg [node_bytes*8-1:0]  fetched_node;     // last node read from memory
    reg [max_tree_depth-1:0] current_left, current_right;

    // ---- stack ------------------------------------------------------------
    reg [max_tree_depth-1:0]   stack_node     [0:STACK_SIZE-1];
    reg [FLOAT_BITS-1:0]       stack_distance [0:STACK_SIZE-1];
    reg [STACK_POINTER_BITS-1:0] stack_pointer;
    reg [max_tree_depth-1:0]   second_push_node;
    reg [FLOAT_BITS-1:0]       second_push_distance;
    reg                        second_push_valid;

    wire [max_tree_depth-1:0] top_node     = stack_node[stack_pointer - 1'b1];
    wire [FLOAT_BITS-1:0]     top_distance = stack_distance[stack_pointer - 1'b1];

    task push(input [max_tree_depth-1:0] node, input [FLOAT_BITS-1:0] entry_distance);
        begin
            if (stack_pointer != STACK_SIZE) begin
                stack_node[stack_pointer]     <= node;
                stack_distance[stack_pointer] <= entry_distance;
                stack_pointer                 <= stack_pointer + 1'b1;
            end
        end
    endtask

    // ---- node fields ------------------------------------------------------
    wire [CHILD_BITS-1:0]  fetched_left    = fetched_node[0 +: CHILD_BITS];
    wire [CHILD_BITS-1:0]  fetched_right   = fetched_node[RIGHT_OFFSET +: CHILD_BITS];
    wire                   fetched_is_leaf = (fetched_right == {CHILD_BITS{1'b1}});   // right == -1
    wire [VECTOR_BITS-1:0] fetched_minimum = fetched_node[MINIMUM_OFFSET +: VECTOR_BITS];
    wire [VECTOR_BITS-1:0] fetched_maximum = fetched_node[MAXIMUM_OFFSET +: VECTOR_BITS];

    task read_node(input [max_tree_depth-1:0] index, input [4:0] continue_state);
        begin
            node_address <= index;
            return_state <= continue_state;
            state        <= READ_WAIT;
        end
    endtask

    task box_test(input [4:0] continue_state);
        begin
            step         <= 2'd0;
            return_state <= continue_state;
            state        <= BOX_ISSUE;
        end
    endtask

    // ---- arithmetic -------------------------------------------------------
    reg                    vector_start;
    reg  [2:0]             vector_operation;
    reg  [VECTOR_BITS-1:0] vector_a, vector_b;
    wire                   vector_done;
    wire [VECTOR_BITS-1:0] vector_result;

    vector_unit #(.float_bytes(float_bytes), .vector_bytes(vector_bytes)) vector_unit (
        .clk(clk), .rst(rst), .start(vector_start), .operation(vector_operation),
        .operand_a(vector_a), .operand_b(vector_b), .operand_c({VECTOR_BITS{1'b0}}),
        .done(vector_done), .result(vector_result)
    );

    reg                   divide_start;
    reg  [FLOAT_BITS-1:0] divide_denominator;
    wire                  divide_done;
    wire [FLOAT_BITS-1:0] divide_result;

    float_divide divider (
        .aclk(clk),
        .s_axis_a_tvalid(divide_start), .s_axis_a_tdata(FLOAT_ONE),
        .s_axis_b_tvalid(divide_start), .s_axis_b_tdata(divide_denominator),
        .m_axis_result_tvalid(divide_done), .m_axis_result_tdata(divide_result)
    );

    // ---- slab test --------------------------------------------------------
    reg [VECTOR_BITS-1:0] minimum_offset, maximum_offset;   // bound - origin, then * inverse
    reg [VECTOR_BITS-1:0] lane_near, lane_far;
    reg                   box_hit;
    reg [FLOAT_BITS-1:0]  box_entry;
    reg [FLOAT_BITS-1:0]  near_value, far_value;   // reduction in progress
    reg                   left_hit;
    reg [FLOAT_BITS-1:0]  left_entry;

    integer component;

    // ---- leaf triangles ---------------------------------------------------
    reg                   intersector_start;
    wire                  intersector_done;
    wire                  intersector_hit;
    wire [FLOAT_BITS-1:0] intersector_distance;
    wire [FLOAT_BITS-1:0] intersector_u;
    wire [FLOAT_BITS-1:0] intersector_v;

    triangle_intersector #(
        .tri_bytes(tri_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes)
    ) triangle_intersector (
        .clk(clk),
        .rst(rst),
        .start(intersector_start),
        .ray_origin(origin),
        .ray_direction(direction),
        .triangle(triangle_data),
        .done(intersector_done),
        .hit(intersector_hit),
        .distance(intersector_distance),
        .barycentric_u(intersector_u),
        .barycentric_v(intersector_v)
    );

    wire leaf_hit = intersector_hit && float_less_than(EPSILON, intersector_distance)
                 && float_less_than(intersector_distance, closest);

    wire [FLOAT_BITS-1:0] inverse_component = direction[step*FLOAT_BITS +: FLOAT_BITS];

    always @(posedge clk) begin
        if (rst) begin
            state                <= IDLE;
            return_state         <= IDLE;
            step                 <= 2'd0;
            node_address         <= 0;
            triangle_address     <= 0;
            done                 <= 1'b0;
            hit                  <= 1'b0;
            triangle_index       <= 0;
            distance             <= 0;
            barycentric_u        <= 0;
            barycentric_v        <= 0;
            mode_any_hit         <= 1'b0;
            origin               <= 0;
            direction            <= 0;
            inverse_direction    <= 0;
            closest              <= 0;
            found                <= 1'b0;
            fetched_node         <= 0;
            current_left         <= 0;
            current_right        <= 0;
            stack_pointer        <= 0;
            second_push_node     <= 0;
            second_push_distance <= 0;
            second_push_valid    <= 1'b0;
            vector_start         <= 1'b0;
            vector_operation     <= SUBTRACT;
            vector_a             <= 0;
            vector_b             <= 0;
            divide_start         <= 1'b0;
            divide_denominator   <= 0;
            minimum_offset       <= 0;
            maximum_offset       <= 0;
            lane_near            <= 0;
            lane_far             <= 0;
            box_hit              <= 1'b0;
            box_entry            <= 0;
            near_value           <= 0;
            far_value            <= 0;
            left_hit             <= 1'b0;
            left_entry           <= 0;
            intersector_start    <= 1'b0;
        end else begin
            done              <= 1'b0;
            vector_start      <= 1'b0;
            divide_start      <= 1'b0;
            intersector_start <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        mode_any_hit <= any_hit;
                        origin       <= ray_origin;
                        direction    <= ray_direction;
                        closest      <= max_distance;
                        found        <= 1'b0;
                        hit          <= 1'b0;
                        distance     <= max_distance;
                        step         <= 2'd0;
                        state        <= INVERSE_ISSUE;
                    end
                end

                // ---- SafeInv of each component ----------------------------------
                INVERSE_ISSUE: begin
                    if (float_less_than(float_absolute(inverse_component), SAFE_INVERSE_MIN)) begin
                        inverse_direction[step*FLOAT_BITS +: FLOAT_BITS] <=
                            float_is_negative(inverse_component) ? {1'b1, HUGE[FLOAT_BITS-2:0]} : HUGE;
                        step  <= step + 1'b1;
                        state <= (step == 2'd2) ? BEGIN_TRAVERSAL : INVERSE_ISSUE;
                    end else begin
                        divide_start       <= 1'b1;
                        divide_denominator <= inverse_component;
                        state              <= INVERSE_WAIT;
                    end
                end

                INVERSE_WAIT: begin
                    if (divide_done) begin
                        inverse_direction[step*FLOAT_BITS +: FLOAT_BITS] <= divide_result;
                        step  <= step + 1'b1;
                        state <= (step == 2'd2) ? BEGIN_TRAVERSAL : INVERSE_ISSUE;
                    end
                end

                BEGIN_TRAVERSAL: begin
                    stack_pointer <= 0;
                    if (mode_any_hit) begin
                        stack_node[0]     <= root_node;   // tested when popped
                        stack_distance[0] <= FLOAT_ZERO;
                        stack_pointer     <= 1;
                        state             <= POP;
                    end else
                        read_node(root_node, AFTER_ROOT_BOX);
                end

                // ---- node read: address -> 1 clock -> data -----------------------
                READ_WAIT: state <= READ_LATCH;

                READ_LATCH: begin
                    fetched_node <= node_data;
                    // Closest-hit tests the root box straight after reading it
                    if (return_state == AFTER_ROOT_BOX || return_state == AFTER_LEFT_BOX
                        || return_state == AFTER_RIGHT_BOX || return_state == AFTER_POP_BOX)
                        box_test(return_state);
                    else
                        state <= return_state;
                end

                // ---- slab test of fetched_node against closest ----------------
                BOX_ISSUE: begin
                    vector_start <= 1'b1;
                    state        <= BOX_WAIT;
                    case (step)
                        2'd0: begin vector_operation <= SUBTRACT; vector_a <= fetched_minimum; vector_b <= origin; end
                        2'd1: begin vector_operation <= SUBTRACT; vector_a <= fetched_maximum; vector_b <= origin; end
                        2'd2: begin vector_operation <= MULTIPLY; vector_a <= minimum_offset;  vector_b <= inverse_direction; end
                        default: begin vector_operation <= MULTIPLY; vector_a <= maximum_offset; vector_b <= inverse_direction; end
                    endcase
                end

                BOX_WAIT: begin
                    if (vector_done) begin
                        if (step == 2'd0 || step == 2'd2) minimum_offset <= vector_result;
                        else                              maximum_offset <= vector_result;
                        step  <= step + 1'b1;
                        state <= (step == 2'd3) ? BOX_LANES : BOX_ISSUE;
                    end
                end

                BOX_LANES: begin
                    // Per-axis entry/exit (swapped for a negative direction)
                    for (component = 0; component < 3; component = component + 1) begin
                        lane_near[component*FLOAT_BITS +: FLOAT_BITS] <=
                            float_minimum(minimum_offset[component*FLOAT_BITS +: FLOAT_BITS],
                                          maximum_offset[component*FLOAT_BITS +: FLOAT_BITS]);
                        lane_far[component*FLOAT_BITS +: FLOAT_BITS] <=
                            float_maximum(minimum_offset[component*FLOAT_BITS +: FLOAT_BITS],
                                          maximum_offset[component*FLOAT_BITS +: FLOAT_BITS]);
                    end
                    step  <= 2'd0;
                    state <= BOX_REDUCE;
                end

                // One float compare per clock (a single-clock chain misses 100 MHz):
                // t_near = max(near.x, near.y, near.z, 0), t_far = min(far.x, far.y, far.z, closest)
                BOX_REDUCE: begin
                    case (step)
                        2'd0: begin
                            near_value <= float_maximum(vector_x(lane_near), vector_y(lane_near));
                            far_value  <= float_minimum(vector_x(lane_far), vector_y(lane_far));
                        end
                        2'd1: begin
                            near_value <= float_maximum(near_value, vector_z(lane_near));
                            far_value  <= float_minimum(far_value, vector_z(lane_far));
                        end
                        2'd2: begin
                            near_value <= float_maximum(near_value, FLOAT_ZERO);
                            far_value  <= float_minimum(far_value, closest);
                        end
                        default: begin
                            box_entry <= near_value;
                            box_hit   <= !float_less_than(far_value, near_value);
                            state     <= return_state;
                        end
                    endcase
                    step <= step + 1'b1;
                end

                // ---- closest-hit: root -------------------------------------------
                AFTER_ROOT_BOX: begin
                    if (box_hit) begin
                        push(root_node, box_entry);
                        state <= POP;
                    end else
                        state <= FINISH;
                end

                // ---- main loop ---------------------------------------------------
                POP: begin
                    if (stack_pointer == 0)
                        state <= FINISH;
                    else begin
                        stack_pointer <= stack_pointer - 1'b1;
                        if (!mode_any_hit && float_less_than(closest, top_distance))
                            state <= POP;   // a closer hit was found after this was pushed
                        else
                            read_node(top_node, mode_any_hit ? AFTER_POP_BOX : NODE);
                    end
                end

                AFTER_POP_BOX: state <= box_hit ? NODE : POP;   // any-hit only

                NODE: begin
                    if (fetched_is_leaf) begin
                        triangle_address <= fetched_left[TRIANGLE_BITS-1:0];
                        state            <= LEAF_START;
                    end else if (mode_any_hit) begin
                        push(fetched_left[max_tree_depth-1:0], FLOAT_ZERO);
                        second_push_node     <= fetched_right[max_tree_depth-1:0];
                        second_push_distance <= FLOAT_ZERO;
                        second_push_valid    <= 1'b1;
                        state                <= PUSH_SECOND;
                    end else begin
                        current_left  <= fetched_left[max_tree_depth-1:0];
                        current_right <= fetched_right[max_tree_depth-1:0];
                        read_node(fetched_left[max_tree_depth-1:0], AFTER_LEFT_BOX);
                    end
                end

                // triangle_data is valid the clock after the address
                LEAF_START: begin
                    intersector_start <= 1'b1;
                    state             <= LEAF_WAIT;
                end

                LEAF_WAIT: begin
                    if (intersector_done) begin
                        state <= POP;
                        if (leaf_hit) begin
                            found          <= 1'b1;
                            triangle_index <= triangle_address;
                            barycentric_u  <= intersector_u;
                            barycentric_v  <= intersector_v;
                            if (mode_any_hit) begin
                                distance <= intersector_distance;
                                state    <= FINISH;
                            end else
                                closest <= intersector_distance;
                        end
                    end
                end

                // ---- closest-hit: test both children, push the far one first ----
                AFTER_LEFT_BOX: begin
                    left_hit   <= box_hit;
                    left_entry <= box_entry;
                    read_node(current_right, AFTER_RIGHT_BOX);
                end

                AFTER_RIGHT_BOX: begin
                    second_push_valid <= 1'b0;
                    state             <= POP;
                    if (left_hit && box_hit) begin
                        if (!float_less_than(box_entry, left_entry)) begin   // left <= right
                            push(current_right, box_entry);
                            second_push_node     <= current_left;
                            second_push_distance <= left_entry;
                        end else begin
                            push(current_left, left_entry);
                            second_push_node     <= current_right;
                            second_push_distance <= box_entry;
                        end
                        second_push_valid <= 1'b1;
                        state             <= PUSH_SECOND;
                    end else if (left_hit)
                        push(current_left, left_entry);
                    else if (box_hit)
                        push(current_right, box_entry);
                end

                PUSH_SECOND: begin
                    if (second_push_valid)
                        push(second_push_node, second_push_distance);
                    second_push_valid <= 1'b0;
                    state             <= POP;
                end

                FINISH: begin
                    hit  <= found;
                    if (found && !mode_any_hit)
                        distance <= closest;
                    done  <= 1'b1;
                    state <= IDLE;
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
