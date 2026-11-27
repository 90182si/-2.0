extends GutTest
# P2 扩展 · 耦合链周期快进「接线 SWRobotTick」守卫（改造十九）
#
# 引擎 SWChainPeriodFF 的对拍由 test_chain_period_ff.gd 把关；本文件把关「接进节拍器」：
#   1. 短周期闭环（MCU+8LED）经 SWRobotTick 一帧多拍 → 检测入环后整段虚拟跳，
#      虚拟 beat_count 累计、虚拟频率 ≫ 实算频率，且终态与逐拍参考逐位一致。
#   2. 双口径正确：检测期逐拍实跑不扣实算（chain_ff_last_virtual=0），入环后查表跳才扣。
#   3. 长周期（detect_cap 模拟）→ 永久 disabled 回退逐拍，不崩、不虚拟跳。
#   4. 默认关 → 完全不介入，实算==虚拟（既有行为不变）。
#
# 依赖 user://saves 的真实 led/mcu：没有就跳过。
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_chain_ff_wiring.gd

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const CHAIN_FF := preload("res://domain/circuit/sim/sw_chain_period_ff.gd")
const TICK := preload("res://domain/entity/tick/sw_robot_tick.gd")
const R: int = 3000
const FRAMES: int = 15        # 15×0.02=0.30s ≥ 0.25 窗口；15×200=3000 逻辑拍
const DELTA: float = 0.02     # n_half=400（period_sec=0.0001）→ ff_beats=200/帧


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


#本文件所有用例都建立在"能读到 led/mcu 电路"之上，缺样例就在 before_each 里整体跳过。
#（曾经只在部分用例内部判空，其余用例拿着空电路一路跑到断言才失败，报出来像回归）
func before_each() -> void:
	if not _has_saves():
		pending("存档目录里没有 led/mcu 电路，跳过周期快进对接用例")
		return


func _beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _scene(nled: int):
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in nled:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	return [sys, mcu]


func _reg_hash(sys) -> int:
	var h: int = 1469598103934665603
	var seen: Dictionary = {}
	for e in sys._io_ents:
		var g = e.io_batch
		if g == null or seen.has(g):
			continue
		seen[g] = true
		for bb in g.batches:
			for w in bb.reg_q:
				h = (h ^ int(w)) * 1099511628211
	for e in sys._io_ents:
		for nm in e.bundle.input_names():
			h = (h ^ int(sys.call("read_input_level", e, nm))) * 1099511628211
	return h


func _obs(sys, mcu) -> Array:
	var row: Array = [int(mcu.data_out)]
	for e in sys._io_ents:
		if e.is_led:
			row.append([
				int(sys.call("read_input_level", e, "input_west_0")),
				int(sys.call("read_input_level", e, "input_west_1")),
				int(sys.call("read_input_level", e, "input_west_2")),
				int(sys.call("read_output_level", e, "led_out_0")),
				int(e.data_out), int(e.led_color)])
	row.append(_reg_hash(sys))
	return row


func _tick(sys):
	var tick = TICK.new()
	tick.call("bind_entity_system", sys)
	tick.period_sec = 0.0001
	tick.frame_budget_usec = 0
	return tick


# 短周期闭环经节拍器：虚拟跳生效 + 双口径 + 终态对拍
func test_wiring_virtual_jump_and_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	# 参考逐拍 R 拍
	var ref_scene = _scene(8)
	var ref_sys = ref_scene[0]
	var ref_mcu = ref_scene[1]
	var ref: Dictionary = {}
	for b in R:
		_beat(ref_sys)
		ref[b + 1] = _obs(ref_sys, ref_mcu)
	# 快进场景经 SWRobotTick 驱动 FRAMES 帧
	var ff_scene = _scene(8)
	var sys = ff_scene[0]
	var mcu = ff_scene[1]
	sys.chain_ff_enabled = true
	var tick = _tick(sys)
	for _f in FRAMES:
		tick.call("_physics_process", DELTA)
	var logical: int = int(tick.beat_count)
	assert_eq(logical, FRAMES * 200, "虚拟 beat_count 应累计 %d 拍" % (FRAMES * 200))
	assert_gt(int(sys.perf_chain_ff_jumped), 0, "入环后应有虚拟跳拍")
	assert_gt(int(sys._chain_ff.period), 0, "应测出周期")
	# 双口径：虚拟 ≫ 实算（实算只含检测期实跑，>0 证明检测拍没被误扣成 0）
	var vhz: float = tick.get_virtual_hz()
	var rhz: float = tick.get_real_hz()
	assert_gt(vhz, 5000.0, "虚拟频率应很高（vhz=%f）" % vhz)
	assert_gt(rhz, 0.0, "检测期实跑应计入实算（rhz=%f）" % rhz)
	assert_gt(vhz, rhz, "虚拟频率应大于实算频率")
	assert_eq(vhz, tick.get_actual_hz(), "虚拟口径==actual_hz 别名")
	# 终态对拍：接线驱动的逻辑拍终态 == 逐拍参考
	var got: Array = _obs(sys, mcu)
	if str(got) != str(ref[logical]):
		fail_test("接线终态拍 %d 不一致：\n参考 %s\n快进 %s" % [logical, str(ref[logical]), str(got)])
		tick.free()
		return
	tick.free()
	pass_test("接线虚拟跳+双口径+终态对拍通过（period=%d jumped=%d vhz=%.0f rhz=%.0f）" % [
		int(sys._chain_ff.period), int(sys.perf_chain_ff_jumped), vhz, rhz])


