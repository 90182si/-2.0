extends GutTest
# 机器人视野（缩放档+偏移）跨场景/跨进程持久化验收：
#   切出机器人场景（_exit_tree，等价切电路场景与关游戏的树拆解）把 zoom/level/逻辑偏移落盘；
#   重新加载机器人场景时恢复同一视野，而不是默认开局视野。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix=test_robot_view_persist -gexit

const SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
var VIEW_PATH: String = SWTestEnv.save_path("_robot_view")
var STATE_PATH: String = SWTestEnv.save_path("_robot_scene")
const SESSION := preload("res://data/session/sw_session.gd")

var scene: Node = null


func before_each() -> void:
	_clear_files()
	SESSION.reset()


func after_each() -> void:
	# 手动 free 触发 _exit_tree 落盘后再清文件：autofree 遇到已 free 的节点会跳过，
	# 否则 autofree 的落盘会把清掉的文件又写回来，污染别的测试的开局视野
	if scene != null and is_instance_valid(scene):
		scene.free()
	scene = null
	_clear_files()
	SESSION.reset()


func _clear_files() -> void:
	for p in [VIEW_PATH, STATE_PATH]:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(p)


func _boot() -> Node:
	var packed: PackedScene = load(SCENE_PATH)
	assert_not_null(packed, "机器人场景加载失败: " + SCENE_PATH)
	var s: Node = packed.instantiate()
	add_child_autofree(s)
	await wait_frames(3)
	var tick: Node = s.get_node_or_null("SWRobotTick")
	if tick != null:
		tick.call("pause")
	return s


func test_view_survives_scene_switch_and_reload() -> void:
	scene = await _boot()
	var cam: Camera2D = scene.get_node("SWCamera2D")
	var want_pos := Vector2(1234.5, -678.25)
	var want_level: int = -5
	var want_zoom := Vector2(pow(1.1, want_level), pow(1.1, want_level))
	cam.set_view(want_pos, want_zoom, want_level)
	await wait_frames(2)
	# 切出：释放场景走 _exit_tree（与切电路场景/关游戏同一条落盘路径）
	scene.free()
	scene = null
	await wait_frames(1)
	assert_true(FileAccess.file_exists(VIEW_PATH), "切出时视野没落盘")
	var f: FileAccess = FileAccess.open(VIEW_PATH, FileAccess.READ)
	var d: Dictionary = JSON.parse_string(f.get_as_text())
	f.close()
	assert_eq(int(d.get("level", 0)), want_level, "落盘的缩放档不对")
	assert_eq(float(d["pos"][0]), want_pos.x, "落盘的偏移 x 不对")
	assert_eq(float(d["pos"][1]), want_pos.y, "落盘的偏移 y 不对")
	# 重载：恢复同一视野
	scene = await _boot()
	var cam2: Camera2D = scene.get_node("SWCamera2D")
	assert_eq(cam2.view_scale_level, want_level, "重载后缩放档没恢复")
	assert_almost_eq(cam2.zoom.x, want_zoom.x, 0.0001, "重载后 zoom 没恢复")
	assert_almost_eq(cam2._logic_pos.x, want_pos.x, 0.01, "重载后偏移 x 没恢复")
	assert_almost_eq(cam2._logic_pos.y, want_pos.y, 0.01, "重载后偏移 y 没恢复")


func test_no_view_file_falls_back_to_default_boot() -> void:
	_clear_files()
	scene = await _boot()
	var cam: Camera2D = scene.get_node("SWCamera2D")
	# 默认开局：_init_camera_view 走一次 zoom-out 初始化（level -1）
	assert_eq(cam.view_scale_level, -1, "没有视野存档时应走默认开局视野")
	assert_false(FileAccess.file_exists(VIEW_PATH), "开局不该凭空写视野存档")


func test_corrupt_view_file_falls_back_to_default_boot() -> void:
	var f: FileAccess = FileAccess.open(VIEW_PATH, FileAccess.WRITE)
	f.store_string("{\"level\": \"abc\", \"pos\": [1], \"zoom\": null}")
	f.close()
	scene = await _boot()
	var cam: Camera2D = scene.get_node("SWCamera2D")
	assert_eq(cam.view_scale_level, -1, "坏视野存档应被忽略走默认开局")