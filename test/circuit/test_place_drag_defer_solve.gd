extends GutTest
## 连续放置（按住左键连刷）期间只建建筑、不求解电路；松手后才统一求解。
## 复现/回归「边刷边求解卡顿」：held 期间 _place_evaluated 必须保持 0，
## 松手（on_place_drag_ended）后才推进求值并清空 _pendingPlacedBuilds。

const HARNESS := preload("res://test/circuit/circuit_test_harness.gd")
const NOT_DEF := preload("res://res/非门.tres")
const WIRE_DEF := preload("res://res/电线A.tres")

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


func _hold() -> Variant:
	return harness.layer_manager.holdSystem


func _tmpl(def: Resource) -> Array[SWBuildItemDefine]:
	var t: SWBuildItemDefine = SwDefine.SWBuildCreator(Vector2i.ZERO, def, 0, true)
	return [t]


func _row(def: Resource, y: int, x0: int, x1: int) -> Array:
	var poss: Array = []
	for x in range(x0, x1 + 1):
		poss.append(Vector2i(x, y) * SwDefine.GRID_SIZE)
	return poss


func _wait_idle(max_frames: int = 600) -> bool:
	var bs: Variant = _bs()
	for i in max_frames:
		if not bs.is_clipboard_busy() and not bs.get("_place_running"):
			return true
		await get_tree().process_frame
	return false


func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


# 按住连刷：建出来了但求解被推迟；松手后才求解
func test_brush_held_defers_solve_until_release() -> void:
	var bs: Variant = _bs()
	var hold: Variant = _hold()
	hold._left_mouse_pressed = true
	bs.on_hold_idle_builds(_tmpl(NOT_DEF), _row(NOT_DEF, 0, 0, 15), false)
	# 孤立门不产生 net，配一行电线让「求解已跑」有可观测的 net 登记
	bs.on_hold_idle_builds(_tmpl(WIRE_DEF), _row(WIRE_DEF, 1, 0, 15), false)
	await _frames(12)
	# 建筑已入图（放置分片在跑），但电路组件还没建（求解被推迟）
	var b0: SWBuildItemDefine = bs.build_manager.getBuild(Vector2i(0, 0) * SwDefine.GRID_SIZE)
	assert_ne(b0, null, "held 期间建筑应已入图")
	assert_eq(bs.circuit_control.get("_netById").size(), 0, "held 期间不应求解（未建 net）")
	assert_false(bs.get("_pendingPlacedBuilds").is_empty(), "held 期间待求解批次应积压")
	# 松手
	hold._left_mouse_pressed = false
	bs.on_place_drag_ended()
	assert_true(await _wait_idle(), "松手后求解应在帧上限内收尾")
	assert_gt(bs.circuit_control.get("_netById").size(), 0, "松手后应完成求解（net 已建）")
	assert_true(bs.get("_pendingPlacedBuilds").is_empty(), "松手求解后待求解批次应清空")


# 按住期间多次落笔（连刷多个 tick）：全部积压，松手一次求解全部
func test_brush_multiple_ticks_accumulate_then_solve_once() -> void:
	var bs: Variant = _bs()
	var hold: Variant = _hold()
	hold._left_mouse_pressed = true
	bs.on_hold_idle_builds(_tmpl(WIRE_DEF), _row(WIRE_DEF, 0, 0, 9), false)
	await _frames(6)
	bs.on_hold_idle_builds(_tmpl(WIRE_DEF), _row(WIRE_DEF, 1, 0, 9), false)
	await _frames(12)
	assert_eq(bs.get("_pendingPlacedBuilds").size(), 20, "两笔共 20 台应全部积压待求解")
	hold._left_mouse_pressed = false
	bs.on_place_drag_ended()
	assert_true(await _wait_idle(), "松手后应统一求解收尾")
	assert_true(bs.get("_pendingPlacedBuilds").is_empty(), "松手后 20 台全部求解清空")
	assert_gt(bs.build_manager.getBuild(Vector2i(5, 1) * SwDefine.GRID_SIZE).getCircuitCompoent().pinNetMap.size(), 0,
		"松手后两笔电线应被求解建 net")


# 非连续放置（多模板一次落笔 / 直接调用，鼠标未按住）：保持立即求解的旧行为
func test_not_held_solves_immediately() -> void:
	var bs: Variant = _bs()
	_hold()._left_mouse_pressed = false
	bs.on_hold_idle_builds(_tmpl(NOT_DEF), _row(NOT_DEF, 2, 0, 7), false)
	bs.on_hold_idle_builds(_tmpl(WIRE_DEF), _row(WIRE_DEF, 3, 0, 7), false)
	assert_true(await _wait_idle(), "未按住应立即求解收尾")
	assert_true(bs.get("_pendingPlacedBuilds").is_empty(), "求解后批次清空")
	assert_gt(bs.circuit_control.get("_netById").size(), 0, "未按住应立即求解（net 已建）")
