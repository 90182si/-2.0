extends GutTest

# ==========================================================================
# TC 内核 Phase B 验收：时序语义（指南 §11 阶段 B / §12 用例）。
#
# 1) 8 位同步计数器：0 → 255 恰好在第 255 个上升沿，再一拍回绕 0。
#    拓扑：全 DFF 共用时钟 net1；D_i = Q_i XOR T_i，T_i = AND(Q_0..Q_{i-1})。
#    AND 门最多 3 输入（RIGHT 是输出脚），T_4 以上用链式 AND。
#    关键路径 Q→T7(5 级)→XOR(5 级)→D7 = 10 tick ≤ 周期 20（hp=10），余量 10。
#    两相提交 → 沿后 Q 立即有效（无纹波），settle 只是把下一拍的 D 备好。
#
# 2) 跳步 K 电路（指南附录 A）：Q → [加法器 +K] → MUX(en) → D。
#    K=232（=1000 mod 256）硬连线常数，逐位进位（K_i=0: c'=Q·c；K_i=1: c'=Q+c）。
#    最坏路径 Q→c7(10 级)→XNOR(6 级)→MUX(4 级)→D7 = 20 tick；
#    周期 50（hp=25）> 上电收敛 20 tick，首沿不会采到未收敛的 D。
#    验收：initial=5，一个上升沿 → 237；再一拍 → 213；en=0 保持。
#    「跳大步不降频」：K 取 1 还是 232 路径延迟一样（常数进位链结构相同）。
#
# 3) NOT 耦合纹波递增计数器（4 位）：clk_i = NOT(Q_{i-1})，D_i = NOT(Q_i)。
#    Q 下降 → NOT 输出上升 → 下一级采样，事件链天然纹波（每级 +1 tick）。
#    上电用 quiet setup + 基线直写 + commit_all_initial（接管同款流程），
#    避免 NOT(Q=0) 在 t=1 的 0→1 假沿把计数器冲成全 1。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_tc_counter.gd
# ==========================================================================

const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")

const STEP_K: Array = [0, 0, 0, 1, 0, 1, 1, 1]   # 232 = 0b11101000，LSB 在前


# ===== 网表搭建器：先声明 net（finalize 时升序 add_net），再建器件接驱动 =====
class Builder:
	extends RefCounted
	const DQ: int = SwDefine.SW_Dir.RIGHT
	const DCLK: int = SwDefine.SW_Dir.UP
	const DD: int = SwDefine.SW_Dir.LEFT
	const IN_DIRS: Array = [SwDefine.SW_Dir.LEFT, SwDefine.SW_Dir.DOWN, SwDefine.SW_Dir.UP]
	var nl: SWNetlist = SWNetlist.new()
	var _ids: Array = []
	var _drv: Array = []   # [out_net_id, dev]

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
		assert(ins.size() <= 3, "AND 最多 3 个输入脚（RIGHT 留给输出）")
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


# XOR(a,c) = NOT(AND(NOT(AND(a,NOT c)), NOT(AND(NOT a,c))))，8 门，深度 5。
# 中间 net 占 base+0..base+6，最终 NOT 输出直写 out_id。
func _xor(b: Builder, a: int, c: int, out_id: int, base: int) -> void:
	b.not_gate(c, base + 0)                 # nc
	b.and_gate([a, base + 0], base + 1)     # t1 = a·c̄
	b.not_gate(a, base + 2)                 # na
	b.and_gate([base + 2, c], base + 3)     # t2 = ā·c
	b.not_gate(base + 1, base + 4)
	b.not_gate(base + 3, base + 5)
	b.and_gate([base + 4, base + 5], base + 6)
	b.not_gate(base + 6, out_id)


# MUX：out = sel ? a : hold = NOT(AND(NOT(AND(a,sel)), NOT(AND(hold,nen))))。
# nen = NOT(sel) 由调用方共享（net nen_id）。6 门，sel/hold 已定时深度 4。
func _mux(b: Builder, a: int, sel: int, hold: int, out_id: int, base: int, nen_id: int) -> void:
	b.and_gate([a, sel], base + 0)
	b.and_gate([hold, nen_id], base + 1)
	b.not_gate(base + 0, base + 2)
	b.not_gate(base + 1, base + 3)
	b.and_gate([base + 2, base + 3], base + 4)
	b.not_gate(base + 4, out_id)


func _cnt(sim: RefCounted, bits: int = 8) -> int:
	var v: int = 0
	for i in bits:
		v |= sim.reg_q(i) << i
	return v


