# 回归判定方法

> 重构期间唯一可信的"没改坏东西"证据。本文记录判据怎么建、怎么比，
> 以及 2026-11 这次重构中踩到的坑（**旧判据文件不可信**）。

## 1. 为什么需要同条件对照

项目有 500+ 个 GUT 用例，其中相当一部分：

- 依赖 `user://saves` 下的存档文件（会读到**玩家真实存档**）；
- 依赖 `SWStyleTexture` / `SWSignalTexture` 这类进程级单例；
- 依赖全局静态状态（`SwCommon.evalEpoch`、`SWObjectPool`、`SwDefine.tc_sim_enabled`）；
- 受 GUT 的脚本实例化顺序影响（`addons/gut/collected_script.gd:44` 里
  `func get_new(): var inst = load_script().new()` 会把清单里**全部**测试脚本
  都实例化一次）。

因此**绝对数字（Passing/Failing）在两次运行之间天然会漂**。
唯一可靠的比较方式是：**同一次环境、同一个命令、同一份代码树**跑两遍，然后比
**唯一失败用例名集合**。

## 2. 正确做法

### 2.1 必须设置测试存档目录

```powershell
$env:DSH_TEST_SAVE_DIR = 'res://test/data/saves_sandbox/'
```

原因：`domain/entity/sw_entity_layer_system.gd` 的

```gdscript
const STATE_PATH: String = "user://saves/_robot_scene.json"
func load_state(path: String = STATE_PATH) -> int:
```

默认值直达用户目录，绕过 `SWTestEnv.saves_dir()`。
不设这个变量，`test_robot_scene.gd` 里的 `get_entity_count()` 会从 **126**
（玩家存档里 112 个 LED + 14 个主控）起算，计数类断言全红。

项目自带入口 `tools/gut_run/run_tests.ps1 -Mode sandbox` 会自动做这件事。

### 2.2 用 `git worktree` 拉一份干净的基线

```powershell
git worktree add -f .scratch\baseline_wt <BASELINE_COMMIT>
cd .scratch\baseline_wt
# 刷新缓存：连跑 3 次，前两次会有残余 Parse Error
for ($i=1; $i -le 3; $i++) { & $godot --headless --path . --editor --quit-after 600 }
# 跑全量
& $godot --headless --path . -s addons/gut/gut_cmdln.gd `
    -gdir=res://test -ginclude_subdirs -gexit 2>&1 |
    Out-File -Encoding utf8 ..\base_full.log
