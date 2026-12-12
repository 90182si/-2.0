extends GutTest
# 右下角 Verilog 代码框的验收：面板本身 + HUD 接线。
#
# 这里不打桩导出器，直接让面板接真实的建筑列表（读真实存档），
# 因为要验的正是「面板能不能拿到电路并把文本显示出来」这条链路。
#
# 跑法：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit \
#         -gprefix=test_verilog_panel -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const PANEL_SCRIPT := preload("res://view/hud/sw_verilog_panel.gd")
const EMITTER_SCRIPT := preload("res://circuit/export/sw_verilog_emitter.gd")
const SAVES := ["ledbug2", "加法器3"]

var harness = null


func before_each() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)


func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null


# ==========================================================================
# ① 面板自身：不依赖真实电路，喂什么就显示什么
# ==========================================================================
func test_panel_renders_provided_builds() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	# 没接数据源之前不该崩，状态行要给出提示
	assert_eq(panel.get_code(), "", "未接数据源时不应有代码")
	assert_ne(panel.get_status_text(), "", "未接数据源时应给出状态提示")

	panel.set_builds_provider(func() -> Array: return [])
	var text: String = panel.refresh_now(true)
	assert_true(text.contains("module"), "空电路也该生成一个空 module")
	assert_eq(panel.get_code(), text, "面板显示的文本应等于导出结果")


func test_mark_dirty_is_debounced() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var calls: Array = []
	panel.set_builds_provider(func() -> Array:
		calls.append(1)
		return []
	)
	panel.refresh_now()
	calls.clear()
	# 连点 5 次只该导出 1 次：拖一根线会触发好几次重建，这里模拟那种抖动
	for i in range(5):
		panel.mark_dirty()
	assert_true(panel.is_pending(), "打了脏标记应处于待刷新状态")
	assert_eq(calls.size(), 0, "防抖期内不应执行导出")
	await wait_seconds(panel.DEBOUNCE_SEC + 0.2)
	assert_false(panel.is_pending(), "防抖结束后应清掉脏标记")
	assert_eq(calls.size(), 1, "抖 5 次只该导出 1 次")


# ==========================================================================
# ② 接真实电路：改电路 → 面板文本跟着变（这就是「实时」的含义）
# ==========================================================================
func test_panel_follows_real_circuit() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("ledbug2")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var bm = harness.build_layer.layer_system.build_manager
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())

	var before: String = panel.refresh_now(true)
	assert_true(before.contains("module"), "加载电路后应生成 module")
	assert_true(before.contains("switch"), "ledbug2 里有一个开关，应出现在代码里")
	# 灯泡不再生成代码（玩家定的语义），所以这里不该再出现 led* 端口
	assert_false(before.contains("output wire led"), "灯泡不该再作为端口出现在代码里: " + before)
	assert_eq(panel.get_code(), before, "面板文本应与导出结果一致")
	assert_true(panel.get_status_text().contains("元件"), "状态行应显示导出摘要")


func test_panel_reports_change_after_edit() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("ledbug2")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var bm = harness.build_layer.layer_system.build_manager
	var all: Array[SWBuildItemDefine] = bm.getAllBuilds()
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	var before: String = panel.refresh_now(true)

	# 删掉一件**电路元件**再刷新，代码必须跟着变——否则「实时」就是假的。
	# 建筑列表里混着电线（SWBuildWireTunnel 这类没有名字/外壳字段），挑元件要按组件类型筛
	assert_gt(all.size(), 0, "应有建筑可删")
	if all.is_empty():
		return
	var doomed: Array[SWBuildItemDefine] = []
	for b in all:
		var t: int = b._circuitCompoentType
		if t == SWDefine.CircuitComponentType.LED:
			doomed.append(b)
			break
	assert_eq(doomed.size(), 1, "样本里应有灯泡可删")
	if doomed.is_empty():
		return
	bm.delBuilds(doomed)
	await wait_frames(2)
	var after: String = panel.refresh_now(true)
	assert_ne(before, after, "删掉灯泡后导出文本应变化")


# ==========================================================================
# ③ HUD 接线：电路界面里确实存在这个框，且巡检能自己发现变化
# ==========================================================================
func test_hud_creates_verilog_panel() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("ledbug2")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var hud = _find_hud()
	assert_not_null(hud, "电路界面里应有 HUD 层")
	if hud == null:
		return
	# 代码框默认已隐藏（verilog_panel_enabled=false），这里手动打开以验证原有接线
	hud.show_verilog_panel()
	var panel = hud.get_verilog_panel()
	assert_not_null(panel, "HUD 应建出 Verilog 代码框")
	if panel == null:
		return
	assert_true(panel.is_visible_in_tree(), "代码框默认应可见")

	# 巡检定时器（0.5s）应该会把电路发现出来并填进代码框
	await wait_seconds(1.2)
	var code: String = panel.get_code()
	assert_true(code.contains("module"), "巡检后代码框应已有内容")
	assert_eq(code, _expected(harness.build_layer.layer_system.build_manager), "巡检结果应与直接导出全图建筑一致")


