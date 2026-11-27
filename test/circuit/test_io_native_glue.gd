extends GutTest

# P4 · IO 组级原生位平面胶水（SWIoBatchGlue，C++）的对拍守卫。
#
# 优化：SWIoBatch.tick() 的「多子电路整拍 + 纹波级联 / 组合环收敛」收进一次 C++ 调用
# （九张平面只 detach 一次，收敛快照/比较是裸指针 memcmp）。语义必须与 GDScript 逐子电路
# tick 逐位一致 —— 这里拿真实 saves 的 MCU（cascade=1，会触发级联收敛）+ LED 链，
# 原生开/关各跑同样的六步相位序列，逐拍比对可观测输出。
#
# 三类用例：
#   1. 类存在 + 原生真 engaged（_glue 就绪，杜绝静默回退让对拍空转）。
#   2. 原生开/关逐拍可观测输出逐位一致（MCU+4LED，24 拍）。
#   3. extract_outputs 与 GDScript led_color_index / 位提取逐位一致（确定性掩码）。
#
# 依赖 user://saves 的真实 led/mcu 电路：没有就跳过。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const ACTIONS := preload("res://domain/entity/sw_robot_actions.gd")
const BEATS: int = 24


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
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


func _run(native: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_native_glue_enabled = native
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		_beat(sys)
		var row: Array = [int(mcu.data_out)]
		for l in leds:
			row.append([
				int(sys.call("read_input_level", l, "input_west_0")),
				int(sys.call("read_input_level", l, "input_west_1")),
				int(sys.call("read_input_level", l, "input_west_2")),
				int(sys.call("read_output_level", l, "led_out_0")),
				int(l.data_out),
				int(l.led_color)])
		out.append(row)
	return out


func test_glue_class_exists() -> void:
	assert_true(ClassDB.class_exists("SWIoBatchGlue"), "SWIoBatchGlue 应已注册进 dll")


func test_native_engaged() -> void:
	if not _has_saves():
		pass_test("无 user://saves led/mcu，跳过")
		return
	if not ClassDB.class_exists("SWIoBatchGlue"):
		fail_test("SWIoBatchGlue 类不存在")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_native_glue_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	_beat(sys)
	assert_not_null(mcu.io_batch, "MCU 应入批量组")
	assert_not_null(mcu.io_batch._glue, "原生胶水应已建立（非静默回退）")
	assert_true(mcu.io_batch._glue.is_ready(), "原生胶水应就绪")


func test_native_matches_gdscript() -> void:
	if not _has_saves():
		pass_test("无 user://saves led/mcu，跳过")
		return
	var off = _run(false)
	var on = _run(true)
	assert_eq(off.size(), on.size())
	for b in off.size():
		assert_eq(str(off[b]), str(on[b]), "拍 %d：原生开/关可观测输出必须逐位一致" % b)


func test_extract_outputs_matches_gdscript() -> void:
	if not ClassDB.class_exists("SWIoBatchGlue"):
		fail_test("SWIoBatchGlue 类不存在")
		return
	var glue = ClassDB.instantiate("SWIoBatchGlue")
	# 确定性掩码：覆盖各种 led_out 组合 + data_out
	var masks := PackedInt64Array([
		0b1010101010101010,  # led_out_0
		0b1100110011001100,  # led_out_1
		0b1111000011110000,  # led_out_2
		0b1001100110011001,  # data_out
	])
	var n: int = 16
	var bits := PackedInt32Array()
	for i in n:
		bits.append(i)
	var out: PackedInt32Array = glue.extract_outputs([masks, bits, n])
	assert_eq(out.size(), n * 2, "返回长度应为 2n")
	for i in n:
		var bit: int = bits[i]
		var l0: int = int((masks[0] >> bit) & 1)
		var l1: int = int((masks[1] >> bit) & 1)
		var l2: int = int((masks[2] >> bit) & 1)
		var b3: int = l0 | (l1 << 1) | (l2 << 2)
		var expect_color: int = ACTIONS.led_color_index(b3)
		var expect_data: int = int((masks[3] >> bit) & 1)
		assert_eq(out[i * 2], expect_color, "台 %d 颜色下标" % i)
		assert_eq(out[i * 2 + 1], expect_data, "台 %d data_out" % i)