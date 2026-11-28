module closest_hit_q16(
    input  wire                  candidate_hit,
    input  wire signed [31:0]    candidate_t,
    input  wire signed [31:0]    candidate_u,
    input  wire signed [31:0]    candidate_v,
    input  wire signed [31:0]    candidate_triangle,
    input  wire signed [31:0]    best_t_in,
    input  wire signed [31:0]    best_u_in,
    input  wire signed [31:0]    best_v_in,
    input  wire signed [31:0]    best_triangle_in,
    output reg                   updated,
    output reg signed [31:0]     best_t_out,
    output reg signed [31:0]     best_u_out,
    output reg signed [31:0]     best_v_out,
    output reg signed [31:0]     best_triangle_out
);
    always @* begin
        updated = 1'b0;
        best_t_out = best_t_in;
        best_u_out = best_u_in;
        best_v_out = best_v_in;
        best_triangle_out = best_triangle_in;

        if (candidate_hit && candidate_t > 0 && candidate_t < best_t_in) begin
            updated = 1'b1;
            best_t_out = candidate_t;
            best_u_out = candidate_u;
            best_v_out = candidate_v;
            best_triangle_out = candidate_triangle;
        end
    end
endmodule