# ===== 1) 8 位同步计数器 =====
func _nl_sync_counter8() -> SWNetlist:
	var b := Builder.new()
	b.net(1)                     # clk（add_clock 独占驱动）
	b.src(2)                     # const1（T_0）
	for i in 8:
		b.net(10 + i)            # Q_i
	for i in 6:
		b.net(20 + i)            # T_2..T_7
	for i in 8:
		b.net(30 + i)            # D_i
	for i in range(1, 8):
		for k in 7:
			b.net(100 + i * 10 + k)
	b.not_gate(10, 30)           # D_0 = NOT Q_0（T_0=1 时 XOR 退化为 NOT）
	b.and_gate([10, 11], 20)     # T_2 = Q0·Q1
	b.and_gate([10, 11, 12], 21) # T_3 = Q0·Q1·Q2
	b.and_gate([21, 13], 22)     # T_4 = T_3·Q3
	b.and_gate([22, 14], 23)     # T_5
	b.and_gate([23, 15], 24)     # T_6
	b.and_gate([24, 16], 25)     # T_7
	for i in range(1, 8):
		var t_net: int = 10 if i == 1 else 20 + (i - 2)
		_xor(b, 10 + i, t_net, 30 + i, 100 + i * 10)
	for i in 8:
		b.reg(1, 30 + i, 10 + i)
	return b.finalize()


func test_counter_0_to_255_takes_255_edges() -> void:
	var sim = TCSim.new()
	sim.setup(_nl_sync_counter8(), [1])
	sim.add_clock(1, 10, 0)
	assert_true(sim.settle(), "上电收敛不应超限")
	assert_eq(_cnt(sim), 0, "上电后计数应为 0")
	var clk_ni: int = sim.net_id_to_index[1]
	var rising: int = 0
	var guard: int = 0
	while _cnt(sim) != 255 and guard < 600:
		sim.run_until_next_edge()
		if sim.net_value(clk_ni) == 1:
			rising += 1
			# 两相提交：沿后 Q 立即有效，不需要等组合收敛（无纹波）
			assert_eq(_cnt(sim), rising, "第 %d 个上升沿沿时刻计数即应=%d" % [rising, rising])
		sim.settle()
		guard += 1
	assert_eq(rising, 255, "0→255 恰好 255 个上升沿")
	assert_eq(_cnt(sim), 255)
	assert_false(sim.limit_hit)
	# 再一拍（第 256 个上升沿）回绕 0
	sim.run_until_next_edge()    # 下降沿
	sim.settle()
	sim.run_until_next_edge()    # 上升沿 #256
	assert_eq(_cnt(sim), 0, "溢出回绕")
	sim.settle()
	assert_eq(_cnt(sim), 0)


func test_counter_period_budget() -> void:
	# 周期 20（hp=10）> 关键路径 10 tick：连续跑 3 个完整周期不丢沿。
	var sim = TCSim.new()
	sim.setup(_nl_sync_counter8(), [1])
	sim.add_clock(1, 10, 0)
	sim.settle()
	sim.run_until(60)
	assert_eq(sim.sim_time, 60)
	assert_eq(_cnt(sim), 3, "t=60 内 3 个上升沿（10/30/50）")
	assert_eq(sim.edges_sampled, 3)


# ===== 2) 跳步 K 电路（附录 A）=====
func _nl_step_counter8() -> SWNetlist:
	var b := Builder.new()
	b.net(1)                     # clk
	b.src(2)                     # en（步进出使能）
	b.net(3)                     # gnd：无驱动，浮空=0（c_0）
	for i in 8:
		b.net(10 + i)            # Q_i
	for i in 8:
		b.net(20 + i)            # c_1..c_8（c_8 悬空不用）
	for i in 8:
		b.net(30 + i)            # sum_i
	for i in 8:
		b.net(40 + i)            # D_i（MUX 输出）
	b.net(50)                    # nen = NOT en
	for i in 8:
		for k in (8 if int(STEP_K[i]) == 1 else 7):
			b.net(100 + i * 10 + k)
		if int(STEP_K[i]) == 1:
			for k in 3:
				b.net(200 + i * 10 + k)
		for k in 5:
			b.net(300 + i * 10 + k)
	b.not_gate(2, 50)
	for i in 8:
		var c_in: int = 3 if i == 0 else 20 + (i - 1)
		var base: int = 100 + i * 10
		if int(STEP_K[i]) == 0:
			_xor(b, 10 + i, c_in, 30 + i, base)          # sum = Q⊕c
			b.and_gate([10 + i, c_in], 20 + i)           # c' = Q·c
		else:
			_xor(b, 10 + i, c_in, base + 7, base)
			b.not_gate(base + 7, 30 + i)                 # sum = Q⊙c（XNOR）
			b.not_gate(10 + i, 200 + i * 10)             # nq
			b.not_gate(c_in, 200 + i * 10 + 1)           # nc
			b.and_gate([200 + i * 10, 200 + i * 10 + 1], 200 + i * 10 + 2)
			b.not_gate(200 + i * 10 + 2, 20 + i)         # c' = Q+c
	for i in 8:
		_mux(b, 30 + i, 2, 10 + i, 40 + i, 300 + i * 10, 50)
	for i in 8:
		b.reg(1, 40 + i, 10 + i)
	return b.finalize()


