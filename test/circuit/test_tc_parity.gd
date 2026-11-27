extends GutTest

# ==========================================================================
# TC 新内核 vs 旧内核（SWCircuitBundle = 编译器 + SWLogicRuntime + 收敛补算）
# 对拍。指南 Phase A 验收：同一份 SWNetlist，新旧并存，真值表 / 波形逐位一致。
#
# 对拍协议（见 docs/异步离散事件仿真重构计划.md 的语义差异分析）：
#   旧：set_input + tick_fast（bundle 内含 _cascade_regs / _settle_loops 收敛）
#   新：set_source + settle（事件驱动收敛）
#   每个相位后比全部 net 值 + 全部寄存器 Q。
#
# 只对拍「沿间已收敛」的电路：旧内核 D 读拍前快照、新内核 D 读沿时刻，
# 两者在沿间收敛时等价；clk→组合→D 的假时序接法是对拍禁区（指南要修的正是它）。
# 环振电路不对拍：旧内核 _settle_loops 强行收敛到不动点，新内核如实振荡 ——
# 这是有意的语义升级，不是回归（test_tc_kernel 已单独验收环振周期）。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_tc_parity.gd
# ==========================================================================

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")

const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const DIR_A: int = SwDefine.SW_Dir.LEFT
const DIR_B: int = SwDefine.SW_Dir.DOWN


func _old_bundle(nl: SWNetlist) -> SWCircuitBundle:
	var b := SWCircuitBundle.new()
	var ins: Array = []
	for i in nl.src_devs.size():
		ins.append({"name": "s%d" % i, "dev": nl.src_devs[i]})
	b.setup_from_netlist(nl, ins, [])
	return b


func _new_sim(nl: SWNetlist) -> RefCounted:
	var s = TCSim.new()
	s.setup(nl)
	return s


func _assert_parity(old: SWCircuitBundle, new: RefCounted, ctx: String) -> void:
	var net_n: int = old.netlist.net_count()
	for ni in net_n:
		assert_eq(new.net_value(ni), old.runtime.slot_vals[ni], "%s net%d 值一致" % [ctx, ni])
	var regs: PackedInt32Array = old.snapshot_regs()
	for i in new.dffs.size():
		assert_eq(new.reg_q(i), regs[i * 2], "%s reg%d Q 一致" % [ctx, i])


func _drive(old: SWCircuitBundle, new: RefCounted, vals: Array) -> void:
	for i in vals.size():
		old.set_input("s%d" % i, vals[i])
		new.set_source(i, vals[i])
	old.tick_fast()
	new.settle()


# ===== 组合电路真值表扫描 =====
func _nl_comb() -> SWNetlist:
	# s0(net1) s1(net2)；NOT(net1)→net3；AND(net2,net3)→net4；NOT(net4)→net5
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var g0: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	var g1: int = nl.add_device(SWNetlist.DEV_AND, 1 << DIR_Q, (1 << DIR_A) | (1 << DIR_B))
	var g2: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	nl.set_pin(s0, DIR_Q, 1)
	nl.set_pin(s1, DIR_Q, 2)
	nl.set_pin(g0, DIR_A, 1)
	nl.set_pin(g0, DIR_Q, 3)
	nl.set_pin(g1, DIR_A, 2)
	nl.set_pin(g1, DIR_B, 3)
	nl.set_pin(g1, DIR_Q, 4)
	nl.set_pin(g2, DIR_A, 4)
	nl.set_pin(g2, DIR_Q, 5)
	for i in 5:
		nl.add_net(i + 1)
	nl.add_driver(0, s0)
	nl.add_driver(1, s1)
	nl.add_driver(2, g0)
	nl.add_driver(3, g1)
	nl.add_driver(4, g2)
	nl.finalize()
	return nl


func test_parity_comb_truth_table() -> void:
	var nl := _nl_comb()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	_drive(old, new, [0, 0])
	_assert_parity(old, new, "上电(0,0)")
	for a in 2:
		for b in 2:
			_drive(old, new, [a, b])
			_assert_parity(old, new, "comb(%d,%d)" % [a, b])
	# 回扫一遍（历史路径不同，结果必须仍一致）
	for a in 2:
		for b in 2:
			_drive(old, new, [a, b])
			_assert_parity(old, new, "回扫(%d,%d)" % [a, b])


func test_parity_wired_and() -> void:
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	nl.set_pin(s0, DIR_Q, 1)
	nl.set_pin(s1, DIR_Q, 1)
	nl.add_net(1)
	nl.add_driver(0, s0)
	nl.add_driver(0, s1)
	nl.finalize()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	for a in 2:
		for b in 2:
			_drive(old, new, [a, b])
			_assert_parity(old, new, "线与(%d,%d)" % [a, b])


# ===== 寄存器电路：沿语义对拍 =====
func _nl_ripple4() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var one: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var regs: Array[int] = []
	for i in 4:
		var dev: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
		nl.set_pin(dev, DIR_Q, 3 + i)
		nl.set_reg_pins(dev, 1 if i == 0 else 3 + i - 1, 2)
		regs.append(dev)
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(one, DIR_Q, 2)
	nl.add_net(1)
	nl.add_net(2)
	for i in 4:
		nl.add_net(3 + i)
	nl.add_driver(0, clk)
	nl.add_driver(1, one)
	for i in 4:
		nl.add_driver(2 + i, regs[i])
	nl.finalize()
	return nl


