class_name SWTestEnv extends RefCounted
# 测试用存档根目录。
#
# 依赖存档的用例统一用 SWTestEnv.saves_dir() 拼路径，不要直接写 user://saves：
#   1. 环境变量 DSH_TEST_SAVE_DIR 存在时用它（tools/gut_run/run_tests.ps1 会设成
#      res://test/data/saves_sandbox/，即项目内的可写沙箱）；
#   2. 否则退回 SWSaveManager._get_save_dir()（user://saves）。
#
# 这样「跑测试」永远不会读写玩家的真实存档，存档样本随项目一起提交。

static func saves_dir() -> String:
	var dir := SWSaveManager._get_save_dir()
	if not dir.ends_with("/"):
		dir += "/"
	return dir


static func save_path(name: String, ext: String = ".json") -> String:
	return saves_dir() + name + ext



# 项目内的存档样本目录（只读，随仓库提交）：res://test/data/saves/
const SAMPLE_DIR := "res://test/data/saves"


# 把样本存档复制到当前存档根（沙箱），只在沙箱里缺这个文件时才拷。
# 拷进沙箱的文件在存档根 == 样本目录时什么也不做（避免自己拷自己）。
static func ensure_sample(name: String, ext: String = ".json") -> bool:
	var src: String = SAMPLE_DIR + "/" + name + ext
	if not FileAccess.file_exists(src):
		return false
	var dst: String = save_path(name, ext)
	if FileAccess.file_exists(dst):
		return true
	if src == dst:
		return true
	var data: PackedByteArray = FileAccess.get_file_as_bytes(src)
	if data.is_empty():
		return false
	var f: FileAccess = FileAccess.open(dst, FileAccess.WRITE)
	if f == null:
		return false
	f.store_buffer(data)
	f.close()
	return true


# .swcir 是电路包，bench 用例需要它就在存档根里
static func ensure_circuit_file(name: String) -> bool:
	return ensure_sample(name, ".swcir")


# 当前存档根下这个文件存不存在（样本或沙箱都算）
static func has_save(name: String) -> bool:
	return FileAccess.file_exists(save_path(name, ".json"))
