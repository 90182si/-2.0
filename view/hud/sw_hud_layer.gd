class_name SWHudLayer extends SWLayer

signal selTool(buildDefine:SWBuildDefine)
signal save_requested()
signal load_requested()
#接口元件改了名字：由场景根接到建筑层（改名只改建筑字段，电路要按新名字重建才生效）
signal io_name_changed(build)
#接口元件要旋转：同上，旋转会换接线面，必须重建电路
signal io_rotate_requested(build)

const selToolPath:String = "res://res/"
const ROBOT_SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
#接口元件可选名清单（输入/输出分开，手动扩展都在这一个文件里）
const IO_CATALOG := preload("res://circuit/io/sw_io_name_catalog.gd")
var selTools:Array = []

# 图层是否由装配层（SWLayerManager）托管：由 SWLayer._enter_tree 置位。
#
# 设计理由：本图层自己 _ready 就能跑（直接拖进场景就能用），但**不能**自己去碰
# 命令系统与事件总线——那是模块的事。只有当装配层把它收进 SWLayerManager、
# 由 SWLayerManager 建好对应的 SWHudModule 之后，"玩家的意图信号"才应该转成
# 总线事件。用一个 has_method 能探测的标记位而不是直接引用 SWLayerManager，
# 是为了让 view/hud 不依赖 core/manager（依赖方向始终是 装配层 -> 图层）。
var managed_by_layer_manager: bool = false

func _ready() -> void:
	#只收本场景的工具栏按钮：分屏调试时两边的 HUD 同时在树里，
	#直接 get_nodes_in_group 会把另一边的工具也接管（图标与点击都串）
	selTools = SWCommon.GetNodesInGroupInScene(self, "SelTool")
	_apply_atlas()
	for tool:TextureButton in selTools:
		tool.pressed.connect(_on_sel_tool_pressed.bind(tool.name))
	var save_btn = get_node_or_null("HBoxContainer/MarginContainer/MarginContainer/HBoxContainer/保存")
	if save_btn:
		save_btn.tooltip_text = "把当前电路存成存档，并导出同名的 .swcir 纯电路文件给机器人用"
		save_btn.pressed.connect(_on_save_pressed)
	var load_btn = get_node_or_null("HBoxContainer/MarginContainer/MarginContainer/HBoxContainer/加载")
	if load_btn:
		load_btn.tooltip_text = "从存档列表里读回电路（读档后接口名与元件状态一起还原）"
		load_btn.pressed.connect(_on_load_pressed)
	#机器人场景的 HUD 会在 super._ready() 之前把它关掉，避免两个场景互相冒按钮
	#分屏调试的右侧也不需要它：切回机器人场景由分屏壳的顶栏负责
	if scene_switch_enabled:
		_build_scene_switch()
	_build_job_panel()
	_build_expr_panel()
	_build_blueprint_ui()
	_build_io_panel()
	_build_verilog_panel()
	#托管模式下把系统的事件信号转成总线事件（详见下方 region 注释）
	#⚠ 不能在这里同步调用：子节点 _ready 先于父节点（SWLayerManager）跑，
	#  此刻 layer_system 还是 null，早装会静默不生效。延后一帧等装配层接上系统。
	call_deferred("_install_module_hooks")


# =========================================================
# 托管模式：把本图层系统的意图信号转成总线事件
# =========================================================
# 与 SWHoldLayer / SWBuildLayer 同一套做法，理由见那边的注释：装配层在本图层
# _ready **之后**才建模块，模块来不及连上一个还不存在的系统；由"拥有信号的一端"
# 负责转发，时序天然成立。两边都转会导致同一次点击发两次事件（比如存档弹两次框），
# 所以用 _layer_bridges_module() 二选一（判定规则写在模块里，图层只管"托管了才转"）。
const HUD_SIGNAL_FORWARDS := preload("res://core/event_bus/sw_hud_signal_forward.gd")
const LAYER_MANAGER := preload("res://core/manager/sw_layer_manager.gd")

const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")
var _hooked_system: SWLayerSystem = null
var _module_hooks: Array = []

## 安装转发（幂等）。
func _install_module_hooks() -> void:
	if not managed_by_layer_manager:
		return
	if _hooked_system != null or layer_system == null:
		return
	_hooked_system = layer_system
	for signal_name: StringName in HUD_SIGNAL_FORWARDS.LIST:
		if not _hooked_system.has_signal(signal_name):
			continue
		var cb := SIGNAL_BRIDGE.make(_hooked_system, signal_name, Callable(self, "_forward_publish"))
		_hooked_system.connect(signal_name, cb)
		_module_hooks.append({ "signal": signal_name, "callable": cb })

## 卸载转发（图层退出树时，此时系统对象仍有效）。
func _remove_module_hooks() -> void:
	if _hooked_system != null:
		for row: Dictionary in _module_hooks:
			var cb: Callable = row["callable"]
			if _hooked_system.is_connected(row["signal"], cb):
				_hooked_system.disconnect(row["signal"], cb)
	_module_hooks.clear()
	_hooked_system = null

## 统一转发入口：翻译规则在 HUD 模块里（唯一实现）。
func _forward_publish(key: StringName, a = null, b = null, c = null) -> void:
	var module = LAYER_MANAGER.find_module_of(self)
	if module != null and module.has_method("_publish_signal"):
		module.call("_publish_signal", key, a, b, c)

func _exit_tree() -> void:
	#场景树内部搬迁（分屏接管/返回全屏）：钩子不能拆，重入树不会再走 _ready
	if not SW_SESSION.relocating_scene:
		_remove_module_hooks()
	super._exit_tree()


# 系统接上本图层的那一刻再补一次首帧内容。
# 为什么要在 _process 里探而不是直接覆盖钩子：SWLayerSystem.attach_view() 是
# **反向**给 view.layer_system 赋值的，图层侧没有回调点；子节点 _ready 又早于
# 父节点 SWLayerManager，_ready 那一刻 layer_system 还是 null。
# 探到就清标记，之后一帧都不进来。
var _verilog_attach_checked: bool = false

