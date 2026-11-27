extends GutTest

# P5 LOD · 离屏脏区块延迟重建的对拍守卫。
#
# 优化：仿真照常跑（耦合链状态不能剔），e.led_color / draw_item.tint 每拍照常更新；
# flush_render 只把「与视口相交的脏区块」交给实体层重建，视口外的脏区块留在 _dirty_chunks
# 里推迟，进视野后下一次 flush 自然补刷。脏标记不丢 => 无回卷旧色风险。
#
# 五类用例：
#   1. 离屏推迟 / 在屏提交：视口内 chunk 被提交（移出 _dirty_chunks），视口外保留 + perf_chunks_culled>0。
#   2. 进视野补刷：移动视口覆盖原离屏 chunk → 下次 flush 提交。
#   3. 默认关：全部提交（不剔除）。
#   4. 视口未知（_lod_view_valid=false）：安全回退全提交。
#   5. 颜色对拍：真实 saves MCU→LED 链，cull 开/关 led_color 逐位一致（cull 不触颜色状态）。
#
# headless 无 view（_get_view()==null），提交与否靠 _dirty_chunks 移除 + perf 计数观测。
# 颜色对拍依赖 user://saves 的真实 led/mcu 电路：没有就跳过。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const BEATS: int = 24
const ON_SCREEN := Vector2i(0, 0)
const OFF_SCREEN := Vector2i(100000, 100000)


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _sys_with_view(cull: bool, view: Rect2) -> Object:
	var sys = SYS.new()
	sys.lod_render_cull_enabled = cull
	sys.on_view_rect_changed(view, Vector2.ZERO)
	return sys


func test_offscreen_deferred_onscreen_submitted() -> void:
	var sys = _sys_with_view(true, Rect2(0, 0, 4096, 4096))
	sys._dirty_chunks[ON_SCREEN] = true
	sys._dirty_chunks[OFF_SCREEN] = true
	sys.flush_render()
	assert_false(sys._dirty_chunks.has(ON_SCREEN), "在屏脏区块应被提交（移出 _dirty_chunks）")
	assert_true(sys._dirty_chunks.has(OFF_SCREEN), "离屏脏区块应保留推迟")
	assert_gt(sys.perf_chunks_culled, 0, "应记录被剔除的离屏区块")
	assert_eq(sys.perf_dirty_chunks, 1, "只提交 1 个在屏区块")


func test_reentry_flushes() -> void:
	var sys = _sys_with_view(true, Rect2(0, 0, 4096, 4096))
	sys._dirty_chunks[OFF_SCREEN] = true
	sys.flush_render()
	assert_true(sys._dirty_chunks.has(OFF_SCREEN), "首次离屏推迟")
	# 视口移到覆盖原离屏区块 → 下次 flush 补刷
	sys.on_view_rect_changed(Rect2(OFF_SCREEN, Vector2(4096, 4096)), Vector2.ZERO)
	sys.flush_render()
	assert_false(sys._dirty_chunks.has(OFF_SCREEN), "进视野后应补刷提交")


func test_default_off_flushes_all() -> void:
	var sys = _sys_with_view(false, Rect2(0, 0, 4096, 4096))
	sys._dirty_chunks[ON_SCREEN] = true
	sys._dirty_chunks[OFF_SCREEN] = true
	sys.flush_render()
	assert_false(sys._dirty_chunks.has(ON_SCREEN), "默认关：在屏提交")
	assert_false(sys._dirty_chunks.has(OFF_SCREEN), "默认关：离屏也提交（不剔除）")
	assert_eq(sys.perf_chunks_culled, 0, "默认关不剔除")


func test_view_invalid_flushes_all() -> void:
	var sys = SYS.new()
	sys.lod_render_cull_enabled = true
	# 未收到 on_view_rect_changed → _lod_view_valid=false → 安全回退全提交
	assert_false(sys._lod_view_valid)
	sys._dirty_chunks[OFF_SCREEN] = true
	sys.flush_render()
	assert_false(sys._dirty_chunks.has(OFF_SCREEN), "视口未知时应全提交（安全回退）")


func _beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _color_run(cull: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.lod_render_cull_enabled = cull
	# 视口只盖住前两台 LED，后两台离屏（cull 开时其脏区块被推迟，但颜色状态照常更新）
	sys.on_view_rect_changed(Rect2(0, 0, 4096, 4096), Vector2.ZERO)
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
		sys.flush_render()
		var row: Array = []
		for l in leds:
			row.append(int(l.led_color))
		out.append(row)
	return out


func test_color_parity_cull_on_off() -> void:
	if not _has_saves():
		pass_test("无 user://saves led/mcu，跳过颜色对拍")
		return
	var off = _color_run(false)
	var on = _color_run(true)
	assert_eq(off.size(), on.size())
	for b in off.size():
		assert_eq(off[b], on[b], "拍 %d：cull 开/关 led_color 必须逐位一致（cull 不触颜色状态）" % b)