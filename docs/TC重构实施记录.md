# TC 风格电路模拟器重构 · 实施记录

按 `docs/TC风格电路模拟器重构指南.md` 完成四阶段（A/B/C/D）重构。
原则：**只换 Sim Core，编辑器/UI/存档尽量少动**；新内核与旧逐拍内核**并存灰度**，对拍零差异才默认开。

---

## 1. 新内核（`circuit/sim/tc/`，全部新增）

指南命名 → 本项目 `SWTC*` 前缀（沿用项目 `SW*` 惯例，避免与 `SWNet` 混淆）：

| 指南 | 文件 | 职责 |
|---|---|---|
| `SimNet` | `sw_tc_net.gd` | net 值 / 驱动表 / 扇出 / 单 pending 槽 / 翻转统计（环振周期） |
| `SimEventHeap` | `sw_tc_event_heap.gd` | 平铺数组二叉堆 `_time/_seq/_net/_value`，比较键 `(time,seq)`，`dump/load_dump` |
| `SimGate` | `sw_tc_gate.gd` | NOT/AND，固定 `delay=1`，`_last_out` 哨兵，`eval()` |
| `SimDff` | `sw_tc_dff.gd` | `d/clk/q/en/rst`，`sample()`（rst→0、en=0→q、否则 D） |
| `SimClock` | `sw_tc_clock.gd` | 预排周期事件，`half_period`，`schedule_next()` |
| `CircuitSim` | `sw_tc_sim.gd` | 主内核：拓扑编译 / 事件应用 / 两相沿 / 收敛 / 预算推进 / 快照 |
| §8 分析器 | `sw_tc_timing.gd` | 关键路径记忆化 DFS / 建立校验绿黄红 / 环振频率 |

### 核心规则（与指南一致）
- **整数 `sim_time`**，与帧率解耦，从不乘 delta。
- **门固定传播延迟**：输出变化排未来事件（`t+delay`），不立即写回；`out==_last_out` 直接 return（第一剪枝）。
- **寄存器两相提交**：沿上先全部采样 D（旧值），再统一 commit Q，Q 变化排**同刻**事件 → 同沿不穿透。
- **每 net 单 pending 槽**（惯性延迟）：新事件 ≥ 旧 pending 覆盖，早于则覆盖+计数 `early_overwrites`。
- **时钟是预排事件**，非 `sim_time+=delta`；频率由 `half_period` 反算（1 tick=5ns）。
- **线与多驱动**：net = AND(全部驱动提交值)，浮空=0（沿用项目既有语义，不引入 X 态）。
- **组合环允许存在**：如实振荡（`settle` 超限标红 + warning），环振是合法时钟源。

### 对指南的工程偏差（均有理由，写在脚本头注释）
1. `pop_min/peek_min` 返回四元组 `[t,net,v,seq]`，`_apply_event` 用 `pending_seq` 判惰性删除（指南只比 time/value 会误放被覆盖的毛刺）。
2. 早事件按**覆盖+计数**而非丢弃：本项目源/DFF `delay=0` 与门 `delay=1` 混合，早事件是合法惯性取消（纯门电路此分支不可达）。
3. apply 时按驱动提交值**重新归并** `_resolve(ni)`（多驱动 net 携带值可能过期；单驱动恒等）。
4. `settle` 用 `peek_min` 判沿边界（不 pop+push 回，避免 seq 重分配破坏同刻顺序）。
5. 每 net `clk_dffs` 替代 `clock.registers`（纹波：任意 net 可当 clk）。