func _process(_delta: float) -> void:
	_update_blueprint_button_state()
	if _verilog_attach_checked:
		return
	if layer_system == null:
		return
	_verilog_attach_checked = true
	_refresh_verilog_now()

# ========== 左下角场景切换（只给电路场景用，机器人场景开关见下） ==========
var scene_switch_enabled: bool = true
var _robot_scene_btn: Button = null

func _build_scene_switch() -> void:
	var btn := Button.new()
	btn.name = "机器人场景"
	btn.text = "机器人场景"
	btn.tooltip_text = "切到机器人场景：摆机器人/箱子，给机器人绑一条 .swcir 电路让它自己跑"
	btn.focus_mode = Control.FOCUS_NONE
	btn.add_theme_font_size_override("font_size", 18)
	#贴左下角：底部工具栏在屏幕中下方，左下方原本只有任务进度条（已给它上移避让）
	btn.anchor_left = 0.0
	btn.anchor_right = 0.0
	btn.anchor_top = 1.0
	btn.anchor_bottom = 1.0
	btn.offset_left = 12
	btn.offset_right = 140
	btn.offset_top = -52
	btn.offset_bottom = -12
	btn.pressed.connect(switch_to_robot_scene)
	add_child(btn)
	_robot_scene_btn = btn

func switch_to_robot_scene() -> void:
	if not is_inside_tree():
		return
	get_tree().change_scene_to_file(ROBOT_SCENE_PATH)

func get_scene_switch_button() -> Button:
	return _robot_scene_btn

#分屏模式下隐掉「机器人场景」按钮：整体换场景由分屏壳的顶栏负责。
#子类（机器人场景 HUD）重写时先藏自己的重复按钮再调 super
func set_split_mode(on: bool) -> void:
	if _robot_scene_btn != null:
		_robot_scene_btn.visible = not on

# ========== 蓝图保存 / 蓝图列表（.cbp 结构化复制字符串） ==========
const BLUEPRINT_DIR: String = "user://blueprint"
const BLUEPRINT_EXT: String = ".cbp"

# 机器人场景不显示电路蓝图功能；分屏右侧的电路 HUD 仍使用基类实现
var blueprint_enabled: bool = true
var _blueprint_save_btn: Button = null
var _blueprint_panel: PanelContainer = null
var _blueprint_toggle_btn: Button = null
var _blueprint_list: ItemList = null
var _blueprint_dialog: Window = null
var _blueprint_name_edit: LineEdit = null
var _blueprint_dialog_msg: Label = null
var _blueprint_expanded: bool = true


func _build_blueprint_ui() -> void:
	if not blueprint_enabled:
		return

	_blueprint_save_btn = Button.new()
	_blueprint_save_btn.name = "保存为蓝图"
	_blueprint_save_btn.text = "保存为蓝图"
	_blueprint_save_btn.tooltip_text = "把当前选中的元件按复制格式保存为 .cbp 蓝图"
	_blueprint_save_btn.focus_mode = Control.FOCUS_NONE
	_blueprint_save_btn.custom_minimum_size = Vector2(96, 48)
	_blueprint_save_btn.add_theme_font_size_override("font_size", 16)
	_blueprint_save_btn.disabled = true
	_blueprint_save_btn.visible = false
	_blueprint_save_btn.pressed.connect(_open_blueprint_dialog)

	#放进底部原有 HUD 工具栏，紧跟“加载”按钮；不要悬浮在左上角
	var hud_bar := get_node_or_null("HBoxContainer/MarginContainer/MarginContainer/HBoxContainer")
	if hud_bar != null:
		hud_bar.add_child(_blueprint_save_btn)
	else:
		add_child(_blueprint_save_btn)

	_blueprint_panel = PanelContainer.new()
	_blueprint_panel.name = "蓝图列表"
	_blueprint_panel.anchor_left = 1.0
	_blueprint_panel.anchor_right = 1.0
	_blueprint_panel.anchor_top = 0.0
	_blueprint_panel.anchor_bottom = 0.0
	_blueprint_panel.offset_left = -252
	_blueprint_panel.offset_right = -12
	_blueprint_panel.offset_top = 12
	_blueprint_panel.add_theme_constant_override("margin_left", 8)
	_blueprint_panel.add_theme_constant_override("margin_right", 8)
	_blueprint_panel.add_theme_constant_override("margin_top", 8)
	_blueprint_panel.add_theme_constant_override("margin_bottom", 8)
	_blueprint_panel.visible = false
	add_child(_blueprint_panel)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 6)
	_blueprint_panel.add_child(vbox)

	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 6)
	vbox.add_child(header)

	_blueprint_toggle_btn = Button.new()
	_blueprint_toggle_btn.text = "蓝图列表 ▾"
	_blueprint_toggle_btn.focus_mode = Control.FOCUS_NONE
	_blueprint_toggle_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
	_blueprint_toggle_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_blueprint_toggle_btn.pressed.connect(_toggle_blueprint_list)
	header.add_child(_blueprint_toggle_btn)

	_blueprint_list = ItemList.new()
	_blueprint_list.custom_minimum_size = Vector2(220, 176)
	_blueprint_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_blueprint_list.tooltip_text = "单击蓝图名称，把蓝图内容粘贴到手持元件上"
	_blueprint_list.item_clicked.connect(_on_blueprint_item_clicked)
	vbox.add_child(_blueprint_list)

	_refresh_blueprint_list()
	_ensure_blueprint_dialog()


func _toggle_blueprint_list() -> void:
	_blueprint_expanded = not _blueprint_expanded
	if _blueprint_list != null:
		_blueprint_list.visible = _blueprint_expanded
	if _blueprint_toggle_btn != null:
		_blueprint_toggle_btn.text = "蓝图列表 ▾" if _blueprint_expanded else "蓝图列表 ▸"
	if _blueprint_expanded:
		_refresh_blueprint_list()
	_layout_top_right_panels()


