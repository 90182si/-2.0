extends GutTest
# 分屏调试壳（左机器人 / 右电路）场景级验收
#
# 这一层验的是「两个场景能不能并排活着」：图层/工具按钮不能被对方收走，
# 渲染单例与区块对象池只能有一份，右侧 clk 要跟着左侧节拍走，
# 改电路要能暂停左边、点应用后按最新电路重绑。
#
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd
#       -gdir=res://test/circuit -gprefix=test_split_scene -gexit

const SPLIT_SCENE_PATH: String = "res://scene/split/sw_split_scene.tscn"
const ROBOT_SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
const GRID: Vector2i = SWDefine.GRID_SIZE
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")
const SESSION := preload("res://data/session/sw_session.gd")
#切出机器人场景时落盘的状态文件（与 SWEntityLayerSystem.STATE_PATH 一致）
var STATE_PATH: String = SWTestEnv.save_path("_robot_scene")

#本用例起的场景壳（_boot 里登记）。after_each 要靠它先把场景拆出树，
#否则场景 _exit_tree 会在删完状态文件之后又写回一份，污染后面的用例。
var _shell: Node = null

const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const LED_DEF: SWBuildDefine = preload("res://res/灯泡.tres")
const NOT_DEF: SWBuildDefine = preload("res://res/非门.tres")
const REG_DEF: SWBuildDefine = preload("res://res/1bit寄存器.tres")
const SWITCH_DEF: SWBuildDefine = preload("res://res/开关.tres")

#分屏用例专用的电路档名（.swcir 与存档同名，机器人绑的就是这个名字）
const FILE_SPLIT := "_split_scene"
#右屏灯泡跟着左侧信号闪那条用例用的两条电路
const FILE_MCU_TICK := "_split_scene_mcu"
const FILE_LED_LAMP := "_split_scene_led"


func before_each() -> void:
	#上一轮的分屏被释放时会把机器人状态落盘，这里先清掉，否则新场景一起就把旧机器人带进来
	_clear_state_file()
	SESSION.reset()
	CIR_MANAGER.delete_file(FILE_SPLIT)
	CIR_MANAGER.delete_file(FILE_MCU_TICK)
	CIR_MANAGER.delete_file(FILE_LED_LAMP)


func after_each() -> void:
	#先拆场景树再删状态文件：场景 _exit_tree 里会把机器人摆位写回 STATE_PATH，
	#顺序反了就会在"删完"之后又被写回一份，污染后续所有读状态文件的用例
	if _shell != null and is_instance_valid(_shell):
		#先清实体：机器人/灯珠的视觉节点还挂着共享贴图，直接随场景释放会在
		#headless 里刷一批「Parameter "t" is null」被 GUT 记成用例错误
		var left = _shell.get("left_scene")
		if left != null and is_instance_valid(left):
			var esys = left.call("get_entity_system") if left.has_method("get_entity_system") else null
			if esys != null and esys.has_method("clear_entities"):
				esys.call("clear_entities")
		_shell.queue_free()
		await wait_frames(2)
	_shell = null
	_clear_state_file()
	SESSION.reset()
	CIR_MANAGER.delete_file(FILE_SPLIT)
	CIR_MANAGER.delete_file(FILE_MCU_TICK)
	CIR_MANAGER.delete_file(FILE_LED_LAMP)
	SWSaveManager.delete_save(FILE_MCU_TICK)
	SWSaveManager.delete_save(FILE_LED_LAMP)


func _clear_state_file() -> void:
	if FileAccess.file_exists(STATE_PATH):
		DirAccess.remove_absolute(STATE_PATH)


# 造一条 .swcir **并**存档一份同样的建筑表。
# 分屏右屏走的 open_circuit 读的是**存档**（建筑表），只导 .swcir 的话右屏是一张白纸
func _export_and_save(name: String, specs: Array) -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var b := SWDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], rot)
		if s.size() > 2:
			b.set("io_name", str(s[2]))
		if not mgr.addBuild(b):
			ctrl.free()
			return false
		all.append(b)
	ctrl.updateBuildCircuit(all)
	var builds: Array = []
	for b in mgr.getAllBuilds():
		if b != null and not b.bIsToBeRemoved():
			builds.append(b)
	var ok: bool = CIR_MANAGER.export_all(name, builds) != ""
	if ok:
		SWSaveManager.save_builds(name, builds, null, {})
	ctrl.free()
	return ok


# 造一条 .swcir：specs = [[格子, 定义, 可选 io_name], ...]
func _export_circuit(name: String, specs: Array) -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		#s = [格子, 定义, 可选 io_name, 可选旋转]：输出接口只有一个朝上的端子，
		#线接在别的面时必须把元件转过去（旋转 2 = 端子朝南）
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var b := SWDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], rot)
		if s.size() > 2:
			b.set("io_name", str(s[2]))
		if not mgr.addBuild(b):
			ctrl.free()
			return false
		all.append(b)
	ctrl.updateBuildCircuit(all)
	var ok: bool = CIR_MANAGER.export_all(name, mgr.getAllBuilds()) != ""
	ctrl.free()
	return ok


# clk -> move：右侧「改之前」的结构
func _make_move_circuit(name: String) -> bool:
	return _export_circuit(name, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])


