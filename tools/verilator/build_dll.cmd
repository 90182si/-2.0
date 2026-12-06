@echo off
rem ---------------------------------------------------------------
rem  Build a circuit DLL (Verilog -> Verilated C++ -> C-ABI <top>.dll)
rem  by driving the existing tools\verilator\build_model.ps1.
rem
rem  Usage (paths relative to tools\verilator\, ASCII only):
rem     build_dll.cmd <verilog> [top-module] [out-dir]
rem  No arguments = test\big_circuit.v big_circuit test\sim_big
rem
rem  Why the subst: build_model.ps1 writes a temporary .bat whose
rem  command line carries every path; cmd cannot parse a batch line
rem  containing this project's non-ASCII path (it splits mid-token),
rem  so we map a free drive letter and pass ASCII paths instead.
rem ---------------------------------------------------------------
setlocal enabledelayedexpansion
for %%I in ("%~dp0..\..") do set "PROJ=%%~fI"

if not exist "C:\msys64\ucrt64\bin\g++.exe" if not exist "C:\msys64\ucrt64\bin\cl.exe" (
    echo [WARN] MSYS2 ucrt64 toolchain not found at C:\msys64\ucrt64
)

set "DRV="
for %%D in (Z: Y: X: W: V: U:) do (
    if not defined DRV if not exist "%%D\" (
        subst %%D "%PROJ%" >nul 2>&1
        if not errorlevel 1 set "DRV=%%D"
    )
)
if not defined DRV ( echo [ERROR] no free drive letter for subst & exit /b 1 )

set "VREL=%~1"
set "TOP=%~2"
set "OUTREL=%~3"
if "%VREL%"==""  set "VREL=test\big_circuit.v"
if "%TOP%"==""   set "TOP=big_circuit"
if "%OUTREL%"=="" set "OUTREL=test\sim_%TOP%"

set "PATH=C:\msys64\ucrt64\bin;%PATH%"
set "VERILATOR_ROOT=%DRV%\tools\verilator"

pwsh -NoProfile -File "%DRV%\tools\verilator\build_model.ps1" -Verilog "%DRV%\tools\verilator\%VREL%" -Top "%TOP%" -OutDir "%DRV%\tools\verilator\%OUTREL%"
set "RC=%errorlevel%"
subst %DRV% /d >nul 2>&1

if not "%RC%"=="0" ( echo [ERROR] build failed, rc=%RC% & exit /b 1 )
echo [OK] %OUTREL%\%TOP%.dll
endlocal
