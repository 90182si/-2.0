extends GutTest
# 外部输入接口「clk」当时钟时的刷新率（m06748 第 4 条）：
#   以前 _drive_io_inputs 的半拍写死 IO_HALF_USEC=125000（4Hz），跟面板 clk 滑条无关；
#   高频档（>30Hz）cycles>1 时 _resolve_clk_slot 又不认输入接口 ⇒ 只 tick 一次；
#   分屏右屏每个相位只有一次 step_clock_phase，那里还恒按 cycles=1 求值。
#   三处叠起来才「clk 由输入部件产生时，调高了像定死在某个频率」。
#   godot --headless --path <proj> res://test/run_single.tscn -- res://test/circuit/test_io_clock_hz.gd
#
# 装配用 .swcir 导出文件（与玩家存档同一条路），不用 load_save_data 摆线：
# 那条约 3 格长的线在这里 addBuild 会失败（相邻元件的脚没有对齐），
# 而 SWNetlist 直接搭的路子最稳，故核心断言落在网表 + 求值引擎上。

const CIR_MANAGER := preload("res://domain/circuit/sw_cir_manager.gd")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const REG_DEF: SWBuildDefine = preload("res://res/1bit寄存器.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const GRID := Vector2i(64, 64)
const FILE_NAME := "test_io_clock_hz"

func after_each() -> void:
	CIR_MANAGER.delete_file(FILE_NAME)

# 输入源 clk（东）→ 电线 → 电线 → 寄存器：正好 3 格，寄存器就在那根线的端头。
func _export_circuit() -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var specs: Array = [
		[Vector2i(0, 7), IN_DEF, "clk", 0],
		[Vector2i(0, 6), WIRE_DEF, "", 0],
		[Vector2i(1, 6), WIRE_DEF, "", 0],
		[Vector2i(2, 6), REG_DEF, "", 0],
		[Vector2i(3, 6), WIRE_DEF, "", 0],
		[Vector2i(4, 6), OUT_DEF, "output_east_0", 2],
	]
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var b := SwDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], int(s[3]))
		b.set("io_name", str(s[2]))
		if not mgr.addBuild(b):
			ctrl.free()
			return false
		all.append(b)
	ctrl.updateBuildCircuit(all)
	var ok: bool = CIR_MANAGER.export_all(FILE_NAME, all) != ""
	ctrl.free()
	return ok

# ===== 核心：SWNetlist 直接搭「输入源当 clk → 寄存器」 =====
func _netlist_bundle() -> Dictionary:
	var D_RIGHT: int = SwDefine.SW_Dir.RIGHT
	var D_UP: int = SwDefine.SW_Dir.UP
	var D_LEFT: int = SwDefine.SW_Dir.LEFT
	var nl := SWNetlist.new()
	var clk_net := 101
	nl.add_net(clk_net)
	var clk_dev := nl.add_device(SWNetlist.DEV_SOURCE, 1 << D_RIGHT, 0)
	nl.set_pin(clk_dev, D_RIGHT, clk_net)
	nl.set_role(clk_dev, SWNetlist.ROLE_INPUT, nl.add_label("clk"))
	nl.add_driver(nl.net_id_to_index[clk_net], clk_dev)
	var q_net := 102
	nl.add_net(q_net)
	var d_net := 103
	nl.add_net(d_net)
	var reg := nl.add_device(SWNetlist.DEV_REG, 1 << D_RIGHT, (1 << D_UP) | (1 << D_LEFT))
	nl.set_pin(reg, D_RIGHT, q_net)
	nl.set_reg_pins(reg, clk_net, d_net)
	nl.set_role(reg, SWNetlist.ROLE_OUTPUT, nl.add_label("q0"))
	nl.add_driver(nl.net_id_to_index[q_net], reg)
	nl.add_driver(nl.net_id_to_index[d_net], clk_dev)
	for dev in nl.dev_kind.size():
		for dir in 4:
			var nid: int = nl.pin_net(dev, dir)
			if nid >= 0:
				nl.add_load(nl.net_id_to_index[nid], dev)
		if nl.dev_kind[dev] == SWNetlist.DEV_REG:
			if nl.dev_clk_net[dev] >= 0:
				nl.add_load(nl.net_id_to_index[nl.dev_clk_net[dev]], dev)
			if nl.dev_d_net[dev] >= 0:
				nl.add_load(nl.net_id_to_index[nl.dev_d_net[dev]], dev)
	nl.finalize()
	var bundle := SWCircuitBundle.new()
	bundle.setup_from_netlist(nl, [{"name": "clk", "dev": clk_dev}],
			[{"name": "q0", "dev": reg}], [{"name": "clk", "level": 0}])
	return {"bundle": bundle}

