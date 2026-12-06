extends GutTest
# Verilator 加载壳 SWVerilatorSim 的行为测试。
#
# 本机没装 Verilator，所以用 test/gdext/fake_sim_model.dll（实现同一套
# swsim_* C ABI 的假模型）来验证加载壳：符号缺失、ABI 不符、端口查表、
# 读写、推拍。
#
# ⚠ fake_sim_model.dll **不进版本库**，DLL 不存在时整组跳过（pending），
#   编它：powershell -File test/gdext/build_fake_model.ps1

const FAKE_DLL := "res://test/gdext/fake_sim_model.dll"


func _have_class() -> bool:
	return ClassDB.class_exists(&"SWVerilatorSim")


func _fake_abs() -> String:
	return ProjectSettings.globalize_path(FAKE_DLL)


func _make() -> Object:
	return ClassDB.instantiate(&"SWVerilatorSim")


func before_each() -> void:
	if not _have_class():
		pending("SWVerilatorSim 未注册（GDExtension 没编或没加载）")
		return
	if not FileAccess.file_exists(FAKE_DLL):
		pending("缺少假模型 %s，先跑 test/gdext/build_fake_model.ps1" % FAKE_DLL)


func test_class_is_registered() -> void:
	assert_true(_have_class(), "SWVerilatorSim 应注册进 dll")
	if not _have_class():
		return
	var sim: Object = _make()
	assert_not_null(sim, "应能实例化")
	pass


func test_missing_file_does_not_crash() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	var ok: bool = sim.attach("res://no_such_model.dll")
	assert_false(ok, "加载不存在的 dll 应返回 false 而不是崩")
	assert_false(sim.is_ready(), "失败后 is_ready 应为 false")
	assert_ne(str(sim.get_last_error()), "", "应给出失败原因")
	pass


func test_attach_fake_model_and_read_header() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	var ok: bool = sim.attach(_fake_abs())
	assert_true(ok, "假模型应能加载：%s" % str(sim.get_last_error()))
	assert_true(sim.is_ready(), "加载后 is_ready 应为 true")
	assert_eq(int(sim.get_in_count()), 3, "假模型有 3 个输入（in0/in1/clk）")
	assert_eq(int(sim.get_out_count()), 2, "假模型有 2 个输出（out0/out1）")
	pass


func test_port_index_lookup() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	if not sim.attach(_fake_abs()):
		return
	assert_eq(int(sim.port_index("in0", false)), 0, "in0 是第 0 个输入")
	assert_eq(int(sim.port_index("clk", false)), 2, "clk 是第 2 个输入")
	assert_eq(int(sim.port_index("out1", true)), 1, "out1 是第 1 个输出")
	assert_eq(int(sim.port_index("nope", false)), -1, "查不到应返回 -1")
	# 名字在错的一侧也查不到
	assert_eq(int(sim.port_index("out0", false)), -1, "out0 不是输入")
	pass


func test_logic_and_register() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	if not sim.attach(_fake_abs()):
		return
	sim.reset()
	# 假模型：out0 = NOT(in0) 组合直通，out1 = 上一拍采到的 out0
	sim.set_in(0, 0)
	assert_eq(int(sim.get_out(0)), 1, "只 set_in 不 tick，out0 已是 NOT(in0)")
	# tick 一次：寄存器采到当前的 NOT(in0)=1
	sim.tick()
	assert_eq(int(sim.get_out(1)), 1, "第一拍后寄存器应为 1")
	# 改输入再 tick：组合立即变 0，寄存器采到的是本次 tick 时的 0
	sim.set_in(0, 1)
	sim.tick()
	assert_eq(int(sim.get_out(0)), 0, "in0=1 时 out0=0")
	assert_eq(int(sim.get_out(1)), 0, "第二拍寄存器采到 0")
	pass


func test_step_is_one_shot_batch() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	if not sim.attach(_fake_abs()):
		return
	sim.reset()
	# step 一次写全部输入并推一拍，返回全部输出
	var outs: PackedInt32Array = sim.step(PackedInt32Array([1, 0, 0]))
	assert_eq(outs.size(), 2, "应返回 2 个输出")
	assert_eq(outs[0], 0, "in0=1 -> out0=0")
	assert_eq(outs[1], 0, "第一拍寄存器采到 0")
	var outs2: PackedInt32Array = sim.step(PackedInt32Array([0, 0, 0]))
	assert_eq(outs2[0], 1, "in0=0 -> out0=1")
	assert_eq(outs2[1], 1, "第二拍寄存器采到 1")
	pass


func test_detach_clears_state() -> void:
	if not _have_class():
		return
	var sim: Object = _make()
	if not sim.attach(_fake_abs()):
		return
	assert_true(sim.is_ready(), "先确认已加载")
	sim.detach()
	assert_false(sim.is_ready(), "detach 后 is_ready 应为 false")
	assert_eq(int(sim.get_in_count()), 0, "detach 后端口数清零")
	# detach 后再调用不应崩
	sim.set_in(0, 1)
	sim.tick()
	assert_eq(int(sim.get_out(0)), 0, "detach 后读输出安全返回 0")
	# 还能重新加载
	assert_true(sim.attach(_fake_abs()), "detach 后应能重新 attach")
	pass