func _refresh_blueprint_list() -> void:
	if _blueprint_list == null:
		return
	_blueprint_list.clear()
	DirAccess.make_dir_recursive_absolute(BLUEPRINT_DIR)
	var dir := DirAccess.open(BLUEPRINT_DIR)
	if dir == null:
		return

	var names: Array[String] = []
	dir.list_dir_begin()
	var file_name := dir.get_next()
	while file_name != "":
		if not dir.current_is_dir() and file_name.to_lower().ends_with(BLUEPRINT_EXT):
			names.append(file_name)
		file_name = dir.get_next()
	names.sort()

	if names.is_empty():
		var index := _blueprint_list.add_item("暂无蓝图")
		_blueprint_list.set_item_disabled(index, true)
		return

	for blueprint_file in names:
		var display_name := blueprint_file.trim_suffix(BLUEPRINT_EXT)
		var index := _blueprint_list.add_item(display_name)
		_blueprint_list.set_item_metadata(index, BLUEPRINT_DIR.path_join(blueprint_file))


func _ensure_blueprint_dialog() -> void:
	if _blueprint_dialog != null:
		return

	_blueprint_dialog = Window.new()
	#Window 默认是可见的，直接 add_child 会立刻在左上角冒出来；
	#只允许点 HUD 的「保存为蓝图」按钮再 popup
	_blueprint_dialog.visible = false
	_blueprint_dialog.title = "保存为蓝图"
	_blueprint_dialog.size = Vector2i(380, 178)
	_blueprint_dialog.unresizable = true
	_blueprint_dialog.close_requested.connect(_close_blueprint_dialog)

	var root := MarginContainer.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_theme_constant_override("margin_left", 14)
	root.add_theme_constant_override("margin_right", 14)
	root.add_theme_constant_override("margin_top", 14)
	root.add_theme_constant_override("margin_bottom", 14)
	_blueprint_dialog.add_child(root)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	root.add_child(vbox)

	var label := Label.new()
	label.text = "蓝图名称"
	vbox.add_child(label)

	_blueprint_name_edit = LineEdit.new()
	_blueprint_name_edit.placeholder_text = "例如：时钟+计数器"
	_blueprint_name_edit.custom_minimum_size = Vector2(320, 32)
	_blueprint_name_edit.text_submitted.connect(func(_text: String) -> void: _confirm_blueprint_save())
	vbox.add_child(_blueprint_name_edit)

	_blueprint_dialog_msg = Label.new()
	_blueprint_dialog_msg.text = ""
	_blueprint_dialog_msg.add_theme_color_override("font_color", Color(1.0, 0.42, 0.38))
	_blueprint_dialog_msg.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(_blueprint_dialog_msg)

	var button_row := HBoxContainer.new()
	button_row.alignment = BoxContainer.ALIGNMENT_END
	button_row.add_theme_constant_override("separation", 8)
	vbox.add_child(button_row)

	var cancel_btn := Button.new()
	cancel_btn.text = "取消"
	cancel_btn.custom_minimum_size = Vector2(82, 32)
	cancel_btn.pressed.connect(_close_blueprint_dialog)
	button_row.add_child(cancel_btn)

	var save_btn := Button.new()
	save_btn.text = "保存"
	save_btn.custom_minimum_size = Vector2(82, 32)
	save_btn.pressed.connect(_confirm_blueprint_save)
	button_row.add_child(save_btn)

	add_child(_blueprint_dialog)


func _open_blueprint_dialog() -> void:
	if _blueprint_dialog == null or _blueprint_name_edit == null:
		return
	var build_system: SWBuildLayerSystem = _get_build_system()
	if build_system == null or build_system.get_selected_build_count() <= 0:
		return
	_blueprint_name_edit.text = ""
	_blueprint_dialog_msg.text = ""
	_blueprint_dialog.popup_centered(Vector2i(380, 178))
	_blueprint_name_edit.grab_focus()


func _close_blueprint_dialog() -> void:
	if _blueprint_dialog != null:
		_blueprint_dialog.hide()


func _confirm_blueprint_save() -> void:
	if _blueprint_name_edit == null or _blueprint_dialog_msg == null:
		return
	var raw_name := _blueprint_name_edit.text.strip_edges()
	var blueprint_name := _sanitize_blueprint_name(raw_name)
	if blueprint_name.is_empty():
		_blueprint_dialog_msg.text = "请输入有效的蓝图名称"
		return

	var build_system: SWBuildLayerSystem = _get_build_system()
	if build_system == null:
		_blueprint_dialog_msg.text = "当前没有可用的电路建造系统"
		return
	var blueprint_text: String = build_system.encode_selected_blueprint()
	if blueprint_text.is_empty():
		_blueprint_dialog_msg.text = "请先选择至少一个元件"
		return

	DirAccess.make_dir_recursive_absolute(BLUEPRINT_DIR)
	var file_path := BLUEPRINT_DIR.path_join(blueprint_name + BLUEPRINT_EXT)
	var file := FileAccess.open(file_path, FileAccess.WRITE)
	if file == null:
		_blueprint_dialog_msg.text = "无法写入蓝图文件：%s" % file_path
		return
	file.store_string(blueprint_text)
	file.close()

	_close_blueprint_dialog()
	_refresh_blueprint_list()
	print("[Blueprint] 已保存：%s（%d 个元件）" % [file_path, build_system.get_selected_build_count()])


func _sanitize_blueprint_name(name: String) -> String:
	var result := name.strip_edges()
	for invalid_char in ["\\", "/", ":", "*", "?", "\"", "<", ">", "|"]:
		result = result.replace(invalid_char, "_")
	while result.ends_with("."):
		result = result.trim_suffix(".")
	return result.strip_edges()


func _on_blueprint_item_clicked(index: int, _at_position: Vector2, mouse_button_index: int) -> void:
	if mouse_button_index != MOUSE_BUTTON_LEFT or _blueprint_list == null:
		return
	var file_path := str(_blueprint_list.get_item_metadata(index))
	if file_path.is_empty() or not FileAccess.file_exists(file_path):
		return
	var blueprint_text := FileAccess.get_file_as_string(file_path)
	if blueprint_text.is_empty():
		return
	var build_system: SWBuildLayerSystem = _get_build_system()
	if build_system == null or not build_system.has_method("paste_blueprint_text"):
		return
	var ok: bool = build_system.paste_blueprint_text(blueprint_text)
	if not ok:
		print("[Blueprint] 当前正在处理复制/放置任务，暂时不能加载蓝图")
	_blueprint_list.deselect_all()


