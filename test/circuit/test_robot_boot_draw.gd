extends GutTest
# 回归：重开游戏/读档后实体必须立刻上屏，不能等缩放或下一次实体活动才补刷。
# 覆盖两条推迟路径：读档 flush 发生在视口矩形生效之前（离屏剔除推迟）；
# 以及视口后到时 on_view_rect_changed 要兑现推迟脏区块的补刷。
const SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
var VIEW_PATH: String = SWTestEnv.save_path("_robot_view")
var STATE_PATH: String = SWTestEnv.save_path("_robot_scene")
const GRID: Vector2i = SWDefine.GRID_SIZE
const SESSION := preload("res://data/session/sw_session.gd")

var scene: Node = null


func before_each() -> void:
	_clear_files()
	SESSION.reset()


func after_each() -> void:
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
	var s: Node = packed.instantiate()
	add_child_autofree(s)
	await wait_frames(3)
	var tick: Node = s.get_node_or_null("SWRobotTick")
	if tick != null:
		tick.call("pause")
	return s


func _sys(s: Node):
	return s.get_node("SWLayerManager").get_layer_system("SWEntityLayer")


func _drawn(s: Node) -> int:
	var lm: SWLayerManager = s.get_node("SWLayerManager")
	var total: int = 0
	for l in lm.layers:
		if l is SWEntityLayer:
			for c in l.sw_draw_manager._chunkInstance.values():
				if c.mesh_instance != null and c.mesh_instance.multimesh != null:
					total += int(c.mesh_instance.multimesh.visible_instance_count)
	return total


func test_restore_boot_draws_saved_entities_without_zoom() -> void:
	scene = await _boot()
	var sys = _sys(scene)
	sys.spawn_robot(Vector2i(40, 40) * GRID, 0)
	sys.spawn_box(Vector2i(42, 40) * GRID)
	var cam: Camera2D = scene.get_node("SWCamera2D")
	cam.set_view(Vector2(41 * GRID.x, 40 * GRID.y), Vector2(pow(1.1, -2), pow(1.1, -2)), -2)
	await wait_frames(2)
	scene.free()
	scene = null
	await wait_frames(1)
	scene = await _boot()
	assert_gt(_drawn(scene), 0, "恢复视野重开后没缩放就一个实体实例都没画")


func test_default_boot_draws_saved_entities_without_zoom() -> void:
	scene = await _boot()
	var sys = _sys(scene)
	sys.spawn_robot(Vector2i(2, 2) * GRID, 0)
	sys.spawn_box(Vector2i(4, 2) * GRID)
	await wait_frames(2)
	scene.free()
	scene = null
	await wait_frames(1)
	DirAccess.remove_absolute(VIEW_PATH)
	scene = await _boot()
	assert_gt(_drawn(scene), 0, "默认开局重开后没缩放就一个实体实例都没画")


func test_deferred_dirty_flush_when_view_arrives() -> void:
	scene = await _boot()
	var sys = _sys(scene)
	var lm: SWLayerManager = scene.get_node("SWLayerManager")
	var layer: SWEntityLayer = null
	for l in lm.layers:
		if l is SWEntityLayer:
			layer = l
	var far := Rect2(Vector2(40 * GRID.x - 64, 40 * GRID.y - 64), Vector2(512, 512))
	#烘焙层先按「还没有实体」烘好远处区块（开局视口先到、读档/落子在后）
	layer.on_view_rect_changed(far, Vector2.ZERO)
	await wait_frames(1)
	assert_eq(_drawn(scene), 0, "前提不成立：远处区块此时应当是空的")
	#实体系统的视口快照还停在原点：落子的 flush 把脏区块当离屏推迟
	sys._lod_view_rect = Rect2(0, 0, 256, 256)
	sys._lod_view_valid = true
	sys.spawn_robot(Vector2i(40, 40) * GRID, 0)
	assert_eq(_drawn(scene), 0, "前提不成立：离屏脏区块应当被推迟")
	#视口通知再来一次（平移/缩放回该区域）：烘焙层矩形没变不会重烘，
	#推迟的脏区块必须靠这次通知补刷，不能等下一次实体活动
	layer.on_view_rect_changed(far, Vector2.ZERO)
	#加载任务由 SWDrawManager._process 消化：headless 下 wait_frames 按物理帧驱动，
	#与渲染帧的相位没有保证，等 3 帧再断言（单帧断言在同进程跑多个用例时会偶发失败）
	await wait_frames(3)
	assert_gt(_drawn(scene), 0, "视口进视野后推迟的脏区块没补刷（要缩放才出来的根因）")