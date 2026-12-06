extends GutTest
# S1 验收：SWCircuitJit 与 GDScript 逐拍仿真「逐 slot 零差异」。
#
# 范围：test/data/saves/*.swcir 里每个电路的每个 circuit，跑 BEATS 拍。
#   CPU：每拍 2 次 evaluate（低相位 clk=0、高相位 clk=1），取 readback()；
#   JIT：每拍 1 次 run(1, 双份输入)，取 slot 区。
#   逐 slot 比较，任何一拍任何一槽不同即判失败。
#
# 为什么输入要给双份（lo/hi）：生产电路里 clk 是**普通源**（prog.input_slots 之一），
# 经门传播到 net；两个相位的差异只有 clk 一位，只能靠两份输入表达。
#
# 为什么每 4 拍抖动非时钟输入：固定输入会让电路很快进稳态，
# 输入跳变那一拍才是寄存器沿判据 / 组合重算最容易分岔的地方。
#
# ⚠ 已知语义坑（实现里已按此对齐，改动前先读 sw_circuit_jit.cpp 的注释）：
#   1. 生产 slot 表是 cur/prev 交替，寄存器锁存只写「当前」那块，
#      所以门读到的 Q 实际是两拍前的值 → JIT 用 qhist[2] 显式维护；
#   2. CPU 记的 last_clk 是**锁存那一刻**的 clk（重算之前），
#      不能用相位末的 prev[clk] 代替 → JIT 用独立 lclk 区维护。

const SAMPLE_DIR := "res://test/data/saves"
const BEATS := 32

var _cpu = null
var _bundle = null


func before_all() -> void:
	_cpu = load("res://circuit/eval/sw_signal_eval_cpu.gd")
	_bundle = load("res://circuit/sim/sw_circuit_bundle.gd")


func test_all_saves_beat_parity() -> void:
	if not ClassDB.class_exists("SWCircuitJit"):
		pending("SWCircuitJit 不可用（GDExtension 未加载）、跳过对拍")
		return
	assert_ne(_cpu, null, "找不到 sw_signal_eval_cpu.gd")
	assert_ne(_bundle, null, "找不到 sw_circuit_bundle.gd")
	var files := _list_swcir()
	assert_gt(files.size(), 0, "样本目录 %s 下没有 .swcir" % SAMPLE_DIR)

	var rng := RandomNumberGenerator.new()
	rng.seed = 20241207
	var checked := 0
	var failed: Array = []
	for fn in files:
		var circuits := _load_circuits(fn)
		for idx in circuits.size():
			var bad: String = _parity_case(str(fn), idx, circuits[idx], rng)
			checked += 1
			if not bad.is_empty():
				failed.append(bad)
	# 护栏：样本目录固定 18 个 .swcir / 共 46 个电路。数量掉下来说明存档被删或被过滤，
	# 对拍在「什么都没测」的情况下也会报绿。
	assert_gt(checked, 40, "只跑了 %d 个电路，样本存档好像不完整" % checked)
	assert_eq(failed.size(), 0,
			"%d/%d 个电路与 GDScript 逐拍对拍出现差异（first_bad / worst_diffs / first_slot）：\n  %s"
					% [failed.size(), checked, "\n  ".join(failed)])


# JIT 的两条推进路径必须等价：run(n) 走 main（f 内联循环 + 快照），
# run_phases(2n) 走 C++ 侧逐相位调 f + 快照。S2 的子线程半拍推进依赖这一点，
# 两条路一旦分岔，主线程读到的快照就和单拍仿真不同。
func test_run_phases_matches_run() -> void:
	if not ClassDB.class_exists("SWCircuitJit"):
		pending("SWCircuitJit 不可用（GDExtension 未加载）、跳过对拍")
		return
	var files := _list_swcir()
	var rng := RandomNumberGenerator.new()
	rng.seed = 99001
	var checked := 0
	var failed: Array = []
	for fn in files:
		var circuits := _load_circuits(fn)
		for idx in circuits.size():
			var bad: String = _phase_path_case(str(fn), idx, circuits[idx], rng)
			checked += 1
			if not bad.is_empty():
				failed.append(bad)
	assert_gt(checked, 40, "只跑了 %d 个电路，样本存档好像不完整" % checked)
	assert_eq(failed.size(), 0, "%d 个电路的 run / run_phases 两条路径不等价：\n  %s"
			% [failed.size(), "\n  ".join(failed)])


