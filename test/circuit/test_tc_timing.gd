extends GutTest

# ==========================================================================
# TC 内核 Phase C 验收：时序分析器（指南 §8 / §11 阶段 C）。
#
# 1) longest_path_to_registers：已知 N 级 NOT 链 → 延迟恰为 N；分支取最长；
#    D 脚 net 还有扇出时路径穿过它走到更远的 D（标准 STA 口径）；
#    Q 直连 D（移位寄存器）延迟 0。
# 2) 建立时间校验：拉长组合链，绿/黄/红三档 + 违例超出量准确（指南验收）。
# 3) 环振：3 级反相环 cycle=true、D=3、f=1000/(2·3·5)=33.33MHz；1 级环 100MHz。
# 4) 裸输入→D 路径单独报（附录 A：提示加输入寄存器）。
# 5) 8 位同步计数器（复用 test_tc_counter 的真实拓扑）：关键路径 10 tick，
#    周期 20 → 绿，余量 10。
# 6) 确定性：同一仿真两次 analyze 结果逐字段相等。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_tc_timing.gd
# ==========================================================================

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
const TCTiming := preload("res://domain/circuit/sim/tc/sw_tc_timing.gd")
const CounterTest := preload("res://test/circuit/test_tc_counter.gd")


# ===== 网表搭建器（与 test_tc_counter 同款）=====
class Builder:
	extends RefCounted
	const DQ: int = SwDefine.SW_Dir.RIGHT
	const DCLK: int = SwDefine.SW_Dir.UP
	const DD: int = SwDefine.SW_Dir.LEFT
	const IN_DIRS: Array = [SwDefine.SW_Dir.LEFT, SwDefine.SW_Dir.DOWN, SwDefine.SW_Dir.UP]
	var nl: SWNetlist = SWNetlist.new()
	var _ids: Array = []
	var _drv: Array = []

	func net(id: int) -> void:
		if not _ids.has(id):
			_ids.append(id)

	func src(out_id: int) -> int:
		net(out_id)
		var dev: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DQ, 0)
		nl.set_pin(dev, DQ, out_id)
		_drv.append([out_id, dev])
		return dev

	func not_gate(in_id: int, out_id: int) -> int:
		net(in_id)
		net(out_id)
		var dev: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DQ, 1 << DD)
		nl.set_pin(dev, DD, in_id)
		nl.set_pin(dev, DQ, out_id)
		_drv.append([out_id, dev])
		return dev

	func and_gate(ins: Array, out_id: int) -> int:
		assert(ins.size() <= 3)
		net(out_id)
		var im: int = 0
		for k in ins.size():
			net(int(ins[k]))
			im |= 1 << int(IN_DIRS[k])
		var dev: int = nl.add_device(SWNetlist.DEV_AND, 1 << DQ, im)
		for k in ins.size():
			nl.set_pin(dev, int(IN_DIRS[k]), int(ins[k]))
		nl.set_pin(dev, DQ, out_id)
		_drv.append([out_id, dev])
		return dev

	func reg(clk_id: int, d_id: int, q_id: int) -> int:
		net(clk_id)
		net(d_id)
		net(q_id)
		var dev: int = nl.add_device(SWNetlist.DEV_REG, 1 << DQ, (1 << DCLK) | (1 << DD))
		nl.set_pin(dev, DQ, q_id)
		nl.set_reg_pins(dev, clk_id, d_id)
		_drv.append([q_id, dev])
		return dev

	func finalize() -> SWNetlist:
		_ids.sort()
		for id in _ids:
			nl.add_net(int(id))
		for p in _drv:
			nl.add_driver(nl.net_id_to_index[int(p[0])], int(p[1]))
		nl.finalize()
		return nl


# Q0(net2) → n 级 NOT 链（net 10..10+n-1）→ D1；Q1=net3。clk=net1。
func _nl_chain(n: int) -> SWNetlist:
	var b := Builder.new()
	b.net(1)
	b.reg(1, 4, 2)               # dff0：D=net4（浮空），Q=net2
	var prev: int = 2
	for k in n:
		var out: int = 10 + k
		b.not_gate(prev, out)
		prev = out
	b.reg(1, prev, 3)            # dff1：D=链尾，Q=net3
	return b.finalize()


func _analyze(nl: SWNetlist, hp: int = -1) -> Dictionary:
	var sim = TCSim.new()
	sim.setup(nl)
	if hp > 0:
		sim.add_clock(1, hp, 0)
	var t = TCTiming.new()
	return t.analyze(sim)


# ===== 1) 已知链长 =====
func test_known_not_chain_delay() -> void:
	var r: Dictionary = _analyze(_nl_chain(4))
	assert_eq(int(r["path_delay"]), 4, "4 级 NOT 链延迟=4")
	assert_eq(int(r["from"]), 0)
	assert_eq(int(r["to"]), 1)
	assert_eq(r["nodes"].size(), 5, "路径 5 个 net（Q + 4 级输出）")
	assert_eq(r["gates"].size(), 4)
	assert_false(bool(r["cycle"]))


