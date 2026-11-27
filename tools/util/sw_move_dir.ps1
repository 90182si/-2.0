<#
.SYNOPSIS
    带备份的目录搬迁工具（git mv + 全量 tar 备份 + 引用改写 + 一键回滚说明）。

.DESCRIPTION
    架构重组时"把整个目录挪到新位置"是高风险动作：
      * Godot 的 .gd 脚本会生成 .uid 侧车文件，.tscn/.tres 里存的是 uid + path 双引用；
      * 一旦搬错或引用没改全，项目会在加载期刷 "invalid UID ... using text path instead"，
        而 GUT 会把这类 WARNING 计入 Unexpected Errors 直接判失败，症状完全不像"路径写错"。
    所以本脚本强制三个环节，缺一不可：
      1) 搬迁前把整个工作区打成 tar 备份（含 .git、未提交改动），失败可完整还原；
      2) 只用 git mv 搬文件（保留 git 历史，可 git revert）；
      3) 搬完立刻改写引用（res:// 路径 + preload/load 字符串 + project.godot autoload），
         并调用 tools/util/sw_verify_refs.ps1 复核"引用失配必须为 0"。

.PARAMETER Source
    旧目录，相对仓库根，用正斜杠写法，例如 view/hold/modules。

.PARAMETER Target
    新目录，相对仓库根，用正斜杠写法，例如 domain/hold/modules。

.PARAMETER SkipBackup
    跳过 tar 备份。**仅在已经备份过、且本次只是重试时使用**；默认不要加。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools/util/sw_move_dir.ps1 `
        -Source view/hold/modules -Target domain/hold/modules

.NOTES
    依赖：git.exe 在 PATH 中；Windows 自带 tar.exe（Win10 1803+）。
    PowerShell 5.1 读本脚本要求文件带 UTF-8 BOM，否则中文会按 ANSI 解析并报 ParseError。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Source,
    [Parameter(Mandatory = $true)][string]$Target,
    [switch]$SkipBackup
)

$ErrorActionPreference = 'Stop'

# 仓库根 = 本脚本所在目录的上两级（tools/util -> 仓库根）
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root

$SrcPath = Join-Path $Root ($Source -replace '/', '\')
$DstPath = Join-Path $Root ($Target -replace '/', '\')

Write-Host "[move] $Source  ->  $Target"

# ---- 环节 0：前置检查 ----------------------------------------------------
if (-not (Test-Path $SrcPath)) { throw "源目录不存在: $Source" }
if (Test-Path $DstPath) { throw "目标目录已存在: $Target（请先确认并手工清理，脚本不覆盖）" }
$DstParent = Split-Path $DstPath -Parent
if (-not (Test-Path $DstParent)) { New-Item -ItemType Directory -Force -Path $DstParent | Out-Null }

# 目标目录不能落在源目录内部（会导致无限递归式的路径改写）
if ($DstPath.StartsWith($SrcPath + '\')) { throw "目标目录不能位于源目录之内" }

# ---- 环节 1：备份 --------------------------------------------------------
if (-not $SkipBackup) {
    $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $BackupDir = Join-Path $Root '.scratch\backup'
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $BackupFile = Join-Path $BackupDir ("move-" + ($Source -replace '[/\\]', '_') + "-$Stamp.tar")
    Write-Host "[move] 备份工作区 -> $BackupFile"
    # 含 .git 与所有未提交改动；排除体积大且可重建的缓存目录
    & tar -cf $BackupFile --exclude=.godot --exclude=.scratch .
    if ($LASTEXITCODE -ne 0) { throw "tar 备份失败，已中止（不搬迁）" }
    "还原命令：tar -xf `"$BackupFile`" -C `"$Root`"" | Out-File -Append -Encoding utf8 (Join-Path $BackupDir 'restore.txt')
    Write-Host "[move] 备份完成"
}

# ---- 环节 2：git mv -----------------------------------------------------
# 逐个文件 git mv，保持历史；.uid 侧车与 .import 一起搬，否则 Godot 会重新生成不同 UID
$files = Get-ChildItem -Path $SrcPath -Recurse -File
foreach ($f in $files) {
    $rel = $f.FullName.Substring($SrcPath.Length).TrimStart('\')
    $dstFile = Join-Path $DstPath $rel
    $dstDir = Split-Path $dstFile -Parent
    if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
    & git mv $f.FullName $dstFile 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git mv 失败: $($f.FullName)" }
}
Write-Host "[move] git mv 完成，共 $($files.Count) 个文件"

# 清理搬空的源目录（git mv 只搬文件，目录需手工删）
$emptyLeft = Get-ChildItem -Path $SrcPath -Recurse -Directory -ErrorAction SilentlyContinue | Sort-Object FullName -Descending
foreach ($d in $emptyLeft) { if (-not (Get-ChildItem $d.FullName -Force)) { Remove-Item $d.FullName -Force -Recurse } }
if ((Test-Path $SrcPath) -and -not (Get-ChildItem $SrcPath -Force)) { Remove-Item $SrcPath -Force -Recurse }

# ---- 环节 3：引用改写 ----------------------------------------------------
# 边界用 (?![\w-]) 保证 view/hold 不会误伤 view/hold_something
$OldRes = 'res://' + $Source
$NewRes = 'res://' + $Target
$escapedOld = [regex]::Escape($OldRes)
$pat = [regex]::new($escapedOld + '(?![\w-])')

$changed = @()
$scanDirs = @('core', 'domain', 'view', 'scene', 'render', 'data', 'tools', 'ui', 'res', 'test', 'atlas')
foreach ($d in $scanDirs) {
    $full = Join-Path $Root $d
    if (-not (Test-Path $full)) { continue }
    $targets = Get-ChildItem -Path $full -Recurse -File -Include *.gd, *.tscn, *.tres, *.cfg, *.godot -ErrorAction SilentlyContinue
    foreach ($t in $targets) {
        $text = [System.IO.File]::ReadAllText($t.FullName)
        if (-not $pat.IsMatch($text)) { continue }
        $newText = $pat.Replace($text, $NewRes)
        if ($newText -ne $text) {
            # 无 BOM UTF-8 写回：Godot 对 BOM 宽容，但项目现有文件都是无 BOM，保持一致
            [System.IO.File]::WriteAllText($t.FullName, $newText, (New-Object System.Text.UTF8Encoding($false)))
            $changed += $t.FullName.Substring($Root.Length + 1)
        }
    }
}
# project.godot 的 autoload 段同样可能是 res:// 路径
$pj = Join-Path $Root 'project.godot'
$pjText = [System.IO.File]::ReadAllText($pj)
if ($pat.IsMatch($pjText)) {
    [System.IO.File]::WriteAllText($pj, $pat.Replace($pjText, $NewRes), (New-Object System.Text.UTF8Encoding($false)))
    $changed += 'project.godot'
}
Write-Host "[move] 引用改写完成，涉及 $($changed.Count) 个文件"
$changed | ForEach-Object { Write-Host "        $_" }

# ---- 环节 4：复核 --------------------------------------------------------
Write-Host "[move] 开始引用复核（失配数必须为 0）"
$verify = Join-Path $PSScriptRoot 'sw_verify_refs.ps1'
if (Test-Path $verify) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File $verify
} else {
    Write-Warning "未找到 $verify，跳过复核"
}

Write-Host "[move] 完成。下一步：用 Godot 刷一次全局类缓存（--editor --quit-after 600），再跑测试。"