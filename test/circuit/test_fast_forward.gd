extends GutTest
# ============================================================================
# SWFastForward 四级快速前进 · 对拍守卫
#
# 每个 tier 的 state_after(s0,N) 必须等于「黑盒 f 逐拍迭代 N 次」；
# 另有一条用例验证 f 模型本身与真实双相位 prog.tick 语义一致。
# 网表 helper 支持 XOR/OR 伪指令（自动展开成 AND/NOT），同时填好
# expr 表（供 ANF）与 seg 表（供 evaluate），保证两条读法同源。
# ============================================================================

const SWFF = preload("res://domain/circuit/sim/sw_fast_forward.gd")

class Builder extends RefCounted:
	var slot_of: Dictionary = {}
	var next_slot: int = 0
	var gates: Array = []
	var regs: Array = []   # [q_name, d_name]
	var tmp_n: int = 0

	func slot(name: String) -> int:
		if not slot_of.has(name):
			slot_of[name] = next_slot
			next_slot += 1
		return slot_of[name]

	func _tmp() -> String:
		tmp_n += 1
		return "_t%d" % tmp_n

	func input(name: String) -> void:
		slot(name)

	func reg(q: String, d: String) -> void:
		slot(q)
		regs.append([q, d])

	func emit(op: String, dst: String, srcs: Array, c: int = 0) -> int:
		match op:
			"NOT":
				return _base(1, dst, [srcs[0]], 0)
			"AND":
				return _base(2, dst, srcs, 0)
			"CONST":
				return _base(3, dst, [], c)
			"ALIAS":
				return _base(4, dst, [srcs[0]], 0)
			"XOR":
				var na := _tmp(); var nb := _tmp(); var t1 := _tmp(); var t2 := _tmp()
				emit("NOT", na, [srcs[0]]); emit("NOT", nb, [srcs[1]])
				emit("AND", t1, [srcs[0], nb]); emit("AND", t2, [na, srcs[1]])
				return emit("OR", dst, [t1, t2])
			"OR":
				var na := _tmp(); var nb := _tmp(); var t := _tmp()
				emit("NOT", na, [srcs[0]]); emit("NOT", nb, [srcs[1]])
				emit("AND", t, [na, nb])
				return emit("NOT", dst, [t])
		return -1

	func _base(op: int, dst: String, srcs: Array, c: int) -> int:
		var d := slot(dst)
		var ss := PackedInt32Array()
		for s in srcs:
			ss.append(slot(s))
		gates.append({"op": op, "dst": d, "srcs": ss, "c": c})
		return d

	func build() -> SWExprProgram:
		var p := SWExprProgram.new()
		p.slot_count = next_slot
		var n := gates.size()
		p.expr_count = n
		p.ops.resize(n); p.primary.resize(n); p.const_val.resize(n)
		p.src_offs.resize(n); p.src_lens.resize(n)
		p.slot_expr.resize(next_slot)
		for i in next_slot:
			p.slot_expr[i] = -1
		var flat := PackedInt32Array()
		for i in n:
			var g: Dictionary = gates[i]
			p.ops[i] = g["op"]; p.primary[i] = g["dst"]; p.const_val[i] = g["c"]
			p.src_offs[i] = flat.size()
			p.src_lens[i] = g["srcs"].size()
			for s in g["srcs"]:
				flat.append(s)
			p.slot_expr[g["dst"]] = i
		p.src_flat = flat
		p.order.resize(n)
		for i in n:
			p.order[i] = i
		p.extra_start.resize(n + 1)
		p.extra_dst = PackedInt32Array()
		# seg 表：连续同 op 成段
		var kinds := PackedInt32Array(); var starts := PackedInt32Array(); var counts := PackedInt32Array()
		var sd := PackedInt32Array(); var s0 := PackedInt32Array(); var s1 := PackedInt32Array()
		var sn := PackedInt32Array(); var so := PackedInt32Array(); var sc := PackedInt32Array()
		sd.resize(n); s0.resize(n); s1.resize(n); sn.resize(n); so.resize(n); sc.resize(n)
		var i2 := 0
		while i2 < n:
			var kind: int = p.ops[i2]
			var st := i2
			while i2 < n and p.ops[i2] == kind:
				i2 += 1
			kinds.append(kind); starts.append(st); counts.append(i2 - st)
		for k in n:
			var g: Dictionary = gates[k]
			sd[k] = g["dst"]; sn[k] = g["srcs"].size(); so[k] = p.src_offs[k]; sc[k] = g["c"]
			s0[k] = g["srcs"][0] if g["srcs"].size() > 0 else 0
			s1[k] = g["srcs"][1] if g["srcs"].size() > 1 else 0
		p.op_seg_kind = kinds; p.op_seg_start = starts; p.op_seg_count = counts
		p.seg_dst = sd; p.seg_src0 = s0; p.seg_src1 = s1; p.seg_n = sn; p.seg_off = so; p.seg_const = sc
		# 寄存器锁存表
		var rn := regs.size()
		p.lock_q_slot.resize(rn); p.lock_d_slot.resize(rn); p.lock_clk_slot.resize(rn)
		for i in rn:
			p.lock_q_slot[i] = slot_of[regs[i][0]]
			p.lock_d_slot[i] = slot_of[regs[i][1]]
			p.lock_clk_slot[i] = slot_of["clk"]
		p.lock_state.resize(rn * 2)
		for i in rn:
			p.lock_state[i * 2] = 0
			p.lock_state[i * 2 + 1] = -1
		return p


