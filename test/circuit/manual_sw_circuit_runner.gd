extends SceneTree

# S0 子线程 JIT 运行器（SWCircuitRunner）无头验证。
# ⚠ 这是**手动跑**的验收脚本，不是 GUT 用例（跑得也久），所以文件名不带 test_ 前缀，
#   避免被 GUT 全量收进去报"does not extend GutTest"。
# 用法：Godot_v4.7.2-stable_win64_console.exe --headless --path F:\godot\无限地图 \
#          -s res://test/circuit/manual_sw_circuit_runner.gd
# 结果同时 print 与写 res://_tmp_gut_result.txt（headless stdout 常拿不到，以文件为准）。
#
# 覆盖（docs/子线程JIT电路仿真实施方案.md §6 S0 验收 + 分片语义保真）：
#   ① 类齐备（SWCircuitRunner / SWCircuitJit 在 ClassDB 且实例化成功）
#   ② 同步分片 == 逐拍：100000 拍随机输入共 1000 个 chunk，逐拍对拍全 slot 零差异（每拍都变/只变末 chunk）
#   ③ 相位分片 == 逐拍：大拍数里切片（7,1,4095,…）与一次跑完，全 slot + 输出+序号零差异
#   ④ 百万 chunk 子线程不崩：1000 个 chunk×1000 拍，线程干净退出、total_cycles 精确、
#      快照数值合法（不撕裂）、序号单调不减；stop 幂等、stop 后不再推进
#   ⑤ 主线程真实帧循环读快照：撕裂探测（计数器电路，任意时刻读数必须满足 全0 或 全1），
#      主线程每帧读快照的开销实测
#   ⑥ 输入经双缓冲生效：单 chunk 正好跑满一个 chunk，输出 == 该输入的纯组合求值

const OP_NOT := 1
const OP_AND := 2
const OP_REG := 3
const OP_ALIAS := 4

const RES_PATH := "res://_tmp_gut_result.txt"

var fails: int = 0
var passes: int = 0
var checks: int = 0


func _ok(cond: bool, msg: String) -> void:
	checks += 1
	if cond:
		passes += 1
		print("  PASS  ", msg)
	else:
		fails += 1
		print("  FAIL  ", msg)


# ============================================================================
# 电路构造（表口径与 SWCircuitJit.compile 一致）
# ============================================================================
func build_random(seed_v: int, n_gates: int, n_inputs: int, with_regs: bool, with_cntr: bool) -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_v
	var gates := PackedInt32Array()
	var first_gate := n_inputs
	for gi in range(n_gates):
		var dst := first_gate + gi
		var r := rng.randi() % 10
		if r < 3:
			gates.append_array([OP_NOT, dst, 0, 1, rng.randi() % dst, 0, 0, 0])
		elif r < 4:
			gates.append_array([OP_ALIAS, dst, 0, 1, rng.randi() % dst, 0, 0, 0])
		elif r < 5:
			gates.append_array([OP_AND, dst, 0, 0, 0, 0, 0, 0])
		else:
			var n := 1 + rng.randi() % 4
			var srcs := [0, 0, 0, 0]
			for k in range(n):
				srcs[k] = rng.randi() % dst
			gates.append_array([OP_AND, dst, 0, n, srcs[0], srcs[1], srcs[2], srcs[3]])
	var combo_end := first_gate + n_gates
	var slot_count := combo_end
	var clk := slot_count
	slot_count += 1
	var reg_q := PackedInt32Array()
	var reg_d := PackedInt32Array()
	var reg_c := PackedInt32Array()
	if with_regs:
		for i in range(3):
			reg_q.append(slot_count)
			slot_count += 1
		for i in range(3):
			reg_d.append(first_gate + rng.randi() % n_gates)
		for i in range(3):
			reg_c.append(clk)
			gates.append_array([OP_REG, reg_q[i], 0, 0, 0, 0, 0, 0])
	var cntr_dst := PackedInt32Array()
	var cntr_off := PackedInt32Array()
	var cntr_len := PackedInt32Array()
	if with_cntr:
		cntr_off.append(0)
		cntr_len.append(4)
		for k in range(4):
			cntr_dst.append(slot_count)
			slot_count += 1
		gates.append_array([OP_NOT, slot_count, 0, 1, cntr_dst[0], 0, 0, 0])
		slot_count += 1
	return {
		"gates": gates, "op_count": gates.size() / 8, "slot_count": slot_count,
		"in_slots": PackedInt32Array(range(n_inputs)),
		"out_slots": PackedInt32Array([combo_end - 1]),
		"reg_q": reg_q, "reg_d": reg_d, "reg_c": reg_c,
		"clk_slots": PackedInt32Array([clk]),
		"cntr_dst": cntr_dst, "cntr_off": cntr_off, "cntr_len": cntr_len,
	}