```

**不要用 `git stash` 搬运未提交改动来切换分支**——本项目曾因此一次性丢失全部
未提交文件（`git checkout -f` + `git clean -fd`）。要切基线先 commit 到临时分支。

### 2.3 提取唯一失败名

GUT 日志里同一个用例会出现**两种前缀**：

```
* test_xxx        ← 逐个文件执行段（含 [Failed] 行）
- test_xxx        ← 末尾的「N failing tests」汇总段（重复出现）
```

只认 `* ` 会漏掉汇总段的失败，只认 `- ` 会被汇总段的上下文噪音污染。
稳定做法：**逐行扫描，遇任一前缀记下"当前用例"，遇 `[Failed]` 就把当前用例记入集合**，
最后去重。

```powershell
function Get-FailedNames($path) {
    $c = [System.IO.File]::ReadAllText($path) -replace "`e\[[0-9;]*m", ''
    $lines = $c -split "`n"
    $cur = ''; $out = @{}
    foreach ($ln in $lines) {
        if ($ln -match '^\s*[\*\-] (test_\w+)') { $cur = $matches[1] }
        elseif ($ln -match '\[Failed\]' -and $cur -ne '') { $out[$cur] = 1 }
    }
    return @($out.Keys | Sort-Object)
}
```

### 2.4 做差集

```powershell
$new  = Compare-Object $base $now | Where-Object SideIndicator -eq '=>' | % InputObject
$gone = Compare-Object $base $now | Where-Object SideIndicator -eq '<=' | % InputObject
```

**判定标准：`$new` 必须为空**（或每一条都能证明是环境性/既有失败）。
`$gone` 不算功劳——消失的用例多半是时序抖动，不是修好了。

## 3. 本次重构踩的坑（重要教训）

`.scratch/fail_baseline.txt` 是一份 **263 条的失败名清单**，曾被当作全套差集的基准。
但它与真正干净的基线日志对不上：

| 来源 | Passing | Failing | 可提取的唯一失败名 |
| --- | --- | --- | --- |
| `.scratch/baseline.log`（早期一次带沙箱的全量） | 543 | 99 | **99** |
| `.scratch/nowA.log`（重构后全量，UID 未修） | 498 | 145 | 132 |
| `.scratch/fail_baseline.txt` | — | — | **263**（无法从任何一次运行复现） |

- 263 条里有 **176 条**在 `baseline.log` 中根本没有失败；
- `baseline.log` 中失败的 **12 条**（含 `test_save_roundtrip`、
  `test_persistence_roundtrip`、`test_scene_state_roundtrip_keeps_boxes`、
  `test_bitbatch_native_matches_gdscript`、`test_color_parity_cull_on_off`、
  `test_detection_real_not_subtracted`、`test_deterministic_across_runs`、
  `test_midrun_switch_parity`、`test_render_counter` 等）不在 263 条里。

**结论：判据文件与基线日志不是同一次运行的产物，263 条名单不可作为基准。**

### 最终做法：同条件重跑，跑赢一切争议

既然历史日志的存储条件不可考证，就**在 worktree 里拉出基线代码、用同一个
沙箱环境跑一遍**，拿两份「同条件」日志做差集：

```powershell
git worktree add -f .scratch\baseline_wt 6046702
# 在 worktree 里连跑 2~3 次编辑器刷新，把 .godot 缓存建干净
cd .scratch\baseline_wt
& $godot --headless --path . --editor --quit-after 600
$env:DSH_TEST_SAVE_DIR = 'res://test/data/saves_sandbox/'
& $godot --headless --path . -s addons/gut/gut_cmdln.gd `
    -gdir=res://test -ginclude_subdirs -gexit | Out-File -Encoding utf8 ..\base_full.log
```

本次实测结果：

| 日志 | Passing | Failing | 唯一失败名 |
| --- | --- | --- | --- |
| `.scratch/base_full.log`（6046702，同沙箱） | 575 | 65 | 64 |
| `.scratch/nowA.log`（重构后，UID 未修） | 498 | 145 | 132 |

差集 **NEW = 74**。这 74 条里绝大多数其实是 §5.1 的 UID 警告造成的假失败。
修好 57 处 UID 引用后：

| 日志 | Passing | Failing | 唯一失败名 | `invalid UID` 计数 |
| --- | --- | --- | --- | --- |
| `.scratch/base_full.log` | 575 | 65 | 64 | 0 |
| `.scratch/nowB.log`（重构后 + 修复 UID） | **589** | 53 | 54 | **0** |

差集 **NEW = 0 / GONE = 10** → 零回归，且通过数比基线还多 14 条
（说明模块化把一批顺序耦合的用例理顺了，但按判据**不算功劳**）。

### 一个典型的假阳性

`test_save_roundtrip`（`test/circuit/test_robot_led_mcu.gd:196`）失败：

```
[4] expected to equal [3]:  存档版本要升到 3（多了 leds/mcus）
    at line 201
```

因为 `domain/entity/sw_entity_layer_system.gd:3725` 返回
`{"version": 4, ...}`，而测试断言 `3`。

这**不是重构引入的**：在基线 commit 6046702 处

```powershell
git show 6046702:scene/entity/sw_entity_layer_system.gd | Select-String '"version"'
# → return {"version": 4, "robots": robots, "boxes": boxes, "leds": leds, "mcus": mcus}
git show 6046702:test/circuit/test_robot_led_mcu.gd | Select-String '存档版本'
# → assert_eq(int(data.get("version", 0)), 3, "存档版本要升到 3（多了 leds/mcus）")
```

代码与测试在基线处就已经不一致（存档格式演进到 v4，测试没跟着改）。

