// =============================================================================
// tb_rv32m_mdu.sv -- self-checking testbench for rv32m_mdu
//
// Runs on Icarus Verilog 12 (-g2012) and Verilator 5 (--binary --timing).
//
// What it does
//   1. DIRECTED  : every op x every pair of corner operands (0, 1, -1, -2^31,
//                  2^31-1, ...) -> all spec special cases are hit by name.
//   2. FUSION    : back-to-back DIV->REM / REM->DIV with the same operands,
//                  plus mixed-signedness pairs that must NOT fuse.
//   3. RANDOM    : +N=<count> operations, weighted operand mix
//                  (corners / small / log-uniform / full 32-bit).
//   4. GOLDEN    : optional +VEC=<file> written by model/gen_vectors.py
//                  (independent Python spec model) -- checked against BOTH
//                  the file and the in-testbench SystemVerilog model.
//   5. LATENCY   : divide latency on uniform and log-uniform operands.
//
//   Every result is compared by a scoreboard against ref_model(). The
//   valid/ready protocol is stressed with random idle gaps on the input and
//   random back-pressure on out_ready; the result must stay stable while
//   out_valid is high and out_ready is low.
//
//   Plusargs: +N=<random ops> +SEED=<seed> +VEC=<golden file> +READY_PCT=<0-100>
// =============================================================================
`timescale 1ns/1ps

module tb_rv32m_mdu;

    // ------------------------------------------------------------ DUT hookup
    logic        clk = 1'b0;
    logic        rst_n = 1'b0;
    logic        in_valid = 1'b0;
    wire         in_ready;
    logic [2:0]  op = 3'd0;
    logic [31:0] rs1 = 32'd0, rs2 = 32'd0;
    wire         out_valid;
    logic        out_ready = 1'b1;
    wire  [31:0] result;

    always #5 clk = ~clk;

    rv32m_mdu dut (
        .clk(clk), .rst_n(rst_n),
        .in_valid(in_valid), .in_ready(in_ready),
        .op(op), .rs1(rs1), .rs2(rs2),
        .out_valid(out_valid), .out_ready(out_ready), .result(result)
    );

    // ------------------------------------------------------ reference model
    // Written from the RISC-V spec, independent of the RTL algorithms.
    function automatic logic [31:0] ref_model(input logic [2:0] o,
                                              input logic [31:0] a,
                                              input logic [31:0] b);
        logic signed [63:0] as, bs, bu_s, ps;
        logic        [63:0] au, bu, pu;
        as   = {{32{a[31]}}, a};
        bs   = {{32{b[31]}}, b};
        au   = {32'd0, a};
        bu   = {32'd0, b};
        bu_s = {32'd0, b};
        case (o)
            3'd0: begin ps = as * bs;   return ps[31:0];  end   // MUL
            3'd1: begin ps = as * bs;   return ps[63:32]; end   // MULH
            3'd2: begin ps = as * bu_s; return ps[63:32]; end   // MULHSU
            3'd3: begin pu = au * bu;   return pu[63:32]; end   // MULHU
            3'd4: begin                                         // DIV
                if (b == 32'd0) return 32'hFFFF_FFFF;
                ps = as / bs;  return ps[31:0];                 // overflow wraps to -2^31
            end
            3'd5: begin                                         // DIVU
                if (b == 32'd0) return 32'hFFFF_FFFF;
                pu = au / bu;  return pu[31:0];
            end
            3'd6: begin                                         // REM
                if (b == 32'd0) return a;
                ps = as % bs;  return ps[31:0];
            end
            default: begin                                      // REMU
                if (b == 32'd0) return a;
                pu = au % bu;  return pu[31:0];
            end
        endcase
    endfunction

    // ------------------------------------------------------------ settings
    int unsigned n_random  = 200000;
    int unsigned seed      = 1;
    int unsigned ready_pct = 70;     // probability out_ready is high each cycle
    int unsigned gap_max   = 2;      // idle cycles between operations

    // ---------------------------------------------------------- scoreboard
    int unsigned n_checked = 0, n_errors = 0;
    int unsigned n_by_op   [8];
    longint unsigned lat_sum [8];
    int unsigned lat_min [8], lat_max [8];
    int unsigned last_lat;

    // ------------------------------------------------------------- coverage
    // operand class: 0 = zero, 1 = positive, 2 = negative (as signed)
    int unsigned cov_sign [8][3][3];
    int unsigned cov_div0 [8];       // divide-by-zero per div op
    int unsigned cov_ovf  [8];       // -2^31 / -1 per div op
    int unsigned cov_fuse [8];       // fused result returned
    int unsigned cov_minA [8];       // rs1 = -2^31 per op
    int unsigned cov_bp;             // result held under back-pressure

    function automatic int cls(input logic [31:0] x);
        if (x == 32'd0) return 0;
        return x[31] ? 2 : 1;
    endfunction

    // count fused operations from inside the DUT
    always @(posedge clk)
        if (rst_n && dut.accept && dut.fuse_hit) cov_fuse[op] = cov_fuse[op] + 1;

    // ------------------------------------------------------ corner operands
    logic [31:0] corners [12];
    initial begin
        corners[0]  = 32'h0000_0000;  corners[1]  = 32'h0000_0001;
        corners[2]  = 32'h0000_0002;  corners[3]  = 32'h0000_0007;
        corners[4]  = 32'h7FFF_FFFF;  corners[5]  = 32'h8000_0000;
        corners[6]  = 32'h8000_0001;  corners[7]  = 32'hFFFF_FFFF;
        corners[8]  = 32'hFFFF_FFFE;  corners[9]  = 32'h5555_5555;
        corners[10] = 32'hAAAA_AAAA;  corners[11] = 32'h0001_0000;
    end

    function automatic logic [31:0] rand_operand();
        int unsigned r;
        r = $urandom_range(99, 0);
        if (r < 15) return corners[$urandom_range(11, 0)];
        if (r < 30) return $urandom_range(255, 0);                    // small +
        if (r < 40) return -$urandom_range(255, 1);                   // small -
        if (r < 60) return $urandom >> $urandom_range(31, 0);         // log-uniform
        return $urandom;                                              // full range
    endfunction

    // ------------------------------------------------------- one operation
    // Drives one op through the valid/ready handshake and checks the result.
    task automatic run_op(input logic [2:0] o, input logic [31:0] a,
                          input logic [31:0] b, input logic [31:0] exp_in,
                          input bit use_exp_in);
        logic [31:0] expv, held;
        int unsigned lat, gap;
        bit holding, done;

        expv = ref_model(o, a, b);
        if (use_exp_in && exp_in !== expv) begin
            $display("MODEL MISMATCH op=%0d a=%h b=%h python=%h sv=%h", o, a, b, exp_in, expv);
            n_errors++;
        end

        gap = $urandom_range(gap_max, 0);
        repeat (gap) @(negedge clk);

        // offer the operation; it is accepted on the next rising edge where in_ready=1
        // in_ready is sampled here, mid-cycle: if it is high now, the DUT
        // accepts on the coming rising edge.
        op = o; rs1 = a; rs2 = b; in_valid = 1'b1;
        while (!in_ready) @(negedge clk);
        @(negedge clk);                       // accept edge has passed
        in_valid = 1'b0;
        op = $urandom; rs1 = $urandom; rs2 = $urandom;   // inputs are don't-care now

        // wait for the result, applying random back-pressure
        lat = 1;
        holding = 0;
        done = 0;
        while (!done) begin
            if (out_valid) begin
                if (holding && result !== held) begin
                    $display("PROTOCOL ERROR: result changed while stalled (op=%0d)", o);
                    n_errors++;
                end
                held = result;
                out_ready = ($urandom_range(99, 0) < ready_pct);
                if (out_ready) done = 1;
                else begin
                    holding = 1;
                    cov_bp++;
                end
            end else begin
                lat++;
                if (lat > 100) begin
                    $display("TIMEOUT op=%0d a=%h b=%h", o, a, b);
                    n_errors++;
                    $finish;
                end
            end
            if (!done) @(negedge clk);
        end
        // handshake completes on the next rising edge
        if (result !== expv) begin
            if (n_errors < 20)
                $display("MISMATCH op=%0d a=%h b=%h got=%h exp=%h", o, a, b, result, expv);
            n_errors++;
        end
        @(negedge clk);
        out_ready = 1'b1;

        // bookkeeping
        n_checked++;
        n_by_op[o]++;
        lat_sum[o] += lat;
        if (lat < lat_min[o]) lat_min[o] = lat;
        if (lat > lat_max[o]) lat_max[o] = lat;
        last_lat = lat;
        cov_sign[o][cls(a)][cls(b)]++;
        if (o[2] && b == 32'd0) cov_div0[o]++;
        if ((o == 3'd4 || o == 3'd6) && a == 32'h8000_0000 && b == 32'hFFFF_FFFF) cov_ovf[o]++;
        if (a == 32'h8000_0000) cov_minA[o]++;
    endtask

    // ---------------------------------------------------- latency profiling
    task automatic profile_div(input string name, input bit loguni, input int unsigned count);
        longint unsigned sum;
        logic [31:0] a, b;
        sum = 0;
        for (int unsigned i = 0; i < count; i++) begin
            if (loguni) begin
                a = $urandom >> $urandom_range(31, 0);
                b = $urandom >> $urandom_range(31, 0);
            end else begin
                a = $urandom; b = $urandom;
            end
            if (b == 0) b = 1;
            run_op(3'd5, a, b, 32'd0, 0);              // DIVU
            sum += last_lat;
        end
        $display("  DIVU latency, %-22s : avg %0.2f cycles over %0d ops (no early exit would be %0d)",
                 name, real'(sum) / count, count, 35);
    endtask

    // ================================================================ main
    initial begin : main
        string vecfile;
        int fd, code, o;
        logic [31:0] a, b, e;
        int unsigned nvec, bins_hit, bins_total;

        void'($value$plusargs("N=%d", n_random));
        void'($value$plusargs("SEED=%d", seed));
        void'($value$plusargs("READY_PCT=%d", ready_pct));
        void'($urandom(seed));
        for (int i = 0; i < 8; i++) begin
            n_by_op[i] = 0; lat_sum[i] = 0; lat_min[i] = 999; lat_max[i] = 0;
            cov_div0[i] = 0; cov_ovf[i] = 0; cov_fuse[i] = 0; cov_minA[i] = 0;
            for (int j = 0; j < 3; j++) for (int k = 0; k < 3; k++) cov_sign[i][j][k] = 0;
        end
        cov_bp = 0;

        repeat (3) @(negedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        // 1. directed corner cross
        for (int oo = 0; oo < 8; oo++)
            for (int i = 0; i < 12; i++)
                for (int j = 0; j < 12; j++)
                    run_op(oo[2:0], corners[i], corners[j], 32'd0, 0);
        $display("[directed] %0d corner-case ops done, errors so far %0d", n_checked, n_errors);

        // 2. fusion pairs
        for (int i = 0; i < 2000; i++) begin
            a = rand_operand(); b = rand_operand();
            run_op(3'd4, a, b, 0, 0); run_op(3'd6, a, b, 0, 0);      // DIV  -> REM  (fuse)
            a = rand_operand(); b = rand_operand();
            run_op(3'd6, a, b, 0, 0); run_op(3'd4, a, b, 0, 0);      // REM  -> DIV  (fuse)
            a = rand_operand(); b = rand_operand();
            run_op(3'd5, a, b, 0, 0); run_op(3'd7, a, b, 0, 0);      // DIVU -> REMU (fuse)
            a = rand_operand(); b = rand_operand();
            run_op(3'd7, a, b, 0, 0); run_op(3'd5, a, b, 0, 0);      // REMU -> DIVU (fuse)
            a = rand_operand(); b = rand_operand();
            run_op(3'd4, a, b, 0, 0); run_op(3'd7, a, b, 0, 0);      // DIV  -> REMU (must NOT fuse)
        end
        $display("[fusion]   %0d ops done, errors so far %0d", n_checked, n_errors);

        // 3. constrained-random
        for (int unsigned i = 0; i < n_random; i++)
            run_op($urandom_range(7, 0), rand_operand(), rand_operand(), 0, 0);
        $display("[random]   %0d ops done, errors so far %0d", n_checked, n_errors);

        // 4. golden vectors from the Python model
        nvec = 0;
        if ($value$plusargs("VEC=%s", vecfile)) begin
            fd = $fopen(vecfile, "r");
            if (fd == 0) begin
                $display("cannot open %s", vecfile); n_errors++;
            end else begin
                while (!$feof(fd)) begin
                    code = $fscanf(fd, "%d %h %h %h\n", o, a, b, e);
                    if (code == 4) begin
                        run_op(o[2:0], a, b, e, 1);
                        nvec++;
                    end
                end
                $fclose(fd);
            end
            $display("[golden]   %0d Python-model vectors checked, errors so far %0d", nvec, n_errors);
        end

        // 5. latency profile
        $display("");
        $display("Latency profile (cycles from accept to out_valid):");
        profile_div("uniform 32-bit", 0, 20000);
        profile_div("log-uniform magnitude", 1, 20000);

        // ------------------------------------------------------- report
        $display("");
        $display("Per-op latency (all ops above):");
        for (int i = 0; i < 8; i++)
            $display("  %-7s n=%7d  min %2d  avg %6.2f  max %2d", opname(i[2:0]),
                     n_by_op[i], lat_min[i], real'(lat_sum[i]) / n_by_op[i], lat_max[i]);

        bins_hit = 0; bins_total = 0;
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 3; j++)
                for (int k = 0; k < 3; k++) begin
                    bins_total++;
                    if (cov_sign[i][j][k] > 0) bins_hit++;
                end
        for (int i = 4; i < 8; i++) begin
            bins_total += 2; bins_hit += (cov_div0[i] > 0) + (cov_fuse[i] > 0);
        end
        bins_total += 2; bins_hit += (cov_ovf[4] > 0) + (cov_ovf[6] > 0);
        for (int i = 0; i < 8; i++) begin bins_total++; bins_hit += (cov_minA[i] > 0); end
        bins_total++; bins_hit += (cov_bp > 0);

        $display("");
        $display("Functional coverage: %0d / %0d bins hit", bins_hit, bins_total);
        $display("  op x sign(rs1) x sign(rs2) : 72 bins | div-by-zero : 4 | overflow : 2");
        $display("  fusion : 4 | rs1 = -2^31 : 8 | back-pressure : 1");
        $display("  fused ops: DIV %0d  DIVU %0d  REM %0d  REMU %0d | back-pressure stalls %0d",
                 cov_fuse[4], cov_fuse[5], cov_fuse[6], cov_fuse[7], cov_bp);
        $display("");
        $display("TOTAL: %0d operations checked, %0d errors", n_checked, n_errors);
        if (n_errors == 0) $display("RESULT: ALL PASS");
        else               $display("RESULT: FAIL");
        $finish;
    end

    function automatic string opname(input logic [2:0] o);
        case (o)
            3'd0: return "MUL";    3'd1: return "MULH";
            3'd2: return "MULHSU"; 3'd3: return "MULHU";
            3'd4: return "DIV";    3'd5: return "DIVU";
            3'd6: return "REM";    default: return "REMU";
        endcase
    endfunction

endmodule