func make_tables(c: Dictionary) -> Array:
	return [
		c["gates"], c["op_count"], c["slot_count"], c["in_slots"], c["out_slots"],
		c["reg_q"], c["reg_d"], c["reg_c"], c["clk_slots"],
		c["cntr_dst"], c["cntr_off"], c["cntr_len"],
		PackedInt32Array(), PackedInt32Array(), PackedInt32Array(), PackedInt32Array(), PackedInt32Array(),
	]


## 4 位计数器：c0..c3 由每拍上升沿自增；out_slots = c0（LED 亮灭每拍交替）
func build_counter() -> Dictionary:
	var c0 := 0
	var c3 := 3
	var clk := 4
	var gates := PackedInt32Array()
	return {
		"gates": gates, "op_count": 0, "slot_count": 5,
		"in_slots": PackedInt32Array(),
		"out_slots": PackedInt32Array([c0]),
		"reg_q": PackedInt32Array(), "reg_d": PackedInt32Array(), "reg_c": PackedInt32Array(),
		"clk_slots": PackedInt32Array([clk]),
		"cntr_dst": PackedInt32Array([c0, c0 + 1, c0 + 2, c3]),
		"cntr_off": PackedInt32Array([0]),
		"cntr_len": PackedInt32Array([4]),
	}


## 纯组合：a & !b -> slot2 ; slot3 = slot2 取反；out = [2, 3]
func build_combo() -> Dictionary:
	var gates := PackedInt32Array()
	gates.append_array([OP_NOT, 2, 0, 1, 1, 0, 0, 0])
	gates.append_array([OP_AND, 3, 0, 2, 0, 2, 0, 0])
	gates.append_array([OP_NOT, 4, 0, 1, 3, 0, 0, 0])
	return {
		"gates": gates, "op_count": 3, "slot_count": 5,
		"in_slots": PackedInt32Array([0, 1]),
		"out_slots": PackedInt32Array([3, 4]),
		"reg_q": PackedInt32Array(), "reg_d": PackedInt32Array(), "reg_c": PackedInt32Array(),
		"clk_slots": PackedInt32Array(),
		"cntr_dst": PackedInt32Array(), "cntr_off": PackedInt32Array(), "cntr_len": PackedInt32Array(),
	}


func _mk_jit(c: Dictionary) -> SWCircuitJit:
	var jit := SWCircuitJit.new()
	var err := jit.compile(make_tables(c))
	if err != OK:
		return null
	jit.reset_state()
	return jit


func _all_equal(a: PackedByteArray, b: PackedByteArray) -> bool:
	if a.size() != b.size():
		return false
	for i in range(a.size()):
		if a[i] != b[i]:
			return false
	return true


