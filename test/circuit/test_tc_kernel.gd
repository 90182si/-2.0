extends GutTest

# ==========================================================================
# TC 风格门级事件驱动内核（circuit/sim/tc/）单元测试。
# 指南验收 A/B 的 kernel 侧：整数时间 / 门延迟 / 单 pending 惯性延迟 /
# 两相 DFF / 纹波链 / 环振周期 / 确定性 / 毛刺抑制 / 快照回放。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_tc_kernel.gd
#
# 新脚本的 class_name 在 headless 下不进全局类缓存：TC 类一律 preload。
# ==========================================================================

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
const TCHeap := preload("res://domain/circuit/sim/tc/sw_tc_event_heap.gdatlas/sw_atlas.gd")

const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const DIR_A: int = SwDefine.SW_Dir.LEFT


# ===== 网表搭建工具 =====
# n 级反相环：gate i 输出 net i+1，输入 net (i+1)%n+1
func _nl_ring(n: int) -> SWNetlist:
	var nl := SWNetlist.new()
	var devs: Array[int] = []
	for i in n:
		var dev: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
		nl.set_pin(dev, DIR_Q, i + 1)
		nl.set_pin(dev, DIR_A, (i + 1) % n + 1)
		devs.append(dev)
	for i in n:
		nl.add_net(i + 1)
	for i in n:
		nl.add_driver(i, devs[i])
	nl.finalize()
	return nl


# 源 → NOT → NOT → 输出 net（纯组合链）
func _nl_not2() -> SWNetlist:
	var nl := SWNetlist.new()
	var src: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var g0: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	var g1: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	nl.set_pin(src, DIR_Q, 1)
	nl.set_pin(g0, DIR_A, 1)
	nl.set_pin(g0, DIR_Q, 2)
	nl.set_pin(g1, DIR_A, 2)
	nl.set_pin(g1, DIR_Q, 3)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(0, src)
	nl.add_driver(1, g0)
	nl.add_driver(2, g1)
	nl.finalize()
	return nl