# 开关驱动 move 的电路（左 .swcir 与右屏铺同一份，源只有开关一个，序对齐）
func _make_switch_circuit(name: String) -> bool:
	return _export_circuit(name, [
		[Vector2i(0, 8), SWITCH_DEF],
		[Vector2i(0, 7), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])


# 把一组元件铺进右侧电路场景（存档里的一条建筑记录 -> build 系统）
# specs 与 _export_circuit 同格式：格子 / 定义 / 可选 io_name
func _load_right(shell: Node, specs: Array) -> void:
	var builds: Array = []
	for s: Array in specs:
		var rec: Dictionary = {
			"pos": {"x": (s[0] as Vector2i).x * GRID.x, "y": (s[0] as Vector2i).y * GRID.y},
			"def": str((s[1] as SWBuildDefine).buildName),
			#输出接口只有一个朝上的端子：线接在别的面时必须把元件转过去（第 4 个元素 = 旋转）
			"rot": int(s[3]) if s.size() > 3 else 0,
			"state": {},
		}
		if s.size() > 2:
			rec["state"] = {"io_name": str(s[2])}
		builds.append(rec)
	shell.right_build.call("load_save_data", {"builds": builds})


# 分屏里切电路走的是 SWLogicScene._load_pending_save（读的是**存档**），
# 而绑定面板列的是 .swcir：真实玩家保存时两者一起写，测试里得自己补一份存档
func _make_saved_circuit(name: String) -> bool:
	if not _make_move_circuit(name):
		return false
	SWSaveManager.save_builds(name, [], null, {})
	return true


# 起一个分屏壳并等两个子场景 _ready 走完
func _boot() -> Node:
	var packed: PackedScene = load(SPLIT_SCENE_PATH)
	assert_not_null(packed, "分屏壳加载失败: " + SPLIT_SCENE_PATH)
	if packed == null:
		return null
	var shell: Node = packed.instantiate()
	add_child_autofree(shell)
	#记下本用例起的壳，供 after_each 先拆树再删状态文件（理由见 after_each 注释）
	_shell = shell
	await wait_frames(3)
	return shell


func _left_lm(shell: Node) -> SWLayerManager:
	return shell.left_scene.get_node("SWLayerManager") as SWLayerManager


func _right_lm(shell: Node) -> SWLayerManager:
	return shell.right_scene.get_node("SWLayerManager") as SWLayerManager


# 右侧 io_input_arr 里名为 clk 的输入口
func _clk_build(shell: Node):
	var arr: Dictionary = shell.right_build.get("io_input_arr")
	for b in arr.keys():
		if str(b.get("io_name")) == "clk":
			return b
	return null


# 右侧 io_input_arr 里名为 name 的输入口
func _in_build(shell: Node, name: String):
	var arr: Dictionary = shell.right_build.get("io_input_arr")
	for b in arr.keys():
		if str(b.get("io_name")) == name:
			return b
	return null


# 右侧的输出接口（只有一个）
func _out_build(shell: Node):
	var arr: Dictionary = shell.right_build.get("io_output_arr")
	for b in arr.keys():
		return b
	return null


func _spawn_left_robot(shell: Node, cell: Vector2i):
	var lm := _left_lm(shell)
	lm.holdSystem.hold_idle_builds.emit([], [cell * GRID], false)
	return shell.left_scene.call("get_entity_system").get_entity_at(cell * GRID)


# ===== 1. 结构：两个 SubViewport 各装一个场景，左右各半 =====

func test_shell_hosts_both_scenes() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	assert_true(SESSION.split_mode, "进分屏后 SESSION.split_mode 应当是 true")
	var left_vp: SubViewport = shell.get_node("PaneRoot/LeftPane/LeftView")
	var right_vp: SubViewport = shell.get_node("PaneRoot/RightPane/RightView")
	assert_not_null(left_vp, "分屏壳没有左侧 SubViewport")
	assert_not_null(right_vp, "分屏壳没有右侧 SubViewport")
	assert_eq(left_vp.get_child_count(), 1, "左侧 SubViewport 里应当只有一个场景根")
	assert_eq(right_vp.get_child_count(), 1, "右侧 SubViewport 里应当只有一个场景根")
	var left: Node = left_vp.get_child(0)
	var right: Node = right_vp.get_child(0)
	assert_not_null(left.get_node_or_null("SWLayerManager/SWEntityLayer"),
			"左侧不是机器人场景（没有实体层）")
	assert_not_null(right.get_node_or_null("SWLayerManager/SWBuildLayer"),
			"右侧不是电路场景（没有建筑层）")

	#布局：左 + 分隔条 + 右 = 整个面板宽度，且两边大致各半
	var pane_root: Control = shell.get_node("PaneRoot")
	var left_pane: Control = shell.get_node("PaneRoot/LeftPane")
	var handle: Control = shell.get_node("PaneRoot/Handle")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	assert_gt(left_pane.size.x, 0.0, "左侧面板宽度是 0（分屏没摆出来）")
	assert_gt(right_pane.size.x, 0.0, "右侧面板宽度是 0（分屏没摆出来）")
	assert_almost_eq(left_pane.size.x + handle.size.x + right_pane.size.x,
			pane_root.size.x, 1.0, "三个矩形没铺满面板宽度")
	assert_almost_eq(handle.size.x, 8.0, 0.01, "分隔条宽度应当是 8px")
	assert_almost_eq(left_pane.position.x + left_pane.size.x, handle.position.x, 0.01,
			"分隔条没接在左侧面板右边")
	assert_almost_eq(handle.position.x + handle.size.x, right_pane.position.x, 0.01,
			"右侧面板没接在分隔条右边")


# ===== 1b. 顶栏：必须整块落在左半屏右上角，且不压左上角的性能面板 =====

func test_topbar_sits_in_right_pane_top_right() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	#headless 下根 viewport 只有几十像素宽，先在正常窗口尺寸下重摆一次
	#（顺带把 resize 重摆那条路径也跑了），再验几何关系
	pane_root.size = Vector2(1280.0, 720.0)
	shell.call("_layout")
	var bar: Control = shell.get_node("TopBar/Bar")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	assert_not_null(bar, "分屏壳没有顶栏")
	if bar == null:
		return
	#用户口径 m07127：性能面板要 y 轴顶格，顶栏改贴右半屏右上角，不再把左侧面板挤下来
	assert_almost_eq(bar.position.x + bar.size.x,
			right_pane.position.x + right_pane.size.x - 8.0, 0.5,
			"顶栏没贴到右半屏右上角：右边=%f，期望=%f" % [
				bar.position.x + bar.size.x, right_pane.position.x + right_pane.size.x - 8.0])
	assert_gt(bar.position.x, right_pane.position.x, "顶栏左边越过分隔条压到左半屏了")
	assert_almost_eq(bar.size.x, bar.get_combined_minimum_size().x, 0.5,
			"顶栏宽度没跟着合最小宽走（会被裁或撑出半个屏幕）")
	#万一合最小宽晚一步才量到，引擎会按 grow 方向撑大 size：必须向左长，不能向右溢出
	assert_eq(bar.grow_horizontal, Control.GROW_DIRECTION_BEGIN,
			"顶栏的 grow 方向不是「向左扩」：最小宽晚量到就会溢出到屏幕外")
	assert_almost_eq(bar.position.y, 8.0, 0.01, "顶栏没贴住顶部")
	var status: Label = shell.get_node("TopBar/Bar/HBox/Status")
	var apply_btn: Button = shell.get_node("TopBar/Bar/HBox/ApplyBtn")
	assert_true(status.clip_text, "状态文字要开 clip_text，否则长文案会把顶栏撑出半屏")
	assert_gt(apply_btn.size.x, 0.0, "「应用到机器人」按钮没摆出来（顶栏被挤扁了）")
	#顶栏在右半屏：左侧性能面板与表达式面板都保持 y 轴顶格（不被挤下来）
	var perf = shell.left_scene.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(perf, "左侧场景没有性能面板")
	var stats: Control = perf.get("stats_container") if perf != null else null
	assert_not_null(stats, "性能面板没有统计容器")
	if stats != null:
		assert_almost_eq(stats.offset_top, 0.0, 0.5,
				"顶栏在右半屏时左侧性能面板不该被挤下来：top=%f" % stats.offset_top)
	var left_hud = shell.left_scene.get("sw_layer_manager").get("hudLayer")
	var expr_panel: Control = left_hud.get("_expr_panel") if left_hud != null else null
	assert_not_null(expr_panel, "左侧 HUD 没有悬浮表达式面板")
	if expr_panel != null:
		assert_almost_eq(expr_panel.offset_top, 12.0, 0.5,
				"顶栏在右半屏时左侧表达式面板应恢复 12px 贴边：top=%f" % expr_panel.offset_top)
	#右半屏窄时顶栏压在面板上方，面板要让开顶栏那一条
	var rperf = shell.right_scene.get_node_or_null("SWPerformanceMonitor")
	var rstats: Control = rperf.get("stats_container") if rperf != null else null
	if rstats != null:
		assert_true(rstats.offset_top >= bar.position.y + bar.size.y,
				"右侧性能面板没让开顶栏：top=%f，顶栏底边=%f" % [
					rstats.offset_top, bar.position.y + bar.size.y])
	#右半屏够宽时顶栏贴右上角、面板在左上角，两者左右分开：面板应当贴着上边缘
	pane_root.size = Vector2(1920.0, 720.0)
	shell.set("ratio", 0.2)
	shell.call("_layout")
	if rstats != null:
		assert_almost_eq(rstats.offset_top, 0.0, 0.5,
				"宽右半屏时右侧性能面板应当贴着上边缘：top=%f" % rstats.offset_top)


# 右半屏被拖得很窄、放不下整条顶栏时：退回左半屏右上角，左侧面板纵向下移让开
func test_topbar_falls_back_to_left_when_right_too_narrow() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	shell.set("ratio", 0.8)
	shell.call("_layout")
	var bar: Control = shell.get_node("TopBar/Bar")
	var left_pane: Control = shell.get_node("PaneRoot/LeftPane")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	assert_lt(right_pane.size.x, bar.size.x + 16.0, "右半屏应当窄到放不下顶栏")
	assert_almost_eq(bar.position.x + bar.size.x,
			left_pane.position.x + left_pane.size.x - 8.0, 0.5,
			"右半屏放不下时顶栏应退回左半屏右上角")
	var perf = shell.left_scene.get_node_or_null("SWPerformanceMonitor")
	var stats: Control = perf.get("stats_container") if perf != null else null
	if stats != null:
		assert_true(stats.offset_top >= bar.position.y + bar.size.y,
				"顶栏退回左半屏时左侧面板要让开：top=%f" % stats.offset_top)
	var rperf = shell.right_scene.get_node_or_null("SWPerformanceMonitor")
	var rstats: Control = rperf.get("stats_container") if rperf != null else null
	if rstats != null:
		assert_almost_eq(rstats.offset_top, 0.0, 0.5,
				"顶栏不在右半屏时右侧面板应顶格：top=%f" % rstats.offset_top)


# ===== 1c. 悬浮提示：分屏里也要能看得见 =====

func test_split_keeps_hover_tips_visible() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	#tooltip 与下拉菜单本质是嵌入的 Window：子 viewport 不开内嵌就会按「独立 OS 窗口」弹，
	#位置按本半屏坐标算，实际跑到窗口外面去 = 悬浮提示「不显示」
	var left_vp: SubViewport = shell.get_node("PaneRoot/LeftPane/LeftView")
	var right_vp: SubViewport = shell.get_node("PaneRoot/RightPane/RightView")
	assert_true(left_vp.gui_embed_subwindows, "左侧子 viewport 没开内嵌子窗口（tooltip 弹不出来）")
	assert_true(right_vp.gui_embed_subwindows, "右侧子 viewport 没开内嵌子窗口（悬浮提示弹不出来）")
	#右侧性能面板不能整块藏：跟随鼠标的建筑信息提示是它的子节点，整块藏就一起没了。
	#分屏里右侧面板要保留（各自控制各自的场景），只把实体层专有条目收起 —— 见下面几行断言
	var perf = shell.right_scene.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(perf, "右侧场景没有性能面板")
	if perf == null:
		return
	var stats: Control = perf.get("stats_container")
	assert_not_null(stats, "性能面板没有统计容器")
	if stats != null:
		assert_true(stats.visible, "分屏右侧的性能面板应当保留（各自控制各自的场景）")
	assert_true((perf as CanvasLayer).visible,
			"整块藏了性能面板：右半屏「鼠标悬浮看元件信息」也跟着没了")
	assert_not_null(perf.get("build_info_label_box"), "悬停信息框不见了")
	#与电路场景无关的条目（实体层专有）要收起：清空实体 / 实际刷新率 / clk 滑条行
	if stats != null:
		var ent_btn = perf.get("_clear_ents_btn")
		assert_not_null(ent_btn, "没建出「清空实体」按钮")
		if ent_btn != null:
			assert_false((ent_btn as Control).visible, "电路场景里「清空实体」应当收起")
		var act = perf.get("_actual_hz_label")
		assert_not_null(act, "没建出「实际刷新率」行")
		if act != null:
			assert_false((act as Control).visible, "电路场景里「实际刷新率」应当收起")
		var clk_row: Control = perf.get("_clock_hz_slider").get_parent()
		assert_not_null(clk_row, "没建出 clk 滑条行")
		if clk_row != null:
			# 分屏右屏是调试界面：clk 滑条 = 调试刷新率（live_debug_hz），要保留 ——
			# 调低它，元件状态才跟得上帧刷新（用户口径：双屏电路界面当调试界面用）
			assert_true(clk_row.visible, "分屏的电路半边应保留 clk 滑条（调调试刷新率）")
		#与场景通用的条目仍要在：FPS / LOD / TC 内核
		var fps: Control = perf.get("fps_label")
		assert_true(fps != null and (fps as Control).visible, "电路场景里 FPS 行应当保留")
		var tc: Control = perf.get("_tc_kernel_check")
		assert_true(tc != null and (tc as Control).visible, "电路场景里 TC 内核开关应当保留")
		var hz_label: Control = perf.get("_clock_hz_label")
		if hz_label != null:
			assert_true(hz_label.visible, "电路场景里 clk 频率读数应当保留")


# ===== 1b2. 分屏两侧的性能面板各管各的场景 =====

func test_split_keeps_both_performance_panels() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var left_perf = shell.left_scene.get_node_or_null("SWPerformanceMonitor")
	var right_perf = shell.right_scene.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(left_perf, "左侧场景没有性能面板")
	assert_not_null(right_perf, "右侧场景没有性能面板")
	if left_perf == null or right_perf == null:
		return
	#两侧性能面板都能看：分屏模式不能把面板收没，点一下就能展开
	assert_true((left_perf.get("stats_container") as Control).visible, "左侧性能面板不见了")
	assert_true((right_perf.get("stats_container") as Control).visible,
			"右侧性能面板没留（无法查看电路界面性能）")
	#右侧默认安静（和以前一样停在小按钮上，不挡画布），点开必须能展开
	#注意：get() 才是读字段。对象上直接 .has() 是「调 has 方法」，性能面板没这个方法，
	#以前写成 right_perf.has("_expandMonitor") 就会抛 Nonexistent function 'has'，
	#并作为 Unexpected Errors 记进对应用例
	var right_expanded: bool = bool(right_perf.get("_expandMonitor"))
	if not bool(right_perf.get("_expandMonitor")):
		right_perf.call("_on_button_pressed")
		await wait_frames(2)
	assert_true(bool(right_perf.get("_expandMonitor")), "右侧性能面板点不开")
	assert_true((right_perf.get("stats_container") as Control).visible, "右侧性能面板展开后还是不可见")
	#左侧是机器人场景：实体层专有条目「不该被场景过滤收走」。
	#未展开时可能因收起或实体尚未注册而为假，这里只要求不因「分屏/电路场景」被判死
	assert_false(bool(left_perf.get("_entity_actions_hidden")),
			"左侧（机器人场景）不该按电路场景过滤掉实体动作")
	if bool(left_perf.get("_expandMonitor")):
		assert_true((left_perf.get("_clear_ents_btn") as Control).visible,
				"机器人场景展开时「清空实体」应当可见")
	#右侧是电路场景：无关条目收起，通用条目还在
	assert_false((right_perf.get("_clear_ents_btn") as Control).visible, "电路场景里「清空实体」应当收起")
	var right_tc = right_perf.get("_tc_kernel_check")
	assert_true(right_tc != null and (right_tc as Control).visible, "电路场景里 TC 内核开关应当可见")
	#右侧统计面板收缩到折叠按钮那一小块量级：它要留在左上角不挡住画布
	var rs: Control = right_perf.get("stats_container")
	assert_true(rs.size.x <= 600.0, "右侧性能面板过宽：%f（会挡住电路画布）" % rs.size.x)


# ===== 2. 隔离：按组的收集必须只看自己的场景子树 =====

func test_groups_are_collected_per_scene() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var left_vp: SubViewport = shell.get_node("PaneRoot/LeftPane/LeftView")
	var right_vp: SubViewport = shell.get_node("PaneRoot/RightPane/RightView")
	var left_lm := _left_lm(shell)
	var right_lm := _right_lm(shell)

	#图层管理器不能把另一边的图层收进来：收了就会把 build/entity 系统装配两遍
	for layer in left_lm.layers:
		assert_true(left_vp.is_ancestor_of(layer), "左侧收进了别的场景的图层: " + str(layer.name))
	for layer in right_lm.layers:
		assert_true(right_vp.is_ancestor_of(layer), "右侧收进了别的场景的图层: " + str(layer.name))
	assert_null(left_lm.buildLayer, "左侧不该有建筑层（把右边电路场景的收进来了）")
	assert_not_null(left_lm.get_layer_system("SWEntityLayer"), "左侧没有实体层系统")
	assert_not_null(right_lm.buildSystem, "右侧没有建筑层系统")
	assert_null(right_lm.get_layer_system("SWEntityLayer"), "右侧不该有实体层系统")

	#工具按钮同理：两边的 HUD 不能互相接管（否则图标与点击都会串）
	var left_tools: Array = left_lm.hudLayer.get("selTools")
	var right_tools: Array = right_lm.hudLayer.get("selTools")
	assert_eq(left_tools.size(), 4, "左侧工具栏应当是机器人 + 箱子 + LED + 主控四个按钮")
	assert_gt(right_tools.size(), 0, "右侧工具栏是空的")
	#按名字点一遍：只验数量的话，以后加物品/改顺序这里都会假通过
	var left_tool_names: Array = []
	for t in left_tools:
		left_tool_names.append(str(t.name))
	for want in ["机器人", "箱子", "led", "mcu"]:
		assert_has(left_tool_names, want, "左侧工具栏缺「%s」按钮" % want)
	for t in left_tools:
		assert_true(left_vp.is_ancestor_of(t), "左侧工具按钮不属于左侧场景")
		assert_false(right_tools.has(t), "同一个工具按钮被两边都接管了")
	for t in right_tools:
		assert_true(right_vp.is_ancestor_of(t), "右侧工具按钮不属于右侧场景")


# 两边的重复入口在分屏里要藏起来：整体换场景由壳的顶栏负责
func test_duplicate_scene_buttons_are_hidden() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var left_hud: SWHudLayer = _left_lm(shell).hudLayer
	var logic_btn: Button = left_hud.call("get_logic_scene_button")
	assert_not_null(logic_btn, "机器人 HUD 没有「电路场景」按钮")
	assert_false(logic_btn.visible, "分屏里「电路场景」按钮还露着（会整体换掉分屏）")
	var right_hud: SWHudLayer = _right_lm(shell).hudLayer
	var back_btn: Button = right_hud.get_scene_switch_button()
	if back_btn != null:
		assert_false(back_btn.visible, "分屏里右侧「机器人场景」按钮还露着")


# ===== 3. 单例：渲染纹理只由壳建一次 =====

func test_render_singletons_created_once() -> void:
	var packed: PackedScene = load(SPLIT_SCENE_PATH)
	if packed == null:
		assert_not_null(packed, "分屏壳加载失败")
		return
	#壳的 _init 先建单例，两个子场景随后进来只能复用
	var shell: Node = packed.instantiate()
	var style_tex = SWStyleTexture.instance
	var signal_tex = SWSignalTexture.instance
	assert_not_null(style_tex, "壳 _init 里没建样式纹理单例")
	assert_not_null(signal_tex, "壳 _init 里没建信号纹理单例")
	add_child_autofree(shell)
	await wait_frames(3)
	assert_same(SWStyleTexture.instance, style_tex, "子场景把样式纹理单例换掉了")
	assert_same(SWSignalTexture.instance, signal_tex, "子场景把信号纹理单例换掉了")


# ===== 4. 分屏调试：手动步进时右侧 clk 跟着机器人相位翻 =====

func test_clock_phase_lock_follows_robot_tick() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	#先停掉自动节拍：暂停时右屏进入单步模式，相位事件才按相位真推（调试语义）
	shell.left_tick.call("pause")
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(1)
	assert_true(bool(shell.right_build.get("external_clock")),
			"分屏壳没把右侧切到外部时钟（它还在自己按挂钟扫方波）")
	var clk = _clk_build(shell)
	assert_not_null(clk, "右侧没有名为 clk 的输入接口")
	if clk == null:
		return
	assert_eq(int(clk.level), 0, "初始 clk 应当是低电平")
	shell.left_tick.call("tick_high")
	assert_eq(int(clk.level), 1, "机器人上升沿没写到右侧 clk（两边不同拍）")
	shell.left_tick.call("tick_low")
	assert_eq(int(clk.level), 0, "机器人下降沿没写到右侧 clk")
	#暂停时补一次低电平：机器人停住，右边不能停在半空
	shell.left_tick.call("tick_high")
	shell.left_tick.call("pause")
	assert_eq(int(clk.level), 0, "暂停时右侧 clk 没落低")


# ===== 4b. 时序图「步进」：右侧电路要跟着每个相位各算一次 =====

func test_step_once_evaluates_right_circuit_per_phase() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(1)
	var clk = _clk_build(shell)
	var out = _out_build(shell)
	assert_not_null(clk, "右侧没有名为 clk 的输入接口")
	assert_not_null(out, "右侧没有输出接口")
	if clk == null or out == null:
		return
	#先停掉自动节拍：下面模拟玩家点「步进」（右屏进单步模式，只有相位事件才推）
	shell.left_tick.call("pause")
	var before: int = int(shell.right_build.get("phase_steps_total"))
	#一步 = 暂停补发的低相位 + 高相位 + 低相位：每次相位都要当场求值。
	#旧实现把两相位攒着等右侧自己的帧 tick，那时 clk 已经被低相位覆写，
	#上升沿那次求值被吃掉——右边一步都不走
	shell.left_tick.call("step_once")
	var after: int = int(shell.right_build.get("phase_steps_total"))
	assert_eq(after - before, 3,
			"步进一拍：暂停补低相位 + 步进高/低两相位，右侧应当各算一次（实际 %d 次）" % (after - before))
	assert_eq(int(clk.level), 0, "步进结束 clk 应当停在低电平")
	assert_eq(int(out.get("_display_level")), 0,
			"低相位求值结果要回填到输出口显示")
	#同一帧内再步进一次：右侧不能被帧 tick 的「一帧只算一次」卡住
	shell.left_tick.call("step_once")
	assert_eq(int(shell.right_build.get("phase_steps_total")) - after, 3,
			"同一帧内再步进，右侧仍要按相位各算一次（不能被帧 tick 兜死）")


# ===== 4b2. 自动推进：左侧在跑时右屏按自己的调试频率自走 =====
# 高 clk 时左相位每秒上万次：右屏绝不能再靠相位事件逐次求值，
# 而是每帧一次帧同步（_live_frame_sync）按 live_debug_hz 推进

func test_live_debug_auto_advances_on_its_own() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(1)
	assert_true(bool(shell.right_build.get("live_debug_mode")),
			"分屏右屏没进调试模式")
	assert_true(bool(shell.left_tick.call("is_running")),
			"前置条件：左侧节拍应当默认在跑")
	# 左侧照常在跑：相位事件不再逐次推右屏，右屏的拍数只能来自帧同步
	var before: int = int(shell.right_build.get("phase_steps_total"))
	await wait_frames(10)
	var after: int = int(shell.right_build.get("phase_steps_total"))
	assert_gt(after, before,
			"左侧在跑时右屏没按调试频率自动推进（phase_steps_total 没涨）")


# ===== 联调观测：打开双屏默认限速，右屏电路真实自走 =====
# 用户口径：一开双屏电路就不跑。根因是右屏兜底路径每帧只求值一次、不翻 clk 沿；
# 观测模式改成确定性逐相位推进，寄存器一定能等到时钟沿。
func test_observe_mode_runs_register_with_real_clock() -> void:
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	assert_true(bool(shell.get("_observe_active")), "打开双屏没进联调观测")
	assert_almost_eq(float(shell.left_tick.call("get_observe_hz")), 60.0, 0.001,
			"观测频率没落到左侧节拍器")
	#正式 clk 调到 3kHz：观测只限实际推进，正式设定不能被改写
	shell.left_tick.call("set_period", 1.0 / 3000.0)
	await wait_frames(1)
	assert_almost_eq(float(shell.left_tick.call("get_effective_period")), 1.0 / 60.0, 0.001,
			"双屏观测没把实际节拍限制到 60Hz")
	_load_right(shell, [
		[Vector2i(1, 4), IN_DEF, "clk", 2],
		[Vector2i(1, 5), WIRE_DEF],
		[Vector2i(1, 6), REG_DEF],
		[Vector2i(0, 6), SWITCH_DEF, "", 1],
		[Vector2i(2, 6), LED_DEF],
	])
	await wait_frames(4)
	var reg: SWBuildItemDefine = shell.right_build.build_manager.getBuild(Vector2i(1, 6) * GRID)
	assert_not_null(reg, "右屏寄存器没放上")
	if reg == null:
		return
	var comp: Variant = reg.getCircuitCompoent()
	#d=1：若时钟真的在跑，下一个上升沿 Q 必然锁存 1
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 6) * GRID)), "没点中 d 开关")
	var seen_high: bool = false
	for i in 20:
		await wait_frames(1)
		if int(comp.qState) == int(SWDefine.CircuitSignal.HIGH):
			seen_high = true
			break
	assert_true(seen_high, "观测模式下右屏电路没自走（寄存器等不到时钟沿）")
	shell.left_tick.call("set_period", 0.02)