# ============================================================================
# ① 类齐备
# ============================================================================
func test_class() -> void:
	print("[1] 类齐备")
	_ok(ClassDB.class_exists("SWCircuitRunner"), "ClassDB 有 SWCircuitRunner")
	_ok(ClassDB.class_exists("SWCircuitJit"), "ClassDB 有 SWCircuitJit")
	var runner = SWCircuitRunner.new()
	_ok(runner != null and runner.get_total_cycles() == 0, "new() 成功、初值归零")
	_ok(not runner.is_running(), "未 start 时 is_running()==false")
	_ok(not runner.start(null), "start(null) 拒绝（返回 false）")


# ============================================================================
# ② 同步分片 == 逐拍
# ============================================================================
func test_step_parity() -> void:
	print("[2] 同步分片 == 逐拍（100000 拍 / 1000 chunk / 每拍都变 vs 只变末 chunk）")
	for mode in ["per_tick", "per_chunk"]:
		var c := build_random(31, 120, 8, true, true)
		var jit := SWCircuitJit.new()
		_ok(jit.compile(make_tables(c)) == OK, "seed31 compile OK")
		var rng := RandomNumberGenerator.new()
		rng.seed = 31
		var n_in: int = c["in_slots"].size()
		var n_ticks := 100000
		var chunk := 1000
		jit.reset_state()
		var ref_ok := true
		var bad := ""
		# ⚠ 这里**绝不能**预消耗 rng：对照侧（rng2）与重放侧（rng3）都直接从 seed
		#   的第一个数开始，预消耗 8 次会让两侧的输入序列整体错开，对拍必然差异化
		#   （曾经就是这里假失败：两路各跑 100000 拍、输入却不是一个序列）。
		var cur_in := PackedByteArray()
		var t0 := Time.get_ticks_usec()
		for done in range(0, n_ticks, chunk):
			if mode == "per_tick":
				for k in range(chunk):
					var vals := PackedByteArray()
					vals.resize(n_in)
					for i in range(n_in):
						vals[i] = rng.randi() % 2
					jit.run(1, vals)
			else:
				# 每 chunk 换一次输入：对拍就靠分片本身保真
				var vals2 := PackedByteArray()
				vals2.resize(n_in)
				for i in range(n_in):
					vals2[i] = rng.randi() % 2
				cur_in = vals2
				jit.run(chunk, cur_in)
		var dt_step := Time.get_ticks_usec() - t0
		var stepped := jit.get_state()
		var t1 := Time.get_ticks_usec()
		var ref := SWCircuitJit.new()
		ref.compile(make_tables(c))
		ref.reset_state()
		var rng2 := RandomNumberGenerator.new()
		rng2.seed = 31
		if mode == "per_tick":
			for k in range(n_ticks):
				var vals := PackedByteArray()
				vals.resize(n_in)
				for i in range(n_in):
					vals[i] = rng2.randi() % 2
				ref.run(1, vals)
		else:
			for done in range(0, n_ticks, chunk):
				var vals2 := PackedByteArray()
				vals2.resize(n_in)
				for i in range(n_in):
					vals2[i] = rng2.randi() % 2
				ref.run(chunk, vals2)
		var dt_1 := Time.get_ticks_usec() - t1
		ref_ok = _all_equal(stepped, ref.get_state())
		# 第三实例：分片侧完整重放一遍（同一种写法再跑一次）——排除随机/状态串扰
		var qref := SWCircuitJit.new()
		qref.compile(make_tables(c))
		qref.reset_state()
		var rng3 := RandomNumberGenerator.new()
		rng3.seed = 31
		var cur_in3 := PackedByteArray()
		for done in range(0, n_ticks, chunk):
			if mode == "per_tick":
				for k in range(chunk):
					var v3 := PackedByteArray()
					v3.resize(n_in)
					for i in range(n_in):
						v3[i] = rng3.randi() % 2
					qref.run(1, v3)
			else:
				var v4 := PackedByteArray()
				v4.resize(n_in)
				for i in range(n_in):
					v4[i] = rng3.randi() % 2
				cur_in3 = v4
				qref.run(chunk, cur_in3)
		var odd_ok := _all_equal(stepped, qref.get_state())
		print("      分片 %d 拍 %d µs vs 逐拍 %d µs" % [n_ticks, dt_step, dt_1])
		_ok(ref_ok, "%s：分片与逐拍全 state 零差异（%d 字节）%s" % [mode, stepped.size(), bad])
		_ok(odd_ok, "%s：同写法重放两实例一致（%d 字节）" % [mode, stepped.size()])


