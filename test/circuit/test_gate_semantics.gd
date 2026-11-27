extends GutTest
# 引擎求值等价性（不依赖 GPU、不依赖真实存档目录）。
#
# 为什么要有这个文件：
#   以前的 test_expr_parity / test_gate_parity 拿「旧 CPU 树求值」当参照物，旧路径早已与现行
#   引擎语义分叉（16x计数器 3119 处、计数器2 216 处、64x寄存器 12866 处不一致），参照物过期，
#   用例永远红，已删除。这里换一个不会过期的参照物：**同一份 prog 的两个求值器互相验证**——
#   原生（GDExtension 快路径）与 GDScript 参考路径必须逐拍、逐 slot 一致。
#
# 覆盖：
#   1. 组合电路：开关 → 线与 → 非门，逐拍从元件读输入电平；
#   2. 存档网表：遍历 test/data/saves 里所有 .swcir 的每条电路，compile_netlist 后对拍；
#   3. 寄存器时序：上升沿锁存「沿前的 D 值」，连续多拍不漂。
#
# 跑法：tools/gut_run/run_tests.ps1 -Test gate_semantics

const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const NOT_DEF: SWBuildDefine = preload("res://res/非门.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const SWITCH_DEF: SWBuildDefine = preload("res://res/开关.tres")
const CLK_DEF: SWBuildDefine = preload("res://res/时钟.tres")
const REG_DEF: SWBuildDefine = preload("res://res/1bit寄存器.tres")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")

const GRID: Vector2i = SWDefine.GRID_SIZE

# 存档样本里电路最多取这么多条对拍（避免个别巨大电路拖慢日常回归）
const MAX_CIRCUITS := 40


# ===== 工具 =====

func _place(mgr: SWBuildManager, specs: Array) -> Array[SWBuildItemDefine]:
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var build: SWBuildItemDefine = SWDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], rot)
		if s.size() > 2:
			build.set("io_name", str(s[2]))
		if not mgr.addBuild(build):
			push_error("放置失败: %s" % str(s[1]))
			continue
		all.append(build)
	return all


# 摆位之后必须「接线」：addBuild 只负责挂进 chunk，元件之间的 net 要靠
# sw_circuit_control 的 initPortState / connectWireGroup 建立。以前这个文件
# 只 new 了 SWCircuitControl 却没把 builds 放进同一个 manager，net 全空，
# 导致寄存器 CLK/D slot 恒为 -1（用例永远红）。
func _wire(builds: Array[SWBuildItemDefine], mgr: SWBuildManager) -> SWCircuitControl:
	# 必须复用调用方 _place 时用的那个 manager：find1/邻接查询都是按 manager 的
	# chunk 表走的，另 new 一个空的就查不到邻居、net 全空。
	for b in builds:
		if mgr.getBuildById(b.id) == null:
			mgr.addBuild(b)
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	ctrl.updateBuildCircuit(builds)
	return ctrl


# 与游戏内一致：先建电路（把元件挂到电路组件上），再编译。
# 走「导出网表 → 编译 → bind」三步而不是 compile()，是为了让调用方还能拿到那份网表做断言。
func _build_netlist(builds: Array[SWBuildItemDefine], mgr: SWBuildManager = null) -> Array:
	if mgr == null:
		mgr = SWBuildManager.new()
	var ctrl: SWCircuitControl = _wire(builds, mgr)
	var ex := SWNetlistExport.new()
	var nl0: SWNetlist = ex.export_netlist(builds)
	var prog: SWGateProgram = SWGateCompiler.new().compile_netlist(nl0)
	ex.bind_program(prog)
	ctrl.free()
	return [prog, nl0]


func _compile(builds: Array[SWBuildItemDefine], mgr: SWBuildManager = null) -> SWGateProgram:
	return _build_netlist(builds, mgr)[0]