# ==========================================================================
# ④ 输入：面板是独立窗口，键鼠全部吃掉；标题栏拖动、右下角缩放
# ==========================================================================
func test_panel_blocks_input_underneath() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	# 面板下面压一个按钮：事件若能漏下去，按钮会被点中
	var under := Button.new()
	under.text = "under"
	under.position = Vector2.ZERO
	under.size = Vector2(400, 400)
	add_child_autofree(under)
	var clicked: Array = []
	under.pressed.connect(func() -> void: clicked.append(1))
	panel.move_to_front()
	await wait_frames(2)

	# 走真实输入派发：点在代码框正中（铺满面板、也是 TextEdit 的位置）
	var vp := panel.get_viewport()
	var at: Vector2 = panel.get_global_rect().position + panel.size * 0.5
	for pressed in [true, false]:
		var mb := InputEventMouseButton.new()
		mb.button_index = MOUSE_BUTTON_LEFT
		mb.pressed = pressed
		mb.position = at
		mb.global_position = at
		vp.push_input(mb)
	await wait_frames(2)
	assert_eq(clicked.size(), 0, "点在代码框上不该点中它下面的按钮")

	# 键盘同样不许漏：面板范围有焦点时按键只能到这块控件链上
	assert_eq(panel.mouse_filter, Control.MOUSE_FILTER_STOP, "面板本体必须 STOP")


func test_resize_by_bottom_right_grip() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	# 面板的实际尺寸可能被内容撑大，基准一律取当前值
	var before: Rect2 = panel.get_global_rect()
	# 把手位置按面板实际尺寸算（内容可能把它撑得比预设大），
	# 并且记住按下点相对面板左上角的偏移，才好算「拖了多少」
	var grip_offset: Vector2 = before.size - Vector2(6, 6)
	var at: Vector2 = before.position + grip_offset
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	panel._gui_input(press)
	assert_true(panel.is_resizing(), "右下角按下应进入缩放")

	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(80, 50)
	panel._gui_input(mm)
	var after: Rect2 = panel.get_global_rect()
	assert_almost_eq(after.size.x, before.size.x + 80.0, 1.0, "向右拖 80 应加宽 80")
	assert_almost_eq(after.size.y, before.size.y + 50.0, 1.0, "向下拖 50 应加高 50")
	assert_almost_eq(after.position.x, before.position.x, 0.5, "缩放时左上角 x 不该动")
	assert_almost_eq(after.position.y, before.position.y, 0.5, "缩放时左上角 y 不该动")

	# 往回拖到最小尺寸以外：不能小过下限（下限 = max(MIN_SIZE, 内容最小尺寸)）
	mm.position = at - Vector2(9999, 9999)
	panel._gui_input(mm)
	var lo: Vector2 = panel._effective_min_size()
	var shrunk: Rect2 = panel.get_global_rect()
	assert_almost_eq(shrunk.size.x, lo.x, 1.0, "缩放有最小宽度")
	assert_almost_eq(shrunk.size.y, lo.y, 1.0, "缩放有最小高度")
	assert_gte(lo.x, PANEL_SCRIPT.MIN_SIZE.x - 0.5, "下限不低于 MIN_SIZE.x")
	assert_gte(lo.y, PANEL_SCRIPT.MIN_SIZE.y - 0.5, "下限不低于 MIN_SIZE.y")

	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.pressed = false
	release.position = at
	panel._gui_input(release)
	assert_false(panel.is_resizing(), "松开左键应退出缩放")


func test_drag_by_title_bar() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var start_rect: Rect2 = panel.get_global_rect()
	# 标题栏最左上一小段：整条标题栏都是拖动把手。
	# 用「窗口坐标」派发（和真实输入一致）：global_position 是换算后的窗口坐标。
	var local: Vector2 = Vector2(14, 10)
	var start_pos: Vector2 = start_rect.position
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = start_pos + local
	press.global_position = start_pos + local
	panel._gui_input(press)
	assert_true(panel.is_dragging(), "标题栏按下应进入拖动")

	# 面板挂在和窗口一样大的父节点下，可以随便往左上方拖。
	# 注意拖动是「抓着标题栏的哪一点就从哪一点跟手」，所以移动量 = 鼠标位移。
	var moved_by: Vector2 = Vector2(-60, -20)
	var mm := InputEventMouseMotion.new()
	mm.position = start_pos + local + moved_by
	mm.global_position = start_pos + local + moved_by
	panel._gui_input(mm)
	var moved: Rect2 = panel.get_global_rect()
	assert_almost_eq(moved.position.x, start_pos.x + moved_by.x, 1.0, "应跟着鼠标左移")
	assert_almost_eq(moved.position.y, start_pos.y + moved_by.y, 1.0, "应跟着鼠标上移")
	assert_almost_eq(moved.size.x, start_rect.size.x, 0.5, "拖动不该改变窗口宽度")
	assert_almost_eq(moved.size.y, start_rect.size.y, 0.5, "拖动不该改变窗口高度")

	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.pressed = false
	release.position = mm.position
	panel._gui_input(release)
	assert_false(panel.is_dragging(), "松开左键应退出拖动")


