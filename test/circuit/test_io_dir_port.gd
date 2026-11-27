extends GutTest
# 接口「方向命名」的场景级用例（真实建造系统 + 真实放置队列）：
#   1. 新放的接口按**朝向的对置方向**自动命名：朝北 → output_south_N / input_south_N；
#   2. 同类型 + 同方向里按放置顺序从 0 连续编号，不同方向各排各的；
#   3. 删掉中间那个，后面的往前补（不留断号）；
#   4. 旋转接口 → 换到新方向的组里重新编号；
#   5. 系统名（clk / move / rotation / push / detect_*）不参与编号，旋转也不改名。
#
# 为什么用真实放置队列（on_hold_idle_builds）而不是直接 new 建筑：
# 编号是「放置完成后由建筑层统一重排」的，走别的路径测不到真正的重排。

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const IO_DIR := preload("res://domain/circuit/io/sw_io_dir.gd")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")

# 一片空地：本文件不读存档，直接用编号当格子
const BASE_CELL := Vector2i(800, 800)

var harness = null
var _build: SWBuildLayerSystem = null


func before_each() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)


func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null
	_build = null


func _boot() -> bool:
	await harness.boot_game()
	_build = harness.layer_manager.buildSystem
	assert_not_null(_build, "建造系统没接上")
	return _build != null


func _w(cell: Vector2i) -> Vector2i:
	return cell * SwDefine.GRID_SIZE


func _settle() -> void:
	var guard := 0
	while (_build.is_job_running() or not _build._place_jobs.is_empty()) and guard < 400:
		await get_tree().process_frame
		guard += 1
	await get_tree().process_frame


# 用真实放置队列放一个接口（rot = 0 上 / 1 右 / 2 下 / 3 左）
func _place(def: SWBuildDefine, cell: Vector2i, rot: int = 0) -> SWBuildItemDefine:
	_build.on_hold_idle_builds([SwDefine.SWBuildCreator(Vector2i.ZERO, def, rot)], [_w(cell)])
	await _settle()
	return harness.get_build(_w(cell))


func _name_at(cell: Vector2i) -> String:
	var b = harness.get_build(_w(cell))
	return "" if b == null else str(b.get("io_name"))


# ===== 1. 方向映射：朝北的接口向外/向内都是「南」 =====

func test_facing_maps_to_opposite_direction() -> void:
	assert_eq(IO_DIR.name_dir(0), 2, "朝北(N) 的接口名字方向是南(S)")
	assert_eq(IO_DIR.name_dir(1), 3, "朝东(E) 的名字方向是西(W)")
	assert_eq(IO_DIR.name_dir(2), 0, "朝南(S) 的名字方向是北(N)")
	assert_eq(IO_DIR.name_dir(3), 1, "朝西(W) 的名字方向是东(E)")
	assert_eq(IO_DIR.auto_name(true, 2, 0), "output_south_0")
	assert_eq(IO_DIR.auto_name(false, 0, 3), "input_north_3")
	var p: Dictionary = IO_DIR.parse("output_west_12")
	assert_eq(int(p.get("dir", -1)), 3, "解析方向")
	assert_eq(int(p.get("index", -1)), 12, "解析序号")
	assert_true(IO_DIR.is_system_name("move"), "move 是系统名")
	assert_true(IO_DIR.is_system_name("detect_res_3"), "detect_* 是系统名")
	assert_false(IO_DIR.is_system_name("output_south_0"), "方向名不是系统名")


# ===== 2. 同方向按放置顺序编号 =====

func test_same_direction_numbered_by_place_order() -> void:
	if not await _boot():
		return
	var a = await _place(OUT_DEF, BASE_CELL, 0)
	var b = await _place(OUT_DEF, BASE_CELL + Vector2i(2, 0), 0)
	var c = await _place(OUT_DEF, BASE_CELL + Vector2i(4, 0), 0)
	assert_not_null(a)
	assert_not_null(b)
	assert_not_null(c)
	assert_eq(_name_at(BASE_CELL), "output_south_0", "第一个朝北的输出是 _0")
	assert_eq(_name_at(BASE_CELL + Vector2i(2, 0)), "output_south_1", "第二个是 _1")
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "output_south_2", "第三个是 _2")


# ===== 3. 不同方向各排各的 =====

