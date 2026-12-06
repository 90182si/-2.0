extends GutTest

# 整拍 + 实体镜像（SWBeatGlue）的对拍守卫。
#
# 优化：把一相位的六件事（写 clk → 逐组求值 → 读输出 → 方向链推送 → p3 推格 →
# 脏组回算）收成**一次**跨语言调用，实体镜像（台→组/位号、名字→平面段、左邻、
# 收发段、_lvl 语义镜像、sent）全部搬进 C++。GDScript 只按返回值做字段回写。
#
# 语义必须与逐台路径逐位一致：本测试逐拍比对「输入口电平 / 输出口电平 / data_out /
# led_color / beat_ticks」，并验证灰度中途关掉时 _lvl 镜像回灌正确。
#
# 用例：
#   1. 类存在（dll 已注册 SWBeatGlue）。
#   2. 整拍确实接管（_io_full_ok + is_ready，杜绝静默回退空转）。
#   3. 小链（MCU+4LED，words=1）：开/关逐拍零差异。
#   4. 多字组（MCU+88LED，words=2，位号≥64）：开/关逐拍零差异。
#   5. 稳态（无 MCU，纯 p3 推格）：开/关逐拍零差异。
#   6. 两个组（两排 MCU+LED，跨组方向链）：开/关逐拍零差异。
#   7. 半途关整拍（整拍→逐台）：_lvl 镜像回灌后仍逐拍一致。
#   8. 半途增删实体：静态半重建 + update_links 增量换方向链表/左邻后仍逐拍一致。
#
# 依赖 user://saves 的 led/mcu 电路：没有就跳过。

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
			int(l.beat_ticks)])
	row.append(sys.get("_io_dirty").size())
	return row


# rows 排（每排一个 MCU + nled 个 LED 向东），跑 BEATS 拍。
# switch_at >= 0：第 switch_at 拍开始把 io_beat_full_enabled 关掉（测灰度中途回退）
# mutate_at >= 0：第 mutate_at 拍行尾加一颗 LED + 删掉第 3 颗（测两段式建表的增量重建）
func _run(full: bool, nled: int, with_mcu: bool, rows: int = 1, switch_at: int = -1,
		mutate_at: int = -1) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_beat_full_enabled = full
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
	var out: Array = []
	for b in BEATS:
		if switch_at >= 0 and b == switch_at:
			sys.io_beat_full_enabled = false
		if mutate_at >= 0 and b == mutate_at:
			# 增：行尾加一颗 → 组扩容（gen 变）+ 静态半重搬
			var l2 = sys.call("spawn_led", _w(Vector2i(1 + nled, 0)))
			if l2 != null:
				sys.call("bind_circuit", l2, "led")
				leds.append(l2)
			# 删：掉链中间一颗 → 方向链表 + 左邻要重算（update_links）
			sys.call("remove_entity", leds[2])
		_beat(sys)
		out.append(_snap(sys, mcus, leds))
	return [out, int(sys.perf_io_beat_native)]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：关 %s / 开 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


func test_class_exists() -> void:
	assert_true(ClassDB.class_exists("SWBeatGlue"), "dll 应注册 SWBeatGlue")


func test_full_engaged() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_beat_full_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	_beat(sys)
	assert_true(bool(sys._io_full_ok), "整拍应接管（_io_full_ok）")
	assert_not_null(sys._io_full, "_io_full 应已建")
	assert_true(sys._io_full.is_ready(), "SWBeatGlue 应 ready")
	assert_eq(int(sys.perf_io_beat_native), 2, "一高拍一低相位应各走一次整拍")


func test_matches_gdscript_small() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, true)
	var on := _run(true, 4, true)
	_assert_parity(off[0], on[0], "小链(words=1)")


func test_matches_gdscript_multiword() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 88, true)
	var on := _run(true, 88, true)
	_assert_parity(off[0], on[0], "多字组(words=2,88LED)")


func test_steady_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, false)
	var on := _run(true, 4, false)
	_assert_parity(off[0], on[0], "稳态(无MCU)")


func test_two_groups_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, true, 2)
	var on := _run(true, 4, true, 2)
	_assert_parity(off[0], on[0], "两组(跨组方向链)")


# 两段式建表的增量重建：静态半（台→组/位号/名字段）与动态半（方向链表 + 左邻）
# 分别靠实体集合代次与 _dir_gen 缓存。半途增删实体两条路径都会触发，必须仍与逐台一致。
func test_mutate_midrun_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 6, true, 1, -1, BEATS / 2)
	var on := _run(true, 6, true, 1, -1, BEATS / 2)
	_assert_parity(off[0], on[0], "中途增删实体(静态半+方向链重建)")


# 灰度中途回退：前半程整拍、后半程逐台。整拍期间 slot._lvl 完全没维护，
# 切回时必须把 C++ 的 _lvl 镜像回灌，否则逐台路径会拿陈旧电平做早退（漏推/多推）。
func test_switch_off_midrun_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, true)
	var sw := _run(true, 4, true, 1, BEATS / 2)
	_assert_parity(off[0], sw[0], "半途关整拍(整拍→逐台)")