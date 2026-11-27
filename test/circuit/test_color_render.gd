extends GutTest

# LED 刷色移到渲染帧（led_color_at_render_enabled）的对拍守卫。
#
# 优化：每拍/每相位不再读 3 位颜色刷 tint，改在 _flush_visual（帧末视觉提交）时从批量组
# 当前输出字取色统一刷一次。高 clk 下一帧多拍只刷一次色。led_color 缓存只在渲染帧更新；
# io_state_of 查询时懒计算保可观测。语义必须与逐拍刷色在「拍末+渲染帧后」逐位一致。
#
# 用例：
#   1. 稳态（一排 LED 无 MCU）：开/关逐拍零差异。
#   2. 耦合（MCU→LED 链，颜色每拍变）：开/关每拍渲染后零差异。
#   3. 可观测懒计算：开时 io_state_of 在渲染前就能读到「此刻」的色（不滞后）。
#   4. 一帧多拍：开时 K 拍只渲染一次，终态色与逐拍渲染一致（解耦正确）。
#   5. 渲染刷色计数：开时 perf_led_color_render>0，关时 ==0。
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


# 一个完整拍 + 帧末视觉提交（渲染帧刷色在这里发生）
func _beat_render(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)
	sys.call("_flush_visual")


# 只跑仿真拍，不渲染（用于「一帧多拍」与可观测懒计算用例）
func _beat_only(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _snapshot(sys, mcu, leds: Array) -> Array:
	var row: Array = [int(mcu.data_out) if mcu != null else -1]
	for l in leds:
		var st: Dictionary = sys.call("io_state_of", l)
		row.append([
			int(l.led_color),
			int(st.get("led_color", -1)),
			int(l.data_out),
			int(sys.call("read_output_level", l, "led_out_0")),
			int(sys.call("read_output_level", l, "led_out_1")),
			int(sys.call("read_output_level", l, "led_out_2"))])
	return row


func _setup(render_flag: bool, with_mcu: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.led_color_at_render_enabled = render_flag
	var mcu = null
	if with_mcu:
		mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	return [sys, mcu, leds]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：逐拍 %s / 渲染帧 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


func test_steady_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _setup(false, false)
	var on := _setup(true, false)
	var a: Array = []
	var b: Array = []
	for i in BEATS:
		_beat_render(off[0])
		_beat_render(on[0])
		a.append(_snapshot(off[0], off[1], off[2]))
		b.append(_snapshot(on[0], on[1], on[2]))
	_assert_parity(a, b, "稳态")


func test_coupled_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _setup(false, true)
	var on := _setup(true, true)
	var a: Array = []
	var b: Array = []
	for i in BEATS:
		_beat_render(off[0])
		_beat_render(on[0])
		a.append(_snapshot(off[0], off[1], off[2]))
		b.append(_snapshot(on[0], on[1], on[2]))
	_assert_parity(a, b, "耦合")


# 可观测懒计算：开时渲染前 io_state_of 就能读到此刻的色，且与渲染后的 led_color 一致
func test_observability_lazy() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var on := _setup(true, true)
	var sys = on[0]
	var leds: Array = on[2]
	for i in 12:
		_beat_only(sys)
		# 渲染前：io_state_of 懒计算应等于「现算」的色（_led_color_index_now）
		for l in leds:
			var st: Dictionary = sys.call("io_state_of", l)
			var fresh: int = int(sys.call("_led_color_index_now", l))
			assert_eq(int(st.get("led_color", -1)), fresh, "渲染前 io_state_of 应懒计算到此刻的色")
		# 渲染后：led_color 缓存应追上懒计算值
		sys.call("_flush_visual")
		for l in leds:
			assert_eq(int(l.led_color), int(sys.call("_led_color_index_now", l)), "渲染后 led_color 应等于此刻色")


# 一帧多拍：开时 K 拍只渲染一次，终态色与「每拍都渲染」一致（解耦不丢最终状态）
func test_batch_render_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var per_beat := _setup(true, true)   # 每拍渲染
	var batched := _setup(true, true)    # K 拍渲染一次
	for i in BEATS:
		_beat_render(per_beat[0])
		_beat_only(batched[0])
	batched[0].call("_flush_visual")
	_assert_parity([_snapshot(per_beat[0], per_beat[1], per_beat[2])],
			[_snapshot(batched[0], batched[1], batched[2])], "一帧多拍终态")


func test_render_counter() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _setup(false, true)
	var on := _setup(true, true)
	for i in 8:
		_beat_render(off[0])
		_beat_render(on[0])
	assert_eq(int(off[0].perf_led_color_render), 0, "关闭时不应有渲染帧刷色")
	assert_gt(int(on[0].perf_led_color_render), 0, "开启时渲染帧应刷色（perf_led_color_render>0）")