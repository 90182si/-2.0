extends GutTest
# 级联 p2+p3 合并批量（io_cascade_batch_enabled）对拍守卫。
# 与「p2 读输出 + p3 推右邻」两遍路径在每拍末逐位等价：data_out / led_color / led_out_* 全同。
# 组合覆盖：dir_gather 开/关 × led_color_at_render 开/关 × io_batch 开/关（非批量回退）。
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
	sys.call("_flush_visual")

func _snapshot(sys, mcu, leds: Array) -> Array:
	var row: Array = [int(mcu.data_out) if mcu != null else -1]
	for l in leds:
		var st: Dictionary = sys.call("io_state_of", l)
		row.append([int(l.led_color), int(st.get("led_color", -1)), int(l.data_out),
				int(st.get("data_out", -1)),
				int(sys.call("read_output_level", l, "led_out_0")),
				int(sys.call("read_output_level", l, "led_out_1")),
				int(sys.call("read_output_level", l, "led_out_2"))])
	return row

func _setup(cascade: bool, gather: bool, render: bool, batch: bool, with_mcu: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = batch
	sys.dir_gather_enabled = gather
	sys.led_color_at_render_enabled = render
	sys.io_cascade_batch_enabled = cascade
	var mcu = null
	if with_mcu:
		mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 6:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	return [sys, mcu, leds]

func _run_pair(gather: bool, render: bool, batch: bool, with_mcu: bool) -> void:
	var a := _setup(false, gather, render, batch, with_mcu)
	var b := _setup(true, gather, render, batch, with_mcu)
	for k in BEATS:
		_beat(a[0])
		_beat(b[0])
		assert_eq(_snapshot(b[0], b[1], b[2]), _snapshot(a[0], a[1], a[2]),
				"beat %d cascade on/off 应逐位一致 (gather=%s render=%s batch=%s mcu=%s)" % [k, gather, render, batch, with_mcu])

func test_parity_matrix() -> void:
	if not _has_saves():
		gut.p("跳过：缺 user://saves led/mcu")
		return
	for gather in [false, true]:
		for render in [false, true]:
			for batch in [false, true]:
				_run_pair(gather, render, batch, true)

func test_parity_no_mcu_steady() -> void:
	if not _has_saves():
		gut.p("跳过：缺 user://saves led/mcu")
		return
	_run_pair(true, true, true, false)
