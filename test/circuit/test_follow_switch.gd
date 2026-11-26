extends GutTest
# 「电线/非门跟随电平」开关回归：
#   关掉 → 连线颜色与非门贴图冻结（压测档），LED/寄存器照常；
#   重新打开 → 冻结期间攒下的显示差必须补画出来，且之后与「一直开着」的世界逐拍一致。
# 旧 bug：重新打开只 clear_cpu_backends()，display_synced 仍 true、net_prev_bit/gate_prev_level
# 停在关前旧值 → 增量比较判「没变」，纹理永远冻在关前那一帧。
#   godot --headless --path <proj> res://test/run_single.tscn -- res://test/circuit/test_follow_switch.gd

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const SAVE_NAME := "16x计数器"

var harness = null

func before_each() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)

func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null

func _boot() -> bool:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save(SAVE_NAME)
	if data.is_empty():
		push_error("存档加载失败: " + SAVE_NAME)
		return false
	SwAtlas.set_lod(0)
	assert_gt(harness.force_load_all_chunks(), 0, "没有任何区块被构建出来")
	return true

# 全量采样：从编译 prog 的 net_list 取所有 net（避免「挑前 40 根恰好都是静态线」的采样偏差），
# 非门取全部 NOT_GATE。快照统一归一成 0/1 位串（curSignal 枚举 LOW=1/HIGH=2，纹理是 0.0/1.0，
# 直接 str(int(...)) 会把两者错配成「永远不一致」）。
func _sample(sys: SWBuildLayerSystem) -> Dictionary:
	var cc = sys.circuit_control
	var nets: Array = []
	for cir in cc._compiled_progs:
		var prog = cc._compiled_progs[cir]
		for n in prog.net_list:
			if n != null:
				nets.append(n)
	var gates: Array = []
	for b in sys.build_manager.getAllBuilds():
		if b != null and b.buildDefine != null \
				and b.buildDefine.circuit_component_type == SwDefine.CircuitComponentType.NOT_GATE:
			gates.append(b)
	var tex = SWSignalTexture.instance
	var sc := ""
	var st := ""
	for n in nets:
		sc += "1" if n.curSignal == SwDefine.CircuitSignal.HIGH else "0"
		st += "1" if tex.image.get_pixel(n.netId % SWSignalTexture.TEX_COLS, n.netId / SWSignalTexture.TEX_COLS).r > 0.5 else "0"
	var sg := ""
	for g in gates:
		sg += "1" if g.signal_state == SwDefine.CircuitSignal.HIGH else "0"
	return {"cur": sc, "tex": st, "gates": sg, "nets": nets.size(), "gates_n": gates.size()}

func _tick(sys: SWBuildLayerSystem, clocks: Array[SWBuildItemDefine]) -> void:
	for clk in clocks:
		clk.onPressed(true)
	sys.refresh_signal_chunks(sys.circuit_control.buildSignalsChanged(clocks))
	harness.flush_draw_queue()

func _diff_count(a: String, b: String) -> int:
	var n: int = mini(a.length(), b.length())
	var c := 0
	for i in n:
		if a[i] != b[i]:
			c += 1
	return c

# 关掉跟随：连线颜色与非门贴图应冻结（与关前快照一致）
func test_off_freezes_wire_and_gate_display() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	assert_gt(clocks.size(), 0, "存档里没有时钟")
	_tick(sys, clocks)  # 预热一拍，建立基线
	var base: Dictionary = _sample(sys)
	assert_gt(base["nets"], 0, "采样不到任何 net")
	cc.set_backfill_enabled(false)
	assert_false(cc.backfill_net_signal, "关闭后 backfill_net_signal 应为 false")
	assert_false(cc.backfill_gate_display, "关闭后 backfill_gate_display 应为 false")
	assert_true(cc.use_simplified_eval, "关闭跟随时求值应走简化版")
	var last: Dictionary = base
	for i in 12:
		_tick(sys, clocks)
		last = _sample(sys)
	assert_eq(last["tex"], base["tex"], "关掉跟随后信号纹理电平应冻结")
	assert_eq(last["gates"], base["gates"], "关掉跟随后非门 signal_state 应冻结")

# 重新打开：冻结期间的显示差必须补画出来（纹理/非门不再停在关前那一帧）
func test_on_restores_display_after_freeze() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	assert_gt(clocks.size(), 0, "存档里没有时钟")
	_tick(sys, clocks)
	cc.set_backfill_enabled(false)
	var off: Dictionary = {}
	for i in 12:
		_tick(sys, clocks)
		off = _sample(sys)
	# 再打开
	cc.set_backfill_enabled(true)
	assert_true(cc.backfill_net_signal, "打开后 backfill_net_signal 应为 true")
	assert_true(cc.backfill_gate_display, "打开后 backfill_gate_display 应为 true")
	assert_false(cc.use_simplified_eval, "打开跟随时求值应恢复未简化版")
	var on: Dictionary = off
	for i in 12:
		_tick(sys, clocks)
		on = _sample(sys)
	assert_ne(on["tex"], off["tex"], "重新打开后信号纹理应恢复跟随（不再冻结）")
	assert_ne(on["gates"], off["gates"], "重新打开后非门显示应恢复跟随（不再冻结）")
	# 补画完成后，纹理必须与当前电平一致（不能留着冻结期的旧色）
	assert_eq(_diff_count(on["cur"], on["tex"]), 0, "重新打开后纹理应与 net.curSignal 完全一致")