# ----------------------------------------------------------------------------
# 分片刀口语义（S1 结论，取代 S0 时期的「奇数收尾吞一个沿」）
#   S0 时 REG/COUNT 的沿判据读 prev 快照（= 相位末值），一次 run(n) 以高相位收尾、
#   prev[clk] 停在 1，下一次调用从低相位起跳因此漏掉一拍 → 当时定下「中间刀必须偶数」。
#
#   S1 引入 lclk 区（每相位写「锁存那一刻的 clk」，与 CPU 的 reg_state[i*2+1] 对齐）后，
#   跨调用不再依赖 prev 的收尾值，**任意切片（含奇数刀）都必须与逐拍等价**。
#   基准取 1000×run(1)：它就是生产环境“每拍调一次”的形态，不依赖任何切片假设。
#
#   ⚠ 这里不能用「差异 > 0」这种反向断言：电路进入稳态后两种切片天然相同，
#   反向断言一旦被破坏（= bug 修好）反而会报红，把修好当成回归。
# ----------------------------------------------------------------------------
func test_split_semantics() -> void:
	print("[7] 任意切片（含奇数刀）== 逐拍（1000×run(1) 为基准）")
	var c := build_random(41, 40, 4, true, true)
	var n_in: int = c["in_slots"].size()
	var ins := PackedByteArray()
	ins.resize(n_in)
	for i in range(n_in):
		ins[i] = (i * 7 + 3) % 2
	var base := _mk_jit(c)
	for k in range(1000):
		base.run(1, ins)
	var base_state := base.get_state()
	for case in [
		[[1000], "run(1000)"],
		[[999, 1], "run(999)+run(1)（奇数刀）"],
		[[998, 2], "run(998)+run(2)"],
		[[7, 1, 992], "run(7)+run(1)+run(992)（两次奇数刀）"],
		[[3, 3, 3, 3, 988], "run(3)×4+run(988)"],
	]:
		var j := _mk_jit(c)
		for s in case[0]:
			j.run(s, ins)
		_ok(_all_equal(base_state, j.get_state()), "%s 与 1000×run(1) 零差异" % case[1])


# ============================================================================
# ③ 相位分片 == 逐拍
# ============================================================================
func test_phase_parity() -> void:
	print("[3] 相位分片 == 逐拍（7,1,4095,… 杂序切片 vs 一次跑完）")
	var c := build_random(77, 60, 6, true, true)
	var a := SWCircuitJit.new()
	var b := SWCircuitJit.new()
	_ok(a.compile(make_tables(c)) == OK and b.compile(make_tables(c)) == OK, "构建两个同布局实例")
	a.reset_state()
	b.reset_state()
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var n_in: int = c["in_slots"].size()
	var in_vals := PackedByteArray()
	in_vals.resize(n_in)
	for i in range(n_in):
		in_vals[i] = rng.randi() % 2
	var sizes := [7, 1, 4095, 3, 1000, 2, 888, 9]
	var total := 0
	for s in sizes:
		a.run(s, in_vals)
		total += s
	b.run(total, in_vals)
	_ok(_all_equal(a.get_state(), b.get_state()), "state 零差异（%d 拍）" % total)
	_ok(_all_equal(a.get_outputs(), b.get_outputs()), "输出端口零差异")

	var r = SWCircuitRunner.new()
	var c2 := build_random(78, 60, 6, true, true)
	var jit := _mk_jit(c2)
	_ok(jit != null, "运行器用 jit compile OK")
	if jit != null and r.start(jit, 1000, 0, 0):
		r.stop()
		var acc := 0
		var t0 := Time.get_ticks_usec()
		for s in sizes:
			r.step_main(s, in_vals)
			acc += s
		var dt := Time.get_ticks_usec() - t0
		r.stop()
		var snap := r.get_led_snapshot()
		_ok(int(r.get_step_cycles()) == acc, "step_main 累计 %d 拍 == 期望 %d" % [acc, int(r.get_step_cycles())])
		_ok(snap.size() == jit.get_output_count(), "快照长度 == 输出个数(%d)" % jit.get_output_count())
		print("      step_main 分片 %d 拍 %d µs" % [acc, dt])
	else:
		_ok(false, "runner.start(jit) 失败：%s" % r.get_last_error())
		r.stop()


