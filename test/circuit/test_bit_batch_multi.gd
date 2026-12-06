extends GutTest
# 位切片打包（SWBitBatch）多实例对拍：任意电路 × N 台实例，逐拍逐 slot 与逐台一致。
#
# 为什么单开这一组：机器人/IO 两组既有对拍（test_robot_bit_batch /
# test_robot_glue_parity / test_io_batch_parity）用的是机器人小电路；mcu1124 这种
# 546 门 / 604 slot / 29 寄存器的复杂电路没有覆盖，跨字（N > 64）、扩容保状态、
# 整拍打包（tick_beat）、台间状态隔离也都没有。
#
# 语义基准是逐台 SWLogicRuntime（表达式后端，与位切片同一条内核）：
# 每拍两次 tick_fast（clk 低/高两相位），与批量的 tick_beat / 两次 tick 同口径。

const SAMPLE_DIR := "res://test/data/saves"
const BIT_BATCH := preload("res://circuit/sim/sw_bit_batch.gd")
const BUNDLE := preload("res://circuit/sim/sw_circuit_bundle.gd")
const BEATS := 24

var _cases: Array = []   # [{tag, prog, expr, clk_src, clk_slot}]


func before_all() -> void:
	_cases = []
	for fn in ["mcu1124.swcir", "led.swcir"]:
		var c: Dictionary = _load_case(fn, 0)
		if not c.is_empty():
			_cases.append(c)


func _load_case(fn: String, idx: int) -> Dictionary:
	var f := FileAccess.open(SAMPLE_DIR + "/" + fn, FileAccess.READ)
	if f == null:
		return {}
	var j = JSON.parse_string(f.get_as_text())
	f.close()
	if not (j is Dictionary):
		return {}
	var circuits: Array = (j as Dictionary).get("circuits", [])
	if idx < 0 or idx >= circuits.size():
		return {}
	var rec: Dictionary = circuits[idx]
	var nl: SWNetlist = SWNetlist.from_dict(rec.get("netlist", {}))
	var b = BUNDLE.new()
	b.setup_from_netlist(nl, rec.get("inputs", []), rec.get("outputs", []), rec.get("sources", []))
	if b.prog == null or b.runtime == null or not b.runtime._expr_active:
		return {}
	var clk_src: int = int(b.input_slots.get("clk", -1))
	if clk_src < 0 or clk_src >= b.prog.input_slots.size():
		return {}
	return {
		"tag": "%s #%d" % [fn, idx],
		"prog": b.prog,
		"expr": b.runtime.expr,
		"clk_src": clk_src,
		"clk_slot": int(b.prog.input_slots[clk_src]),
	}


# ---- 基准：N 台独立的逐台 runtime（各自 setup，状态互不相干）----
func _make_runtimes(prog: SWGateProgram, n: int, from: Array = []) -> Array:
	var out: Array = from.duplicate()
	while out.size() < n:
		var r := SWLogicRuntime.new()
		r.setup(prog, true, true)
		out.append(r)
	return out


func _new_bb(expr: SWExprProgram, n: int, steady: bool):
	var bb = BIT_BATCH.new()
	bb.setup(expr, n)
	bb.steady_skip = steady
	return bb


# 一拍：N 台逐台推进（每台低+高），然后批量推进（tick_beat 或两次 tick）
func _beat_all(rts: Array, c: Dictionary, bb, use_beat: bool) -> void:
	for bit in rts.size():
		var r: SWLogicRuntime = rts[bit]
		r.set_source(c["clk_src"], 0)
		r.tick_fast()
		r.set_source(c["clk_src"], 1)
		r.tick_fast()
	if use_beat:
		bb.tick_beat(c["clk_slot"])
	else:
		for bit in rts.size():
			bb.write_slot_bit(c["clk_slot"], bit, 0)
		bb.tick()
		for bit in rts.size():
			bb.write_slot_bit(c["clk_slot"], bit, 1)
		bb.tick()


# 逐台 vs 批量：比较全部 slot 的全部位。返回首个差异（空 = 一致）
func _diff_cpu_batch(rts: Array, bb, skip_bits: Array = []) -> String:
	var w: int = bb.words
	for bit in rts.size():
		if skip_bits.has(bit):
			continue
		var word: int = bit >> 6
		var sh: int = bit & 63
		var sv: PackedInt32Array = (rts[bit] as SWLogicRuntime).slot_vals
		var n: int = mini(sv.size(), bb.slot_count)
		for s in n:
			var a: int = 1 if sv[s] != 0 else 0
			var b: int = int((bb.buf[s * w + word] >> sh) & 1)
			if a != b:
				return "bit=%d slot=%d cpu=%d batch=%d" % [bit, s, a, b]
	return ""


# 两个批量之间逐位比较（tick_beat vs 两次 tick 用）
func _diff_bb(a, b, n_bits: int) -> String:
	var w: int = a.words
	for bit in n_bits:
		var word: int = bit >> 6
		var sh: int = bit & 63
		for s in a.slot_count:
			var va: int = int((a.buf[s * w + word] >> sh) & 1)
			var vb: int = int((b.buf[s * w + word] >> sh) & 1)
			if va != vb:
				return "bit=%d slot=%d a=%d b=%d" % [bit, s, va, vb]
	return ""


