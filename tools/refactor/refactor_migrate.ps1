<#
.SYNOPSIS
    架构重构：按领域分层迁移 .gd 文件到新目录，并同步重写全部路径引用。

.DESCRIPTION
    本脚本是「一次性重构工具」，不属于游戏运行时资源（不会被 res:// 加载）。
    它做四件事：
      1. 读取 -MapFile 给出的「旧路径 -> 新路径」映射；
      2. 用 git mv 迁移文件（保留 git 历史），默认 --dry-run 只打印计划；
      3. 重写所有文本文件里的路径引用：res://old.gd -> res://new.gd
         （资源路径由引擎常量表驱动，不依赖文件位置，所以整体迁移是安全的）；
      4. 打印未被映射命中的 res://*.gd 引用，供人工核对。

.PARAMETER Apply
    真正执行迁移。不给则只做 dry-run。

.PARAMETER MapFile
    映射文件：每行 "旧相对路径<TAB>新相对路径"，# 开头为注释。

.NOTES
    安全约定：
      - 只操作工作区内的文件；.godot/ 与 .git/ 不参与改写；
      - 每一步 git mv 单独记录，失败即停止并输出已完成列表，便于人工回滚；
      - 不删除任何文件：映射里只写"移动"，不做"合并/删除"。
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [string]$MapFile = "",
    [string]$ProjectRoot = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ProjectRoot {
    if ($ProjectRoot) { return (Resolve-Path $ProjectRoot).Path }
    # 脚本位于 <root>/tools/refactor/，回退两级得到项目根
    return (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
}

function Read-PathMap {
    param([string]$File)
    $map = [System.Collections.Generic.List[object]]::new()
    foreach ($line in [System.IO.File]::ReadAllLines($File)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $parts = $t -split "`t"
        if ($parts.Count -ne 2) {
            throw "映射行格式错误（需要 TAB 分隔两列）: $line"
        }
        $map.Add([pscustomobject]@{
            Old = ($parts[0].Trim() -replace '\\', '/')
            New = ($parts[1].Trim() -replace '\\', '/')
        })
    }
    return $map
}

# 需要在迁移后重写路径引用的文件类型
$TEXT_EXTENSIONS = @('.gd', '.tscn', '.tres', '.godot', '.cfg', '.json', '.md', '.gdshader', '.gdshaderinc')
# 历史规划文档（docs/specs、旧计划、旧脚本）只描述当时的状态，按用户要求保持原文不动
$FROZEN_DIRS = @('\docs\specs\', '\.trae\', '\.cursor\', '\.qoder\', '\.workbuddy\', '\godoban_boards\')
# 不参与改写的目录（生成物 / 版本库 / 备份）
$SKIP_DIRS = @('\.git\', '\.godot\', '\\_dll_backup\\', '\addons\', '\.script_splitter\')

function Get-ProjectTextFiles {
    param([string]$Root)
    Get-ChildItem -Path $Root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object {
            $rel = $_.FullName.Substring($Root.Length).Replace('\', '/')
            foreach ($skip in ($SKIP_DIRS + $FROZEN_DIRS)) {
                if ($rel -like "*$skip*") { return $false }
            }
            return ($TEXT_EXTENSIONS -contains $_.Extension.ToLower())
        }
}

$root = Get-ProjectRoot
if (-not $MapFile) { $MapFile = Join-Path $PSScriptRoot 'path_map.tsv' }
if (-not (Test-Path $MapFile)) { throw "找不到映射文件: $MapFile" }

$map = Read-PathMap -File $MapFile
Write-Host ("[refactor] 项目根: {0}" -f $root)
Write-Host ("[refactor] 映射条目: {0}（模式: {1}）" -f $map.Count, ($(if ($Apply) { 'APPLY' } else { 'DRY-RUN' })))

# ---------------------------------------------------------------- 1. 校验映射
$missing = @()
$dups = @{}
foreach ($m in $map) {
    $src = Join-Path $root $m.Old
    if (-not (Test-Path $src)) { $missing += $m.Old }
    if ($dups.ContainsKey($m.New)) { $dups[$m.New] += @($m.Old) } else { $dups[$m.New] = @($m.Old) }
}
if ($missing.Count -gt 0) {
    Write-Host "[refactor] 警告：以下源文件不存在，将被跳过：" -ForegroundColor Yellow
    $missing | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
}
$conflicts = $dups.GetEnumerator() | Where-Object { $_.Value.Count -gt 1 }
if ($conflicts) {
    Write-Host "[refactor] 错误：多个源文件映射到同一目标：" -ForegroundColor Red
    foreach ($c in $conflicts) { Write-Host ("    {0} <= {1}" -f $c.Key, ($c.Value -join ', ')) -ForegroundColor Red }
    throw "映射冲突，未做任何改动"
}

# 目标目录占用检查（目标已存在，且它也不是"本次要移动的源" -> 真冲突）
$srcSet = @{}
foreach ($m in $map) { $srcSet[$m.Old] = $true }
foreach ($m in $map) {
    $dst = Join-Path $root $m.New
    # 注意：必须同时检查源是否存在——上次中断后源已移走时，目标存在属于"已完成的迁移"，
    # 不该判冲突，否则脚本无法从半途失败中恢复（配合下面 2. 的"已迁移跳过"逻辑）。
    if ((Test-Path $dst) -and -not $srcSet.ContainsKey($m.New) -and (Test-Path (Join-Path $root $m.Old))) {
        Write-Host ("[refactor] 错误：目标已存在 {0}" -f $m.New) -ForegroundColor Red
        throw "目标路径被占用，未做任何改动"
    }
}

# ---------------------------------------------------------------- 2. 迁移文件
$moved = [System.Collections.Generic.List[object]]::new()
foreach ($m in $map) {
    $src = Join-Path $root $m.Old
    if (-not (Test-Path $src)) { continue }
    $dst = Join-Path $root $m.New
    if (-not $Apply) {
        Write-Host ("  mv {0} -> {1}" -f $m.Old, $m.New)
        $moved.Add($m)
        continue
    }
    $dstDir = Split-Path -Parent $dst
    if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
    # 就地不动：旧路径 == 新路径时跳过。git mv 对"源目标同一"会报
    # "can not move directory into itself"，必须先拦掉判断。
    if ($m.Old -eq $m.New) {
        $moved.Add($m)
        continue
    }
    # git mv 保留历史；若文件未入版本库则退化为普通移动
    $tracked = $false
    try {
        $tracked = ((& git -C $root ls-files --error-unmatch -- $m.Old 2>$null) -ne $null)
    } catch { $tracked = $false }
    if ($tracked) {
        & git -C $root mv -- $m.Old $m.New 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw ("git mv 失败: {0} -> {1}" -f $m.Old, $m.New) }
    } else {
        Move-Item -LiteralPath $src -Destination $dst
    }
    $moved.Add($m)
    Write-Host ("  mv {0} -> {1}" -f $m.Old, $m.New)
}

# ---------------------------------------------------------------- 3. 重写引用
# 注意：用纯字面量替换（不解析正则是为了速度与安全），路径前后允许出现引号/括号等
$rewriteStats = [ordered]@{}
foreach ($m in $moved) {
    $rewriteStats[("res://" + $m.Old)] = ("res://" + $m.New)
}

$touchedFiles = 0
$touchedRefs = 0
foreach ($f in Get-ProjectTextFiles -Root $root) {
    $text = [System.IO.File]::ReadAllText($f.FullName)
    $orig = $text
    $hits = 0
    foreach ($pair in $rewriteStats.GetEnumerator()) {
        if ($text.Contains($pair.Key)) {
            $hits += ([regex]::Matches($text, [regex]::Escape($pair.Key))).Count
            $text = $text.Replace($pair.Key, $pair.Value)
        }
    }
    if ($hits -gt 0) {
        $touchedFiles++
        $touchedRefs += $hits
        if ($Apply) {
            # 保持原编码（全部为 UTF-8 无 BOM），不改变换行符
            [System.IO.File]::WriteAllText($f.FullName, $text, (New-Object System.Text.UTF8Encoding($false)))
        }
    }
}
Write-Host ("[refactor] 引用改写：涉及 {0} 个文件，共 {1} 处" -f $touchedFiles, $touchedRefs)

# ---------------------------------------------------------------- 4. 未命中引用检查
$knownNew = @{}
foreach ($m in $map) { $knownNew["res://" + $m.New] = $true }
$dangling = @{}
foreach ($f in Get-ProjectTextFiles -Root $root) {
    $text = [System.IO.File]::ReadAllText($f.FullName)
    foreach ($mm in [regex]::Matches($text, 'res://[^"\s\)]+\.gd')) {
        $p = $mm.Value
        if ($p -match '\.(md)$') { continue }
        $rel = $p.Substring(6)
        if (-not (Test-Path (Join-Path $root $rel))) {
            if (-not $dangling.ContainsKey($p)) { $dangling[$p] = @() }
            $dangling[$p] += $f.FullName.Substring($root.Length + 1)
        }
    }
}
if ($dangling.Count -gt 0) {
    Write-Host "[refactor] 警告：以下 res:// 引用指向不存在的文件（迁移前就可能有，需人工核对）：" -ForegroundColor Yellow
    foreach ($k in ($dangling.Keys | Sort-Object)) {
        Write-Host ("    {0}  <- {1}" -f $k, (($dangling[$k] | Select-Object -Unique) -join ', ')) -ForegroundColor Yellow
    }
}

Write-Host ("[refactor] 完成（{0}）" -f ($(if ($Apply) { '已执行' } else { 'dry-run，未改动任何文件' })))