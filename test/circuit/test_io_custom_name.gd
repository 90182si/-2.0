extends GutTest
# 接口名称「自定义添加 / 删除」用例（清单单元 + 真实主场景面板）：
#   清单层：添加 / 删除 / 校验 / 去重 / 输入输出分列 / is_system_name 认自定义名 /
#           输出输入归类 / user:// 持久化往返 / reset。
#   面板层：名称面板有「添加」「删除」按钮 + 输入框；添加自定义名 → 进下拉 + 写回元件 +
#           经 apply_port_name 重排后保住 + 存档读档往返；删除自定义名 → 移出下拉 + 元件回自动名；
#           系统名不可删；非法名给反馈不改元件；输入接口同样可加。
#
# 自定义名清单是全局共享叠加层（SWIOCatalog），测试把 custom_store_path 指到临时文件
# 并 reset，避免污染真实 user://io_custom_names.json。
# 跑法：godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_io_custom_name.gd

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const IO_CATALOG := preload("res://domain/circuit/io/sw_io_name_catalog.gd")
const IODIR := preload("res://domain/circuit/io/sw_io_dir.gd")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")

const BASE_CELL := Vector2i(720, 720)
const OUT_CT: int = SwDefine.CircuitComponentType.EXTERNAL_OUTPUT
const IN_CT: int = SwDefine.CircuitComponentType.EXTERNAL_INPUT

var harness = null
var _build: SWBuildLayerSystem = null
var _hud: SWHudLayer = null

func before_each() -> void:
	IO_CATALOG.custom_store_path = "user://_test_io_custom_name.json"
	IO_CATALOG._custom_loaded = false
	IO_CATALOG.reset_custom_names()
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)

func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null
	_build = null
	_hud = null
	IO_CATALOG.custom_store_path = "user://io_custom_names.json"
	IO_CATALOG._custom_loaded = false

func _boot() -> bool:
	await harness.boot_game()
	var lm: SWLayerManager = harness.layer_manager
	_build = lm.buildSystem
	_hud = lm.hudLayer
	assert_not_null(_build, "建造系统没接上")
	assert_not_null(_hud, "HUD 层没接上")
	return _build != null and _hud != null

func _w(cell: Vector2i) -> Vector2i:
	return cell * SwDefine.GRID_SIZE

func _settle() -> void:
	var guard := 0
	while (_build.is_job_running() or not _build._place_jobs.is_empty()) and guard < 400:
		guard += 1
		await get_tree().process_frame
	assert_lt(guard, 399, "放置任务一直没跑完")

func _place(def: SWBuildDefine, cell: Vector2i) -> SWBuildItemDefine:
	_build.on_hold_idle_builds([SwDefine.SWBuildCreator(Vector2i.ZERO, def, 0)], [_w(cell)])
	await _settle()
	return harness.get_build(_w(cell))

# ===== 清单单元 =====

func test_add_and_list_custom_output() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "my_sig"), "添加自定义输出名失败")
	assert_true(IO_CATALOG.is_custom_name("my_sig"), "is_custom_name 没认出刚加的名")
	assert_true(IO_CATALOG.options_for(OUT_CT).has("my_sig"), "options_for 没含自定义名")
	assert_eq(IO_CATALOG.custom_names_for(OUT_CT), ["my_sig"], "custom_names_for 不对")
	var all := IO_CATALOG.all_output_names()
	assert_eq(all[all.size() - 1], "my_sig", "自定义名应排在基础系统名后面")

func test_input_output_lists_are_separate() -> void:
	assert_true(IO_CATALOG.add_custom_name(IN_CT, "my_in"))
	assert_true(IO_CATALOG.options_for(IN_CT).has("my_in"), "输入清单没含自定义输入名")
	assert_eq(IO_CATALOG.options_for(OUT_CT).find("my_in"), -1, "输入自定义名不该混进输出清单")