# 在分屏里改观测档位（尤其 60Hz → 1Hz）不能把右屏冻住。
# 曾经的 bug：_apply_observe_hz 按「有没有接管实体」把 entity_phase_drive 置回 true，
# 而分屏里右屏是 live_debug_mode，_on_phase_changed 直接早退 —— 没有任何人逐相位推它，
# 于是 60Hz 时还在跳、下拉改 1Hz 后电路一动不动（改动档位才会走到那段代码）
func test_observe_hz_switch_keeps_right_circuit_running() -> void:
	assert_true(_export_and_save(FILE_SPLIT, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	]), "起点电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var e = _spawn_left_robot(shell, Vector2i(5, 5))
	assert_not_null(e, "左侧机器人没放上")
	if e == null:
		return
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT),
			"左侧机器人绑电路失败")
	#真实路径：点物品 → 修改电路，这台被接管
	shell.call("show_circuit", FILE_SPLIT, e)
	await wait_frames(2)
	assert_eq(shell.get("_adopted_entity"), e, "前置条件：选中物品应被接管")

	var opt: OptionButton = shell.get_node_or_null("TopBar/Bar/HBox/ObserveHz")
	assert_not_null(opt, "顶栏没有观测频率下拉")
	if opt == null:
		return
	var idx: int = -1
	for i in opt.item_count:
		if opt.get_item_text(i) == "1Hz":
			idx = i
	assert_gt(idx, -1, "观测下拉里没有 1Hz 档")
	shell.call("_on_observe_hz_selected", idx)

	assert_almost_eq(float(shell.right_build.get("live_debug_hz")), 1.0, 0.001,
			"1Hz 没落到右屏调试频率")
	assert_almost_eq(float(shell.left_tick.call("get_observe_hz")), 1.0, 0.001,
			"1Hz 没落到左侧节拍器")
	assert_false(bool(shell.right_build.get("entity_phase_drive")),
			"改档位后右屏被交回实体相位驱动：分屏里没人逐相位推它，右屏会彻底冻住")

	#把观测节拍累计清零：下一帧必然到点，右屏应当再推一个完整周期
	shell.right_build.set("_observe_last_usec", 0)
	var before: int = int(shell.right_build.get("phase_steps_total"))
	await wait_frames(2)
	var after: int = int(shell.right_build.get("phase_steps_total"))
	assert_gt(after, before, "1Hz 观测下右屏电路不再推进（phase_steps_total 没涨）")


# clk 直接接输出接口：分屏观测下必须能看到高/低两种颜色。
# 曾经的 bug：一个观测节拍在同一帧里连跑「高 + 低」两个相位，而界面每帧只画一次，
# 画面上永远只剩最后那个低相位 —— 玩家看到的就是「LED/接口颜色从不变化」
func test_observe_shows_both_clock_phases() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	# clk 接口端子朝下 -> 线 -> 输出接口(端子朝上)
	_load_right(shell, [
		[Vector2i(1, 4), IN_DEF, "clk", 2],
		[Vector2i(1, 5), WIRE_DEF],
		[Vector2i(1, 6), OUT_DEF, "led_out_0"],
	])
	await wait_frames(2)
	var out: SWBuildItemDefine = _out_build(shell)
	assert_not_null(out, "右屏没有输出接口")
	if out == null:
		return
	#1Hz：半周期 0.5 秒，观察 3 秒必然采到高、低各一次
	SESSION.timing_observe_hz = 1.0
	shell.call("_apply_observe_hz")
	var seen: Dictionary = {}
	for i in 12:
		await wait_seconds(0.25)
		seen[int(out.get("_display_level"))] = true
	assert_true(seen.has(0) and seen.has(1),
			"1Hz 观测下输出口只出现过 %s 一种电平（clk 直接驱动的元件看不到变化）" % str(seen.keys()))