func _update_blueprint_button_state() -> void:
	if _blueprint_save_btn == null:
		return
	var build_system: SWBuildLayerSystem = _get_build_system()
	var has_build_system := build_system != null and build_system.has_method("get_selected_build_count")
	_blueprint_save_btn.visible = has_build_system
	if _blueprint_panel != null:
		#收起时只隐藏元件列表，头部的展开按钮必须保留
		_blueprint_panel.visible = has_build_system
		if _blueprint_list != null:
			_blueprint_list.visible = _blueprint_expanded
	_layout_top_right_panels()
	if not has_build_system:
		return
	var count := int(build_system.get_selected_build_count())
	_blueprint_save_btn.disabled = count <= 0
	_blueprint_save_btn.tooltip_text = "可保存 %d 个元件（选中或手持内容）；点击保存为 .cbp 蓝图" % count


func _get_build_system() -> SWBuildLayerSystem:
	var layer_manager: Node = _find_layer_manager()
	if layer_manager == null:
		return null
	var systems: Dictionary = layer_manager.get("systems_by_view")
	for system in systems.values():
		if system is SWBuildLayerSystem:
			return system
	return null


# ========== 左下角任务进度条（复制/剪切准备、放置队列） ==========
# 位置在「机器人场景」切换按钮上方：两者都在左下角，不能让它们叠在一起
var _job_panel: Control = null
var _job_label: Label = null
var _job_bar: ProgressBar = null

func _build_job_panel() -> void:
	var panel := ColorRect.new()
	panel.color = Color(0.0, 0.0, 0.0, 0.55)
	# 纯展示，不能吃掉地图上的鼠标事件
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	panel.anchor_left = 0.0
	panel.anchor_top = 1.0
	panel.anchor_right = 0.0
	panel.anchor_bottom = 1.0
	panel.offset_left = 12
	panel.offset_top = -128
	panel.offset_right = 292
	panel.offset_bottom = -60
	panel.visible = false
	add_child(panel)

	var margin := MarginContainer.new()
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 8)
	margin.add_theme_constant_override("margin_top", 6)
	margin.add_theme_constant_override("margin_right", 8)
	margin.add_theme_constant_override("margin_bottom", 6)
	panel.add_child(margin)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_theme_constant_override("separation", 4)
	margin.add_child(box)

	_job_label = Label.new()
	_job_label.text = ""
	box.add_child(_job_label)

	_job_bar = ProgressBar.new()
	_job_bar.show_percentage = false
	_job_bar.min_value = 0.0
	_job_bar.max_value = 1.0
	_job_bar.step = 0.001
	_job_bar.custom_minimum_size = Vector2(0, 14)
	box.add_child(_job_bar)
	_job_panel = panel

func show_job_progress(text: String, pct: float) -> void:
	if _job_panel == null:
		return
	_job_label.text = text
	_job_bar.value = clampf(pct, 0.0, 1.0)
	if not _job_panel.visible:
		_job_panel.visible = true

func hide_job_progress() -> void:
	if _job_panel != null:
		_job_panel.visible = false

func is_job_progress_visible() -> bool:
	return _job_panel != null and _job_panel.visible

# ========== 右上角悬浮表达式面板（鼠标停在元件上时显示它在算什么） ==========
# 表达式树是电路构建时递归建好的，这里只读出来排版（见 SWExprDescribe），不重建
const EXPR_DESCRIBE := preload("res://circuit/expr/sw_expr_describe.gd")
var _expr_panel: Control = null
var _expr_label: Label = null
var _expr_build: SWBuildItemDefine = null
var _expr_text: String = ""

func _build_expr_panel() -> void:
	var panel := PanelContainer.new()
	# 纯展示，不能吃掉地图上的鼠标事件
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# 贴右上角：左右都锚在右边，向左长；上下锚在顶部，向下长
	panel.anchor_left = 1.0
	panel.anchor_right = 1.0
	panel.anchor_top = 0.0
	panel.anchor_bottom = 0.0
	panel.offset_left = -352
	panel.offset_right = -12
	panel.offset_top = 12
	panel.offset_bottom = 12
	panel.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	panel.grow_vertical = Control.GROW_DIRECTION_END
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.0, 0.0, 0.0, 0.62)
	style.set_corner_radius_all(4)
	style.set_content_margin_all(10)
	panel.add_theme_stylebox_override("panel", style)
	panel.visible = false
	add_child(panel)

	_expr_label = Label.new()
	_expr_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# 表达式会长，折行比横向撑爆屏幕好
	_expr_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_expr_label.custom_minimum_size = Vector2(320, 0)
	_expr_label.add_theme_font_size_override("font_size", 15)
	panel.add_child(_expr_label)
	_expr_panel = panel

# 表达式面板是否允许显示：与性能面板的「建筑信息」开关联动，
# 关掉建筑信息时右上角也不该再冒出一个同样面积的表达式面板
var expr_enabled:bool = true

func set_expr_enabled(enabled:bool) -> void:
	expr_enabled = enabled
	if not enabled:
		hide_build_expr()

#分屏时右上角被分屏壳的「返回 / 应用」顶栏占住了：表达式面板整体下移让开这一段高度。
#（只在分屏壳里调；普通场景右上角只有面板自己，保持 12px 贴边）
func set_top_right_inset(px:float) -> void:
	var top:float = 12.0 + maxf(0.0, px)
	if _expr_panel != null:
		_expr_panel.offset_top = top
		_expr_panel.offset_bottom = top
	if _blueprint_panel != null:
		_blueprint_panel.offset_top = top
	_layout_top_right_panels()


# 蓝图列表常驻右上角时，悬停表达式面板向左让开，避免两块面板重叠。
func _layout_top_right_panels() -> void:
	if _expr_panel == null:
		return
	var reserve := 0.0
	if _blueprint_panel != null and _blueprint_panel.visible:
		reserve = 264.0 if _blueprint_expanded else 142.0
	_expr_panel.offset_right = -reserve
	_expr_panel.offset_left = -(352.0 + reserve)

