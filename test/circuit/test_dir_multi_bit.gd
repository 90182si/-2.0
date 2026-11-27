extends GutTest
# 方向接口多比特端到端：MCU output_east_0/1 -> 正东一格 LED input_west_0/1。
# 用户现场：output_east_1 有高电平但 LED input_west_1 恒低（bit0 正常、bit1 丢）。
# 这里用真电路（clk->out0、clk->非门->out1）逐拍对拍两位，框住「只传 bit0」的回归。

const SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
const GRID: Vector2i = SwDefine.GRID_SIZE
const CIR_MANAGER := preload("res://domain/circuit/sw_cir_manager.gd")
const SESSION := preload("res://data/session/sw_session.gd")
var STATE_PATH: String = SWTestEnv.save_path("_robot_scene")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const NOT_DEF: SWBuildDefine = preload("res://res/非门.tres")
const LED_DEF: SWBuildDefine = preload("res://res/灯泡.tres")
const FILE_SRC := "_dir_multi_bit_src"
const FILE_DST := "_dir_multi_bit_dst"

var scene: Node = null
var lm: SWLayerManager = null
var sys = null


func before_each() -> void:
	_clear_state_file()
	SESSION.reset()
	var packed: PackedScene = load(SCENE_PATH)
	assert_not_null(packed, "机器人场景加载失败")
	if packed == null:
		return
	scene = packed.instantiate()
	add_child_autofree(scene)
	await wait_frames(3)
	lm = scene.get_node("SWLayerManager") as SWLayerManager
	sys = lm.get_layer_system("SWEntityLayer")
	var scene_tick: Node = scene.get_node_or_null("SWRobotTick")
	if scene_tick != null:
		scene_tick.call("pause")
	sys.beat_period_sec = 0.0


func after_each() -> void:
	if sys != null and sys.has_method("clear_entities"):
		sys.clear_entities()
	CIR_MANAGER.delete_file(FILE_SRC)
	CIR_MANAGER.delete_file(FILE_DST)
	SESSION.reset()
	_clear_state_file()
	sys = null
	lm = null
	scene = null


func _clear_state_file() -> void:
	if FileAccess.file_exists(STATE_PATH):
		DirAccess.remove_absolute(STATE_PATH)


func _export_circuit(name: String, specs: Array) -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var b := SwDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], rot)
		if s.size() > 2:
			b.set("io_name", str(s[2]))
		if not mgr.addBuild(b):
			ctrl.free()
			return false
		all.append(b)
	ctrl.updateBuildCircuit(all)
	var ok: bool = CIR_MANAGER.export_all(name, mgr.getAllBuilds()) != ""
	ctrl.free()
	return ok


func test_two_bit_dir_link_both_propagate() -> void:
	# 发送方：clk->output_east_0；clk->非门->output_east_1（两位反相，逐拍都翻）
	assert_true(_export_circuit(FILE_SRC, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "output_east_0", 2],
		[Vector2i(2, 6), WIRE_DEF],
		[Vector2i(3, 6), NOT_DEF, "", 1],
		[Vector2i(4, 6), WIRE_DEF],
		[Vector2i(5, 6), OUT_DEF, "output_east_1", 3],
	]), "双输出发送电路没造出来")
	# 接收方：两个西向输入口（只读电平，不需要内部负载）
	assert_true(_export_circuit(FILE_DST, [
		[Vector2i(0, 0), IN_DEF, "input_west_0", 1],
		[Vector2i(0, 2), IN_DEF, "input_west_1", 1],
	]), "双输入接收电路没造出来")
	var mcu = sys.spawn_mcu(Vector2i(60, 60) * GRID)
	assert_not_null(mcu, "MCU 没放上")
	assert_true(sys.bind_circuit(mcu, FILE_SRC), "MCU 绑不上")
	var led = sys.spawn_led(Vector2i(61, 60) * GRID)
	assert_not_null(led, "LED 没放上")
	assert_true(sys.bind_circuit(led, FILE_DST), "LED 绑不上")
	assert_true(mcu.has_dir_io, "MCU 应有方向口")
	assert_true(led.has_dir_io, "LED 应有方向口")

	var seen0: Array = []
	var seen1: Array = []
	var mism: int = 0
	for i in 12:
		sys.step_beat_high()
		var o0: int = int(mcu.bundle.output_level("output_east_0"))
		var o1: int = int(mcu.bundle.output_level("output_east_1"))
		var i0: int = int(led.bundle.input_level("input_west_0"))
		var i1: int = int(led.bundle.input_level("input_west_1"))
		seen0.append(i0)
		seen1.append(i1)
		print("[multibit] high", i, " o0=", o0, " o1=", o1, " i0=", i0, " i1=", i1)
		if i0 != o0 or i1 != o1:
			mism += 1
		sys.step_beat_low()
		o0 = int(mcu.bundle.output_level("output_east_0"))
		o1 = int(mcu.bundle.output_level("output_east_1"))
		i0 = int(led.bundle.input_level("input_west_0"))
		i1 = int(led.bundle.input_level("input_west_1"))
		seen0.append(i0)
		seen1.append(i1)
		if i0 != o0 or i1 != o1:
			mism += 1
	print("[multibit] o1=", mcu.bundle.output_level("output_east_1"),
		" i1=", led.bundle.input_level("input_west_1"),
		" seen1=", seen1, " mism=", mism)
	assert_eq(mism, 0, "两位方向信号都应逐拍对拍一致（bit1 丢即回归）")
	assert_true(seen1.has(1) and seen1.has(0), "input_west_1 应出现高低两种电平: " + str(seen1))
	assert_true(seen0.has(1) and seen0.has(0), "input_west_0 应出现高低两种电平: " + str(seen0))