# 预置某台的一组寄存器状态（q/last_clk），批量平面与逐台 runtime 各一份
func _seed_regs(rts: Array, bb, bit: int, q: PackedInt32Array, lc: PackedInt32Array) -> void:
	(rts[bit] as SWLogicRuntime).init_reg_state(q, lc)
	var word: int = bit >> 6
	var m: int = 1 << (bit & 63)
	for r in q.size():
		var base: int = r * bb.words + word
		if q[r] != 0:
			bb.reg_q[base] = bb.reg_q[base] | m
		else:
			bb.reg_q[base] = bb.reg_q[base] & ~m
		if lc[r] > 0:
			bb.reg_clk[base] = bb.reg_clk[base] | m
		else:
			bb.reg_clk[base] = bb.reg_clk[base] & ~m
		if lc[r] >= 0:
			bb.reg_valid[base] = bb.reg_valid[base] | m
		else:
			bb.reg_valid[base] = bb.reg_valid[base] & ~m


# ---- 用例一：N=3（单字）与 N=70（跨字）逐拍对拍 ----
func test_multi_instance_parity() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		for n_bits in [3, 70]:
			var rts := _make_runtimes(c["prog"], n_bits)
			var bb = _new_bb(c["expr"], n_bits, false)
			assert_true(bb.is_usable(), "%s 位切片不可用" % c["tag"])
			var bad := ""
			for beat in BEATS:
				_beat_all(rts, c, bb, false)
				bad = _diff_cpu_batch(rts, bb)
				if not bad.is_empty():
					bad = "beat=%d %s" % [beat, bad]
					break
			assert_eq(bad, "", "%s ×%d 台位切片与逐台不一致：%s" % [c["tag"], n_bits, bad])


# ---- 用例二：整拍打包 tick_beat 与「两次 tick」逐位一致（含稳态跳过）----
func test_tick_beat_matches_two_ticks() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		for steady in [false, true]:
			var a = _new_bb(c["expr"], 8, steady)
			var b = _new_bb(c["expr"], 8, steady)
			var bad := ""
			for beat in BEATS:
				a.tick_beat(c["clk_slot"])
				for bit in 8:
					b.write_slot_bit(c["clk_slot"], bit, 0)
				b.tick()
				for bit in 8:
					b.write_slot_bit(c["clk_slot"], bit, 1)
				b.tick()
				bad = _diff_bb(a, b, 8)
				if not bad.is_empty():
					bad = "beat=%d %s" % [beat, bad]
					break
			assert_eq(bad, "", "%s steady=%s tick_beat 与两次 tick 不一致：%s"
					% [c["tag"], str(steady), bad])


# ---- 用例三：字级稳态跳过开启后仍与逐台一致（70 台跨字）----
func test_steady_skip_parity() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		var n_bits := 70
		var rts := _make_runtimes(c["prog"], n_bits)
		var bb = _new_bb(c["expr"], n_bits, true)
		var bad := ""
		for beat in BEATS:
			_beat_all(rts, c, bb, true)
			bad = _diff_cpu_batch(rts, bb)
			if not bad.is_empty():
				bad = "beat=%d %s" % [beat, bad]
				break
		assert_eq(bad, "", "%s 稳态跳过对拍不一致：%s" % [c["tag"], bad])


# ---- 用例四：扩容保状态（8 台跑一段 → 扩到 70 台，老台状态与基准继续一致）----
func test_expand_keeps_old_state() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		var rts := _make_runtimes(c["prog"], 8)
		var bb = _new_bb(c["expr"], 8, false)
		var bad := ""
		for beat in 8:
			_beat_all(rts, c, bb, false)
			bad = _diff_cpu_batch(rts, bb)
			if not bad.is_empty():
				break
		assert_eq(bad, "", "%s 扩容前已分叉：%s" % [c["tag"], bad])
		# 扩容：老 8 台的寄存器/组合状态必须原样保留
		rts = _make_runtimes(c["prog"], 70, rts)
		bb.ensure_capacity(70)
		for beat in 8:
			_beat_all(rts, c, bb, false)
			bad = _diff_cpu_batch(rts, bb)
			if not bad.is_empty():
				bad = "beat=%d %s" % [beat, bad]
				break
		assert_eq(bad, "", "%s 扩容后老台状态没保住：%s" % [c["tag"], bad])


# ---- 用例五：台间寄存器状态隔离（台 1 预置非零 Q，其余台不受影响）----
func test_register_seed_isolated() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		var rn: int = c["prog"].reg_slots.size()
		if rn < 2:
			continue
		var rts := _make_runtimes(c["prog"], 3)
		var bb = _new_bb(c["expr"], 3, false)
		var q := PackedInt32Array()
		q.resize(rn)
		q.fill(0)
		q[0] = 1
		q[1] = 1
		var lc := PackedInt32Array()
		lc.resize(rn)
		lc.fill(-1)
		_seed_regs(rts, bb, 1, q, lc)
		var bad := ""
		for beat in BEATS:
			_beat_all(rts, c, bb, false)
			bad = _diff_cpu_batch(rts, bb)
			if not bad.is_empty():
				bad = "beat=%d %s" % [beat, bad]
				break
		assert_eq(bad, "", "%s 寄存器种子在多台间串扰：%s" % [c["tag"], bad])


# ---- 用例六：清掉一台不影响其它台（台 2 清空，台 0/1/3 继续与逐台一致）----
func test_clear_bit_isolated() -> void:
	assert_gt(_cases.size(), 0, "没有可用的表达式后端样本")
	for c in _cases:
		var rts := _make_runtimes(c["prog"], 4)
		var bb = _new_bb(c["expr"], 4, false)
		var bad := ""
		for beat in 6:
			_beat_all(rts, c, bb, false)
		bb.clear_bit(2)
		for beat in 6:
			_beat_all(rts, c, bb, false)
			bad = _diff_cpu_batch(rts, bb, [2])
			if not bad.is_empty():
				bad = "beat=%d %s" % [beat, bad]
				break
		assert_eq(bad, "", "%s clear_bit 影响到了其它台：%s" % [c["tag"], bad])