func _phase_path_case(save_name: String, pick: int, rec: Dictionary, rng) -> String:
	var nl: SWNetlist = SWNetlist.from_dict(rec.get("netlist", {}))
	var b = _bundle.new()
	b.setup_from_netlist(nl, rec.get("inputs", []), rec.get("outputs", []), rec.get("sources", []))
	if b.prog == null:
		return ""
	var p = b.prog
	var tables := _jit_tables(b)
	var ja = SWCircuitJit.new()
	var jb = SWCircuitJit.new()
	if ja.compile(tables) != OK:
		return "" # 编译失败已由主对拍用例报
	jb.compile(tables)
	ja.reset_state()
	jb.reset_state()

	var vals := PackedInt32Array()
	vals.resize(p.input_slots.size())
	for i in vals.size():
		vals[i] = rng.randi() % 2
	var phase_in: Array = _pick_phase_inputs(p, b)
	for i in phase_in:
		vals[i] = 0
	var lo := PackedByteArray()
	lo.resize(p.input_slots.size())
	var both := PackedByteArray()

	const HALF := 16
	for beat in HALF:
		for i in vals.size():
			lo[i] = vals[i] & 1
		for i in phase_in:
			lo[i] = 0
		var hi: PackedByteArray = lo.duplicate()
		for i in phase_in:
			hi[i] = 1
		both = lo.duplicate()
		both.append_array(hi)
		ja.run(1, both)
		jb.run_phases(2, both)
		var sa: PackedByteArray = ja.get_state()
		var sb: PackedByteArray = jb.get_state()
		if sa.size() != sb.size():
			return "%s #%d  state 长度不同：%d vs %d" % [save_name, pick, sa.size(), sb.size()]
		for k in sa.size():
			if (sa[k] & 1) != (sb[k] & 1):
				return "%s #%d  beat %d 偏移 %d 不同：run=%d run_phases=%d" % [save_name, pick, beat, k, sa[k], sb[k]]
	return ""


# --- 样本读取 ---

func _list_swcir() -> Array:
	var out: Array = []
	var d := DirAccess.open(SAMPLE_DIR)
	if d == null:
		return out
	d.list_dir_begin()
	var fn := d.get_next()
	while fn != "":
		if fn.ends_with(".swcir"):
			out.append(fn)
		fn = d.get_next()
	d.list_dir_end()
	out.sort()
	return out


func _load_circuits(fn: String) -> Array:
	var f := FileAccess.open(SAMPLE_DIR + "/" + fn, FileAccess.READ)
	if f == null:
		return []
	var txt := f.get_as_text()
	f.close()
	var j = JSON.parse_string(txt)
	if not (j is Dictionary):
		return []
	return (j as Dictionary).get("circuits", [])


# --- 单电路对拍 ---

# 拍频输入的下标（prog.input_slots 序）：
#   1) 被 reg_clk_slots 直驱的输入（时钟元件/外部口直接打寄存器）；
#   2) bundle 里名字叫 "clk" 的输入——mcu1124 这类电路寄存器由内部逻辑打拍，
#      reg_clk_slots 里没有输入槽，真实时钟就是这个口；拿它打拍才是主线程的语义；
#   3) 都没有时退化为第一个输入，至少让寄存器有机会翻。
func _pick_phase_inputs(p, b) -> Array:
	var out: Array = []
	for i in p.input_slots.size():
		if p.reg_clk_slots.has(p.input_slots[i]):
			out.append(i)
	if not out.is_empty():
		return out
	if b != null and b.input_slots.has("clk"):
		var ci: int = int(b.input_slots["clk"])
		if ci >= 0 and ci < p.input_slots.size():
			return [ci]
	if p.reg_slots.size() > 0 and p.input_slots.size() > 0:
		return [0]
	return out

