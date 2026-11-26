# 按 Turing Complete 规则重构 Godot 电路模拟器

面向：已有一个「逐 tick 轮询 / 绑帧推进」的电路模拟原型，想把它升级成能稳定承载高频时序电路（1MHz~10MHz 等效）的仿真内核。

原则：**只重构仿真内核（Sim Core），编辑器/UI/存档格式尽量少动**。下面所有规则都能落在 4~5 个脚本文件里。

---

## 0. 先明确这份文档回答的三件事

1. TC 的「10MHz」到底是什么模型，为什么它能做到而你现在的实现做不到；
2. 你的模拟器需要换成什么数据结构与主循环（可直接抄的 GDScript）；
3. 怎么分阶段改，每阶段的验收标准是什么。

---

## 1. TC 的可观测规则清单（重构对照表）

| 规则 | 表现 | 对你的含义 |
|---|---|---|
| 时间是**离散整数**，不是秒 | 门延迟 1、2、3…单位 | 仿真必须有独立的 `sim_time`，与现实时间/帧率完全解耦 |
| 每个门有**固定传播延迟** | 输入变→输出延迟 N 单位才变 | 输出变化不能"立刻"写回，必须排进未来事件 |
| **寄存器不占延迟**，只在时钟沿采样 | 沿前后 Q 保持旧值 | 寄存器是状态隔离点，不能当普通带延迟的门 |
| 同一时刻的多次驱动**只保留最终值** | 毛刺被抑制 | 每个线网需要"待发生队列"，同刻覆盖 |
| 时钟沿是**时间轴上的一个事件** | 精确在某刻触发所有寄存器 | 时钟不是 `delta` 累加，是可提前预约的周期事件 |
| 组合环路**不禁止但会震荡** | 玩家自己看到抖动的线 | 必须能跑环路，且要有事件次数上限防死循环 |
| 频率是**标称值**，由周期换算 | 10MHz = 100ns 周期 | 频率只跟时钟周期（delay 数）有关，跟机器性能无关 |

社区换算基准：`1 delay = 5 ns`。

\[
T_{\text{cycle}} = 2 \times D_{\text{ring}} \times 5\,\text{ns},\qquad f = \frac{1}{T_{\text{cycle}}}
\]

- 10MHz → 周期 100ns → 环内总延迟 10 → **周期窗口 20 delay**（关键路径上限）
- 1MHz → 周期 1000ns → 环内总延迟 100 → **周期窗口 200 delay**

> 注意区分两个数：`D_ring` 是振荡器自身环内延迟之和；`周期窗口` 是留给寄存器之间组合逻辑的全部时间，等于 2×D_ring。

**核心判据只有一条**：寄存器 Q → 组合逻辑 → 另一寄存器 D 的最长链延迟 ≤ 时钟周期。

---

## 2. 你现在大概率踩的四个坑（诊断清单）

对照代码自查，命中任意一条就是必须重构：

1. `for gate in all_gates: gate.update()` 每帧/每 tick 全量轮询 —— 门数一多，性能崩塌，且信号要"走很多 tick"才到终点。
2. `sim_time += delta` —— 仿真速度被渲染帧率锁死，永远跑不出高频。
3. 寄存器实现成"输入变→延迟后输出变" —— 不是时序器件，做不了单周期 CPU，也做不了时序校验。
4. 没有"事件"概念，只有"当前值" —— 无法表达"这条线还会在 T 时刻变化"，于是关键路径无从计算，玩家看到的频率是假的。

---

## 3. 新模型总览

```
        ┌───────────────┐
玩家编辑 ─→│  Circuit (DAG+环) │
        └──────┬────────┘
               │ 编译
        ┌──────▼───────────────────────────┐
        │ 事件堆 (time, seq)               │
        │  · 门输出变化事件                 │
        │  · 时钟沿事件                     │
        └──────┬───────────────────────────┘
               │ pop 最小时间
        ┌──────▼────────┐        ┌───────────────┐
        │ 应用事件→线网  │───────→│ 时序分析器     │
        │ 触发扇出门调度 │        │ 关键路径/违例  │
        └──────┬────────┘        └───────────────┘
               │
        ┌──────▼────────┐
        │ 渲染层（只读） │  ← 每帧采样当前值，不推进仿真
        └───────────────┘
```