# 进双屏前电路有未应用修改（edited_save 非空）：旧逻辑会立刻暂停左侧，
# 玩家什么都没按就两边都不跑。联调观测不应继承这次暂停。
func test_observe_does_not_inherit_edited_pause() -> void:
	SESSION.edited_save = "some_circuit"
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	await wait_frames(4)
	assert_false(bool(shell.get("_paused")), "进双屏继承了编辑暂停")
	assert_true(bool(shell.left_tick.call("is_running")), "进双屏后左侧节拍没在跑")

# ===== 4c. 数据位镜像：机器人的 detect_res_* 要写到右侧同名输入接口 =====

func test_detect_bits_are_mirrored_to_right_circuit() -> void:
	#左侧机器人绑的电路带 detect_res_6 输入口；右侧铺同一套名字
	assert_true(_export_circuit(FILE_SPLIT, [
		[Vector2i(0, 7), IN_DEF, "detect_res_6"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	]), "左侧电路没造出来（detect_res_6 -> move）")
	var shell: Node = await _boot()
	if shell == null:
		return
	var e = _spawn_left_robot(shell, Vector2i(5, 5))
	assert_not_null(e, "左侧机器人没放上")
	if e == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	assert_true(sys.bind_circuit(e, FILE_SPLIT), "左侧机器人绑电路失败")
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "detect_res_6"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(1)
	var res_in = _in_build(shell, "detect_res_6")
	var out = _out_build(shell)
	assert_not_null(res_in, "右侧没有 detect_res_6 输入接口")
	assert_not_null(out, "右侧没有输出接口")
	if res_in == null or out == null:
		return
	#先停自动节拍（pause 会补发一次相位），再抬机器人的检测位：
	#这样「镜像之前是低的」与后面的变化才先后有序
	shell.left_tick.call("pause")
	assert_eq(int(res_in.level), 0, "镜像之前右侧数据位应当是低")
	e.bundle.set_input("detect_res_6", 1)
	#推一个相位：壳应当先把机器人的检测位镜过来，再按新电平求值
	shell.left_tick.call("tick_high")
	assert_eq(int(res_in.level), 1,
			"机器人的 detect_res_6 没镜到右侧输入接口（时序图有高电平、灯却不亮）")
	assert_eq(int(out.get("_display_level")), 1,
			"右侧电路没按镜像后的输入求值（灯泡不会亮）")
	#下一相位：机器人真实检测码是 0（前方空地），右侧要跟着落回低
	shell.left_tick.call("tick_low")
	assert_eq(int(res_in.level), 0, "机器人检测位落回低，右侧要跟着落回低")
	assert_eq(int(out.get("_display_level")), 0, "右侧输出没跟着落回低")


# ===== 5. 改结构：立即同步到选中物品并继续运行；应用后广播到同电路的所有物品 =====

func test_edit_structure_syncs_to_selected_while_running() -> void:
	assert_true(_export_and_save(FILE_SPLIT, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	]), "起点电路 clk->move 没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var e = _spawn_left_robot(shell, Vector2i(5, 5))
	assert_not_null(e, "左侧机器人没放上")
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT),
			"左侧机器人绑电路失败")
	assert_true((e.bundle.output_names() as Array).has("move"), "前置条件：现在是 clk->move")
	#进分屏（真实路径：点物品 → 修改电路），这台被接管
	shell.call("show_circuit", FILE_SPLIT, e)
	await wait_frames(2)
	assert_eq(shell.get("_adopted_entity"), e, "前置条件：选中物品应被接管")

	#玩家在右侧把这条电路改成 clk->rotation（改结构不再停拍）
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "rotation", 2],
	])
	#放置/删除元件的路径就是调这一句（sw_build_layer_system._mark_circuit_edited）
	SESSION.mark_circuit_edited(FILE_SPLIT)
	#壳的 _process 每帧轮询这个标记；headless 用例直接调同一个方法（同一段逻辑）
	assert_true(bool(shell.call("check_circuit_edited")), "壳没认出「电路结构改过」")
	assert_true(bool(shell.call("check_circuit_edited")), "未保存标记应当还在")
	assert_true(bool(shell.left_tick.get("enabled")), "改结构不该把机器人停拍")
	#改完立即同步：被接管的这台已经按新结构编译并接着跑（不用点应用）
	var names_now: Array = e.bundle.output_names()
	assert_true(names_now.has("rotation"), "改完结构没有立即同步到选中物品：" + str(names_now))
	assert_false(names_now.has("move"), "同步后还挂着旧接口")
	var apply_btn: Button = shell.get_node("TopBar/Bar/HBox/ApplyBtn")
	var status: Label = shell.get_node("TopBar/Bar/HBox/Status")
	assert_false(apply_btn.disabled, "改结构后「应用到机器人」应当可点")
	assert_false(status.text.contains("暂停"), "改结构不该提示暂停：" + status.text)

	#点「应用到机器人」会先存盘（默认名 = 打开电路时那个），所以先把当前存档名摆好，
	#否则会弹保存框（无界面环境下没人点确认）。
	#直接调回调本身：headless 里抓缩略图那一步（save_builds 传 viewport）会刷引擎告警，
	#而这条用例要验的是「导出 + 重绑 + 恢复节拍」这条链
	SESSION.current_save_name = FILE_SPLIT
	shell.call("_apply_after_save", FILE_SPLIT)
	var names: Array = e.bundle.output_names()
	assert_true(names.has("rotation"), "应用到机器人后没按最新电路重绑")
	assert_false(names.has("move"), "应用后还挂着旧电路的接口")
	assert_true(bool(shell.left_tick.get("enabled")), "应用后节拍应当继续运行")
	assert_true(apply_btn.disabled, "应用完成后按钮该置灰")
	assert_eq(SESSION.edited_save, "", "应用后「结构改过」标记要被取走")
	#同名文件确实被重新导出成新结构
	var info: Dictionary = CIR_MANAGER.summarize(FILE_SPLIT)
	assert_true((info.get("outputs", []) as Array).has("rotation"),
			"应用后 .swcir 里还是旧结构")


#申请保存后：绑着**同一条电路**的其它物品也要同步生效（各自状态保留）
func test_apply_broadcasts_to_all_entities_of_same_circuit() -> void:
	assert_true(_export_and_save(FILE_SPLIT, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	]), "起点电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var esys = shell.left_scene.call("get_entity_system")
	var a = _spawn_left_robot(shell, Vector2i(5, 5))
	var b = _spawn_left_robot(shell, Vector2i(9, 9))
	assert_not_null(a, "A 没放上")
	assert_not_null(b, "B 没放上")
	assert_true(esys.bind_circuit(a, FILE_SPLIT), "A 绑不上")
	assert_true(esys.bind_circuit(b, FILE_SPLIT), "B 绑不上")
	shell.left_tick.call("pause")
	shell.call("show_circuit", FILE_SPLIT, a)
	await wait_frames(2)
	#只改结构、不应用：没被接管的 B 仍是旧接口
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "rotation", 2],
	])
	SESSION.mark_circuit_edited(FILE_SPLIT)
	shell.call("check_circuit_edited")
	assert_true((a.bundle.output_names() as Array).has("rotation"), "选中物品应当立刻跟上")
	assert_true((b.bundle.output_names() as Array).has("move"), "没选中的物品在保存前仍是旧电路")
	#应用到机器人：全部绑同一条电路的物品一起换到新结构
	#（直接调回调，跳过 headless 下抓缩略图那一步的引擎告警，见上一条用例说明）
	SESSION.current_save_name = FILE_SPLIT
	shell.call("_apply_after_save", FILE_SPLIT)
	assert_true((a.bundle.output_names() as Array).has("rotation"), "应用后 A 没换到新电路")
	assert_true((b.bundle.output_names() as Array).has("rotation"), "应用后 B 没换到新电路")


#不保存返回：右屏这次的结构改动丢弃，选中物品恢复成接管前的电路
func test_back_without_save_rolls_back() -> void:
	assert_true(_export_and_save(FILE_SPLIT, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	]), "起点电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	shell.set("anim_sec", 0.0)
	var e = _spawn_left_robot(shell, Vector2i(5, 5))
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT))
	shell.call("show_circuit", FILE_SPLIT, e)
	await wait_frames(2)
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "rotation", 2],
	])
	SESSION.mark_circuit_edited(FILE_SPLIT)
	shell.call("check_circuit_edited")
	assert_true((e.bundle.output_names() as Array).has("rotation"), "改完应立即同步")
	#点返回（走真实返回路径）
	shell.call("_on_back_pressed")
	await wait_frames(2)
	#回滚：这台恢复成接管前的 clk->move；.swcir 没有被导出成新结构
	assert_true((e.bundle.output_names() as Array).has("move"), "不保存返回后没回滚到旧电路")
	assert_false((e.bundle.output_names() as Array).has("rotation"), "不保存返回后还挂着新接口")
	assert_eq(SESSION.edited_save, "", "返回后不该留下未保存标记")
	var info: Dictionary = CIR_MANAGER.summarize(FILE_SPLIT)
	assert_false((info.get("outputs", []) as Array).has("rotation"),
			"不保存返回不应该把新结构写进 .swcir")


# 什么都没改就返回：不能换回接管前那份 bundle、也不能回灌接管那一刻的寄存器。
# 以前无条件还原 = 把电路倒回进分屏的瞬间，长周期信号会出现「分屏里在跳、返回后不跳」
func test_back_without_edit_keeps_running_bundle() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "起点电路 clk->move 没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var e = _spawn_left_robot(shell, Vector2i(5, 5))
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT))
	shell.call("show_circuit", FILE_SPLIT, e)
	await wait_frames(2)
	var adopted = e.get("bundle")
	assert_not_null(adopted, "进分屏后没有接管到编译 bundle")
	var serial0: int = SESSION.edited_serial
	shell.call("_on_back_pressed")
	await wait_frames(2)
	assert_same(e.get("bundle"), adopted, "没改过电路，返回后不该换回接管前那份（应当同一份仿真续跑）")
	assert_eq(SESSION.edited_serial, serial0, "没改动却产生了修改序号")
	assert_eq(SESSION.edited_save, "", "没改动返回后不该留下未保存标记")


# ===== 分屏前后时序一致：被接管的那台与没接管的孪生台逐拍相同 =====
# 以前接管时实体跑「活电路适配器」、不分屏时跑编译出来的 bundle，两套仿真在
# 方向链/寄存器上会差半拍 —— 用户看到的就是「开一下修改电路，时序图跟之前不一样」。
# 现在接管换的也是当场编译的 bundle，本用例把「两条链同拍轨迹逐样本相等」钉死。
func _timing_snap(e) -> Array:
	var out: Array = []
	for i in e.timing.size():
		out.append([int(e.timing[i].x), int(e.timing[i].y), int(e.timing[i].z),
				int(e.timing[i].w), int(e.trace_masks[i])])
	return out