func test_shift_direct_zero_delay() -> void:
	var b := Builder.new()
	b.net(1)
	b.src(2)                     # D0 输入
	b.reg(1, 2, 3)               # dff0 Q=net3
	b.reg(1, 3, 4)               # dff1 D=net3=Q0（直连）
	var r: Dictionary = _analyze(b.finalize())
	assert_eq(int(r["reg_paths"][0]["delay"]), 0, "Q 直连 D 延迟 0")
	assert_eq(int(r["reg_paths"][0]["to_dff"]), 1)
	assert_eq(int(r["path_delay"]), 0)


func test_branch_takes_longest() -> void:
	var b := Builder.new()
	b.net(1)
	b.reg(1, 5, 2)               # dff0 Q=net2
	b.not_gate(2, 10)
	b.not_gate(10, 11)           # 短支 2 级 → D1=net11
	b.reg(1, 11, 3)
	var prev: int = 2
	for k in 5:
		var out: int = 20 + k
		b.not_gate(prev, out)
		prev = out               # 长支 5 级 → D2=net24
	b.reg(1, prev, 4)
	var r: Dictionary = _analyze(b.finalize())
	assert_eq(int(r["path_delay"]), 5, "分支取最长 5")
	assert_eq(int(r["to"]), 2, "最长路径终点是 dff2")
	assert_eq(int(r["reg_paths"][0]["delay"]), 5)


func test_d_net_fanout_continues() -> void:
	# Q0 → 3 级 → X(net12, 是 D1) → 再 2 级 → D2(net14)：最长 5 穿过 D1。
	var b := Builder.new()
	b.net(1)
	b.reg(1, 5, 2)
	b.not_gate(2, 10)
	b.not_gate(10, 11)
	b.not_gate(11, 12)
	b.reg(1, 12, 3)              # dff1 D=net12
	b.not_gate(12, 13)
	b.not_gate(13, 14)
	b.reg(1, 14, 4)              # dff2 D=net14
	var r: Dictionary = _analyze(b.finalize())
	assert_eq(int(r["path_delay"]), 5, "D 脚扇出继续：3+2=5")
	assert_eq(int(r["to"]), 2)
	assert_eq(int(r["reg_paths"][0]["to_dff"]), 2)


# ===== 2) 建立时间三档 + 违例超出量（指南验收：拉长组合链准确报告）=====
func test_setup_green_yellow_red() -> void:
	# 周期 6（hp=3）：n=4 余量 2 绿；n=5 余量 1 黄；n=6 余量 0 黄；n=7 超 1 红。
	var cases: Array = [[4, "green", 0], [5, "yellow", 0], [6, "yellow", 0], [7, "red", 1], [9, "red", 3]]
	for c in cases:
		var sim = TCSim.new()
		sim.setup(_nl_chain(int(c[0])))
		sim.add_clock(1, 3, 0)
		var t = TCTiming.new()
		t.analyze(sim)
		var rep: Dictionary = t.setup_report()
		var e: Dictionary = rep["entries"][0]
		assert_eq(int(e["delay"]), int(c[0]), "链长 %d 延迟" % int(c[0]))
		assert_eq(int(e["period"]), 6, "周期=2×hp=6")
		assert_eq(String(e["status"]), String(c[1]), "n=%d 应为 %s" % [int(c[0]), String(c[1])])
		assert_eq(int(e["overshoot"]), int(c[2]), "n=%d 超出量 %d" % [int(c[0]), int(c[2])])
		assert_eq(String(rep["worst_status"]), String(c[1]))
		if c[1] == "red":
			assert_eq(rep["violations"].size(), 1)


func test_setup_explicit_period_override() -> void:
	var sim = TCSim.new()
	sim.setup(_nl_chain(7))
	sim.add_clock(1, 3, 0)
	var t = TCTiming.new()
	t.analyze(sim)
	var rep: Dictionary = t.setup_report(10)   # 放宽周期到 10
	assert_eq(String(rep["entries"][0]["status"]), "green", "周期 10 余量 3 → 绿")
	assert_eq(int(rep["entries"][0]["margin"]), 3)


func test_external_clock_status() -> void:
	# clk 由外部源驱动（无内部 clock）→ period=-1 → external，不判档。
	var sim = TCSim.new()
	sim.setup(_nl_chain(7))
	var t = TCTiming.new()
	t.analyze(sim)
	var rep: Dictionary = t.setup_report()
	assert_eq(String(rep["entries"][0]["status"]), "external")
	assert_eq(String(rep["worst_status"]), "green", "无违例时 worst 保持 green")