一句话：**仿真只做事件调度，渲染只做快照读取，两者不共享时钟。**

---

## 4. 数据结构（可直接落盘为脚本）

### 4.1 时间基：整数 tick

```gdscript
# sim_time.gd  (纯常量，不实例化)
const TICKS_PER_DELAY := 1          # 1 delay = 1 tick，够用
const NS_PER_DELAY := 5             # 仅用于 UI 显示频率
```

时间一律用 `int`，禁止 `float` 累加 —— float 累加会累积误差，导致长跑后沿时刻漂移、不同机器结果不一致（确定性仿真的大忌）。

若后期需要亚 delay 精度（比如门延迟 0.5），把 `TICKS_PER_DELAY` 提到 10 或 100，其余逻辑不变。

### 4.2 线网 Net：当前值 + 待发生队列

```gdscript
# sim_net.gd
class_name SimNet
extends RefCounted

enum { V0 = 0, V1 = 1, VZ = 2, VX = 3 }   # X = 冲突/未知，可选

var id := -1
var value := V0                 # 当前稳态值（渲染读这个）
var drivers: Array[int] = []    # 驱动它的门输出引脚 id
var fanouts: Array[int] = []    # 以它为输入的引脚 id

# 惯性延迟模型：只保留"未来还会发生的一次变化"
var pending_time := -1
var pending_value := -1
var pending_seq := 0

func has_pending() -> bool:
	return pending_time >= 0

func clear_pending() -> void:
	pending_time = -1
```

**为什么每个 net 只留一个待发生事件**：TC 用的是类惯性延迟（inertial delay）—— 新事件会"吃掉"更晚的旧事件。这样天然抑制毛刺，也让事件堆规模始终约等于"活跃线网数"，而不是历史变化总数。

规则：
- 新事件时间 `t_new` 若晚于已有 `pending_time`：**覆盖**已有事件（旧的那个不再会发生）。
- `t_new` 等于已有时间：覆盖值（同刻只保留最终值）。
- `t_new` 早于已有：理论上不该出现（门延迟固定，时间只前进），出现即说明有 bug，直接丢新事件并打日志。

### 4.3 事件堆：最小堆 + 序号保证确定性

```gdscript
# sim_event_heap.gd
class_name SimEventHeap
extends RefCounted

# 事件不存对象，存平铺数组，减少 GC
var _time: Array[int] = []
var _seq: Array[int] = []
var _net: Array[int] = []
var _value: Array[int] = []

var _seq_counter := 0

func push(t: int, net_id: int, v: int) -> void:
	var i := _time.size()
	_time.append(t); _seq.append(_seq_counter); _net.append(net_id); _value.append(v)
	_seq_counter += 1
	_sift_up(i)

func pop_min() -> Array:
	# 返回 [time, net_id, value]；空堆返回 []
	if _time.is_empty():
		return []
	var out := [_time[0], _net[0], _value[0]]
	var last := _time.size() - 1
	_swap(0, last)
	_time.resize(last); _seq.resize(last); _net.resize(last); _value.resize(last)
	if last > 0:
		_sift_down(0)
	return out
```

比较键是 `(time, seq)` 字典序：**时间相同的事件，按入堆顺序执行**。入堆顺序由遍历顺序决定，所以遍历必须也是确定的（按 `net.id` / `pin.id` 升序，不能依赖 Dictionary 的哈希顺序）。

> 这一条是"存档可复现、回放可复现、多机结果一致"的唯一保证。

### 4.4 门

```gdscript
# sim_gate.gd
class_name SimGate
extends RefCounted

var id := -1
var kind := "NAND"
var delay := 1                  # 单位：tick
var in_pins: Array[int] = []    # 输入 net id
var out_pins: Array[int] = []   # 输出 net id
var _last_out := -1

func eval(vals: Array[int]) -> int:
	match kind:
		"NOT":  return 1 - vals[0]
		"NAND": return 1 - (vals[0] & vals[1])
		"AND":  return vals[0] & vals[1]
		"OR":   return vals[0] | vals[1]
		"XOR":  return vals[0] ^ vals[1]
		_:
			return vals[0]
```

调度逻辑放在 Circuit 里统一做，方便集中处理事件合并：