# 悬浮到某个元件就显示它的表达式；build 为 null 表示鼠标离开，收面板
func show_build_expr(build: SWBuildItemDefine) -> void:
	if _expr_panel == null or not expr_enabled:
		return
	if build == null:
		hide_build_expr()
		return
	var text: String = EXPR_DESCRIBE.describe_build(build)
	if text.is_empty():
		hide_build_expr()
		return
	_expr_build = build
	_expr_text = text
	_expr_label.text = text
	_expr_panel.visible = true
	# 顺手把代码框定位到这栋元件那一行（悬停定位的主入口）
	_focus_verilog_on_build(build)

func hide_build_expr() -> void:
	_expr_build = null
	_expr_text = ""
	if _expr_panel != null:
		_expr_panel.visible = false
	_clear_verilog_focus()

func is_build_expr_visible() -> bool:
	return _expr_panel != null and _expr_panel.visible

func get_build_expr_text() -> String:
	return _expr_text

# 把 HUD 图标用的 AtlasTexture 切到全局选中的图集；顺手给按钮写悬停说明
# （工具栏按钮的说明全由元件定义推出来：名称 + 接口可选名 + 每方向引脚类型）
func _apply_atlas() -> void:
	for tool in selTools:
		var resPath = selToolPath+tool.name+".tres"
		var buildDefine = load(resPath) as SWBuildDefine
		if not buildDefine:
			continue
		var btn := tool as TextureButton
		if btn == null:
			continue
		btn.set_texture_normal(buildDefine.atlasIcon)
		btn.tooltip_text = IO_CATALOG.describe_define(buildDefine)

func on_view_rect_changed(_viewRect:Rect2,_speedVec:Vector2) -> void:
	pass

func _on_sel_tool_pressed(extra_arg_0: String) -> void:
	var resPath = selToolPath+extra_arg_0+".tres"
	var buildDefine = load(resPath) as SWBuildDefine
	if buildDefine:
		selTool.emit(buildDefine)
	else:
		printerr(resPath,"不存在")

func _on_save_pressed() -> void:
	save_requested.emit()

func _on_load_pressed() -> void:
	load_requested.emit()

# ========== 接口元件名称编辑面板（左键点击输入/输出接口时弹出） ==========
# 名称是实例属性（建筑上的 io_name），下拉项按元件类型给：
#   输入接口 -> SWIOCatalog.INPUT_NAMES（现在只有 clk）
#   输出接口 -> SWIOCatalog.OUTPUT_NAMES（现在 move / rotation）
# 想加新名字只改那个清单文件，这里每次弹面板都重建下拉项
var _io_panel: PanelContainer = null
var _io_title: Label = null
var _io_option: OptionButton = null
var _io_build: SWBuildItemDefine = null
#朝向 / 当前名 / 机器人界面朝哪边收发：接口名带方向之后，这三样是同一个东西的三面
var _io_info: Label = null
var _io_rot_btn: Button = null
# 当前面板正在展示的名称清单（与下拉项一一对应；下拉第 0 项固定是「自动命名」）
var _io_options: Array[String] = []
# 自定义名管理：输入框 + 添加 / 删除按钮 + 反馈标签（维护 SWIOCatalog 全局叠加层）
var _io_custom_edit: LineEdit = null
var _io_add_btn: Button = null
var _io_del_btn: Button = null
var _io_custom_msg: Label = null

# 下拉第 0 项：回到「按方向自动命名」。序号由建筑层按同类型 + 同方向重新排，
# 所以这里只管把名字恢复成格式名，具体几号不归面板管
const IO_AUTO_LABEL: String = "（按方向自动命名）"

func _build_io_panel() -> void:
	var panel := PanelContainer.new()
	# 屏幕上方居中：避开底部工具栏与右上角表达式面板
	panel.anchor_left = 0.5
	panel.anchor_right = 0.5
	panel.anchor_top = 0.0
	panel.anchor_bottom = 0.0
	panel.offset_left = -150
	panel.offset_right = 150
	panel.offset_top = 96
	panel.offset_bottom = 96
	panel.grow_vertical = Control.GROW_DIRECTION_END
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.0, 0.0, 0.0, 0.72)
	style.set_corner_radius_all(6)
	style.set_content_margin_all(12)
	panel.add_theme_stylebox_override("panel", style)
	panel.visible = false
	add_child(panel)

	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	panel.add_child(box)

	var title := Label.new()
	title.text = "接口名称"
	title.add_theme_font_size_override("font_size", 18)
	box.add_child(title)
	_io_title = title

	# 下拉项不在这里填：每次弹面板按被点元件的类型重建
	_io_option = OptionButton.new()
	_io_option.add_theme_font_size_override("font_size", 18)
	_io_option.item_selected.connect(_on_io_name_selected)
	box.add_child(_io_option)

	# 自定义名管理行：输入框 + 添加 + 删除。维护的是全局共享清单（SWIOCatalog
	# 叠加层），添加后所有电路 / 存档的下拉框都能选到；系统名（clk / move…）锁定不可删
	var custom_row := HBoxContainer.new()
	custom_row.add_theme_constant_override("separation", 8)
	box.add_child(custom_row)

	_io_custom_edit = LineEdit.new()
	_io_custom_edit.placeholder_text = "自定义新接口名"
	_io_custom_edit.add_theme_font_size_override("font_size", 16)
	_io_custom_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_io_custom_edit.tooltip_text = "仅字母 / 数字 / 下划线，不能以 output_ / input_ 开头；回车或点「添加」入清单"
	_io_custom_edit.text_submitted.connect(_on_io_custom_add_submitted)
	custom_row.add_child(_io_custom_edit)

	_io_add_btn = Button.new()
	_io_add_btn.text = "添加"
	_io_add_btn.add_theme_font_size_override("font_size", 16)
	_io_add_btn.tooltip_text = "把输入框里的名字加进本类接口的可选清单（全局共享，自动受保护不被重排），并应用到当前接口"
	_io_add_btn.pressed.connect(_on_io_add_pressed)
	custom_row.add_child(_io_add_btn)

	_io_del_btn = Button.new()
	_io_del_btn.text = "删除"
	_io_del_btn.add_theme_font_size_override("font_size", 16)
	_io_del_btn.tooltip_text = "从清单删除当前选中的自定义名（系统名 / 自动名不可删）"
	_io_del_btn.pressed.connect(_on_io_del_pressed)
	custom_row.add_child(_io_del_btn)

	_io_custom_msg = Label.new()
	_io_custom_msg.text = ""
	_io_custom_msg.add_theme_font_size_override("font_size", 13)
	_io_custom_msg.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_io_custom_msg.modulate = Color(0.85, 0.85, 0.85, 0.9)
	box.add_child(_io_custom_msg)

	# 朝向与当前名：旋转之后这三行要立刻变，玩家才看得出「转一下名字就换了」
	_io_info = Label.new()
	_io_info.text = ""
	_io_info.add_theme_font_size_override("font_size", 14)
	box.add_child(_io_info)

	#「旋转」与「关闭」共用一行
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	box.add_child(row)

	_io_rot_btn = Button.new()
	_io_rot_btn.text = "旋转 90°"
	_io_rot_btn.add_theme_font_size_override("font_size", 16)
	_io_rot_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_io_rot_btn.tooltip_text = "转一圈换一个朝向：端子朝北就是向南收发（output_south / input_south）"
	_io_rot_btn.pressed.connect(_on_io_rotate_pressed)
	row.add_child(_io_rot_btn)

	var close_btn := Button.new()
	close_btn.text = "关闭"
	close_btn.add_theme_font_size_override("font_size", 16)
	close_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	close_btn.pressed.connect(hide_io_name_panel)
	row.add_child(close_btn)
	_io_panel = panel

