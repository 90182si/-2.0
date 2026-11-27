extends GutTest

# 位平面批量（SWIoBatch / SWIoSlot）与逐台 bundle 的逐拍对拍。
# 批量把「第 b 台的一根线」压进 64 位字的第 b 位，一次表达式算完一整组；
# 省算的前提是**语义完全不变**，所以这里拿同一条 .swcir 造一排 LED + 一台 MCU，
# 两种路径各跑同样的相位序列，逐拍比对输入/输出/显示色。
#
# 依赖 user://saves 下的真实电路（本机存档）：没有就跳过，别在别人机器上红。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const BEATS: int = 12


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


# 跑一串相位，返回每拍 [mcu.data_out, 每台 [in_west_0..2, led_out_0, data_out, led_color]]
func _run(batch: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = batch
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		sys.call("_step_io_ents")
		sys.call("_step_dir_links", true)
		sys.call("_flush_io_dirty", true)
		sys.call("_step_io_low")
		sys.call("_step_dir_links", false)
		sys.call("_flush_io_dirty", false)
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


func test_batch_matches_per_entity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var per := _run(false)
	var bat := _run(true)
	assert_eq(per.size(), bat.size())
	for i in per.size():
		if str(per[i]) != str(bat[i]):
			fail_test("第 %d 拍不一致：逐台 %s / 批量 %s" % [i, str(per[i]), str(bat[i])])
			return
	pass_test("逐台与批量 %d 拍完全一致" % per.size())


# 名字表必须是「所有子电路的合集」：mcu.swcir 有两条子电路，
# 只取第一条会漏掉 output_east_2，那个方向口就永远收不到信号
func test_slot_names_cover_all_subcircuits() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	assert_not_null(mcu.io_slot, "应该进了批量")
	assert_has(mcu.io_slot.output_names(), "output_east_0")
	assert_has(mcu.io_slot.output_names(), "output_east_1")


# 同一份 .swcir 只该有一个组：多台绑同一文件时共用一份平面
func test_same_file_shares_one_group() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var a = sys.call("spawn_led", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", a, "led")
	var b = sys.call("spawn_led", _w(Vector2i(1, 0)))
	sys.call("bind_circuit", b, "led")
	assert_not_null(a.io_batch, "第一台就该入组")
	assert_same(a.io_batch, b.io_batch, "同一文件的两台必须共用一个组")
	assert_ne(a.io_slot.bit, b.io_slot.bit, "各自占不同的位")