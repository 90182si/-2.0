extends GutTest

# 放置期解析接线 + 紧 gather（dir_gather_enabled）的对拍守卫。
#
# 优化：放置期把每条方向链一次性解析成扁平 link 表（发送方/接收方的平面基底、字下标、位号、
# 掩码全预解析），每相位两阶段（先读全部发送方输出位 → 再统一写变更位）直接对批量组 buf 做
# 整数位运算，sent 用扁平 PackedInt32Array（零分配）。保留「先读完再统一写」的一拍纹波语义 +
# 复用 _flush_io_dirty 补算。语义必须与逐 link 路径逐位一致（含多级链 MCU→LED→LED… 的故意一拍延迟）。
#
# 用例：
#   1. 稳态（一排 LED 无 MCU）：开/关逐拍零差异。
#   2. 耦合（MCU→LED 链，输出每拍变）：开/关逐拍零差异，且 gather 确实写回（perf_dir_gather_links>0）。
#   3. 多级链（MCU + 8 LED）：逐拍零差异（验证一拍纹波语义不被「立即收敛」破坏）。
#   4. 换邻居（同格删旧放新，instance_id 变）：首推必写，开/关逐拍零差异。
#   5. 中途切换：先逐 link 跑几拍再开 gather 续跑，与全程 gather 终态一致。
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


func _snapshot(sys, mcu, leds: Array) -> Array:
	var row: Array = [int(mcu.data_out) if mcu != null else -1]
	for l in leds:
		row.append([
			int(sys.call("read_input_level", l, "input_west_0")),
			int(sys.call("read_input_level", l, "input_west_1")),
			int(sys.call("read_input_level", l, "input_west_2")),
			int(sys.call("read_output_level", l, "led_out_0")),
			int(sys.call("read_output_level", l, "led_out_1")),
			int(sys.call("read_output_level", l, "led_out_2")),
			int(sys.call("read_output_level", l, "output_east_0")),
			int(sys.call("read_output_level", l, "output_east_1")),
			int(sys.call("read_output_level", l, "output_east_2")),
			int(l.data_out),
			int(l.led_color)])
	return row


# 一排 LED（可选 MCU 驱动），跑 BEATS 拍，返回 [每拍快照, 累计写回标脏 link 数]
func _run(gather: bool, with_mcu: bool, led_count: int = 4) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_gather_enabled = gather
	var mcu = null
	if with_mcu:
		mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in led_count:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		_beat(sys)
		out.append(_snapshot(sys, mcu, leds))
	return [out, int(sys.perf_dir_gather_links)]


func _assert_parity(a: Array, b: Array, label: String) -> void:
	assert_eq(a.size(), b.size())
	for i in a.size():
		if str(a[i]) != str(b[i]):
			fail_test("%s 第 %d 拍不一致：逐link %s / gather %s" % [label, i, str(a[i]), str(b[i])])
			return
	pass_test("%s %d 拍逐位一致" % [label, a.size()])


# 稳态：无 MCU，led_in 恒 0 → 输出不变 → gather 首推后应跳过且与逐 link 一致
func test_steady_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, false)
	var on := _run(true, false)
	_assert_parity(off[0], on[0], "稳态")


# 耦合：MCU→LED 链每拍输入在变，gather 不得改变任何一拍的可观测值，且确实写回
func test_coupled_parity_and_writes() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, true)
	var on := _run(true, true)
	_assert_parity(off[0], on[0], "耦合")
	assert_gt(on[1], 0, "耦合下 gather 应写回变更 link（perf_dir_gather_links>0）")
	assert_eq(off[1], 0, "关闭 gather 时不应有 gather 写回计数")


# 多级链：MCU + 8 LED（LED 有 output_east → 多级方向链），验证一拍纹波语义逐位一致
func test_multihop_chain_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var off := _run(false, true, 8)
	var on := _run(true, true, 8)
	_assert_parity(off[0], on[0], "多级链8LED")


# 换邻居：同格删旧放新（instance_id 变），gather 必须全位重推初始电平，与逐 link 一致
func test_neighbor_replace_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var results: Array = []
	for gather in [false, true]:
		var sys = SYS.new()
		sys.io_batch_enabled = true
		sys.dir_gather_enabled = gather
		var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
		var l = sys.call("spawn_led", _w(Vector2i(1, 0)))
		sys.call("bind_circuit", l, "led")
		var out: Array = []
		for b in 8:
			_beat(sys)
			out.append(_snapshot(sys, mcu, [l]))
		sys.call("remove_entity", l)
		var l2 = sys.call("spawn_led", _w(Vector2i(1, 0)))
		sys.call("bind_circuit", l2, "led")
		for b in 8:
			_beat(sys)
			out.append(_snapshot(sys, mcu, [l2]))
		results.append(out)
	_assert_parity(results[0], results[1], "换邻居")


# 中途切换：先逐 link 跑 8 拍再开 gather 续跑 16 拍，与全程 gather 终态一致（状态可无缝接管）
func test_midrun_switch_parity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sys_a = SYS.new()
	sys_a.io_batch_enabled = true
	sys_a.dir_gather_enabled = true
	var mcu_a = sys_a.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys_a.call("bind_circuit", mcu_a, "mcu")
	var leds_a: Array = []
	for i in 4:
		var l = sys_a.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys_a.call("bind_circuit", l, "led")
		leds_a.append(l)
	for b in BEATS:
		_beat(sys_a)
	var sys_b = SYS.new()
	sys_b.io_batch_enabled = true
	sys_b.dir_gather_enabled = false
	var mcu_b = sys_b.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys_b.call("bind_circuit", mcu_b, "mcu")
	var leds_b: Array = []
	for i in 4:
		var l = sys_b.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys_b.call("bind_circuit", l, "led")
		leds_b.append(l)
	for b in 8:
		_beat(sys_b)
	sys_b.dir_gather_enabled = true
	for b in BEATS - 8:
		_beat(sys_b)
	_assert_parity([_snapshot(sys_a, mcu_a, leds_a)], [_snapshot(sys_b, mcu_b, leds_b)], "中途切换终态")