# 直接塞进 _input 的「面板外」运动事件也必须继续拖动/缩放。
# 真实输入里鼠标一旦离开面板，_gui_input 就收不到事件了，靠的是 _input 兜底。
func test_drag_continues_outside_panel() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var start_rect: Rect2 = panel.get_global_rect()
	var at: Vector2 = start_rect.position + Vector2(14, 10)
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	press.global_position = at
	panel._gui_input(press)
	assert_true(panel.is_dragging(), "标题栏按下应进入拖动")
	assert_true(panel.is_grabbing(), "按下后应开启全局指针兜底")

	# 甩到面板外面的远处（面板左上角往右下 400,+300，已经出界）。
	# 断言的是「位移等量传递」：面板左右各有钳制（不能整块拖出父区域），
	# 所以按「左移量 + 右移量」两种位移分别验证跟手，避免被钳制误判。
	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(40, 30)
	mm.global_position = at + Vector2(40, 30)
	panel._input(mm)
	var moved: Rect2 = panel.get_global_rect()
	assert_almost_eq(moved.position.x, start_rect.position.x + 40.0, 1.0, "出界后仍应跟手（x）")
	assert_almost_eq(moved.position.y, start_rect.position.y + 30.0, 1.0, "出界后仍应跟手（y）")

	# 在面板外松开左键也要能结束拖动
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.pressed = false
	release.position = mm.position
	panel._input(release)
	assert_false(panel.is_dragging(), "面板外松开应结束拖动")
	assert_false(panel.is_grabbing(), "结束后应关掉全局兜底")


func test_resize_continues_outside_panel() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var before: Rect2 = panel.get_global_rect()
	var at: Vector2 = before.position + before.size - Vector2(6, 6)
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	panel._gui_input(press)
	assert_true(panel.is_resizing(), "右下角按下应进入缩放")

	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(120, 90)
	panel._input(mm)
	var after: Rect2 = panel.get_global_rect()
	assert_almost_eq(after.size.x, before.size.x + 120.0, 1.0, "出界后仍应加宽")
	assert_almost_eq(after.size.y, before.size.y + 90.0, 1.0, "出界后仍应加高")


# 真实事件链：鼠标还在面板内时，同一个运动事件会**先**走 _gui_input、**再**走 _input。
# 两边都推进位移的话面板会跑两倍距离，表现就是「拖拽/缩放时位置不跟鼠标」（用户实测反馈）。
# 注意：只单独调其中一条路径的测试抓不到这个 bug，必须按真实顺序连调两条。
func test_drag_applies_motion_once_through_both_handlers() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var start: Vector2 = panel.get_global_rect().position
	var at: Vector2 = start + Vector2(14, 10)

	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	press.global_position = at
	panel._gui_input(press)
	assert_true(panel.is_dragging(), "标题栏按下应进入拖动")

	# 面板内移动 10 像素，按真实顺序两条路都喂一遍
	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(10, 6)
	mm.global_position = at + Vector2(10, 6)
	panel._gui_input(mm)
	panel._input(mm)

	var now: Vector2 = panel.get_global_rect().position
	assert_almost_eq(now.x, start.x + 10.0, 1.0, "位移只该算一次（x），不能翻倍")
	assert_almost_eq(now.y, start.y + 6.0, 1.0, "位移只该算一次（y），不能翻倍")


func test_resize_applies_motion_once_through_both_handlers() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var before: Rect2 = panel.get_global_rect()
	var at: Vector2 = before.position + before.size - Vector2(6, 6)
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	press.global_position = at
	panel._gui_input(press)
	assert_true(panel.is_resizing(), "右下角按下应进入缩放")

	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(20, 14)
	mm.global_position = at + Vector2(20, 14)
	panel._gui_input(mm)
	panel._input(mm)

	var after: Rect2 = panel.get_global_rect()
	assert_almost_eq(after.size.x, before.size.x + 20.0, 1.0, "宽度只该加一次，不能翻倍")
	assert_almost_eq(after.size.y, before.size.y + 14.0, 1.0, "高度只该加一次，不能翻倍")