func test_different_directions_have_independent_counters() -> void:
	if not await _boot():
		return
	await _place(OUT_DEF, BASE_CELL, 0)                      # 朝北 -> south_0
	await _place(OUT_DEF, BASE_CELL + Vector2i(2, 0), 1)     # 朝东 -> west_0
	await _place(OUT_DEF, BASE_CELL + Vector2i(4, 0), 0)     # 朝北 -> south_1
	await _place(OUT_DEF, BASE_CELL + Vector2i(6, 0), 2)     # 朝南 -> north_0
	assert_eq(_name_at(BASE_CELL), "output_south_0")
	assert_eq(_name_at(BASE_CELL + Vector2i(2, 0)), "output_west_0", "朝东的单独从 0 开始")
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "output_south_1")
	assert_eq(_name_at(BASE_CELL + Vector2i(6, 0)), "output_north_0", "朝南的名字方向是北")


# ===== 4. 删中间 → 后面的往前补 =====

func test_delete_middle_reindexes_following() -> void:
	if not await _boot():
		return
	await _place(OUT_DEF, BASE_CELL, 0)
	await _place(OUT_DEF, BASE_CELL + Vector2i(2, 0), 0)
	await _place(OUT_DEF, BASE_CELL + Vector2i(4, 0), 0)
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "output_south_2", "删除前是 _2")

	#删掉中间那个（_1）。
	#右键拖拽的删除分两步：按住期间只标记离表，松手（on_erase_drag_ended）才做善后
	#（重建电路 + 清接口注册 + 重排编号），所以这里两步都要调
	_build.on_hold_remove_builds([_w(BASE_CELL + Vector2i(2, 0))])
	_build.on_erase_drag_ended()
	await _settle()
	assert_null(harness.get_build(_w(BASE_CELL + Vector2i(2, 0))), "中间那个没删掉")
	assert_eq(_build.io_output_arr.size(), 2, "删完注册表里应当只剩两个输出口")
	assert_eq(_name_at(BASE_CELL), "output_south_0", "第一个不动")
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "output_south_1",
			"删掉中间的之后，后面的要往前补成 _1")


# ===== 5. 旋转 → 换方向组重新编号 =====

func test_rotate_moves_to_new_direction_group() -> void:
	if not await _boot():
		return
	var a = await _place(OUT_DEF, BASE_CELL, 0)          # south_0
	await _place(OUT_DEF, BASE_CELL + Vector2i(2, 0), 0) # south_1
	assert_eq(_name_at(BASE_CELL), "output_south_0")

	# 把第一个转到朝东（rot 1）-> 名字方向变西，西这一组只有它 -> west_0
	assert_true(_build.rotate_port(a), "旋转接口失败")
	await _settle()
	assert_eq(_name_at(BASE_CELL), "output_west_0", "旋转后要换到新方向的组里")
	assert_eq(_name_at(BASE_CELL + Vector2i(2, 0)), "output_south_0",
			"原来 _1 的位置空出来之后，剩下的往前补成 _0")


# ===== 6. 系统名不参与编号，旋转也不改名 =====

func test_system_names_are_not_renumbered() -> void:
	if not await _boot():
		return
	var out = await _place(OUT_DEF, BASE_CELL, 0)
	var inb = await _place(IN_DEF, BASE_CELL + Vector2i(0, 2), 0)
	# 手动改成系统名（等价于玩家在下拉框里选 move / clk）
	out.set("io_name", "move")
	inb.set("io_name", "clk")
	_build.apply_port_name(out)
	_build.apply_port_name(inb)
	await _settle()
	assert_eq(_name_at(BASE_CELL), "move", "系统名不该被重排改成方向名")
	assert_eq(_name_at(BASE_CELL + Vector2i(0, 2)), "clk")

	# 旋转之后仍然是系统名（无方向性）
	assert_true(_build.rotate_port(out))
	await _settle()
	assert_eq(_name_at(BASE_CELL), "move", "旋转不改系统名（move 哪个方向都是 move）")

	# 再放一个朝北的输出：它应当拿到 output_south_0（move 那个不占编号）
	await _place(OUT_DEF, BASE_CELL + Vector2i(4, 0), 0)
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "output_south_0",
			"系统名不占方向编号")


# ===== 7. 输入接口同理：朝北 → input_south_N =====

func test_input_ports_use_same_rule() -> void:
	if not await _boot():
		return
	await _place(IN_DEF, BASE_CELL, 0)
	await _place(IN_DEF, BASE_CELL + Vector2i(2, 0), 0)
	await _place(IN_DEF, BASE_CELL + Vector2i(4, 0), 2) # 朝南 -> north
	assert_eq(_name_at(BASE_CELL), "input_south_0")
	assert_eq(_name_at(BASE_CELL + Vector2i(2, 0)), "input_south_1")
	assert_eq(_name_at(BASE_CELL + Vector2i(4, 0)), "input_north_0")
