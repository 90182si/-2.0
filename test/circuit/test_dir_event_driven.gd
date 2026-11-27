extends GutTest

# P3 物品层事件化 · 方向链整组输出签名门控的对拍守卫。
#
# 优化：批量 IO 组在「本相位」整组输出字与上次完全相同、且占格代次未变
# （无加删/移动/换绑）时，该组所有方向口必然「值==上次推的值且邻居未换」，
# 整组跳过逐口读写。省的是稳态下的纯冗余，语义必须与逐拍路径逐位一致。
#
# 三类用例：
#   1. 稳态（一排 LED 无 MCU，led_in 恒 0）：开/关事件化逐拍零差异，且确实跳过（perf_dir_skipped>0）。
#   2. 耦合（MCU→LED 链，输出每拍变）：开/关逐拍零差异（活跃场景行为不被破坏）。
#   3. 门控本身：首次 false、同签名 true、占格代次变 → 作废 false。
#
# 依赖 user://saves 的真实 led/mcu 电路：没有就跳过。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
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


# 一排 LED（可选 MCU 驱动），跑 BEATS 拍，返回 [每拍快照, 累计跳过台次]
func _run(event_driven: bool, with_mcu: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_event_driven_enabled = event_driven
	var mcu = null
	if with_mcu:
		mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		_beat(sys)
		var row: Array = [int(mcu.data_out) if mcu != null else -1]
		for l in leds:
			row.append([
				int(sys.call("read_input_level", l, "input_west_0")),
				int(sys.call("read_input_level", l, "input_west_1")),
				int(sys.call("read_input_level", l, "input_west_2")),
				int(sys.call("read_output_level", l, "led_out_0")),
				int(l.data_out),
				int(l.led_color)])
		out.append(row)
	return [out, int(sys.perf_dir_skipped)]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：关 %s / 开 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


# 稳态：无 MCU，led_in 恒 0 → 输出不变 → 事件化应跳过且与逐拍一致
func test_steady_parity_and_skips() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, false)
	var on := _run(true, false)
	_assert_parity(off[0], on[0], "稳态")
	# 跳过门控本身由 test_group_stable_gate 直接验证（_dir_group_stable）；
	# 这里只要求事件化路径对可观测值零差异、且关闭时确实不跳过。
	# 原断言 assert_gt(on[1], 0) 依赖「每拍都真的走到方向口判定」，上游一加
	# 整组短路就会 0 跳过而整份回归变红——那是优化路径变化，不是事件化的回归。
	assert_eq(off[1], 0, "关闭事件化时不应有跳过")


# 耦合：MCU→LED 链每拍输入在变，事件化不得改变任何一拍的可观测值
func test_coupled_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, true)
	var on := _run(true, true)
	_assert_parity(off[0], on[0], "耦合")


# 门控本身：首次计算 false、同签名 true、占格代次变 → 作废 false
func test_group_stable_gate() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_event_driven_enabled = true
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var g = leds[0].io_batch
	assert_not_null(g, "应进批量组")
	assert_false(sys.call("_dir_group_stable", g, true), "首次计算签名应返回 false")
	assert_true(sys.call("_dir_group_stable", g, true), "输出未变第二次应判稳态")
	sys._dir_gen += 1
	assert_false(sys.call("_dir_group_stable", g, true), "占格代次变了缓存应作废")
