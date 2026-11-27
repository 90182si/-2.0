extends GutTest
# 组级快进引擎对拍（重构 P2：SWGroupFastForward）
#
# 验收门：快进 advance(K) 必须与逐拍 SWIoBatch.tick() **逐位零差异**
# （寄存器 Q + 全部输出），否则就是「物品在高频下行为和低频不一样」。
# 同时钉死安全边界：纹波级联电路必须被拒绝（can_advance=false），不能硬跳。
#
# 跑法（只跑这个文件，绝不跑全部）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_group_fast_forward.gd

const GFF := preload("res://domain/circuit/sim/sw_group_fast_forward.gd")
const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const NB: int = 9          # 跨两个 64 位字，覆盖位平面进位/掩码边界
const K: int = 37          # 逐拍对拍的拍数（奇数，覆盖末相位）


# ---- 电路 A：单寄存器同步翻转（D=NOT Q，主时钟）→ Tier1 counter ----
# net ID 用 0 基连续（与真实 .swcir 一致：net_id==net 下标，_compute_needs_cascade
# 直接拿 dev_clk_net 当下标走驱动图，1 基会错位误判纹波）
func _make_toggle() -> SWCircuitBundle:
	var nl := SWNetlist.new()
	var dev_clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var dev_not: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_D)
	var dev_reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(dev_clk, DIR_Q, 0)        # net0 = clk
	nl.set_pin(dev_not, DIR_D, 2)        # NOT 输入 = Q0(net2)
	nl.set_pin(dev_not, DIR_Q, 1)        # NOT 输出 = D0(net1)
	nl.set_pin(dev_reg, DIR_Q, 2)        # Q0 = net2
	nl.set_reg_pins(dev_reg, 0, 1)       # clk=net0, D=net1
	nl.add_label("clk"); nl.set_role(dev_clk, SWNetlist.ROLE_INPUT, 0)
	nl.add_label("q0"); nl.set_role(dev_reg, SWNetlist.ROLE_OUTPUT, 1)
	var n0: int = nl.add_net(0)
	var n1: int = nl.add_net(1)
	var n2: int = nl.add_net(2)
	nl.add_driver(n0, dev_clk)
	nl.add_driver(n1, dev_not)
	nl.add_driver(n2, dev_reg)
	nl.finalize()
	var b := SWCircuitBundle.new()
	b.setup_from_netlist(nl,
			[{"name": "clk", "dev": dev_clk}],
			[{"name": "q0", "dev": dev_reg}],
			[{"dev": dev_clk, "level": 0}])
	return b


# ---- 电路 B：两寄存器同步非线性（D0=NOT Q0；D1=Q0 AND Q1，主时钟）→ Tier3 ----
func _make_sync2() -> SWCircuitBundle:
	var nl := SWNetlist.new()
	var dev_clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var dev_not: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_D)
	var dev_and: int = nl.add_device(SWNetlist.DEV_AND, 1 << DIR_Q,
			(1 << DIR_D) | (1 << DIR_CLK))
	var r0: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	var r1: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(dev_clk, DIR_Q, 0)        # net0 clk
	nl.set_pin(dev_not, DIR_D, 2); nl.set_pin(dev_not, DIR_Q, 1)   # D0=NOT Q0
	nl.set_pin(dev_and, DIR_D, 2); nl.set_pin(dev_and, DIR_CLK, 4); nl.set_pin(dev_and, DIR_Q, 3)  # D1=Q0&Q1
	nl.set_pin(r0, DIR_Q, 2); nl.set_reg_pins(r0, 0, 1)            # Q0=net2
	nl.set_pin(r1, DIR_Q, 4); nl.set_reg_pins(r1, 0, 3)            # Q1=net4
	nl.add_label("clk"); nl.set_role(dev_clk, SWNetlist.ROLE_INPUT, 0)
	nl.add_label("q0"); nl.set_role(r0, SWNetlist.ROLE_OUTPUT, 1)
	nl.add_label("q1"); nl.set_role(r1, SWNetlist.ROLE_OUTPUT, 2)
	var n0: int = nl.add_net(0)
	var n1: int = nl.add_net(1)
	var n2: int = nl.add_net(2)
	var n3: int = nl.add_net(3)
	var n4: int = nl.add_net(4)
	nl.add_driver(n0, dev_clk)
	nl.add_driver(n1, dev_not)
	nl.add_driver(n2, r0)
	nl.add_driver(n3, dev_and)
	nl.add_driver(n4, r1)
	nl.finalize()
	var b := SWCircuitBundle.new()
	b.setup_from_netlist(nl,
			[{"name": "clk", "dev": dev_clk}],
			[{"name": "q0", "dev": r0}, {"name": "q1", "dev": r1}],
			[{"dev": dev_clk, "level": 0}])
	return b