# 点开某个接口元件的名称面板：按元件类型重建下拉项，再定位到当前名。
# 下拉第 0 项固定是「按方向自动命名」，之后才是系统名（clk / move / detect_* …）：
#   当前名是系统名 -> 选中对应项
#   当前名是自动名（output_south_3）-> 选中第 0 项
func show_io_name_panel(build: SWBuildItemDefine) -> void:
	if _io_panel == null or build == null:
		return
	_io_build = build
	var comp_type: int = _io_comp_type()
	if _io_title != null:
		var kind: String = IO_CATALOG.kind_name(comp_type)
		_io_title.text = ("接口名称（%s接口）" % kind) if not kind.is_empty() else "接口名称"
	_rebuild_io_options(str(build.get("io_name")))
	if _io_custom_edit != null:
		_io_custom_edit.text = ""
	_io_set_custom_msg("")
	_refresh_io_info()
	_io_panel.visible = true

# 当前面板元件的接口类型（非接口元件返回 0）
func _io_comp_type() -> int:
	if _io_build != null and _io_build.buildDefine != null:
		return _io_build.buildDefine.circuit_component_type
	return 0

# 按元件类型重建下拉项（基础系统名 + 自定义名），再定位到 select_name。
# select_name 为空时回退到当前元件的名；找不到（自动名）就选第 0 项「自动命名」。
# 弹面板 / 添加 / 删除自定义名后都走它，保证下拉与清单一致
func _rebuild_io_options(select_name: String) -> void:
	if _io_option == null:
		return
	_io_options = IO_CATALOG.options_for(_io_comp_type())
	_io_option.clear()
	_io_option.add_item(IO_AUTO_LABEL)
	for opt: String in _io_options:
		_io_option.add_item(opt)
	var current: String = select_name
	if current.is_empty() and _io_build != null:
		current = str(_io_build.get("io_name"))
	var idx: int = _io_options.find(current)
	_io_option.select(idx + 1 if idx >= 0 else 0)

func _io_set_custom_msg(s: String) -> void:
	if _io_custom_msg != null:
		_io_custom_msg.text = s

func _on_io_add_pressed() -> void:
	_io_add_custom_name(_io_custom_edit.text if _io_custom_edit != null else "")

func _on_io_custom_add_submitted(text: String) -> void:
	_io_add_custom_name(text)

# 添加自定义名：校验 → 入全局清单 → 应用到当前接口（重建电路）→ 刷新下拉
func _io_add_custom_name(raw: String) -> void:
	if _io_build == null:
		return
	var n: String = raw.strip_edges()
	var ct: int = _io_comp_type()
	if not IO_CATALOG.is_valid_custom_name(n):
		_io_set_custom_msg("名字无效或已存在（仅字母/数字/下划线，不能 output_/input_ 开头）")
		return
	if not IO_CATALOG.add_custom_name(ct, n):
		_io_set_custom_msg("添加失败")
		return
	if _io_custom_edit != null:
		_io_custom_edit.text = ""
	_io_build.set("io_name", n)
	if not io_name_changed.get_connections().is_empty():
		io_name_changed.emit(_io_build)
	_rebuild_io_options(n)
	_refresh_io_info()
	_io_set_custom_msg("已添加：%s" % n)

# 删除自定义名：优先删下拉选中的自定义名；选中「自动命名」时删当前名（若是自定义）。
# 系统名 / 自动名不可删。若当前接口正用着被删的名，回到自动命名
func _on_io_del_pressed() -> void:
	if _io_build == null:
		return
	var ct: int = _io_comp_type()
	var sel: int = _io_option.get_selected_id() if _io_option != null else 0
	var target: String = ""
	if sel > 0 and sel - 1 < _io_options.size():
		target = _io_options[sel - 1]
	else:
		target = str(_io_build.get("io_name"))
	if not IO_CATALOG.is_custom_name(target):
		_io_set_custom_msg("只能删除自定义名（系统名 / 自动名不可删）")
		return
	if not IO_CATALOG.remove_custom_name(ct, target):
		_io_set_custom_msg("删除失败")
		return
	if str(_io_build.get("io_name")) == target:
		var is_out: bool = ct == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT
		_io_build.set("io_name", SWIODirection.auto_name(is_out,
				SWIODirection.name_dir(int(_io_build.get("rotation"))), 0))
		if not io_name_changed.get_connections().is_empty():
			io_name_changed.emit(_io_build)
	_rebuild_io_options("")
	_refresh_io_info()
	_io_set_custom_msg("已删除：%s" % target)

