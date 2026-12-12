# RV32M Multiply/Divide Unit — RTL Design and Verification

A RISC-V **RV32M** execution unit in Verilog that runs all 8 M-extension instructions, with a self-checking **SystemVerilog** testbench and a Python reference model written from the RISC-V spec.

| op (funct3) | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|---|---|---|---|---|---|---|---|
| instruction | MUL | MULH | MULHSU | MULHU | DIV | DIVU | REM | REMU |

## Results

| | |
|---|---|
| Regression | **1,161,152 operations, 0 mismatches** per seed (Verilator, seeds 1–3); also passes on Icarus Verilog |
| Python golden vectors | 100,000, cross-checked against the in-testbench SystemVerilog model |
| Functional coverage | **91 / 91 bins** |
| Bug-detection check | **7 / 7** deliberately injected RTL bugs caught by the testbench |
| Multiply latency | 19 cycles, constant (17 radix-4 Booth iterations) |
| Divide latency | **avg 4.2 cycles** on uniform 32-bit operands, **8.7** on log-uniform operands, vs. **35** without early exit |
| Special cases | divide-by-zero, `-2^31 / -1` overflow and fused DIV/REM pairs return in **1 cycle** |
| Area (Yosys, Artix-7) | ~1,031 LUTs, 450 flip-flops, 87 CARRY4, **0 DSPs** |

Logs: [`results/regression_verilator_seed1.log`](results/regression_verilator_seed1.log), [`results/regression_icarus_seed7.log`](results/regression_icarus_seed7.log), [`results/yosys_synth.log`](results/yosys_synth.log).
For exact Vivado utilisation and Fmax, run `scripts/vivado_synth.tcl` (see below).

## Design

```
            in_valid/in_ready                         out_valid/out_ready
  op,rs1,rs2 ──────────► ┌──────────────────────────────┐ ──────────► result
                         │  IDLE ──► fast path? ──► DONE │
                         │    │                          │
                         │    ├─► MUL (17) ─► MFIN ──┐   │
                         │    └─► DPREP ─► DIV (n) ─► DFIN ─► DONE
                         └──────────────────────────────┘
```

**One datapath for all four multiplies.** MUL, MULH, MULHSU and MULHU differ only in whether each operand is signed. Both operands are extended to 33 bits (sign- or zero-extended per instruction), so one signed multiplier serves all four. MUL takes the low 32 bits of the 64-bit product; the others take the high 32.

**Radix-4 Booth multiplier.** Each cycle looks at 3 multiplier bits and adds one of {0, ±M, ±2M}, retiring 2 bits per cycle: 17 iterations for a 34-bit multiplier, against 33 for shift-and-add. The ±2M terms are just a left shift, so no extra multiplier hardware is needed.

**Non-restoring divider with early exit.** The divider works on magnitudes |a| / |b| and fixes the signs at the end: the quotient is negative if the signs differ, and the remainder takes the dividend's sign, as the spec requires. A quotient of |a| / |b| has at most `n = clz(|b|) - clz(|a|) + 1` bits, where `clz` counts leading zeros. The unit pre-shifts the dividend by that amount and runs only `n` iterations instead of 32. If |b| > |a| the quotient is 0 and no iterations run at all.

**Fast paths (1 cycle).**
- *Divide by zero:* the spec defines quotient = all ones and remainder = dividend, with no trap.
- *Signed overflow:* `-2^31 / -1` returns quotient -2^31 and remainder 0.
- *DIV↔REM fusion:* code that needs both `a / b` and `a % b` issues them back to back. The unit keeps both results of the last division, so the second instruction finishes in 1 cycle. Fusion only happens when the operands and signedness match, so `DIV` followed by `REMU` does not fuse.

**Handshake.** Both ports use valid/ready. The result holds steady while `out_valid` is high and `out_ready` is low (back-pressure).

## Verification

The testbench is `tb/tb_rv32m_mdu.sv`. It runs five phases, and a scoreboard compares every result with a reference model written from the spec:

1. **Directed:** every instruction against every pair of 12 corner operands (0, 1, −1, −2^31, 2^31−1, alternating bit patterns and so on), 1,152 operations.
2. **Fusion:** DIV→REM, REM→DIV, DIVU→REMU and REMU→DIVU pairs, plus a mixed-signedness pair that must *not* fuse.
3. **Random:** 1,000,000 operations drawn from a weighted mix of corner, small, log-uniform and full-range operands.
4. **Golden:** 100,000 vectors from the Python model (`model/gen_vectors.py`), checked against both the file and the SystemVerilog model, so the two models cross-check each other.
5. **Latency profile:** divide latency on uniform and log-uniform operands.

**Protocol stress.** The testbench inserts random idle cycles between operations and applies random back-pressure on `out_ready` (70% ready). It flags an error if `result` changes while the unit is stalled.

**Coverage (91 bins).**

| Bin group | Bins |
|---|---|
| instruction × sign of rs1 × sign of rs2 (zero / positive / negative) | 72 |
| divide-by-zero, per divide instruction | 4 |
| signed overflow (DIV, REM) | 2 |
| fusion, per divide instruction | 4 |
| rs1 = −2^31, per instruction | 8 |
| back-pressure stall | 1 |

**Does the testbench catch bugs?** Each of these RTL bugs was injected one at a time, and every one made the regression **FAIL**:

| Injected bug | Caught |
|---|---|
| Booth digit `011` adds +M instead of +2M | yes |
| overflow returns 0 instead of −2^31 | yes |
| fusion ignores signedness | yes |
| remainder takes the divisor's sign | yes |
| early-exit iteration count off by one | yes |
| MULHSU treats rs1 as unsigned | yes |
| result changes while stalled | yes |

`model/algo_model.py` is a cycle-level Python model of both algorithms. It checks the register widths and iteration counts against the spec model on about 400k vectors; this was done before any RTL was written.

## Run it

**Windows (Icarus Verilog + Python):**
```
scripts\run_sim.bat 20000 1
```
**Linux / WSL (Verilator, about 1M operations in a few seconds):**
```
scripts/run_verilator.sh 1000000 1
```
**Vivado utilisation and timing (Artix-7, 100 MHz target):**
```
vivado -mode batch -source scripts/vivado_synth.tcl
```
**Python model self-check:**
```
cd model && python algo_model.py
```
Testbench options: `+N=<random ops> +SEED=<n> +VEC=<golden file> +READY_PCT=<0-100>`

## Repository layout

```
rtl/      rv32m_mdu.v           the design
tb/       tb_rv32m_mdu.sv       self-checking SystemVerilog testbench
model/    rv32m_ref.py          spec reference model
          algo_model.py         cycle-level model of Booth + non-restoring division
          gen_vectors.py        golden vector generator
scripts/  run_sim.bat, run_verilator.sh, synth_yosys.ys, vivado_synth.tcl
results/  regression and synthesis logs
```

## Possible extensions

- Radix-4 SRT division (2 quotient bits per cycle)
- Pipelined Booth multiplier using the Artix-7 DSP48 blocks, compared with this LUT-only version
- An early exit for the multiplier when the remaining multiplier bits are all sign bits
- Integration as the M-extension unit of a small RV32IM core
