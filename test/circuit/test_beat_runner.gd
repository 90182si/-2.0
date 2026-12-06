extends GutTest

# 数据链后台 runner（SWBeatRunner）的对拍守卫。
#
# runner 在子线程自己发 clk、求值、推方向链 / p3 推格（全在 SWBeatGlue 的扁平表里），
# 主线程只在帧边界 poll 一次快照（颜色 / data_out / _lvl 差额 / 脏台）。本测试用
# io_runner_begin_sync（只建表不启线程）+ io_runner_step_sync（同步推拍）把 runner
# 路径与逐台 GDScript 路径逐拍对拍：
#   1. 类存在（dll 已注册 SWBeatRunner）。
#   2. runner 确实接管（sync 模式建表成功、平面所有权在它手上）。
#   3. 小链（MCU+4LED，words=1）：逐拍零差异。
#   4. 多字组（MCU+88LED，words=2，位号≥64）：逐拍零差异。
#   5. 稳态（无 MCU，纯 p3 推格）：逐拍零差异。
#   6. 两组（两排 MCU+LED，跨组方向链）：逐拍零差异。
#   7. 半途增删实体（停表 → dump/sync_back → 重建）：逐拍零差异。
#   8. 一帧跨多拍（step_sync(3) 才 poll 一次）：中间拍的 _lvl 变化不丢（差分的回归守卫）。
#
# 依赖 test/data/saves 的 led/mcu 电路：没有就跳过。

const SYS := preload("res://entity/sw_entity_layer_system.gd")
const BEATS: int = 24


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SWDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _snap(sys, mcus: Array, leds: Array) -> Array:
	var row: Array = []
	for m in mcus:
		row.append(int(m.data_out))
	for l in leds:
		# 中途删掉的台：两边都会变成 dead，占位串保持对齐
		if not l.alive:
			row.append("dead")
			continue
		row.append([
			int(sys.call("read_input_level", l, "input_west_0")),
			int(sys.call("read_input_level", l, "input_west_1")),
			int(sys.call("read_input_level", l, "input_west_2")),
			int(sys.call("read_output_level", l, "led_out_0")),
			int(sys.call("read_output_level", l, "led_out_1")),
			int(sys.call("read_output_level", l, "led_out_2")),
			int(l.data_out),
			int(l.led_color),
			int(sys.io_beat_of(l))])
	row.append(sys.get("_io_dirty").size())
	return row


# rows 排（每排一个 MCU + nled 个 LED 向东）。
# mode = "off"（逐台 GDScript）/ "runner"（后台 runner 同步推拍）。
# mutate_at >= 0：第 mutate_at 拍行尾加一颗 LED + 删掉第 3 颗（停表重建）。
# batch > 1：runner 每 batch 拍才推一次快照（模拟主线程一帧跨多拍）。
func _run(mode: String, nled: int, with_mcu: bool, rows: int = 1, mutate_at: int = -1,
		batch: int = 1) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var runner: bool = mode == "runner"
	# 颜色逐拍算（默认是帧末统一刷）：这里不跑帧循环，关掉才能逐拍比对 led_color
	sys.led_color_at_render_enabled = false
	sys.io_beat_runner_enabled = runner
	sys.io_beat_full_enabled = false
	var mcus: Array = []
	var leds: Array = []
	for r in rows:
		var y: int = r * 2
		if with_mcu:
			var m = sys.call("spawn_mcu", _w(Vector2i(0, y)))
			sys.call("bind_circuit", m, "mcu")
			mcus.append(m)
		for i in nled:
			var l = sys.call("spawn_led", _w(Vector2i(1 + i, y)))
			sys.call("bind_circuit", l, "led")
			leds.append(l)
	if runner:
		assert_true(bool(sys.call("io_runner_begin_sync")), "runner 应建表成功（sync 模式）")
	var out: Array = []
	var b: int = 0
	while b < BEATS:
		if mutate_at >= 0 and b == mutate_at:
			# 增：行尾加一颗 → 组扩容（gen 变）+ 静态半重搬
			var l2 = sys.call("spawn_led", _w(Vector2i(1 + nled, 0)))
			if l2 != null:
				sys.call("bind_circuit", l2, "led")
				leds.append(l2)
			# 删：掉链中间一颗 → 方向链表 + 左邻要重算
			sys.call("remove_entity", leds[2])
			if runner:
				# 帧边界该做的事：拓扑变了 → 停表 → 交还平面/_lvl → 重建
				sys.call("_io_runner_restart")
		if runner:
			var n: int = mini(batch, BEATS - b)
			assert_eq(int(sys.call("io_runner_step_sync", n)), n, "第 %d 拍应推满 %d 拍" % [b, n])
			out.append(_snap(sys, mcus, leds))
			b += n
		else:
			_beat(sys)
			out.append(_snap(sys, mcus, leds))
			b += 1
	return out


# 每 batch 拍留一条快照（用于与 runner 的跨多拍推进对齐）
func _pick_by_batch(rows: Array, batch: int) -> Array:
	var out: Array = []
	var i: int = batch - 1
	while i < rows.size():
		out.append(rows[i])
		i += batch
	return out


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：关 %s / 开 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


func test_class_exists() -> void:
	assert_true(ClassDB.class_exists("SWBeatRunner"), "dll 应注册 SWBeatRunner")