func test_validation_rejects_bad_names() -> void:
	assert_false(IO_CATALOG.is_valid_custom_name(""), "空名应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("output_x"), "output_ 前缀应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("input_x"), "input_ 前缀应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("has space"), "含空格应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("bad-dash"), "含连字符应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("clk"), "与系统输入名重复应非法")
	assert_false(IO_CATALOG.is_valid_custom_name("move"), "与系统输出名重复应非法")
	assert_true(IO_CATALOG.is_valid_custom_name("foo_1"), "字母数字下划线应合法")
	assert_false(IO_CATALOG.add_custom_name(OUT_CT, "bad name"), "非法名不该被添加")

func test_duplicate_rejected() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "dup"))
	assert_false(IO_CATALOG.add_custom_name(OUT_CT, "dup"), "重复添加应失败")
	assert_false(IO_CATALOG.is_valid_custom_name("dup"), "已存在的名应判非法")

func test_is_system_name_recognizes_custom() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "prot"))
	assert_true(IODIR.is_system_name("prot"), "自定义名应被 is_system_name 认出（才不被自动重排）")
	assert_false(IODIR.is_system_name("output_south_0"), "方向自动名不是系统名")
	assert_true(IODIR.is_system_name("move"), "基础系统名仍认得")

func test_output_input_classification() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "o_sig"))
	assert_true(IO_CATALOG.add_custom_name(IN_CT, "i_sig"))
	assert_true(IODIR.is_output_name("o_sig"), "自定义输出名应归输出类")
	assert_false(IODIR.is_input_name("o_sig"), "自定义输出名不该归输入类")
	assert_true(IODIR.is_input_name("i_sig"), "自定义输入名应归输入类")
	assert_false(IODIR.is_output_name("i_sig"), "自定义输入名不该归输出类")

func test_remove_custom() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "rm"))
	assert_true(IO_CATALOG.remove_custom_name(OUT_CT, "rm"), "删除自定义名失败")
	assert_false(IO_CATALOG.is_custom_name("rm"), "删除后仍认得")
	assert_eq(IO_CATALOG.options_for(OUT_CT).find("rm"), -1, "删除后下拉项还在")
	assert_false(IO_CATALOG.remove_custom_name(OUT_CT, "rm"), "重复删除应失败")
	assert_false(IO_CATALOG.remove_custom_name(OUT_CT, "move"), "系统名不可删")

func test_persistence_roundtrip() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "persist_o"))
	assert_true(IO_CATALOG.add_custom_name(IN_CT, "persist_i"))
	# 强制重新从磁盘加载（模拟重启）
	IO_CATALOG._custom_loaded = false
	assert_true(IO_CATALOG.is_custom_name("persist_o"), "重启后自定义输出名丢了")
	assert_true(IO_CATALOG.is_custom_name("persist_i"), "重启后自定义输入名丢了")
	assert_true(IO_CATALOG.options_for(OUT_CT).has("persist_o"))
	assert_true(IO_CATALOG.options_for(IN_CT).has("persist_i"))

func test_reset_clears() -> void:
	assert_true(IO_CATALOG.add_custom_name(OUT_CT, "x"))
	IO_CATALOG.reset_custom_names()
	assert_false(IO_CATALOG.is_custom_name("x"), "reset 后仍认得")
	assert_eq(IO_CATALOG.options_for(OUT_CT), IO_CATALOG.OUTPUT_NAMES, "reset 后应回到基础系统名")

# ===== 面板场景 =====

func test_panel_has_add_delete_controls() -> void:
	if not await _boot():
		return
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	assert_true(_hud.is_io_name_panel_visible())
	assert_not_null(_hud.get_io_add_button(), "面板上没有「添加」按钮")
	assert_not_null(_hud.get_io_delete_button(), "面板上没有「删除」按钮")
	assert_not_null(_hud.get_io_custom_edit(), "面板上没有自定义名输入框")

func test_add_custom_via_panel_assigns_and_preserves() -> void:
	if not await _boot():
		return
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	_hud.get_io_custom_edit().text = "my_out"
	_hud.get_io_add_button().pressed.emit()
	assert_eq(str(build.get("io_name")), "my_out", "添加后没把自定义名写回元件")
	assert_true(_hud.get_io_name_options().has("my_out"), "添加后下拉项没有自定义名")
	var idx: int = _hud.find_io_option_index("my_out")
	assert_gt(idx, 0, "下拉里找不到自定义名")
	assert_eq(_hud._io_option.selected, idx, "添加后下拉没定位到自定义名")
	# 再走一次建筑层重排：自定义名受保护，不能被覆盖成方向名
	_build.apply_port_name(build)
	assert_eq(str(build.get("io_name")), "my_out", "apply_port_name 重排把自定义名覆盖了")
	assert_eq(str(build.save_state().get("io_name", "")), "my_out", "自定义名没进 save_state")