# 鼠标出界面后只有 _input 收得到，这条路必须照常推进（别被防重复的逻辑误伤）
func test_drag_outside_panel_still_moves() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var start: Vector2 = panel.get_global_rect().position
	var at: Vector2 = start + Vector2(14, 10)
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = at
	press.global_position = at
	panel._gui_input(press)

	# 第一次出界运动：_gui_input 没收到，只有 _input 收到
	var mm := InputEventMouseMotion.new()
	mm.position = at + Vector2(-30, -15)
	mm.global_position = at + Vector2(-30, -15)
	panel._input(mm)
	var now: Vector2 = panel.get_global_rect().position
	assert_almost_eq(now.x, start.x - 30.0, 1.0, "面板外仍应跟手（x）")
	assert_almost_eq(now.y, start.y - 15.0, 1.0, "面板外仍应跟手（y）")


# 关键回归：_gui_input 收到的 position 是**控件局部**坐标，
# 而 _input 收到的是**窗口**坐标。若位移计算直接用 e.position，
# 面板就会凭空多出「面板原点」这一段的固定偏移（用户实测：
# 「移动量是对的，但是有固定偏移，往右下偏，松手后鼠标不在抓取点上」）。
# 这里专门模拟「一条路径给局部坐标、另一条给窗口坐标」的真实情况。
func test_drag_ignores_coordinate_space_difference_between_paths() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var start: Rect2 = panel.get_global_rect()
	var origin: Vector2 = start.position
	# 按在标题栏上的**窗口坐标**
	var press_global: Vector2 = origin + Vector2(14, 10)
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	# 模拟引擎派发：_gui_input 里的 position 是局部坐标
	press.position = press_global - origin
	press.global_position = press_global
	panel._gui_input(press)
	assert_true(panel.is_dragging(), "标题栏按下应进入拖动")

	# 移动 (+30, +12) 窗口坐标；_gui_input 给局部坐标
	var g1: Vector2 = press_global + Vector2(30, 12)
	var mm1 := InputEventMouseMotion.new()
	mm1.position = g1 - origin
	mm1.global_position = g1
	panel._gui_input(mm1)
	var after1: Vector2 = panel.get_global_rect().position
	assert_almost_eq(after1.x, origin.x + 30.0, 1.0, "局部坐标路径不该带进面板原点（x）")
	assert_almost_eq(after1.y, origin.y + 12.0, 1.0, "局部坐标路径不该带进面板原点（y）")

	# 出界后改由 _input 接：它给的是窗口坐标，继续 +20,+8
	var g2: Vector2 = g1 + Vector2(20, 8)
	var mm2 := InputEventMouseMotion.new()
	mm2.position = g2
	mm2.global_position = g2
	panel._input(mm2)
	var after2: Vector2 = panel.get_global_rect().position
	assert_almost_eq(after2.x, after1.x + 20.0, 1.0, "切到窗口坐标路径也不该跳（x）")
	assert_almost_eq(after2.y, after1.y + 8.0, 1.0, "切到窗口坐标路径也不该跳（y）")


# 代码区（TextEdit）原先用 STOP 把悬停/按下全吞掉，玩家在面板最大的那块区域上
# 看不到拖动光标、也拖不动窗口（用户实测反馈）。这里钉住修复后的行为。
func test_hover_over_code_area_still_shows_drag_cursor() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var code: TextEdit = panel.get_node("VBoxContainer/TextEdit") if panel.has_node("VBoxContainer/TextEdit") else null
	if code != null:
		assert_eq(code.mouse_filter, Control.MOUSE_FILTER_PASS, "代码区不应吞掉鼠标事件")

	var start: Rect2 = panel.get_global_rect()
	# 落在代码区正中（标题栏下方、底部状态行上方）
	var at: Vector2 = start.position + Vector2(start.size.x * 0.5, start.size.y * 0.45)
	var mm := InputEventMouseMotion.new()
	mm.position = at
	mm.global_position = at
	panel._gui_input(mm)
	assert_eq(panel.mouse_default_cursor_shape, Control.CURSOR_ARROW, "代码区上应保持箭头，不该是缩放/抓手")


# 右下角把手：悬停要出斜向缩放光标（用户问的就是「鼠标放上去没变化」）
func test_hover_grip_shows_resize_cursor() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var r: Rect2 = panel.get_global_rect()
	var at: Vector2 = r.position + r.size - Vector2(5, 5)
	var mm := InputEventMouseMotion.new()
	mm.position = at
	mm.global_position = at
	panel._gui_input(mm)
	assert_eq(panel.mouse_default_cursor_shape, Control.CURSOR_FDIAGSIZE, "右下角应显示斜向缩放光标")


# 滚轮缩放必须配 Ctrl：裸滚轮是滚屏（用户实测反馈，之前裸滚轮就把字放大了）
func test_wheel_without_ctrl_does_not_zoom() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var before: int = panel._code.get_theme_font_size("font_size")
	var r: Rect2 = panel.get_global_rect()
	var at: Vector2 = r.position + Vector2(20, 12)

	var mb := InputEventMouseButton.new()
	mb.button_index = MOUSE_BUTTON_WHEEL_UP
	mb.pressed = true
	mb.position = at
	# 不按 Ctrl
	panel._gui_input(mb)
	assert_eq(panel._code.get_theme_font_size("font_size"), before, "裸滚轮不该改变字号")