func test_parity_ripple4_waveform() -> void:
	var nl := _nl_ripple4()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	_drive(old, new, [0, 1])       # clk=0 对齐，D=常1
	_assert_parity(old, new, "ripple 对齐")
	for k in 6:
		_drive(old, new, [1, 1])
		_assert_parity(old, new, "ripple 上升沿%d" % (k + 1))
		_drive(old, new, [0, 1])
		_assert_parity(old, new, "ripple 下降沿%d" % (k + 1))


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


func test_parity_toggle_waveform() -> void:
	var nl := _nl_toggle()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	_drive(old, new, [0])
	_assert_parity(old, new, "toggle 对齐")
	for k in 8:
		_drive(old, new, [1])
		_assert_parity(old, new, "toggle 沿%d" % (k + 1))
		_drive(old, new, [0])
		_assert_parity(old, new, "toggle 落%d" % (k + 1))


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
	for i in 4:
		nl.add_net(i + 1)
	nl.add_driver(0, clk)
	nl.add_driver(1, din)
	nl.add_driver(2, r0)
	nl.add_driver(3, r1)
	nl.finalize()
	return nl


func test_parity_shift2_waveform() -> void:
	var nl := _nl_shift2()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	var pattern: Array[int] = [1, 0, 1, 1, 0, 0, 1, 0]
	_drive(old, new, [0, 0])
	_assert_parity(old, new, "shift2 对齐")
	for k in pattern.size():
		_drive(old, new, [1, pattern[k]])
		_assert_parity(old, new, "shift2 沿%d(in=%d)" % [k + 1, pattern[k]])
		_drive(old, new, [0, pattern[k]])
		_assert_parity(old, new, "shift2 落%d" % (k + 1))


# ===== LED =====
func test_parity_led_or() -> void:
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var led: int = nl.add_device(SWNetlist.DEV_LED, 0, (1 << DIR_A) | (1 << DIR_B))
	nl.set_pin(s0, DIR_Q, 1)
	nl.set_pin(s1, DIR_Q, 2)
	nl.set_pin(led, DIR_A, 1)
	nl.set_pin(led, DIR_B, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_driver(0, s0)
	nl.add_driver(1, s1)
	nl.finalize()
	var old := _old_bundle(nl)
	var new := _new_sim(nl)
	for a in 2:
		for b in 2:
			_drive(old, new, [a, b])
			_assert_parity(old, new, "led(%d,%d)" % [a, b])
			assert_eq(new.led_level(0), old.runtime.led_group_level(0), "LED OR 一致")


# ===== 随机组合 DAG 批量对拍 =====
func _nl_random_dag(rng: RandomNumberGenerator, ns: int, ng: int) -> SWNetlist:
	var nl := SWNetlist.new()
	var srcs: Array[int] = []
	for i in ns:
		var dev: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
		nl.set_pin(dev, DIR_Q, i + 1)
		srcs.append(dev)
	var gate_devs: Array[int] = []
	for j in ng:
		var out_net: int = ns + j + 1
		var earlier: int = out_net - 1        # 只接更早的 net → 无环拓扑序
		var kind: int = SWNetlist.DEV_NOT if earlier < 2 or rng.randi_range(0, 1) == 0 else SWNetlist.DEV_AND
		var dev: int
		if kind == SWNetlist.DEV_NOT:
			dev = nl.add_device(kind, 1 << DIR_Q, 1 << DIR_A)
			nl.set_pin(dev, DIR_A, rng.randi_range(1, earlier))
		else:
			dev = nl.add_device(kind, 1 << DIR_Q, (1 << DIR_A) | (1 << DIR_B))
			var a: int = rng.randi_range(1, earlier)
			var b: int = rng.randi_range(1, earlier)
			nl.set_pin(dev, DIR_A, a)
			nl.set_pin(dev, DIR_B, b)
		nl.set_pin(dev, DIR_Q, out_net)
		gate_devs.append(dev)
	for i in ns + ng:
		nl.add_net(i + 1)
	for i in ns:
		nl.add_driver(i, srcs[i])
	for j in ng:
		nl.add_driver(ns + j, gate_devs[j])
	nl.finalize()
	return nl


func test_parity_random_dag_batch() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261121
	for case in 12:
		var ns: int = rng.randi_range(2, 6)
		var ng: int = rng.randi_range(3, 10)
		var nl := _nl_random_dag(rng, ns, ng)
		var old := _old_bundle(nl)
		var new := _new_sim(nl)
		var vals: Array = []
		for i in ns:
			vals.append(0)
		_drive(old, new, vals)
		_assert_parity(old, new, "dag%d 上电" % case)
		for step in 8:
			for i in ns:
				vals[i] = rng.randi_range(0, 1)
			_drive(old, new, vals)
			_assert_parity(old, new, "dag%d step%d" % [case, step])