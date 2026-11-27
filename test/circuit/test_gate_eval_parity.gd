extends GutTest
# 门级求值下沉 C++（gdext/src/sw_gate_eval.*）与 GDScript 版的等价性对拍。
#
# 同一个 SWGateProgram、同一串输入，逐拍比较 slot 值与寄存器状态。
# 这条用例钉死的语义点（任何一处走样都会让机器人跑错轨迹）：
#   - 组合逐层求值：NOT / AND（含空驱动恒 0、短路）/ ALIAS
#   - 寄存器锁存：clk 读本拍、D 读拍前快照；首次 last_clk<0 只对齐不采样
#   - Q 本拍真的翻了要用新 Q 再算一遍组合（下游当拍可见）
#   - ping-pong 滚动后 readback 读到的是本拍结果
#
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd
#       -gdir=res://test/circuit -gprefix=test_gate_eval_parity -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const SAVE := "计数器2"
#每拍跑两次（clk=0 / clk=1），600 拍 = 1200 次求值，比分频电路的一个完整周期长得多
const BEATS := 600


func test_native_matches_gdscript() -> void:
	if not ClassDB.class_exists("SWGateEval"):
		pass_test("环境里没有原生求值扩展（未构建），跳过对拍")
		return
	#隔离的测试存档目录里不一定有这条样例；缺了就没有可对拍的电路，跳过而不是判失败
	if not FileAccess.file_exists(SWTestEnv.save_path(SAVE, ".swcir")):
		pass_test("存档目录里没有 %s，跳过对拍" % SAVE)
		return
	var prog: SWGateProgram = await _load_first_program()
	if prog == null:
		fail_test("存档加载失败，取不到电路")
		return
	assert_gt(prog.slot_count, 0, "电路 slot 空间是空的，对拍证明不了什么")

	var gd = _new_eval(prog, false)
	var nat = _new_eval(prog, true)
	assert_not_null(gd, "GDScript 求值器没建出来")
	assert_not_null(nat, "原生求值器没建出来")
	if gd == null or nat == null:
		return
	assert_false(gd.using_native(), "关掉 use_native 后不应还挂原生")
	assert_true(nat.using_native(), "原生类存在却没挂上，对拍无意义")

	#寄存器初值 / 拍前基线两路都灌同一份：验证 init_* 在原生侧也真的生效
	var q := _seed_regs(prog)
	var lc := PackedInt32Array()
	lc.resize(prog.reg_slots.size())
	lc.fill(-1)
	var base := _seed_slots(prog)
	for ev in [gd, nat]:
		ev.init_prev(base)
		ev.init_reg_state(q, lc)

	assert_eq(nat.readback(), gd.readback(), "init_prev 之后两路初值就不一致")
	assert_eq(nat.read_reg_state(), gd.read_reg_state(), "init_reg_state 之后两路寄存器不一致")

	var vals := PackedInt32Array()
	vals.resize(prog.input_slots.size())
	vals.fill(0)
	var n_in: int = vals.size()
	var moved: int = 0
	for beat in BEATS:
		#高相位：时钟拉低求值（与 step_beat_high 的两次 tick 同序）
		vals[0] = 0
		var ra: PackedInt32Array = _step(gd, nat, vals)
		if not ra.is_empty():
			fail_test("第 %d 拍高相位两路不一致：%s" % [beat, ra])
			return
		#低相位：时钟拉高求值
		vals[0] = 1
		var rb: PackedInt32Array = _step(gd, nat, vals)
		if not rb.is_empty():
			fail_test("第 %d 拍低相位两路不一致：%s" % [beat, rb])
			return
		#其它输入口定期翻转：让 D 端 / 组合输入真的在变，否则锁存路径跑不到
		if n_in > 1:
			for k in range(1, n_in):
				if (beat + k) % 7 == 0:
					vals[k] = 1 - vals[k]
		if gd.readback() != base:
			moved += 1
	assert_gt(moved, 0, "%d 拍里电路状态一直没变，这条对拍证明不了什么" % BEATS)
	assert_eq(nat.readback(), gd.readback(), "末态 slot 值不一致")
	assert_eq(nat.read_reg_state(), gd.read_reg_state(), "末态寄存器状态不一致")

# ---------- 辅助 ----------

#跑一次求值并对拍；一致返回空数组，不一致返回描述
func _step(gd, nat, vals: PackedInt32Array) -> PackedInt32Array:
	gd.write_sources(vals)
	gd.evaluate()
	nat.write_sources(vals)
	nat.evaluate()
	if nat.readback() != gd.readback():
		return PackedInt32Array([1])
	if nat.read_reg_state() != gd.read_reg_state():
		return PackedInt32Array([2])
	return PackedInt32Array()


func _new_eval(prog: SWGateProgram, native: bool):
	var ev = SWSignalEvalCPU.new()
	ev.use_native = native
	ev.setup(prog)
	return ev


func _load_first_program() -> SWGateProgram:
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var data: Dictionary = await harness.load_save(SAVE)
	if data.is_empty():
		return null
	var ctrl = harness.build_layer.layer_system.circuit_control
	var guard := 0
	while guard < 3000 and ctrl._cpu_backends.is_empty():
		guard += 1
		await get_tree().process_frame
	if ctrl._cpu_backends.is_empty():
		return null
	var cid = ctrl._cpu_backends.keys()[0]
	return ctrl._cpu_backends[cid]["prog"]


#上电态：所有 slot 清零，输入口铺一层确定的非全零图样（全零会让「都没动」也能通过）
func _seed_slots(prog: SWGateProgram) -> PackedInt32Array:
	var vals := PackedInt32Array()
	vals.resize(prog.slot_count)
	vals.fill(0)
	var ins := prog.input_slots
	for i in ins.size():
		vals[ins[i]] = (i * 5 + 1) & 1
	return vals


func _seed_regs(prog: SWGateProgram) -> PackedInt32Array:
	var q := PackedInt32Array()
	q.resize(prog.reg_slots.size())
	q.fill(0)
	for i in q.size():
		q[i] = i & 1
	return q