### 主循环 API（指南 §5/§6）
- `settle(max_steps=100000)`：跑到下一时钟沿为止，超限标振荡 net。
- `run_until(t_end)` / `advance(dt)`：含沿照跑；空闲也流逝时间。
- `run_until_next_edge()`：单步到下一沿（无内部时钟退化为 settle）。
- `step_budget(max_events=5000, max_ms=4.0)`：双预算帧推进。
- **`advance_budget(dt, max_events, max_ms)`**（Phase D 新增）：倍速（sim-time 目标）× 双预算合合原语；预算只影响跑多久，不影响结果。
- **`step_frame(dt_sec, speed_target, ...)`**（Phase D 新增）：UI 倍速（仿真秒/真实秒）× 帧间隔 → tick 预算（1 tick=5ns）。
- `snapshot()/load_state()/reset()`；统计 `events_applied/pruned/stale/early_overwrites/gate_evals/gate_schedules/edges_sampled`。

---

## 2. 集成（灰度并存，默认关）

- `core/define/sw_define.gd`：新增 `var tc_sim_enabled: bool = false`（全局灰度旗标）。
- `circuit/sim/sw_circuit_bundle.gd`：`use_tc/tc` 字段 + TC 路由。
  - `setup_from_netlist` 按旗标启用；`tick()/tick_fast()` 顶部 `_tc_sync_flag()` **懒同步**（旗标变化下一拍自动换心，无需枚举活 bundle）。
  - `enable_tc(on)` **显式调用=钉住**（对拍参照/单 bundle 覆盖不被旗标回退）；`_set_tc` 不钉住。
  - 源双写（`set_input/set_source_level/write_input_bits`）；输出/寄存器查询走 TC；`prepare_beat` 在 TC 激活时返回 false（整包退慢路径）。
  - **切换状态搬运不倒带**：启用时 quiet setup + 全 net 基线直写 + 搬 Q/clk 相位 + `commit_all_initial()`（避免 t=0 假沿冲掉寄存器）；回退时把 TC 的 Q/clk/net 搬回旧 runtime。
  - 差分基线复刻旧内核良性 quirk：`_tc_prev_*` 只在 `_tc_tick_result()` 滚动，首拍全量报 changed。
- `layers/hud/sw_robot_hud_layer.gd`：
  - 时序面板 `CheckButton`（name=`TimingTcKernel`）切全局旗标。
  - `TimingTcReport` 标签：TC 激活时显示**关键路径 Q→Q 延迟 / 周期余量（绿黄红）/ 建立违例超出量 / 裸输入违例 / 环振频率**；按 bundle+tc 实例缓存，不每帧重算。
- `performance/sw_performance_monitor.gd`：
  - **性能面板也放了同一个开关**（`CheckButton` name=`TcKernelCheck`，紧跟 clk 频率滑条 `ClockHzRow` 正下方）——用户反馈「在性能面板没找到 TC 事件内核」，故补此位置。与时序面板共用全局旗标 `SwDefine.tc_sim_enabled`，两处勾选态经旗标在各自 `_process` 里双向同步（同值赋值不触发 toggled）。
- **倍速滑块 / 单步**：复用既有控件——性能面板 `ClockHzRow` 频率滑条写 `SWRobotTick.period_sec`（节拍驱动，新旧内核通用）；时序面板「步进」= 一个完整 clk 周期（到下一上升沿）。TC bundle 与旧 bundle 同由节拍器驱动，故这些控件对 TC 同样生效（`test_clock_hz` 41/0 验证，含性能面板 TC 开关位置/拨动/双向同步）。

---

## 3. 验收（GUT 单文件，headless）

| 阶段 | 测试 | 结果 |
|---|---|---|
| A 内核 | `test_tc_kernel.gd` | 22/22（76 断言） |
| A 对拍 | `test_tc_parity.gd` | 7/7（1495 断言，含 12 随机 DAG×8 向量） |
| A 集成 | `test_tc_bundle_parity.gd` | 12/12（775 断言） |
| B 时序 | `test_tc_counter.gd` | 6/6（302 断言，8 位计数器 0→255 恰好 255 沿、跳步 K=232 一沿、纹波） |
| C 分析 | `test_tc_timing.gd` | 12/12（75 断言） |
| C UI | `test_tc_hud_report.gd` | 7/7（20 断言） |
| D 预算 | `test_tc_budget.gd` | 8/8（31 断言，预算不变结果/倍速粒度/单步到沿/双预算上限） |
| D 性能 | `test_tc_perf.gd` | 4/4（15 断言 + 实测打印） |

