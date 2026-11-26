extends Node

# 单文件 GUT 运行器（headless）。
# 用法：Godot --headless --path <proj> res://test/run_single.tscn -- res://test/circuit/test_xxx.gd
# 只 add_script 命令行指定的那一个文件，绝不 add_directory（用户明令禁止跑全部测试）。
# 结果写 res://_tmp_gut_result.txt（headless stdout 常拿不到），跑完即退出。

const GUT = preload("res://addons/gut/gut.gd")


func _ready() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	if args.is_empty():
		push_error("usage: -- <test_script_res_path>")
		get_tree().quit(2)
		return
	var g = GUT.new()
	add_child(g)
	g.add_script(args[0])
	g.connect("end_run", Callable(self, "_on_end").bind(g))
	g.run_tests()


func _on_end(g) -> void:
	var fails: int = g.get_fail_count()
	var f := FileAccess.open("res://_tmp_gut_result.txt", FileAccess.WRITE)
	if f != null:
		f.store_string("GUT_RESULT pass=%d fail=%d pending=%d\n" % [
			g.get_pass_count(), fails, g.get_pending_count()])
		f.close()
	get_tree().quit(0 if fails == 0 else 1)