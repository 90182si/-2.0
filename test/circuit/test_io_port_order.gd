extends GutTest
# 接口编号的「存档无关性」回归：
#   同类型 + 同方向的接口按 0、1、2… 连续编号，这个序号必须只由**摆放位置**决定，
#   不能由「元件被创建/读档的顺序」决定。
#   历史 bug：组内按注册表插入顺序编号 —— 手摆时等于放置顺序，读档时却是存档里的
#   区块/建筑顺序，于是「保存 → 关掉电路界面 → 重新打开」编号整体错位（用户反馈）。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd \
#         -gdir=res://test/circuit -gprefix test_io_port_order -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const SESSION := preload("res://core/manager/sw_session.gd")

const GRID: Vector2i = SwDefine.GRID_SIZE
const COL_X: int = 3
const ROW_Y: int = 5

var harness = null


func before_each() -> void:
	SESSION.reset()
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()


func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null


# 三个输出接口竖排同一列、端子都朝西（rot=3 → 名字方向 east），
# 只给几何、不给 io_name：名字完全交给自动编号
func _port_rows() -> Array:
	var out: Array = []
	for i in 3:
		out.append({
			"pos": {"x": COL_X * GRID.x, "y": (ROW_Y + i) * GRID.y},
			"def": "输出接口",
			"rot": 3,
			"state": {},
		})
	return out


func _names_by_pos(sys: SWBuildLayerSystem) -> Dictionary:
	var out: Dictionary = {}
	for build in sys.io_output_arr.keys():
		out[build.buildAxisPos] = str(build.get("io_name"))
	return out


# 同一份几何、不同的存储顺序加载两次：编号必须一模一样
func test_port_numbers_do_not_depend_on_load_order() -> void:
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	assert_not_null(sys, "建筑层系统要建起来")

	var rows: Array = _port_rows()
	harness.build_layer.load_save_data({"builds": rows})
	await get_tree().process_frame
	var first: Dictionary = _names_by_pos(sys)
	assert_eq(first.size(), 3, "三个输出接口都要登记进 io_output_arr")

	# 存档里的顺序是区块/建筑顺序，和玩家摆放顺序无关：这里整份倒过来再读一次
	var scrambled: Array = rows.duplicate()
	scrambled.reverse()
	harness.build_layer.load_save_data({"builds": scrambled})
	await get_tree().process_frame
	var second: Dictionary = _names_by_pos(sys)

	assert_eq(second, first, "读档顺序变了，接口编号不能跟着变")


# 竖排同列：从上到下 _0、_1、_2
func test_vertical_row_is_numbered_top_to_bottom() -> void:
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	harness.build_layer.load_save_data({"builds": _port_rows()})
	await get_tree().process_frame
	var names: Dictionary = _names_by_pos(sys)

	assert_eq(names.get(Vector2i(COL_X * GRID.x, ROW_Y * GRID.y), ""),
			"output_east_0", "最上面那个是 0")
	assert_eq(names.get(Vector2i(COL_X * GRID.x, (ROW_Y + 1) * GRID.y), ""),
			"output_east_1", "中间那个是 1")
	assert_eq(names.get(Vector2i(COL_X * GRID.x, (ROW_Y + 2) * GRID.y), ""),
			"output_east_2", "最下面那个是 2")


# 横排：从左到右 _0、_1、_2（端子朝南 rot=0 → 名字方向 south）
func test_horizontal_row_is_numbered_left_to_right() -> void:
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var row: Array = []
	for i in 3:
		row.append({
			"pos": {"x": (COL_X + i) * GRID.x, "y": ROW_Y * GRID.y},
			"def": "输出接口",
			"rot": 0,
			"state": {},
		})
	harness.build_layer.load_save_data({"builds": row})
	await get_tree().process_frame
	var names: Dictionary = _names_by_pos(sys)

	assert_eq(names.get(Vector2i(COL_X * GRID.x, ROW_Y * GRID.y), ""),
			"output_south_0", "最左边那个是 0")
	assert_eq(names.get(Vector2i((COL_X + 1) * GRID.x, ROW_Y * GRID.y), ""),
			"output_south_1", "中间那个是 1")
	assert_eq(names.get(Vector2i((COL_X + 2) * GRID.x, ROW_Y * GRID.y), ""),
			"output_south_2", "最右边那个是 2")


# 自下而上摆放（存档里带次序键）：读档后编号必须还是原来那套，不能被几何顺序改写
func test_saved_order_key_keeps_original_numbering() -> void:
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	# y 从上到下 5、6、7；玩家是自下而上放的 -> 最下面是 _0
	var rows: Array = []
	var names: Array[String] = ["output_east_2", "output_east_1", "output_east_0"]
	var orders: Array[int] = [12, 11, 10]
	for i in 3:
		rows.append({
			"pos": {"x": COL_X * GRID.x, "y": (ROW_Y + i) * GRID.y},
			"def": "输出接口",
			"rot": 3,
			"state": {"io_name": names[i], "order": orders[i]},
		})
	harness.build_layer.load_save_data({"builds": rows})
	await get_tree().process_frame
	var got: Dictionary = _names_by_pos(sys)

	assert_eq(got.get(Vector2i(COL_X * GRID.x, (ROW_Y + 2) * GRID.y), ""),
			"output_east_0", "最下面那个仍然是最先放的 0")
	assert_eq(got.get(Vector2i(COL_X * GRID.x, ROW_Y * GRID.y), ""),
			"output_east_2", "最上面那个仍然是 2")


# 旧存档没有 order 字段：从旧名字里的序号倒推次序键，升级后名字一个都不能变
func test_legacy_save_without_order_keeps_names() -> void:
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var rows: Array = []
	var names: Array[String] = ["output_east_2", "output_east_1", "output_east_0"]
	for i in 3:
		rows.append({
			"pos": {"x": COL_X * GRID.x, "y": (ROW_Y + i) * GRID.y},
			"def": "输出接口",
			"rot": 3,
			"state": {"io_name": names[i]},
		})
	harness.build_layer.load_save_data({"builds": rows})
	await get_tree().process_frame
	var got: Dictionary = _names_by_pos(sys)

	assert_eq(got.get(Vector2i(COL_X * GRID.x, (ROW_Y + 2) * GRID.y), ""),
			"output_east_0", "旧存档里的 output_east_0 不能因为升级被改名")
	assert_eq(got.get(Vector2i(COL_X * GRID.x, ROW_Y * GRID.y), ""),
			"output_east_2", "旧存档里的 output_east_2 也一样")