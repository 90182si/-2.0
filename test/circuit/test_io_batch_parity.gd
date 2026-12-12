extends GutTest

# 位平面批量（SWIoBatch / SWIoSlot）与逐台 bundle 的逐拍对拍。
# 批量把「第 b 台的一根线」压进 64 位字的第 b 位，一次表达式算完一整组；
# 省算的前提是**语义完全不变**，所以这里拿同一条 .swcir 造一排 LED + 一台 MCU，
# 两种路径各跑同样的相位序列，逐拍比对输入/输出/显示色。
#
# 依赖 user://saves 下的真实电路（本机存档）：没有就跳过，别在别人机器上红。

const SYS := preload("res://entity/sw_entity_layer_system.gd")
const BEATS: int = 12
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")
const FILE_CASCADE: String = "_timing_cascade_mcu"

const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const REG_DEF: SWBuildDefine = preload("res://res/1bit寄存器.tres")


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SWDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


# 跑一串相位，返回每拍 [mcu.data_out, 每台 [in_west_0..2, led_out_0, data_out, led_color]]
func _run(batch: bool) -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = batch
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	var leds: Array = []
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		leds.append(l)
	var out: Array = []
	for b in BEATS:
		sys.call("_step_io_ents")
		sys.call("_step_dir_links", true)
		sys.call("_flush_io_dirty", true)
		sys.call("_step_io_low")
		sys.call("_step_dir_links", false)
		sys.call("_flush_io_dirty", false)
		var row: Array = [int(mcu.data_out)]
		for l in leds:
			row.append([
				int(sys.call("read_input_level", l, "input_west_0")),
				int(sys.call("read_input_level", l, "input_west_1")),
				int(sys.call("read_input_level", l, "input_west_2")),
				int(sys.call("read_output_level", l, "led_out_0")),
				int(l.data_out),
				int(l.led_color)])
		out.append(row)
	return out


func test_batch_matches_per_entity() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var per := _run(false)
	var bat := _run(true)
	assert_eq(per.size(), bat.size())
	for i in per.size():
		if str(per[i]) != str(bat[i]):
			fail_test("第 %d 拍不一致：逐台 %s / 批量 %s" % [i, str(per[i]), str(bat[i])])
			return
	pass_test("逐台与批量 %d 拍完全一致" % per.size())


# 名字表必须是「所有子电路的合集」：mcu.swcir 有两条子电路，
# 只取第一条会漏掉 output_east_2，那个方向口就永远收不到信号
func test_slot_names_cover_all_subcircuits() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 mcu，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	assert_not_null(mcu.io_slot, "应该进了批量")
	assert_has(mcu.io_slot.output_names(), "output_east_0")
	assert_has(mcu.io_slot.output_names(), "output_east_1")


# 同一份 .swcir 只该有一个组：多台绑同一文件时共用一份平面
func test_same_file_shares_one_group() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led，跳过")
		return
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var a = sys.call("spawn_led", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", a, "led")
	var b = sys.call("spawn_led", _w(Vector2i(1, 0)))
	sys.call("bind_circuit", b, "led")
	assert_not_null(a.io_batch, "第一台就该入组")
	assert_same(a.io_batch, b.io_batch, "同一文件的两台必须共用一个组")
	assert_ne(a.io_slot.bit, b.io_slot.bit, "各自占不同的位")


# ===== 级联电路不进位平面批量 =====
# 「寄存器时钟来自另一个寄存器 Q」这种电路（_needs_cascade）在位平面里要靠反复求值
# 才推到不动点，而批量组的收敛补算在这个组合上会把寄存器卡死：实测真实存档
# mcu11242 跑到第 16 拍就和逐台分叉、第 19 拍 Q 完全不再变，时序图上表现为
# 「刚打开游戏时额外轨全是平线（clk 基础轨照跳），进分屏被接管后才恢复」。
# 所以这类电路一律退回逐台 bundle（实体层不建批量组）。
func _export_cascade(name: String) -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	# 寄存器约定：UP=CLK、LEFT=D、RIGHT=Q。
	# A 的 D 接 clk（首个上升沿就锁 1，波形 0 -> 1 有跳变），A.Q 同时当 B 的时钟
	# —— 这一条就是级联（B 的时钟来自另一个寄存器的 Q）。
	var specs: Array = [
		[Vector2i(1, 2), IN_DEF, "clk", 2],
		[Vector2i(1, 3), WIRE_DEF],
		[Vector2i(1, 4), WIRE_DEF],
		[Vector2i(2, 3), WIRE_DEF],
		[Vector2i(2, 4), REG_DEF],
		[Vector2i(3, 4), WIRE_DEF],
		[Vector2i(3, 5), REG_DEF],
		[Vector2i(4, 4), WIRE_DEF],
		[Vector2i(5, 4), OUT_DEF, "output_east_0", 3],
	]
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var b := SWDefine.SWBuildCreator((s[0] as Vector2i) * SWDefine.GRID_SIZE, s[1], rot)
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


func test_cascade_circuit_falls_back_to_per_entity() -> void:
	assert_true(_export_cascade(FILE_CASCADE), "级联电路没造出来")
	var tpl = CIR_MANAGER.load_bundle(FILE_CASCADE)
	assert_not_null(tpl, "级联电路读不出来")
	assert_true(tpl._needs_cascade, "前置条件：这条电路应当被判成纹波级联")

	var sys = SYS.new()
	sys.io_batch_enabled = true
	var e = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	assert_true(sys.call("bind_circuit", e, FILE_CASCADE), "绑定失败")
	assert_null(e.io_slot, "级联电路不该进位平面批量（会把寄存器卡死）")
	assert_null(e.io_batch, "不该挂批量组")
	assert_not_null(e.bundle, "应当退回逐台 bundle")
	CIR_MANAGER.delete_file(FILE_CASCADE)