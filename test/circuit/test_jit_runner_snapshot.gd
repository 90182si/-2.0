extends GutTest
# 子线程 JIT 接线验收（docs/子线程JIT电路仿真实施方案.md §3）。
#
# 用例一（对拍，C++ 层）：
#   SWCircuitRunner 子线程跑 N 拍后发布的整块状态快照，必须与「同一张 JIT 表 +
#   同一份双份输入」在主线程同步 run(N) 后的 state 逐字节相等（0/1）。
#   这一条同时覆盖三段：输入双份是否落到镜像、镜像隔离是否正确、_publish 是否
#   在 seq 临界区把整块状态区拷出来。
#
# 用例二（接口契约，GDScript 层）：
#   SWJitRunner(setup/set_rate/submit/poll) 的返回值形状与实时性：
#     * get_state_layout 解析出的 slot_count / reg_count 与 prog 一致；
#     * poll 不返回空，slots / reg_state 长度恒定且恒二值；
#     * cycles 累计单调递增，stop 后 is_alive() = false。
#
# ⚠ 输入必须双份（lo/hi）：生产电路里 clk 是普通源输入，寄存器靠两个相位的
#   输入差异采样；无条件复制两份会让 clk 永不翻、Q 永不锁存（见 runner 的
#   _img_write_inputs 注释）。

const SAMPLE_DIR := "res://test/data/saves"
const BEATS := 32
const WAIT_MS := 8000
const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")

var _bundle = null
var _jr_cls = null


func before_all() -> void:
	_bundle = load("res://circuit/sim/sw_circuit_bundle.gd")
	_jr_cls = load("res://circuit/sim/sw_jit_runner.gd")


func _need_native() -> bool:
	if not ClassDB.class_exists("SWCircuitJit") \
			or not ClassDB.class_exists("SWCircuitRunner"):
		pending("SWCircuitJit / SWCircuitRunner 不可用（GDExtension 未加载）、跳过")
		return false
	return true


# ============================================================================
# 用例一：子线程快照 vs 同步 run(N)
# ============================================================================

func test_runner_snapshot_matches_sync() -> void:
	if not _need_native():
		return
	assert_ne(_bundle, null, "找不到 sw_circuit_bundle.gd")
	assert_ne(_jr_cls, null, "找不到 sw_jit_runner.gd")
	var files := _list_swcir()
	assert_gt(files.size(), 0, "样本目录 %s 下没有 .swcir" % SAMPLE_DIR)

	var rng := RandomNumberGenerator.new()
	rng.seed = 20261208
	var checked := 0
	var skipped := 0
	var failed: Array = []
	for fn in files:
		var circuits := _load_circuits(fn)
		for idx in circuits.size():
			var bad: String = _snapshot_case(str(fn), idx, circuits[idx], rng)
			if bad == "<skip>":
				skipped += 1
				continue
			checked += 1
			if not bad.is_empty():
				failed.append(bad)
	assert_gt(checked, 40, "只跑了 %d 个电路（跳过 %d），样本存档好像不完整" % [checked, skipped])
	assert_eq(failed.size(), 0,
			"%d/%d 个电路的子线程快照与同步 run 不一致：\n  %s"
					% [failed.size(), checked, "\n  ".join(failed)])