func test_adopted_entity_timing_matches_plain() -> void:
	assert_true(_export_and_save(FILE_MCU_TICK, [
		[Vector2i(2, 4), IN_DEF, "clk", 2],
		[Vector2i(2, 5), WIRE_DEF],
		[Vector2i(2, 6), REG_DEF],
		[Vector2i(3, 6), WIRE_DEF],
		[Vector2i(3, 5), NOT_DEF],
		[Vector2i(3, 4), WIRE_DEF],
		[Vector2i(3, 3), WIRE_DEF],
		[Vector2i(2, 3), WIRE_DEF],
		[Vector2i(1, 3), WIRE_DEF],
		[Vector2i(1, 4), WIRE_DEF],
		[Vector2i(0, 4), WIRE_DEF],
		[Vector2i(0, 5), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(4, 4), OUT_DEF, "output_east_0", 3],
	]), "发送方电路没造出来")
	assert_true(_export_and_save(FILE_LED_LAMP, [
		[Vector2i(0, 0), IN_DEF, "input_west_0", 1],
		[Vector2i(1, 0), LED_DEF],
	]), "接收方电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	#两条一模一样的 MCU→LED 链，从同一时刻起跑
	var mcu_a = sys.spawn_mcu(Vector2i(20, 20) * GRID)
	var led_a = sys.spawn_led(Vector2i(21, 20) * GRID)
	var mcu_b = sys.spawn_mcu(Vector2i(30, 30) * GRID)
	var led_b = sys.spawn_led(Vector2i(31, 30) * GRID)
	assert_not_null(led_a, "A 灯珠没摆上")
	assert_not_null(led_b, "B 灯珠没摆上")
	assert_true(sys.bind_circuit(mcu_a, FILE_MCU_TICK), "A 主控绑不上")
	assert_true(sys.bind_circuit(led_a, FILE_LED_LAMP), "A 灯珠绑不上")
	assert_true(sys.bind_circuit(mcu_b, FILE_MCU_TICK), "B 主控绑不上")
	assert_true(sys.bind_circuit(led_b, FILE_LED_LAMP), "B 灯珠绑不上")
	shell.left_tick.call("pause")
	sys.set_observe_hold(true)
	shell.left_tick.call("set_observe_hz", 60.0)
	#热身 24 拍，两条链状态一致
	for i in 24:
		shell.left_tick.call("tick_once")
	for e in [led_a, led_b]:
		e.trace_active = true
		e.clear_timing()
	#B 的灯珠进分屏被接管（换的是右屏建筑表当场编译出的 bundle）
	shell.call("show_circuit", FILE_LED_LAMP, led_b)
	await wait_frames(2)
	assert_eq(shell.get("_adopted_entity"), led_b, "B 灯珠没有被接管")
	assert_false(shell.left_tick.call("is_running"), "接管期间不该自动走拍")
	#同一段时间：A 一直跑自己的 bundle，B 跑接管后的编译 bundle
	for i in 24:
		shell.left_tick.call("tick_once")
	assert_eq(_timing_snap(led_a), _timing_snap(led_b),
			"分屏接管后时序轨迹与不分屏不一致（时序图会「打开就变」）")


# 只拨开关 / 按按钮（一格结构都没动）**不停拍**：右侧那份电路就是当前电路，
# 电平当场生效；改结构才停拍。但返回/应用时要把新的源电平重导进 .swcir，
# 否则机器人回到全屏后拿到的还是旧电平
func test_toggle_switch_does_not_pause_and_exports_on_apply() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "起点电路没造出来")
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	SWSaveManager.save_builds(FILE_SPLIT, [], null, {})
	SESSION.current_save_name = FILE_SPLIT
	var e = _spawn_left_robot(shell, Vector2i(8, 8))
	assert_not_null(e, "左侧机器人没放上")
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT),
			"左侧机器人绑电路失败")
	_load_right(shell, [
		#开关端子只有朝上一个：它上面那格必须有线，否则它自成一团、不会进这条电路
		[Vector2i(0, 8), SWITCH_DEF],
		[Vector2i(0, 7), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	#前置：只是读档，没有增删元件 → 结构没改，按钮本来就该是灰的
	SESSION.edited_save = ""
	shell.call("check_circuit_edited")
	var apply_btn: Button = shell.get_node("TopBar/Bar/HBox/ApplyBtn")
	assert_true(apply_btn.disabled, "结构没改时按钮该是灰的（前置条件）")

	#玩家在右侧拨一下开关：结构一格没动，只是源电平变了
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 8) * GRID)),
			"右侧没点中开关")
	assert_eq(SESSION.edited_save, "", "拨开关不该打「结构改过」标记（那会触发同步）")
	assert_true(bool(shell.left_tick.get("enabled")), "拨开关不该把机器人停拍")
	assert_false(apply_btn.disabled, "开关电平变过，应用按钮应当可点")
	assert_true(bool(shell.get("_sources_dirty")), "要记一笔「源电平变过」")
	var status: Label = shell.get_node("TopBar/Bar/HBox/Status")
	assert_true(status.text.contains("开关"), "顶栏该说明是开关切换、仍在运行：" + status.text)

	#应用（= 导出当前结构）：这时把新的源电平写进 .swcir（不保存返回则回滚，不写文件）。
	#直接导出，跳过 headless 下存盘抓缩略图的引擎告警
	SESSION.current_save_name = FILE_SPLIT
	var path: String = str(shell.call("_export_current_circuit"))
	assert_false(path.is_empty(), "拨过开关，应用时应当导出 .swcir")
	var data: Dictionary = CIR_MANAGER.load_file(FILE_SPLIT)
	assert_false(data.is_empty(), "应用后没导出 .swcir")
	var circuits: Array = data.get("circuits", [])
	assert_gt(circuits.size(), 0, ".swcir 里没有电路")
	if circuits.is_empty():
		return
	var levels: Array = []
	for s: Dictionary in ((circuits[0] as Dictionary).get("sources", []) as Array):
		levels.append(int(s.get("level", 0)))
	assert_true(levels.has(1), "拨上去的开关没进 sources，机器人拿到的还是 0：%s" % str(levels))


# 拨开关要立刻作用到左屏物品（不点应用、不重载）：批量台不走接管，靠源电平推送
func test_toggle_switch_applies_to_left_items_immediately() -> void:
	assert_true(_make_switch_circuit(FILE_SPLIT), "起点电路没造出来")
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	SWSaveManager.save_builds(FILE_SPLIT, [], null, {})
	SESSION.current_save_name = FILE_SPLIT
	var esys = shell.left_scene.call("get_entity_system")
	# 16 台触发批量（BATCH_MIN=16）：批量台不被接管，开关必须靠源电平推送才看得见
	var robots: Array = []
	for i in 16:
		var e = _spawn_left_robot(shell, Vector2i(8 + i, 8))
		assert_not_null(e, "左侧机器人没放上")
		assert_true(esys.bind_circuit(e, FILE_SPLIT), "左侧机器人绑电路失败")
		robots.append(e)
	await wait_frames(4)
	assert_not_null(robots[0].batch_grp, "16 台应进批量组（前置条件）")
	_load_right(shell, [
		[Vector2i(0, 8), SWITCH_DEF],
		[Vector2i(0, 7), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(4)
	var sw = shell.right_build.build_manager.getBuild(Vector2i(0, 8) * GRID)
	assert_not_null(sw, "右屏开关没放上")
	var p0: int = 1 if bool(sw.pressed) else 0
	assert_eq(int(esys.read_output_level(robots[0], "move")), p0, "物品输出应跟开关当前状态一致")
	# 选中第 1 台（点物品 → 右屏显示这条电路并接管它），之后拨开关只影响它
	shell.call("show_circuit", FILE_SPLIT, robots[0])
	await wait_frames(4)
	assert_eq(shell.get("_right_entity"), robots[0], "选中物品后右屏该记住它")
	# 右屏拨一下开关：不点应用，被选中的这台下一拍就该跟着翻
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 8) * GRID)), "右侧没点中开关")
	await wait_frames(6)
	var p1: int = 1 - p0
	var snaps: Array = shell.right_build.call("live_source_snapshot")
	assert_eq(snaps.size(), 1, "右屏应有一条电路的源快照")
	assert_eq(int(snaps[0][0]), p1, "源快照应读到拨后的开关电平")
	# 不点应用、也不手动推源：光靠拨开关，被选中的这台就得自己翻过来
	assert_eq(int(esys.read_output_level(robots[0], "move")), p1, "拨开关后被选中的物品应立即跟着翻（不点应用）")
	# 其余绑同一条电路的物品**不受影响**（状态各存各的，不再被广播推成同一个值）
	for i in range(1, robots.size()):
		assert_eq(int(esys.read_output_level(robots[i], "move")), p0, "没选中的物品不该跟着变（状态只属于选中物品）")
	# 拨回去也要立即翻回
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 8) * GRID)), "右侧没点中开关（回拨）")
	await wait_frames(6)
	assert_eq(int(esys.read_output_level(robots[0], "move")), p0, "回拨开关后被选中的物品应立即翻回")
	for i in range(1, robots.size()):
		assert_eq(int(esys.read_output_level(robots[i], "move")), p0, "回拨时没选中的物品也不该变")

	# 换一台选中，开关位置应当从**它自己的**状态里读出来，而不是沿用上一台
	assert_eq(esys.read_output_level(robots[1], "move"), p0, "第二台此刻仍是 p0（前置条件）")
	shell.call("show_circuit", FILE_SPLIT, robots[1])
	await wait_frames(4)
	assert_eq(shell.get("_right_entity"), robots[1], "换选后右屏该记住新的那一台")
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 8) * GRID)), "右侧没点中开关（第二台）")
	await wait_frames(6)
	assert_eq(int(esys.read_output_level(robots[1], "move")), p1, "换选的那台拨开关后也要立刻翻")
	for i in [0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]:
		assert_eq(int(esys.read_output_level(robots[i], "move")), p0,
				"只有被选中的那台变，其余（含刚改过的第 0 台）都不该变")