# 参考：黑盒 f 逐拍迭代（独立实现，不复用 SWFastForward._next）
func _ref_iter(p: SWExprProgram, base: PackedInt32Array, s0: int, n: int) -> int:
	var k := p.lock_q_slot.size()
	var s := s0
	for _c in n:
		var v := base.duplicate()
		for i in k:
			v[p.lock_q_slot[i]] = (s >> i) & 1
		v[p.lock_clk_slot[0]] = 0
		p.evaluate(v)
		var out := 0
		for i in k:
			if v[p.lock_d_slot[i]] != 0:
				out |= (1 << i)
		s = out
	return s


func _make_ff(b: Builder, levels: Dictionary) -> SWFF:
	var p := b.build()
	var base := PackedInt32Array()
	base.resize(p.slot_count)
	for name in levels.keys():
		base[b.slot_of[name]] = levels[name]
	var ff := SWFF.new()
	ff.setup(p, base)
	return ff


# ---------------------------------------------------------------------------
# Tier1 计数器
# ---------------------------------------------------------------------------
func test_tier1_counter() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1"); b.reg("e2", "d2")
	b.emit("NOT", "d0", ["e0"])
	b.emit("XOR", "d1", ["e1", "e0"])
	var c := "_carry"
	b.emit("AND", c, ["e1", "e0"])
	b.emit("XOR", "d2", ["e2", c])
	var ff := _make_ff(b, {"clk": 0})
	assert_eq(ff.tier, 1, "应识别为计数器")
	assert_eq(ff.t1_kind, "counter")
	for s0 in [0, 1, 5, 7]:
		assert_eq(ff.state_after(s0, 100000), (s0 + 100000) % 8, "闭式计数")
		assert_eq(ff.state_after(s0, 37), _ref_iter(ff.prog, ff.base_vals, s0, 37), "对拍逐拍")


func test_tier1_shift_right() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1"); b.reg("e2", "d2"); b.reg("e3", "d3")
	b.emit("ALIAS", "d0", ["e1"])
	b.emit("ALIAS", "d1", ["e2"])
	b.emit("ALIAS", "d2", ["e3"])
	b.emit("CONST", "d3", [], 1)
	var ff := _make_ff(b, {"clk": 0})
	assert_eq(ff.tier, 1)
	assert_eq(ff.t1_kind, "shift_right")
	for s0 in [0, 9, 15]:
		assert_eq(ff.state_after(s0, 100000), 15, "n>=k 全填 serial")
		assert_eq(ff.state_after(s0, 2), _ref_iter(ff.prog, ff.base_vals, s0, 2))


# ---------------------------------------------------------------------------
# Tier2 仿射
# ---------------------------------------------------------------------------
func test_tier2_affine() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1")
	b.emit("XOR", "d0", ["e0", "e1"])
	b.emit("NOT", "d1", ["e0"])
	var ff := _make_ff(b, {"clk": 0})
	assert_eq(ff.tier, 2, "XOR+NOT 应为仿射")
	for s0 in [0, 1, 2, 3]:
		assert_eq(ff.state_after(s0, 100000), _ref_iter(ff.prog, ff.base_vals, s0, 100000), "大 N 对拍")
		assert_eq(ff.state_after(s0, 13), _ref_iter(ff.prog, ff.base_vals, s0, 13))


