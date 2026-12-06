extends GutTest
# 生成代码必须能被真实 Verilator 接受。
#
# 为什么单独立一门：之前两个只有 Verilator 才暴露的 bug（单个寄存器声明成
# `reg regs0;` 却写 `regs0[0]`；寄存器 D 端先被起名发 assign、又被内联展开，
# 留下没人引用的 wire）在纯文本断言里全是"通过"的 —— 只有真 lint 才看得见。
#
# 本机没装 Verilator 时整门测试自动跳过（pending），不会把 CI 卡死。
# 跑法：powershell -File tools\gut_run\run_tests.ps1 -Test test_verilog_lint

const EMITTER_SCRIPT := preload("res://circuit/export/sw_verilog_emitter.gd")
const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const VERILATOR_BIN := "C:/msys64/ucrt64/bin/verilator.exe"
const VERILATOR_ROOT := "C:/msys64/ucrt64/share/verilator"
const OUT_DIR := "res://_lint"

var harness = null


func before_each() -> void:
	DirAccess.make_dir_recursive_absolute(OUT_DIR)
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)


func after_each() -> void:
	_clean()
	if harness != null:
		harness.shutdown_game()
		harness = null


func test_lint_hand_built_combinational_and_register() -> void:
	if not _have_verilator():
		pending("本机没装 Verilator，跳过 lint 验收")
		return
	var code: String = str(EMITTER_SCRIPT.new().emit_netlist(_mix_netlist(), "lint_mix"))
	var res: Dictionary = _lint("lint_mix", code)
	assert_eq(int(res["exit"]), 0, "lint 应零问题，实得: " + str(res["log"]))


func test_lint_empty_circuit() -> void:
	if not _have_verilator():
		pending("本机没装 Verilator，跳过 lint 验收")
		return
	var code: String = str(EMITTER_SCRIPT.new().emit_builds([], "lint_empty"))
	var res: Dictionary = _lint("lint_empty", code)
	assert_eq(int(res["exit"]), 0, "空电路也要能过 lint，实得: " + str(res["log"]))


func test_lint_single_register_has_bit_range() -> void:
	if not _have_verilator():
		pending("本机没装 Verilator，跳过 lint 验收")
		return
	# 只有一个寄存器：打包变量是 1 bit，但它仍然被 `regs0[0]` 位选，
	# 所以必须声明成 `reg [0:0] regs0;`（声明成标量时 Verilator 报
	# "Illegal bit or array select"）。
	var code: String = str(EMITTER_SCRIPT.new().emit_netlist(_mix_netlist(), "lint_one_reg"))
	assert_true(code.contains("reg  [0:0] "), "单个寄存器也要带位宽: " + code)
	var res: Dictionary = _lint("lint_one_reg", code)
	assert_eq(int(res["exit"]), 0, "实得: " + str(res["log"]))


func test_lint_real_save_mcu() -> void:
	if not _have_verilator():
		pending("本机没装 Verilator，跳过 lint 验收")
		return
	await harness.boot_game()
	if (await harness.load_save("mcu")).is_empty():
		pending("本机没有 mcu 存档，跳过")
		return
	var bm = harness.build_layer.layer_system.build_manager
	var path: String = str(SWCircuitManager.export_all("_lint_probe", bm.getAllBuilds()))
	assert_ne(path, "", "真实存档应导出成功")
	var vdir: String = SWCircuitManager.verilog_dir("_lint_probe")
	var names: PackedStringArray = DirAccess.get_files_at(vdir)
	assert_gt(names.size(), 0, "应落至少一份 .v")
	for f: String in names:
		var src: String = FileAccess.get_file_as_string(vdir + "/" + f)
		var res: Dictionary = _lint(f.get_basename(), src)
		assert_eq(int(res["exit"]), 0, f + " lint 实得: " + str(res["log"]))
	SWCircuitManager.delete_file("_lint_probe")


# ===== 内部 =====

func _have_verilator() -> bool:
	return FileAccess.file_exists(VERILATOR_BIN)