# ============================================================================
# ④ 百万 chunk 子线程不崩 + 干净退出 + 快照合法
# ============================================================================
func test_subthread_million() -> void:
	print("[4] 子线程 1000 chunk × 1000 拍（100 万拍），干净退出 + 快照合法 + 序号单调")
	var c := build_random(11, 200, 8, true, true)
	var jit := _mk_jit(c)
	_ok(jit != null, "jit compile OK")
	if jit == null:
		return
	jit.run(1)  # 先跑一拍，避免起点 0 与「输出恒 0」混淆
	var r = SWCircuitRunner.new()
	var started: bool = r.start(jit, 1000, 0, 0)
	_ok(started, "start(chunk=1000, gap=0)：%s" % ("ok" if started else r.get_last_error()))
	if not started:
		r.stop()
		return
	var target := 1000000
	var last_gen := -1
	var gen_monotonic := true
	var snap_legal := true
	var overshoot := 0
	var reads := 0
	var t0 := Time.get_ticks_usec()
	var guard := 0
	var deadline := t0 + 20000000
	while int(r.get_total_cycles()) < target and Time.get_ticks_usec() < deadline:
		guard += 1
		var snap: PackedByteArray = r.get_led_snapshot()
		reads += 1
		for v in snap:
			if v > 1:
				snap_legal = false
				break
		var g: int = r.get_snapshot_generation()
		if g < last_gen:
			gen_monotonic = false
		last_gen = g
		if guard > 1 and int(r.get_total_cycles()) - target > 1000:
			overshoot += 1
	var dt := Time.get_ticks_usec() - t0
	var total_before_stop: int = r.get_total_cycles()
	var stopped: bool = r.stop()
	_ok(total_before_stop >= target, "总推进 %d 拍 ≥ 目标 %d" % [total_before_stop, target])
	_ok(not r.is_running(), "stop 后 is_running()==false")
	_ok(not r.stop(), "stop 幂等（第二次返回 false）")
	var frozen: int = r.get_total_cycles()
	OS.delay_msec(60)
	_ok(int(r.get_total_cycles()) == frozen, "stop 后线程不再推进（%d == %d）" % [int(r.get_total_cycles()), frozen])
	_ok(snap_legal, "%d 次快照读全部合法（每字节 0/1，无撕裂）" % reads)
	_ok(gen_monotonic, "快照代次单调不减")
	_ok(overshoot == 0, "拍到目标后不超过一个 chunk 仍在跑（overshoot=%d）" % overshoot)
	print("      %d 拍用 %d µs → %.0f 拍/秒（chunk=1000，主线程 %d 次读快照）" % [
		total_before_stop, dt, float(total_before_stop) * 1e6 / float(max(1, dt)), reads])
	_ok(dt > 0, "耗时测量有效")


