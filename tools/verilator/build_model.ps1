#!/usr/bin/env pwsh
# =============================================================================
# Verilator 模型构建：Verilog -> C++ -> 带 C ABI 的 DLL
# =============================================================================
#
# 用法：
#   pwsh -File tools/verilator/build_model.ps1 -Verilog <path.v>
#   pwsh -File tools/verilator/build_model.ps1 -Verilog x.v -Top x -OutDir build/sim
#
# 流程：
#   1. 解析 module 头，拿到输入/输出端口名与顺序
#   2. 生成 sim_ports.inc（名字表 + 端口写读宏）
#   3. verilator --cc 生成 V<top>.h / .cpp
#   4. cl 把 obj_dir/*.cpp + sim_shell.cpp + verilated.cpp 一起编成 <top>.dll
#
# 端口顺序口径（关键）：按 module 头里出现的顺序，与 GDScript 侧
# SWBigCircuit.merge() 的 ports 顺序一致。两边都从同一份 Verilog 推出，
# 所以不靠约定、靠构造保证对齐。
#
# ⚠ 本机未装 Verilator 时，脚本会在第 3 步停下并打印安装指引，
#   前面的端口解析与 .inc 生成仍会跑完（可以先验证端口表对不对）。

param(
    [Parameter(Mandatory = $true)][string]$Verilog,
    [string]$Top = "",
    [string]$OutDir = "",
    [string]$VcVars = "",
    [switch]$SkipCompile
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $Verilog)) {
    throw "找不到 Verilog 文件: $Verilog"
}
$Verilog = (Resolve-Path $Verilog).Path
$verilogDir = Split-Path -Parent $Verilog
$verilogName = Split-Path -Leaf $Verilog

# ---- 1. 解析 module 头 ------------------------------------------------------
$text = Get-Content -Raw -Encoding UTF8 $Verilog
# 去掉行注释，避免 `// input ...` 被当成端口
$clean = [regex]::Replace($text, '(?m)//.*$', '')
$clean = [regex]::Replace($clean, '(?s)/\*.*?\*/', '')

if (-not $Top) {
    $m = [regex]::Match($clean, '(?s)\bmodule\s+([A-Za-z_]\w*)\s*(#\s*\(.*?\)\s*)?\(')
    if (-not $m.Success) { throw "解析不出 module 头" }
    $Top = $m.Groups[1].Value
}

# 只取顶层 module 的头（同名匹配）
$headRx = [regex]::Match($clean, "(?s)\bmodule\s+$([regex]::Escape($Top))\s*(#\s*\(.*?\)\s*)?\((.*?)\)\s*;")
if (-not $headRx.Success) { throw "找不到 module $Top 的端口表" }
$portBlock = $headRx.Groups[2].Value

# ANSI 风格：input wire a, output wire b
$ins = [System.Collections.Generic.List[string]]::new()
$outs = [System.Collections.Generic.List[string]]::new()
foreach ($piece in ($portBlock -split ',')) {
    $p = $piece.Trim()
    if (-not $p) { continue }
    # 去掉 wire/reg/signed 等修饰，取方向与名字
    if ($p -match '^\s*(input|output|inout)\b\s*(wire|reg|logic)?\s*(\[[^\]]*\])?\s*([A-Za-z_]\w*)\s*$') {
        $dir = $Matches[1]
        $nm = $Matches[4]
        if ($dir -eq 'input') { $ins.Add($nm) }
        elseif ($dir -eq 'output') { $outs.Add($nm) }
        else { throw "不支持的 inout 端口: $nm（引擎导出器不会产生 inout，请检查 Verilog）" }
    }
    elseif ($p -match '^\s*([A-Za-z_]\w*)\s*$') {
        # 非 ANSI 风格（先列名字、方向在后面声明）暂不支持，明确报错
        throw "端口 '$p' 缺少方向声明，请用 ANSI 风格（input wire x）"
    }
    else {
        throw "无法解析端口片段: $p"
    }
}

Write-Host "module : $Top"
Write-Host "input  : $($ins.Count)  ($($ins -join ', '))"
Write-Host "output : $($outs.Count)  ($($outs -join ', '))"

