extends GutTest
# 电线悬浮提示「信号」行回归契约：
#   仿真只把电平写进 net.curSignal（CPU/GPU 两内核同口径），电线组件的 setValue 无人调用，
#   signal_state 恒为 NONE —— 旧版直接读它，悬浮电线永远显示「输入无信号」。
#   现在电线类读 net.curSignal（与连线颜色同口径），桥梁竖/横摊开，未连网/无驱动写明原因；
#   非电线元件仍走 signal_state 老口径。
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix test_wire_tooltip_signal -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const MONITOR_SCENE := preload("res://performance/sw_performance_monitor.tscn")

func _boot_with_wires() -> Array:
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("计数器2")
	assert_false(data.is_empty(), "计数器2 存档要能加载")
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var guard := 0
	while guard < 300 and sys._place_running:
		guard += 1
		await get_tree().process_frame
	var mon = MONITOR_SCENE.instantiate()
	harness.scene.add_child(mon)
	await get_tree().process_frame
	return [harness, sys, mon]

func _wires(harness) -> Array:
	var out: Array = []
	for b in harness.build_layer.sw_build_manager.buildStoreManager.values():
		if b != null and b.buildDefine != null \
				and b.buildDefine.circuit_component_type == SwDefine.CircuitComponentType.WIRE:
			out.append(b)
	return out

# 1) 电线 net 高/低时提示跟随 net.curSignal，不再出现「输入无信号」
func test_wire_tooltip_follows_net_level() -> void:
	var r = await _boot_with_wires()
	var mon = r[2]
	var wires := _wires(r[0])
	assert_false(wires.is_empty(), "存档里要有电线")
	var seen_high := false
	var seen_low := false
	for i in 40:
		await get_tree().process_frame
		for w in wires:
			var comp := w.getCircuitCompoent() as SWBuildCompoentCircuitWire
			if comp == null or comp.net == null:
				continue
			var text: String = mon._format_build_info(w)
			assert_false(text.contains("输入无信号"), "电线提示不该再走恒 NONE 的 signal_state")
			if comp.net.curSignal == SwDefine.CircuitSignal.HIGH:
				seen_high = true
				assert_true(text.contains("信号: 高电平"), "高电平电线应显示高电平，实际: %s" % text)
			elif comp.net.curSignal == SwDefine.CircuitSignal.LOW:
				seen_low = true
				assert_true(text.contains("信号: 低电平"), "低电平电线应显示低电平，实际: %s" % text)
		if seen_high and seen_low:
			break
	assert_true(seen_high, "观察窗口内应有电线 net 处于高电平")
	assert_true(seen_low, "观察窗口内应有电线 net 处于低电平")

# 2) 未连网 / 无驱动 net 写明原因，不再与「输入无信号」混为一谈
func test_unconnected_wire_text() -> void:
	var r = await _boot_with_wires()
	var mon = r[2]
	assert_eq(mon._net_signal_text(null), "无信号（未连网）")
	var bare := SWNet.new()
	assert_eq(mon._net_signal_text(bare), "无信号（无驱动）")

# 3) 非电线元件保持老口径（signal_state），不受本次修复影响
func test_non_wire_keeps_signal_state_text() -> void:
	var r = await _boot_with_wires()
	var mon = r[2]
	var led: SWBuildItemDefine = null
	for b in r[0].build_layer.sw_build_manager.buildStoreManager.values():
		if b != null and b.buildDefine != null \
				and b.buildDefine.circuit_component_type == SwDefine.CircuitComponentType.LED:
			led = b
			break
	if led == null:
		return  # 存档没灯泡就跳过这条
	led.signal_state = SwDefine.CircuitSignal.HIGH
	assert_true(mon._format_build_info(led).contains("信号: 输入高电平"),
			"非电线元件仍读 signal_state")
