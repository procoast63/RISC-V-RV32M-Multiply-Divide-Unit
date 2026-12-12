"""
rv32m_ref.py -- RISC-V RV32M reference model, written straight from the spec
(RISC-V Unprivileged ISA, chapter "M" Standard Extension).

Every function takes and returns plain Python ints holding 32-bit patterns
(0 .. 2**32-1). This file is the "golden model": the RTL must match it bit
for bit on every input.

funct3 encoding (same numbers the RTL uses on its `op` input):
    0 MUL     1 MULH    2 MULHSU  3 MULHU
    4 DIV     5 DIVU    6 REM     7 REMU
"""

MASK32 = 0xFFFF_FFFF
OPS = ["MUL", "MULH", "MULHSU", "MULHU", "DIV", "DIVU", "REM", "REMU"]


def s32(x):
    """Interpret a 32-bit pattern as a signed integer."""
    x &= MASK32
    return x - (1 << 32) if x & 0x8000_0000 else x


def u32(x):
    return x & MASK32


def trunc_div(a, b):
    """Division rounding toward zero (what RISC-V DIV does). Python's // floors."""
    q = abs(a) // abs(b)
    return -q if (a < 0) != (b < 0) else q


def rv32m(op, rs1, rs2):
    a_s, b_s = s32(rs1), s32(rs2)
    a_u, b_u = u32(rs1), u32(rs2)

    if op == 0:                      # MUL: low 32 bits of the product
        return u32(a_s * b_s)
    if op == 1:                      # MULH: high 32, signed x signed
        return u32((a_s * b_s) >> 32)
    if op == 2:                      # MULHSU: high 32, signed x unsigned
        return u32((a_s * b_u) >> 32)
    if op == 3:                      # MULHU: high 32, unsigned x unsigned
        return u32((a_u * b_u) >> 32)

    # ---- division: the spec defines results for the two special cases ----
    if op == 4:                      # DIV
        if b_s == 0:
            return MASK32                       # x / 0 = -1
        if a_s == -(1 << 31) and b_s == -1:
            return u32(a_s)                     # overflow: -2^31 / -1 = -2^31
        return u32(trunc_div(a_s, b_s))
    if op == 5:                      # DIVU
        if b_u == 0:
            return MASK32                       # x / 0 = 2^32 - 1
        return a_u // b_u
    if op == 6:                      # REM (sign follows the dividend)
        if b_s == 0:
            return u32(a_s)                     # x % 0 = x
        if a_s == -(1 << 31) and b_s == -1:
            return 0                            # overflow: remainder 0
        return u32(a_s - trunc_div(a_s, b_s) * b_s)
    if op == 7:                      # REMU
        if b_u == 0:
            return a_u
        return a_u % b_u
    raise ValueError(op)
