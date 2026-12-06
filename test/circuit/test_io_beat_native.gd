extends GutTest

# P5 · IO 原生整拍记账（SWIoBatchGlue.tick_beat，C++）的对拍守卫。
#
# 优化：_step_io_ents 的 p1「逐台写 clk + 组求值」+ p2「读 data_out / led_out×3」
# 以及 _step_io_low 的「clk=0 + 求值」，合成「每组一次跨语言调用」——
# 位平面读写全在 C++ 裸指针里做，逐台的 set_input/掩码字典查全部消失。
#
# 语义必须与逐台路径逐位一致。这里 io_native_glue_enabled 两边都开
# （求值器相同，只差「记账在哪」），原生整拍开/关各跑同样的六步相位序列，
# 逐拍比对可观测输出（data_out / led_in / led_out / 颜色）。
#
# 两个规模：4 台（基本链路正确性）+ 72 台（跨 64 位字边界，验证 bit>>6 选字；
# GDScript 侧 _out_bits_masked 只在 bit<64 走整字掩码，>64 会退回逐口读）。

const SYS := preload("res://entity/sw_entity_layer_system.gd")
const ACTIONS := preload("res://entity/sw_robot_actions.gd")
const BEATS: int = 24


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SWDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


# 一个完整拍：高相位（io 记账 + 方向链 + 补算）→ 低相位（clk 落低再求值）
func _beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _run(beat_native: bool, n_led: int, beats: int) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_native_glue_enabled = true
	sys.io_beat_native_enabled = beat_native
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in n_led:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in beats:
		_beat(sys)
		var row: Array = [int(mcu.data_out), int(mcu.led_color)]
		for l in leds:
			row.append([
				int(sys.call("read_input_level", l, "input_west_0")),
				int(sys.call("read_input_level", l, "input_west_1")),
				int(sys.call("read_input_level", l, "input_west_2")),
				int(sys.call("read_output_level", l, "led_out_0")),
				int(sys.call("read_output_level", l, "led_out_1")),
				int(sys.call("read_output_level", l, "led_out_2")),
				int(l.data_out),
				int(l.led_color),
				int(l.beat_ticks),
			])
		out.append(row)
	return out


func test_glue_has_tick_beat() -> void:
	assert_true(ClassDB.class_exists("SWIoBatchGlue"), "SWIoBatchGlue 应已注册进 dll")
	if not ClassDB.class_exists("SWIoBatchGlue"):
		return
	var glue = ClassDB.instantiate("SWIoBatchGlue")
	assert_true(glue.has_method("tick_beat"), "胶水应暴露 tick_beat")


func test_beat_native_engaged() -> void:
	if not _has_saves():
		pass_test("无 saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_native_glue_enabled = true
	sys.io_beat_native_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	var l = sys.call("spawn_led", _w(Vector2i(1, 0)))
	sys.call("bind_circuit", l, "led")
	_beat(sys)
	# 原生真 engaged：否则对拍会空转（两条路径都退回逐台，永远相等）
	assert_gt(int(sys.perf_io_beat_native), 0, "原生整拍应真的跑过（非静默回退）")
	assert_not_null(l.io_batch, "LED 应入批量组")
	assert_not_null(l.io_batch._glue, "原生胶水应已建立")


func test_beat_native_matches_gdscript() -> void:
	if not _has_saves():
		pass_test("无 saves 的 led/mcu，跳过")
		return
	if not ClassDB.class_exists("SWIoBatchGlue"):
		fail_test("SWIoBatchGlue 类不存在")
		return
	var off = _run(false, 4, BEATS)
	var on = _run(true, 4, BEATS)
	assert_eq(off.size(), on.size())
	for b in off.size():
		assert_eq(str(off[b]), str(on[b]), "拍 %d：原生整拍开/关可观测输出必须逐位一致" % b)


# 跨 64 位字边界：一个组 72 台 → bit 0..71，第 64..71 台落在第二个字。
# C++ tick_beat 按 bit>>6 选字，应与此前「>64 退回逐口读」的逐台路径完全一致。
func test_beat_native_wide_group() -> void:
	if not _has_saves():
		pass_test("无 saves 的 led/mcu，跳过")
		return
	if not ClassDB.class_exists("SWIoBatchGlue"):
		fail_test("SWIoBatchGlue 类不存在")
		return
	var off = _run(false, 72, 8)
	var on = _run(true, 72, 8)
	assert_eq(off.size(), on.size())
	for b in off.size():
		assert_eq(str(off[b]), str(on[b]), "拍 %d（72 台跨字边界）：原生整拍必须与逐台一致" % b)