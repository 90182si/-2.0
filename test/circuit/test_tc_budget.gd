extends GutTest

# Phase D 验收：预算制推进 + 倍速 + 单步到沿（指南 §5 / 路线图 D）。
# 核心不变量：**预算只影响「跑多久」，不影响「跑出的结果」**——
# 同起始状态 + 同操作序列，无论帧预算多小、倍速粒度多细，终态必须逐位一致。
#
# 口径说明：advance_budget(dt) 朝 sim_time+dt 推进（相对）；settle() 会把组合
# 尾波跑完（sim_time 落在最后一个事件时刻）。对拍统一用 _run_to（推进到绝对
# 目标 + settle 收敛），保证两边停在同一收敛态再逐位比。

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
const CounterTest := preload("res://test/circuit/test_tc_counter.gd")


func _counter_sim():
	var ct = CounterTest.new()
	autofree(ct)
	var sim = TCSim.new()
	sim.setup(ct._nl_sync_counter8(), [1])
	sim.add_clock(1, 10, 0)
	sim.settle()
	return sim


# 推进到绝对目标时刻并收敛：小预算多帧 / 大预算一帧都走这里，终态可比。
func _run_to(sim, target: int, budget: int) -> void:
	var guard: int = 0
	while sim.sim_time < target and guard < 200000:
		sim.advance_budget(target - sim.sim_time, budget, 1000.0)
		guard += 1
	sim.settle()


func _cnt(sim) -> int:
	var v: int = 0
	for i in sim.dffs.size():
		v |= int(sim.reg_q(i)) << i
	return v


func _nets(sim) -> PackedInt32Array:
	var a := PackedInt32Array()
	for n in sim.nets:
		a.append(int(n.value))
	return a


func _regs(sim) -> PackedInt32Array:
	var a := PackedInt32Array()
	for i in sim.dffs.size():
		a.append(int(sim.reg_q(i)))
	return a


func _hash_state(sim) -> int:
	var h: int = sim.sim_time
	for v in _nets(sim):
		h = (h * 31 + v) & 0x7FFFFFFF
	for v in _regs(sim):
		h = (h * 31 + v) & 0x7FFFFFFF
	return h


# 1) 事件预算再小，终态也与一次性 advance 完全一致（预算不改结果）
func test_budget_does_not_change_result() -> void:
	var slow = _counter_sim()
	_run_to(slow, 60, 2)                       # 每帧只跑 2 事件
	var fast = _counter_sim()
	_run_to(fast, 60, 1000000)                 # 一次性跑完
	assert_true(slow.sim_time >= 60, "小预算多帧也应推进到目标时刻")
	assert_eq(slow.sim_time, fast.sim_time, "两边收敛到同一时刻")
	assert_eq(_cnt(slow), _cnt(fast), "计数一致")
	assert_eq(_cnt(slow), 3, "t=60 内 3 个上升沿")
	assert_eq(_nets(slow), _nets(fast), "全部 net 逐位一致")
	assert_eq(_regs(slow), _regs(fast), "全部 Q 逐位一致")


# 2) 倍速粒度无关：advance_budget(20)×3 == advance_budget(1)×60（同绝对终点）
func test_speed_granularity_invariant() -> void:
	var coarse = _counter_sim()
	var t0: int = coarse.sim_time
	for i in 3:
		coarse.advance_budget(20, 1000000, 1000.0)
	var fine = _counter_sim()
	for i in 60:
		fine.advance_budget(1, 1000000, 1000.0)
	assert_eq(coarse.sim_time, t0 + 60)
	assert_eq(fine.sim_time, t0 + 60)
	assert_eq(_hash_state(coarse), _hash_state(fine), "粗/细粒度终态哈希一致")
	assert_eq(_nets(coarse), _nets(fine))