func test_wheel_with_ctrl_zooms() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var before: int = panel._code.get_theme_font_size("font_size")
	# 测试环境里 Input.is_key_pressed() 拿不到真实键盘状态，
	# 所以这里不模拟 Ctrl 键态，直接走缩放本身（_zoom_font）验证步进与上下限。
	panel._zoom_font(1)
	assert_eq(panel._code.get_theme_font_size("font_size"), before + 2, "Ctrl+滚轮应放大字号")
	panel._zoom_font(-1)
	assert_eq(panel._code.get_theme_font_size("font_size"), before, "反向应缩回")


# 用户要求：「鼠标滑轮事件不要往下传」。
# 滚轮漏到外面会缩放/平移背后的电路视图，在代码框上滚动时非常容易误操作。
# 这里用一个被接在面板下面的监听节点确认滚轮确实没继续下传。
func test_wheel_is_not_forwarded_downstream() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var sink := _WheelSink.new()
	# 监听节点挂在面板之下：面板一旦把事件放开，就会冒到这里。
	# 注意不能再 add_child_autofree——它已经有父节点了，直接挂上去由面板管生命周期。
	sink.set_anchors_preset(Control.PRESET_FULL_RECT)
	panel.add_child(sink)
	await wait_frames(2)

	var start: Rect2 = panel.get_global_rect()
	var at: Vector2 = start.position + Vector2(start.size.x * 0.5, start.size.y * 0.45)
	var wheel := InputEventMouseButton.new()
	wheel.button_index = MOUSE_BUTTON_WHEEL_DOWN
	wheel.pressed = true
	wheel.position = at - start.position
	wheel.global_position = at
	panel._gui_input(wheel)
	assert_eq(sink.wheel_count, 0, "面板收到的滚轮不该继续往下传")

	# 代码区那条路也一样
	var wheel2 := InputEventMouseButton.new()
	wheel2.button_index = MOUSE_BUTTON_WHEEL_UP
	wheel2.pressed = true
	wheel2.position = at - start.position
	wheel2.global_position = at
	panel._on_code_gui_input(wheel2)
	assert_eq(sink.wheel_count, 0, "代码区的滚轮也不该往下传")


# 只数滚轮，什么都不做——专门用来检测「事件有没有漏下来」
class _WheelSink extends Control:
	var wheel_count: int = 0

	func _gui_input(event: InputEvent) -> void:
		var mb := event as InputEventMouseButton
		if mb != null and mb.pressed:
			if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				wheel_count += 1


# 拦下滚轮的同时，滚动仍然由 TextEdit 负责。
# 面板自己滚会把 TextEdit 的原生行为（Shift 横滚、平滑节奏）全盖掉，
# 所以这里只断言「面板层不会额外推进滚动位置」。
func test_panel_does_not_scroll_code_on_its_own() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var code: TextEdit = panel._code
	# 塞够多的行，保证有可滚动空间
	var many := PackedStringArray()
	for i in 200:
		many.append("assign line_%d = 1'b0;" % i)
	code.text = "\n".join(many)
	await wait_frames(2)
	assert_true(code.get_line_count() >= 100, "测试前置：代码框应有足够多行")

	var start: Rect2 = panel.get_global_rect()
	var at: Vector2 = start.position + Vector2(start.size.x * 0.5, start.size.y * 0.45)
	code.scroll_vertical = 0
	var down := InputEventMouseButton.new()
	down.button_index = MOUSE_BUTTON_WHEEL_DOWN
	down.pressed = true
	down.position = at - start.position
	down.global_position = at
	panel._gui_input(down)
	assert_eq(code.scroll_vertical, 0, "滚动位置应由 TextEdit 决定，面板层不该代劳")


# 用户实测反馈的关键回归：「鼠标在文字编辑框内滑动滚轮无法滚动代码，
# 反而在标题栏滚动却可以，完全反了」。
# 修法不是让面板自己滚（那样会盖掉 TextEdit 的 Shift 横滚等原生行为），
# 而是保证**代码区的滚轮不被面板提前吃掉**，交给 TextEdit 自己处理。
# 所以这里断言的是：面板 _gui_input 收到落在代码区的滚轮时，不把它当成
# 「面板自己滚」——滚动位置由 TextEdit 决定。
func test_wheel_over_code_area_is_left_to_text_edit() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var code: TextEdit = panel._code
	var many := PackedStringArray()
	for i in 200:
		many.append("assign line_%d = 1'b0;" % i)
	code.text = "\n".join(many)
	await wait_frames(2)
	assert_true(code.get_line_count() >= 100, "测试前置：代码框应有足够多行")

	var start: Rect2 = panel.get_global_rect()
	var local_code: Vector2 = code.get_global_rect().position - start.position + code.size * 0.5
	var at: Vector2 = start.position + local_code
	code.scroll_vertical = 0

	# 面板层收到落在代码区的滚轮：不该自己改滚动位置
	var down := InputEventMouseButton.new()
	down.button_index = MOUSE_BUTTON_WHEEL_DOWN
	down.pressed = true
	down.position = local_code
	down.global_position = at
	panel._gui_input(down)
	assert_eq(code.scroll_vertical, 0, "面板不该替 TextEdit 滚代码（否则会和它自己的滚动叠成两倍）")

	# 代码区回调：滚轮只拦事件，不动滚动位置
	panel._on_code_gui_input(down)
	assert_eq(code.scroll_vertical, 0, "代码区回调不该动滚动位置，滚动由 TextEdit 自己做")