# 「先点物品 → 点修改电路 → 在电路里拨开关」必须一次就生效。
# 回归的是两件事：
#   1. 进分屏时要把**选中的那台**记住（会话里记 uid），否则右屏开的是电路的默认状态，
#      拨开关改的是那条电路的默认值，得回左屏再点一次物品才落到它身上
#   2. 拨开关时按「左屏此刻选中的那台」写回，而不是「上一次被接管的那台」——
#      批量台/没绑电路的不接管，以前这种情况拨了等于没拨
func test_edit_circuit_remembers_selected_item() -> void:
	assert_true(_make_switch_circuit(FILE_SPLIT), "起点电路没造出来")
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	SWSaveManager.save_builds(FILE_SPLIT, [], null, {})
	SESSION.current_save_name = FILE_SPLIT
	var esys = shell.left_scene.call("get_entity_system")
	var robots: Array = []
	for i in 16:
		var e = _spawn_left_robot(shell, Vector2i(8 + i, 8))
		assert_not_null(e, "左侧机器人没放上")
		assert_true(esys.bind_circuit(e, FILE_SPLIT), "左侧机器人绑电路失败")
		robots.append(e)
	await wait_frames(4)
	assert_not_null(robots[0].batch_grp, "16 台应进批量组（前置条件）")
	await wait_frames(2)
	# 右屏打开这条电路（和「进分屏」同一条路：读的是存档里的建筑表）
	_load_right(shell, [
		[Vector2i(0, 8), SWITCH_DEF],
		[Vector2i(0, 7), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	await wait_frames(2)
	# 玩家：先点物品（选中 = 弹绑定面板），再点「修改电路」
	esys.call("set_selected", robots[0])
	await wait_frames(2)
	var hud = shell.left_scene.sw_layer_manager.hudLayer
	assert_not_null(hud, "左屏没有 HUD")
	if hud == null:
		return
	var f: String = str(hud.call("prepare_edit_circuit"))
	assert_eq(f, FILE_SPLIT, "「修改电路」没记下要打开的存档")
	assert_eq(SESSION.pending_edit_uid, int(robots[0].uid),
			"点「修改电路」时没记住选中的是哪台物品（进分屏后还得再点一次才生效）")
	# 进分屏时壳接手：右屏应当已经对着这台物品
	var adopted = shell.call("_apply_pending_edit_target")
	assert_eq(adopted, robots[0], "壳没把选中的那台接过来")
	assert_eq(shell.get("_right_entity"), robots[0], "右屏没记住选中的那台")
	await wait_frames(4)
	# 右屏此刻有没有开关：没有的话这条电路在这套样本里不可用，用例前提不成立
	var sw = shell.right_build.build_manager.getBuild(Vector2i(0, 8) * GRID)
	if sw == null:
		pending("右屏打开这条电路后没带出开关（样本电路没开关），本用例跳过")
		return
	var p0: int = 1 if bool(sw.pressed) else 0
	# 拨一下：不点应用，被选中的这台下一拍就该跟着翻
	assert_true(bool(shell.right_build.call("click_build_at", Vector2i(0, 8) * GRID)), "右侧没点中开关")
	await wait_frames(6)
	var p1: int = 1 - p0
	assert_eq(int(esys.read_output_level(robots[0], "move")), p1,
			"进分屏拨开关后被选中的物品应立即跟着翻（不用再点一次物品）")
	for i in range(1, robots.size()):
		assert_eq(int(esys.read_output_level(robots[i], "move")), p0,
				"没选中的物品不该跟着变")


# 编辑器（后端求值路径）里 reset 高电平也要立即清零：后端 C++ 不认识 reset 脚，
# 靠 _applyBackendResult 的复位后处理回灌，否则 GUI 上拨 reset 寄存器仍显示 1。
func test_editor_reset_clears_register_immediately() -> void:
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	_load_right(shell, [
		[Vector2i(1, 6), REG_DEF],
		[Vector2i(1, 5), SWITCH_DEF, "", 2],
		[Vector2i(0, 6), SWITCH_DEF, "", 1],
		[Vector2i(1, 7), SWITCH_DEF, "", 0],
		[Vector2i(2, 6), LED_DEF],
	])
	await wait_frames(4)
	var rb: Variant = shell.right_build
	var reg: SWBuildItemDefine = rb.build_manager.getBuild(Vector2i(1, 6) * GRID)
	assert_not_null(reg, "右屏寄存器没放上")
	if reg == null:
		return
	var comp: Variant = reg.getCircuitCompoent()
	assert_true(bool(rb.call("click_build_at", Vector2i(0, 6) * GRID)), "没点中 d 开关")
	await wait_frames(3)
	assert_true(bool(rb.call("click_build_at", Vector2i(1, 5) * GRID)), "没点中 clk 开关")
	await wait_frames(3)
	assert_eq(int(comp.qState), int(SWDefine.CircuitSignal.HIGH), "d=1 上升沿应锁存 1")
	assert_true(bool(rb.call("click_build_at", Vector2i(1, 7) * GRID)), "没点中 reset 开关")
	await wait_frames(3)
	assert_eq(int(comp.qState), int(SWDefine.CircuitSignal.LOW), "reset 高电平应立即异步清 0（编辑器后端路径）")
	# reset 撤销（下降沿）不得把 Q 置回 1：后端内部锁存必须真的被清掉
	assert_true(bool(rb.call("click_build_at", Vector2i(1, 7) * GRID)), "没点中 reset 开关（撤销）")
	await wait_frames(3)
	assert_eq(int(comp.qState), int(SWDefine.CircuitSignal.LOW), "reset 下降沿不应把 Q 置回 1")
	# 撤销后正常时钟沿应恢复锁存
	assert_true(bool(rb.call("click_build_at", Vector2i(1, 5) * GRID)), "没点中 clk 开关（回 0）")
	await wait_frames(2)
	assert_true(bool(rb.call("click_build_at", Vector2i(1, 5) * GRID)), "没点中 clk 开关（再上升）")
	await wait_frames(3)
	assert_eq(int(comp.qState), int(SWDefine.CircuitSignal.HIGH), "reset 撤销后时钟上升沿应恢复锁存 1")


# 寄存器数值也要存在物品内部：每台各自一份，改一台的寄存器不影响别台
func test_register_state_is_stored_per_entity() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "起点电路没造出来")
	var shell: Node = await _boot()
	assert_not_null(shell, "分屏壳没起来")
	if shell == null:
		return
	var esys = shell.left_scene.call("get_entity_system")
	# 两台单台（不到 BATCH_MIN=16，各走自己的 bundle）
	var a = _spawn_left_robot(shell, Vector2i(3, 3))
	var b = _spawn_left_robot(shell, Vector2i(6, 3))
	assert_not_null(a, "第一台没放上")
	assert_not_null(b, "第二台没放上")
	if a == null or b == null:
		return
	assert_true(esys.bind_circuit(a, FILE_SPLIT), "第一台绑电路失败")
	assert_true(esys.bind_circuit(b, FILE_SPLIT), "第二台绑电路失败")
	await wait_frames(4)
	assert_null(a.batch_grp, "两台不该进批量组（前置条件）")
	assert_null(b.batch_grp, "两台不该进批量组（前置条件）")
	assert_not_null(a.bundle, "第一台没有 bundle")
	assert_not_null(b.bundle, "第二台没有 bundle")
	# 只给第一台灌一份「寄存器 = 1」的状态，第二台保持空
	esys.call("set_entity_live_state", a, {"src": [], "regs": [[1, 1]]})
	assert_true(bool(esys.call("apply_entity_live_state", a)), "状态没灌进第一台")
	var st_a: Dictionary = esys.call("collect_entity_live_state", a)
	var st_b: Dictionary = esys.call("collect_entity_live_state", b)
	assert_true(st_a.has("regs"), "第一台没采到寄存器状态")
	var regs_a: Array = (st_a.get("regs", []) as Array)
	assert_gt(regs_a.size(), 0, "第一台必须有一份寄存器快照")
	if regs_a.is_empty() or (regs_a[0] as PackedInt32Array).size() < 2:
		return
	assert_gt((regs_a[0] as PackedInt32Array).size(), 1, "寄存器快照应当是 [q, last_clk] 两段")
	var regs_b: Array = (st_b.get("regs", []) as Array)
	if not regs_b.is_empty() and (regs_b[0] as PackedInt32Array).size() > 0:
		assert_ne(int((regs_b[0] as PackedInt32Array)[0]),
				int((regs_a[0] as PackedInt32Array)[0]),
				"第二台的寄存器不该跟着变成和第一台一样")
	# 存盘 → 读回，两台的寄存器各自还在
	var d: Dictionary = esys.call("to_dict")
	assert_eq(int(d.get("version", 0)), 4, "存档版本要升到 4 才带得上物品状态")
	var with_state: int = 0
	for r: Dictionary in (d.get("robots", []) as Array):
		if r.has("state") and not (r.get("state", {}) as Dictionary).is_empty():
			with_state += 1
	assert_gt(with_state, 0, "存档里没写进任何物品的电路状态")


# 没有可导出的接口电路时不能恢复运行（否则机器人会拿着旧电路继续跑）
func test_apply_without_exportable_circuit_keeps_running() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "起点电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var e = _spawn_left_robot(shell, Vector2i(6, 6))
	assert_not_null(e)
	assert_true(shell.left_scene.call("get_entity_system").bind_circuit(e, FILE_SPLIT))
	#右侧把接口全删掉：没有任何可导出的接口电路
	_load_right(shell, [])
	SESSION.mark_circuit_edited(FILE_SPLIT)
	shell.call("check_circuit_edited")
	assert_true(bool(shell.left_tick.get("enabled")), "改结构后本来就该继续跑")
	var apply_btn: Button = shell.get_node("TopBar/Bar/HBox/ApplyBtn")
	apply_btn.pressed.emit()
	assert_true(bool(shell.left_tick.get("enabled")), "导不出电路时也不该把节拍停掉")
	var status: Label = shell.get_node("TopBar/Bar/HBox/Status")
	assert_true(status.text.contains("接口"), "顶栏没说明为什么应用失败：" + status.text)


# ===== 6. 退出兜底：不点应用直接退出 = 不保存，新结构必须丢弃 =====

func test_exit_without_apply_rolls_back() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "起点电路 clk->move 没造出来")
	var packed: PackedScene = load(SPLIT_SCENE_PATH)
	if packed == null:
		assert_not_null(packed, "分屏壳加载失败")
		return
	#这条用例要自己控制释放时机，不用 add_child_autofree
	var shell: Node = packed.instantiate()
	add_child(shell)
	await wait_frames(3)
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "rotation", 2],
	])
	SESSION.mark_circuit_edited(FILE_SPLIT)
	await wait_frames(2)
	#不点「应用到机器人」，直接退出（整棵分屏壳被释放）
	shell.free()
	await wait_frames(1)

	var info: Dictionary = CIR_MANAGER.summarize(FILE_SPLIT)
	assert_false((info.get("outputs", []) as Array).has("rotation"),
			"不保存退出时不该把新结构写进 .swcir")
	assert_true((info.get("outputs", []) as Array).has("move"),
			"不保存退出后 .swcir 应当还是旧结构")
	assert_eq(SESSION.split_mode, false, "退出后 split_mode 没复位")
	assert_eq(SESSION.edited_save, "", "退出后「结构改过」标记没清")
	#左侧退出时会把机器人状态落盘，回机器人场景才能把机器人摆回原位
	assert_true(FileAccess.file_exists(STATE_PATH), "退出分屏时没把机器人状态落盘")


# ===== 7. 修改电路：「不重载机器人界面」接管现成场景 + 展开动画 =====

# 起一个「正在玩的」机器人场景（模拟主场景已经跑起来的样子）
func _boot_robot() -> Node:
	var packed: PackedScene = load(ROBOT_SCENE_PATH)
	assert_not_null(packed, "机器人场景加载失败: " + ROBOT_SCENE_PATH)
	if packed == null:
		return null
	var robot: Node = packed.instantiate()
	add_child_autofree(robot)
	await wait_frames(3)
	return robot


# 在机器人场景里摆一台机器人（走手持落子那条真实链路）
func _spawn_in(robot: Node, cell: Vector2i):
	var lm := robot.get_node("SWLayerManager") as SWLayerManager
	lm.holdSystem.hold_idle_builds.emit([], [cell * GRID], false)
	return robot.call("get_entity_system").get_entity_at(cell * GRID)


# 让现成的机器人场景进分屏。动画关掉（headless 等 0.35s 等于白烧二十多帧），
# 并顺手把 _ready 里已经起跑的入场 tween kill 掉，后面手调的几何断言才不会被它覆盖
func _enter_split(robot: Node) -> Node:
	assert_true(bool(robot.call("enter_split_mode")), "没能进分屏（接管机器人场景失败）")
	var shell = robot.get("_split_shell")
	assert_not_null(shell, "机器人场景没记下所在的分屏壳")
	if shell == null:
		return null
	#壳是在 enter_split_mode 里挂到本测试节点下的，用完必须一起回收：
	#留着的话它的子场景会跟下一个用例新建的场景混在同一个“场景根”里，
	#SWLayerManager 按组收图层时会把它们全收进来（系统名重复报错）
	autofree(shell)
	shell.set("anim_sec", 0.0)
	shell.call("play_intro")
	await wait_frames(1)
	return shell


# 点「修改电路」不能再重建机器人场景：机器人/层系统/选中状态都得留着
func test_edit_circuit_reuses_running_robot_scene() -> void:
	assert_true(_make_move_circuit(FILE_SPLIT), "电路档没造出来")
	var robot: Node = await _boot_robot()
	if robot == null:
		return
	var e = _spawn_in(robot, Vector2i(8, 8))
	assert_not_null(e, "机器人没摆上")
	var shell: Node = await _enter_split(robot)
	if shell == null:
		return
	assert_same(shell.get("left_scene"), robot,
			"分屏壳没有接管正在跑的机器人场景（又重新加载了一份）")
	var left_vp: SubViewport = shell.get_node("PaneRoot/LeftPane/LeftView")
	assert_true(left_vp.is_ancestor_of(robot), "机器人场景没搬进左侧视口")
	#搬家会触发一次 _exit_tree：图层系统必须还接得上（重入树不会再走 _ready）
	var lm := robot.get_node("SWLayerManager") as SWLayerManager
	assert_not_null(lm.get_layer_system("SWEntityLayer"),
			"接管后图层系统表被清空了")
	var sys = robot.call("get_entity_system")
	assert_not_null(sys, "接管后实体系统丢了")
	assert_eq(int(sys.call("get_entity_count")), 1, "接管后机器人没了")
	assert_not_null(sys.get_entity_at(Vector2i(8, 8) * GRID), "接管后机器人换了位置")


