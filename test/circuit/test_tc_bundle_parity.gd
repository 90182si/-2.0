extends GutTest

# ==========================================================================
# SWCircuitBundle 级新旧对拍：TC 路由（use_tc / enable_tc）走完整名称接口
# （set_input / write_input_bits / tick / tick_fast / output_level /
#  read_output_bits / snapshot_regs / apply_reg_state / reset），
# 与旧内核 bundle 逐位一致。指南 Phase A「新旧并存 + 开关」的集成验收。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_tc_bundle_parity.gd
# ==========================================================================

const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const DIR_A: int = SwDefine.SW_Dir.LEFT
const DIR_B: int = SwDefine.SW_Dir.DOWN


# ins 按 nl.src_devs 序命名 s0..；outs 按 nl.led_devs 序命名 o0..
func _bundle(nl: SWNetlist, tc_on: bool) -> SWCircuitBundle:
	var b := SWCircuitBundle.new()
	var ins: Array = []
	for i in nl.src_devs.size():
		ins.append({"name": "s%d" % i, "dev": nl.src_devs[i]})
	var outs: Array = []
	for i in nl.led_devs.size():
		outs.append({"name": "o%d" % i, "dev": nl.led_devs[i]})
	b.setup_from_netlist(nl, ins, outs)
	if tc_on:
		b.enable_tc(true)
	return b


func _drive_pair(old: SWCircuitBundle, new: SWCircuitBundle, vals: Array) -> void:
	for i in vals.size():
		old.set_input("s%d" % i, vals[i])
		new.set_input("s%d" % i, vals[i])
	old.tick_fast()
	new.tick_fast()


func _assert_pair(old: SWCircuitBundle, new: SWCircuitBundle, ctx: String) -> void:
	var net_n: int = old.netlist.net_count()
	for ni in net_n:
		assert_eq(new.tc.net_value(ni), old.runtime.slot_vals[ni], "%s net%d" % [ctx, ni])
	for i in old.netlist.reg_devs.size():
		assert_eq(new.tc.reg_q(i), old.runtime.reg_state[i * 2], "%s reg%d Q" % [ctx, i])
	for nm in old.output_names():
		assert_eq(new.output_level(nm), old.output_level(nm), "%s 输出 %s" % [ctx, nm])
	assert_eq(new.reg_q_text(), old.reg_q_text(), "%s reg_q_text" % ctx)
	var names: Array = old.output_names()
	assert_eq(new.read_output_bits(names), old.read_output_bits(names), "%s 位图" % ctx)


# ===== 网表（带 LED 输出口）=====
func _nl_comb() -> SWNetlist:
	var nl := SWNetlist.new()
	var s0: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var s1: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var g0: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	var g1: int = nl.add_device(SWNetlist.DEV_AND, 1 << DIR_Q, (1 << DIR_A) | (1 << DIR_B))
	var g2: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	var led: int = nl.add_device(SWNetlist.DEV_LED, 0, 1 << DIR_A)
	nl.set_pin(s0, DIR_Q, 1)
	nl.set_pin(s1, DIR_Q, 2)
	nl.set_pin(g0, DIR_A, 1)
	nl.set_pin(g0, DIR_Q, 3)
	nl.set_pin(g1, DIR_A, 2)
	nl.set_pin(g1, DIR_B, 3)
	nl.set_pin(g1, DIR_Q, 4)
	nl.set_pin(g2, DIR_A, 4)
	nl.set_pin(g2, DIR_Q, 5)
	nl.set_pin(led, DIR_A, 5)
	for i in 5:
		nl.add_net(i + 1)
	nl.add_driver(0, s0)
	nl.add_driver(1, s1)
	nl.add_driver(2, g0)
	nl.add_driver(3, g1)
	nl.add_driver(4, g2)
	nl.finalize()
	return nl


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
		var led: int = nl.add_device(SWNetlist.DEV_LED, 0, 1 << DIR_A)
		nl.set_pin(led, DIR_A, 3 + i)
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


func _nl_toggle() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var g: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_A)
	var led: int = nl.add_device(SWNetlist.DEV_LED, 0, 1 << DIR_A)
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(reg, DIR_Q, 2)
	nl.set_reg_pins(reg, 1, 3)
	nl.set_pin(g, DIR_A, 2)
	nl.set_pin(g, DIR_Q, 3)
	nl.set_pin(led, DIR_A, 2)
	nl.add_net(1)
	nl.add_net(2)
	nl.add_net(3)
	nl.add_driver(0, clk)
	nl.add_driver(1, reg)
	nl.add_driver(2, g)
	nl.finalize()
	return nl


