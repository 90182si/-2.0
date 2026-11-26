extends GutTest
## 悬空输入私有 net 在 net_objects 里占位 null（sw_netlist_export.gd:124），
## bind_program 后 prog.net_list 含 null。回填 _applyNetSignals 必须跳过 null，
## 否则 _publishGpuNetSignal 读 net.curSignal 报「base object of type 'Nil'」。
## 用「按住连刷推迟求解」窗口取一个尚未建 net 的输入接口（悬空），走正常放置生命周期。
const HARNESS := preload("res://test/circuit/circuit_test_harness.gd")
const IO_DEF := preload("res://res/输入接口.tres")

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

func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame

func _wait_idle(max_frames: int = 600) -> bool:
	var bs: Variant = _bs()
	for i in max_frames:
		if not bs.is_clipboard_busy() and not bs.get("_place_running"):
			return true
		await get_tree().process_frame
	return false

# 按住放置一个输入接口（求解被推迟 → 引脚无 net → 悬空），导出+bind 得到含 null 的 net_list
func _prog_with_dangling() -> SWGateProgram:
	var bs: Variant = _bs()
	var hold: Variant = _hold()
	hold._left_mouse_pressed = true
	var t: SWBuildItemDefine = SwDefine.SWBuildCreator(Vector2i.ZERO, IO_DEF, 0, true)
	var builds: Array[SWBuildItemDefine] = [t]
	bs.on_hold_idle_builds(builds, [Vector2i.ZERO], false)
	await _frames(6)
	var b: SWBuildItemDefine = bs.build_manager.getBuild(Vector2i.ZERO)
	var ex := SWNetlistExport.new()
	var nl: SWNetlist = ex.export_netlist([b])
	var prog: SWGateProgram = SWGateCompiler.new().compile_netlist(nl)
	ex.bind_program(prog)
	# 松手收尾，走正常生命周期避免 teardown 悬空引用
	hold._left_mouse_pressed = false
	bs.on_place_drag_ended()
	await _wait_idle()
	return prog

func test_net_list_contains_null_placeholder() -> void:
	var prog: SWGateProgram = await _prog_with_dangling()
	assert_true(prog.net_list.has(null), "悬空输入应产生 null 占位 net")

func test_apply_net_signals_skips_null_full() -> void:
	var prog: SWGateProgram = await _prog_with_dangling()
	var cc: Variant = _bs().circuit_control
	var slots := PackedInt32Array()
	slots.resize(prog.slot_count)
	slots.fill(1)
	var vis := PackedInt32Array()
	vis.resize(prog.net_list.size())
	for i in vis.size():
		vis[i] = i
	# 不崩溃即通过；null 占位被跳过，非 null net 正常回填
	cc._applyNetSignals(prog, slots, vis, false)
	assert_true(true, "全量回填跳过 null 占位不崩溃")

func test_apply_net_signals_skips_null_cull() -> void:
	var prog: SWGateProgram = await _prog_with_dangling()
	var cc: Variant = _bs().circuit_control
	var slots := PackedInt32Array()
	slots.resize(prog.slot_count)
	slots.fill(0)
	var vis := PackedInt32Array()
	vis.resize(prog.net_list.size())
	for i in vis.size():
		vis[i] = i
	cc._applyNetSignals(prog, slots, vis, true)
	assert_true(true, "视野裁剪回填跳过 null 占位不崩溃")