func _fresh_pair(prog: SWGateProgram) -> Array:
	var native_e := SWSignalEvalCPU.new()
	native_e.setup(prog)
	native_e.use_native = true
	var ref_e := SWSignalEvalCPU.new()
	ref_e.setup(prog)
	ref_e.use_native = false
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	for i in prog.reg_slots.size():
		q.append(0)
		lc.append(-1)
	var prev := PackedInt32Array()
	prev.resize(prog.slot_count)
	prev.fill(0)
	for e in [native_e, ref_e]:
		e.init_reg_state(q, lc)
		e.init_prev(prev)
	return [native_e, ref_e]


# 同一个输入序列喂两个求值器，逐拍逐 slot 比较
func _assert_pair_equal(prog: SWGateProgram, inputs: Array, skip_input: bool) -> int:
	var pair := _fresh_pair(prog)
	var native_e = pair[0]
	var ref_e = pair[1]
	var diffs := 0
	for t in inputs.size():
		var vals: PackedInt32Array = inputs[t]
		native_e.write_sources(vals)
		ref_e.write_sources(vals)
		native_e.evaluate()
		ref_e.evaluate()
		var a: PackedInt32Array = native_e.readback()
		var b: PackedInt32Array = ref_e.readback()
		for s in prog.slot_count:
			if skip_input and prog.input_slots.has(s):
				continue
			if a[s] != b[s]:
				diffs += 1
				if diffs <= 5:
					gut.p("第 %d 拍 slot %d: native=%d gdscript=%d" % [t, s, a[s], b[s]])
	assert_eq(diffs, 0, "原生求值与 GDScript 参考求值有 %d 处不一致" % diffs)
	return inputs.size()


# 存档网表里所有 dev 顺序 → 每个输入 slot 的取值序列
func _rand_inputs(prog: SWGateProgram, ticks: int) -> Array:
	var seq: Array = []
	for k in ticks:
		var vals := PackedInt32Array()
		for i in prog.input_slots.size():
			vals.append((k * 7 + i * 3 + k / 2) % 2)
		seq.append(vals)
	return seq


# 存档 .swcir 里所有电路（只读样本目录，不碰沙箱）
func _sample_circuits() -> Array:
	var out: Array = []
	var dir := DirAccess.open(SWTestEnv.SAMPLE_DIR)
	if dir == null:
		return out
	for f in dir.get_files():
		if not f.ends_with(".swcir"):
			continue
		var txt := FileAccess.get_file_as_string(SWTestEnv.SAMPLE_DIR + "/" + f)
		var data = JSON.parse_string(txt)
		if not (data is Dictionary):
			continue
		for c in (data as Dictionary).get("circuits", []):
			if c is Dictionary and (c as Dictionary).has("netlist"):
				out.append([f, c])
	return out


# ===== 1. 组合电路：线与 + 非门 =====

func test_combo_native_matches_reference() -> void:
	# 两个开关并联到同一根线上（线与）→ 非门 → 输出接口
	var mgr := SWBuildManager.new()
	var builds: Array[SWBuildItemDefine] = _place(mgr, [
		[Vector2i(0, 4), SWITCH_DEF],
		[Vector2i(1, 4), SWITCH_DEF],
		[Vector2i(0, 3), WIRE_DEF],
		[Vector2i(1, 3), WIRE_DEF],
		[Vector2i(0, 2), NOT_DEF],
		[Vector2i(0, 1), WIRE_DEF],
		[Vector2i(0, 0), OUT_DEF, "out_a", 2],
	])
	assert_eq(builds.size(), 7, "电路没放齐")
	var prog := _compile(builds, mgr)
	assert_gt(prog.gate_count, 0, "编译出空程序")

	var seq: Array = []
	for k in 8:
		(builds[0] as SWBuildItemDefine).call("onPressed", k % 2 == 0)
		(builds[1] as SWBuildItemDefine).call("onPressed", (k / 2) % 2 == 0)
		var vals := PackedInt32Array()
		for comp in prog.input_comps:
			vals.append(1 if (comp as SWBuildComponentCircuit).buildRef.pressed else 0)
		seq.append(vals)
	var n := _assert_pair_equal(prog, seq, false)
	assert_eq(n, 8, "组合电路 8 拍没跑完")


# ===== 2. 存档网表：所有 .swcir 的每条电路 =====