func test_runner_engaged() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.led_color_at_render_enabled = false
	sys.io_beat_runner_enabled = true
	sys.io_beat_full_enabled = false
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	assert_true(bool(sys.call("io_runner_begin_sync")), "runner 应建表成功（sync 模式）")
	assert_true(bool(sys.get("_io_runner_on")), "runner 应接管（_io_runner_on）")
	assert_true(bool(sys.get("_io_runner_sync_mode")), "sync 模式应置位")
	assert_not_null(sys.get("_io_runner"), "_io_runner 应已实例化")
	assert_true(sys._io_runner.is_ready(), "SWBeatRunner 应 ready")
	assert_eq(int(sys.call("io_runner_step_sync", 1)), 1, "应能同步推 1 拍")
	assert_eq(int(sys._io_runner.get_beats()), 1, "runner 内部拍号应前进 1")


func test_matches_gdscript_small() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 4, true)
	var on := _run("runner", 4, true)
	_assert_parity(off, on, "小链(words=1)")


func test_matches_gdscript_multiword() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 88, true)
	var on := _run("runner", 88, true)
	_assert_parity(off, on, "多字组(words=2,88LED)")


func test_steady_parity() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 4, false)
	var on := _run("runner", 4, false)
	_assert_parity(off, on, "稳态(无MCU)")


func test_two_groups_parity() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 4, true, 2)
	var on := _run("runner", 4, true, 2)
	_assert_parity(off, on, "两组(跨组方向链)")


# 停表重建：增删实体后 runner 必须停表 → dump 平面交还 → _lvl 镜像回灌 → 重建再起。
# 回灌若有偏差，重建后首拍会漏推/多推方向链，后续拍的 LED 输入电平就会与逐台路径分叉。
func test_mutate_midrun_parity() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 6, true, 1, BEATS / 2)
	var on := _run("runner", 6, true, 1, BEATS / 2)
	_assert_parity(off, on, "中途增删实体(停表重建)")


# 一帧跨多拍：主线程每 3 拍才 poll 一次。C++ 侧的 _lvl 差分基准是「上次已送达」的
# 完整镜像，中间拍（高相位推的 led_in、低相位翻的方向口）不能因只留最后一拍而丢。
func test_poll_multibeat_parity() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var off := _run("off", 4, true)
	var on := _run("runner", 4, true, 1, -1, 3)
	_assert_parity(_pick_by_batch(off, 3), on, "一帧跨3拍(poll差额)")


# 真线程：start(true) 后子线程自己出拍，主线程只 poll 快照。
# 覆盖实机路径（建线程 / 快照送达 / 停表交还）——headless 下 std::thread 照样能跑。
func test_threaded_runs_and_stops() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.led_color_at_render_enabled = false
	sys.io_beat_runner_enabled = true
	sys.io_runner_half_us = 2000  # 2ms 半拍，等拍快一点
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	assert_true(bool(sys.call("_io_runner_start", true)), "runner 应起线程")
	assert_true(bool(sys.get("_io_runner_on")), "runner 应接管")
	assert_true(bool(sys._io_runner.is_running()), "子线程应在跑")
	# 主线程只 poll（不推拍）：拍数必须自己涨
	var ticks0: int = 0
	var deadline: int = Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_poll")
		ticks0 = int(sys.io_beat_of(mcu))
		if ticks0 >= 2:
			break
		OS.delay_usec(2000)
	assert_gt(ticks0, 0, "子线程应自己出拍（beat_ticks 增长）")
	assert_true(int(sys._io_runner.get_beats()) >= 2, "runner 内部拍号应前进")
	# 停表交还：平面/拍数仍可读，状态复位
	sys.call("_io_runner_pause")
	assert_false(bool(sys._io_runner.is_running()), "pause 应让线程退出")
	sys.call("_io_runner_shutdown")
	assert_false(bool(sys.get("_io_runner_on")), "shutdown 后应复位")
	assert_not_null(mcu.io_slot, "停表后实体槽位仍可用")


# 运行中放物品：实机每次放置都走「停表 → 交还 → 重建 → 继续跑」。
# 必须不崩、不丢平面，并且重建后继续出拍。
func test_threaded_restart_on_mutate() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.led_color_at_render_enabled = false
	sys.io_beat_runner_enabled = true
	sys.io_runner_half_us = 2000
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	assert_true(bool(sys.call("_io_runner_start", true)), "runner 应起线程")
	OS.delay_usec(20000)
	sys.call("_io_runner_poll")
	# 放置一颗新 LED（spawn/bind 内部会 _io_runner_pause）后再重建
	var l2 = sys.call("spawn_led", _w(Vector2i(1 + 4, 0)))
	assert_not_null(l2, "新 LED 应能放置")
	sys.call("bind_circuit", l2, "led")
	sys.call("_io_runner_restart")
	assert_true(bool(sys.get("_io_runner_on")), "重建后应继续接管")
	assert_true(bool(sys._io_runner.is_running()), "重建后子线程应在跑")
	var b0: int = int(sys.io_beat_of(mcu))
	var deadline: int = Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_poll")
		if int(sys.io_beat_of(mcu)) > b0 + 1:
			break
		OS.delay_usec(2000)
	assert_gt(int(sys.io_beat_of(mcu)), b0, "重建后应继续出拍")
	sys.call("_io_runner_shutdown")