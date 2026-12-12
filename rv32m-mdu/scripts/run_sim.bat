@echo off
REM ---------------------------------------------------------------------------
REM run_sim.bat -- Windows: regenerate golden vectors and run the testbench
REM Needs: python 3, Icarus Verilog 12 (iverilog, vvp) on PATH
REM Usage: double-click, or  scripts\run_sim.bat [random_ops] [seed]
REM ---------------------------------------------------------------------------
cd /d "%~dp0\.."
set N=%1
if "%N%"=="" set N=20000
set SEED=%2
if "%SEED%"=="" set SEED=1
if not exist build mkdir build

echo [1/3] Generating golden vectors from the Python spec model...
python model\gen_vectors.py 100000 2026 build\vectors.txt || goto :err

echo [2/3] Compiling with Icarus Verilog...
iverilog -g2012 -o build\sim tb\tb_rv32m_mdu.sv rtl\rv32m_mdu.v || goto :err

echo [3/3] Running %N% random ops, seed %SEED%...
vvp -n build\sim +N=%N% +SEED=%SEED% +VEC=build\vectors.txt
goto :eof
:err
echo FAILED
exit /b 1
