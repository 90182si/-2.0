@echo off
rem ---------------------------------------------------------------
rem  One-shot build: Verilog -> Verilated C++ -> native sim.exe
rem  Usage:  build_sim.cmd <verilog> [top-module] [sim_main.cpp] [out.exe]
rem  With no arguments it builds the bundled counter demo in test\.
rem  Override the compiler with:  set VERILATOR_GXX=C:\path\to\g++.exe
rem
rem  NOTE: the project path contains non-ASCII characters, and cmd passing
rem  such paths to verilator_bin.exe / g++.exe corrupts them. So a free
rem  drive letter is mapped to the project root (subst) and every path
rem  handed to the tools is an ASCII path on that drive.
rem ---------------------------------------------------------------
setlocal enabledelayedexpansion
set "HERE=%~dp0"
set "HERE=%HERE:~0,-1%"
for %%I in ("%HERE%\..\..") do set "PROJ=%%~fI"

if not defined VERILATOR_GXX set "VERILATOR_GXX=C:\msys64\ucrt64\bin\g++.exe"
if not exist "%VERILATOR_GXX%" (
    echo [ERROR] g++ not found at "%VERILATOR_GXX%"
    echo         Install MSYS2 + "pacman -S mingw-w64-ucrt-x86_64-gcc", or set VERILATOR_GXX.
    exit /b 1
)
for %%I in ("%VERILATOR_GXX%") do set "GXXDIR=%%~dpI"

set "DRV="
for %%D in (Z: Y: X: W: V: U:) do (
    if not defined DRV if not exist "%%D\" (
        subst %%D "%PROJ%" >nul 2>&1
        if not errorlevel 1 set "DRV=%%D"
    )
)
if not defined DRV (
    echo [ERROR] no free drive letter available for subst
    exit /b 1
)
set "KIT=%DRV%\tools\verilator"
set "VERILATOR_ROOT=%KIT%"
set "PATH=%GXXDIR%;%KIT%\bin;%PATH%"

rem --- resolve arguments, translating project paths onto the subst drive ---
set "VFILE=%~1"
if "%VFILE%"=="" set "VFILE=%KIT%\test\counter.v"
set "TOP=%~2"
if "%TOP%"=="" set "TOP=counter"
set "MAIN=%~3"
if "%MAIN%"=="" set "MAIN=%KIT%\test\sim_main.cpp"
set "OUT=%~4"
if "%OUT%"=="" set "OUT=sim.exe"

for %%I in ("%VFILE%") do set "VABS=%%~fI"
if defined PROJ set "VABS=!VABS:*%PROJ%=%DRV%!"
if defined PROJ set "MAIN=!MAIN:*%PROJ%=%DRV%!"
for %%I in ("%VABS%") do set "VNAME=%%~nxI"
for %%I in ("%VABS%") do set "VDIR=%%~dpI"

echo [1/2] verilating %VNAME%  (top=%TOP%)  in %VDIR%
pushd "%VDIR%" || ( subst %DRV% /d & exit /b 1 )
"%KIT%\bin\verilator_bin.exe" --cc --top-module %TOP% -Mdir obj_dir "%VNAME%"
if errorlevel 1 ( popd & subst %DRV% /d & echo [ERROR] verilation failed & exit /b 1 )

echo [2/2] compiling with %VERILATOR_GXX%
set "SRC="
for %%F in ("obj_dir\*.cpp") do set "SRC=!SRC! obj_dir\%%~nxF"
"%VERILATOR_GXX%" -std=c++17 -O2 -pthread -static -static-libgcc -static-libstdc++ ^
    -I "%KIT%\include" -I obj_dir ^
    !SRC! "%KIT%\include\verilated.cpp" "%KIT%\include\verilated_threads.cpp" "%MAIN%" -o "%OUT%"
set "RC=%errorlevel%"
popd
subst %DRV% /d >nul 2>&1
if not "%RC%"=="0" (
    echo [ERROR] compile failed, rc=%RC%
    exit /b 1
)
echo [OK] built %DRV%... %OUT%  (drive unmapped)
endlocal
