---
trigger: always_on
---
# 测试执行规范

项目根：`F:\godot\无限地图`。Godot：`G:\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe`
（脚本会自己找，找到就交给它，不用手写路径）。

## 改完功能就跑测试（默认动作）

每改一处功能，就跑改动相关的那几个测试文件。**统一走脚本**，不要手搓 godot 命令行：

```powershell
cd F:\godot\无限地图
powershell -NoProfile -ExecutionPolicy Bypass -File tools\gut_run\run_tests.ps1 -Test 用例名1,用例名2
```

- `-Test`：测试文件名（可省略 `test_` 前缀），逗号分隔，支持模糊匹配（`-Test io_` 跑所有 io_*）
- `-ShowList`：列出所有用例 + 每个用例依赖哪个存档，用来挑要跑哪些
- `-Timeout <秒>`：单文件超时（默认 180），超时会被杀掉并记 `TIMEOUT`，不会挂住
- `-All`：全量。**很慢（十几分钟）**，只在发版前或用户明确要求时跑
- `-Clean`：清掉测试遗留的临时文件后再跑

脚本会：把 `test/data/saves/`（项目里的存档副本）同步到可写沙箱 `test/data/saves_sandbox/`
→ 设 `DSH_TEST_SAVE_DIR=res://test/data/saves_sandbox/` → 逐个文件跑 GUT → 打印
`[PASS]/[FAIL]/[TIMEOUT]` 摘要 → 删掉本次测试新写出来的文件（样本存档不动）。

### 存档约定

- 测试**只读** `test/data/saves/` 里的样本：一律用 `SWTestEnv.save_path("名字", ".swcir")`
  取路径，**不要写死 `user://saves/...`**（那会把玩家真实存档当测试数据读写）。
- 测试**只写**沙箱 `test/data/saves_sandbox/`：跑完由脚本清理，不会流回样本目录。
- 要新增测试数据：把存档文件拷进 `test/data/saves/` 即可，`.swcir` 会自动同步进沙箱。

## 跑法细节（脚本出问题时才需要）

```powershell
& 'G:\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe' --headless --path 'F:\godot\无限地图' `
  -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix=test_xxx -gexit
```

- 退出码不可信（全过也常返回 1），要看输出里的 `Totals / Passing Tests / Failing Tests`
- `-gprefix=` 传测试文件名前缀（不带 `.gd`），只跑那一个文件
- 不要用 `-gtest=`：会被 `.gutconfig.json` 的 `dirs` 覆盖成跑全量
- 不要加 `-gsuffix=.gd`：报 Unknown arguments
- PowerShell 下不能用 `&&` 串联
- GUT 报 `does not extend GutTest` / `Nothing did anything` 时，几乎总是**解析错误**，
  真错误在 stderr：`SCRIPT ERROR: Parse Error: ... (res://...:N)`

## 排查用临时探针

需要现场数据时写 `test/circuit/_tmp_<主题>_probe.gd`（继承 GutTest，用
`circuit_test_harness.gd` 拉起场景）。**用完必须删掉 `.gd` 与 `.gd.uid`**，不要留在仓库里。

优先用小存档（`ledbug2`）做探针载体；确需大存档时只加载一次，在一个用例里跑完全部断言。

### 打印语句的坑

- `print()` 在 GUT 里会混进用例输出，**调试完必须删干净**（`grep DBG` / `grep PROBE` 自查）。
- 想读某个对象的属性用 `obj.get("名字")`；`obj.has("名字")` 是**调对象的 has 方法**，会抛
  `Invalid call. Nonexistent function 'has'` 并被记成用例的 `Unexpected Errors`（踩过两次）。
- 读写 `.gd` 文件：**用 edit 工具改**。PowerShell 的 `.Replace()` 遇到 CRLF/LF 混排会静默
  返回原文（不报错），批量改完一定要 `grep` 复查；整文件重写必须保留 UTF-8 BOM，否则 PS5.1
  按 GBK 读，中文注释乱码还会破坏引号配对。

## 已知环境噪声（不算失败）

- headless 无渲染设备：`GPU 引擎不可用` / `RD 不可用` → 用例里用 `pending()`，不要 `fail_test`
- `sw_expr_eval_asan.gdextension` 加载失败
- 控制台中文 GBK 乱码：搜日志时用 ASCII 关键字，不要用中文 pattern
- 测试日志：`%TEMP%\gut_run_test_<用例名>.log`