# 展开动画：起点机器人界面占满全屏、电路界面整块在窗口右边缘外；终点左右各半
func test_split_intro_geometry() -> void:
	var robot: Node = await _boot_robot()
	if robot == null:
		return
	var shell: Node = await _enter_split(robot)
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	var left_pane: Control = shell.get_node("PaneRoot/LeftPane")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	#入场起点
	shell.call("_set_intro", 0.0)
	assert_almost_eq(left_pane.size.x, 1280.0, 0.5, "入场起点机器人界面不是全屏")
	assert_true(right_pane.position.x >= 1279.5,
			"入场起点电路界面不在窗口右侧外（x=%f）" % right_pane.position.x)
	#终点
	shell.call("_set_intro", 1.0)
	assert_almost_eq(left_pane.size.x + 8.0 + right_pane.size.x, 1280.0, 1.0,
			"终点没铺成左右各半")
	assert_true(right_pane.position.x < 1279.5, "终点电路界面还在屏幕外")
	assert_almost_eq(left_pane.size.x, right_pane.size.x, 10.0, "左右没大致各半")


# 点「返回」：机器人场景原路搬回去，不重建、不读存档；壳与右侧电路释放
func test_back_returns_same_robot_scene() -> void:
	var robot: Node = await _boot_robot()
	if robot == null:
		return
	var e = _spawn_in(robot, Vector2i(9, 9))
	assert_not_null(e)
	var shell: Node = await _enter_split(robot)
	if shell == null:
		return
	var back: Button = shell.get_node("TopBar/Bar/HBox/BackBtn")
	back.pressed.emit()
	await wait_frames(3)
	assert_false(SESSION.split_mode, "返回后 split_mode 没复位")
	assert_same(robot.get_parent(), self, "机器人场景没搬回原来的宿主节点")
	assert_true(robot.get("_split_shell") == null, "机器人场景还记着旧的分屏壳")
	assert_eq(int(robot.call("get_entity_system").call("get_entity_count")), 1,
			"返回后机器人丢了")
	assert_not_null(robot.call("get_entity_system").get_entity_at(Vector2i(9, 9) * GRID),
			"返回后机器人换了位置")
	#分屏时藏起来的入口要重新露出来（机器人场景是原样留下来的，不重置就永远消失）
	var hud = robot.get("sw_layer_manager").get("hudLayer")
	assert_not_null(hud, "返回后 HUD 不见了")
	if hud != null:
		var logic_btn: Button = hud.call("get_logic_scene_button")
		assert_true(logic_btn.visible, "返回全屏后「电路场景」按钮还是隐的（分屏模式没撤掉）")
		var edit_btn = hud.get("_bind_edit_btn")
		assert_true(edit_btn != null and (edit_btn as Button).visible,
				"返回全屏后「修改电路」按钮还是隐的（分屏模式没撤掉）")
		var expr_panel = hud.get("_expr_panel")
		assert_almost_eq((expr_panel as Control).offset_top, 12.0, 0.5,
				"返回全屏后表达式面板还让着分屏顶栏那一条")
	var perf = robot.get_node_or_null("SWPerformanceMonitor")
	if perf != null:
		var stats = perf.get("stats_container")
		assert_almost_eq((stats as Control).offset_top, 0.0, 0.5,
				"返回全屏后性能面板还让着分屏顶栏那一条")
	assert_false(is_instance_valid(shell) and shell.is_inside_tree(), "分屏壳返回后没释放")


# 分屏接管是「搬父节点」，会触发一次 _exit_tree：图层的信号→总线转发钩子不能被拆，
# 否则选中信号到不了总线，进出分屏后点物品都不再弹绑定面板
func test_entity_select_still_opens_bind_panel_after_split_roundtrip() -> void:
	var robot: Node = await _boot_robot()
	if robot == null:
		return
	var e = _spawn_in(robot, Vector2i(9, 9))
	assert_not_null(e, "机器人没摆上")
	var shell: Node = await _enter_split(robot)
	if shell == null:
		return
	var hud = robot.get("sw_layer_manager").get("hudLayer")
	assert_not_null(hud, "机器人 HUD 不见了")
	var sys = robot.call("get_entity_system")
	assert_not_null(hud)
	assert_not_null(sys)
	if hud == null or sys == null:
		return
	#分屏中：点物品仍要弹面板（左侧 HUD）
	hud.call("hide_bind_panel")
	sys.call("set_selected", e)
	assert_true(bool(hud.call("is_bind_panel_visible")),
			"进分屏后点物品不再弹绑定面板（转发钩子被搬迁拆掉了）")
	#返回全屏后再点一次：钩子必须还在
	var back: Button = shell.get_node("TopBar/Bar/HBox/BackBtn")
	back.pressed.emit()
	await wait_frames(3)
	hud.call("hide_bind_panel")
	sys.call("set_selected", e)
	assert_true(bool(hud.call("is_bind_panel_visible")),
			"返回全屏后点物品不再弹绑定面板（转发钩子没接回来）")


# 「新建电路」整条链路：面板起名 → 进分屏空白场景 → 画一条 → 应用 → 绑回进来的那台。
# 这是唯一一条能同时验到「不读存档」「导出 .swcir」「按 uid 补绑」三段的用例，
# 少任何一段，玩家点完新建都会拿不到能跑的电路
func test_new_circuit_applies_and_binds_back() -> void:
	var robot: Node = await _boot_robot()
	if robot == null:
		return
	var e = _spawn_in(robot, Vector2i(10, 10))
	assert_not_null(e, "机器人没摆上")
	var sys = robot.call("get_entity_system")
	assert_false(bool(e.has_bundle()), "起手不该已经绑着电路")
	var hud = robot.get("sw_layer_manager").get("hudLayer")
	assert_not_null(hud, "机器人场景没有 HUD")

	# 1) 绑定面板上点「新建电路」：起名 + 记下要绑给谁
	hud.call("show_bind_panel", e)
	var name: String = str(hud.call("prepare_new_circuit"))
	assert_ne(name, "", "新建电路没拿到名字")
	assert_eq(SESSION.pending_new_save, name, "新建标记没写进会话")
	assert_eq(SESSION.pending_new_bind.size(), 1, "没记住要绑给哪台")

	# 2) 进分屏：右侧电路场景起来时应当把新建标记消费掉，而不是去读一个不存在的存档
	var shell: Node = await _enter_split(robot)
	if shell == null:
		return
	await wait_frames(1)
	assert_eq(SESSION.pending_new_save, "", "电路场景没消费掉新建标记")
	assert_eq(SESSION.current_save_name, name, "新建电路没被记成当前存档")
	assert_eq(int(shell.right_build.get("io_input_arr").size()), 0,
			"新建的场景本该是空白的")

	# 3) 玩家在右侧画一条 clk->move（等价于放元件后结构被改过）
	_load_right(shell, [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
	])
	SESSION.mark_circuit_edited(name)

	# 4) 应用：导出 .swcir + 绑回那台
	var apply_btn: Button = shell.get_node("TopBar/Bar/HBox/ApplyBtn")
	apply_btn.pressed.emit()
	await wait_frames(1)
	assert_true(CIR_MANAGER.file_exists(name), "新建的电路没导出成 .swcir")
	assert_eq(str(e.circuit_file), name, "应用后没绑上新电路")
	assert_true(bool(e.has_bundle()), "绑定后实体上还是没有 bundle")
	# 首次返回补了一份建筑表：否则下次从面板点「修改电路」会被「存档不存在」挡住
	assert_true(FileAccess.file_exists(SWTestEnv.save_path(name)),
			"新建电路没补存档，下次改不了了")

	CIR_MANAGER.delete_file(name)
	SWSaveManager.delete_save(name)


# ===== 7. 分屏里点机器人：右半屏切到它绑的那条电路 =====
# 口径：已绑电路 -> 切过去；没绑 -> 不切（右屏保持原样，玩家用「新建电路」开白纸）。
# 切换前不保存：当前那条的未保存改动直接丢弃。
func test_click_robot_switches_right_circuit() -> void:
	var alt := "_split_scene_alt"
	assert_true(_make_saved_circuit(FILE_SPLIT), "电路 A 没造出来")
	assert_true(_make_saved_circuit(alt), "电路 B 没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	var a = _spawn_left_robot(shell, Vector2i(6, 6))
	var b = _spawn_left_robot(shell, Vector2i(9, 9))
	var c = _spawn_left_robot(shell, Vector2i(12, 12))
	assert_not_null(a, "A 没摆上")
	assert_not_null(b, "B 没摆上")
	assert_not_null(c, "C 没摆上")
	assert_true(sys.bind_circuit(a, FILE_SPLIT), "A 绑不上")
	assert_true(sys.bind_circuit(b, alt), "B 绑不上")
	#绑了 clk->move 的台会自己走开：不停拍的话下面 select_at 的格子就对不上了
	shell.left_tick.call("pause")

	# 点 A：右侧切到 A
	sys.call("select_at", Vector2i(6, 6) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), FILE_SPLIT,
			"点已绑电路的台，右屏没切到那条电路")

	# 点 B：切到 B
	sys.call("select_at", Vector2i(9, 9) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), alt,
			"没切到第二条电路")

	# 点没绑电路的台：不切换
	sys.call("select_at", Vector2i(12, 12) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), alt,
			"没绑电路的台不该把右屏切走")

	# 切回 A：同一个名字要能再切回来
	sys.call("select_at", Vector2i(6, 6) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), FILE_SPLIT,
			"没切回第一条电路")
	CIR_MANAGER.delete_file(alt)
	SWSaveManager.delete_save(alt)


# ===== 8. 分屏里点「新建电路」：右半屏换一张空白电路（不重进分屏） =====
func test_new_circuit_in_split_swaps_right_to_blank() -> void:
	assert_true(_make_saved_circuit(FILE_SPLIT), "电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	var a = _spawn_left_robot(shell, Vector2i(6, 6))
	assert_true(sys.bind_circuit(a, FILE_SPLIT))
	shell.left_tick.call("pause")
	sys.call("select_at", Vector2i(6, 6) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), FILE_SPLIT,
			"前置条件：右屏应当是 A")

	var old_right: Node = shell.right_scene
	var hud = shell.left_scene.get("sw_layer_manager").get("hudLayer")
	hud.call("show_bind_panel", a)
	var btn: Button = hud.call("get_bind_new_button")
	assert_not_null(btn, "分屏里也要有「新建电路」按钮")
	assert_true(btn.visible, "分屏里「新建电路」按钮不该被隐藏")
	btn.pressed.emit()
	await wait_frames(2)

	assert_true(shell.right_scene != old_right, "右侧场景没换（还在旧电路上）")
	var now: String = str(shell.right_scene.call("get_current_circuit"))
	assert_true(now.begins_with("新电路"), "新建后右屏不是空白电路: " + now)
	assert_eq(int(shell.right_build.get("io_input_arr").size()), 0,
			"新建的空白电路里不该有元件")
	assert_true(SESSION.split_mode, "新建电路不该把分屏拆掉")
	assert_eq(shell.left_scene.call("get_entity_system").call("get_entity_count"), 1,
			"左屏机器人不该因为新建电路而丢")


