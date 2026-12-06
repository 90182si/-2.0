@echo off
setlocal
rem Self-contained Verilator launcher for this project.
rem VERILATOR_ROOT points at this folder (it holds include\ = verilated runtime sources).
set "VERILATOR_ROOT=%~dp0."
set "VERILATOR_ROOT=%VERILATOR_ROOT:~0,-1%"
set "PATH=%~dp0bin;%PATH%"
"%~dp0bin\verilator_bin.exe" %*
endlocal