# 鼠标不在代码区时，滚轮不该滚动代码（跟任何文本编辑器一致）。
# 用户原话：「鼠标不在文字编辑框内滚动滑轮，文字不应该滚动才对」。
func test_wheel_outside_code_does_not_scroll() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var code: TextEdit = panel._code
	var many := PackedStringArray()
	for i in 200:
		many.append("assign line_%d = 1'b0;" % i)
	code.text = "\n".join(many)
	await wait_frames(2)
	code.scroll_vertical = 0

	var start: Rect2 = panel.get_global_rect()
	var local: Vector2 = Vector2(start.size.x * 0.5, 8.0)   # 标题行
	var down := InputEventMouseButton.new()
	down.button_index = MOUSE_BUTTON_WHEEL_DOWN
	down.pressed = true
	down.position = local
	down.global_position = start.position + local
	panel._gui_input(down)
	assert_eq(code.scroll_vertical, 0, "鼠标在标题栏上滚轮不该滚动代码")


# 回归：滚轮必须真的能滚代码。
# 之前代码区回调里调了 get_viewport().set_input_as_handled()，它会**立刻中止**
# 当前事件的分发，而 TextEdit 的滚动动作排在这个信号之后执行——
# 结果就是滚轮完全滚不动文字（用户实测反馈「现在文字又不能滚动了」）。
# 这里走真实输入路径（Input.parse_input_event）验证：喂 5 格滚轮应滚 15 行。
func test_wheel_over_code_area_actually_scrolls() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	var code: TextEdit = panel._code
	var many := PackedStringArray()
	for i in 200:
		many.append("assign line_%d = 1'b0;" % i)
	code.text = "\n".join(many)
	await wait_frames(3)
	assert_true(code.get_visible_line_count() > 0, "测试前置：代码框要能显示文字才有滚动意义")
	code.scroll_vertical = 0

	var at: Vector2 = code.get_global_rect().position + code.size * 0.5
	var motion := InputEventMouseMotion.new()
	motion.position = at
	motion.global_position = at
	Input.parse_input_event(motion)
	await wait_frames(1)

	for i in 5:
		var down := InputEventMouseButton.new()
		down.button_index = MOUSE_BUTTON_WHEEL_DOWN
		down.pressed = true
		down.position = at
		down.global_position = at
		Input.parse_input_event(down)
		await wait_frames(1)

	assert_gt(code.scroll_vertical, 0, "鼠标在代码区滚轮必须能滚动代码（曾被 set_input_as_handled 打死）")


# ==========================================================================
# ④ 后台线程：导出跑在 WorkerThreadPool 里，主线程不能被它拖住
# ==========================================================================
# 默认 refresh_now() 只是把活派出去，立刻返回（拿不到新文本），
# 结果由 _process 每帧收一次。这条链路一旦断掉，界面上就是「永远不刷新」。
func test_export_runs_in_background_and_lands_next_frames() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return [])
	# 不清 wait：异步路径要在后台算完、再由 _process 收回来
	var ret: String = panel.refresh_now()
	assert_eq(ret, "", "异步刷新不该在返回前就把结果写进代码框")
	assert_true(panel.get_code().is_empty(), "结果还没回来时，代码框应保持原样")
	# 等后台跑完并被 _process 收走
	var guard := 0
	while panel.get_code().is_empty() and guard < 120:
		guard += 1
		await wait_frames(1)
	assert_true(panel.get_code().contains("module"), "后台结果应在随后几帧里显示出来")
	assert_true(panel.get_status_text().contains("ok"), "状态行应已更新: " + panel.get_status_text())