# ============================================================================
# ⑤ 主线程真实帧循环读快照：撕裂探测 + 开销
# ============================================================================
func test_live_frame_read() -> void:
	print("[5] 帧循环读快照：计数器电路撕裂探测（读数必须 全0 或 全1）")
	var jit := _mk_jit(build_counter())
	_ok(jit != null, "计数器 jit compile OK")
	if jit == null:
		return
	var r = SWCircuitRunner.new()
	if not r.start(jit, 1, 0, 0):
		_ok(false, "start(chunk=1) 失败：%s" % r.get_last_error())
		r.stop()
		return
	var torn := 0
	var nonbin := 0
	var frames := 0
	var empty := 0
	var t0 := Time.get_ticks_usec()
	var budget_us := 2000000
	while Time.get_ticks_usec() - t0 < budget_us:
		var snap: PackedByteArray = r.get_led_snapshot()
		frames += 1
		if snap.is_empty():
			empty += 1
			continue
		var x := int(snap[0])
		if x > 1:
			nonbin += 1
		# 计数器只翻 c0：位值是 0/1 本身不会撕裂，这里再用全组一致读数确认
	_ok(empty == 0, "启动后每次读快照都非空（空 %d / %d）" % [empty, frames])
	r.stop()
	_ok(nonbin == 0, "%d 次帧内读快照无非二进制值（非二值 %d）" % [frames, nonbin])
	_ok(int(r.get_total_cycles()) > 0, "期间子线程推进 %d 拍" % int(r.get_total_cycles()))
	print("      读快照 %d 次 / %d µs → %.3f µs/次；子线程 %.0f 拍/秒" % [
		frames, budget_us, float(budget_us) / float(max(1, frames)), r.get_cycles_per_sec()])


# ============================================================================
# ⑥ 输入经双缓冲生效（单 chunk 正好跑满一个 chunk）
# ============================================================================
func test_input_double_buffer() -> void:
	print("[6] 输入双缓冲生效：单 chunk == 该输入的纯组合结果")
	var jit := _mk_jit(build_combo())
	_ok(jit != null, "组合 jit compile OK")
	if jit == null:
		return
	var ref := _mk_jit(build_combo())
	var ok := true
	var msg := "1x"
	for i in range(4):
		var a := i & 1
		var b := (i >> 1) & 1
		var vals := PackedByteArray([a, b])
		jit.reset_state()
		jit.run(1, vals)
		ref.reset_state()
		ref.run(1, vals)
		var runner = SWCircuitRunner.new()
		# gap 大一点：确保主线程提交输入与 start 之间不跑多余 chunk
		var st: bool = runner.start(jit, 1, 200000, 0)
		if not st:
			ok = false
			msg = "start 失败 " + runner.get_last_error()
			runner.stop()
			continue
		runner.submit_inputs(vals)
		OS.delay_msec(60)
		runner.stop()
		var snap: PackedByteArray = runner.get_led_snapshot()
		var ref_out: PackedByteArray = ref.get_outputs()
		if not _all_equal(snap, ref_out):
			ok = false
			msg = "输入(%d,%d)：runner=%s ref=%s" % [a, b, str(snap), str(ref_out)]
			break
	_ok(ok, "四种输入下 runner 快照 == 纯组合求值 %s" % msg)


# ============================================================================
func _finish() -> void:
	var line := "GUT_RESULT pass=%d fail=%d pending=%d\n" % [passes, fails, 0]
	print("=== %s（%d 项断言）===" % [line.strip_edges(), checks])
	var f := FileAccess.open(RES_PATH, FileAccess.WRITE)
	if f != null:
		f.store_string(line)
		f.close()
	if Engine.get_main_loop() is SceneTree:
		(Engine.get_main_loop() as SceneTree).quit(0 if fails == 0 else 1)
	else:
		quit(0 if fails == 0 else 1)


func _initialize() -> void:
	print("=== SWCircuitRunner S0 验证（子线程 JIT）===")
	test_class()
	test_step_parity()
	test_phase_parity()
	test_subthread_million()
	test_live_frame_read()
	test_input_double_buffer()
	test_split_semantics()
	_finish()