func _nl_shift2() -> SWNetlist:
	var nl := SWNetlist.new()
	var clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var din: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var r0: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var r1: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q, (1 << DIR_CLK) | (1 << DIR_D))
	var l0: int = nl.add_device(SWNetlist.DEV_LED, 0, 1 << DIR_A)
	var l1: int = nl.add_device(SWNetlist.DEV_LED, 0, 1 << DIR_A)
	nl.set_pin(clk, DIR_Q, 1)
	nl.set_pin(din, DIR_Q, 2)
	nl.set_pin(r0, DIR_Q, 3)
	nl.set_reg_pins(r0, 1, 2)
	nl.set_pin(r1, DIR_Q, 4)
	nl.set_reg_pins(r1, 1, 3)
	nl.set_pin(l0, DIR_A, 3)
	nl.set_pin(l1, DIR_A, 4)
	for i in 4:
		nl.add_net(i + 1)
	nl.add_driver(0, clk)
	nl.add_driver(1, din)
	nl.add_driver(2, r0)
	nl.add_driver(3, r1)
	nl.finalize()
	return nl


# ===== 用例 =====
func test_bundle_comb_truth_table() -> void:
	var nl := _nl_comb()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	assert_true(new.use_tc and new.tc != null, "enable_tc 生效")
	assert_false(old.use_tc, "旧 bundle 不受影响")
	for a in 2:
		for b in 2:
			_drive_pair(old, new, [a, b])
			_assert_pair(old, new, "comb(%d,%d)" % [a, b])


func test_bundle_ripple_waveform() -> void:
	var nl := _nl_ripple4()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	_drive_pair(old, new, [0, 1])
	_assert_pair(old, new, "ripple 对齐")
	for k in 6:
		_drive_pair(old, new, [1, 1])
		_assert_pair(old, new, "ripple 升%d" % (k + 1))
		_drive_pair(old, new, [0, 1])
		_assert_pair(old, new, "ripple 落%d" % (k + 1))


func test_bundle_toggle_waveform() -> void:
	var nl := _nl_toggle()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	_drive_pair(old, new, [0])
	for k in 8:
		_drive_pair(old, new, [1])
		_assert_pair(old, new, "toggle 沿%d" % (k + 1))
		_drive_pair(old, new, [0])
		_assert_pair(old, new, "toggle 落%d" % (k + 1))


func test_bundle_shift2_waveform() -> void:
	var nl := _nl_shift2()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	var pattern: Array[int] = [1, 0, 1, 1, 0, 0, 1, 0]
	_drive_pair(old, new, [0, 0])
	for k in pattern.size():
		_drive_pair(old, new, [1, pattern[k]])
		_assert_pair(old, new, "shift2 沿%d" % (k + 1))
		_drive_pair(old, new, [0, pattern[k]])
		_assert_pair(old, new, "shift2 落%d" % (k + 1))


func test_bundle_tick_result_parity() -> void:
	var nl := _nl_shift2()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	_drive_pair(old, new, [0, 0])  # 旧内核首拍只对齐不采样：先 clk=0 对齐
	var pattern: Array[int] = [1, 1, 0, 1, 0]
	for k in pattern.size():
		old.set_input("s0", 1)
		new.set_input("s0", 1)
		old.set_input("s1", pattern[k])
		new.set_input("s1", pattern[k])
		var ro: SWSimResult = old.tick()
		var rn: SWSimResult = new.tick()
		assert_eq(rn.net_levels, ro.net_levels, "tick%d net_levels" % k)
		assert_eq(rn.reg_q, ro.reg_q, "tick%d reg_q" % k)
		assert_eq(rn.led_levels, ro.led_levels, "tick%d led_levels" % k)
		assert_eq(rn.any_change, ro.any_change, "tick%d any_change" % k)
		assert_eq(rn.changed_nets, ro.changed_nets, "tick%d changed_nets" % k)
		# 低相位
		old.set_input("s0", 0)
		new.set_input("s0", 0)
		ro = old.tick()
		rn = new.tick()
		assert_eq(rn.net_levels, ro.net_levels, "tick%d 低相位 net_levels" % k)


func test_bundle_reg_state_transfer() -> void:
	# 旧 bundle 跑几个沿 → snapshot_regs 灌进 TC bundle（分屏接管边界）→ 续跑一致
	var nl := _nl_shift2()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	_drive_pair(old, new, [0, 0])  # clk=0 对齐（旧首拍只对齐）
	for k in 3:
		_drive_pair(old, new, [1, 1])
		_drive_pair(old, new, [0, 1])
	var st: PackedInt32Array = old.snapshot_regs()
	var fresh := _bundle(nl, true)
	fresh.apply_reg_state(st)
	# 源电平也搬（接管时边界层会重写输入；这里显式对齐）
	for i in nl.src_devs.size():
		fresh.set_input("s%d" % i, old.input_level("s%d" % i))
	fresh.tick_fast()
	for k in 4:
		_drive_pair(old, fresh, [1, (k % 2)])
		_assert_pair(old, fresh, "接管后续跑%d" % k)
		_drive_pair(old, fresh, [0, (k % 2)])
		_assert_pair(old, fresh, "接管后落%d" % k)


func test_bundle_reset_parity() -> void:
	var nl := _nl_toggle()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	for k in 3:
		_drive_pair(old, new, [1])
		_drive_pair(old, new, [0])
	old.reset()
	new.reset()
	_drive_pair(old, new, [0])
	_assert_pair(old, new, "reset 后对齐")
	for k in 4:
		_drive_pair(old, new, [1])
		_assert_pair(old, new, "reset 后沿%d" % (k + 1))
		_drive_pair(old, new, [0])


