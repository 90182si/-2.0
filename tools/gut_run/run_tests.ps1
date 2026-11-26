<#
.SYNOPSIS
  GUT 单元测试统一入口：准备测试存档（镜像 + 沙箱）+ 跑测试 + 打印摘要。

.DESCRIPTION
  项目里依赖存档的用例都用项目内路径：
    res://test/data/saves/      只读存档样本（随 git 提交，测试只读不写）
    res://test/data/saves_sandbox/  沙箱目录（测试可写；.swcir 由 saves/ 复制而来）
  user://saves 只在镜像模式下作为兼容兜底使用。

  三种模式（默认 sandbox，可用 -Mode 强制）：
    sandbox : 测试读环境变量 DSH_TEST_SAVE_DIR 指向项目内沙箱 test/data/saves_sandbox（推荐，隔离最干净）
    mirror  : 把 test/data/saves 镜像进 user://saves，测试仍用 user://saves（沙箱不可用时兜底）
    user    : 直接用 user://saves 里已有的存档（写操作可能静默失败）
  测试侧统一用 SWTestEnv.saves_dir()（见 test/circuit/sw_test_env.gd）取存档根目录。

.PARAMETER Test
  测试文件名（不带 test_ 前缀也可以），例如 read_write_roundtrip、test_clock_hz。
  支持逗号分隔多个，也支持 -Test a,b 或 a b。

.PARAMETER All
  跑全部用例（很慢，只在明确要求回归时用）。

.PARAMETER Exclude
  全量模式下排除的测试名（可多个）。

.PARAMETER Godot
  Godot 控制台版可执行文件路径，默认自动探测。

.PARAMETER Mode
  sandbox | mirror | user | auto（默认 auto）。

.PARAMETER Clean
  跑完后清理测试产生的临时存档/临时文件。

.PARAMETER ShowList
  只列出测试文件及其存档依赖，不运行。（别名 -l；注意不要写 -List，会和
  PowerShell 的通用参数解析撞车。）

.PARAMETER Timeout
  单个测试文件的看门狗秒数，默认 180。headless 下有些用例会卡在引擎错误对话框上
  永不返回（不是断言失败），超时会杀掉进程并记为 TIMEOUT。

.EXAMPLE
  pwsh -File tools/gut_run/run_tests.ps1 read_write_roundtrip

.EXAMPLE
  pwsh -File tools/gut_run/run_tests.ps1 clock_hz,io_clock_hz -Clean
