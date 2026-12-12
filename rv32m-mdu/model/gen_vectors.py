"""
gen_vectors.py -- write golden test vectors from the Python spec model.

Output format, one vector per line:  <op> <rs1 hex> <rs2 hex> <expected hex>
The testbench reads this file with +VEC=<file> and checks every vector against
both the file and its own SystemVerilog reference model, so the two models
cross-check each other as well as the RTL.

usage: python gen_vectors.py [count] [seed] [outfile]
"""
import random
import sys
from rv32m_ref import rv32m, MASK32

count = int(sys.argv[1]) if len(sys.argv) > 1 else 100_000
seed = int(sys.argv[2]) if len(sys.argv) > 2 else 2026
out = sys.argv[3] if len(sys.argv) > 3 else "vectors.txt"

rnd = random.Random(seed)
corners = [0, 1, 2, 7, 0x7FFF_FFFF, 0x8000_0000, 0x8000_0001, MASK32, MASK32 - 1,
           0x5555_5555, 0xAAAA_AAAA, 0x0001_0000]


def operand():
    r = rnd.random()
    if r < 0.15:
        return rnd.choice(corners)
    if r < 0.40:
        return rnd.getrandbits(32) >> rnd.randrange(32)     # log-uniform magnitude
    if r < 0.50:
        return (-rnd.randrange(1, 256)) & MASK32           # small negative
    return rnd.getrandbits(32)


with open(out, "w") as f:
    for _ in range(count):
        op, a, b = rnd.randrange(8), operand(), operand()
        f.write(f"{op} {a:08x} {b:08x} {rv32m(op, a, b):08x}\n")
print(f"wrote {count} vectors to {out}")
