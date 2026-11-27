extends GutTest

# Phase D 性能实测（指南 §9 / 路线图 D「如仍不够再做 GDExtension」）。
# 两部分：
#  1) 确定性断言：输出不变剪枝 / pending 合并真实生效（不依赖墙钟，可重复）。
#  2) 打印微基准：同一「clk 源驱动 8 级纹波」网表，TC 事件内核 vs 旧逐拍内核
#     跑同样 1000 个时钟周期的墙钟耗时与吞吐，并校验终态 Q 一致（公平对拍）。
# 基准数字只打印不硬断言（墙钟随机器浮动）；是否需 GDExtension 看实测余量。

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
const CounterTest := preload("res://test/circuit/test_tc_counter.gd")
const SWGateCompiler := preload("res://domain/circuit/compile/sw_gate_compiler.gd")
const SWLogicRuntime := preload("res://domain/circuit/sim/sw_logic_runtime.gd")


# clk 作为源驱动的 8 级纹波计数器（新旧内核都能跑，公平基准）。
func _nl_ripple_clksrc() -> SWNetlist:
	var b = CounterTest.Builder.new()
	b.net(1)
	b.src(1)                       # clk 源（源序号 0）
	for i in 8:
		b.net(3 + i)               # Q_i
	for i in 8:
		b.net(11 + i)              # D_i = NOT Q_i
	for i in 8:
		b.not_gate(3 + i, 11 + i)
	for i in 8:
		b.reg(1 if i == 0 else 3 + (i - 1), 11 + i, 3 + i)
	return b.finalize()


func _regs_of_tc(sim) -> PackedInt32Array:
	var a := PackedInt32Array()
	for i in sim.dffs.size():
		a.append(int(sim.reg_q(i)))
	return a


# 1) 剪枝与合并真实生效：计数器跑一段，events_pruned>0（输出不变剪枝），
#    gate_schedules < gate_evals（多数 eval 不产生事件）。
func test_pruning_and_merge_effective() -> void:
	var ct = CounterTest.new()
	autofree(ct)
	var sim = TCSim.new()
	sim.setup(ct._nl_sync_counter8(), [1])
	sim.add_clock(1, 10, 0)
	sim.settle()
	sim.run_until(2000)            # 100 个周期
	assert_true(sim.events_applied > 0, "应有事件被应用")
	assert_true(sim.events_pruned > 0, "输出不变剪枝应触发（值未变早退）")
	assert_true(sim.gate_evals > 0)
	assert_true(sim.gate_schedules <= sim.gate_evals,
			"调度数不应超过求值数（剪枝在调度前）")
	assert_eq(sim.edges_sampled, 100, "100 个上升沿")
	# 剪枝占比：稳态计数器多数门输出不变，但计数位每沿都翻，占比随负载浮动。
	# 只断言「剪枝真实触发且非负」，具体比例打印出来（不谎报固定收益）。
	var prune_ratio: float = float(sim.events_pruned) / float(sim.events_applied + sim.events_pruned)
	assert_true(prune_ratio > 0.0, "剪枝应真实触发")
	print("[tc-perf] sync_counter prune_ratio=%.3f (applied=%d pruned=%d)" % [
			prune_ratio, sim.events_applied, sim.events_pruned])


# 2) 公平基准：同一网表、同样 1000 周期，TC vs 旧内核终态一致 + 打印吞吐。
func test_benchmark_tc_vs_old_ripple() -> void:
	var nl: SWNetlist = _nl_ripple_clksrc()
	var cycles: int = 1000

	# --- 旧逐拍内核 ---
	var prog = SWGateCompiler.new().compile_netlist(nl)
	var rt = SWLogicRuntime.new()
	rt.setup(prog)
	var t_old: int = Time.get_ticks_usec()
	rt.run_ticks(cycles, 0)        # clk 源序号 0，1000 周期
	var old_us: int = Time.get_ticks_usec() - t_old
	var old_q := PackedInt32Array()
	for i in prog.reg_slots.size():
		old_q.append(int(rt.reg_q_at(i)))

	# --- TC 事件内核（clk 源驱动，与旧同口径）---
	var sim = TCSim.new()
	sim.setup(nl)
	sim.settle()
	var t_tc: int = Time.get_ticks_usec()
	for c in cycles:
		sim.set_source(0, 1)
		sim.settle()
		sim.set_source(0, 0)
		sim.settle()
	var tc_us: int = Time.get_ticks_usec() - t_tc
	var tc_q: PackedInt32Array = _regs_of_tc(sim)

	# 终态一致（公平对拍的正确性前提）
	assert_eq(tc_q, old_q, "TC 与旧内核 1000 周期后 Q 逐位一致")

	# 打印吞吐（不硬断言墙钟）
	var old_ms: float = float(old_us) / 1000.0
	var tc_ms: float = float(tc_us) / 1000.0
	print("[tc-perf] ripple8 %d cycles | OLD %.2f ms (%.0f cyc/s) | TC %.2f ms (%.0f cyc/s) | TC/OLD=%.2fx" % [
			cycles, old_ms, float(cycles) / maxf(old_ms / 1000.0, 1e-9),
			tc_ms, float(cycles) / maxf(tc_ms / 1000.0, 1e-9),
			tc_ms / maxf(old_ms, 1e-9)])
	print("[tc-perf] TC stats: applied=%d pruned=%d stale=%d gate_evals=%d gate_sched=%d early_ovr=%d" % [
			sim.events_applied, sim.events_pruned, sim.events_stale,
			sim.gate_evals, sim.gate_schedules, sim.early_overwrites])
	#  sanity：TC 确实跑了事件
	assert_true(sim.events_applied > 0)
	assert_true(sim.edges_sampled >= cycles, "至少 1000 个上升沿")