func test_bundle_write_input_bits_parity() -> void:
	var nl := _nl_comb()
	var old := _bundle(nl, false)
	var new := _bundle(nl, true)
	var names: Array = ["s0", "s1"]
	for code in 4:
		old.write_input_bits(names, code, 1)
		new.write_input_bits(names, code, 1)
		old.tick_fast()
		new.tick_fast()
		_assert_pair(old, new, "write_bits code=%d" % code)


func test_flag_setup_routing() -> void:
	var prev: bool = SwDefine.tc_sim_enabled
	SwDefine.tc_sim_enabled = true
	var nl := _nl_comb()
	var b := _bundle(nl, false)      # _bundle 不手动 enable，全靠 setup 读旗标
	assert_true(b.use_tc and b.tc != null, "旗标 true → setup 自动换心")
	SwDefine.tc_sim_enabled = false
	var b2 := _bundle(nl, false)
	assert_false(b2.use_tc or b2.tc != null, "旗标 false → 旧内核")
	assert_true(b.use_tc, "已建 bundle 不会立刻被旗标回拨影响（下一拍才懒同步）")
	SwDefine.tc_sim_enabled = prev


func test_flag_lazy_sync_mid_run() -> void:
	# UI 开关语义：只改全局旗标，bundle 下一拍自动换心；两个方向都搬状态不倒带
	var prev: bool = SwDefine.tc_sim_enabled
	SwDefine.tc_sim_enabled = false
	var nl := _nl_shift2()
	var b := _bundle(nl, false)
	var ref_old := _bundle(nl, false)
	var ref_tc := _bundle(nl, true)
	ref_old.enable_tc(false)       # 钉住参照：旗标变化不许动它（显式覆盖语义）
	_drive_pair(ref_old, b, [0, 0])
	_drive_pair(ref_old, ref_tc, [0, 0])
	for k in 3:
		_drive_pair(ref_old, b, [1, 1])
		_drive_pair(ref_old, ref_tc, [1, 1])
		_drive_pair(ref_old, b, [0, 1])
		_drive_pair(ref_old, ref_tc, [0, 1])
	assert_false(b.use_tc, "旗标 false → 旧内核")
	# 拨旗标（等价 UI CheckButton）→ 下一拍自动切 TC
	SwDefine.tc_sim_enabled = true
	_drive_pair(ref_old, b, [1, 0])
	_drive_pair(ref_old, ref_tc, [1, 0])
	assert_true(b.use_tc and b.tc != null, "旗标变化 → 懒同步换心")
	_assert_pair(ref_old, b, "中途切 TC 后")
	for k in 4:
		_drive_pair(ref_old, b, [1, k % 2])
		_drive_pair(ref_old, ref_tc, [1, k % 2])
		_assert_pair(ref_old, b, "切换后续跑沿%d" % k)
		for ni in nl.net_count():
			assert_eq(b.tc.net_value(ni), ref_tc.tc.net_value(ni), "与纯 TC 参照 net%d" % ni)
		_drive_pair(ref_old, b, [0, k % 2])
		_drive_pair(ref_old, ref_tc, [0, k % 2])
	# 旗标回拨 → 下一拍自动回旧内核，寄存器搬回不倒带
	SwDefine.tc_sim_enabled = false
	_drive_pair(ref_old, b, [1, 1])
	assert_false(b.use_tc or b.tc != null, "旗标回拨 → 回旧内核")
	for k in 3:
		_drive_pair(ref_old, b, [1, k % 2])
		_drive_pair(ref_old, b, [0, k % 2])
	for ni in nl.net_count():
		assert_eq(b.runtime.slot_vals[ni], ref_old.runtime.slot_vals[ni], "回退后 net%d" % ni)
	for i in nl.reg_devs.size():
		assert_eq(b.runtime.reg_state[i * 2], ref_old.runtime.reg_state[i * 2], "回退后 reg%d" % i)
	SwDefine.tc_sim_enabled = prev


func test_explicit_override_not_reverted() -> void:
	# 显式 enable_tc(true) 的单 bundle 覆盖（对拍用）不被懒同步回退
	var prev: bool = SwDefine.tc_sim_enabled
	SwDefine.tc_sim_enabled = false
	var nl := _nl_comb()
	var b := _bundle(nl, true)
	for k in 3:
		b.set_input("s0", k % 2)
		b.tick_fast()
		assert_true(b.use_tc and b.tc != null, "显式覆盖不被旗标 false 回退")
	SwDefine.tc_sim_enabled = prev


func test_beat_fallback_under_tc() -> void:
	var nl := _nl_comb()
	var b := _bundle(nl, true)
	var ok: bool = b.prepare_beat([], [], [])
	assert_false(ok, "TC 启用时整拍原生桥退回慢路径")
	assert_false(b.beat_ready())
	assert_true(b.beat_reason.contains("TC"), "退回原因写明 TC")