```gdscript
func _schedule_gate_output(gate: SimGate, t: int) -> void:
	var vals: Array[int] = []
	for n in gate.in_pins:
		vals.append(nets[n].value)
	var out_v := gate.eval(vals)
	if out_v == gate._last_out:
		return                          # 输出没变，不产生事件（关键剪枝）
	gate._last_out = out_v
	_schedule_net(gate.out_pins[0], t + gate.delay, out_v)
```

**输出不变就 return** 是性能第一道闸：CPU 里绝大多数门在绝大多数时刻输出是不变的。

### 4.5 寄存器：两相提交（不要当带延迟的门）

```gdscript
# sim_dff.gd
class_name SimDff
extends RefCounted

var d_net := -1
var clk_net := -1
var q_net := -1
var en_net := -1                # -1 表示无使能
var rst_net := -1
var q := 0
var _last_clk := 0

# 时钟沿是外部事件触发的，这里只做"采样"
func sample() -> int:
	if rst_net >= 0 and nets[rst_net].value == 1:
		return 0
	if en_net >= 0 and nets[en_net].value == 0:
		return q                    # 使能为 0：采到旧值，等于不变
	return nets[d_net].value
```

沿处理必须是**两相**，否则同一沿内一条链上的寄存器会互相穿透：

```gdscript
# Circuit 内，处理时钟沿
func _on_clock_edge(clock: SimClock) -> void:
	# 阶段 1：所有 DFF 只读 D，算出待写入值，不改 Q
	var staged: Array = []
	for dff in clock.registers:
		staged.append([dff, dff.sample()])

	# 阶段 2：统一提交，Q 的变化作为同刻事件排入堆
	for pair in staged:
		var dff: SimDff = pair[0]
		var new_q: int = pair[1]
		if new_q != dff.q:
			dff.q = new_q
			_schedule_net(dff.q_net, sim_time, new_q)   # 同刻，seq 保证在此沿之后执行
```

> 两相提交就是硬件里的"建立时间"模型：**同一个沿内，所有寄存器看到的都是沿到来那一刻的旧值**。这一条错了，单周期 CPU 会串数据，你的大步计数器也会自己吃掉自己。

### 4.6 时钟

```gdscript
# sim_clock.gd
class_name SimClock
extends RefCounted

var net_id := -1
var half_period := 10           # tick；周期 = 20 → 100ns → 10MHz
var registers: Array[SimDff] = []
var running := true
var _level := 0

func schedule_next(t: int) -> void:
	if not running:
		return
	_level = 1 - _level
	_schedule_net(net_id, t + half_period, _level)   # 由 Circuit 接管
```

时钟是**预排事件**，不是 `sim_time += delta`。玩家把滑块拖到 1MHz，就是把 `half_period` 改成 100。

---

## 5. 主循环：与渲染彻底解耦

```gdscript
# circuit_sim.gd（节选）
var nets: Array[SimNet] = []
var gates: Array[SimGate] = []
var dffs: Array[SimDff] = []
var clocks: Array[SimClock] = []
var heap := SimEventHeap.new()

var sim_time := 0
var speed_target := 1.0          # 仿真秒 / 真实秒（UI 滑块）
var max_events_per_frame := 5000
var max_ms_per_frame := 4.0

func _process(_dt: float) -> void:
	# 渲染读 nets[].value，这里只推进仿真
	var t0 := Time.get_ticks_msec()
	var n := 0
	while n < max_events_per_frame:
		if Time.get_ticks_msec() - t0 > max_ms_per_frame:
			break                # 让出主线程，下一帧继续；绝不允许卡死 UI
		var ev := heap.pop_min()
		if ev.is_empty():
			break
		_apply_event(ev[0], ev[1], ev[2])
		n += 1
	queue_redraw()
```

关键设计点：

1. **硬预算**：`max_events_per_frame` + `max_ms_per_frame` 双保险。TC 这类游戏宁可"仿真变慢"，也不能让编辑界面掉帧。
2. **加速倍率**：不要用"每帧 +N 事件"，要用"每帧推进多少仿真时间"。推荐：

```gdscript
var sim_time_budget_per_frame := 0     # 由 speed_target 与 dt 换算
```
   高倍速时预算大，低倍速时小；玩家看到的是"同样的电路，快进时几乎瞬间跑完 10 万个沿"。
