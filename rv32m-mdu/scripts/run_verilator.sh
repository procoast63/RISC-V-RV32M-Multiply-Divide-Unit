#!/usr/bin/env bash
# Linux/WSL: fast regression with Verilator 5 (about 1 million ops in ~10 s)
# Usage: scripts/run_verilator.sh [random_ops] [seed]
set -e
cd "$(dirname "$0")/.."
N=${1:-1000000}; SEED=${2:-1}
mkdir -p build
python3 model/gen_vectors.py 100000 2026 build/vectors.txt
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style \
  --top-module tb_rv32m_mdu -Mdir build/obj tb/tb_rv32m_mdu.sv rtl/rv32m_mdu.v -o sim
./build/obj/sim +N=$N +SEED=$SEED +VEC=build/vectors.txt
