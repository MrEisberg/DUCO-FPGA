// Ultra-compact 3-Stage Pre-Add SHA-1 Core with Shared Linear Message Schedule
// - Zero per-core message schedule FFs: W_g[t] = w_shared ^ delta_g(u_in)
// - 3-stage pre-addition (kw_p2 -> ekw_p1 -> fekw_p0 -> a): every stage is at most
//   1 LUT level + 1 single 32-bit carry chain for high Fmax
// - Streaming 32-bit comparator on `a` across rounds 76..80 (eliminates `d`, `e_final`,
//   and 160-bit per-core comparators)

module sha1_core #(
    parameter [3:0] DIGIT = 4'd0
) (
    input  wire        clk,
    input  wire        load_a,
    input  wire [31:0] mid_a_in,
    input  wire [1:0]  round_sel,   // round_sel for (t + 1)
    input  wire [31:0] w_shared,    // W_grp[t + 3]
    input  wire [31:0] u_in,        // Impulse U0[t + 3] for ones digit
    input  wire [31:0] k_p3,        // K[t + 3]
    input  wire        cmp_first,   // 1 at core round 76 (check H4)
    input  wire        cmp_next,    // 1 at core rounds 77..80 (check H3..H0)
    input  wire [31:0] target_word, // Expected word for current cmp cycle
    output reg         match
);

    reg [31:0] a, b, c;
    reg [31:0] kw_p2, ekw_p1, fekw_p0;

    // Linear message schedule offset for constant ones digit DIGIT (0..9)
    // Popcount(DIGIT) <= 3, so w_g always fits in a single LUT4 level (0 LUTs for DIGIT==0)
    wire [31:0] u_rot0 = u_in;
    wire [31:0] u_rot1 = {u_in[30:0], u_in[31]};
    wire [31:0] u_rot2 = {u_in[29:0], u_in[31:30]};
    wire [31:0] u_rot3 = {u_in[28:0], u_in[31:29]};

    wire [31:0] w_g = w_shared
                    ^ (DIGIT[0] ? u_rot0 : 32'd0)
                    ^ (DIGIT[1] ? u_rot1 : 32'd0)
                    ^ (DIGIT[2] ? u_rot2 : 32'd0)
                    ^ (DIGIT[3] ? u_rot3 : 32'd0);

    // Next-round f(B_{t+1}, C_{t+1}, D_{t+1}) = f(a, ROTL30(b), c)
    // Factored into two LUT4s + 1 hard MUX2_LUT5 per bit
    wire [31:0] b_rot30 = {b[1:0], b[31:2]};
    wire [31:0] f_ch    = (a & b_rot30) | ((~a) & c);
    wire [31:0] f_par   = a ^ b_rot30 ^ c;
    wire [31:0] f_maj   = (a & b_rot30) | (a & c) | (b_rot30 & c);

    wire [31:0] f_lo    = round_sel[0] ? f_par : f_ch;
    wire [31:0] f_hi    = round_sel[0] ? f_par : f_maj;
    wire [31:0] f_val   = round_sel[1] ? f_hi  : f_lo;

    wire [31:0] a_rot5  = {a[26:0], a[31:27]};
    wire [31:0] a_next  = a_rot5 + fekw_p0;
    wire        word_eq = (a == target_word);

    always @(posedge clk) begin
        a       <= load_a ? mid_a_in : a_next;
        b       <= a;
        c       <= b_rot30;
        kw_p2   <= w_g + k_p3;
        ekw_p1  <= c + kw_p2;
        fekw_p0 <= f_val + ekw_p1;

        if (cmp_first)
            match <= word_eq;
        else if (cmp_next)
            match <= match & word_eq;
    end

endmodule