func _snapshot_case(save_name: String, pick: int, rec: Dictionary, rng) -> String:
	var nl: SWNetlist = SWNetlist.from_dict(rec.get("netlist", {}))
	var b = _bundle.new()
	b.setup_from_netlist(nl, rec.get("inputs", []), rec.get("outputs", []), rec.get("sources", []))
	if b.prog == null:
		return "<skip>" # 不是电路包（缺网表），不算差异
	var p: SWGateProgram = b.prog
	var tag := "%s #%d (slots=%d gates=%d regs=%d)" % [save_name, pick,
			p.slot_count, p.gate_count, p.reg_slots.size()]

	var vals := PackedInt32Array()
	vals.resize(p.input_slots.size())
	for i in vals.size():
		vals[i] = rng.randi() % 2
	# 拍频输入：优先取真正被 reg_clk_slots 用的输入（外部时钟 / 内置时钟源）；
	# 与 test_jit_parity 同口径，内部组合时钟退化为第一个输入。
	var phase_in: Array = []
	for i in p.input_slots.size():
		if p.reg_clk_slots.has(p.input_slots[i]):
			phase_in.append(i)
	if phase_in.is_empty() and p.reg_slots.size() > 0 and p.input_slots.size() > 0:
		phase_in = [0]
	for i in phase_in:
		vals[i] = 0

	var lo := PackedByteArray()
	lo.resize(p.input_slots.size())
	var hi := PackedByteArray()
	var both := PackedByteArray()
	for i in vals.size():
		lo[i] = vals[i] & 1
	for i in phase_in:
		lo[i] = 0
	hi = lo.duplicate()
	for i in phase_in:
		hi[i] = 1
	both = lo.duplicate()
	both.append_array(hi)

	# 表用生产模块自己的构造（out_slots 留空 / clk_slots 留空），测的就是接线口径。
	var tables: Array = _jr_cls.jit_tables(p)
	var jit = SWCircuitJit.new()
	if jit.compile(tables) != OK:
		return "%s  编译失败：%s" % [tag, jit.get_errors()]
	jit.reset_state()

	# ⚠ 输入必须在 start 之前提交：子线程第一个 chunk 就会读生效端，
	#   晚了的话第一 chunk 用的是全 0 输入，状态与参照错开一整段。
	var runner = SWCircuitRunner.new()
	runner.set_snapshot_bytes(jit.get_state_size())
	runner.submit_inputs(both)
	# gap 给足（1e9 µs）：跑完一个 chunk 就进长等待，拍数精确可控。
	if not runner.start(jit, BEATS, 1000000000, 0):
		return "%s  启动失败：%s" % [tag, runner.get_last_error()]
	var t0 := Time.get_ticks_msec()
	while runner.get_chunks() < 1 and Time.get_ticks_msec() - t0 < WAIT_MS:
		OS.delay_usec(200)
	var got_chunks: int = runner.get_chunks()
	var snap: PackedByteArray = runner.get_state_snapshot()
	runner.stop()
	if got_chunks < 1:
		return "%s  子线程 %dms 内没跑完一个 chunk（可能已退出：%s）" \
				% [tag, WAIT_MS, runner.get_last_error()]

	# 参照：同一张表在同一线程同步跑 N 拍。
	var ref = SWCircuitJit.new()
	if ref.compile(tables) != OK:
		return "%s  参照 JIT 编译失败：%s" % [tag, ref.get_errors()]
	ref.reset_state()
	ref.run(BEATS, both)
	var want: PackedByteArray = ref.get_state()
	if snap.size() != want.size():
		return "%s  快照长度 %d != 参照 %d（state_size=%d）" \
				% [tag, snap.size(), want.size(), jit.get_state_size()]
	var diffs := 0
	var first := -1
	for k in want.size():
		if (snap[k] & 1) == (want[k] & 1):
			continue
		diffs += 1
		if first < 0:
			first = k
	if diffs > 0:
		return "%s  快照与同步 run(%d) 有 %d 字节不同（first=%d）" % [tag, BEATS, diffs, first]
	return ""


# ============================================================================
# 用例二：SWJitRunner 生产接口契约
# ============================================================================