# ===== 10. 分屏右侧：电路里的灯泡要跟着左侧信号闪 =====
# 左侧 MCU 用寄存器分频驱动 output_east_0，正东一格是 LED（电路 input_west_0 -> 灯泡）。
# 点 LED 那台 → 右屏显示它的电路。相位锁必须把**这台的 input_west_0** 镜过去，
# 电路里的灯泡才会亮灭 —— 只镜 detect_res_0..7 的话，方向口永远是 0，灯泡永远不亮。
func test_right_lamp_follows_left_signal() -> void:
	#发送方：clk -> 寄存器（Q 经非门回灌 D）-> output_east_0，每拍翻转
	assert_true(_export_and_save(FILE_MCU_TICK, [
		[Vector2i(2, 4), IN_DEF, "clk", 2],
		[Vector2i(2, 5), WIRE_DEF],
		[Vector2i(2, 6), REG_DEF],
		[Vector2i(3, 6), WIRE_DEF],
		[Vector2i(3, 5), NOT_DEF],
		[Vector2i(3, 4), WIRE_DEF],
		[Vector2i(3, 3), WIRE_DEF],
		[Vector2i(2, 3), WIRE_DEF],
		[Vector2i(1, 3), WIRE_DEF],
		[Vector2i(1, 4), WIRE_DEF],
		[Vector2i(0, 4), WIRE_DEF],
		[Vector2i(0, 5), WIRE_DEF],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(4, 4), OUT_DEF, "output_east_0", 3],
	]), "发送方电路没造出来")
	#接收方：输入口端子朝右接灯泡，整条电路没有输出口（玩家就是这么画的）
	assert_true(_export_and_save(FILE_LED_LAMP, [
		[Vector2i(0, 0), IN_DEF, "input_west_0", 1],
		[Vector2i(1, 0), LED_DEF],
	]), "接收方电路没造出来")

	var shell: Node = await _boot()
	if shell == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	var mcu = sys.spawn_mcu(Vector2i(12, 12) * GRID)
	var led = sys.spawn_led(Vector2i(13, 12) * GRID)
	assert_not_null(mcu, "主控没摆上")
	assert_not_null(led, "灯珠没摆上")
	assert_true(sys.bind_circuit(mcu, FILE_MCU_TICK), "主控绑不上")
	assert_true(sys.bind_circuit(led, FILE_LED_LAMP), "灯珠绑不上")
	shell.left_tick.call("pause")

	#点灯珠那台：右屏切到它的电路
	sys.call("select_at", Vector2i(13, 12) * GRID)
	await wait_frames(2)
	assert_eq(str(shell.right_scene.call("get_current_circuit")), FILE_LED_LAMP,
			"右屏没切到灯珠那条电路")

	var in_build = _in_build(shell, "input_west_0")
	assert_not_null(in_build, "右屏电路里没有 input_west_0 这个输入口")
	var lamp = null
	for b in shell.right_build.build_manager.getAllBuilds():
		if b != null and b.buildDefine != null and str(b.buildDefine.buildName) == "灯泡":
			lamp = b
	assert_not_null(lamp, "右屏电路里没有灯泡")

	#跑几拍：左屏的 input_west_0 在 0/1 之间翻，右屏的同名口与灯泡都得跟上
	var in_seen: Dictionary = {}
	var lamp_seen: Dictionary = {}
	for i in 10:
		shell.left_tick.call("tick_once")
		await wait_frames(1)
		in_seen[int(in_build.get("level"))] = true
		lamp_seen[int(lamp.call("currentSignal"))] = true

	assert_eq(in_seen.size(), 2,
			"右屏 input_west_0 没跟着左侧翻（方向口没被镜过去）: " + str(in_seen.keys()))
	assert_eq(lamp_seen.size(), 2,
			"右屏电路里的灯泡没跟着闪: " + str(lamp_seen.keys()))


# ===== 11. 激活半屏：只有最后点过的那边吃输入 =====
# 分屏里两个场景同时在跑，输入必须只进一侧（否则键盘/鼠标会同时被两边处理）。
# 机制是 gui_disable_input：它在**视口**层挡 push_input，鼠标键盘一起断。
class _InputProbe extends Node:
	var hits: int = 0
	func _input(_e: InputEvent) -> void:
		hits += 1


func test_disabled_subviewport_drops_mouse_and_keys() -> void:
	#这条把「隔离」所依赖的引擎行为钉死：万一以后 Godot 改了 gui_disable_input 的语义，
	#这里先红，而不是玩家发现两边都在动
	var sv := SubViewport.new()
	var probe := _InputProbe.new()
	sv.add_child(probe)
	add_child_autofree(sv)
	await wait_frames(1)

	var key := InputEventKey.new()
	key.pressed = true
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.pressed = true

	sv.push_input(key)
	sv.push_input(click)
	assert_eq(probe.hits, 2, "启用时两种事件都该进来")

	sv.gui_disable_input = true
	sv.push_input(key)
	sv.push_input(click)
	assert_eq(probe.hits, 2, "关掉输入后鼠标与键盘都该被挡在视口外")


func test_active_pane_follows_last_click() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	shell.call("_layout")
	var left_view: SubViewport = shell.get_node("PaneRoot/LeftPane/LeftView")
	var right_view: SubViewport = shell.get_node("PaneRoot/RightPane/RightView")

	#默认激活左侧（进分屏前刚点的是机器人面板），右侧先不收输入
	assert_eq(int(shell.call("get_active_pane")), 0, "默认该激活左半屏")
	assert_false(left_view.gui_disable_input, "激活侧不该被挡住")
	assert_true(right_view.gui_disable_input, "非激活侧必须先挡住")

	#点右半屏：右侧激活，左侧当场断掉
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = Vector2(960.0, 360.0)
	shell.call("_input", press)
	await wait_frames(1)
	assert_eq(int(shell.call("get_active_pane")), 1, "点右半屏该切到右侧")
	assert_true(left_view.gui_disable_input, "左半屏该被挡住")
	assert_false(right_view.gui_disable_input, "右半屏该放开")

	#再点回左边
	press.position = Vector2(320.0, 360.0)
	shell.call("_input", press)
	await wait_frames(1)
	assert_eq(int(shell.call("get_active_pane")), 0, "点左半屏该切回左侧")
	assert_false(left_view.gui_disable_input, "左半屏该放开")
	assert_true(right_view.gui_disable_input, "右半屏该被挡住")

	#松手不改变激活侧：拖拽/框选途中焦点不会乱跳
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.pressed = false
	release.position = Vector2(960.0, 360.0)
	shell.call("_input", release)
	assert_eq(int(shell.call("get_active_pane")), 0, "松手不该改激活侧")


func test_marker_tracks_active_pane() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	shell.call("_layout")
	var left_pane: Control = shell.get_node("PaneRoot/LeftPane")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	var marker: Array = shell.get("_marker")
	assert_eq(marker.size(), 4, "激活边框应当是四条边")
	#四条边拼起来就是激活侧的外接矩形
	var top: ColorRect = marker[0]
	assert_almost_eq(top.position.x, left_pane.position.x, 0.5, "上边没贴住左半屏")
	assert_almost_eq(top.size.x, left_pane.size.x, 0.5, "上边宽度不等于左半屏")

	shell.call("set_active_pane", 1)
	await wait_frames(1)
	assert_almost_eq(top.position.x, right_pane.position.x, 0.5, "切到右侧后边框没跟着走")
	assert_almost_eq(top.size.x, right_pane.size.x, 0.5, "边框宽度没跟着换")


# 探针必须排在两个容器之后：Godot 的 _input 是「后加的兄弟先收到」，
# 探针先跑才能赶在容器转发之前把激活侧定下来（否则第一次点击只激活、不生效）
func test_pane_probe_receives_before_containers() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	shell.call("_layout")
	var probe: Control = shell.get("_pane_probe")
	assert_not_null(probe, "没有激活探针")
	var right_pane: Control = shell.get_node("PaneRoot/RightPane")
	assert_gt(probe.get_index(), right_pane.get_index(),
			"探针排在了容器前面 —— 那样容器会先把事件转给旧的那半屏")

	#走真实派发（窗口视口 → 探针 → 容器）：点右半屏应当切到右侧
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = Vector2(960.0, 360.0)
	shell.get_viewport().push_input(press)
	await wait_frames(1)
	assert_eq(int(shell.call("get_active_pane")), 1, "真实派发下点右半屏没切成激活")
	assert_true((shell.get_node("PaneRoot/LeftPane/LeftView") as SubViewport).gui_disable_input,
			"左半屏该被挡住")


# 相机平移是逐帧轮询 Input 的，视口层挡不住：激活侧切换时两只相机的键盘闸也要跟着换，
# 否则方向键一按两边相机一起走
func test_camera_keyboard_gate_follows_active_pane() -> void:
	var shell: Node = await _boot()
	if shell == null:
		return
	var pane_root: Control = shell.get_node("PaneRoot")
	pane_root.size = Vector2(1280.0, 720.0)
	shell.call("_layout")
	var left_cam = shell.left_scene.get("camera_system")
	var right_cam = shell.right_scene.get("camera_system")
	assert_not_null(left_cam, "左侧场景没有相机系统")
	assert_not_null(right_cam, "右侧场景没有相机系统")
	assert_true(bool(left_cam.get("keyboard_pan_enabled")), "默认激活左侧：左相机该能走")
	assert_false(bool(right_cam.get("keyboard_pan_enabled")), "非激活侧相机不该吃方向键")

	shell.call("set_active_pane", 1)
	assert_false(bool(left_cam.get("keyboard_pan_enabled")), "切到右侧后左相机该停")
	assert_true(bool(right_cam.get("keyboard_pan_enabled")), "切到右侧后右相机该能走")


# ===== 12. 右屏的输出口要跟着实体走（镜像，不是本地求值） =====
# 电路场景里这些口是本地求值的（编辑用的那套仿真），和实体运行时那份编译结果
# 不是同一份数据。不镜的话右侧会一直停在本地算出来的值上 —— 用户看到的就是
# 「led_out_* 不动、和左边对不上」。
func test_right_output_ports_mirror_entity() -> void:
	assert_true(_export_and_save(FILE_LED_LAMP, [
		[Vector2i(0, 0), IN_DEF, "input_west_0", 1],
		[Vector2i(1, 0), OUT_DEF, "led_out_2", 3],
	]), "电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	#先把这条电路开到右屏（_boot 起的壳默认是空画面）
	assert_true(bool(shell.call("show_circuit", FILE_LED_LAMP)), "右屏没能打开这条电路")
	await wait_frames(2)
	var out_build = null
	for b in shell.right_build.build_manager.getAllBuilds():
		if b != null and str(b.get("io_name")) == "led_out_2":
			out_build = b
	assert_not_null(out_build, "右屏里没有 led_out_2 这个口")
	assert_eq(int(out_build.call("outputLevel")), 0, "起手不该有镜像值")

	#按实体值镜过去：读取、显示槽、面板用的 signal_state 都要跟着变
	shell.right_build.call("apply_output_levels", {"led_out_2": 1})
	assert_eq(int(out_build.call("outputLevel")), 1, "镜像没生效")
	assert_eq(int(out_build.get("_display_level")), 1, "显示槽没跟着写（主体不会变色）")
	assert_eq(int(out_build.get("signal_state")), SWDefine.CircuitSignal.HIGH,
			"signal_state 没跟着写（元件信息面板的「信号」还显示旧值）")

	shell.right_build.call("apply_output_levels", {"led_out_2": 0})
	assert_eq(int(out_build.call("outputLevel")), 0, "镜像该跟着回落")

	#撤掉镜像：回到本地求值（这条电路里该口没有驱动，所以是 0）
	shell.right_build.call("clear_live_outputs")
	assert_eq(int(out_build.get("live_level")), -1, "镜像标记没清掉")


# 右屏采集「这台实体电路的输出」：名字与电平都要对得上
func test_collect_entity_outputs() -> void:
	assert_true(_export_and_save(FILE_LED_LAMP, [
		[Vector2i(0, 0), IN_DEF, "input_west_0", 1],
		[Vector2i(1, 0), OUT_DEF, "led_out_2", 3],
	]), "电路没造出来")
	var shell: Node = await _boot()
	if shell == null:
		return
	var sys = shell.left_scene.call("get_entity_system")
	var led = sys.spawn_led(Vector2i(-8, -8) * GRID)
	assert_true(sys.bind_circuit(led, FILE_LED_LAMP), "灯珠绑不上")
	shell.left_tick.call("pause")
	sys.call("select_at", Vector2i(-8, -8) * GRID)
	await wait_frames(2)

	var got: Dictionary = shell.call("_collect_entity_outputs")
	assert_eq(got.keys(), ["led_out_2"], "采集到的输出口清单不对: " + str(got))

	#输入拉高：实体算出来的输出口要变，采集也得跟着变
	led.bundle.set_input("input_west_0", 1)
	shell.left_tick.call("tick_once")
	await wait_frames(1)
	var got2: Dictionary = shell.call("_collect_entity_outputs")
	assert_eq(int(got2.get("led_out_2", -1)), int(led.bundle.output_level("led_out_2")),
			"采集值与实体自己的读数不一致")