3. **确定性与性能解耦**：预算只影响"跑多久"，不影响"跑出的结果"。同样的起始状态 + 同样的操作序列，无论帧率多高，结果必须一致。

### 事件应用

```gdscript
func _apply_event(t: int, net_id: int, v: int) -> void:
	sim_time = t
	var net := nets[net_id]
	if net.pending_time == t and net.pending_value == v:
		net.clear_pending()
	if net.value == v:
		return                          # 值没变：不触发下游（重要剪枝）
	net.value = v
	for pin in net.fanouts:             # 升序遍历
		var g := gates[pin]
		_schedule_gate_output(g, t)
```

---

## 6. 组合收敛、环路与环振

编辑器里玩家改一根线，需要"电路立刻看起来稳定"。这不能用时钟推进，要用**收敛推进**：

```gdscript
func settle(max_steps := 100000) -> bool:
	var steps := 0
	while not heap.is_empty():
		# 只跑到"没有新的组合事件"为止；时钟沿事件跳过不执行
		var ev := heap.pop_min()
		if ev[0] >= next_clock_edge_time():
			# 把时钟沿事件塞回去，停止
			heap.push(ev[0], ev[1], ev[2])
			break
		_apply_event(ev[0], ev[1], ev[2])
		steps += 1
		if steps >= max_steps:
			push_warning("settle 超限：可能存在振荡环路 net=%d" % ev[1])
			return false
	return true
```

环路（非寄存器环路）在 TC 里是**允许存在**的，表现为持续抖动，玩家靠观察发现。你要做的是：

- 不禁止建环，但**事件数超阈值时在 UI 上标红该线网**（"oscillating"）；
- 环振（奇数反相器 + 延迟）恰好是合法的时钟源，所以**不能简单粗暴地把所有环删掉**；
- 提供"检测到的振荡周期"显示：记录同一 net 连续 N 次翻转的时间差，取平均，直接给玩家换算成等效 MHz。这比让玩家自己数更快。

---

## 7. 电气语义（可选，建议保留最小集）

TC 玩家常用的两个概念：**线与 / 浮空**。最小实现：

```gdscript
func resolve_drivers(driver_vals: Array[int]) -> int:
	var has0 := false
	var has1 := false
	for v in driver_vals:
		if v == SimNet.VZ: continue
		if v == SimNet.V0: has0 = true
		elif v == SimNet.V1: has1 = true
	if has0 and has1: return SimNet.VX   # 冲突
	if has0: return SimNet.V0            # 线与：任一为 0 即 0
	if has1: return SimNet.V1
	return SimNet.VZ                     # 全高阻
```

只在**多驱动 net** 上启用，单驱动直接透传（省一次函数调用）。

---

## 8. 时序分析器（这是你目前完全缺失、但最能体现"TC 味"的模块）

玩家要看到的不只是"能跑"，而是"为什么只能跑到 X MHz"。做三件事：

### 8.1 关键路径

图：以寄存器为节点，路径 = Q → 组合门链 → 另一寄存器 D。

```gdscript
func longest_path_to_registers() -> Dictionary:
	# 对每个寄存器 Q 起点做 DFS，记忆化累计门延迟
	# 返回 { "path_delay": int, "from": dff_id, "to": dff_id, "nodes": [...] }
```

实现要点：
- 只沿组合门走，遇到寄存器就终止并记录；
- 记忆化以 `(net_id)` 为键，避免指数爆炸；
- 检测环路时返回 `cycle=true`，单独提示"该环不在寄存器约束内"。

### 8.2 建立时间校验

```gdscript
var ok := path_delay <= clock.period
```

违例时 UI 给出三档提示：

- `path_delay <= period` → 绿色，显示余量 `period - path_delay`；
- `path_delay` 接近 period（余量 < 2 tick）→ 黄色，提示"接近边界，加大延迟可能不稳定"；
- 超周期 → 红色，直接在关键路径的门上高亮。

**这正是玩家理解"为什么我的 8 位 CPU 只能跑 2MHz"的唯一抓手。** 你现在的实现里没有这条信息，玩家只能瞎试。

### 8.3 环振频率

```gdscript
# 环内总延迟 D，等效周期 = 2*D（一整个来回）
var f_mhz := 1000.0 / (2.0 * D * 5.0)
```