func _step_sim() -> RefCounted:
	var sim = TCSim.new()
	# initial Q = 5 = 0b00000101；en=1；hp=25（首沿 t=25 > 上电收敛 t=20）
	sim.setup(_nl_step_counter8(), [1], [1, 0, 1, 0, 0, 0, 0, 0])
	sim.add_clock(1, 25, 0)
	assert_true(sim.settle(), "上电收敛不应超限")
	return sim


func test_step_jump_is_one_cycle() -> void:
	var sim = _step_sim()
	assert_eq(_cnt(sim), 5, "上电收敛后初值=5")
	assert_lt(sim.sim_time, 25, "settle 停在首沿之前")
	sim.run_until_next_edge()    # 上升沿 #1（t=25）
	assert_eq(_cnt(sim), 237, "一步跳 1000（mod 256=232）只消耗 1 个沿")
	sim.settle()
	sim.run_until_next_edge()    # 下降沿
	sim.settle()
	sim.run_until_next_edge()    # 上升沿 #2
	assert_eq(_cnt(sim), 213, "237+232=469 → mod 256 = 213")
	assert_false(sim.limit_hit)


func test_step_counter_enable_hold() -> void:
	var sim = _step_sim()
	sim.run_until_next_edge()
	sim.settle()
	assert_eq(_cnt(sim), 237)
	# en=0：MUX 选 Q 回灌，下一沿保持
	sim.set_source(0, 0)
	sim.settle()
	sim.run_until_next_edge()    # 下降沿
	sim.settle()
	sim.run_until_next_edge()    # 上升沿（en=0）
	assert_eq(_cnt(sim), 237, "en=0 时保持")
	# en=1：恢复步进
	sim.set_source(0, 1)
	sim.settle()
	sim.run_until_next_edge()    # 下降沿
	sim.settle()
	sim.run_until_next_edge()    # 上升沿
	assert_eq(_cnt(sim), 213, "en=1 恢复 +232")


# ===== 3) NOT 耦合纹波递增计数器 =====
func _nl_ripple_up4() -> SWNetlist:
	var b := Builder.new()
	b.net(1)                     # clk
	for i in 4:
		b.net(10 + i)            # Q_i
		b.net(20 + i)            # NQ_i = NOT Q_i = D_i = clk_{i+1}
	for i in 4:
		b.not_gate(10 + i, 20 + i)
	for i in 4:
		b.reg(1 if i == 0 else 20 + i - 1, 20 + i, 10 + i)
	return b.finalize()


func _ripple_sim() -> RefCounted:
	var sim = TCSim.new()
	var nl := _nl_ripple_up4()
	# 干净上电（接管同款）：quiet + 基线直写真值 + commit_all_initial。
	# 普通上电种子会让 NOT(Q=0) 在 t=1 排 0→1 事件，而这些 net 正是下级 clk，
	# 假沿会把全链冲成 1；基线直写不记翻转不触发沿，门提交值==现值 → 空操作。
	sim.setup(nl, [], [], true)
	for i in 4:
		sim.set_net_baseline(sim.net_id_to_index[10 + i], 0, false)
		sim.set_net_baseline(sim.net_id_to_index[20 + i], 1, false)
	sim.commit_all_initial()
	sim.add_clock(1, 10, 0)
	assert_true(sim.settle())
	return sim


func test_ripple_up_counter_not_coupled() -> void:
	var sim = _ripple_sim()
	assert_eq(_cnt(sim, 4), 0, "干净上电后计数=0（无假沿）")
	var clk_ni: int = sim.net_id_to_index[1]
	var rising: int = 0
	var guard: int = 0
	while rising < 17 and guard < 60:
		sim.run_until_next_edge()
		if sim.net_value(clk_ni) == 1:
			rising += 1
			sim.settle()         # 纹波 ≤3 tick，settle 停在下一沿（10 tick 后）之前
			assert_eq(_cnt(sim, 4), rising % 16, "纹波递增：第 %d 沿后=%d" % [rising, rising % 16])
		guard += 1
	assert_eq(rising, 17)
	assert_eq(_cnt(sim, 4), 1, "16 沿回绕 0，17 沿=1")


func test_ripple_up_delay_chain() -> void:
	# 第 4 个上升沿（t=70）：Q0 先落，NOT 耦合每级 +1 tick 纹波。
	var sim = _ripple_sim()
	for i in 7:
		sim.run_until_next_edge()   # 10↑ 20↓ 30↑ 40↓ 50↑ 60↓ 70↑
	assert_eq(sim.sim_time, 70)
	assert_eq(_cnt(sim, 4), 2, "沿时刻只有 Q0 翻了（3→2），下级纹波还在路上")
	sim.advance(1)                  # t=71：NQ0 升 → Q1 落
	assert_eq(_cnt(sim, 4), 0)
	sim.advance(1)                  # t=72：NQ1 升 → Q2 升
	assert_eq(_cnt(sim, 4), 4)
	sim.settle()
	assert_eq(_cnt(sim, 4), 4, "纹波收敛后=4")