TC 专项合计 **2789 断言零失败**。回归无破坏：`test_register_cascade` 8/0、`test_swcir_bundle` 112/0、`test_clock_hz` 34/0、`test_robot_scene` 738/2（**2 失败为预存 dir-IO 问题**，隔离实验证明与 TC 无关：临时禁用 `_tc_sync_flag` 后同样 738/2）。

> 跑测：`& 'D:\Program Files (x86)\Steam\steamapps\common\Godot Engine\godot.windows.opt.tools.64.exe' --headless --path 'F:\godot\无限地图' res://test/run_single.tscn -- res://test/circuit/test_xxx.gd`，结果 `res://_tmp_gut_result.txt`。涉及 `user://` 落盘的测试需 danger-full-access。`*> $null` 全流重定向会让结果文件不更新（用 `2>&1 | Select-String`）。

---

## 4. 性能实测（诚实结论，不谎报收益）

`test_tc_perf.gd` 打印（本机 headless）：

```
sync_counter prune_ratio=0.039 (applied=1521 pruned=62)
ripple8 1000 cyc | OLD 0.86 ms (1.17M cyc/s) | TC 58.77 ms (17k cyc/s) | TC/OLD=68.66x
sparse idle=20  500 cyc | OLD 0.18 ms | TC 19.82 ms | TC/OLD=110.75x | TC applied=2021
sparse idle=200 500 cyc | OLD 0.53 ms | TC 17.84 ms | TC/OLD=33.54x  | TC applied=2101
ring3 run_until(100000) | 876.82 ms | applied=100001 | 114050 events/s
```

**结论**：
- 旧内核已是**原生 C++**（`SWSignalEvalCPU`/`SWExprProgram` GDExtension），密集 sequential 负载下 TC（纯 GDScript 对象）绝对吞吐**低于**旧内核（ripple 约 68×）。TC 的价值是**语义正确**（真门延迟/两相寄存器/时序分析/如实环振），不是裸速度。
- TC **按活动计费**：稀疏负载 idle 门 20→200，TC applied 事件几乎不变（2021→2101），耗时持平；旧内核每拍求值所有门，耗时随门数增长（0.18→0.53ms）。TC/OLD 比从 110× 收窄到 33×，体现事件驱动的缩放优势。
- 剪枝真实触发（稳态计数器 3.9%，密集纹波 0%——每位都翻），pending 合并/扇出升序已实现。
- **GDExtension 是后续可选项**（指南 §9 末位）：若 TC 吞吐成为瓶颈，把热循环（`_apply_event`/`_schedule_gate_output`/堆）port 到 C++。当前灰度期 TC 默认关，不影响线上性能。

---

## 5. 使用方式

- 默认旧内核（`tc_sim_enabled=false`），线上行为不变。
- 开 TC 内核有两个等价入口（同一个全局旗标，勾选态互相同步）：
  - **性能面板**：clk 频率滑条正下方的「TC 事件内核（门级离散事件）」开关（`TcKernelCheck`）。
  - **时序面板**：同名开关（`TimingTcKernel`）；勾选后面板下方还显示 TC 时序分析读数。
  - 勾选 → 全局旗标开 → 各 bundle 下一拍自动换心（状态搬运不倒带）。
- 单 bundle 覆盖：`bundle.enable_tc(true/false)`（钉住，不被旗标回退）。
- 性能面板频率滑条 / 时序面板步进对 TC 同样生效。

## 6. 已知局限（灰度期）
- TC 激活时 `prepare_beat` 返回 false（整拍原生桥未接，走慢路径）。
- `>4` 驱动折 AND 链的 synthetic 中间槽在 `_tc_tick_result` 不回填（net 段值正确，仅 comp 段中间槽）。
- 活路径（`sw_live_bundle` 分屏右侧建筑层系统）TC 接管未接，Phase A 不动它。