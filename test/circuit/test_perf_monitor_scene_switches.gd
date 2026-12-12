extends GutTest
# 性能面板开关的场景归属：分屏里左右两个面板各管各的场景。
# 需求（m04758）：
#   1/3. 垂直同步、异步加载 —— 只在机器人界面显示
#   2/4. 地图显示、建筑信息 —— 两侧各自显示、各自控制
#   5.   电线/非门跟随电平 —— 只在电路界面显示
#   6.   电路时钟 tick —— 两侧都显示（各控各的）
#   7.   打印电路输出 —— 已去掉
#   8.   电路界面单独显示时也能调 clk 刷新率（滑条两侧都显示）

const PERF_SCENE: String = "res://tools/perf/sw_performance_monitor.tscn"

func _spawn(entities: bool, split: bool) -> Node:
	var host := Node.new()
	add_child_autofree(host)
	var layer := Node.new()
	layer.name = "SWLayerManager"
	host.add_child(layer)
	var perf = load(PERF_SCENE).instantiate()
	host.add_child(perf)
	if split:
		perf.call("set_split_compact", true)
	perf.call("set_scene_kind", entities)
	perf.call("expandMonitor", true)
	return perf

func _has(perf: Node, node_name: String) -> bool:
	var n := perf.get_node_or_null("StatsContainer/StatsDisplay/" + node_name)
	return n != null and (n as CanvasItem).is_visible_in_tree()

func test_no_print_circuit_check() -> void:
	var perf = _spawn(true, false)
	var box := perf.get_node("StatsContainer/StatsDisplay")
	var found: bool = false
	for c in box.get_children():
		if c is CheckButton and (c as CheckButton).text == "打印电路输出":
			found = true
	assert_false(found, "「打印电路输出」应已去掉")
	await wait_frames(1)

func test_robot_side_shows_entity_switches() -> void:
	var perf = _spawn(true, false)
	await wait_frames(2)
	assert_true(_has(perf, "VsyncCheck"), "机器人界面应显示垂直同步")
	assert_true(_has(perf, "AsyncLoadCheck"), "机器人界面应显示异步加载")
	assert_true(_has(perf, "MapSwitch"), "机器人界面应显示地图显示")
	assert_true(_has(perf, "HoverInfoCheck"), "机器人界面应显示建筑信息")

func test_circuit_side_shows_its_own_switches() -> void:
	var perf = _spawn(false, true)
	await wait_frames(2)
	assert_true(_has(perf, "MapSwitch"), "电路界面应显示自己的地图显示")
	assert_true(_has(perf, "HoverInfoCheck"), "电路界面应显示自己的建筑信息")
	var follow := perf.get("_follow_check") as Control
	assert_not_null(follow, "跟随电平开关应存在")
	assert_true(follow.is_visible_in_tree(), "电路界面应显示电线/非门跟随电平")
	assert_false(_has(perf, "VsyncCheck"), "电路界面不该显示垂直同步")
	assert_false(_has(perf, "AsyncLoadCheck"), "电路界面不该显示异步加载")

func test_tick_check_on_both_sides() -> void:
	var robot = _spawn(true, false)
	await wait_frames(2)
	var tick_r := robot.get("_tick_check") as Control
	assert_not_null(tick_r, "机器人界面应有电路时钟 tick")
	assert_true(tick_r.is_visible_in_tree(), "机器人界面应显示电路时钟 tick")
	var circuit = _spawn(false, true)
	await wait_frames(2)
	var tick_c := circuit.get("_tick_check") as Control
	assert_not_null(tick_c, "电路界面应有电路时钟 tick")
	assert_true(tick_c.is_visible_in_tree(), "电路界面应显示电路时钟 tick")

func test_clock_hz_row_shown_when_scene_standalone() -> void:
	var robot = _spawn(true, false)
	await wait_frames(2)
	assert_true(_has(robot, "ClockHzRow"), "机器人界面应有 clk 滑条")
	# 单独打开的电路界面（非分屏）：滑条写的是它自己建筑层的 set_clock_hz，要能调
	var circuit = _spawn(false, false)
	await wait_frames(2)
	assert_true(_has(circuit, "ClockHzRow"), "电路界面单独显示时也要能调 clk")

# 分屏时电路那半边是**调试界面**：这条滑条读写它自己的调试刷新率（live_debug_hz，
# 与左侧机器人节拍无关）。高 clk 开分屏时界面跟不上子线程，就用它把右侧压到肉眼可读
func test_clock_hz_row_shown_on_split_circuit_side() -> void:
	var split_circuit = _spawn(false, true)
	await wait_frames(2)
	assert_true(_has(split_circuit, "ClockHzRow"), "分屏的电路半边应保留 clk 滑条（调调试刷新率）")
	# 同一分屏里机器人那半边照旧要有：它调的才是推进速度
	var split_robot = _spawn(true, true)
	await wait_frames(2)
	assert_true(_has(split_robot, "ClockHzRow"), "分屏的机器人半边仍应能调 clk")

func test_entity_only_entries_hidden_on_circuit_side() -> void:
	var circuit = _spawn(false, true)
	await wait_frames(2)
	var clear_btn := circuit.get("_clear_ents_btn") as Control
	assert_not_null(clear_btn)
	assert_false(clear_btn.is_visible_in_tree(), "电路界面不该有清空实体")
	var hz := circuit.get("_actual_hz_label") as Control
	assert_not_null(hz)
	assert_false(hz.is_visible_in_tree(), "电路界面不该有实际刷新率")

# 电路场景单独打开时必须自己声明归属（m06660 第 3 条）：
# 不声明时 _scene_has_entity_layer() 缺省 true ⇒ 跟随电平开关被当成机器人专有藏掉，
# clk 滑条也会误走机器人分支去找 SWRobotTick。
func test_logic_scene_declares_circuit_kind() -> void:
	var scene = load("res://scene/logic/sw_logic_scene.tscn").instantiate()
	add_child_autofree(scene)
	await wait_frames(2)
	var perf = scene.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(perf, "电路场景里应有性能面板")
	if perf == null:
		return
	assert_eq(perf.get("_scene_has_entities"), false,
			"电路场景不声明归属就会把自己判成机器人场景")
	var follow := perf.get("_follow_check") as Control
	assert_not_null(follow, "跟随电平开关应存在")
	assert_true(follow.is_visible_in_tree(), "电路场景单独显示时要能看到跟随电平开关")
	# 实际刷新率：电路场景也要看得到（建筑层自己统计），不再只属于机器人场景
	var hz := perf.get("_actual_hz_label") as Control
	assert_not_null(hz, "应有实际刷新率行")
	assert_true(hz.is_visible_in_tree(), "单独打开的电路界面应显示实际刷新率")
	var vsync = perf.get("vsync_check") as Control
	assert_not_null(vsync, "垂直同步开关应存在")
	assert_false(vsync.is_visible_in_tree(), "电路场景不该显示垂直同步")