# 刷新「朝向 / 当前名 / 机器人界面朝哪边」那一行。
# 旋转与改名都会调它：玩家要能立刻看出「转一下方向词就换了」
func _refresh_io_info() -> void:
	if _io_info == null:
		return
	if _io_build == null:
		_io_info.text = ""
		return
	var facing: int = int(_io_build.get("rotation"))
	var name: String = str(_io_build.get("io_name"))
	var world: String = SWIODirection.dir_cn(SWIODirection.name_dir(facing))
	var io_kind: String = "输出"
	if _io_build.buildDefine != null and \
			_io_build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
		io_kind = "输入"
	_io_info.text = "朝向：%s　机器人界面朝%s%s\n当前名：%s" % [
			IO_CATALOG.dir_name(facing), world, io_kind, name]

func hide_io_name_panel() -> void:
	_io_build = null
	if _io_panel != null:
		_io_panel.visible = false

func is_io_name_panel_visible() -> bool:
	return _io_panel != null and _io_panel.visible

# 面板当前编辑的是哪个元件（测试与排障用）
func get_io_name_panel_build() -> SWBuildItemDefine:
	return _io_build

func get_io_name_options() -> Array[String]:
	return _io_options.duplicate()

# 下拉框里某个名字的下标：第 0 项固定是「自动命名」，所以系统名要 +1。
# 外部（测试/脚本）要选中某一项时走它，别自己算这个偏移
func find_io_option_index(name: String) -> int:
	var k: int = _io_options.find(name)
	return k + 1 if k >= 0 else -1

func _on_io_name_selected(index: int) -> void:
	if _io_build == null or index < 0:
		return
	var is_out: bool = true
	if _io_build.buildDefine != null:
		is_out = _io_build.buildDefine.circuit_component_type \
				== SWDefine.CircuitComponentType.EXTERNAL_OUTPUT
	if index == 0:
		# 自动命名：先按当前朝向填一个格式名，序号交给建筑层按同方向重排。
		# 这里必须给个非系统名，否则建筑层的重排会把它当成「系统名」跳过
		_io_build.set("io_name", SWIODirection.auto_name(is_out,
				SWIODirection.name_dir(int(_io_build.get("rotation"))), 0))
	else:
		var pick: int = index - 1
		if pick >= _io_options.size():
			return
		_io_build.set("io_name", _io_options[pick])
	# 名字变了电路要按新名字重建（网表按名字索引接口），没接线时只改字段也够用
	if not io_name_changed.get_connections().is_empty():
		io_name_changed.emit(_io_build)
	_refresh_io_info()


# 「旋转 90°」：转完名字与朝向都要跟着变。
# 旋转必须由建筑层做（要重建电路、重排同方向编号）：HUD 只发信号；
# 没接线时（纯面板测试）退回本地 rotOnce，至少朝向字段是对的
func _on_io_rotate_pressed() -> void:
	if _io_build == null:
		return
	var build: SWBuildItemDefine = _io_build
	if io_rotate_requested.get_connections().is_empty():
		build.rotOnce()
		# 名字也得跟着方向走，否则面板显示的名字与朝向不一致
		if not SWIODirection.is_system_name(str(build.get("io_name"))):
			var is_out: bool = true
			if build.buildDefine != null:
				is_out = build.buildDefine.circuit_component_type \
						== SWDefine.CircuitComponentType.EXTERNAL_OUTPUT
			build.set("io_name", SWIODirection.auto_name(is_out,
					SWIODirection.name_dir(int(build.get("rotation"))), 0))
	else:
		io_rotate_requested.emit(build)
	# 建筑层旋转是同步的（信号直接回调），这里刷新就能看到新朝向
	_refresh_io_info()
	if _io_option != null:
		var current: String = str(build.get("io_name"))
		var idx: int = _io_options.find(current)
		_io_option.select(idx + 1 if idx >= 0 else 0)


# 面板上的朝向说明（测试/排障）
func get_io_info_label() -> Label:
	return _io_info


func get_io_rotate_button() -> Button:
	return _io_rot_btn

# 自定义名管理控件（测试 / 排障）
func get_io_add_button() -> Button:
	return _io_add_btn

func get_io_delete_button() -> Button:
	return _io_del_btn

func get_io_custom_edit() -> LineEdit:
	return _io_custom_edit

func get_io_custom_msg() -> Label:
	return _io_custom_msg

func create_layer_system() -> SWLayerSystem:
	return SWHudLayerSystem.new()


# ========== 右下角 Verilog 代码框（实时把电路翻译成代码） ==========
# 挂在电路界面里，玩家改动电路后防抖刷新一次。
# 取数据用的是「全图建筑列表」——SWNetlistExport 自己会筛出电路元件，
# 不需要先知道当前有几个电路。
const VERILOG_PANEL := preload("res://view/hud/sw_verilog_panel.gd")
var _verilog_panel: Control = null
# 代码框是否启用（与表达式面板同一个思路：可关，关掉不占屏幕）
# 暂时隐藏 Verilog 界面：关闭后面板与巡检定时器都不会创建
var verilog_panel_enabled: bool = false
var _verilog_watch_timer: Timer = null


func _build_verilog_panel() -> void:
	if not verilog_panel_enabled:
		return
	_ensure_verilog_panel()


# 建框 + 巡检定时器。show_verilog_panel() 也可能走到这里，所以单独拆出来
func _ensure_verilog_panel() -> void:
	if _verilog_panel != null or not is_inside_tree():
		return
	var panel := VERILOG_PANEL.new()
	add_child(panel)
	panel.set_builds_provider(Callable(self, "_collect_verilog_builds"))
	_verilog_panel = panel
	# 电路编辑器没有「电路变了」的全局信号：用一根低频巡检定时器兜底，
	# 只在拓扑快照变化时才触发导出（比每帧调一次导出器便宜得多，也不进 tick 路径）
	_verilog_watch_timer = Timer.new()
	_verilog_watch_timer.wait_time = 0.5
	_verilog_watch_timer.autostart = true
	_verilog_watch_timer.process_mode = Node.PROCESS_MODE_ALWAYS
	_verilog_watch_timer.timeout.connect(_poll_verilog_dirty)
	add_child(_verilog_watch_timer)
	# 首帧就出内容：光等巡检会让玩家打开界面后先看到一个空框
	call_deferred("_refresh_verilog_now")