# 重新打开后与「一直开着」的世界逐拍一致：同一存档、同样拍数，显示快照应相同
func test_on_matches_always_on_world() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	assert_gt(clocks.size(), 0, "存档里没有时钟")
	# 世界 A：一直开着，跑 24 拍
	_tick(sys, clocks)
	for i in 24:
		_tick(sys, clocks)
	var always_on: Dictionary = _sample(sys)
	assert_eq(_diff_count(always_on["cur"], always_on["tex"]), 0, "常开世界纹理应与电平一致")
	# 世界 B：重新加载同一存档，先关 12 拍再开 12 拍（总拍数相同）
	var data: Dictionary = await harness.load_save(SAVE_NAME)
	assert_false(data.is_empty(), "重载存档失败")
	SwAtlas.set_lod(0)
	harness.force_load_all_chunks()
	sys = harness.build_layer.layer_system
	cc = sys.circuit_control
	clocks = sys.clockBuildArr.keys()
	_tick(sys, clocks)
	cc.set_backfill_enabled(false)
	for i in 12:
		_tick(sys, clocks)
	cc.set_backfill_enabled(true)
	for i in 12:
		_tick(sys, clocks)
	var toggled: Dictionary = _sample(sys)
	assert_eq(toggled["tex"], always_on["tex"], "关→开后的信号纹理应与一直开着的世界一致")
	assert_eq(toggled["gates"], always_on["gates"], "关→开后的非门显示应与一直开着的世界一致")

# 面板开关走统一入口：toggled 后旗标/简化求值/显示缓存都对齐
func test_panel_toggle_uses_unified_entry() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var perf = harness.scene.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(perf, "场景里应有性能面板")
	var fc = perf.get("_follow_check")
	assert_not_null(fc, "面板应有跟随电平开关")
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	_tick(sys, clocks)
	var base: Dictionary = _sample(sys)
	# 通过面板关掉
	fc.button_pressed = false
	await get_tree().process_frame
	assert_false(cc.backfill_net_signal, "面板关闭后 backfill_net_signal 应为 false")
	assert_true(cc.use_simplified_eval, "面板关闭后应走简化求值")
	for i in 12:
		_tick(sys, clocks)
	var off: Dictionary = _sample(sys)
	assert_eq(off["tex"], base["tex"], "面板关闭后纹理应冻结")
	# 通过面板打开
	fc.button_pressed = true
	await get_tree().process_frame
	assert_true(cc.backfill_net_signal, "面板打开后 backfill_net_signal 应为 true")
	assert_false(cc.use_simplified_eval, "面板打开后应恢复未简化求值")
	var on: Dictionary = off
	for i in 12:
		_tick(sys, clocks)
		on = _sample(sys)
	assert_ne(on["tex"], off["tex"], "面板打开后纹理应恢复跟随")
	assert_eq(_diff_count(on["cur"], on["tex"]), 0, "面板打开后纹理应与电平一致")

# 分屏/整拍路径回归（旧 bug）：tick 每拍都会调 _refresh_io_displays()，输出接口
# refresh_display_level→readLevel→netBit。跟随关掉时如果 netBit 还去 resolveNetSignal，
# 就会掉回旧组件链重求值并标脏 _dirtyNets，纹理照样跟着变——开关形同虚设。
# 这里走与真实 tick 同口径的一拍（含 _refresh_io_displays）。
func _tick_full(sys: SWBuildLayerSystem, clocks: Array[SWBuildItemDefine]) -> void:
	for clk in clocks:
		clk.onPressed(true)
	sys.refresh_signal_chunks(sys.circuit_control.buildSignalsChanged(clocks))
	sys._refresh_io_displays()
	harness.flush_draw_queue()

# 关掉跟随后，即使每拍都刷接口显示，电线纹理也必须冻住（分屏那条路）
func test_off_freezes_even_with_io_display_refresh() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	assert_gt(clocks.size(), 0, "存档里没有时钟")
	_tick_full(sys, clocks)
	var base: Dictionary = _sample(sys)
	cc.set_backfill_enabled(false)
	var last: Dictionary = base
	for i in 12:
		_tick_full(sys, clocks)
		last = _sample(sys)
	assert_eq(last["tex"], base["tex"],
			"跟随关掉时输出接口刷显示不该再把电线纹理带起来（分屏旧 bug）")
	assert_eq(last["gates"], base["gates"], "跟随关掉时非门显示也应冻住")

# 冻结期不触发求值：net.sigEpoch 不该被 resolveNetSignal 推进，_dirtyNets 也不该被填
func test_off_does_not_resolve_nets() -> void:
	if not await _boot():
		return
	var sys: SWBuildLayerSystem = harness.build_layer.layer_system
	var cc = sys.circuit_control
	var clocks: Array[SWBuildItemDefine] = sys.clockBuildArr.keys()
	_tick_full(sys, clocks)
	cc.set_backfill_enabled(false)
	cc.takeDirtyNets()
	for i in 6:
		_tick_full(sys, clocks)
	var dirty: Dictionary = cc.takeDirtyNets()
	assert_eq(dirty.size(), 0,
			"冻结期 netBit/signalNow 不该触发 resolveNetSignal 并在 _dirtyNets 里留痕")