func test_production_wrapper_contract() -> void:
	if not _need_native():
		return
	assert_ne(_jr_cls, null, "找不到 sw_jit_runner.gd")
	var pick := _pick_clocked_circuit()
	if pick.is_empty():
		pending("样本里没有可接管的时钟电路、跳过")
		return
	var p: SWGateProgram = pick["prog"]
	var jr = _jr_cls.new()
	var ok: bool = jr.setup(null, p, int(pick["clk_idx"]))
	assert_true(ok, "SWJitRunner.setup 失败")
	if not ok:
		return
	# 布局解析必须与 prog 对上（reg_q_slots 是 get_reg_slots 解出来的）。
	assert_eq(jr.slot_count, p.slot_count, "slot_count 与 prog 不符")
	assert_eq(jr.reg_count, p.reg_slots.size(), "reg_count 与 prog 不符")
	assert_eq(jr.reg_q_slots.size(), p.reg_slots.size(), "reg_q_slots 长度不对")
	assert_eq(jr.reg_clk_slots.size(), p.reg_slots.size(), "reg_clk_slots 长度不对")

	# 高频档：chunk = 1000/30 = 33 拍，gap = 31250µs。
	jr.set_rate(1000.0)
	assert_eq(jr.runner.get_chunk(), 33, "1000Hz 的 chunk 应为 33")
	assert_eq(jr.runner.get_gap_us(), 31250, "1000Hz 的 gap 应为 31250µs")
	# 低频档：整拍 1/hz，chunk 固定 1。
	jr.set_rate(5.0)
	assert_eq(jr.runner.get_chunk(), 1, "5Hz 的 chunk 应为 1")
	assert_eq(jr.runner.get_gap_us(), 200000, "5Hz 的 gap 应为 200000µs")
	jr.set_rate(1000.0)

	var vals: PackedInt32Array = pick["vals"]
	var total := 0
	var bad_shape := 0
	var bad_value := 0
	var empties := 0
	var nonzero_frames := 0
	for f in 60:
		jr.submit(vals)
		var snap: Dictionary = jr.poll()
		if snap.is_empty():
			empties += 1 # 首个 chunk 未发布前允许空
			OS.delay_usec(2000)
			continue
		var slots: PackedInt32Array = snap["slots"]
		var rs: PackedInt32Array = snap["reg_state"]
		if slots.size() != p.slot_count or rs.size() != p.reg_slots.size() * 2:
			bad_shape += 1
		for v in slots:
			if v != 0 and v != 1:
				bad_value += 1
		for v in rs:
			if v != 0 and v != 1:
				bad_value += 1
		total += int(snap["cycles"])
		nonzero_frames += 1
		OS.delay_usec(2000)
	assert_eq(bad_shape, 0, "poll 返回的数组长度不对")
	assert_eq(bad_value, 0, "poll 返回了非二值")
	assert_gt(nonzero_frames, 0, "60 帧里一次快照都没拿到")
	# 允许首帧为空（子线程还没跑完第一个 chunk），但不能一直空。
	assert_lt(empties, 60, "poll 始终为空、子线程没有发布快照")
	assert_gt(total, 0, "cycles 累计为 0、子线程没推进")
	assert_true(jr.is_alive(), "运行中 is_alive 应为 true")
	jr.stop()
	assert_false(jr.is_alive(), "stop 后 is_alive 应为 false")


# 挑一条「有寄存器 + 有输入」的电路做接口契约测试。
# ⚠ 样本存档里没有内置时钟元件（ClockSiggen），生产接线不会真接管它们：
#   这里退化为「时钟候选输入，否则第 0 个输入」当拍频源，测的是 SWJitRunner
#   的返回值形状与实时性，接管条件的判定在 SWCircuitControl._jit_runner_for。
func _pick_clocked_circuit() -> Dictionary:
	for fn in _list_swcir():
		var circuits := _load_circuits(fn)
		for idx in circuits.size():
			var rec: Dictionary = circuits[idx]
			var nl: SWNetlist = SWNetlist.from_dict(rec.get("netlist", {}))
			var b = _bundle.new()
			b.setup_from_netlist(nl, rec.get("inputs", []), rec.get("outputs", []), rec.get("sources", []))
			if b.prog == null:
				continue
			var p: SWGateProgram = b.prog
			if p.reg_slots.is_empty() or p.input_slots.is_empty():
				continue
			var clk_idx := 0
			for i in p.input_slots.size():
				if p.reg_clk_slots.has(p.input_slots[i]):
					clk_idx = i
					break
			var vals := PackedInt32Array()
			vals.resize(p.input_slots.size())
			vals.fill(1)
			vals[clk_idx] = 0
			return {"prog": p, "clk_idx": clk_idx, "vals": vals,
					"tag": "%s #%d" % [fn, idx]}
	return {}


# ============================================================================
# 用例四：接管瞬间继承主线程寄存器状态（不能清零）
# ============================================================================

