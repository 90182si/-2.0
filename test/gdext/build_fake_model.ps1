# 编测试用的假模型 DLL（不依赖 verilator），产物 test/gdext/fake_sim_model.dll
#
# 为什么要有它：加载壳 SWVerilatorSim 的 attach/step 逻辑要能验证，
# 但本机没装 Verilator。这个假模型实现了同一套 swsim_* C ABI，
# 行为固定为 out0 = NOT(in0)、out1 = 上一拍的 out0（一个寄存器），
# 足以覆盖「符号缺失 / 版本不符 / 读写 / 推拍」全部路径。

$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent $here)

# ⚠ 本脚本必须存成 UTF-8 with BOM：Windows PowerShell 5.1 对无 BOM 的 .ps1
#   按 ANSI/GBK 解析，中文字符串会炸成语法错误。

$VcVars = @(
    "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
    "I:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat",
    "I:\Program Files\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $VcVars) { throw "未找到 vcvars64.bat（需要 VS 的 C++ 生成工具）" }

$src = Join-Path $here "fake_sim_model.cpp"
$out = Join-Path $here "fake_sim_model.dll"
$inc = Join-Path $root "tools/verilator"

# 直接拼一条 cmd 命令行，不写 .bat：
# .bat 里的引号/中文/代码页组合太容易出事（踩过两次），单行更可控。
$cmdLine = 'call "' + $VcVars + '" >nul && ' +
    'cl /nologo /LD /utf-8 /MT /O2 /EHsc /std:c++17 ' +
    '/I"' + $inc + '" ' +
    '/Fe"' + $out + '" "' + $src + '" ' +
    '/link /INCREMENTAL:NO'

& cmd /c $cmdLine
if ($LASTEXITCODE -ne 0) { throw "编译假模型失败（exit $LASTEXITCODE）" }
Write-Host ("OK -> " + $out) -ForegroundColor Green