# 单个 DFF：clk 源 net1、d 源 net2、q net3
func _nl_dff() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var d: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(d, DIR_Q, 2)
	nl.set_pin(reg, DIR_Q, 3)
	nl.set_reg_pins(reg, 1, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(0, clk)
	nl.add_driver(1, d)
	nl.add_driver(2, reg)
	nl.finalize()
	return nl


# 两级移位寄存器：共用 clk(net1)，in(net2) → FF0 → q0(net3) → FF1 → q1(net4)
func _nl_shift2() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var din: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var r0: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var r1: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(din, DIR_Q, 2)
	nl.set_pin(r0, DIR_Q, 3)
	nl.set_reg_pins(r0, 1, 2)
	nl.set_pin(r1, DIR_Q, 4)
	nl.set_reg_pins(r1, 1, 3)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_net(4)
	nl.add_driver(0, clk)
	nl.add_driver(1, din)
	nl.add_driver(2, r0)
	nl.add_driver(3, r1)
	nl.finalize()
	return nl


#  toggle 触发器：D = NOT Q（net1=clk, net2=q, net3=d）
func _nl_toggle() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var g: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(reg, DIR_Q, 2)
	nl.set_reg_pins(reg, 1, 3)
	nl.set_pin(g, DIR_A, 2)
	nl.set_pin(g, DIR_Q, 3)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(0, clk)
	nl.add_driver(1, reg)
	nl.add_driver(2, g)
	nl.finalize()
	return nl


# 内部时钟专用 DFF：clk net1 **无其他驱动**（时钟独占，线与才不会压住它），
# d 源 net2（源序号 0）、q net3。
func _nl_dff_clknet() -> SWNetlist:
	var nl := SWNetlist.new()
	var d: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(d, DIR_Q, 2)
	nl.set_pin(reg, DIR_Q, 3)
	nl.set_reg_pins(reg, 1, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(1, d)
	nl.add_driver(2, reg)
	nl.finalize()
	return nl


# 内部时钟专用 toggle：clk net1 无驱动，q net2，d net3 = NOT q
func _nl_toggle_clknet() -> SWNetlist:
	var nl := SWNetlist.new()
	var reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var g: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	nl.set_pin(reg, DIR_Q, 2)
	nl.set_reg_pins(reg, 1, 3)
	nl.set_pin(g, DIR_A, 2)
	nl.set_pin(g, DIR_Q, 3)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(1, reg)
	nl.add_driver(2, g)
	nl.finalize()
	return nl


# 4 级纹波链（与 test_register_cascade 同拓扑）：clk(net1)、常1(net2)、q_i(net3+i)
func _nl_ripple(stages: int = 4) -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var one: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var regs: Array[int] = []
	for i in stages:
		var dev: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
		nl.set_pin(dev, DIR_Q, 3 + i)
		nl.set_reg_pins(dev, 1 if i == 0 else 3 + i - 1, 2)
		regs.append(dev)
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(one, DIR_Q, 2)
	nl.add_net(1)
	nl.add_net(2)
	for i in stages:
		nl.add_net(3 + i)
	nl.add_driver(0, clk)
	nl.add_driver(1, one)
	for i in stages:
		nl.add_driver(2 + i, regs[i])
	nl.finalize()
	return nl


# 线与：两个源驱动同一 net(net3)，net1/net2 是两源各自的输出
func _nl_wired_and() -> SWNetlist:
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	nl.set_pin(s0, DIR_Q, 3)
	nl.set_pin(s1, DIR_Q, 3)
	nl.add_net(3)
	nl.add_driver(0, s0)
	nl.add_driver(0, s1)
	nl.finalize()
	return nl


func _sim(nl: SWNetlist) -> RefCounted:
	var s = TCSim.new()
	s.setup(nl)
	return s


func _state_hash(s) -> int:
	var parts := PackedStringArray()
	parts.append(str(s.sim_time))
	for net in s.nets:
		parts.append(str(net.value))
	for f in s.dffs:
		parts.append(str(f.q))
	return "|".join(parts).hash()


# ===== 事件堆 =====
func test_heap_orders_by_time_then_seq() -> void:
	var h = TCHeap.new()
	h.push(5, 0, 1)
	h.push(2, 1, 1)
	h.push(5, 2, 0)
	h.push(2, 3, 0)
	var a: Array = h.pop_min()
	var b: Array = h.pop_min()
	var c: Array = h.pop_min()
	var d: Array = h.pop_min()
	assert_eq(a[0], 2, "最小时间先出")
	assert_eq(b[0], 2, "同刻按 seq")
	assert_eq(a[1], 1, "seq 小的先出（net1 先入堆）")
	assert_eq(b[1], 3, "同刻后入堆的后出")
	assert_eq(c[0], 5)
	assert_eq(d[0], 5)
	assert_eq(c[1], 0)
	assert_eq(d[1], 2)
	assert_true(h.is_empty())


func test_heap_peek_does_not_remove() -> void:
	var h = TCHeap.new()
	h.push(3, 7, 1)
	var p: Array = h.peek_min()
	assert_eq(p[0], 3)
	assert_eq(h.size(), 1, "peek 不弹出")
	var q: Array = h.pop_min()
	assert_eq(q[3], p[3], "peek 与 pop 的 seq 一致")


# ===== 上电与组合延迟 =====
func test_power_on_seed_settles_combinational() -> void:
	var s = _sim(_nl_not2())
	s.set_source(0, 1)
	assert_true(s.settle(), "稳定电路 settle 必须收敛")
	assert_eq(s.net_value(0), 1, "源 net = 1")
	assert_eq(s.net_value(1), 0, "一级 NOT 输出 = 0")
	assert_eq(s.net_value(2), 1, "二级 NOT 输出 = 1")
	assert_true(s.heap.is_empty(), "收敛后堆空")


func test_gate_output_has_unit_delay() -> void:
	var s = _sim(_nl_not2())
	s.settle()                     # 上电种子收敛（源 0 → NOT 输出 1 → NOT 输出 0）
	var t0: int = s.sim_time
	s.set_source(0, 1)
	s.settle()
	assert_eq(s.net_value(2), 1, "两级 NOT = 恒等：源 1 → 输出 1")
	assert_eq(s.sim_time, t0 + 2, "两级门各 1 tick 传播延迟（整数时间，与帧率无关）")


func test_floating_net_is_low() -> void:
	var nl := SWNetlist.new()
	nl.add_net(1)                  # 无驱动
	nl.finalize()
	var s = _sim(nl)
	s.settle()
	assert_eq(s.net_value(0), 0, "浮空 net 下拉 0（与旧内核空驱动 AND=0 同口径）")


# ===== 线与 =====
func test_wired_and_resolution() -> void:
	var s = _sim(_nl_wired_and())
	s.set_source(0, 1)
	s.set_source(1, 1)
	s.settle()
	assert_eq(s.net_value(0), 1, "1 & 1 = 1")
	s.set_source(1, 0)
	s.settle()
	assert_eq(s.net_value(0), 0, "任一驱动为 0 即 0（线与）")
	s.set_source(0, 0)
	s.settle()
	assert_eq(s.net_value(0), 0, "0 & 0 = 0")
	s.set_source(0, 1)
	s.settle()
	assert_eq(s.net_value(0), 0, "另一驱动仍为 0，net 不变")


# ===== 环振（合法时钟源，不禁环）=====
func test_not_ring_oscillates_period_2() -> void:
	var s = _sim(_nl_ring(1))
	assert_false(s.settle(2000), "单 NOT 环永不收敛，settle 超限返回 false")
	assert_false(s.oscillating_nets.is_empty(), "超限必须标出振荡 net")
	s.reset()
	s.run_until(40)
	assert_eq(s.nets[0].flip_count, 40, "周期 2 tick：40 tick 翻 40 次")
	assert_eq(s.nets[0].osc_period(), 2, "1 级反相环周期 = 2×1×delay")


func test_ring3_period_6() -> void:
	var s = _sim(_nl_ring(3))
	s.run_until(120)
	for ni in 3:
		assert_eq(s.nets[ni].osc_period(), 6, "3 级反相环周期 = 2×3×delay = 6 tick")
	assert_true(s.nets[0].flip_count >= 18, "120 tick 每 net 约翻 20 次")


# ===== DFF：沿语义 =====
func test_register_keeps_old_value_before_edge() -> void:
	var s = _sim(_nl_dff())
	s.set_source(1, 1)             # D = 1
	s.settle()
	assert_eq(s.reg_q(0), 0, "clk 未到沿，D=1 也不锁存")
	s.advance(20)
	assert_eq(s.reg_q(0), 0, "没有沿就一直保持")


func test_register_samples_on_edge() -> void:
	var s = _sim(_nl_dff())
	s.set_source(1, 1)
	s.settle()
	s.set_source(0, 1)             # clk 0→1
	s.settle()
	assert_eq(s.reg_q(0), 1, "上升沿采样 D=1")
	assert_eq(s.net_value(2), 1, "Q net 同刻更新")


func test_register_ignores_falling_edge() -> void:
	var s = _sim(_nl_dff())
	s.set_source(1, 1)
	s.set_source(0, 1)
	s.settle()
	assert_eq(s.reg_q(0), 1)
	s.set_source(1, 0)             # D 变 0
	s.set_source(0, 0)             # clk 1→0（下降沿）
	s.settle()
	assert_eq(s.reg_q(0), 1, "下降沿不采样，Q 保持")


func test_same_edge_no_through() -> void:
	var s = _sim(_nl_shift2())
	s.set_source(1, 1)             # in = 1
	s.settle()
	s.set_source(0, 1)             # 第一个沿
	s.settle()
	assert_eq(s.reg_q(0), 1, "FF0 采到 in=1")
	assert_eq(s.reg_q(1), 0, "同一沿 FF1 必须看到旧 q0=0（两相提交，不穿透）")
	s.set_source(0, 0)
	s.settle()
	s.set_source(0, 1)             # 第二个沿
	s.settle()
	assert_eq(s.reg_q(1), 1, "第二个沿 FF1 才采到 q0=1")


func test_toggle_flips_each_edge() -> void:
	var s = _sim(_nl_toggle())
	s.settle()
	for k in 6:
		s.set_source(0, 1)
		s.settle()
		assert_eq(s.reg_q(0), (k + 1) % 2, "第 %d 个沿后 Q 翻转" % (k + 1))
		s.set_source(0, 0)
		s.settle()


# ===== 纹波计数器 =====
func test_ripple_4bit_one_edge() -> void:
	var s = _sim(_nl_ripple(4))
	s.set_source(1, 1)             # D = 常 1
	s.set_source(0, 0)
	s.settle()
	assert_eq([s.reg_q(0), s.reg_q(1), s.reg_q(2), s.reg_q(3)], [0, 0, 0, 0])
	s.set_source(0, 1)             # 一个上升沿
	s.settle()
	assert_eq([s.reg_q(0), s.reg_q(1), s.reg_q(2), s.reg_q(3)], [1, 1, 1, 1],
			"事件链同刻推完整条纹波链（无需旧内核 _cascade_regs 补算）")
	s.set_source(0, 0)             # 下降沿
	s.settle()
	assert_eq([s.reg_q(0), s.reg_q(1), s.reg_q(2), s.reg_q(3)], [1, 1, 1, 1])
	var h: int = _state_hash(s)
	s.settle()
	s.settle()
	assert_eq(_state_hash(s), h, "无新沿时重复 settle 幂等")


# ===== 毛刺抑制（惯性延迟）=====
func test_glitch_suppressed_same_time() -> void:
	var s = _sim(_nl_not2())
	s.settle()
	s.set_source(0, 1)
	s.set_source(0, 0)             # 同刻脉冲：pending 被覆盖
	s.settle()
	assert_eq(s.net_value(0), 0, "源 net 从未涨起来")
	assert_eq(s.net_value(2), 0, "下游输出不受毛刺影响")


func test_glitch_suppressed_short_pulse() -> void:
	# 源涨 1 tick 后落回：脉宽 < 门延迟，输出端不应出现脉冲
	var s = _sim(_nl_not2())
	s.settle()
	s.set_source(0, 1)
	s.advance(1)                   # 源 net 涨起，一级 NOT 输出还没到 firing 时刻
	s.set_source(0, 0)
	s.settle()
	assert_eq(s.net_value(1), 1, "一级 NOT 输出保持上电值 1（短脉冲被惯性延迟吃掉）")
	assert_eq(s.net_value(2), 0, "二级输出保持 0")


# ===== 确定性 =====
func test_deterministic_across_runs() -> void:
	var nl := _nl_ripple(4)
	var a = _sim(nl)
	var b = _sim(nl)
	for s in [a, b]:
		s.set_source(1, 1)
		s.settle()
		for k in 10:
			s.set_source(0, 1)
			s.settle()
			s.set_source(0, 0)
			s.settle()
	assert_eq(_state_hash(a), _state_hash(b), "同网表同操作序列 ⇒ 逐位一致")


func test_deterministic_across_step_granularity() -> void:
	var nl := _nl_toggle()
	var a = _sim(nl)
	var b = _sim(nl)
	a.set_source(0, 1)
	b.set_source(0, 1)
	a.advance(60)                  # 一步 60 tick
	for k in 60:
		b.advance(1)               # 60 步各 1 tick
	assert_eq(_state_hash(a), _state_hash(b), "推进粒度不影响结果（预算只影响跑多久）")


# ===== 快照 / 回放 =====
func test_snapshot_restore_replays() -> void:
	var s = _sim(_nl_toggle_clknet())
	s.add_clock(1, 5)              # 内部时钟：半周期 5，状态随时间演化
	s.settle()
	s.run_until(12)
	var snap: Dictionary = s.snapshot()
	var hash_at_snap: int = _state_hash(s)
	s.run_until(32)
	var hash_later: int = _state_hash(s)
	assert_ne(hash_later, hash_at_snap)
	s.load_state(snap)
	assert_eq(_state_hash(s), hash_at_snap, "恢复快照回到当时状态")
	s.run_until(32)
	assert_eq(_state_hash(s), hash_later, "快照续跑与原来逐位一致（可回放）")


# ===== LED =====
func test_led_or_inputs() -> void:
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var led: int = nl.add_device(SWNetlist.DEV_LED, 0, (1 << DIR_A) | (1 << SwDefine.SW_Dir.DOWN))
	nl.set_pin(s0, DIR_Q, 1)
	nl.set_pin(s1, DIR_Q, 2)
	nl.set_pin(led, DIR_A, 1)
	nl.set_pin(led, SwDefine.SW_Dir.DOWN, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_driver(0, s0)
	nl.add_driver(1, s1)
	nl.finalize()
	var s = _sim(nl)
	s.settle()
	assert_eq(s.led_level(0), 0)
	s.set_source(1, 1)
	s.settle()
	assert_eq(s.led_level(0), 1, "任一输入为高即亮（OR）")
	s.set_source(0, 1)
	s.settle()
	assert_eq(s.led_level(0), 1)
	s.set_source(0, 0)
	s.set_source(1, 0)
	s.settle()
	assert_eq(s.led_level(0), 0)


# ===== 周期时钟（预排事件，Phase B 内核侧）=====
func test_clock_pre_scheduled_edges() -> void:
	var nl := _nl_dff_clknet()
	var s = _sim(nl)
	s.set_source(0, 1)             # D = 1（唯一源）
	s.settle()
	var ci: int = s.add_clock(1, 10)   # clk net1 独占驱动，半周期 10
	assert_eq(ci, 0)
	s.run_until(100)
	assert_eq(s.sim_time, 100, "整数时间精确推进")
	assert_eq(s.edges_sampled, 5, "100 tick 共 10 个沿，其中 5 个上升沿被采样")
	assert_eq(s.reg_q(0), 1, "第一个上升沿（t=10）已采 D=1")
	assert_eq(s.nets[0].flip_count, 10, "clk net 翻 10 次")


func test_settle_stops_at_next_clock_edge() -> void:
	# clk net1 独占驱动 + NOT(net1→net2)：上电种子在 t=1 收敛，时钟沿在 t=10
	var nl := SWNetlist.new()
	var g: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	nl.set_pin(g, DIR_A, 1)
	nl.set_pin(g, DIR_Q, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_driver(1, g)
	nl.finalize()
	var s = _sim(nl)
	s.add_clock(1, 10)
	assert_true(s.settle(), "settle 收敛组合种子")
	assert_true(s.sim_time < 10, "settle 不执行时钟沿事件")
	assert_false(s.heap.is_empty(), "沿事件留在堆里")
	var ev: Array = s.heap.peek_min()
	assert_eq(ev[0], 10, "堆顶是 t=10 的沿")
	assert_true(s.run_until_next_edge(), "单步到沿")
	assert_eq(s.sim_time, 10)
	assert_eq(s.net_value(0), 1, "沿上 clk 涨起")