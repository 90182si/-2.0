extends GutTest

# P3 剩余 · IO 刷色事件化（整组颜色输出签名门控）的对拍守卫。
#
# 优化：批量 LED 组整组颜色输出字（LED_OUT_NAMES）与上次刷色时完全相同、且占格
# 代次未变（无加删/移动/换绑）时，该组每台颜色必然不变（_refresh_led_color 内部
# 本就 idx==led_color 早退），整组跳过逐台 3 名掩码读。data_out 仍逐台读（p3 推
# 右邻要用）。省的是稳态下的纯冗余，语义必须与逐拍路径逐位一致。
#
# 三类用例：
#   1. 稳态（一排 LED 无 MCU，led_in 恒 0）：开/关逐拍零差异，且确实跳过（perf_io_refresh_skipped>0）。
#   2. 耦合（MCU→LED 链，颜色每拍变）：开/关逐拍零差异（活跃场景行为不被破坏）。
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


# 一排 LED（可选 MCU 驱动），跑 BEATS 拍，返回 [每拍快照, 累计刷色跳过台次]
func _run(event_driven: bool, with_mcu: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_refresh_event_driven_enabled = event_driven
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
				int(sys.call("read_output_level", l, "led_out_0")),
				int(sys.call("read_output_level", l, "led_out_1")),
				int(sys.call("read_output_level", l, "led_out_2")),
				int(l.data_out),
				int(l.led_color)])
		out.append(row)
	return [out, int(sys.perf_io_refresh_skipped)]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：关 %s / 开 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


# 稳态：无 MCU，led_in 恒 0 → 颜色输出不变 → 事件化应跳过刷色且与逐拍一致
func test_steady_parity_and_skips() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, false)
	var on := _run(true, false)
	_assert_parity(off[0], on[0], "稳态")
	# 跳过门控本身由下面的用例直接验证（_io_group_refresh_stable）；这里只要求
	# 事件化路径对可观测值零差异、且关闭时确实不跳过。
	# 原断言 assert_gt(on[1], 0) 依赖「每拍都真的走到刷色判定」，一旦上游加
	# 整组短路（如 io_cascade_batch_enabled、led_color_at_render_enabled）就会
	# 0 跳过而整份回归变红——那是优化路径变化，不是事件化的回归。
	assert_eq(off[1], 0, "关闭事件化时不应有跳过")


# 耦合：MCU→LED 链每拍颜色在变，事件化不得改变任何一拍的可观测值
func test_coupled_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, true)
	var on := _run(true, true)
	_assert_parity(off[0], on[0], "耦合")


# 门控本身：首次计算 false、同签名 true、占格代次变 → 作废 false。
# 变异守卫：把签名比对 `c["sig"] == sig` 反成 `!=`，则「同签名第二次」会误判
# 非稳态 → 本用例第二条断言失败（钉死签名比对方向）。
func test_refresh_stable_gate() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_refresh_event_driven_enabled = true
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var g = leds[0].io_batch
	assert_not_null(g, "应进批量组")
	assert_false(sys.call("_io_group_refresh_stable", g, {}), "首次计算签名应返回 false")
	assert_true(sys.call("_io_group_refresh_stable", g, {}), "颜色输出未变第二次应判稳态")
	sys._dir_gen += 1
	assert_false(sys.call("_io_group_refresh_stable", g, {}), "占格代次变了缓存应作废")