#>
param(
	[Parameter(Position = 0)]
	[string[]]$Test = @(),
	[switch]$All,
	[string[]]$Exclude = @(),
	[string]$Godot = '',
	[ValidateSet('auto', 'sandbox', 'mirror', 'user')]
	[string]$Mode = 'auto',
	[switch]$Clean,
	[Alias('l')]
	[switch]$ShowList,
	[int]$Timeout = 180
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$DataSaves   = Join-Path $ProjectRoot 'test\data\saves'
$SandboxSaves = Join-Path $ProjectRoot 'test\data\saves_sandbox'
$UserDir     = Join-Path $env:APPDATA 'Godot\app_userdata\无限地图'
$UserSaves   = Join-Path $UserDir 'saves'

function Find-Godot {
	if ($Godot -ne '') {
		if (Test-Path $Godot) { return $Godot }
		throw "指定的 Godot 不存在: $Godot"
	}
	$candidates = @(
		'G:\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe',
		'K:\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe',
		'C:\Godot\Godot_v4.7.2-stable_win64_console.exe'
	)
	foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
	throw '找不到 Godot 4.7.2 控制台版，请用 -Godot 指定路径'
}

# ---------- 存档准备 ----------

# 项目内沙箱：test/data/saves_sandbox 与 test/data/saves 保持一致（只同步大存档里的
# 测试常用样本，.swcir 全量）。测试文件（_ 前缀）不进沙箱。
function Update-Sandbox {
	if (-not (Test-Path $SandboxSaves)) { New-Item -ItemType Directory -Force $SandboxSaves | Out-Null }
	if (-not (Test-Path $DataSaves)) { return }
	$files = Get-ChildItem $DataSaves -File
	$copied = 0
	foreach ($f in $files) {
		if ($f.Name.StartsWith('_')) { continue }
		$dst = Join-Path $SandboxSaves $f.Name
		$need = $true
		if (Test-Path $dst) {
			$d = Get-Item $dst
			$need = ($d.Length -ne $f.Length)
		}
		if ($need) { Copy-Item $f.FullName $dst -Force; $copied++ }
	}
	Write-Host ("[沙箱] test/data/saves_sandbox 就绪（{0} 个文件，本次补 {1}）" -f (Get-ChildItem $SandboxSaves -File | Measure-Object).Count, $copied)
}

function Invoke-Mirror {
	if (-not (Test-Path $DataSaves)) {
		Write-Host "[镜像] 未找到 $DataSaves，跳过" -ForegroundColor Yellow
		return $false
	}
	if (-not (Test-Path $UserSaves)) { New-Item -ItemType Directory -Force $UserSaves | Out-Null }
	$files = Get-ChildItem $DataSaves -File
	$copied = 0
	foreach ($f in $files) {
		$dst = Join-Path $UserSaves $f.Name
		$need = $true
		if (Test-Path $dst) {
			$d = Get-Item $dst
			$need = ($d.Length -ne $f.Length) -or ($d.LastWriteTimeUtc -lt $f.LastWriteTimeUtc)
		}
		if ($need) {
			Copy-Item $f.FullName $dst -Force
			$copied++
		}
	}
	Write-Host ("[镜像] test/data/saves -> user://saves : {0} 个文件（本次复制 {1}）" -f $files.Count, $copied)
	return $true
}

function Test-Snapshot {
	param([string]$Dir)

	# 记录目录内每个文件的大小/时间，用于跑完后找出「测试新写/改动」的文件
	$map = @{}
	if (-not (Test-Path $Dir)) { return $map }
	foreach ($f in Get-ChildItem $Dir -File) { $map[$f.Name] = "$($f.Length)|$($f.LastWriteTimeUtc.Ticks)" }
	return $map
}

function Remove-TestLeftovers {
	param([string]$Dir, [hashtable]$Before)

	# 只删「跑测试之前不存在、跑完后出现」的文件；镜像进来的样本文件一律保留
	if (-not (Test-Path $Dir) -or $null -eq $Before) { return 0 }
	$n = 0
	foreach ($f in Get-ChildItem $Dir -File) {
		if (-not $Before.ContainsKey($f.Name)) {
			Remove-Item $f.FullName -Force
			$n++
		}
	}
	return $n
}

# ---------- 用例选择 ----------

function Get-TestFiles {
	$files = Get-ChildItem (Join-Path $ProjectRoot 'test') -Recurse -File -Filter 'test_*.gd'
	if (-not $All -and $Test.Count -eq 0) { return @() }
	if ($Test.Count -gt 0) {
		$picked = @()
		foreach ($t in $Test) {
			foreach ($one in ($t -split '[,;]')) {
				$tn = $one.Trim()
				if ($tn -eq '') { continue }
				if (-not $tn.StartsWith('test_')) { $tn = 'test_' + $tn }
				if (-not $tn.EndsWith('.gd')) { $tn += '.gd' }
				$hit = $files | Where-Object { $_.Name -eq $tn }
				if (-not $hit) { $hit = $files | Where-Object { $_.Name -like "*$tn*" } }
				if (-not $hit) { throw "找不到测试文件: $one" }
				$picked += $hit
			}
		}
		$files = @($picked | Sort-Object FullName -Unique)
	}
	if ($Exclude.Count -gt 0) {
		$files = $files | Where-Object { $ex = $_; -not ($Exclude | Where-Object { $ex.Name -like "*$_*" }) }
	}
	return @($files)
}

function Get-SaveDeps {
	param([string]$Path)
	$text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
	$deps = @()
	foreach ($m in [regex]::Matches($text, 'const\s+\w*SAVE\w*\s*:?=\s*"([^"]*)"')) { $deps += $m.Groups[1].Value }
	foreach ($m in [regex]::Matches($text, 'load_save\("([^"]*)"\)')) { $deps += $m.Groups[1].Value }
	foreach ($m in [regex]::Matches($text, 'saves/([^\s"]+\.(?:json|swcir|png))')) { $deps += $m.Groups[1].Value }
	return $deps | Sort-Object -Unique
}

$godot = Find-Godot

if ($ShowList) {
	foreach ($f in Get-ChildItem -Path (Join-Path $ProjectRoot 'test') -Recurse -File -Filter 'test_*.gd' | Sort-Object Name) {
		$deps = Get-SaveDeps $f.FullName
		$state = if ($deps.Count -eq 0) { '-' } else { $deps -join ', ' }
		'{0,-34} {1}' -f $f.Name, $state
	}
	exit 0
}

$files = Get-TestFiles
if ($files.Count -eq 0) {
	Write-Host '未指定测试：用 -Test <名字> 指定单个/多个用例，或 -All 跑全量。' -ForegroundColor Yellow
	Write-Host '存档样本目录: test/data/saves（只读）/ test/data/saves_sandbox（可写沙箱）'
	exit 0
}

# ---------- 说明模式 ----------

# auto：优先项目内沙箱（隔离干净、不碰玩家存档）；需要外部工具配合时才退回 mirror/user
$effective = $Mode
if ($effective -eq 'auto') { $effective = 'sandbox' }

if ($effective -eq 'mirror') { Invoke-Mirror | Out-Null }
if ($effective -eq 'sandbox') { Update-Sandbox }

$SaveRoot = switch ($effective) {
	'sandbox' { $SandboxSaves }
	'mirror'  { $UserSaves }
	default   { $UserSaves }
}
$before = Test-Snapshot $SaveRoot
$env:DSH_TEST_SAVE_DIR = ('res://' + $SaveRoot.Substring($ProjectRoot.Length + 1).Replace('\', '/')) + '/'
Write-Host ("[模式] {0}  存档根 = {1}" -f $effective, $env:DSH_TEST_SAVE_DIR)

# ---------- 跑测试 ----------

$fail = @()
$totalAsserts = 0
foreach ($f in $files) {
	$prefix = $f.BaseName
	$dir = 'res://' + ($f.DirectoryName.Substring($ProjectRoot.Length + 1).Replace('\', '/'))
	Write-Host ''
	Write-Host ("===== {0} =====" -f $f.Name) -ForegroundColor Cyan
	$sw = [System.Diagnostics.Stopwatch]::StartNew()
	# 用临时文件接 stdout/stderr（PS5.1 的异步事件回调不可靠，ReadToEnd 又会阻塞看门狗）
	$logFile = Join-Path $env:TEMP ("gut_run_{0}.log" -f $prefix)
	$outFile = Join-Path $env:TEMP ("gut_run_{0}.out" -f $prefix)
	$errFile = Join-Path $env:TEMP ("gut_run_{0}.err" -f $prefix)
	$psi = New-Object System.Diagnostics.ProcessStartInfo
	# 交给 cmd 做重定向：Godot 的控制台输出在 PS5.1 里既不能直接 2>&1，异步回调也不可靠。
	# 超时直接 Kill 掉 cmd 的整棵进程树，否则 Godot 子进程会变成孤儿继续占 CPU。
	$psi.FileName = 'cmd.exe'
	$psi.Arguments = ('/c ""{0}" --headless --path "{1}" -s addons/gut/gut_cmdln.gd -gdir={2} -gprefix={3} -gexit > "{4}" 2> "{5}""' -f $godot, $ProjectRoot, $dir, $prefix, $outFile, $errFile)
	$psi.UseShellExecute = $false
	$psi.RedirectStandardOutput = $false
	$psi.RedirectStandardError = $false
	$psi.CreateNoWindow = $true
	$proc = New-Object System.Diagnostics.Process
	$proc.StartInfo = $psi
	$proc.Start() | Out-Null
	$timedOut = $false
	if (-not $proc.WaitForExit($Timeout * 1000)) {
		$timedOut = $true
		try {
			$taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
			& $taskkill /PID $proc.Id /T /F | Out-Null
		} catch { }
		try { $proc.Kill() } catch { }
		[void]$proc.WaitForExit(10000)
	}
	$sw.Stop()
	$logOut = ''
	$logErr = ''
	try { $logOut = [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8) } catch { }
	try { $logErr = [System.IO.File]::ReadAllText($errFile, [System.Text.Encoding]::UTF8) } catch { }
	Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
	$text = (($logOut + "`n" + $logErr) -replace "`e\[[0-9;]*m", '')
	[System.IO.File]::WriteAllText($logFile, $text, (New-Object System.Text.UTF8Encoding($false)))
	$tests = 0; $passing = 0; $failing = 0; $pending = 0; $asserts = 0
	if ($text -match '(?m)^Tests\s+(\d+)')            { $tests = [int]$Matches[1] }
	if ($text -match '(?m)^Passing Tests\s+(\d+)')    { $passing = [int]$Matches[1] }
	if ($text -match '(?m)^Failing Tests\s+(\d+)')    { $failing = [int]$Matches[1] }
	if ($text -match '(?m)^Pending\s+(\d+)')          { $pending = [int]$Matches[1] }
	if ($text -match '(?m)^Asserts\s+(\d+)')          { $asserts = [int]$Matches[1] }
	$totalAsserts += $asserts
	$scriptErr = $text -match 'SCRIPT ERROR|Parse Error|Failed to load script'
	if ($timedOut) {
		$status = 'TIMEOUT'
	} elseif ($failing -gt 0 -or $scriptErr -or $tests -eq 0) {
		$status = 'FAIL'
	} else {
		$status = 'PASS'
	}
	if ($status -ne 'PASS') { $fail += ("{0}({1})" -f $f.Name, $status) }
	$color = if ($status -eq 'PASS') { 'Green' } else { 'Red' }
	Write-Host ("[{0}] 用例 {1} 通过 {2} 失败 {3} 待定 {4} 断言 {5} 用时 {6:N1}s" -f $status, $tests, $passing, $failing, $pending, $asserts, $sw.Elapsed.TotalSeconds) -ForegroundColor $color
	if ($timedOut) {
		Write-Host ("    超过 {0}s 看门狗上限，已杀掉（headless 卡死通常是引擎错误对话框）" -f $Timeout) -ForegroundColor Red
	}
	if ($status -ne 'PASS') {
		$text -split "`n" | Where-Object { $_ -match 'Failed|SCRIPT ERROR|Parse Error|^\s*\* ' } | Select-Object -First 25 | ForEach-Object { '    ' + $_.TrimEnd() }
	}
}

if ($effective -eq 'sandbox') {
	$n = Remove-TestLeftovers -Dir $SaveRoot -Before $before
	if ($n -gt 0) { Write-Host ("[沙箱] 清理本次测试新产生的文件 {0} 个（样本存档保留）" -f $n) }
}
if ($Clean) {
	Get-ChildItem $UserDir -Filter '_*' -File -ErrorAction SilentlyContinue | ForEach-Object {
		if ($_.Name -match '^_(cpu_probe|del|test_|tmp_|split_scene|probe)') { Remove-Item $_.FullName -Force }
	}
}

Write-Host ''
Write-Host '================ 汇总 ================'
Write-Host ("共 {0} 个文件，失败 {1} 个，断言合计 {2}" -f $files.Count, $fail.Count, $totalAsserts)
if ($fail.Count -gt 0) {
	Write-Host ('失败: ' + ($fail -join ', ')) -ForegroundColor Red
	exit 1
}
Write-Host '全部通过' -ForegroundColor Green
exit 0