# 3) 稀疏负载缩放：活动区只有 1 条 clk→NOT 链，其余 M 个门输入浮空（恒稳）。
#    TC 成本 ∝ 活动事件数（与 M 无关）；旧内核每拍求值所有门（∝ M）。
#    打印两者随 M 的耗时，验证事件驱动的「按活动计费」特性（不谎报绝对速度）。
func _nl_sparse(m_idle: int) -> SWNetlist:
	var b = CounterTest.Builder.new()
	b.net(1)
	b.src(1)                       # clk 源
	b.net(2)
	b.not_gate(1, 2)               # 唯一活动链
	for i in m_idle:
		b.net(100 + i)             # 浮空输入（无驱动=0）
		b.net(200 + i)
		b.not_gate(100 + i, 200 + i)   # 恒稳门：上电后不再翻
	return b.finalize()


func test_benchmark_sparse_scaling() -> void:
	var cycles: int = 500
	for m in [20, 200]:
		var nl: SWNetlist = _nl_sparse(m)
		var prog = SWGateCompiler.new().compile_netlist(nl)
		var rt = SWLogicRuntime.new()
		rt.setup(prog)
		var t_old: int = Time.get_ticks_usec()
		rt.run_ticks(cycles, 0)
		var old_us: int = Time.get_ticks_usec() - t_old
		var sim = TCSim.new()
		sim.setup(nl)
		sim.settle()
		var t_tc: int = Time.get_ticks_usec()
		for c in cycles:
			sim.set_source(0, 1)
			sim.settle()
			sim.set_source(0, 0)
			sim.settle()
		var tc_us: int = Time.get_ticks_usec() - t_tc
		print("[tc-perf] sparse idle=%d %d cyc | OLD %.2f ms | TC %.2f ms | TC/OLD=%.2fx | TC applied=%d" % [
				m, cycles, float(old_us) / 1000.0, float(tc_us) / 1000.0,
				float(tc_us) / maxf(float(old_us), 1e-9), sim.events_applied])
		assert_true(sim.events_applied > 0)
		# 活动事件数与 idle 门数无关（只 clk 链在翻）：两次 applied 应相近
		if m == 20:
			var base_applied: int = sim.events_applied
			assert_true(base_applied < cycles * 8, "稀疏活动事件应远小于全门求值")


# 4) 环振吞吐：3 级反相环是事件密集负载，测纯事件循环吞吐。
func test_benchmark_ring_oscillator() -> void:
	var b = CounterTest.Builder.new()
	b.net(1)
	b.net(2)
	b.net(3)
	b.not_gate(1, 2)
	b.not_gate(2, 3)
	b.not_gate(3, 1)
	var sim = TCSim.new()
	sim.setup(b.finalize())
	var ticks: int = 100000
	var t0: int = Time.get_ticks_usec()
	sim.run_until(ticks)
	var us: int = Time.get_ticks_usec() - t0
	var ms: float = float(us) / 1000.0
	var eps: float = float(sim.events_applied) / maxf(ms / 1000.0, 1e-9)
	print("[tc-perf] ring3 run_until(%d) | %.2f ms | applied=%d | %.0f events/s" % [
			ticks, ms, sim.events_applied, eps])
	assert_eq(sim.sim_time, ticks)
	assert_true(sim.events_applied > 0)
	# 3 级环周期 6：翻转次数 ≈ ticks/6 × 3 net
	assert_true(sim.events_applied > ticks / 4, "环振事件密集")