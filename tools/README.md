# 工具与测试数据目录

## gut_run/ —— 一键跑单元测试

```powershell
cd F:\godot\无限地图
powershell -NoProfile -ExecutionPolicy Bypass -File tools\gut_run\run_tests.ps1 -Test 用例名1,用例名2
```

| 参数 | 作用 |
| --- | --- |
| `-Test` | 测试文件名（可省 `test_` 前缀），逗号分隔，支持模糊匹配（`-Test io_`） |
| `-ShowList` | 列出所有用例 + 各自依赖的存档 |
| `-Timeout` | 单文件超时秒数（默认 180），超时杀进程树并记 `TIMEOUT` |
| `-All` | 全量（约 9 分钟，发版前才跑） |
| `-Clean` | 先清测试遗留临时文件 |
| `-Mode` | `sandbox`（默认）/ `user` / `mirror` |

脚本做的事：同步 `test/data/saves` → `test/data/saves_sandbox`，设
`DSH_TEST_SAVE_DIR=res://test/data/saves_sandbox/`，逐文件起 godot headless 跑 GUT，
解析 `Totals` 打印摘要，删掉本次新写出的文件。每个文件的日志在
`%TEMP%\gut_run_test_<用例名>.log`。

**改完功能就跑一次改动相关的测试**，红了不许放着。详见 `.qoder/rules/testing.md`
与 `test/TEST_REPORT.md`。

## 测试数据

`test/data/saves/`：存档样本（只读）。测试用它当输入，新增测试数据往这里拷。
`test/data/saves_sandbox/`：可写沙箱，由脚本同步与清理。

测试里取路径一律用 `test/circuit/sw_test_env.gd` 的
`SWTestEnv.save_path("名字", ".swcir")`，不要写死 `user://saves/...`。
注意 `save_path()` 不能在 `const` 里调用，要写 `var X: String = SWTestEnv.save_path(...)`。