extends GutTest

# MCU 带 LED 跑 10MHz · 能力边界守卫
#
# 结论（实测，诚实口径）：
#   * 短周期封闭链（MCU+8LED，period=384）：周期快进入环后查表跳拍，虚拟节拍率可达 10MHz；
#   * 长链（MCU+100LED）：每 LED 含纹波/分频寄存器，整链周期随链长指数爆炸（~2^100），
#     周期检测 detect_cap 内必无环；仿射探针亦判定非仿射（纹波进位是 AND，非线性）。
#     故现有两种快进都覆盖不了真实 100LED 链 → 快速回退、绝不单帧闷跑（无尖峰守卫）。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_mcu_100led_10mhz.gd

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const TICK := preload("res://domain/entity/tick/sw_robot_tick.gd")
const DELTA: float = 0.02
const FRAMES: int = 30   # 足够让 0.25s 统计窗口完全落在入环后的稳态（排除首帧检测warmup）


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _scene(nled: int):
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in nled:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	return [sys, mcu]


# 短周期链（8LED）：10MHz 设定下虚拟节拍率真达 ~10MHz，实算 ≪ 虚拟
func test_short_chain_reaches_10mhz_virtual() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(8)
	var sys = sc[0]
	sys.chain_ff_enabled = true
	var tick = TICK.new()
	tick.call("bind_entity_system", sys)
	tick.frame_budget_usec = 0
	tick.call("set_period", 1e-7)   # 10MHz
	for _i in FRAMES:
		tick.call("_physics_process", DELTA)
	assert_true(sys.call("chain_ff_in_cycle"), "8LED 短链应入环")
	var v: float = float(tick.call("get_virtual_hz"))
	var r: float = float(tick.call("get_real_hz"))
	assert_gt(v, 9.5e6, "短链虚拟节拍率应达 ~10MHz（got %.3f MHz）" % (v / 1e6))
	assert_gt(v, r * 10.0 + 1.0, "虚拟应远大于实算")
	pass_test("8LED @ 虚拟 %.2f MHz / 实算 %.4f MHz" % [v / 1e6, r / 1e6])
	tick.free()


# 长链（100LED）：周期检测无环（指数周期），快速回退不虚拟跳
func test_long_chain_no_cycle() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(100)
	var sys = sc[0]
	sys.chain_ff_enabled = true
	var ok: bool = sys.call("try_chain_fast_forward", 64)
	assert_true(ok, "检测期应实跑前进")
	assert_eq(int(sys._chain_ff.period), 0, "100LED 指数周期链 detect_cap 内不应入环")


# 长链（100LED）：仿射引擎因状态维超限快速拒绝（不做 2400 次探针提取 → 无 22s 尖峰）
func test_affine_refuses_oversize_fast() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(100)
	var sys = sc[0]
	sys.affine_ff_enabled = true
	var t0: int = Time.get_ticks_usec()
	var ok: bool = sys.call("try_affine_fast_forward", 8)
	var ms: float = (Time.get_ticks_usec() - t0) / 1000.0
	assert_false(ok, "超维长链仿射应拒绝")
	assert_true(bool(sys._affine_ff.disabled), "应置 disabled 回退")
	assert_true(str(sys._affine_ff.fail_reason).contains("max_dim"),
			"拒绝原因应是状态维超限: " + str(sys._affine_ff.fail_reason))
	assert_lt(ms, 3000.0, "超维拒绝必须快（不做全维探针提取），got %.1f ms" % ms)