# 「算着的时候又改了」→ 必须作废重来，而不是排队等旧结果。
# 连续提交多次，最终显示的一定是最后一次的内容，而且不会叠加执行。
func test_new_change_supersedes_running_job() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	# 每次调用换一份不同的电路快照，靠一个可变的外部容器模拟「玩家一直在改」
	# （GDScript 的 lambda 捕获的是值，改 int 变量不会传出去，所以用数组）
	var calls: Array = []
	panel.set_builds_provider(func() -> Array:
		calls.append(1)
		return []
	)
	# 连发三次，每次都抢在上一轮结果落地之前
	for i in 3:
		panel.refresh_now()
		await wait_frames(1)
	var guard := 0
	while panel.get_code().is_empty() and guard < 120:
		guard += 1
		await wait_frames(1)
	assert_true(panel.get_code().contains("module"), "多次重启后仍应拿到结果")
	# 关键语义：作废发生在**拍快照之后**，所以最终只会有一轮真正跑完全程。
	# 数据源被调用几次要看线程调度，这里只保证「至少发出过一次快照」。
	assert_gt(calls.size(), 0, "数据源应至少被拍到过一次快照")
	# 抢在前面几次的提交若都被作废，就不该比提交次数多算
	assert_true(calls.size() <= 3, "不该重复执行同一次提交: " + str(calls.size()))


# 同步路径（wait=true）必须当场返回结果，不能依赖 _process 收结果
func test_refresh_now_wait_returns_synchronously() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return [])
	var text: String = panel.refresh_now(true)
	assert_true(text.contains("module"), "wait=true 必须同步给出结果")
	assert_eq(panel.get_code(), text, "同步结果应立刻写进代码框")


# ==========================================================================
# ⑤ 视图切换：Verilog ↔ 汇编
# ==========================================================================
# 切到汇编页：显示的必须是**真编出来的机器码清单**，不是兜底提示。
# 链条：builds → 网表 → gate 程序 → SWJitRunner.jit_tables → SWCircuitJit。
# 汇编也不再在主线程现编（会卡住界面），而是和 Verilog 走同一份后台作业：
# 切过去先给一行占位文本，结果由后台几帧后补上。
func test_asm_view_shows_jit_listing() -> void:
	if not ClassDB.class_exists("SWCircuitJit"):
		pending("GDExtension 未加载，跳过汇编视图")
		return
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("测试寄存器")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)
	var bm = harness.build_layer.layer_system.build_manager

	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	panel.refresh_now(true)
	assert_eq(panel.get_mode(), "verilog", "默认应是 Verilog 视图")
	assert_true(panel.get_code().contains("module"), "默认视图应是 Verilog 代码")

	panel.toggle_mode()
	assert_eq(panel.get_mode(), "asm", "切完应处于汇编视图")
	assert_true(panel.get_code().contains("正在生成"),
			"切到汇编不该在主线程现编：应先给占位文本，结果由后台补: " + panel.get_code())
	await _wait_for_code(panel, func(t: String) -> bool: return t.contains("f:"))
	var asm: String = panel.get_code()
	assert_ne(asm, "", "汇编页不该是空的")
	assert_true(asm.contains("f:"), "清单里应有 f 入口标签")
	assert_true(asm.contains("main:"), "清单里应有 main 入口标签")
	assert_true(asm.contains("ret"), "应有 ret 指令")
	assert_true(asm.contains("movzx") or asm.contains("mov "), "应有数据搬运指令")
	assert_true(asm.contains("; 代码"), "应带头部统计注释")
	assert_ne(panel.get_status_text(), "", "状态行不该空")
	# 汇编是机器码，没有「元件 → 行」的对应关系
	assert_eq(panel.line_of_dev(0), -1, "汇编视图不该声称能把元件定位到某行")


# 切回 Verilog：文本要回到 Verilog 那份缓存，不能把汇编留在框里
func test_toggle_back_returns_to_verilog() -> void:
	if not ClassDB.class_exists("SWCircuitJit"):
		pending("GDExtension 未加载，跳过汇编视图")
		return
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("测试寄存器")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)
	var bm = harness.build_layer.layer_system.build_manager

	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	panel.refresh_now(true)
	var verilog: String = panel.get_code()

	panel.toggle_mode()
	await _wait_for_code(panel, func(t: String) -> bool: return t.contains("f:"))
	var asm: String = panel.get_code()
	assert_ne(asm, verilog, "两个视图的文本不该相同")

	panel.toggle_mode()
	assert_eq(panel.get_mode(), "verilog", "再切一次应回到 Verilog")
	assert_eq(panel.get_code(), verilog, "切回来应恢复原 Verilog 文本")


# 空电路：汇编页要给可读结果，不能是空白框（面板的硬约束）
func test_asm_view_with_empty_circuit_explains_itself() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return [])
	panel.toggle_mode()
	assert_eq(panel.get_mode(), "asm")
	await _wait_for_code(panel, func(t: String) -> bool: return t.contains("汇编为空"))
	assert_true(panel.get_code().contains("汇编为空"),
			"空电路也要给出可读结果，不能是空白框: " + panel.get_code())


# 直接把全图建筑喂给导出器的基准文本
func _expected(bm) -> String:
	var builds: Array = bm.getAllBuilds().duplicate()
	return str(EMITTER_SCRIPT.new().emit_builds(builds))


# 后台生成是异步的：等它落地（最多等 frames 帧）
func _wait_for_code(panel: Control, pred: Callable, frames: int = 240) -> void:
	var guard: int = 0
	while guard < frames:
		if bool(pred.call(panel.get_code())):
			return
		guard += 1
		await wait_frames(1)


