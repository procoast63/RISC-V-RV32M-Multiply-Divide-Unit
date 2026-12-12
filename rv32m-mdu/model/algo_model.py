"""
algo_model.py -- cycle-level Python model of the two algorithms used in the RTL.

Purpose: prove the register widths and iteration counts are right BEFORE
writing Verilog, and predict the latency the RTL should show. Each function
mirrors one RTL state machine step by step and is checked against
rv32m_ref.rv32m().

    booth_radix4(op, a, b)  -> (result, iterations)
    nonrestoring_div(op, a, b) -> (result, iterations)
"""
import random
from rv32m_ref import rv32m, s32, u32, MASK32


def to_signed(x, bits):
    x &= (1 << bits) - 1
    return x - (1 << bits) if x >> (bits - 1) else x


def booth_radix4(op, a, b):
    """Radix-4 Booth: 2 multiplier bits retired per cycle.

    Both operands are extended to 33 bits (sign- or zero-extended per op), so
    one signed datapath covers MUL/MULH/MULHSU/MULHU. The multiplier is then
    sign-extended to 34 bits (an even width) -> 17 Booth digits -> 17 cycles.
    """
    a_signed = op in (0, 1, 2)
    b_signed = op in (0, 1)
    M = s32(a) if a_signed else u32(a)          # 33-bit signed value
    Bv = s32(b) if b_signed else u32(b)

    ACC_W, Q_W = 36, 34
    acc = 0
    q = Bv & ((1 << Q_W) - 1)                   # 34-bit multiplier register
    qm1 = 0
    for _ in range(17):
        trip = ((q & 3) << 1) | qm1
        d = {0: 0, 1: 1, 2: 1, 3: 2, 4: -2, 5: -1, 6: -1, 7: 0}[trip]
        s = to_signed(acc + d * M, ACC_W)       # 36-bit adder
        assert -(1 << (ACC_W - 1)) <= acc + d * M < (1 << (ACC_W - 1)), "acc overflow"
        # arithmetic shift right by 2 of {acc, q, qm1}
        qm1 = (q >> 1) & 1
        q = ((s & 3) << (Q_W - 2)) | (q >> 2)
        acc = s >> 2
    prod = (acc << Q_W) | q
    prod &= (1 << 64) - 1
    res = prod & MASK32 if op == 0 else (prod >> 32) & MASK32
    return res, 17


def clz32(x):
    return 32 - x.bit_length()


def nonrestoring_div(op, a, b):
    """Non-restoring division on magnitudes, with operand-aware early exit.

    A quotient of |a|/|b| has at most n = clz(|b|) - clz(|a|) + 1 bits, so the
    first 32-n iterations would only shift in zeros. The RTL skips them by
    pre-loading R = |a| >> n, Q = |a| << (32-n) and running only n iterations.
    """
    signed = op in (4, 6)
    want_rem = op in (6, 7)
    # fast paths (1 cycle in the RTL)
    if u32(b) == 0 or (signed and u32(a) == 0x8000_0000 and u32(b) == MASK32):
        return rv32m(op, a, b), 0

    sa = signed and (a >> 31) & 1
    sb = signed and (b >> 31) & 1
    ua = u32(-s32(a)) if sa else u32(a)
    ub = u32(-s32(b)) if sb else u32(b)

    if ub > ua:                                   # quotient is 0
        q, r, n = 0, ua, 0
    else:
        n = clz32(ub) - clz32(ua) + 1             # 1..32
        r = ua >> n
        q = (ua << (32 - n)) & MASK32
        for _ in range(n):
            r2 = (r << 1) | (q >> 31)
            r = r2 - ub if r >= 0 else r2 + ub
            assert -(1 << 33) <= r < (1 << 33)
            q = ((q << 1) | (1 if r >= 0 else 0)) & MASK32
        if r < 0:
            r += ub
    if sa != sb:
        q = u32(-q)
    if sa:
        r = u32(-r)
    return (r if want_rem else q), n


if __name__ == "__main__":
    rnd = random.Random(1)
    corners = [0, 1, 2, 3, 0x7FFF_FFFF, 0x8000_0000, 0x8000_0001, MASK32, MASK32 - 1, 0x5555_5555, 0xAAAA_AAAA]
    vals = lambda: rnd.choice(corners) if rnd.random() < 0.3 else rnd.getrandbits(32) >> rnd.randrange(32)
    n = 0
    for op in range(8):
        for a in corners:
            for b in corners:
                f = booth_radix4 if op < 4 else nonrestoring_div
                assert f(op, a, b)[0] == rv32m(op, a, b), (op, hex(a), hex(b))
                n += 1
    for _ in range(400_000):
        op, a, b = rnd.randrange(8), vals(), vals()
        f = booth_radix4 if op < 4 else nonrestoring_div
        got = f(op, a, b)[0]
        assert got == rv32m(op, a, b), (op, hex(a), hex(b), hex(got))
        n += 1
    print(f"algo_model: {n} vectors match rv32m_ref -- widths and iteration counts OK")