func _parity_case(save_name: String, pick: int, rec: Dictionary, rng) -> String:
	var nl: SWNetlist = SWNetlist.from_dict(rec.get("netlist", {}))
	var b = _bundle.new()
	b.setup_from_netlist(nl, rec.get("inputs", []), rec.get("outputs", []), rec.get("sources", []))
	if b.prog == null:
		return "" # 不是电路包（缺网表），不算差异
	var p = b.prog
	var tag := "%s #%d (slots=%d gates=%d regs=%d)" % [save_name, pick,
			p.slot_count, p.gate_count, p.reg_slots.size()]

	var vals := PackedInt32Array()
	vals.resize(p.input_slots.size())
	for i in vals.size():
		vals[i] = rng.randi() % 2
	# 拍频输入：优先取真正被 reg_clk_slots 用的输入；寄存器由内部逻辑打拍时
	# （mcu1124 这类），拿外部 clk 口打拍——它与主线程 _drive_io_inputs 同源。
	var phase_in: Array = _pick_phase_inputs(p, b)
	for i in phase_in:
		vals[i] = 0

	var jit = SWCircuitJit.new()
	var err: int = jit.compile(_jit_tables(b))
	if err != OK:
		return "%s  编译失败：%s" % [tag, jit.get_errors()]

	var ev = _cpu.new()
	ev.use_native = false
	ev.setup(p)
	var q := PackedInt32Array()
	q.resize(p.reg_slots.size())
	q.fill(0)
	var lc := PackedInt32Array()
	lc.resize(q.size())
	lc.fill(0)
	ev.init_reg_state(q, lc)
	jit.reset_state()

	var lo := PackedByteArray()
	lo.resize(p.input_slots.size())
	var hi := PackedByteArray()
	hi.resize(p.input_slots.size())
	var both := PackedByteArray()

	var first_bad := -1
	var worst := 0
	var bad_slot := -1
	for beat in BEATS:
		if beat % 4 == 0 and beat > 0:
			for i in vals.size():
				if not phase_in.has(i):
					vals[i] = rng.randi() % 2
		# ⚠ 每拍都重建双份输入：CPU 循环会把 vals 里的时钟位留成 1（最后一个相位），
		#   直接 copy 会让低相位也读 1 → 寄存器在错误的相位采样。
		for i in vals.size():
			lo[i] = vals[i] & 1
		for i in phase_in:
			lo[i] = 0
		hi = lo.duplicate()
		for i in phase_in:
			hi[i] = 1
		both = lo.duplicate()
		both.append_array(hi)

		for ph in 2:
			for i in phase_in:
				vals[i] = ph
			ev.write_sources(vals)
			ev.evaluate()
		var c: PackedInt32Array = ev.readback()
		jit.run(1, both)
		var j: PackedByteArray = (jit.get_state() as PackedByteArray).slice(0, p.slot_count)
		var diffs := 0
		for s in p.slot_count:
			if (c[s] & 1) == (j[s] & 1):
				continue
			diffs += 1
			if bad_slot < 0:
				bad_slot = s
		if diffs > 0:
			if first_bad < 0:
				first_bad = beat
			worst = maxi(worst, diffs)
	if first_bad < 0:
		return ""
	return "%s  first_bad=%d worst_diffs=%d first_slot=%d" % [tag, first_bad, worst, bad_slot]


# JIT compile 的 17 个表；ALIAS(OP_REG=3) 行由 reg_q/reg_d/reg_c 声明，这里过滤掉。
# clk/cntr 表留空：生产电路不用 JIT 的内部时钟（PI_CLOCK 在 gate 之后写槽，
# 第一拍的 net 会被 gate 先用旧值覆盖），相位差异靠「输入双份」表达。
func _jit_tables(b) -> Array:
	var p = b.prog
	var g := PackedInt32Array()
	for k in p.gate_count:
		var o: int = k * 8
		if p.gates[o] == 3:
			continue
		for t in 8:
			g.append(p.gates[o + t])
	var out_flat := PackedInt32Array()
	for nm in b.output_names():
		var slots: PackedInt32Array = b.output_slots.get(str(nm), PackedInt32Array())
		for s in slots:
			out_flat.append(int(s))
	var empty := PackedInt32Array()
	return [g, g.size() / 8, p.slot_count, p.input_slots, out_flat,
			p.reg_slots, p.reg_d_slots, p.reg_clk_slots, empty,
			empty, empty, empty, empty, empty, empty, empty, empty]