# 3) 单步到下一沿：恰好停在一个时钟沿，上升沿计数 +1
func test_single_step_to_edge() -> void:
	var sim = _counter_sim()
	var clk_ni: int = sim.net_id_to_index[1]
	var edge1: int = sim.next_clock_edge_time()
	sim.run_until_next_edge()
	assert_eq(sim.sim_time, edge1, "停在下一个时钟沿")
	assert_eq(sim.net_value(clk_ni), 1, "首沿是上升沿")
	assert_eq(_cnt(sim), 1, "一个上升沿计数 1")
	sim.settle()
	var edge2: int = sim.next_clock_edge_time()
	sim.run_until_next_edge()
	assert_eq(sim.sim_time, edge2, "再一沿（下降）")
	assert_eq(sim.net_value(clk_ni), 0)
	assert_eq(_cnt(sim), 1, "下降沿不改计数")
	assert_eq(edge2 - edge1, 10, "相邻沿间隔 = 半周期 10")


# 4) 事件预算上限：提前停、置 limit_hit、终态是合法前缀
func test_event_budget_caps_prefix() -> void:
	var sim = _counter_sim()
	var n: int = sim.advance_budget(1000, 5, 1000.0)
	assert_true(sim.limit_hit, "5 事件预算跑 1000 tick 必撞上限")
	assert_true(n <= 5, "应用事件数不超预算")
	assert_true(sim.sim_time < 1000, "撞预算停在目标之前")
	# 前缀合法：接着跑到 1000 收敛，与一次性跑到 1000 收敛一致
	_run_to(sim, 1000, 1000000)
	var ref = _counter_sim()
	_run_to(ref, 1000, 1000000)
	assert_eq(_hash_state(sim), _hash_state(ref), "前缀续跑终态 == 一次性跑")


# 5) 时间预算上限：max_ms=0 立即让出（远跑不到目标）
func test_ms_budget_caps() -> void:
	var sim = _counter_sim()
	sim.advance_budget(100000, 10000000, 0.0)
	assert_true(sim.limit_hit, "0ms 预算应撞时间上限")
	assert_true(sim.sim_time < 100000, "1ms 内跑不完 100000 tick")


# 6) 空闲也流逝时间：堆空时 advance_budget 把 sim_time 推到目标，0 事件
func test_idle_time_flows() -> void:
	var b = CounterTest.Builder.new()
	b.net(1)
	b.net(2)
	b.not_gate(1, 2)
	var sim = TCSim.new()
	sim.setup(b.finalize())
	sim.settle()                       # 组合收敛后堆空
	var t_before: int = sim.sim_time
	var n: int = sim.advance_budget(50, 5000, 4.0)
	assert_eq(n, 0, "无事件可跑")
	assert_eq(sim.sim_time, t_before + 50, "空闲时间仍流逝到目标")
	assert_false(sim.limit_hit)


# 7) step_frame 倍速换算：1 tick=5ns，dt_sec×speed/5e-9 = 推进 tick 数
func test_step_frame_speed_mapping() -> void:
	var sim = _counter_sim()
	var t_before: int = sim.sim_time
	# dt=100ns, speed=1 → 20 tick；大预算不钳制 → 恰好推进 20
	sim.step_frame(1e-7, 1.0, 1000000, 1000.0)
	assert_eq(sim.sim_time, t_before + 20, "100ns@1x = 20 tick")
	# speed=0 → 不推进
	var t2: int = sim.sim_time
	sim.step_frame(1e-7, 0.0, 1000000, 1000.0)
	assert_eq(sim.sim_time, t2, "0 倍速不推进")


# 8) 跨预算确定性：不同帧预算跑同一电路到同一时刻，状态哈希相等
func test_deterministic_across_budgets() -> void:
	var a = _counter_sim()
	_run_to(a, 200, 3)
	var b = _counter_sim()
	_run_to(b, 200, 1000000)
	assert_eq(a.sim_time, b.sim_time)
	assert_eq(_hash_state(a), _hash_state(b), "预算 3 vs 预算 1e6 终态一致")
	assert_eq(_cnt(a), 10, "t=200 → 10 个上升沿")