func test_add_custom_survives_save_load() -> void:
	if not await _boot():
		return
	var pos := _w(BASE_CELL)
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(pos))
	_hud.get_io_custom_edit().text = "load_me"
	_hud.get_io_add_button().pressed.emit()
	assert_eq(str(build.get("io_name")), "load_me")
	_hud.hide_io_name_panel()
	var data := {
		"builds": [{
			"pos": {"x": pos.x, "y": pos.y},
			"def": OUT_DEF.buildName,
			"rot": 0,
			"state": build.save_state(),
		}],
	}
	_build.load_save_data(data)
	var reloaded = harness.get_build(pos)
	assert_not_null(reloaded, "读档后这一格没有元件")
	if reloaded == null:
		return
	assert_eq(str(reloaded.get("io_name")), "load_me", "读档把自定义名覆盖成了方向名")
	assert_true(_build.click_build_at(pos))
	assert_eq(_hud._io_option.selected, _hud.find_io_option_index("load_me"),
			"读档后下拉没定位到自定义名")

func test_delete_custom_via_panel() -> void:
	if not await _boot():
		return
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	_hud.get_io_custom_edit().text = "del_me"
	_hud.get_io_add_button().pressed.emit()
	assert_eq(str(build.get("io_name")), "del_me")
	# 添加后已选中 del_me，直接删
	_hud.get_io_delete_button().pressed.emit()
	assert_false(IO_CATALOG.is_custom_name("del_me"), "删除后清单里还有")
	assert_eq(_hud.get_io_name_options().find("del_me"), -1, "删除后下拉项还在")
	assert_eq(str(build.get("io_name")), "output_south_0", "删掉正在用的名后元件应回自动名")
	assert_eq(_hud._io_option.selected, 0, "回自动名后下拉应定位到第 0 项")

func test_system_name_not_deletable() -> void:
	if not await _boot():
		return
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	var move_idx: int = _hud.find_io_option_index("move")
	_hud._io_option.select(move_idx)
	_hud._io_option.item_selected.emit(move_idx)
	assert_eq(str(build.get("io_name")), "move")
	_hud.get_io_delete_button().pressed.emit()
	assert_true(IO_CATALOG.options_for(OUT_CT).has("move"), "系统名 move 被删掉了")
	assert_eq(str(build.get("io_name")), "move", "删系统名不该改动元件")
	assert_true(_hud.get_io_custom_msg().text.contains("不可删"), "没给「系统名不可删」反馈")

func test_invalid_name_shows_msg_and_keeps_build() -> void:
	if not await _boot():
		return
	var build = await _place(OUT_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	var before := str(build.get("io_name"))
	_hud.get_io_custom_edit().text = "bad name"
	_hud.get_io_add_button().pressed.emit()
	assert_eq(str(build.get("io_name")), before, "非法名不该改动元件")
	assert_eq(_hud.get_io_name_options().find("bad name"), -1, "非法名不该进下拉")
	assert_true(_hud.get_io_custom_msg().text.contains("无效"), "没给非法名反馈")

func test_input_port_custom_name() -> void:
	if not await _boot():
		return
	var build = await _place(IN_DEF, BASE_CELL)
	assert_not_null(build)
	assert_true(_build.click_build_at(_w(BASE_CELL)))
	_hud.get_io_custom_edit().text = "my_in"
	_hud.get_io_add_button().pressed.emit()
	assert_eq(str(build.get("io_name")), "my_in", "输入接口添加自定义名没写回")
	assert_true(IO_CATALOG.options_for(IN_CT).has("my_in"), "输入清单没含自定义名")
	assert_eq(IO_CATALOG.options_for(OUT_CT).find("my_in"), -1, "输入自定义名混进了输出清单")
	_build.apply_port_name(build)
	assert_eq(str(build.get("io_name")), "my_in", "输入接口自定义名被重排覆盖")