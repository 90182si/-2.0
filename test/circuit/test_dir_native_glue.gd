extends GutTest

# 方向链 SoA 原生扫描（SWDirLinkGlue）的对拍守卫。
#
# 优化：把 _step_dir_links 的「读发送方输出位 + 与上次推送值比对 + 收集变更」整段
# 下沉 C++ 持久 SoA（每相位只传一小撮发送方输出整字），写回仍在 GDScript。
# 语义必须与逐 link GDScript 路径逐位一致（sent 单缓存跨高低相位振荡、失效重推、标脏）。
#
# 用例：
#   1. 类存在（dll 已注册 SWDirLinkGlue）。
#   2. 原生确实接管（_dir_glue_ok 且 is_ready，杜绝静默回退空转）。
#   3. 小链（MCU+4LED，words=1）：开/关原生逐拍零差异。
#   4. 多字组（MCU+88LED，words=2，位号≥64）：开/关逐拍零差异（全字扫描路径）。
#   5. 活跃链确有变更推送（perf_dir_native_changes>0）。
#   6. 稳态（无 MCU）：开/关逐拍零差异。
#
# 依赖 user://saves 的真实 led/mcu 电路：没有就跳过。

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


# 一排 nled 个 LED（可选 MCU 驱动），跑 BEATS 拍，返回 [每拍快照, 累计原生变更推送数]
# switch_at >= 0：第 switch_at 拍开始把 dir_native_enabled 关掉（测灰度中途回退）
func _run(native: bool, nled: int, with_mcu: bool, switch_at: int = -1) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_native_enabled = native
	var mcu = null
	if with_mcu:
		mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in nled:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		if switch_at >= 0 and b == switch_at:
			sys.dir_native_enabled = false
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
	return [out, int(sys.perf_dir_native_changes)]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：关 %s / 开 %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


func test_glue_class_exists() -> void:
	assert_true(ClassDB.class_exists("SWDirLinkGlue"), "dll 应注册 SWDirLinkGlue")


func test_native_engaged() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_native_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	_beat(sys)
	assert_true(bool(sys._dir_glue_ok), "原生方向链应接管（_dir_glue_ok）")
	assert_not_null(sys._dir_glue, "_dir_glue 应已建")
	assert_true(sys._dir_glue.is_ready(), "SWDirLinkGlue 应 ready")
	assert_gt(sys._dir_glue.size(), 0, "link 表应非空")


func test_native_matches_gdscript_small() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, true)
	var on := _run(true, 4, true)
	_assert_parity(off[0], on[0], "小链(words=1)")


func test_native_matches_gdscript_multiword() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 88, true)
	var on := _run(true, 88, true)
	_assert_parity(off[0], on[0], "多字组(words=2,88LED)")


func test_native_active_changes() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var on := _run(true, 4, true)
	assert_gt(on[1], 0, "活跃 MCU→LED 链应有原生变更推送（perf_dir_native_changes>0）")


func test_steady_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, false)
	var on := _run(true, 4, false)
	_assert_parity(off[0], on[0], "稳态(无MCU)")


# 灰度中途回退：前半程原生、后半程逐 link。原生的 sent 在 C++ 里，e.dir_sent 镜像已陈旧，
# 切回逐 link 时必须清空重推（清得不对就会「镜像恰好等于当前值 → 漏推」而错拍）。
func test_switch_off_midrun_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, 4, true)
	var sw := _run(true, 4, true, BEATS / 2)
	_assert_parity(off[0], sw[0], "半途关原生(原生→逐link)")