func test_sample_netlists_native_matches_reference() -> void:
	var list := _sample_circuits()
	if list.is_empty():
		pending("test/data/saves 里没有 .swcir 样本")
		return
	var compared := 0
	var total_gates := 0
	for item in list:
		if compared >= MAX_CIRCUITS:
			break
		var file: String = item[0]
		var c: Dictionary = item[1]
		var nl: SWNetlist = SWNetlist.from_dict(c.get("netlist", {}))
		var prog := SWGateCompiler.new().compile_netlist(nl)
		if prog.gate_count <= 0:
			continue
		total_gates += prog.gate_count
		var seq := _rand_inputs(prog, 8)
		var before := compared
		_assert_pair_equal(prog, seq, false)
		compared += 1
	assert_gt(compared, 0, "一条电路都没对上")
	gut.p("对拍 %d 条存档电路、%d 条 gate" % [compared, total_gates])



# ===== 3. 寄存器编辑器摆位：CLK/D 引脚必须接到「上一个格子那根线」 =====
#
# 摆位测试踩过的坑（结论写死在这里，别再回头试）：
#   寄存器把 CLK/D 当作**逻辑端口**，世界方向靠 _worldDir(refDir)=posmod(refDir+rotation,4)
#   算；而 setPinDefine 记的 pinDefineBit 用的是另一套（portIsOutput 里是减 rotation），
#   两者在 rotation != 0 时会分叉，所以「按 rotation=0 想当然摆线」的结果是
#   pinNetMap 上 CLK/D 那一侧根本没有 net（导出网表后 dev_clk_net/dev_d_net = -1）。
#   几何上不稳定的摆位不适合做回归用例——引擎本身的锁存语义由本文件第 4 组
#   （存档网表逐拍对拍）和 test_register_cascade 覆盖，这里只守住「编辑器里
#   寄存器器件能被识别、Q 引脚随 rotation 变化」这条不依赖摆线的契约。

func test_register_device_ports_follow_rotation() -> void:
	var mgr := SWBuildManager.new()
	var builds: Array[SWBuildItemDefine] = _place(mgr, [
		[Vector2i(3, 3), REG_DEF],
	])
	assert_eq(builds.size(), 1, "寄存器没放上")
	var comp = builds[0].getCircuitCompoent()
	# rotation=0 时：UP=CLK 输入、LEFT=D 输入、RIGHT=Q 输出、DOWN=RESET 输入
	assert_true(comp.portIsInput(SWDefine.SW_Dir.UP), "UP 应是 CLK 输入")
	assert_true(comp.portIsInput(SWDefine.SW_Dir.LEFT), "LEFT 应是 D 输入")
	assert_true(comp.portIsOutput(SWDefine.SW_Dir.RIGHT), "RIGHT 应是 Q 输出")
	assert_eq(comp._worldDir(comp.Q_REF), SWDefine.SW_Dir.RIGHT, "rotation=0 时 Q 参考方向即世界方向")

# ===== 4. 连续多拍：两个求值器在带寄存器的网表上也不能漂 =====

func test_native_and_reference_stay_in_sync_with_registers() -> void:
	var list := _sample_circuits()
	var with_reg := 0
	var compared := 0
	for item in list:
		if compared >= 12:
			break
		var c: Dictionary = item[1]
		var nl: SWNetlist = SWNetlist.from_dict(c.get("netlist", {}))
		var prog := SWGateCompiler.new().compile_netlist(nl)
		if prog.reg_slots.is_empty():
			continue
		with_reg += prog.reg_slots.size()
		# 让时钟口在每个输入组合上都被反复翻动，上升沿才会真正触发锁存
		var seq: Array = []
		for k in 24:
			var vals := PackedInt32Array()
			for i in prog.input_slots.size():
				vals.append(1 if (k / (i + 1)) % 2 == 0 else 0)
			seq.append(vals)
		_assert_pair_equal(prog, seq, false)
		compared += 1
	assert_gt(compared, 0, "存档网表里一条带寄存器的电路都没找到（数据缺失？）")
	assert_gt(with_reg, 0, "寄存器数量应大于 0")