# ---------------------------------------------------------------------------
# Tier3 非线性小状态空间
# ---------------------------------------------------------------------------
func test_tier3_nonlinear() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1")
	b.emit("AND", "d0", ["e0", "e1"])
	b.emit("OR", "d1", ["e0", "e1"])
	var ff := _make_ff(b, {"clk": 0})
	assert_eq(ff.tier, 3, "AND+OR 非线性 → 转移表")
	for s0 in [0, 1, 2, 3]:
		assert_eq(ff.state_after(s0, 100000), _ref_iter(ff.prog, ff.base_vals, s0, 100000), "环跳转对拍")
		assert_eq(ff.state_after(s0, 5), _ref_iter(ff.prog, ff.base_vals, s0, 5))


# ---------------------------------------------------------------------------
# f 模型 vs 真实双相位 tick
# ---------------------------------------------------------------------------
func test_model_matches_real_ticks() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1")
	b.emit("XOR", "d0", ["e0", "e1"])
	b.emit("NOT", "d1", ["e0"])
	var p := b.build()
	var base := PackedInt32Array()
	base.resize(p.slot_count)
	var q0 := PackedInt32Array(); q0.resize(2); q0[0] = 1; q0[1] = 0
	var lc := PackedInt32Array(); lc.resize(2); lc[0] = -1; lc[1] = -1
	p.set_lock_state(q0, lc)
	var vals := base.duplicate()
	var n := 6
	for _c in n:
		vals[b.slot_of["clk"]] = 0
		vals = p.tick(vals)
		vals[b.slot_of["clk"]] = 1
		vals = p.tick(vals)
	var real := 0
	for i in 2:
		if p.lock_state[i * 2] != 0:
			real |= (1 << i)
	var ff := SWFF.new()
	ff.setup(p, base)
	assert_eq(ff.state_after(1, n), real, "f^n 必须等于真实 2n 拍 tick")


# ---------------------------------------------------------------------------
# 接入验证：SWLogicRuntime.run_ticks 启用/关闭快速前进必须同末态
# ---------------------------------------------------------------------------
func _counter_builder() -> Builder:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1"); b.reg("e2", "d2")
	b.emit("NOT", "d0", ["e0"])
	b.emit("XOR", "d1", ["e1", "e0"])
	b.emit("AND", "_c", ["e1", "e0"])
	b.emit("XOR", "d2", ["e2", "_c"])
	return b


# 把 Builder 的 expr 手动包成一个 SWLogicRuntime（不跑完整 setup，只填 run_ticks 必需字段）
func _runtime(b: Builder, clk_level: int, q0: int) -> SWLogicRuntime:
	var p := b.build()
	var rt := SWLogicRuntime.new()
	rt.prog = SWGateProgram.new()
	rt.prog.input_slots = PackedInt32Array([b.slot_of["clk"]])
	rt.expr = p
	rt._expr_active = true
	rt.src_levels = PackedInt32Array([clk_level])
	rt._expr_vals = PackedInt32Array()
	rt._expr_vals.resize(p.slot_count)
	rt.slot_vals = rt._expr_vals
	var k := p.reg_count()
	var q := PackedInt32Array(); q.resize(k)
	var lc := PackedInt32Array(); lc.resize(k)
	for i in k:
		q[i] = (q0 >> i) & 1
		lc[i] = clk_level
	p.set_lock_state(q, lc)
	rt.reg_state = p.lock_state
	return rt


func _q_int(rt: SWLogicRuntime) -> int:
	var s := 0
	for i in rt.expr.reg_count():
		if rt.reg_state[i * 2] != 0:
			s |= (1 << i)
	return s


func test_run_ticks_fast_forward_matches_counter() -> void:
	for start in [0, 1]:
		var rtA := _runtime(_counter_builder(), start, 1)
		var rtB := _runtime(_counter_builder(), start, 1)
		rtA.fast_forward_enabled = true
		rtA.run_ticks(1000, 0)
		rtB.run_ticks(1000, 0)
		assert_eq(_q_int(rtA), _q_int(rtB), "起始相位 %d：计数器跳周期与逐拍同末态" % start)
		assert_eq(Array(rtA.reg_state), Array(rtB.reg_state), "寄存器 stride2 全同（含末相位）")


func test_run_ticks_fast_forward_matches_nonlinear() -> void:
	var b := Builder.new()
	b.input("clk")
	b.reg("e0", "d0"); b.reg("e1", "d1")
	b.emit("AND", "d0", ["e0", "e1"])
	b.emit("OR", "d1", ["e0", "e1"])
	for start in [0, 1]:
		var rtA := _runtime(b, start, 1)
		var rtB := _runtime(b, start, 1)
		rtA.fast_forward_enabled = true
		rtA.run_ticks(500, 0)
		rtB.run_ticks(500, 0)
		assert_eq(_q_int(rtA), _q_int(rtB), "起始相位 %d：非线性环跳转与逐拍同末态" % start)