## 4. 单文件验证（改一个模块后的快速自检）

比全量快得多（约 100 秒），且不受跨文件顺序耦合影响：

```powershell
$env:DSH_TEST_SAVE_DIR = 'res://test/data/saves_sandbox/'
& $godot --headless --path . -s addons/gut/gut_cmdln.gd `
    -gdir=res://test/circuit -gprefix=test_robot_scene -gexit |
    Out-File -Encoding utf8 .scratch\rs.log
```

单个用例：把 `-gprefix=...` 换成 `-gunit_test_name=test_xxx`。

改完 `.gd` 后**必须**先刷新全局类缓存，否则新加的 `class_name` / `preload`
会报 `Failed to load script ... Compilation failed`：

```powershell
& $godot --headless --path . --editor --quit-after 600
```

## 5. 环境性失败的识别

以下几类失败**不是回归**，在基线里同样存在：

| 症状 | 原因 |
| --- | --- |
| `ERROR: [SWCirManager] 无法写入电路文件: user://saves/xxx.swcir (12)` | 沙箱禁止写 `user://saves`；GUT 把它计入 "Unexpected Errors" |
| `addons/yard/.../dynamic_table.gd:441 Parse Error: Preload file "uid://..." does not exist` | 第三方插件，不影响本项目代码 |

> **注意**：`ext_resource, invalid UID ... using text path instead` 这类警告
> **不属于**环境噪音，见 §5.1。它一度在本项目里变成 2896 条警告、
> 74 条新增失败，是真问题。

### 5.1 `.uid` 侧车失配（真实故障，必须修，不能当噪音）

Godot 4.4+ 为每个资源生成 `<文件>.uid` 侧车，`.tscn`/`.tres` 里则用
`uid="uid://xxx" path="res://..."` 引用。二者**必须一致**，否则每次加载
都会打印 `invalid UID ... using text path instead`，而 **GUT 把这条警告
计入 "Unexpected Errors"，直接判该用例失败**。

本项目在目录迁移时踩过这个坑：迁移提交 `9675686` 用 `git mv` 搬了文件并
**删掉旧 `.uid`**，编辑器随后为新路径重新生成了**不同的** UID，而所有
`.tscn` / `.tres` 里的引用还是旧值 —— 于是 15 个脚本、57 处引用全部失配。

自检 + 修复（用侧车真实值回写引用，这是权威方向）：

```powershell
# 1) 统计失配
$root = (Get-Location).Path
Get-ChildItem -Recurse -Include '*.tscn','*.tres' -File |
  Where-Object { $_.FullName -notmatch '\\\.scratch\\|\\\.godot\\|\\addons\\' } |
  ForEach-Object {
    $c = [System.IO.File]::ReadAllText($_.FullName)
    foreach ($m in [regex]::Matches($c, 'uid="(uid://[a-z0-9]+)"\s+path="(res://[^"]+)"')) {
      $u = $m.Groups[1].Value
      $side = (Join-Path $root ($m.Groups[2].Value.Substring(6) -replace '/','\')) + '.uid'
      if (Test-Path $side) {
        $a = [System.IO.File]::ReadAllText($side).Trim()
        if ($a -and $a -ne $u) { "$($_.Name): $u -> $a" }
      }
    }
  }

# 2) 回写（同样的遍历，把 $m.Value 里的 uid 换成 $a）
```

判定口径：**`invalid UID` 计数必须为 0**。跑完全量后可以直接量化：

```powershell
([regex]::Matches([System.IO.File]::ReadAllText('.scratch\nowB.log'), 'invalid UID')).Count
# 期望 0
```

识别方法：看失败信息里是不是只有 `ERROR:`/`WARNING:` 行而没有任何断言行；
或者对同一用例做一次基线单文件对照。

## 6. 一键对照脚本

见 `tools/util/sw_regression_diff.ps1`：给定两份 GUT 日志路径，输出
`NEW` / `GONE` / 交集大小，并在 `NEW` 非空时以退出码 1 结束，方便挂进 CI。