# 巡检：建筑数 / 电路拓扑快照变了就打个脏标记
var _verilog_sig: int = 0
# 「还没拿到任何建筑」与「电路本来就空」要分开记：
# 前者多半是 HUD 先于建筑层就绪（电路界面读档就是这么发生的），得继续等，
# 否则第一版空电路文本会被当成有效结果钉在框里，读档后也不刷新。
var _verilog_primed: bool = false

func _poll_verilog_dirty() -> void:
	if _verilog_panel == null:
		return
	var all: Array = _collect_verilog_builds()
	if not _verilog_primed:
		if all.is_empty():
			return
		_verilog_primed = true
	var sig: int = _verilog_signature(all)
	if sig != _verilog_sig or _verilog_panel.get_code().is_empty():
		_verilog_sig = sig
		_verilog_panel.mark_dirty()


# 拓扑签名：建筑数 + 每栋建筑的位置与朝向 + 接口名。
# 只用整数运算，比导出一整份网表便宜几个数量级。
# 初值 0 是「还没算过」的哨兵，所以结果要 +1 避开 0（空电路时原来会撞上，导致永远不刷新）。
# ⚠ 不能用 build.bName / build.buildDefine 之类的成员：建筑列表里混着电线，
#   SWBuildWireTunnel 这类空壳没有这些字段，直接取会 SCRIPT ERROR。
func _verilog_signature(all: Array) -> int:
	var acc: int = all.size() + 1
	for b in all:
		if b == null:
			continue
		acc = (acc * 131 + int(b.get("rotation"))) & 0x7FFFFFFF
		var ax = b.get("buildAxisPos")
		if ax is Vector2i:
			acc = (acc * 131 + int(ax.x) * 7 + int(ax.y)) & 0x7FFFFFFF
		var io = b.get("io_name")
		if io != null and not str(io).is_empty():
			acc = (acc * 131 + str(io).hash()) & 0x7FFFFFFF
	return acc


func _collect_verilog_builds() -> Array:
	var bm = _get_build_manager()
	if bm == null:
		return []
	return bm.getAllBuilds()


# 悬停到某个建筑时，让代码框定位并高亮它的那一行。
# 建筑在网表里的 dev 号就是它在 dev_builds 里的下标（见 SWNetlistExport.export_netlist）：
# 导出器按 builds 顺序 add_device，电线之类会被跳过，所以不能直接拿 builds 的下标当 dev。
# **必须用与代码框同一次导出的网表**：拿新的网表算出来的 dev 跟框里的文本对不上。
func _focus_verilog_on_build(build: SWBuildItemDefine) -> void:
	if _verilog_panel == null or build == null:
		return
	var dev: int = _verilog_dev_of(build)
	_verilog_panel.focus_dev(dev)


func _clear_verilog_focus() -> void:
	if _verilog_panel != null:
		_verilog_panel.clear_focus()


# 建筑 → 网表 dev 号；找不到返回 -1（面板会把 -1 当成「取消高亮」）
func _verilog_dev_of(build: SWBuildItemDefine) -> int:
	if _verilog_panel == null:
		return -1
	# 优先问面板自己那份快照：它和框里的代码出自同一批建筑。
	# 快照里混着电线等非电路建筑，而 dev 只数真正的元件，
	# 所以要从快照里挑出「进得了电路」的那些再数下标。
	var snap: Array = _safe_snapshot(_verilog_panel)
	var dev: int = 0
	for b in snap:
		if _is_circuit_build(b):
			if b == build:
				return dev
			dev += 1
	return -1


# 这栋建筑会不会进网表（与 SWNetlistExport.export_netlist 的过滤条件一致：
# 电线不算元件，取不到电路组件的也不算）
func _is_circuit_build(b) -> bool:
	if b == null:
		return false
	if SWCommon.IsWireBuild(b):
		return false
	if not b.has_method("getCircuitCompoent"):
		return false
	return b.getCircuitCompoent() != null


# 夹一层：面板的 get_snapshot 没实现时不要炸
func _safe_snapshot(panel) -> Array:
	if panel == null:
		return []
	if panel.has_method("get_snapshot"):
		var s = panel.call("get_snapshot")
		if s is Array:
			return s
	return []


# 建筑表在建筑层系统里（HUD 系统只管界面，没有建筑表）。
# 现场从装配层现找，不缓存：读档会把建筑层整个换掉，缓存下来就会指向旧场景。
# ⚠ 用成员里的 layer_manager 而不是 /root 下的固定名：测试场景里每个 SWLayerManager
#   都是它自己场景的子节点，不是 autoload。
func _get_build_manager():
	var lm = _find_layer_manager()
	if lm == null:
		return null
	var systems: Dictionary = lm.get("systems_by_view")
	for sys in systems.values():
		if sys is SWBuildLayerSystem and sys.build_manager != null:
			return sys.build_manager
	return null


func _find_layer_manager() -> Node:
	# 本图层所属的父节点就是装配层
	var node := get_parent()
	while node != null:
		if node.has_method("find_module_of"):
			return node
		node = node.get_parent()
	return null


# 首帧 / 面板刚打开时立刻刷一遍。
# **也走后台**：同步导一次等于开界面时卡一下（大电路上几十毫秒起），
# 而后台版本只比它晚一两帧——面板先显示状态行的「正在生成…」，再到内容。
func _refresh_verilog_now() -> void:
	if _verilog_panel != null:
		_verilog_panel.refresh_now()


func get_verilog_panel() -> Control:
	return _verilog_panel


func is_verilog_panel_visible() -> bool:
	return _verilog_panel != null and _verilog_panel.visible


func show_verilog_panel() -> void:
	_ensure_verilog_panel()
	if _verilog_panel != null:
		_verilog_panel.visible = true
		_verilog_panel.refresh_now()


func hide_verilog_panel() -> void:
	if _verilog_panel != null:
		_verilog_panel.visible = false
