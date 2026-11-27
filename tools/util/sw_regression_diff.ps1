<#
.SYNOPSIS
    GUT 全量回归对照：给定两份日志，输出新增失败 / 消失失败 / 交集大小。

.DESCRIPTION
    判据是「唯一失败用例名集合」的差集，不是 Passing/Failing 数字。
    GUT 日志里同一用例会出现两种前缀：
        * test_xxx   —— 逐文件执行段（含 [Failed] 行）
        - test_xxx   —— 末尾「N failing tests」汇总段（重复出现）
    因此逐行扫描、遇任一前缀记「当前用例」、遇 [Failed] 记入集合、最后去重。

    判定标准：NEW 必须为空（或每一条都能证明是环境性/既有失败）。
    GONE 不算功劳——消失的用例多半是时序抖动。

.PARAMETER BaseLog
    基线 GUT 日志路径（同环境、同命令跑出来的）。

.PARAMETER NowLog
    当前 GUT 日志路径。

.PARAMETER OutDir
    中间产物目录（默认 .scratch）。可选。

.EXAMPLE
    .\sw_regression_diff.ps1 -BaseLog .scratch\base_full.log -NowLog .scratch\nowA.log

.NOTES
    跑 GUT 前务必设置测试存档目录，否则会读到玩家真实存档：
        $env:DSH_TEST_SAVE_DIR = 'res://test/data/saves_sandbox/'
    详见 docs/architecture/regression-method.md
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$BaseLog,
    [Parameter(Mandatory = $true)][string]$NowLog,
    [string]$OutDir = '.scratch'
)

$ErrorActionPreference = 'Stop'

# ANSCI 色码会把行首的 "* " 挤后，必须先剥掉
$script:AnsiPattern = "`e\[[0-9;]*m"

<#
.SYNOPSIS
    从一份 GUT 日志里提取唯一失败用例名。
#>
function Get-FailedNames {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path $Path)) {
        throw "日志不存在：$Path"
    }
    $text = [System.IO.File]::ReadAllText($Path) -replace $script:AnsiPattern, ''
    $lines = $text -split "`n"

    $cur = ''
    $set = @{}
    foreach ($ln in $lines) {
        if ($ln -match '^\s*[\*\-] (test_\w+)') {
            $cur = $matches[1]
        } elseif ($ln -match '\[Failed\]' -and $cur -ne '') {
            $set[$cur] = 1
        }
    }
    return @($set.Keys | Sort-Object)
}

<#
.SYNOPSIS
    从日志里读 GUT 的汇总行，仅用于展示（不参与判定）。
#>
function Get-Summary {
    param([Parameter(Mandatory = $true)][string]$Path)

    $text = [System.IO.File]::ReadAllText($Path) -replace $script:AnsiPattern, ''
    $passing = 0
    $failing = 0
    foreach ($ln in ($text -split "`n")) {
        if ($ln -match 'Passing Tests\s+(\d+)') { $passing = [int]$matches[1] }
        elseif ($ln -match 'Failing Tests\s+(\d+)') { $failing = [int]$matches[1] }
    }
    return [pscustomobject]@{ Passing = $passing; Failing = $failing }
}

$baseNames = Get-FailedNames -Path $BaseLog
$nowNames = Get-FailedNames -Path $NowLog
$baseSum = Get-Summary -Path $BaseLog
$nowSum = Get-Summary -Path $NowLog

$new = @(Compare-Object $baseNames $nowNames |
    Where-Object SideIndicator -eq '=>' | ForEach-Object InputObject)
$gone = @(Compare-Object $baseNames $nowNames |
    Where-Object SideIndicator -eq '<=' | ForEach-Object InputObject)

Write-Host ''
Write-Host '================ 回归对照 ================' -ForegroundColor Cyan
Write-Host ("基线日志   {0}" -f $BaseLog)
Write-Host ("            Passing {0} / Failing {1} / 唯一失败名 {2}" -f $baseSum.Passing, $baseSum.Failing, $baseNames.Count)
Write-Host ("当前日志   {0}" -f $NowLog)
Write-Host ("            Passing {0} / Failing {1} / 唯一失败名 {2}" -f $nowSum.Passing, $nowSum.Failing, $nowNames.Count)
Write-Host ''
Write-Host ("新增失败 NEW = {0}" -f $new.Count) -ForegroundColor Green
Write-Host ("消失失败 GONE = {0}   （不算功劳，多半是时序抖动）" -f $gone.Count) -ForegroundColor DarkGray
Write-Host ''

if ($new.Count -gt 0) {
    Write-Host '---- NEW 明细 ----' -ForegroundColor Yellow
    $new | ForEach-Object { Write-Host "  $_" }
    Write-Host ''
}

if ($OutDir -and (Test-Path $OutDir)) {
    $new | Out-File -Encoding utf8 (Join-Path $OutDir 'diff_new.txt')
    $gone | Out-File -Encoding utf8 (Join-Path $OutDir 'diff_gone.txt')
    $baseNames | Out-File -Encoding utf8 (Join-Path $OutDir 'diff_base_names.txt')
    $nowNames | Out-File -Encoding utf8 (Join-Path $OutDir 'diff_now_names.txt')
    Write-Host ("明细已写入 {0}\diff_{{new,gone,base_names,now_names}}.txt" -f $OutDir) -ForegroundColor DarkGray
}

if ($new.Count -gt 0) {
    Write-Host ''
    Write-Host '结论：NEW 非空，需要逐条证明是环境性/既有失败。' -ForegroundColor Red
    exit 1
}

Write-Host '结论：NEW 为空，零回归。' -ForegroundColor Green
exit 0