给玩家一个"这个环是 12.3MHz"的实时读数，比让他自己拼凑换算更符合 TC 体验。

---

## 9. 存档与回滚

因为时间是整数、状态是确定的，快照极其便宜：

```gdscript
func snapshot() -> Dictionary:
	return {
		"t": sim_time,
		"nets": nets.map(func(n): return [n.value, n.pending_time, n.pending_value]),
		"dff": dffs.map(func(d): return d.q),
		"heap": heap.dump(),          # 平铺数组，可直接存
		"clocks": clocks.map(func(c): return [c._level, c.half_period]),
	}
```

优先级建议：先把 **单步到下一个时钟沿** 做出来（`run_until_next_edge()`），它既是调试神器，也是存档/回放的最小粒度。这比做"任意时刻快照"性价比高得多。

---

## 10. 性能：分层优化，别一上来就 GDExtension

按收益排序：

1. **输出不变剪枝**（4.4 已含）：通常能砍掉 80%~95% 的调度。
2. **pending 合并**（4.2）：事件堆规模从"历史变化量"降到"活跃线网数"。
3. **扇出平铺数组 + 升序遍历**：避免 Dictionary / Object 查找。
4. **分块调度**：把时钟域（DFF + 组合）拆成若干 block，只在 block 输入变化时唤醒 block。相当于给电路做"脏区"。
5. **GDExtension（C++）**：只把 `_apply_event` + `eval` 这段热循环搬过去，GDScript 侧保留编辑与渲染。这一层通常能再拿 5~10 倍。
6. **多线程**：只适合"多个独立电路实例同时跑"（比如教学关卡并行预览），不适合单电路内部并行 —— 事件顺序强依赖，拆线程会破坏确定性。

规模参考：纯 GDScript + 上述 1~4，8 位 CPU（约 400~800 门）跑 1MHz 等效通常够用；想 10MHz 需要 5。

---

## 11. 重构路线图（4 阶段 + 验收标准）

### 阶段 A：内核换心（1~2 天）
- 新建 `SimNet / SimGate / SimDff / SimEventHeap / CircuitSim`，与旧实现并存；
- 旧 `update_all()` 保留但打 `@deprecated`，UI 加一个开关切到新内核；
- **验收**：同一个简单电路（NOT 环、3 级反相环振、4 位波纹计数器），新旧内核真值表/波形一致。

### 阶段 B：时序语义（2~3 天）
- DFF 改两相提交；时钟改成事件预约；
- 加 `settle()`，编辑后自动收敛；
- **验收**：8 位逐拍计数器从 0 到 255 恰好在第 255 个上升沿后变成 255；再一拍变 0。

### 阶段 C：时序分析器（2 天）
- 关键路径、建立时间校验、环振频率读数；
- 关键路径在画布上高亮（这条对玩家价值最大）；
- **验收**：故意把一条组合链拉长，UI 能准确报告"违例，超出 1.4 delay"。

### 阶段 D：性能与体验（按需）
- 预算制推进 + 倍速滑块 + 单步到下一沿；
- 输出不变剪枝、pending 合并、脏区调度；
- 如仍不够，再做 GDExtension。

---

## 12. GUT 测试用例（可直接改写进你的测试目录）