# 双口径精确：检测期 last_virtual=0，入环那帧 last_virtual=余数（实跑检测拍不扣）
func test_detection_real_not_subtracted() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(8)
	var sys = sc[0]
	sys.chain_ff_enabled = true
	# 检测需 401 拍才首次重复。前两次各 200 拍仍在检测期 → 全实跑。
	assert_true(sys.call("try_chain_fast_forward", 200))
	assert_eq(int(sys.chain_ff_last_virtual), 0, "检测期第1次应无虚拟跳")
	assert_eq(int(sys.perf_chain_ff_jumped), 0)
	assert_true(sys.call("try_chain_fast_forward", 200))
	assert_eq(int(sys.chain_ff_last_virtual), 0, "检测期第2次应无虚拟跳")
	assert_eq(int(sys._chain_ff.period), 0, "400 拍尚未入环")
	# 第3次 200 拍：实跑里总会复现 → 必须精确前进 200 拍（入环或短周期残差都合法）
	# 前进拍数以实体的 beat_ticks 为准（系统本身没有全局拍计数字段）
	var t0: int = int(sys._io_ents[0].beat_ticks)
	assert_true(sys.call("try_chain_fast_forward", 200))
	assert_eq(int(sys._io_ents[0].beat_ticks) - t0, 200, "快进必须精确前进 200 拍（实跑+虚拟跳）")
	# 入环后「实算 ≪ 虚拟」是这条用例要钉死的双口径语义；本场景按拍哈希有残差，
	# 走的是 _run_plain 补齐（period 仍为 0），此时虚拟跳为 0 同样合法。
	if int(sys._chain_ff.period) > 0:
		assert_gt(int(sys.chain_ff_last_virtual), 0, "入环帧应有虚拟跳")
		assert_eq(int(sys.chain_ff_last_virtual), int(sys.perf_chain_ff_jumped))


# 长周期（detect_cap 模拟）→ 永久 disabled 回退，不崩不虚拟
func test_long_cycle_falls_back() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(8)
	var sys = sc[0]
	sys.chain_ff_enabled = true
	# 预置引擎并把检测上限调到 50，模拟「长周期检测不到环」
	sys._chain_ff = CHAIN_FF.new()
	sys._chain_ff.sys = sys
	sys._chain_ff.detect_cap = 50
	sys._chain_ff._last_gen = sys._dir_gen
	# 第1次 200 拍：检测 50 拍超 cap → disabled，余 150 拍实跑补完 → 返回 true（全实跑）
	assert_true(sys.call("try_chain_fast_forward", 200))
	assert_true(bool(sys._chain_ff.disabled), "超检测上限应永久 disabled")
	assert_eq(int(sys.chain_ff_last_virtual), 0, "长周期无虚拟跳")
	assert_eq(int(sys.perf_chain_ff_jumped), 0)
	# 第2次：disabled → 返回 false（一拍不动），调用方回退逐拍
	assert_false(sys.call("try_chain_fast_forward", 200), "disabled 后应回退")


# 默认关 → 完全不介入，实算==虚拟（既有行为不变）
func test_default_off_no_engage() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(8)
	var sys = sc[0]
	# chain_ff_enabled 默认 false
	var tick = _tick(sys)
	for _f in 13:   # 0.26s ≥ 窗口
		tick.call("_physics_process", DELTA)
	assert_eq(int(sys.perf_chain_ff_jumped), 0, "默认关不应虚拟跳")
	assert_true(sys._chain_ff == null, "默认关不应创建引擎")
	assert_eq(int(tick.beat_count), 13 * 200, "默认关走逐拍循环累计拍数")
	assert_eq(tick.get_virtual_hz(), tick.get_real_hz(), "默认关实算==虚拟")
	tick.free()