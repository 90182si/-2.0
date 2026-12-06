extends GutTest
# 电路保存时固化的 Verilog 源码验收。
#
# 需求（用户 m04164）：电路保存的时候保存一份 Verilog 代码，
# 机器人/物品绑定的时候绑定这份代码，由 Verilator 跑。
# 所以存档里必须带着「能直接交给 Verilator 的源码」，而且要随存档一起更新/清理。
#
# 跑法：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit \
#         -gprefix=test_verilog_save -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const EMITTER := preload("res://circuit/export/sw_verilog_emitter.gd")

# 用带接口元件的真实存档当原料：纯组合存档不会生成 .swcir
const SAVE_SRC := "新电路_led"
const SAVE_TEST := "probe_verilog_save"

var harness = null


func before_each() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)


func after_each() -> void:
	# 探针存档别留在玩家存档目录里
	if FileAccess.file_exists(SWCircuitManager.file_path(SAVE_TEST)):
		DirAccess.remove_absolute(SWCircuitManager.file_path(SAVE_TEST))
	var vdir: String = SWCircuitManager.verilog_dir(SAVE_TEST)
	if DirAccess.dir_exists_absolute(vdir):
		for f: String in DirAccess.get_files_at(vdir):
			DirAccess.remove_absolute(vdir + "/" + f)
		DirAccess.remove_absolute(vdir)
	if harness != null:
		harness.shutdown_game()
		harness = null


# 保存电路时，.swcir 里要带 verilog 字段，同目录还要落一份可读的 .v
func test_save_writes_verilog_into_swcir_and_v_file() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save(SAVE_SRC)
	if data.is_empty():
		pass_test("存档 %s 不存在，跳过" % SAVE_SRC)
		return
	var mgr = harness.build_layer.layer_system.build_manager
	var path: String = SWCircuitManager.export_all(SAVE_TEST, mgr.getAllBuilds())
	assert_ne(path, "", "带接口元件的存档应当导出电路文件")

	var f := FileAccess.open(path, FileAccess.READ)
	assert_ne(f, null, "电路文件应可读")
	if f == null:
		return
	var parsed: Dictionary = JSON.parse_string(f.get_as_text())
	f.close()
	var recs: Array = parsed.get("circuits", [])
	assert_true(recs.size() >= 1, "至少有一条电路记录")
	for rec in recs:
		assert_true(rec.has("verilog"), "每条电路记录都要固化 Verilog 源码")
		assert_true(rec.has("module"), "模块名要一起存（Verilator 拿它当类名）")
		var code: String = str(rec["verilog"])
		var module_name: String = str(rec["module"])
		assert_true(code.contains("module %s(" % module_name),
				"源码里的模块名要与记录的 module 字段一致")
		assert_true(code.contains("endmodule"), "源码要闭合")
		# 存进去的就是能在 Verilator 下跑的形态：不能有隐式 net 之外的洋文
		assert_eq(EMITTER.sanitize_module_name(module_name), module_name,
				"模块名应是已清洗过的合法标识符")

	# 镜像目录里每条电路一个 .v，且文件名必须等于模块名
	# （Verilator -Wall 的 DECLFILENAME 要求如此）
	var vdir: String = SWCircuitManager.verilog_dir(SAVE_TEST)
	for rec in recs:
		var mn: String = str(rec["module"])
		var vp: String = vdir + "/" + mn + ".v"
		assert_true(FileAccess.file_exists(vp), "应写出 %s（文件名 = 模块名）" % vp)
		if not FileAccess.file_exists(vp):
			continue
		var vf := FileAccess.open(vp, FileAccess.READ)
		var text: String = vf.get_as_text()
		vf.close()
		assert_eq(text, str(rec["verilog"]), ".v 内容要与 .swcir 里的 verilog 字段逐字一致")
		assert_true(text.ends_with("\n"), "文件要以换行结尾（Verilator EOFNEWLINE）")


# 多条电路共用一个文件时，模块名必须各不相同（Verilator 不允许重复 module）
func test_multiple_circuits_get_distinct_module_names() -> void:
	var a: String = SWCircuitManager.circuit_module_name(SAVE_TEST, 0)
	var b: String = SWCircuitManager.circuit_module_name(SAVE_TEST, 1)
	assert_eq(a, "probe_verilog_save", "第一条电路直接用存档名")
	assert_ne(a, b, "多条电路的模块名必须互不相同")
	assert_eq(EMITTER.sanitize_module_name(a), a, "模块名要合法")
	assert_eq(EMITTER.sanitize_module_name(b), b, "模块名要合法")