# ===== 3) 环振频率 =====
func test_ring3_cycle_and_frequency() -> void:
	var b := Builder.new()
	b.net(1)
	b.src(1)                     # clk 外部源
	b.not_gate(10, 11)
	b.not_gate(11, 12)
	b.not_gate(12, 10)           # 3 级环
	b.reg(1, 10, 3)              # 寄存器旁观环 net
	var sim = TCSim.new()
	sim.setup(b.finalize())
	var t = TCTiming.new()
	var r: Dictionary = t.analyze(sim)
	assert_true(bool(r["cycle"]), "应检出组合环")
	assert_eq(r["cycles"].size(), 1)
	assert_eq(int(r["cycles"][0]["delay"]), 3, "环内门延迟和=3")
	var rings: Array = t.ring_frequencies()
	assert_eq(rings.size(), 1)
	assert_almost_eq(float(rings[0]["f_mhz"]), 33.3333, 0.01, "f=1000/(2·3·5)")
	# 环不在寄存器约束内：Q(net3) 无扇出 → 寄存器路径 0
	assert_eq(int(r["path_delay"]), 0)


func test_ring1_frequency_100mhz() -> void:
	var b := Builder.new()
	b.not_gate(10, 10)           # 1 级自环
	var sim = TCSim.new()
	sim.setup(b.finalize())
	var t = TCTiming.new()
	var r: Dictionary = t.analyze(sim)
	assert_true(bool(r["cycle"]))
	assert_eq(int(r["cycles"][0]["delay"]), 1)
	assert_almost_eq(float(t.ring_frequencies()[0]["f_mhz"]), 100.0, 0.001)
	assert_almost_eq(TCTiming.freq_mhz(20), 10.0, 0.001, "窗口 20 → 10MHz（附录 B）")
	assert_almost_eq(TCTiming.freq_mhz(200), 1.0, 0.001, "窗口 200 → 1MHz")


# ===== 4) 裸输入路径（附录 A）=====
func test_bare_input_path() -> void:
	var b := Builder.new()
	b.net(1)
	b.src(2)                     # 裸输入 net2
	b.not_gate(2, 10)
	b.not_gate(10, 11)
	b.not_gate(11, 12)
	b.not_gate(12, 13)           # 4 级 → D0=net13
	b.reg(1, 13, 3)
	var sim = TCSim.new()
	sim.setup(b.finalize())
	sim.add_clock(1, 2, 0)       # 周期 4
	var t = TCTiming.new()
	var r: Dictionary = t.analyze(sim)
	assert_eq(int(r["input_path_delay"]), 4)
	assert_eq(int(r["input_from"]), 0)
	assert_eq(int(r["input_to"]), 0)
	var rep: Dictionary = t.setup_report()
	var ie: Dictionary = rep["input_entries"][0]
	assert_true(bool(ie["bare_input"]))
	assert_eq(String(ie["status"]), "yellow", "周期 4 延迟 4 余量 0 → 黄")
	# 拉长到 5 级 → 违例超出 1
	var b2 := Builder.new()
	b2.net(1)
	b2.src(2)
	var prev: int = 2
	for k in 5:
		var out: int = 10 + k
		b2.not_gate(prev, out)
		prev = out
	b2.reg(1, prev, 3)
	var sim2 = TCSim.new()
	sim2.setup(b2.finalize())
	sim2.add_clock(1, 2, 0)
	var t2 = TCTiming.new()
	t2.analyze(sim2)
	var rep2: Dictionary = t2.setup_report()
	assert_eq(String(rep2["input_entries"][0]["status"]), "red")
	assert_eq(int(rep2["input_entries"][0]["overshoot"]), 1, "裸输入违例超出 1 tick")
	assert_eq(String(rep2["worst_status"]), "red")


# ===== 5) 真实 8 位同步计数器：关键路径 10，周期 20 绿 =====
func test_sync_counter8_critical_path() -> void:
	var ct = autofree(CounterTest.new())
	var nl: SWNetlist = ct._nl_sync_counter8()
	var sim = TCSim.new()
	sim.setup(nl, [1])
	sim.add_clock(1, 10, 0)
	var t = TCTiming.new()
	var r: Dictionary = t.analyze(sim)
	assert_eq(int(r["path_delay"]), 10, "Q0→T7(5)→XOR7(5)→D7 = 10 tick")
	assert_eq(int(r["to"]), 7, "关键路径终点 dff7")
	assert_false(bool(r["cycle"]))
	var rep: Dictionary = t.setup_report()
	assert_eq(int(rep["entries"][7]["period"]), 20)
	assert_eq(int(rep["entries"][7]["delay"]), 5, "dff7 自身出发路径 Q7→XOR7→D7 = 5")
	assert_eq(int(rep["entries"][7]["margin"]), 15)
	assert_eq(String(rep["worst_status"]), "green")
	assert_eq(rep["violations"].size(), 0)


# ===== 6) 确定性 =====
func test_deterministic_across_runs() -> void:
	var nl: SWNetlist = _nl_chain(6)
	var sim = TCSim.new()
	sim.setup(nl)
	sim.add_clock(1, 3, 0)
	var t1 = TCTiming.new()
	var r1: Dictionary = t1.analyze(sim)
	var t2 = TCTiming.new()
	var r2: Dictionary = t2.analyze(sim)
	assert_eq(r1, r2, "同一仿真两次 analyze 逐字段相等")
	var sim2 = TCSim.new()
	sim2.setup(nl)
	sim2.add_clock(1, 3, 0)
	var t3 = TCTiming.new()
	assert_eq(t3.analyze(sim2), r1, "重建仿真结果一致")