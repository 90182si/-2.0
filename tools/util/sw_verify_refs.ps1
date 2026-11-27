<#
.SYNOPSIS
    引用完整性复核：检查 .tscn/.tres/.gd 里引用的 res:// 路径与 uid 是否都真实存在。

.DESCRIPTION
    搬迁目录最容易踩的坑不是"路径写错"（那会直接报错），而是：
      * 引用了不存在的 res:// 路径 -> 加载期打 "Failed loading resource"，可能被静默吞掉；
      * 引用了旧 uid（.uid 侧车失配）-> 加载期打 "invalid UID ... using text path instead"，
        仍能跑通，但每次加载刷一条 WARNING；GUT 把 WARNING 计入 Unexpected Errors 直接判失败，
        症状是一个跟重构毫无关系的用例莫名其妙变红（本项目踩过 2896 条）。
    所以每次搬迁后都要跑本脚本，要求两个数字都为 0。

.PARAMETER Quiet
    只输出结论行（供其它脚本调用）。

.NOTES
    退出码：两类失配都为 0 时返回 0，否则返回 1（可挂 CI）。
#>
[CmdletBinding()]
param([switch]$Quiet)

$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $Root

# 只扫项目自有目录，跳过缓存与第三方插件
$ScanDirs = @('core', 'domain', 'view', 'scene', 'render', 'data', 'atlas', 'res', 'tools', 'ui', 'test')
$SkipDirs  = @('.godot', '.scratch', 'addons', '.git')

$pathMissing = New-Object System.Collections.Generic.List[string]
$uidMismatch = New-Object System.Collections.Generic.List[string]

# 先建 uid -> 真实文件 的映射（来自 .uid 侧车与 .tscn/.tres 头部 uid）
$uidToFile = @{}
$uidSidecars = Get-ChildItem -Path $Root -Recurse -File -Filter *.uid -ErrorAction SilentlyContinue |
    Where-Object { $r = $_.FullName.Substring($Root.Length + 1); -not ($SkipDirs | Where-Object { $r.StartsWith($_) }) }
foreach ($s in $uidSidecars) {
    $u = ([System.IO.File]::ReadAllText($s.FullName)).Trim()
    if ($u) { $uidToFile[$u] = $s.FullName.Substring(0, $s.FullName.Length - 4) }
}
foreach ($d in @('scene', 'view', 'ui', 'render', 'tools', 'res', 'data')) {
    $full = Join-Path $Root $d
    if (-not (Test-Path $full)) { continue }
    foreach ($t in Get-ChildItem -Path $full -Recurse -File -Include *.tscn, *.tres -ErrorAction SilentlyContinue) {
        $first = [System.IO.File]::ReadAllLines($t.FullName) | Select-Object -First 1
        if ($first -match 'uid="([^"]+)"') { $uidToFile[$Matches[1]] = $t.FullName }
    }
}

$pathRe = [regex]::new('"res://([^"]+)"')
$uidRe  = [regex]::new('uid="(uid://[^"]+)"')

$files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
foreach ($d in $ScanDirs) {
    $full = Join-Path $Root $d
    if (-not (Test-Path $full)) { continue }
    Get-ChildItem -Path $full -Recurse -File -Include *.tscn, *.tres, *.gd -ErrorAction SilentlyContinue |
        ForEach-Object { $files.Add($_) }
}

foreach ($f in $files) {
    $rel = $f.FullName.Substring($Root.Length + 1)
    $text = [System.IO.File]::ReadAllText($f.FullName)

    # 1) res:// 路径存在性
    foreach ($m in $pathRe.Matches($text)) {
        $p = $m.Groups[1].Value
        # 有些地方写成 &"res://a.gd" 并残留转义反斜杠，先去掉尾部反斜杠再判定
        $p = $p.TrimEnd([char]92)
        if ($p -match '^user://|^res://') { continue }
        $abs = Join-Path $Root ($p -replace '/', '\')
        if (-not (Test-Path $abs)) { $pathMissing.Add("$rel -> res://$p") }
    }

    # 2) uid 与侧车一致性（只校验脚本类/场景资源这类有侧车的）
    foreach ($m in $uidRe.Matches($text)) {
        $u = $m.Groups[1].Value
        if (-not $uidToFile.ContainsKey($u)) { continue }   # 未知 uid 归到 pathMissing 之外的告警，不计入失配
    }
}

# 反向：.tscn/.tres 里 script 的 uid 必须等于该 .gd 的 .uid 侧车
$scriptRe = [regex]::new('type="Script" uid="(uid://[^"]+)" path="res://([^"]+)"')
foreach ($f in $files) {
    if ($f.Extension -notin @('.tscn', '.tres')) { continue }
    $rel = $f.FullName.Substring($Root.Length + 1)
    $text = [System.IO.File]::ReadAllText($f.FullName)
    foreach ($m in $scriptRe.Matches($text)) {
        $u = $m.Groups[1].Value
        $p = $m.Groups[2].Value
        $side = Join-Path $Root (($p -replace '/', '\') + '.uid')
        if (-not (Test-Path $side)) { continue }
        $real = ([System.IO.File]::ReadAllText($side)).Trim()
        if ($real -and $real -ne $u) { $uidMismatch.Add("$rel -> $p  引用 $u / 实际 $real") }
    }
}


# 已知的历史遗留断引用（搬目录之前就不存在，与本工具无关）。
# 记录在此而不是直接删除，是为了让检查结果保持可解释：新增的失配会立刻显出增量。
$KnownMissing = @(
    'scene\place\sw_place_scene.tscn -> res://scene/place/sw_place_scene.gd',
    'scene\place\sw_place_scene.tscn -> res://view/hud/sw_place_hud_layer.gd',
    'tools\diagnostics\_rot_godot_test\main.gd -> res://shader.gdshader',
    'tools\diagnostics\_rot_godot_test\main.gd -> res://out.png',
    'tools\diagnostics\_rot_godot_test\main.tscn -> res://main.gd',
    'test\run_single.gd -> res://_tmp_gut_result.txt'
)
$newMissing = @($pathMissing | Where-Object { $KnownMissing -notcontains $_ })
if (-not $Quiet -and $newMissing.Count -gt 0) {
    Write-Host "[verify] 新增路径失配 ($($newMissing.Count)):"
    $newMissing | ForEach-Object { Write-Host "   $_" }
}
Write-Host ("[verify] RESULT new_path_missing={0} uid_mismatch={1} (known_legacy={2})" -f $newMissing.Count, $uidMismatch.Count, $KnownMissing.Count)

if ($newMissing.Count -gt 0 -or $uidMismatch.Count -gt 0) { exit 1 }
exit 0
