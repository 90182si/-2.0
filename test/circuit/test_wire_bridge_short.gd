extends GutTest
# 电线桥梁的两种拓扑：
#   1. 同一条线绕过桥、又从另一轴接回桥（桥被短接）→ 两侧必须同一个 net，
#      否则第二次归组会把一侧的电线「偷」走，出现「线连着但灯泡不亮」。
#   2. 十字不相交：横竖两组各自独立，绝不能并成一个 net。
#
# 复现路径（用户截图）：开关 → 电线（向上绕一圈再下来）→ 桥的上口/左口 → 桥右口 → 电线 → 灯泡。
# 旧实现里桥的两轴各建一个 net，左半边有驱动、右半边悬空，灯泡灭。

const HARNESS := preload("res://test/circuit/circuit_test_harness.gd")
const SWITCH_DEF := preload("res://res/开关.tres")
const WIRE_DEF := preload("res://res/电线A.tres")
const BRIDGE_DEF := preload("res://res/电线桥梁.tres")
const LED_DEF := preload("res://res/灯泡.tres")

var harness: CircuitTestHarness

func before_each() -> void:
	harness = HARNESS.new()
	add_child(harness)
	await harness.boot_game()

func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null

func _bs() -> Variant:
	return harness.layer_manager.buildSystem

func _w(cell: Vector2i) -> Vector2i:
	return cell * SWDefine.GRID_SIZE

# 走真实放置队列放一台（rot：0 上 / 1 右 / 2 下 / 3 左）
func _place(def: SWBuildDefine, cell: Vector2i, rot: int = 0) -> void:
	var bs: Variant = _bs()
	var builds: Array[SWBuildItemDefine] = [SWDefine.SWBuildCreator(Vector2i.ZERO, def, rot, true)]
	bs.on_hold_idle_builds(builds, [_w(cell)])
	var guard: int = 0
	while (bs.get("_place_running") or not bs.get("_place_jobs").is_empty()) and guard < 600:
		await get_tree().process_frame
		guard += 1
	await get_tree().process_frame

func _net_of(cell: Vector2i, dir: int):
	var b: SWBuildItemDefine = harness.get_build(_w(cell))
	assert_not_null(b, "位置上没有建筑: %s" % str(cell))
	if b == null:
		return null
	return b.getCircuitCompoent().pinNetMap.get(dir, null)

func _led_on(cell: Vector2i) -> bool:
	var b: SWBuildItemDefine = harness.get_build(_w(cell))
	assert_not_null(b, "位置上没有灯泡: %s" % str(cell))
	if b == null:
		return false
	return (b as SWBuildLed).currentSignal() == SWDefine.CircuitSignal.HIGH

# ===== 1. 桥被同一根线短接：两侧必须同一个 net，灯泡要亮 =====
func test_bridge_shorted_by_loop_keeps_one_net() -> void:
	# 桥在 (0,0)；开关在 (-3,-1)，线从上方绕到桥的上口，再从左侧接回桥
	await _place(SWITCH_DEF, Vector2i(-3, -1), 1)
	await _place(WIRE_DEF, Vector2i(-2, -1))
	await _place(WIRE_DEF, Vector2i(-1, -1))
	await _place(WIRE_DEF, Vector2i(0, -1))
	await _place(WIRE_DEF, Vector2i(-2, 0))
	await _place(WIRE_DEF, Vector2i(-1, 0))
	await _place(BRIDGE_DEF, Vector2i(0, 0))
	await _place(WIRE_DEF, Vector2i(1, 0))
	await _place(WIRE_DEF, Vector2i(2, 0))
	await _place(LED_DEF, Vector2i(3, 0))

	# 桥左右两口的 net 必须是同一个对象
	var net_left = _net_of(Vector2i(-1, 0), SWDefine.SW_Dir.RIGHT)
	var net_right = _net_of(Vector2i(1, 0), SWDefine.SW_Dir.LEFT)
	assert_not_null(net_left, "左侧电线没有 net")
	assert_not_null(net_right, "右侧电线没有 net")
	assert_eq(net_left, net_right, "同一条线绕过桥接回另一轴时，桥两侧必须并成同一个 net")

	assert_true(harness.set_switch(_w(Vector2i(-3, -1)), true), "开关点不上")
	assert_true(_led_on(Vector2i(3, 0)), "开关打开后灯泡应亮")

# ===== 2. 正常十字不相交：横竖两组各自独立，不能互相并网 =====
func test_bridge_cross_keeps_axes_separate() -> void:
	# 横：开关(-2,0) → 线(-1,0) → 桥(0,0) → 线(1,0) → 灯(2,0)
	await _place(SWITCH_DEF, Vector2i(-2, 0), 1)
	await _place(WIRE_DEF, Vector2i(-1, 0))
	await _place(WIRE_DEF, Vector2i(1, 0))
	# 竖：开关(0,-2) → 线(0,-1) → 桥(0,0) → 线(0,1) → 灯(0,2)
	await _place(SWITCH_DEF, Vector2i(0, -2), 2)
	await _place(WIRE_DEF, Vector2i(0, -1))
	await _place(WIRE_DEF, Vector2i(0, 1))
	await _place(BRIDGE_DEF, Vector2i(0, 0))
	await _place(LED_DEF, Vector2i(2, 0))
	await _place(LED_DEF, Vector2i(0, 2))

	var net_h = _net_of(Vector2i(-1, 0), SWDefine.SW_Dir.RIGHT)
	var net_v = _net_of(Vector2i(0, -1), SWDefine.SW_Dir.DOWN)
	assert_not_null(net_h, "横向电线没有 net")
	assert_not_null(net_v, "纵向电线没有 net")
	assert_ne(net_h, net_v, "十字不相交时横竖两条线不能并成一个 net")

	# 只打开横向开关：横向灯亮、纵向灯灭
	assert_true(harness.set_switch(_w(Vector2i(-2, 0)), true), "横向开关点不上")
	assert_true(_led_on(Vector2i(2, 0)), "横向开关打开后横向灯泡应亮")
	assert_false(_led_on(Vector2i(0, 2)), "横向开关不该点亮纵向灯泡")

	# 再打开纵向开关：两个都亮
	assert_true(harness.set_switch(_w(Vector2i(0, -2)), true), "纵向开关点不上")
	assert_true(_led_on(Vector2i(0, 2)), "纵向开关打开后纵向灯泡应亮")
	assert_true(_led_on(Vector2i(2, 0)), "纵向开关不该影响横向灯泡")