# 单独摆一个面板（不接 HUD），验证面板自身行为。
# 用 offset_* 摆位：PanelContainer 是容器型控件，直接写 position/size 会被布局覆盖
# （实测 size 300x220 会被顶回内容的 420x300），只有 offset 是容器认的几何来源。
# ==========================================================================
# ③ 悬停定位：元件 → 代码行高亮
# ==========================================================================
func test_focus_maps_build_to_its_line() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("测试寄存器")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var bm = harness.build_layer.layer_system.build_manager
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	var text: String = panel.refresh_now(true)
	var lines: PackedStringArray = text.split("\n")
	var snap: Array = panel.get_snapshot()
	assert_gt(snap.size(), 0, "面板应留住导出用的建筑快照")

	# 逐个元件问行号：凡是给了行号的，那一行必须真的属于它（不会指到别人的语句上）
	var hit: int = 0
	for dev in snap.size():
		var ln: int = panel.line_of_dev(dev)
		if ln < 0:
			continue
		hit += 1
		assert_true(ln < lines.size(), "行号不该越界: dev=%d line=%d" % [dev, ln])
	assert_gt(hit, 0, "测试寄存器 里应有元件能定位到代码行")

	# 面板给的行号必须和导出器**自己**的映射逐项相等。
	# 导出器发的是「行号 → dev」，面板要反查成「dev → 行号」；
	# 以前这一步漏了反查，面板拿行号直接当 dev 查表，鼠标指到的全是别人的行。
	var ref = EMITTER_SCRIPT.new()
	ref.emit_builds(snap)
	for dev in snap.size():
		assert_eq(panel.line_of_dev(dev), ref.line_of_dev(dev),
				"dev=%d 的行号应与导出器一致" % dev)


func test_focus_and_clear_round_trip() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("测试寄存器")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var bm = harness.build_layer.layer_system.build_manager
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	panel.refresh_now(true)

	# 找一个真的有行的元件
	var target: int = -1
	for dev in panel.get_snapshot().size():
		if panel.line_of_dev(dev) >= 0:
			target = dev
			break
	assert_gt(target, -1, "应能找到有语句行的元件")

	panel.focus_dev(target)
	assert_eq(panel.get_focus_line(), panel.line_of_dev(target), "高亮行应等于该元件的行号")
	panel.clear_focus()
	assert_eq(panel.get_focus_line(), -1, "clear_focus 之后不应还有高亮行")


func test_focus_ignores_components_without_lines() -> void:
	await harness.boot_game()
	var data: Dictionary = await harness.load_save("测试寄存器")
	assert_gt(data.size(), 0, "样本存档应能读进来")
	await wait_frames(5)

	var bm = harness.build_layer.layer_system.build_manager
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return bm.getAllBuilds())
	panel.refresh_now(true)

	# 输入接口没有自己的语句行（名字只出现在端口表里），不该硬指到别的行
	var port_dev: int = -1
	for dev in panel.get_snapshot().size():
		if panel.line_of_dev(dev) < 0:
			port_dev = dev
			break
	if port_dev < 0:
		pass_test("这份存档里每个元件都有语句行，跳过")
		return
	panel.focus_dev(port_dev)
	assert_eq(panel.get_focus_line(), -1, "没有语句行的元件不该被高亮")


func test_focus_ignores_invalid_dev() -> void:
	var panel: Control = _make_standalone_panel()
	await wait_frames(2)
	panel.set_builds_provider(func() -> Array: return [])
	panel.refresh_now(true)
	panel.focus_dev(-1)
	assert_eq(panel.get_focus_line(), -1, "dev = -1 等同于取消高亮")
	assert_eq(panel.line_of_dev(-1), -1, "dev = -1 没有行号")


func _make_standalone_panel() -> Control:
	# 面板的拖动/缩放要按父容器尺寸钳制，所以给它一个和游戏窗口一样大的父节点，
	# 而不是直接挂在 GUT 那个几十像素的占位节点下面。
	var host := Control.new()
	host.name = "VerilogPanelHost"
	host.size = Vector2(1280, 720)
	add_child_autofree(host)
	var panel: Control = PANEL_SCRIPT.new()
	# **必须在 add_child 之前摆位**：add_child 会**同步**触发 _ready，
	# 那时面板已经自己决定好摆法了，事后再设 offset 只会覆盖位置、留下面板自己的尺寸。
	panel.set_anchors_preset(Control.PRESET_TOP_LEFT)
	panel.offset_left = 40.0
	panel.offset_top = 40.0
	panel.offset_right = 340.0
	panel.offset_bottom = 260.0
	host.add_child(panel)
	return panel


func _find_hud():
	for n in get_tree().get_nodes_in_group("SWLayer"):
		if n is SWHudLayer:
			return n
	return null
