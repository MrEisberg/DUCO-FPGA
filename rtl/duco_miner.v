// DUCO-S1 25-Core (5x5) High-Throughput Pipelined Shared-Schedule Miner
// Organizes 25 lockstep SHA-1 cores as a 5x5 grid over even digits {0,2,4,6,8} x {0,2,4,6,8},
// sweeping 4 exact parity phases (d1_odd, d0_odd) in {00,01,10,11} to cover every 100-nonce
// block with 100% core utilization and zero Kolka multi-miner penalty.
//
// Architectural highlights:
// - Precomputes SHA-1 rounds 0..9 midstate (A6..A10) once per job
// - Exploits GF(2) linearity of SHA-1 message schedule: single shared W shift-register +
//   single 1-port BSRAM Impulse ROM eliminates all per-core message schedule FFs
// - Even-digit offsets {0,2,4,6,8} have popcount <= 2 (at most 1 LUT3 per bit per core!)
// - Background W_next[10..25] pre-expansion overlaps with active batch execution
// - Per-group (5-core) registered broadcast slices keep local fanout ultra-low for 100+ MHz Fmax
// - Streaming 32-bit H4..H0 match verification with pipelined round-76 early abort (74 cycles/batch)

module duco_miner (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire [319:0] base_hash,
    input  wire [159:0] target_hash,
    input  wire [31:0]  max_nonce,
    output reg          busy,
    output reg          done,
    output reg          found,
    output reg  [31:0]  found_nonce
);

    localparam integer NUM_GROUPS = 5;
    localparam integer CORES_PER_GRP = 5;
    localparam integer NUM_CORES  = NUM_GROUPS * CORES_PER_GRP; // 25 cores

    localparam [31:0] H0_INIT = 32'h67452301;
    localparam [31:0] H1_INIT = 32'hEFCDAB89;
    localparam [31:0] H2_INIT = 32'h98BADCFE;
    localparam [31:0] H3_INIT = 32'h10325476;
    localparam [31:0] H4_INIT = 32'hC3D2E1F0;

    localparam [31:0] K0 = 32'h5A827999;
    localparam [31:0] K1 = 32'h6ED9EBA1;
    localparam [31:0] K2 = 32'h8F1BBCDC;
    localparam [31:0] K3 = 32'hCA62C1D6;

    localparam [1:0] ST_IDLE     = 2'd0;
    localparam [1:0] ST_MIDSTATE = 2'd1;
    localparam [1:0] ST_RUN      = 2'd2;

    // Decimal batching phases
    localparam [1:0] PH_1D_E = 2'd0; // 0,2,4,6,8 (1 digit, grp 0 only)
    localparam [1:0] PH_1D_O = 2'd1; // 1,3,5,7,9 (1 digit, grp 0 only)
    localparam [1:0] PH_2D   = 2'd2; // 10..99    (2 digits, 4 sub-steps)
    localparam [1:0] PH_NORM = 2'd3; // >=100     (3..10 digits, 4 sub-steps, all 25 cores)

    function automatic [31:0] rotl32(input [31:0] x, input [4:0] n);
        begin
            rotl32 = (x << n) | (x >> (32 - n));
        end
    endfunction

    function automatic [31:0] byte_rotl(input [31:0] x, input [1:0] lane);
        begin
            case (lane)
                2'd0: byte_rotl = x;
                2'd1: byte_rotl = {x[23:0], x[31:24]};
                2'd2: byte_rotl = {x[15:0], x[31:16]};
                2'd3: byte_rotl = {x[7:0],  x[31:8]};
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // Top-level FSM & Midstate registers
    // -------------------------------------------------------------------------
    reg [1:0]   state;
    reg [6:0]   cyc;
    reg [31:0]  nonce_base;
    reg [31:0]  adj_h0, adj_h1, adj_h2_r2, adj_h3_r2, adj_h4_r2;

    // Midstate precomputation engine (rounds 0..9, 4 cycles/round -> 1 shared adder)
    reg [3:0]   m_round;
    reg [1:0]   m_sub;
    reg [31:0]  m_a, m_b, m_c, m_d, m_e, m_acc, base_word_r;
    reg [31:0]  mid_a6, mid_a7, mid_a8, mid_a9, mid_a10;

    // Active batch state
    reg [1:0]   phase;
    reg [1:0]   sub_step; // {d1_odd, d0_odd}
    reg [3:0]   prefix_digits [0:7]; // 8 BCD digits above tens & ones (up to 10-digit nonces)
    reg [3:0]   prefix_len;          // 0..8

    wire cur_d1_odd = sub_step[1];
    wire cur_d0_odd = (phase == PH_1D_O) ? 1'b1 :
                      (phase == PH_1D_E) ? 1'b0 : sub_step[0];

    // Current ones-digit byte position (0..11 within W[10..12])
    wire [3:0] cur_pos0  = (phase == PH_1D_E || phase == PH_1D_O) ? 4'd0 :
                           (phase == PH_2D)                       ? 4'd1 :
                                                                    (prefix_len + 4'd1);
    wire [1:0] cur_widx0 = cur_pos0[3:2];
    wire [1:0] cur_lane0 = 2'd3 - cur_pos0[1:0];
    wire [1:0] cur_lane1 = cur_lane0 + 2'd1;
    wire       cur_cross = (cur_pos0[1:0] == 2'd0);

    // -------------------------------------------------------------------------
    // Pipelined Next-Batch Precomputation (3-stage plain DFF pipeline)
    // -------------------------------------------------------------------------
    integer d_inc;
    reg       carry;
    reg [3:0] inc_prefix_comb [0:7];
    reg [3:0] inc_prefix_len_comb;
    reg [3:0] inc_prefix_r [0:7];
    reg [3:0] inc_prefix_len_r;

    always @(*) begin
        carry = 1'b0;
        if (prefix_len == 4'd0) begin
            inc_prefix_comb[0] = 4'd1;
            for (d_inc = 1; d_inc < 8; d_inc = d_inc + 1) inc_prefix_comb[d_inc] = 4'd0;
            inc_prefix_len_comb = 4'd1;
        end else begin
            carry = 1'b1;
            for (d_inc = 0; d_inc < 8; d_inc = d_inc + 1) begin
                if (carry) begin
                    if (prefix_digits[d_inc] == 4'd9) begin
                        inc_prefix_comb[d_inc] = 4'd0;
                        carry = 1'b1;
                    end else begin
                        inc_prefix_comb[d_inc] = prefix_digits[d_inc] + 4'd1;
                        carry = 1'b0;
                    end
                end else begin
                    inc_prefix_comb[d_inc] = prefix_digits[d_inc];
                end
            end
            inc_prefix_len_comb = prefix_len;
            if (prefix_len < 4'd8 && inc_prefix_comb[prefix_len[2:0]] != 4'd0) begin
                inc_prefix_len_comb = prefix_len + 4'd1;
            end
        end
    end

    integer d_nxt;
    reg [1:0]  next_phase_c;
    reg [1:0]  next_sub_c;
    reg [3:0]  next_prefix_c [0:7];
    reg [3:0]  next_prefix_len_c;
    reg [31:0] next_nonce_base_c;
    reg [32:0] next_low_untested_c;

    always @(*) begin
        next_phase_c        = phase;
        next_sub_c          = sub_step;
        next_prefix_len_c   = prefix_len;
        next_nonce_base_c   = nonce_base;
        next_low_untested_c = 33'd1;
        for (d_nxt = 0; d_nxt < 8; d_nxt = d_nxt + 1)
            next_prefix_c[d_nxt] = prefix_digits[d_nxt];

        case (phase)
            PH_1D_E: begin
                next_phase_c        = PH_1D_O;
                next_sub_c          = 2'd0;
                next_nonce_base_c   = 32'd0;
                next_low_untested_c = 33'd1;
            end
            PH_1D_O: begin
                next_phase_c        = PH_2D;
                next_sub_c          = 2'd0;
                next_nonce_base_c   = 32'd0;
                next_low_untested_c = 33'd10;
            end
            PH_2D: begin
                case (sub_step)
                    2'd0: begin
                        next_sub_c          = 2'd1;
                        next_low_untested_c = 33'd10;
                    end
                    2'd1: begin
                        next_sub_c          = 2'd2;
                        next_low_untested_c = 33'd10;
                    end
                    2'd2: begin
                        next_sub_c          = 2'd3;
                        next_low_untested_c = 33'd11;
                    end
                    default: begin
                        next_phase_c      = PH_NORM;
                        next_sub_c        = 2'd0;
                        next_nonce_base_c = 32'd100;
                        next_prefix_len_c = 4'd1;
                        next_prefix_c[0]  = 4'd1;
                        for (d_nxt = 1; d_nxt < 8; d_nxt = d_nxt + 1)
                            next_prefix_c[d_nxt] = 4'd0;
                        next_low_untested_c = 33'd100;
                    end
                endcase
            end
            default: begin // PH_NORM (>= 100)
                case (sub_step)
                    2'd0: begin
                        next_sub_c          = 2'd1;
                        next_low_untested_c = {1'b0, nonce_base} + 33'd1;
                    end
                    2'd1: begin
                        next_sub_c          = 2'd2;
                        next_low_untested_c = {1'b0, nonce_base} + 33'd10;
                    end
                    2'd2: begin
                        next_sub_c          = 2'd3;
                        next_low_untested_c = {1'b0, nonce_base} + 33'd11;
                    end
                    default: begin
                        next_sub_c        = 2'd0;
                        next_nonce_base_c = nonce_base + 32'd100;
                        next_prefix_len_c = inc_prefix_len_r;
                        for (d_nxt = 0; d_nxt < 8; d_nxt = d_nxt + 1)
                            next_prefix_c[d_nxt] = inc_prefix_r[d_nxt];
                        next_low_untested_c = {1'b0, nonce_base} + 33'd100;
                    end
                endcase
            end
        endcase
    end

    reg [1:0]  next_phase_r;
    reg [1:0]  next_sub_r;
    reg [3:0]  next_prefix_r [0:7];
    reg [3:0]  next_prefix_len_r;
    reg [31:0] next_nonce_base_r;
    reg [32:0] next_low_untested_r;
    reg        batch_is_last_r;
    reg [1:0]  next_widx0_r;

    wire [3:0] next_pos0_c = (next_phase_r == PH_1D_E || next_phase_r == PH_1D_O) ? 4'd0 :
                             (next_phase_r == PH_2D)                               ? 4'd1 :
                                                                                     (next_prefix_len_r + 4'd1);
    wire _unused_pos0 = &{1'b0, next_pos0_c[1:0]};

    wire [7:0] pd0 = {4'h3, next_prefix_r[0]};
    wire [7:0] pd1 = {4'h3, next_prefix_r[1]};
    wire [7:0] pd2 = {4'h3, next_prefix_r[2]};
    wire [7:0] pd3 = {4'h3, next_prefix_r[3]};
    wire [7:0] pd4 = {4'h3, next_prefix_r[4]};
    wire [7:0] pd5 = {4'h3, next_prefix_r[5]};
    wire [7:0] pd6 = {4'h3, next_prefix_r[6]};
    wire [7:0] pd7 = {4'h3, next_prefix_r[7]};
    wire [7:0] nd1 = {7'h18, next_sub_r[1]}; // '0' or '1'
    wire [7:0] nd0 = {7'h18, next_sub_r[0]}; // '0' or '1'

    reg [95:0] prep_w_flat_c;
    reg [15:0] prep_bit_len_c;

    always @(*) begin
        case (next_phase_r)
            PH_1D_E: begin
                prep_w_flat_c  = {8'h30, 8'h80, 80'd0};
                prep_bit_len_c = 16'd328;
            end
            PH_1D_O: begin
                prep_w_flat_c  = {8'h31, 8'h80, 80'd0};
                prep_bit_len_c = 16'd328;
            end
            PH_2D: begin
                prep_w_flat_c  = {nd1, nd0, 8'h80, 72'd0};
                prep_bit_len_c = 16'd336;
            end
            default: begin // PH_NORM
                case (next_prefix_len_r)
                    4'd1:    prep_w_flat_c = {pd0, nd1, nd0, 8'h80, 64'd0};
                    4'd2:    prep_w_flat_c = {pd1, pd0, nd1, nd0, 8'h80, 56'd0};
                    4'd3:    prep_w_flat_c = {pd2, pd1, pd0, nd1, nd0, 8'h80, 48'd0};
                    4'd4:    prep_w_flat_c = {pd3, pd2, pd1, pd0, nd1, nd0, 8'h80, 40'd0};
                    4'd5:    prep_w_flat_c = {pd4, pd3, pd2, pd1, pd0, nd1, nd0, 8'h80, 32'd0};
                    4'd6:    prep_w_flat_c = {pd5, pd4, pd3, pd2, pd1, pd0, nd1, nd0, 8'h80, 24'd0};
                    4'd7:    prep_w_flat_c = {pd6, pd5, pd4, pd3, pd2, pd1, pd0, nd1, nd0, 8'h80, 16'd0};
                    default: prep_w_flat_c = {pd7, pd6, pd5, pd4, pd3, pd2, pd1, pd0, nd1, nd0, 8'h80, 8'd0};
                endcase
                prep_bit_len_c = (16'd42 + {12'd0, next_prefix_len_r}) << 3;
            end
        endcase
    end

    reg [31:0] prep_w10_r, prep_w11_r, prep_w12_r;
    reg [15:0] prep_bit_len_r;

    // -------------------------------------------------------------------------
    // Shared Message Schedule Shift Registers
    // -------------------------------------------------------------------------
    reg [31:0] w_prep [0:15];
    reg [31:0] w_sh   [0:15];
    reg [3:0]  prep_cnt;
    reg        w_sh_load_r;
    reg        w_sh_shift_r;

    wire [31:0] w_prep_exp = rotl32(w_prep[13] ^ w_prep[8] ^ w_prep[2] ^ w_prep[0], 5'd1);
    wire [31:0] w_sh_exp   = rotl32(w_sh[13]   ^ w_sh[8]   ^ w_sh[2]   ^ w_sh[0],   5'd1);

    // -------------------------------------------------------------------------
    // Single-port Synchronous Impulse ROM (maps to 1 BSRAM)
    // -------------------------------------------------------------------------
    reg [22:0] imp_next;
    reg [22:0] imp_curr;

    function automatic [22:0] imp_rom_lookup(input [6:0] addr);
        begin
            case (addr)
                7'd10: imp_rom_lookup = 23'h000001;
                7'd18: imp_rom_lookup = 23'h000002;
                7'd21: imp_rom_lookup = 23'h000004;
                7'd24: imp_rom_lookup = 23'h00000A;
                7'd26: imp_rom_lookup = 23'h000006;
                7'd27: imp_rom_lookup = 23'h000014;
                7'd29: imp_rom_lookup = 23'h000004;
                7'd30: imp_rom_lookup = 23'h000028;
                7'd32: imp_rom_lookup = 23'h000018;
                7'd33: imp_rom_lookup = 23'h000050;
                7'd34: imp_rom_lookup = 23'h000008;
                7'd35: imp_rom_lookup = 23'h000010;
                7'd36: imp_rom_lookup = 23'h0000A0;
                7'd37: imp_rom_lookup = 23'h000010;
                7'd38: imp_rom_lookup = 23'h000064;
                7'd39: imp_rom_lookup = 23'h000140;
                7'd40: imp_rom_lookup = 23'h000008;
                7'd41: imp_rom_lookup = 23'h000040;
                7'd42: imp_rom_lookup = 23'h00029C;
                7'd43: imp_rom_lookup = 23'h000010;
                7'd44: imp_rom_lookup = 23'h000190;
                7'd45: imp_rom_lookup = 23'h000510;
                7'd46: imp_rom_lookup = 23'h000088;
                7'd47: imp_rom_lookup = 23'h000100;
                7'd48: imp_rom_lookup = 23'h000A10;
                7'd49: imp_rom_lookup = 23'h000110;
                7'd50: imp_rom_lookup = 23'h000668;
                7'd51: imp_rom_lookup = 23'h001400;
                7'd52: imp_rom_lookup = 23'h000088;
                7'd53: imp_rom_lookup = 23'h000450;
                7'd54: imp_rom_lookup = 23'h0029C8;
                7'd55: imp_rom_lookup = 23'h000110;
                7'd56: imp_rom_lookup = 23'h0019A8;
                7'd57: imp_rom_lookup = 23'h005110;
                7'd58: imp_rom_lookup = 23'h0008E8;
                7'd59: imp_rom_lookup = 23'h001150;
                7'd60: imp_rom_lookup = 23'h00A100;
                7'd61: imp_rom_lookup = 23'h001150;
                7'd62: imp_rom_lookup = 23'h006400;
                7'd63: imp_rom_lookup = 23'h014000;
                7'd64: imp_rom_lookup = 23'h000900;
                7'd65: imp_rom_lookup = 23'h004000;
                7'd66: imp_rom_lookup = 23'h029C10;
                7'd67: imp_rom_lookup = 23'h001000;
                7'd68: imp_rom_lookup = 23'h019080;
                7'd69: imp_rom_lookup = 23'h051000;
                7'd70: imp_rom_lookup = 23'h0088C0;
                7'd71: imp_rom_lookup = 23'h010100;
                7'd72: imp_rom_lookup = 23'h0A1080;
                7'd73: imp_rom_lookup = 23'h011100;
                7'd74: imp_rom_lookup = 23'h0669F0;
                7'd75: imp_rom_lookup = 23'h140100;
                7'd76: imp_rom_lookup = 23'h008900;
                7'd77: imp_rom_lookup = 23'h045140;
                7'd78: imp_rom_lookup = 23'h29C980;
                7'd79: imp_rom_lookup = 23'h011000;
                7'd80: imp_rom_lookup = 23'h19A9A0;
                7'd81: imp_rom_lookup = 23'h511100;
                default: imp_rom_lookup = 23'd0;
            endcase
        end
    endfunction

    wire [31:0] u0_now = byte_rotl({9'd0, imp_curr}, cur_lane0);
    wire [31:0] u1_now = byte_rotl({9'd0, cur_cross ? imp_next : imp_curr}, cur_lane1);
    wire [31:0] u1_r1  = {u1_now[30:0], u1_now[31]};
    wire [31:0] u1_r2  = {u1_now[29:0], u1_now[31:30]};
    wire [31:0] u1_r3  = {u1_now[28:0], u1_now[31:29]};

    // -------------------------------------------------------------------------
    // Active core mask & registered per-group H4 OR reduction
    // -------------------------------------------------------------------------
    wire [NUM_CORES-1:0] core_match;
    wire [NUM_CORES-1:0] active_mask;

    genvar gm, dm;
    generate
        for (gm = 0; gm < NUM_GROUPS; gm = gm + 1) begin : gen_mask
            wire grp_en = (phase == PH_1D_E || phase == PH_1D_O) ? (gm == 0) :
                          (phase == PH_2D && !cur_d1_odd)        ? (gm != 0) : 1'b1;
            for (dm = 0; dm < CORES_PER_GRP; dm = dm + 1) begin : gen_mask_d
                assign active_mask[gm*CORES_PER_GRP + dm] = grp_en;
            end
        end
    endgenerate

    wire [NUM_CORES-1:0] masked_match = core_match & active_mask;
    reg  [NUM_GROUPS-1:0] grp_hit_r;
    wire                  any_h4_hit  = |grp_hit_r;
    wire                  early_abort = (state == ST_RUN) && (cyc == 7'd74) && !any_h4_hit && !batch_is_last_r;

    // -------------------------------------------------------------------------
    // Shared control signals fed into per-group pipeline register slices
    // -------------------------------------------------------------------------
    wire ctrl_load_a = (cyc <= 7'd4) || early_abort;

    reg [31:0] ctrl_mid_a;
    always @(*) begin
        if (early_abort || cyc == 7'd0)
            ctrl_mid_a = mid_a6;
        else if (cyc == 7'd1)
            ctrl_mid_a = mid_a7;
        else if (cyc == 7'd2)
            ctrl_mid_a = mid_a8;
        else if (cyc == 7'd3)
            ctrl_mid_a = mid_a9;
        else
            ctrl_mid_a = mid_a10;
    end

    wire [1:0] ctrl_rsel = (cyc < 7'd14) ? 2'd0 :
                           (cyc < 7'd34) ? 2'd1 :
                           (cyc < 7'd54) ? 2'd2 : 2'd3;

    wire [31:0] ctrl_k_p3 = (cyc < 7'd12) ? K0 :
                            (cyc < 7'd32) ? K1 :
                            (cyc < 7'd52) ? K2 : K3;

    wire ctrl_cmp_first = (state == ST_RUN) && (cyc == 7'd71);
    wire ctrl_cmp_next  = (state == ST_RUN) && (
                            (cyc == 7'd72) ||
                            (cyc == 7'd73) ||
                            (cyc == 7'd74 && any_h4_hit) ||
                            (cyc == 7'd75)
                          );

    reg [31:0] ctrl_target_word;
    always @(*) begin
        case (cyc)
            7'd71:   ctrl_target_word = adj_h4_r2;
            7'd72:   ctrl_target_word = adj_h3_r2;
            7'd73:   ctrl_target_word = adj_h2_r2;
            7'd74:   ctrl_target_word = adj_h1;
            default: ctrl_target_word = adj_h0;
        endcase
    end

    wire [6:0] imp_addr = early_abort ? (7'd10 - {5'd0, next_widx0_r})
                                      : ((cyc + 7'd10) - {5'd0, cur_widx0});

    // -------------------------------------------------------------------------
    // Instantiate 5 groups x 5 cores = 25 lockstep SHA-1 cores
    // Each group slice drives only 5 local cores for ultra-low fanout!
    // -------------------------------------------------------------------------
    genvar grp, dig;
    generate
        for (grp = 0; grp < NUM_GROUPS; grp = grp + 1) begin : gen_grp
            localparam [3:0] GRP_EVEN = (grp * 2); // 0, 2, 4, 6, 8

            wire [31:0] w_grp_comb = w_sh[0]
                                   ^ (GRP_EVEN[1] ? u1_r1 : 32'd0)
                                   ^ (GRP_EVEN[2] ? u1_r2 : 32'd0)
                                   ^ (GRP_EVEN[3] ? u1_r3 : 32'd0);

            (* keep = "true" *) reg        load_a_r;
            (* keep = "true" *) reg [31:0] mid_a_r;
            (* keep = "true" *) reg [1:0]  rsel_r;
            (* keep = "true" *) reg [31:0] w_grp_r;
            (* keep = "true" *) reg [31:0] u0_r;
            (* keep = "true" *) reg [31:0] k_p3_r;
            (* keep = "true" *) reg        cmp_first_r;
            (* keep = "true" *) reg        cmp_next_r;
            (* keep = "true" *) reg [31:0] target_r;

            always @(posedge clk) begin
                grp_hit_r[grp] <= |masked_match[grp*CORES_PER_GRP +: CORES_PER_GRP];
                load_a_r       <= ctrl_load_a;
                mid_a_r        <= ctrl_mid_a;
                rsel_r         <= ctrl_rsel;
                w_grp_r        <= w_grp_comb;
                u0_r           <= u0_now;
                k_p3_r         <= ctrl_k_p3;
                cmp_first_r    <= ctrl_cmp_first;
                cmp_next_r     <= ctrl_cmp_next;
                target_r       <= ctrl_target_word;
            end

            for (dig = 0; dig < CORES_PER_GRP; dig = dig + 1) begin : gen_core
                localparam [3:0] DIG_EVEN = (dig * 2); // 0, 2, 4, 6, 8 (popcount <= 2!)

                sha1_core #(
                    .DIGIT(DIG_EVEN)
                ) u_sha1 (
                    .clk         (clk),
                    .load_a      (load_a_r),
                    .mid_a_in    (mid_a_r),
                    .round_sel   (rsel_r),
                    .w_shared    (w_grp_r),
                    .u_in        (u0_r),
                    .k_p3        (k_p3_r),
                    .cmp_first   (cmp_first_r),
                    .cmp_next    (cmp_next_r),
                    .target_word (target_r),
                    .match       (core_match[grp*CORES_PER_GRP + dig])
                );
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Pipelined 3-cycle CHECK (cyc 77: encode -> cyc 78: add -> cyc 79: compare)
    // -------------------------------------------------------------------------
    reg       any_match_raw;
    reg [2:0] win_grp;
    reg [2:0] win_dig;
    integer   mg, md;

    always @(*) begin
        any_match_raw = 1'b0;
        win_grp       = 3'd0;
        win_dig       = 3'd0;
        for (mg = 0; mg < NUM_GROUPS; mg = mg + 1) begin
            for (md = 0; md < CORES_PER_GRP; md = md + 1) begin
                if (!any_match_raw && masked_match[mg*CORES_PER_GRP + md]) begin
                    any_match_raw = 1'b1;
                    win_grp       = mg[2:0];
                    win_dig       = md[2:0];
                end
            end
        end
    end

    wire [3:0] win_d1 = (phase == PH_1D_E || phase == PH_1D_O) ? 4'd0 : {win_grp, cur_d1_odd};
    wire [3:0] win_d0 = {win_dig, cur_d0_odd};
    wire [6:0] win_offset_c = {win_d1, 3'b000} + {2'b00, win_d1, 1'b0} + {3'd0, win_d0};

    reg        win_raw_r;
    reg [6:0]  win_offset_r;
    reg [32:0] win_nonce_r;

    // Base hash word selector for ST_MIDSTATE (rounds 0..9)
    reg [31:0] base_word_sel;
    always @(*) begin
        case (m_round)
            4'd0:    base_word_sel = base_hash[319:288];
            4'd1:    base_word_sel = base_hash[287:256];
            4'd2:    base_word_sel = base_hash[255:224];
            4'd3:    base_word_sel = base_hash[223:192];
            4'd4:    base_word_sel = base_hash[191:160];
            4'd5:    base_word_sel = base_hash[159:128];
            4'd6:    base_word_sel = base_hash[127:96];
            4'd7:    base_word_sel = base_hash[95:64];
            4'd8:    base_word_sel = base_hash[63:32];
            default: base_word_sel = base_hash[31:0];
        endcase
    end

    wire [31:0] m_ch   = (m_b & m_c) | ((~m_b) & m_d);
    wire [31:0] m_next = rotl32(m_a, 5'd5) + m_acc;

    // -------------------------------------------------------------------------
    // Reset-free datapath registers (plain DFF / minimal control sets)
    // -------------------------------------------------------------------------
    integer d_dp, i_dp;
    always @(posedge clk) begin
        imp_curr <= imp_next;
        imp_next <= imp_rom_lookup(imp_addr);

        inc_prefix_len_r <= inc_prefix_len_comb;
        for (d_dp = 0; d_dp < 8; d_dp = d_dp + 1)
            inc_prefix_r[d_dp] <= inc_prefix_comb[d_dp];

        next_phase_r        <= next_phase_c;
        next_sub_r          <= next_sub_c;
        next_prefix_len_r   <= next_prefix_len_c;
        next_nonce_base_r   <= next_nonce_base_c;
        next_low_untested_r <= next_low_untested_c;
        for (d_dp = 0; d_dp < 8; d_dp = d_dp + 1)
            next_prefix_r[d_dp] <= next_prefix_c[d_dp];

        prep_w10_r      <= prep_w_flat_c[95:64];
        prep_w11_r      <= prep_w_flat_c[63:32];
        prep_w12_r      <= prep_w_flat_c[31:0];
        prep_bit_len_r  <= prep_bit_len_c;
        next_widx0_r    <= next_pos0_c[3:2];
        batch_is_last_r <= (next_low_untested_r > {1'b0, max_nonce});

        win_raw_r    <= any_match_raw;
        win_offset_r <= win_offset_c;
        win_nonce_r  <= {1'b0, nonce_base} + {26'd0, win_offset_r};

        if (state == ST_IDLE && start) begin
            for (i_dp = 0; i_dp < 10; i_dp = i_dp + 1)
                w_prep[i_dp] <= base_hash[319 - i_dp*32 -: 32];
            w_prep[10] <= 32'h30800000;
            w_prep[11] <= 32'd0;
            w_prep[12] <= 32'd0;
            w_prep[13] <= 32'd0;
            w_prep[14] <= 32'd0;
            w_prep[15] <= 32'd328;
        end else if (state == ST_RUN && cyc == 7'd10) begin
            for (i_dp = 0; i_dp < 10; i_dp = i_dp + 1)
                w_prep[i_dp] <= base_hash[319 - i_dp*32 -: 32];
            w_prep[10] <= prep_w10_r;
            w_prep[11] <= prep_w11_r;
            w_prep[12] <= prep_w12_r;
            w_prep[13] <= 32'd0;
            w_prep[14] <= 32'd0;
            w_prep[15] <= {16'd0, prep_bit_len_r};
        end else if (prep_cnt < 4'd10) begin
            for (i_dp = 0; i_dp < 15; i_dp = i_dp + 1) w_prep[i_dp] <= w_prep[i_dp + 1];
            w_prep[15] <= w_prep_exp;
        end

        if (w_sh_load_r) begin
            for (i_dp = 0; i_dp < 16; i_dp = i_dp + 1) w_sh[i_dp] <= w_prep[i_dp];
        end else if (w_sh_shift_r) begin
            for (i_dp = 0; i_dp < 15; i_dp = i_dp + 1) w_sh[i_dp] <= w_sh[i_dp + 1];
            w_sh[15] <= w_sh_exp;
        end

        if (state == ST_IDLE && start) begin
            adj_h0    <= target_hash[159:128] - H0_INIT;
            adj_h1    <= target_hash[127:96]  - H1_INIT;
            adj_h2_r2 <= rotl32(target_hash[95:64] - H2_INIT, 5'd2);
            adj_h3_r2 <= rotl32(target_hash[63:32] - H3_INIT, 5'd2);
            adj_h4_r2 <= rotl32(target_hash[31:0]  - H4_INIT, 5'd2);

            m_a <= H0_INIT;
            m_b <= H1_INIT;
            m_c <= H2_INIT;
            m_d <= H3_INIT;
            m_e <= H4_INIT;
        end else if (state == ST_MIDSTATE) begin
            case (m_sub)
                2'd0: begin
                    m_acc       <= m_e + K0;
                    base_word_r <= base_word_sel;
                    if (m_round == 4'd6) mid_a6 <= m_a;
                    if (m_round == 4'd7) mid_a7 <= m_a;
                    if (m_round == 4'd8) mid_a8 <= m_a;
                    if (m_round == 4'd9) mid_a9 <= m_a;
                end
                2'd1: begin
                    m_acc <= m_acc + base_word_r;
                end
                2'd2: begin
                    m_acc <= m_acc + m_ch;
                end
                default: begin
                    m_a <= m_next;
                    m_b <= m_a;
                    m_c <= rotl32(m_b, 5'd30);
                    m_d <= m_c;
                    m_e <= m_d;
                    if (m_round == 4'd9) mid_a10 <= m_next;
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // Main synchronous control FSM
    // -------------------------------------------------------------------------
    integer d_seq;
    always @(posedge clk) begin
        if (!rst_n) begin
            state       <= ST_IDLE;
            busy        <= 1'b0;
            done        <= 1'b0;
            found       <= 1'b0;
            found_nonce <= 32'd0;
            cyc         <= 7'd0;
            nonce_base  <= 32'd0;
            phase       <= PH_1D_E;
            sub_step    <= 2'd0;
            prefix_len  <= 4'd0;
            prep_cnt     <= 4'd10;
            w_sh_load_r  <= 1'b0;
            w_sh_shift_r <= 1'b0;
            m_round      <= 4'd0;
            m_sub        <= 2'd0;
            for (d_seq = 0; d_seq < 8; d_seq = d_seq + 1) prefix_digits[d_seq] <= 4'd0;
        end else begin
            done         <= 1'b0;
            w_sh_load_r  <= (state == ST_RUN) && (cyc == 7'd0 || early_abort);
            w_sh_shift_r <= (state == ST_RUN) && (cyc >= 7'd1 && cyc <= 7'd70);

            if ((state == ST_IDLE && start) || (state == ST_RUN && cyc == 7'd10))
                prep_cnt <= 4'd0;
            else if (prep_cnt < 4'd10)
                prep_cnt <= prep_cnt + 4'd1;

            case (state)
                ST_IDLE: begin
                    if (start) begin
                        busy        <= 1'b1;
                        found       <= 1'b0;
                        found_nonce <= 32'd0;
                        nonce_base  <= 32'd0;
                        phase       <= PH_1D_E;
                        sub_step    <= 2'd0;
                        prefix_len  <= 4'd0;
                        for (d_seq = 0; d_seq < 8; d_seq = d_seq + 1) prefix_digits[d_seq] <= 4'd0;
                        m_round     <= 4'd0;
                        m_sub       <= 2'd0;
                        state       <= ST_MIDSTATE;
                    end
                end

                ST_MIDSTATE: begin
                    if (m_sub == 2'd3) begin
                        m_sub <= 2'd0;
                        if (m_round == 4'd9) begin
                            cyc   <= 7'd0;
                            state <= ST_RUN;
                        end else begin
                            m_round <= m_round + 4'd1;
                        end
                    end else begin
                        m_sub <= m_sub + 2'd1;
                    end
                end

                ST_RUN: begin
                    if (cyc == 7'd74) begin
                        if (!any_h4_hit) begin
                            if (batch_is_last_r) begin
                                found <= 1'b0;
                                busy  <= 1'b0;
                                done  <= 1'b1;
                                state <= ST_IDLE;
                            end else begin
                                phase      <= next_phase_r;
                                sub_step   <= next_sub_r;
                                nonce_base <= next_nonce_base_r;
                                prefix_len <= next_prefix_len_r;
                                for (d_seq = 0; d_seq < 8; d_seq = d_seq + 1)
                                    prefix_digits[d_seq] <= next_prefix_r[d_seq];
                                cyc <= 7'd1;
                            end
                        end else begin
                            cyc <= 7'd75;
                        end
                    end else if (cyc == 7'd79) begin
                        if (win_raw_r && (win_nonce_r <= {1'b0, max_nonce})) begin
                            found       <= 1'b1;
                            found_nonce <= win_nonce_r[31:0];
                            busy        <= 1'b0;
                            done        <= 1'b1;
                            state       <= ST_IDLE;
                        end else if (batch_is_last_r) begin
                            found <= 1'b0;
                            busy  <= 1'b0;
                            done  <= 1'b1;
                            state <= ST_IDLE;
                        end else begin
                            phase      <= next_phase_r;
                            sub_step   <= next_sub_r;
                            nonce_base <= next_nonce_base_r;
                            prefix_len <= next_prefix_len_r;
                            for (d_seq = 0; d_seq < 8; d_seq = d_seq + 1)
                                prefix_digits[d_seq] <= next_prefix_r[d_seq];
                            cyc <= 7'd0;
                        end
                    end else begin
                        cyc <= cyc + 7'd1;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
