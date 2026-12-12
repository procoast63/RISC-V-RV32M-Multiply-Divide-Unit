// =============================================================================
// rv32m_mdu.v -- RISC-V RV32M multiply / divide unit
//
// Executes all 8 RV32M instructions (op = funct3):
//   0 MUL  1 MULH  2 MULHSU  3 MULHU  4 DIV  5 DIVU  6 REM  7 REMU
//
// Interface: valid/ready on both sides. One operation in flight at a time.
//   - An operation is accepted on a clock edge where in_valid && in_ready.
//   - The result is held on `result` while out_valid is high, until the
//     consumer takes it (out_valid && out_ready). Then the unit is free again.
//
// Datapath choices
//   MULTIPLY  Radix-4 Booth, iterative: 2 multiplier bits per cycle.
//             Both operands are extended to 33 bits (sign or zero, per op), so
//             ONE signed datapath serves MUL/MULH/MULHSU/MULHU.
//             The multiplier is sign-extended to 34 bits -> 17 Booth digits.
//   DIVIDE    Non-restoring division on magnitudes |a| / |b|.
//             Early termination: the quotient has at most
//                n = clz(|b|) - clz(|a|) + 1   bits,
//             so the unit pre-shifts the dividend and runs only n iterations
//             instead of 32. If |b| > |a| the quotient is 0 with no iterations.
//   FAST PATHS (result 1 cycle after accept, no iterations)
//             - divide by zero   (spec: quotient = -1, remainder = dividend)
//             - signed overflow  (-2^31 / -1: quotient = -2^31, remainder = 0)
//             - DIV<->REM fusion: if the previous division had the same
//               operands and signedness, both quotient and remainder were kept,
//               so the "other half" is returned immediately.
// =============================================================================
module rv32m_mdu (
    input  wire        clk,
    input  wire        rst_n,       // active-low synchronous reset

    input  wire        in_valid,
    output wire        in_ready,
    input  wire [2:0]  op,
    input  wire [31:0] rs1,
    input  wire [31:0] rs2,

    output wire        out_valid,
    input  wire        out_ready,
    output reg  [31:0] result
);

    // ---------------------------------------------------------------- states
    localparam S_IDLE  = 3'd0,
               S_MUL   = 3'd1,   // 17 Booth iterations
               S_MFIN  = 3'd2,   // select low / high product word
               S_DPREP = 3'd3,   // magnitudes, leading-zero count, pre-shift
               S_DIV   = 3'd4,   // n non-restoring iterations
               S_DFIN  = 3'd5,   // remainder correction + sign fix
               S_DONE  = 3'd6;   // hold result until out_ready

    reg [2:0] state;

    assign in_ready  = (state == S_IDLE);
    assign out_valid = (state == S_DONE);

    wire accept = in_valid && in_ready;

    // latched operation
    reg [2:0]  op_r;
    reg [31:0] a_r, b_r;

    // ------------------------------------------------------- op decoding
    wire is_div_in   = op[2];
    wire signed_div  = (op == 3'd4) || (op == 3'd6);            // DIV, REM
    wire a_sgn_mul   = (op == 3'd0) || (op == 3'd1) || (op == 3'd2);
    wire b_sgn_mul   = (op == 3'd0) || (op == 3'd1);

    // =====================================================================
    // Radix-4 Booth multiplier
    // =====================================================================
    reg  signed [35:0] mcand;     // multiplicand, 33-bit value sign-extended to 36
    reg  signed [35:0] acc;       // running partial product (upper part)
    reg         [33:0] mplier;    // multiplier, shifted right 2 bits per cycle
    reg                qm1;       // the bit shifted out last (Booth "q-1")
    reg         [4:0]  mcount;

    // Booth digit from {q1, q0, q-1}
    reg signed [35:0] booth_add;
    always @(*) begin
        case ({mplier[1:0], qm1})
            3'b001, 3'b010: booth_add =  mcand;
            3'b011:         booth_add =  mcand <<< 1;
            3'b100:         booth_add = -(mcand <<< 1);
            3'b101, 3'b110: booth_add = -mcand;
            default:        booth_add =  36'sd0;      // 000, 111
        endcase
    end
    wire signed [35:0] acc_sum = acc + booth_add;
    // full 64-bit product once all digits are done: {acc[29:0], mplier}
    wire [63:0] product = {acc[29:0], mplier};

    // =====================================================================
    // Non-restoring divider
    // =====================================================================
    reg         signed_r;          // DIV/REM (signed) vs DIVU/REMU
    // magnitudes of the latched operands (used in S_DPREP)
    wire        sa = signed_r && a_r[31];
    wire        sb = signed_r && b_r[31];
    wire [31:0] ua = sa ? (~a_r + 32'd1) : a_r;
    wire [31:0] ub = sb ? (~b_r + 32'd1) : b_r;

    // count leading zeros (priority encoder)
    function [5:0] clz32;
        input [31:0] x;
        integer i;
        reg found;
        begin
            clz32 = 6'd32;
            found = 1'b0;
            for (i = 31; i >= 0; i = i - 1)
                if (!found && x[i]) begin
                    clz32 = 6'd31 - i[5:0];
                    found = 1'b1;
                end
        end
    endfunction

    wire [5:0] clz_a = clz32(ua);
    wire [5:0] clz_b = clz32(ub);
    wire [5:0] n_iter = clz_b - clz_a + 6'd1;      // valid when ub <= ua, 1..32

    reg  signed [33:0] rem;        // partial remainder, may go negative
    reg         [31:0] quo;        // quotient bits shift in at the LSB
    reg         [31:0] divisor;    // |b|
    reg         [5:0]  dcount;
    reg                q_neg, r_neg;

    wire signed [33:0] rem_shift = {rem[32:0], quo[31]};          // 2R + next bit
    wire signed [33:0] rem_next  = rem[33] ? (rem_shift + {2'b00, divisor})
                                           : (rem_shift - {2'b00, divisor});
    // final correction (non-restoring may end with a negative remainder)
    wire        [33:0] rem_fix   = rem[33] ? (rem + {2'b00, divisor}) : rem;
    wire        [31:0] q_final   = q_neg ? (~quo + 32'd1) : quo;
    wire        [31:0] r_final   = r_neg ? (~rem_fix[31:0] + 32'd1) : rem_fix[31:0];

    // ---------------------------------------- fusion registers (DIV <-> REM)
    reg        fz_valid, fz_signed;
    reg [31:0] fz_a, fz_b, fz_q, fz_r;

    // fast-path detection at accept time
    wire div_by_zero = is_div_in && (rs2 == 32'd0);
    wire div_ovf     = is_div_in && signed_div &&
                       (rs1 == 32'h8000_0000) && (rs2 == 32'hFFFF_FFFF);
    wire fuse_hit    = is_div_in && fz_valid && (fz_signed == signed_div) &&
                       (fz_a == rs1) && (fz_b == rs2);
    wire want_rem_in = op[1];        // REM / REMU

    // =====================================================================
    // Control
    // =====================================================================
    always @(posedge clk) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            result   <= 32'd0;
            fz_valid <= 1'b0;
            fz_signed<= 1'b0;
            fz_a <= 32'd0; fz_b <= 32'd0; fz_q <= 32'd0; fz_r <= 32'd0;
            op_r <= 3'd0; a_r <= 32'd0; b_r <= 32'd0; signed_r <= 1'b0;
            mcand <= 36'sd0; acc <= 36'sd0; mplier <= 34'd0; qm1 <= 1'b0; mcount <= 5'd0;
            rem <= 34'sd0; quo <= 32'd0; divisor <= 32'd0; dcount <= 6'd0;
            q_neg <= 1'b0; r_neg <= 1'b0;
        end else begin
            case (state)
            // -----------------------------------------------------------
            S_IDLE: if (accept) begin
                op_r     <= op;
                a_r      <= rs1;
                b_r      <= rs2;
                signed_r <= signed_div;
                if (!is_div_in) begin
                    // load the Booth multiplier
                    mcand  <= a_sgn_mul ? {{4{rs1[31]}}, rs1} : {4'b0000, rs1};
                    mplier <= b_sgn_mul ? {{2{rs2[31]}}, rs2} : {2'b00, rs2};
                    acc    <= 36'sd0;
                    qm1    <= 1'b0;
                    mcount <= 5'd17;
                    state  <= S_MUL;
                end else if (div_by_zero) begin
                    result <= want_rem_in ? rs1 : 32'hFFFF_FFFF;
                    state  <= S_DONE;
                end else if (div_ovf) begin
                    result <= want_rem_in ? 32'd0 : 32'h8000_0000;
                    state  <= S_DONE;
                end else if (fuse_hit) begin
                    result <= want_rem_in ? fz_r : fz_q;
                    state  <= S_DONE;
                end else begin
                    state  <= S_DPREP;
                end
            end
            // -----------------------------------------------------------
            S_MUL: begin
                // arithmetic shift right by 2 of {acc_sum, mplier, qm1}
                acc    <= acc_sum >>> 2;
                mplier <= {acc_sum[1:0], mplier[33:2]};
                qm1    <= mplier[1];
                mcount <= mcount - 5'd1;
                if (mcount == 5'd1) state <= S_MFIN;
            end
            S_MFIN: begin
                result <= (op_r == 3'd0) ? product[31:0] : product[63:32];
                state  <= S_DONE;
            end
            // -----------------------------------------------------------
            S_DPREP: begin
                divisor <= ub;
                q_neg   <= sa ^ sb;
                r_neg   <= sa;
                if (ub > ua) begin
                    // quotient 0, remainder |a|: no iterations needed
                    quo    <= 32'd0;
                    rem    <= {2'b00, ua};
                    state  <= S_DFIN;
                end else begin
                    // skip the 32-n iterations that would only shift in zeros
                    rem    <= {2'b00, ua} >> n_iter;
                    quo    <= ua << (6'd32 - n_iter);
                    dcount <= n_iter;
                    state  <= S_DIV;
                end
            end
            S_DIV: begin
                rem    <= rem_next;
                quo    <= {quo[30:0], ~rem_next[33]};
                dcount <= dcount - 6'd1;
                if (dcount == 6'd1) state <= S_DFIN;
            end
            S_DFIN: begin
                result    <= op_r[1] ? r_final : q_final;
                fz_valid  <= 1'b1;
                fz_signed <= signed_r;
                fz_a      <= a_r;
                fz_b      <= b_r;
                fz_q      <= q_final;
                fz_r      <= r_final;
                state     <= S_DONE;
            end
            // -----------------------------------------------------------
            S_DONE: if (out_ready) state <= S_IDLE;
            default: state <= S_IDLE;
            endcase
        end
    end

endmodule