# 写文件跑 verilator --lint-only -Wall，返回 {exit, log}。
# -Wno-UNUSEDSIGNAL：输入端口是玩家定义的对外契约，哪怕当前逻辑没读到它
# 也必须在端口表里（外部按名字绑线），所以「声明了没用」不算问题。
# OS.execute 没法传环境变量，而 VERILATOR_ROOT 必须指到 Windows 路径的
# share/verilator（--getenv 给的是 MSYS 风格 /ucrt64/...，Windows 版 exe 解析不了），
# 所以包一层 .bat 先 set 再调；.bat 还负责 cd 到 ASCII 路径（项目目录
# 叫「无限地图」，cmd.exe 的 ANSI 代码页会把它变成乱码）。
func _lint(name: String, code: String) -> Dictionary:
	# 全部落在 ASCII 路径下（C:\Windows\Temp\swlint）：
	#   · 项目目录叫「无限地图」，cmd.exe 的 ANSI 代码页会把它变成乱码；
	#   · OS.execute 拉起 .bat 时的工作目录也不保证是项目根，
	#     所以 bat 自己先 cd /d 过去，之后只写相对名。
	var dir_abs: String = "C:/Windows/Temp/swlint"
	DirAccess.make_dir_recursive_absolute(dir_abs)
	var f: FileAccess = FileAccess.open(dir_abs + "/" + name + ".v", FileAccess.WRITE)
	f.store_string(code)
	f.close()
	var bat_abs: String = dir_abs + "/lint.bat"
	var bf: FileAccess = FileAccess.open(bat_abs, FileAccess.WRITE)
	bf.store_string("@echo off\r\n")
	bf.store_string("cd /d \"C:\\Windows\\Temp\\swlint\"\r\n")
	bf.store_string("set VERILATOR_ROOT=%s\r\n" % VERILATOR_ROOT)
	bf.store_string("\"%s\" --lint-only -Wall -Wno-UNUSEDSIGNAL \"%s.v\"\r\n" % [VERILATOR_BIN, name])
	bf.close()
	var out: Array = []
	var rc: int = OS.execute(bat_abs, PackedStringArray(), out, true)
	var log: String = ""
	for s in out:
		log += str(s).strip_edges() + "\n"
	return {"exit": rc, "log": log.strip_edges()}


func _clean() -> void:
	# 只在 Temp 下清，不动项目目录（.v 已经在 ASCII 路径里了）
	for f: String in ["lint_mix", "lint_empty", "lint_one_reg", "lint_probe", "lint_probe_1", "lint.bat"]:
		DirAccess.remove_absolute("C:/Windows/Temp/swlint/" + f + (".bat" if f == "lint.bat" else ".v"))


# 两份意义不同的逻辑 + 一个寄存器：组合出、时序出、端口读，全都有。
# 注意 add_driver / add_load 吃 **net 下标**，set_pin / set_role 吃 **netId**。
func _mix_netlist() -> SWNetlist:
	var nl := SWNetlist.new()
	var a: int = nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	var b: int = nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	var g1: int = nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	var n1: int = nl.add_device(SWNetlist.DEV_NOT, 0b0001, 0b1110)
	var rg: int = nl.add_device(SWNetlist.DEV_REG, 0b0001, 0b1110)
	var n2: int = nl.add_device(SWNetlist.DEV_NOT, 0b0001, 0b1110)
	nl.set_role(a, SWNetlist.ROLE_INPUT, nl.add_label("btn_a"))
	nl.set_role(b, SWNetlist.ROLE_INPUT, nl.add_label("btn_b"))
	nl.set_role(g1, SWNetlist.ROLE_OUTPUT, nl.add_label("out1"))
	nl.set_role(n2, SWNetlist.ROLE_OUTPUT, nl.add_label("out2"))
	var i10: int = nl.add_net(10)   # btn_a
	var i11: int = nl.add_net(11)   # btn_b
	var i12: int = nl.add_net(12)   # g1 输出
	var i13: int = nl.add_net(13)   # n1 输出（寄存器 D）
	var i14: int = nl.add_net(14)   # 寄存器 Q
	var i15: int = nl.add_net(15)   # n2 输出
	nl.add_driver(i10, a)
	nl.add_load(i10, g1)
	nl.add_load(i10, n1)
	nl.add_driver(i11, b)
	nl.add_load(i11, g1)
	nl.add_driver(i12, g1)
	nl.add_driver(i13, n1)
	nl.add_load(i13, rg)
	nl.add_driver(i14, rg)
	nl.add_load(i14, n2)
	nl.add_driver(i15, n2)
	nl.set_pin(a, 0, 10)
	nl.set_pin(b, 0, 11)
	nl.set_pin(g1, 3, 10)
	nl.set_pin(g1, 1, 11)
	nl.set_pin(g1, 0, 12)
	nl.set_pin(n1, 2, 10)
	nl.set_pin(n1, 0, 13)
	nl.set_pin(rg, 2, 13)
	nl.set_pin(rg, 0, 14)
	nl.set_pin(n2, 2, 14)
	nl.set_pin(n2, 0, 15)
	nl.set_reg_pins(rg, -1, 13, -1)
	nl.finalize()
	return nl