# ---- 电路 C：两级纹波（下级 clk=上级 Q）→ 必须被快进拒绝 ----
func _make_ripple() -> SWCircuitBundle:
	var nl := SWNetlist.new()
	var dev_clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var dev_one: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var r0: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	var r1: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(dev_clk, DIR_Q, 0)
	nl.set_pin(dev_one, DIR_Q, 1)
	nl.set_pin(r0, DIR_Q, 2); nl.set_reg_pins(r0, 0, 1)   # clk=net0, D=常1
	nl.set_pin(r1, DIR_Q, 3); nl.set_reg_pins(r1, 2, 1)   # clk=Q0(net2) 纹波
	nl.add_label("clk"); nl.set_role(dev_clk, SWNetlist.ROLE_INPUT, 0)
	nl.add_label("d"); nl.set_role(dev_one, SWNetlist.ROLE_INPUT, 1)
	nl.add_label("q0"); nl.set_role(r0, SWNetlist.ROLE_OUTPUT, 2)
	nl.add_label("q1"); nl.set_role(r1, SWNetlist.ROLE_OUTPUT, 3)
	var n0: int = nl.add_net(0)
	var n1: int = nl.add_net(1)
	var n2: int = nl.add_net(2)
	var n3: int = nl.add_net(3)
	nl.add_driver(n0, dev_clk)
	nl.add_driver(n1, dev_one)
	nl.add_driver(n2, r0)
	nl.add_driver(n3, r1)
	nl.finalize()
	var b := SWCircuitBundle.new()
	b.setup_from_netlist(nl,
			[{"name": "clk", "dev": dev_clk}, {"name": "d", "dev": dev_one}],
			[{"name": "q0", "dev": r0}, {"name": "q1", "dev": r1}],
			[{"dev": dev_clk, "level": 0}, {"dev": dev_one, "level": 1}])
	return b


# 建一个组并给每台种不同初态（stride2=[q...,last_clk...]，lc=0=已对齐停低相位）
func _make_group(bundle: SWCircuitBundle, init_q: Array) -> SWIoBatch:
	var g := SWIoBatch.new()
	g.setup(bundle)
	for b in init_q.size():
		var bit: int = g.alloc_bit()
		var st := PackedInt32Array()
		for q in init_q[b]:
			st.append(int(q))
			st.append(0)   # last_clk=0 → 已对齐、停低相位
		g.apply_reg_state(bit, st)
	# 预热一拍（clk=0）：引擎首拍上升沿会采「求值前的 D 缓冲」（种子态全 0），
	# 存在一次性启动暂态。真实实体是连续运行的（早已求值过），快进针对的是稳态。
	# 这里先 clk=0 求值一次把组合 D 填进缓冲，让参考与快进都从稳态起跑。
	g.tick()
	return g


func _write_clk(g: SWIoBatch, lv: int) -> void:
	for b in g.next_bit:
		g.write_level("clk", b, lv)


# 逐拍参考：K 个「clk=1 tick → clk=0 tick」整拍
func _run_ref(g: SWIoBatch, beats: int) -> void:
	for _i in beats:
		_write_clk(g, 1)
		g.tick()
		_write_clk(g, 0)
		g.tick()


func _snapshot(g: SWIoBatch, names: Array) -> Array:
	var out: Array = []
	for b in g.next_bit:
		var row: Array = []
		row.append(g.snapshot_regs(b))
		for nm in names:
			row.append(g.read_level(nm, b))
		out.append(row)
	return out


func _parity(bundle: SWCircuitBundle, names: Array, init_q: Array, beats: int) -> void:
	var ref_g: SWIoBatch = _make_group(bundle, init_q)
	var ff_g: SWIoBatch = _make_group(bundle, init_q)
	_run_ref(ref_g, beats)
	var ff := GFF.new()
	var ok: bool = ff.prepare(ff_g)
	if not ok:
		gut.p("PREPARE FAIL: " + ff.fail_reason + " tier=" + ff.last_tier_name)
	assert_true(ok, "纯同步电路应可快进")
	assert_true(ff.can_advance(), "prepare 成功后 can_advance 应为真")
	assert_true(ff.advance(beats), "advance 应执行")
	assert_eq(_snapshot(ff_g, names), _snapshot(ref_g, names),
			"快进 %d 拍后寄存器+输出必须与逐拍逐位一致" % beats)


func test_toggle_parity() -> void:
	var init: Array = []
	for b in NB:
		init.append([b % 2])
	_parity(_make_toggle(), ["q0"], init, K)


func test_sync2_parity() -> void:
	var init: Array = []
	for b in NB:
		init.append([b % 2, (b >> 1) % 2])
	_parity(_make_sync2(), ["q0", "q1"], init, K)


# 大 K（100MHz 等效）：翻转寄存器闭式 (init+K)&1，无需逐拍跑百万遍
func test_toggle_large_jump_closed_form() -> void:
	var init: Array = []
	for b in NB:
		init.append([b % 2])
	var g: SWIoBatch = _make_group(_make_toggle(), init)
	var ff := GFF.new()
	assert_true(ff.prepare(g), "翻转寄存器应可快进")
	var big: int = 1000000
	assert_true(ff.advance(big), "百万拍快进应执行")
	for b in NB:
		var want: int = (int(init[b][0]) + big) & 1
		assert_eq(g.batches[0].reg_bit(0, b), want,
				"百万拍后第 %d 台 Q 应等于闭式 (init+K)&1" % b)


# 安全边界：纹波级联必须被拒绝，回退逐拍
func test_ripple_rejected() -> void:
	var init: Array = []
	for b in NB:
		init.append([0, 0])
	var g: SWIoBatch = _make_group(_make_ripple(), init)
	var ff := GFF.new()
	assert_false(ff.prepare(g), "纹波级联电路不可快进（SWFastForward 只建模主时钟寄存器）")
	assert_false(ff.can_advance(), "被拒绝后 can_advance 应为假")
	assert_false(ff.advance(10), "未 prepare 成功时 advance 必须返回 false，绝不静默算错")


# 回退开关：enabled=false 时即使电路可跳也拒绝
func test_disabled_switch_falls_back() -> void:
	var init: Array = []
	for b in NB:
		init.append([b % 2])
	var g: SWIoBatch = _make_group(_make_toggle(), init)
	var ff := GFF.new()
	ff.enabled = false
	assert_false(ff.prepare(g), "关掉开关后应回退逐拍")