if (-not $OutDir) {
    $OutDir = Join-Path $verilogDir ("sim_" + $Top)
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path

# ---- 2. 生成 sim_ports.inc --------------------------------------------------
function Gen-NameArray($prefix, $names) {
    $sb = [System.Text.StringBuilder]::new()
    # 注意：本 .inc 被 /FI 强制包含进**每一个**翻译单元，所以这里必须用 static
    # （内部链接），否则每个 .obj 各定义一份，MSVC 会报 LNK2005 多重定义。
    [void]$sb.AppendLine("static const char *const ${prefix}[] = {")
    foreach ($n in $names) { [void]$sb.AppendLine("    `"$n`",") }
    if ($names.Count -eq 0) { [void]$sb.AppendLine("    nullptr,") }
    [void]$sb.AppendLine("};")
    return $sb.ToString()
}

$inc = [System.Text.StringBuilder]::new()
[void]$inc.AppendLine("// 由 tools/verilator/build_model.ps1 自动生成，不要手改")
[void]$inc.AppendLine("#define SWSIM_IN_COUNT $($ins.Count)")
[void]$inc.AppendLine("#define SWSIM_OUT_COUNT $($outs.Count)")
[void]$inc.AppendLine("")
[void]$inc.AppendLine((Gen-NameArray "SW_IN_NAMES" $ins))
[void]$inc.AppendLine((Gen-NameArray "SW_OUT_NAMES" $outs))
[void]$inc.AppendLine("")

# 写输入宏：clk 由 tick 驱动，外部写入直接忽略
[void]$inc.AppendLine("#define _SWSIM_APPLY_IN(idx, v) do { \")
[void]$inc.AppendLine("    switch (idx) { \")
for ($i = 0; $i -lt $ins.Count; $i++) {
    $nm = $ins[$i]
    if ($nm -eq 'clk') {
        [void]$inc.AppendLine("    case ${i}: break; /* clk 由 tick 驱动，忽略外部写 */ \")
    }
    else {
        [void]$inc.AppendLine("    case ${i}: dut->$nm = v; break; \")
    }
}
[void]$inc.AppendLine("    default: break; \")
[void]$inc.AppendLine("    } \")
[void]$inc.AppendLine("} while (0)")
[void]$inc.AppendLine("")

# 读输出宏
[void]$inc.AppendLine("#define _SWSIM_CAPTURE_OUT() do { \")
for ($i = 0; $i -lt $outs.Count; $i++) {
    $nm = $outs[$i]
    [void]$inc.AppendLine("    out_vals[${i}] = (dut->$nm) ? 1 : 0; \")
}
[void]$inc.AppendLine("} while (0)")

$incPath = Join-Path $OutDir "sim_ports.inc"
Set-Content -Path $incPath -Value $inc.ToString() -Encoding UTF8
Write-Host "ports  : $incPath"

# 让 sim_shell.cpp 引入生成的 .inc（用 -include 强制包含）
$shell = Join-Path $PSScriptRoot "sim_shell.cpp"
$simH = Join-Path $PSScriptRoot "sim.h"

# ---- 3. verilator --cc ------------------------------------------------------
$verilator = (Get-Command verilator -ErrorAction SilentlyContinue)
if (-not $verilator) {
    # 常见安装位置兜底
    $candidates = @(
        "C:\msys64\ucrt64\bin\verilator.exe",
        "C:\msys64\mingw64\bin\verilator.exe",
        "C:\ProgramData\chocolatey\bin\verilator.exe",
        "$env:USERPROFILE\scoop\shims\verilator.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    $verilator = $candidates
}
if (-not $verilator) {
    Write-Host ""
    Write-Host "未找到 verilator，停在生成端口表这一步。" -ForegroundColor Yellow
    Write-Host "安装方式（任选一个）："
    Write-Host "  · scoop install verilator"
    Write-Host "  · choco install verilator"
    Write-Host "  · MSYS2: pacman -S mingw-w64-ucrt-x86_64-verilator"
    Write-Host "装好后重跑本脚本即可继续第 3、4 步。"
    exit 3
}
$verilatorPath = if ($verilator -is [string]) { $verilator } else { $verilator.Source }

$objDir = Join-Path $OutDir "obj_dir"
if ($SkipCompile) {
    Write-Host "verilator: $verilatorPath (SkipCompile，不生成 obj_dir)"
    exit 0
}

# verilator 在 Windows 上通常是 MSYS2 打包的，路径要转成 /c/... 风格；
# 但原生 win64 版接受 Windows 路径。先按 Windows 路径传，失败再试斜杠形式。
$vinDir = $verilogDir -replace '\\', '/'
$vfile = ($vinDir + '/' + $verilogName)

Write-Host "verilator --cc $vfile --top-module $Top"
& $verilatorPath --cc $vfile --top-module $Top --Mdir $objDir --prefix "V$Top" -Wno-fatal
if ($LASTEXITCODE -ne 0) {
    throw "verilator 失败（exit $LASTEXITCODE）。看上方输出，多半是 Verilog 不合法。"
}

# ---- 4. cl 编成 DLL ---------------------------------------------------------
if (-not $VcVars) {
    $VcVars = @(
        "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat",
        "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
        "I:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat",
        "I:\Program Files\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
        "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat",
        "C:\Program Files\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $VcVars) { throw "未找到 vcvars64.bat（需要 VS 的 C++ 生成工具）" }

# verilated.cpp 的位置：VERILATOR_ROOT/include
$vrRoot = $env:VERILATOR_ROOT
if (-not $vrRoot) {
    $vrRoot = (& $verilatorPath --getenv VERILATOR_ROOT 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $vrRoot) { $vrRoot = "" }
}
if (-not $vrRoot) {
    # MSYS2 布局：/mingw64/share/verilator
    $guess = Join-Path (Split-Path -Parent (Split-Path -Parent $verilatorPath)) "share/verilator"
    if (Test-Path $guess) { $vrRoot = $guess }
}
if (-not $vrRoot -or -not (Test-Path (Join-Path $vrRoot "include"))) {
    throw "找不到 VERILATOR_ROOT/include（verilated.cpp 所在）。用环境变量 VERILATOR_ROOT 指定。"
}

$vmCpp = Join-Path $vrRoot "include/verilated.cpp"
$vmThreads = Join-Path $vrRoot "include/verilated_threads.cpp"
$vmDpi = Join-Path $vrRoot "include/verilated_dpi.cpp"

$sources = @()
$sources += (Get-ChildItem (Join-Path $objDir "*.cpp") | ForEach-Object { $_.FullName })
$sources += $shell
$sources += $vmCpp
if (Test-Path $vmThreads) { $sources += $vmThreads }

$quoted = $sources | ForEach-Object { '"' + $_ + '"' }
$dllOut = Join-Path $OutDir "$Top.dll"

$cl = @(
    "cl /nologo /LD /utf-8 /MT /O2 /W3 /GR /EHsc /std:c++17",
    "/I`"$objDir`"",
    "/I`"$(Join-Path $PSScriptRoot '.' )`"",
    "/I`"$(Join-Path $vrRoot 'include')`"",
    "/FI`"$incPath`"",
    "/FI`"$simH`"",
    "/Fe`"$dllOut`"",
    ($quoted -join ' '),
    "/link /OPT:REF /OPT:ICF /INCREMENTAL:NO"
) -join ' '

$bat = Join-Path $OutDir "_cl.bat"
@"
@echo off
call "$VcVars" >nul 2>&1
if errorlevel 1 (echo vcvars64 failed & exit /b 1)
$cl
if errorlevel 1 exit /b 1
echo BUILD_OK
"@ | Set-Content -Path $bat -Encoding OEM

Write-Host "compiling $($sources.Count) sources -> $dllOut"
& cmd /c $bat
if ($LASTEXITCODE -ne 0) { throw "cl 编译失败（exit $LASTEXITCODE）" }

Write-Host ""
Write-Host ("完成: " + (Get-Item $dllOut).Length + " 字节 -> " + $dllOut) -ForegroundColor Green