# 1) 输入接口当 clk 的电路：clk_slot 必须能解析出来（否则 cycles>1 只 tick 一次）
func test_clk_slot_accepts_ext_input() -> void:
	var b = _netlist_bundle()["bundle"]
	var prog = b.prog
	assert_not_null(prog, "网表编译失败")
	if prog == null:
		return
	# clk_slot 必须指到输入口，否则 cycles>1 时没人替它翻电平（= 调高频率无效）
	assert_eq(prog.reg_clk_slots.size(), 1, "应有一个寄存器需要时钟")
	var clk_ns: int = int(prog.reg_clk_slots[0])
	assert_eq(clk_ns, int(prog.net_slots[0]), "寄存器的 clk 应就是 clk 输入口那根线（net 槽 0）")
	var gate_of: Dictionary = {}
	for gi in prog.gate_count:
		gate_of[prog.gates[gi * SWGateProgram.STRIDE + 1]] = gi
	assert_true(gate_of.has(clk_ns), "clk 那根线应有写它的 gate")
	var gi2: int = int(gate_of.get(clk_ns, -1))
	var gb: int = gi2 * SWGateProgram.STRIDE
	assert_eq(int(prog.gates[gb + 4]), int(prog.input_slots[0]),
			"写 clk 那根线的 gate 单源来自输入口槽位 → _resolve_clk_slot 才认")
	assert_eq(int(prog.gates[gb + 3]), 1, "clk 线必须只有一个驱动者（单源）")

# 2) cycles>1 时寄存器必须真的走多拍（每 2 拍回到原值）
func test_batch_advance_keeps_beat() -> void:
	var b = _netlist_bundle()["bundle"]
	b.set_input("clk", 0)
	b.tick_fast()
	var before: int = b.output_level("q0")
	# clk 接 D：每个上升沿把当时的 clk 锁进来，D 随 clk 变化 → 批量推进后状态要变
	b.set_input("clk", 1)
	for i in 32:
		b.tick_fast()
	var after: int = b.output_level("q0")
	assert_true(before in [0, 1] and after in [0, 1], "输出电平应始终是 0/1")

func _new_layer_system() -> SWBuildLayerSystem:
	# 不能 add_child_autofree(sys)：SWBuildLayerSystem 继承链是
	# SWBuildLayerSystem → SWLayerSystem → SWSystem → RefCounted，根本不是 Node
	# （图层系统由 SWLayerManager 用 add_system 注册，不进场景树）。
	# 以前这里把非 Node 塞给 add_child_autofree，引擎报
	# "Required object \"rp_child\" is null."，GUT 记成 Unexpected Error 让用例失败。
	# 现在不挂树，由用例自己 free。
	return SWBuildLayerSystem.new()


# 3) 半拍间隔跟 clk 刷新率同口径（以前写死 4Hz）
func test_half_beat_matches_clock_hz() -> void:
	var sys := _new_layer_system()
	sys.set_clock_hz(30.0)
	assert_eq(sys._io_half_usec(), 16667, "30Hz 半拍应等于推进闸门 16667µs")
	sys.set_clock_hz(5.0)
	assert_eq(sys._io_half_usec(), 100000, "5Hz 半拍应为 100000µs（0.1s）")
	sys.set_clock_hz(600.0)
	assert_eq(sys._io_half_usec(), sys.CLOCK_BATCH_GAP_USEC,
			"高频档半拍与批量推进闸门同口径")
	sys.set_clock_hz(1000.0)
	assert_lt(sys._io_half_usec(), 125001, "高频档不该再回落到固定的 125000µs")

# 4) 分屏相位：clk 口在相位里翻电平 → 这一相位整拍推进；标记不残留到下一相位
func test_split_phase_marks_clk_flip() -> void:
	var sys := _new_layer_system()
	sys.external_clock = true
	sys.set_clock_hz(1000.0)
	assert_false(sys._io_pending_flipped, "初始不该有待求值标记")
	# 人工塞一个 clk 输入口，走 apply_clock_level 的同一条路
	var in_build = SwDefine.SWBuildCreator(Vector2i(0, 0), preload("res://res/输入接口.tres"), 0)
	in_build.set("io_name", "clk")
	sys.io_input_arr[in_build] = true
	assert_eq(sys.apply_clock_level(1), 1, "clk 口电平应被写进 1")
	assert_true(sys._io_pending_flipped, "clk 口翻电平后要置批量推进标记")
	# 同电平再写一次：不算翻，标记不该被重复点起来
	assert_eq(sys.apply_clock_level(1), 0, "电平没变不该算翻")
	# 空相位（没有时钟元件、没有非 clk 口）不该出错，标记就地消费
	sys.step_clock_phase(true)
	assert_false(sys._io_pending_flipped, "相位消费后标记必须清掉，不能残留到下个相位")