```gdscript
# test_sim_core.gd
extends GutTest

var sim: CircuitSim

func before_each() -> void:
	sim = CircuitSim.new()

func test_register_keeps_old_value_before_edge() -> void:
	# Q 在沿到来之前读到的必须是旧值
	sim.build_minimal_dff(initial_q = 1, d = 0)
	sim.run_ticks(5)                        # 未到时钟沿
	assert_eq(sim.read_net("q"), 1, "沿前 Q 应保持旧值")

func test_register_samples_on_edge() -> void:
	sim.build_minimal_dff(initial_q = 1, d = 0)
	sim.run_until_next_edge()
	sim.settle()
	assert_eq(sim.read_net("q"), 0, "沿后 Q 应等于沿时刻的 D")

func test_same_edge_no_through() -> void:
	# 两个 DFF 串联，同一沿不得穿透
	sim.build_two_stage_shift(a = 1, b = 0)
	sim.run_until_next_edge(); sim.settle()
	assert_eq(sim.read_net("b"), 0, "第二级不应在同沿看到第一级的新值")
	assert_eq(sim.read_net("a"), 0)

func test_counter_0_to_255_takes_255_edges() -> void:
	var edges := 0
	while sim.read_net("cnt") != 255 and edges < 300:
		sim.run_until_next_edge(); sim.settle()
		edges += 1
	assert_eq(edges, 255)
	sim.run_until_next_edge(); sim.settle()
	assert_eq(sim.read_net("cnt"), 0, "溢出回绕")

func test_step_jump_is_one_cycle() -> void:
	sim.build_step_counter(initial = 5, step = 232)   # 232 = 1000 mod 256
	sim.run_until_next_edge(); sim.settle()
	assert_eq(sim.read_net("cnt"), 237, "一步跳 1000 应只消耗 1 个沿")

func test_deterministic_across_runs() -> void:
	var a := sim.run_and_hash(5000)
	var b := sim.run_and_hash(5000)
	assert_eq(a, b, "同样输入序列必须得到同样状态哈希")

func test_glitch_suppressed() -> void:
	# 3 级反相环 + 短脉冲：惯性延迟应吃掉毛刺
	var pulses := sim.count_transitions("out", 100)
	assert_lt(pulses, 100, "毛刺不应逐 tick 传播")
```

---

## 13. 迁移检查清单（改完对照一遍）

- [ ] `sim_time` 是整数，且**从不**与 `delta` 相乘累加
- [ ] 门输出变化一律走事件堆，没有直接写 `net.value = ...`
- [ ] 每个 net 只有一个 pending 槽位，同刻覆盖
- [ ] 所有遍历按 id 升序，T 相同的处理必须稳定
- [ ] 寄存器 D 采样只在时钟沿事件里发生，且两相提交
- [ ] 有 `settle()`，编辑后不靠时钟也能收敛
- [ ] 有事件数上限 + warning，环路不会卡死 UI
- [ ] 有 `max_ms_per_frame` 预算，帧率不被仿真拖死
- [ ] 关键路径与建立时间校验在 UI 可见
- [ ] 频率显示由 `period` 反算，不写死常数

### 常见坑（按踩到概率排序）

1. **同一沿内穿透**：先改 Q 再采样，级联寄存器一沿全变 → 两相提交。
2. **用 float 存时间**：跑几分钟后沿时刻漂移，行为"莫名不稳定"。
3. **事件顺序依赖 Dictionary 遍历**：热重载/不同平台结果不一致，存档回放崩。
4. **把时钟写成 `sim_time += period`**：一个长组合链就会让时钟沿被"跳过"，沿密度变稀，频率虚高。
5. **处理器寄存器当成普通门**：会得到"能跑但没有建立时间"的假时序。
6. **为了防环把所有环路禁用**：玩家搭不出环振，直接毁掉这个游戏的核心玩法。
7. **一次 `while` 跑完整个仿真**：编辑器假死，玩家砸键盘。

---

## 附录 A：你之前那套「一拍跳任意 K」放进新模型是什么

```
寄存器 Q → [CLA 加法器 +K] → MUX → 寄存器 D
```

- 这就是新模型里一条**寄存器到寄存器的组合路径**，延迟 = CLA + MUX；
- 只要 `CLA_delay + MUX_delay <= clock.period`，就能在这个频率下稳定；
- `K` 取 1 还是 232，**路径延迟完全一样**，所以"跳大步"不降频 —— 这正是你之前那个问题的正确答案；
- 若 `K` 来自外部裸输入（不进寄存器），在 10MHz 下会因为建立时间不足而随机出错 —— 给 `K` 加一级输入寄存器即可（属于电路设计约束，不是内核问题，但你的时序分析器应该把它标红）。

## 附录 B：delay → 频率速查（1 delay = 5ns）

| 周期窗口（delay） | 周期（ns） | 等效频率 |
|---|---|---|
| 10 | 50 | 20MHz |
| 20 | 100 | 10MHz |
| 40 | 200 | 5MHz |
| 100 | 500 | 2MHz |
| 200 | 1000 | 1MHz |
| 1000 | 5000 | 200kHz |

用法：先量出关键路径 delay，查表就知道你这个电路的天花板在哪。

> （注：部分内容由豆包 AI 生成）