# 生产里 _jit_runner_for 会把主线程当前 Q/last_clk/slot 当 seed 传给 setup：
# 不灌的话 jit.reset_state() 会把寄存器抹成 0，玩家看到灯全灭、计数器从头开始。
# 这里直接验状态区布局：qhist 两份历史都必须等于传入的 Q。
func test_setup_seed_imports_register_state() -> void:
	if not _need_native():
		return
	assert_ne(_jr_cls, null, "找不到 sw_jit_runner.gd")
	var pick := _pick_clocked_circuit()
	if pick.is_empty():
		pending("样本里没有可接管的时钟电路、跳过")
		return
	var p: SWGateProgram = pick["prog"]
	# 一半 1 一半 0：全 0 的默认起点分不清「继承」与「被清零」
	var q := PackedInt32Array()
	q.resize(p.reg_slots.size())
	for i in q.size():
		q[i] = i % 2
	var lc := PackedInt32Array()
	lc.resize(q.size())
	lc.fill(-1)
	var slots := PackedInt32Array()
	slots.resize(p.slot_count)
	slots.fill(0)
	var jr = _jr_cls.new()
	var ok: bool = jr.setup(null, p, int(pick["clk_idx"]),
			{"slots": slots, "q": q, "lc": lc})
	assert_true(ok, "带 seed 的 setup 失败")
	if not ok:
		return
	# 立刻读：首 chunk 的 gap 是 31250µs，到 get_state 时还没推进
	var st: PackedByteArray = jr.jit.get_state()
	assert_gt(st.size(), jr.lclk_ofs + jr.reg_count * 2,
			"状态区没包含 lclk/qhist（get_state_size 与 layout 对不上）")
	var qo: int = jr.lclk_ofs + jr.reg_count
	for i in jr.reg_count:
		assert_eq(int(st[qo + i]) & 1, int(q[i]) & 1,
				"qhist 相位 0 的第 %d 个寄存器没有继承主线程 Q" % i)
		assert_eq(int(st[qo + jr.reg_count + i]) & 1, int(q[i]) & 1,
				"qhist 相位 1 的第 %d 个寄存器没有继承主线程 Q" % i)
	jr.stop()


# ============================================================================
# 用例三：电路界面真实场景下的接管（子线程跑 → 主线程读快照回填）
# ============================================================================

func test_logic_scene_runs_circuit_on_worker() -> void:
	if not _need_native():
		return
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("计数器")
	if data.is_empty():
		pending("计数器 存档不存在、跳过场景接管验收")
		return
	var sys = harness.build_layer.layer_system
	var ctrl = sys.circuit_control
	# headless 视口是空矩形：不关视野裁剪，整条电路会被当成「看不见」而跳过求值
	ctrl.view_cull_enabled = false
	assert_false(ctrl.jit_runner_enabled, "测试台应默认关掉子线程接管")

	# 打开接管：等第一条电路被建起运行器
	ctrl.jit_runner_enabled = true
	var guard := 0
	while guard < 60 and ctrl.dbg_jit_runners == 0:
		guard += 1
		await get_tree().process_frame
	assert_gt(ctrl.dbg_jit_runners, 0,
			"60 帧内没建起任何子线程运行器（存档里没有内置时钟元件的电路？）")

	# 两条账目都在走：相位（dbg_clk_phases 来自快照 delta）与 net 翻转（回填）
	var phases := 0
	var flips := 0
	for i in 30:
		await get_tree().process_frame
		phases += int(ctrl.dbg_clk_phases)
		flips += int(ctrl.dbg_flip_nets)
	assert_gt(phases, 0, "子线程接管后 30 帧内相位没推进")
	assert_gt(flips, 0, "子线程接管后 30 帧内没有任何 net 翻转（快照没回填？）")

	# 关掉接管：状态先回填再停线程，不能崩、不能留孤儿
	ctrl.jit_runner_enabled = false
	ctrl._drop_all_jit_runners()
	assert_eq(ctrl.dbg_jit_runners, 0, "关掉接管后运行器应全部停掉")
	await get_tree().process_frame
	assert_false(ctrl.has_jit_runners(), "关掉接管后不应再新建运行器")


# --- 样本读取（与 test_jit_parity 同口径） ---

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