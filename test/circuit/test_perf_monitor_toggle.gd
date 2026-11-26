extends GutTest
# 性能面板展开/收起：真机（机器人场景）上验证三件事
#   1) 启动默认就是展开的（不能只剩一个 → 按钮）
#   2) 收起后左上角留一颗可点的「→」（以前它排在整列最右边，被容器裁掉）
#   3) 再点能展开回来（以前点不回来）
# 这里不走 GUT 场景启动，直接实例化面板所在的整棵树，避免依赖主场景存档。

const PERF_SCENE: String = "res://performance/sw_performance_monitor.tscn"

func _make_host() -> Node:
	# 面板 _ready 里会 get_parent().get_node_or_null("SWLayerManager/...")，给个空壳就够
	var host := Node.new()
	add_child_autofree(host)
	return host

func _spawn(host: Node):
	var layer := Node.new()
	layer.name = "SWLayerManager"
	host.add_child(layer)
	var perf = load(PERF_SCENE).instantiate()
	host.add_child(perf)
	return perf

func test_default_expanded() -> void:
	var host := _make_host()
	var perf = _spawn(host)
	await wait_frames(2)
	assert_true(bool(perf.get("_expandMonitor")), "启动应默认展开")
	var sd: Control = perf.get_node("StatsContainer/StatsDisplay")
	assert_true(sd != null, "统计列应在")
	var btn: Button = perf.button
	assert_true(btn.is_visible_in_tree(), "展开态按钮应在")
	assert_eq(btn.text, "←", "展开态按钮应是收起箭头")

func test_collapse_leaves_clickable_button() -> void:
	var host := _make_host()
	var perf = _spawn(host)
	await wait_frames(2)
	var btn: Button = perf.button
	perf.call("_on_button_pressed")   # 收起
	await wait_frames(3)
	assert_false(bool(perf.get("_expandMonitor")), "应收起")
	assert_eq(btn.text, "→", "收起态按钮应是展开箭头")
	# 关键回归：按钮必须真的能看见、且在左上角那一小块里（以前被容器裁掉）
	assert_true(btn.is_visible_in_tree(), "收起态按钮必须可见（否则面板就「没了」）")
	var sc: Control = perf.get_node("StatsContainer")
	var sc_rect := sc.get_global_rect()
	var btn_rect := btn.get_global_rect()
	assert_true(sc_rect.encloses(btn_rect), "收起态按钮必须在面板矩形内：%s vs %s" % [btn_rect, sc_rect])
	assert_lt(sc_rect.size.x, 200.0, "收起态面板应是小块，不能留整列空白")

func test_expand_again_after_collapse() -> void:
	var host := _make_host()
	var perf = _spawn(host)
	await wait_frames(2)
	perf.call("_on_button_pressed")   # 收起
	await wait_frames(3)
	perf.call("_on_button_pressed")   # 再展开
	await wait_frames(3)
	assert_true(bool(perf.get("_expandMonitor")), "再点应展开回来")
	var sd: Control = perf.get_node("StatsContainer/StatsDisplay")
	assert_true(sd.visible, "展开后统计列应可见")
	var sc: Control = perf.get_node("StatsContainer")
	assert_gt(sc.size.y, 200.0, "展开后面板应恢复整列高度")
	# 按钮要挂回统计列最上面，不能留在容器上（否则排版会乱）
	var btn: Button = perf.button
	assert_eq(btn.get_parent(), sd, "展开后按钮应挂回统计列")
	assert_eq(btn.get_index(), 0, "展开后按钮应排在统计列第一个")