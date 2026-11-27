class_name SWLayerManager extends Node

#电路文件管理器：新建脚本的类名不在 headless 的全局类缓存里，一律走 preload
const CIR_MANAGER := preload("res://domain/circuit/sw_cir_manager.gd")
#跨场景会话："当前是哪个存档"要跨场景活，场景切掉这一层的实例就没了
const SESSION := preload("res://data/session/sw_session.gd")

#当前存档名：读档/存盘成功后更新，保存对话框用它回填。
#存在 SWSession 的静态变量里，所以另一套场景的管理器也看得到同一个值
var current_save_name: String:
	get:
		return SESSION.current_save_name
	set(value):
		SESSION.current_save_name = value

var layers:Array[SWLayer] = []
var hudLayer:SWHudLayer = null
var holdLayer:SWHoldLayer = null
var buildLayer:SWBuildLayer = null
#机器人场景的实体层（电路场景没有，为 null）。不标静态类型：见 _ready 里的说明

#var mapSystem: SWMapLayerSystem = null
var hudSystem: SWHudLayerSystem = null
var holdSystem: SWHoldLayerSystem = null
var buildSystem: SWBuildLayerSystem = null
#机器人场景的实体层系统（电路场景没有这一层，为 null）
var entitySystem = null
var entityLayer = null

var _systemManager: SWSystemManager = null

#region 引擎模块包装（手持层 / 建筑层已模块化）
# 图层节点 -> 引擎模块：图层需要发总线事件时用它找到"自己的模块"。
# 这里**只建实例并注入系统**，注册与启动交给场景内核（SWSceneKernel）——
# 装配层不决定"谁先启动"，那是注册表按依赖拓扑排序的事。
const HOLD_MODULE := preload("res://view/hold/modules/sw_hold_module.gd")
const BUILD_MODULE := preload("res://view/build/modules/sw_build_module.gd")
const HUD_MODULE := preload("res://view/hud/modules/sw_hud_module.gd")
const ENTITY_MODULE := preload("res://domain/entity/modules/sw_entity_module.gd")
var hold_module: SWHoldModule = null
var build_module: SWBuildModule = null
var hud_module: SWHudModule = null
var entity_module: SWEntityModule = null
## 图层节点 -> 模块（按节点实例索引，重入树也稳定）
var _modules_by_view: Dictionary = {}
#endregion

#图层节点名 -> 图层系统：新场景加了别的图层（比如机器人场景的实体层）时，
#根节点靠名字取系统接信号，不用再往这里加字段
var systems_by_view: Dictionary = {}

func _ready() -> void:
	# 逐帧系统排在固定 tick（TickDriver.process_priority = -100）之后
	process_priority = 100
	var parent := get_parent()
	if parent != null:
		_systemManager = parent.get("system_manager") as SWSystemManager
		
	#只收自己这个场景下的图层：分屏调试时机器人场景与电路场景同时在树里，
	#直接 get_nodes_in_group 会把另一边的图层也收进来（build/entity 系统会被装配两遍）
	for node in SwCommon.GetNodesInGroupInScene(self, "SWLayer"):
		var view := node as SWLayer
		if view == null:
			continue
		layers.append(view)
		if view is SWHudLayer:
			hudLayer = view
		elif view is SWHoldLayer:
			holdLayer = view
		elif view is SWBuildLayer:
			buildLayer = view
		elif view.get_script() != null and String(view.get_script().resource_path).ends_with("sw_entity_layer.gd"):
			#实体层用 resource_path 判定而不是类型：domain/entity 不该被 core/manager 预先 import，
			#否则装配层与实体层会互相依赖（实体层的系统脚本又要用 SWLayerSystem 基类）。
			entityLayer = view

		var system := view.create_layer_system()
		if system == null:
			continue
		system.attach_view(view)
		systems_by_view[view.name] = system
		if _systemManager != null:
			_systemManager.add_system(system)
		if system is SWHudLayerSystem:
			hudSystem = system
		elif system is SWHoldLayerSystem:
			holdSystem = system
		elif system is SWBuildLayerSystem:
			buildSystem = system
		elif String(system.get_script().resource_path).ends_with("sw_entity_layer_system.gd"):
			entitySystem = system
	for render_node:SWRenderNode in SwCommon.GetNodesInGroupInScene(self, "SWRender"):
		var render_system:SWRenderSystem = render_node.create_render_system()
		if render_system == null:
			continue
		render_system.attach_render_node(render_node)
		if _systemManager != null:
			_systemManager.add_system(render_system)
	_wire_systems()
	_build_modules()

## 为已装配的图层系统建立引擎模块包装（手持层、建筑层）。
##
## 为什么在这里建而不是在图层自己里建：图层（SWHoldLayer / SWBuildLayer）是**视图**，
## 它应该只关心"怎么画"，不该知道命令系统与事件总线的存在。
## 装配层是唯一同时看得到"视图系统"和"引擎内核"的地方，由它做这层桥接最自然。
func _build_modules() -> void:
	if holdSystem != null and hold_module == null:
		hold_module = HOLD_MODULE.new()
		hold_module.attach_system(holdSystem)
		if holdLayer != null:
			_modules_by_view[holdLayer] = hold_module
	if buildSystem != null and build_module == null:
		build_module = BUILD_MODULE.new()
		build_module.attach_system(buildSystem)
		if buildLayer != null:
			_modules_by_view[buildLayer] = build_module
	if hudSystem != null and hud_module == null:
		hud_module = HUD_MODULE.new()
		hud_module.attach_system(hudSystem)
		if hudLayer != null:
			_modules_by_view[hudLayer] = hud_module
	if entitySystem != null and entity_module == null:
		entity_module = ENTITY_MODULE.new()
		entity_module.attach_system(entitySystem)
		if entityLayer != null:
			_modules_by_view[entityLayer] = entity_module

## 取某个图层对应的引擎模块（供图层发总线事件用；没有则返回 null）。
## @param layer 图层节点（SWHoldLayer / SWBuildLayer……）
func get_module_for_layer(layer: Node):
	if layer == null:
		return null
	return _modules_by_view.get(layer, null)

## 把已建好的引擎模块交给场景内核注册（由场景在 _boot_engine_kernel 里调用）。
## @param kernel 场景内核；为 null 时什么也不做
## @return 交给内核的模块数
func register_modules_to(kernel: SWSceneKernel) -> int:
	if kernel == null:
		return 0
	var n := 0
	for module in [hold_module, build_module, hud_module, entity_module]:
		if module != null and kernel.register_module(module):
			n += 1
	return n
			
func _exit_tree() -> void:
	#搬进分屏壳的左视口：节点还要继续用，而且重入树不会再走 _ready，
	#这里把系统表清掉就再也装不回来了
	if SESSION.relocating_scene:
		return
	if _systemManager != null:
		_systemManager.clear()
		_systemManager = null
	holdSystem = null
	buildSystem = null
	hudSystem = null
	#模块实例不在这里 stop：内核（SWSceneKernel._exit_tree）会按逆序停全部模块，
	#这里只丢引用，避免"装配层与内核各停一遍"导致重复清理
	hold_module = null
	build_module = null
	hud_module = null
	entity_module = null
	_modules_by_view.clear()
	systems_by_view.clear()

#按图层节点名取系统（取不到返回 null）
func get_layer_system(node_name: String) -> SWLayerSystem:
	return systems_by_view.get(node_name, null) as SWLayerSystem

## 静态查询：某个图层节点对应的引擎模块（没有托管时返回 null）。
##
## 为什么用"向上找父节点里的 SWLayerManager"而不是图层持有管理器引用：
##   图层是视图，管理器是引擎装配；让图层持有装配对象会形成 layer -> manager 的反向
##   依赖。改成从场景树上找装配层，依赖方向始终是 manager -> layer。
##   这个方法只做一次父链遍历（图层深度通常 2~3 层），不在逐帧路径上，代价可忽略。
static func find_module_of(layer: Node):
	if layer == null:
		return null
	var node: Node = layer.get_parent()
	while node != null:
		if node.has_method("get_module_for_layer"):
			return node.call("get_module_for_layer", layer)
		node = node.get_parent()
	return null
	
#设置信号
func _wire_systems() -> void:
	if buildSystem != null and holdSystem != null:
		buildSystem.set_hold_system(holdSystem)
		#任务闸门：复制准备期间禁放置与擦除，放置任务期间只禁擦除
		holdSystem.set_edit_gates(
			Callable(buildSystem, "can_place"),
			Callable(buildSystem, "can_erase"))
		if hudLayer != null:
			buildSystem.set_hud_view(hudLayer)
		if hudSystem != null:
			#左键点到接口元件 → HUD 名称编辑面板
			buildSystem.edit_build_requested.connect(hudSystem.show_io_name_panel)
		holdSystem.hold_idle_builds.connect(buildSystem.on_hold_idle_builds)
		holdSystem.hold_remove_builds.connect(buildSystem.on_hold_remove_builds)
		holdSystem.select_builds_by_rect.connect(buildSystem.on_select_by_rect)
		holdSystem.deselect_builds_by_rect.connect(buildSystem.on_deselect_by_rect)
		holdSystem.drag_started.connect(buildSystem.on_drag_started)
		holdSystem.drag_ended.connect(buildSystem.on_drag_ended)
		holdSystem.place_drag_ended.connect(buildSystem.on_place_drag_ended)
		holdSystem.erase_drag_ended.connect(buildSystem.on_erase_drag_ended)
	if hudSystem != null:
		if holdSystem != null:
			hudSystem.tool_selected.connect(func(build_define:SWBuildDefine) -> void:
				#准备手持期间换工具会被准备结果覆盖，直接忽略
				if buildSystem == null or not buildSystem.is_clipboard_busy():
					holdSystem.set_hold_tool(build_define)
			)
			#鼠标悬浮元件 → 右上角表达式面板
			holdSystem.hover_build_changed.connect(hudSystem.on_hover_build_changed)
		hudSystem.save_requested.connect(_on_save_requested)
		hudSystem.load_requested.connect(_on_load_requested)
		
func _on_save_requested() -> void:
	_prompt_save_dialog(Callable())

#真正写盘：建筑表 + 同名 .swcir，并把名字记成「当前存档」。
#返回值 = 写成功了没有（headless 里 user:// 写不进去时是 false，但不拦后续绑定流程）
func save_circuit_now(name: String) -> bool:
	if name.is_empty():
		return false
	if buildSystem == null:
		push_error("[Save] buildSystem 为 null!")
		return false
	var builds = buildSystem.build_manager.getAllBuilds()
	#缩略图抓本层所在的视口：单场景时它就是根视口；分屏时本层在子视口里，
	#抓根视口会把右边的电路场景一起拍进去
	var vp = get_viewport()
	var ok = SWSaveManager.save_builds(name, builds, vp, {})
	if not ok:
		push_warning("[Save] 存档失败: " + name)
		return false
	current_save_name = name
	#电路单独存同名 .swcir（机器人场景靠它加载）；没有接口电路时不生成文件
	var cir_path: String = CIR_MANAGER.export_all(name, builds)
	if cir_path != "":
		print("[Save] 电路文件: ", cir_path)
	#刚存过，文件已经是最新结构：退出时不用再整表导出一遍
	if SESSION.edited_save == name:
		SESSION.edited_save = ""
	print("[Save] 存档成功: ", name)
	return true

#「先存盘再绑定」的统一入口：有名字就直接存，没名字才弹保存框（存完再回调）。
#默认名取本次打开电路时用的那个（current_save_name），没有才回落到会话名
func prompt_save_circuit(on_saved: Callable) -> void:
	if buildSystem != null and buildSystem.is_job_running():
		buildSystem.notify_job_busy("任务进行中，请稍候再保存")
		return
	var name: String = current_save_name
	if name.is_empty():
		name = SESSION.current_save_name
	if not name.is_empty():
		#存档失败（磁盘/权限）也继续往下走：绑定用的是导出物，别让玩家卡在这里
		save_circuit_now(name)
		_notify_saved(on_saved, name)
		return
	#无界面（自动测试）里没人能点保存框：直接往下走，别把流程挂在这里
	if DisplayServer.get_name() == "headless":
		_notify_saved(on_saved, "")
		return
	_prompt_save_dialog(on_saved)

func _notify_saved(on_saved: Callable, name: String) -> void:
	if on_saved.is_valid():
		on_saved.call(name)

#弹保存框；on_saved 在存成功后回调（「应用到机器人」靠它接着往下走）
func _prompt_save_dialog(on_saved: Callable) -> void:
	var dialog = preload("res://ui/dialog/sw_save_dialog.tscn").instantiate()
	#回填当前存档名：覆盖保存不用每次重新敲一遍
	dialog.call("set_default_name", current_save_name)
	dialog.save_confirmed.connect(func (name: String):
		print("[Save] 开始保存: ", name)
		#先隐藏对话框再截图，否则缩略图里会有弹框
		dialog.visible = false
		await get_tree().process_frame
		await RenderingServer.frame_post_draw
		if save_circuit_now(name):
			_notify_saved(on_saved, name)
		else:
			#存不下（磁盘/权限）也别把人卡住：绑定用的导出物已经在新结构上了
			_notify_saved(on_saved, name)
	)
	get_tree().paused = true
	get_tree().root.add_child(dialog)
	dialog.popup_centered()

func _on_load_requested() -> void:
	#读档会清空世界并整表重建电路，后台任务跑到一半会让两边互相拆台
	if buildSystem != null and buildSystem.is_job_running():
		buildSystem.notify_job_busy("任务进行中，请稍候再加载")
		return
	var dialog = preload("res://ui/dialog/sw_load_dialog.tscn").instantiate()
	dialog.load_confirmed.connect(_on_load_confirmed)
	get_tree().paused = true
	get_tree().root.add_child(dialog)
	dialog.popup_centered()

func _on_load_confirmed(name: String) -> void:
	await load_save_by_name(name)

#读档主流程：玩家点「加载」与机器人面板「修改电路」自动进电路场景都走这里。
#成功时记下存档名，之后保存对话框可以直接回填它
func load_save_by_name(name: String) -> bool:
	_show_progress("读取存档…")
	#让进度窗先画出来，再开始同步解析 JSON
	await get_tree().process_frame
	var data = SWSaveManager.load_builds(name)
	if data.is_empty():
		push_warning("无法加载存档: " + name)
		_hide_progress()
		get_tree().paused = false
		return false
	if buildSystem:
		await buildSystem.load_save_data_async(data, _update_progress)
	#恢复视口（缩放与偏移）
	var camera := get_viewport().get_camera_2d() as SWCamera2D
	SWSaveManager.apply_viewport(camera, data)
	#存档 JSON 树立即释放：几十 MB 的文本解析出来的 Dictionary/Array 树大概是它体积的
	#4~8 倍，而且里面有上万个嵌套 pos/state 子字典。建筑已经建完，留着只是白占内存。
	#协程局部变量会活到函数返回，这里显式清空让内存在玩家开局前就退回去。
	data.clear()
	#读档成功才算「当前存档」：失败时保留原来的名字，别把回填弄丢
	current_save_name = name
	#旧世界的结构改动跟着旧世界一起作废：不清的话退出时会拿新世界导出的结构
	#去覆盖另一次存档的电路文件
	SESSION.edited_save = ""
	_hide_progress()
	get_tree().paused = false
	print("加载存档成功: ", name)
	return true

var _progress_win: Window = null
var _progress_label: Label = null
var _progress_bar: ProgressBar = null

func _show_progress(title_text: String) -> void:
	if _progress_win == null:
		var win := Window.new()
		#无边框+常驻处理：读档期间主树是暂停的，进度窗仍要能刷新
		win.borderless = true
		win.unresizable = true
		win.process_mode = Node.PROCESS_MODE_ALWAYS
		win.size = Vector2i(360, 92)
		var box := VBoxContainer.new()
		box.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		box.offset_left = 18
		box.offset_top = 18
		box.offset_right = -18
		box.offset_bottom = -18
		win.add_child(box)
		_progress_label = Label.new()
		box.add_child(_progress_label)
		_progress_bar = ProgressBar.new()
		_progress_bar.show_percentage = false
		_progress_bar.min_value = 0.0
		_progress_bar.max_value = 1.0
		_progress_bar.custom_minimum_size = Vector2(0, 18)
		box.add_child(_progress_bar)
		_progress_win = win
		get_tree().root.add_child(win)
	_progress_label.text = title_text
	_progress_bar.value = 0.0
	_progress_win.popup_centered()

func _update_progress(pct: float, text: String) -> void:
	if _progress_bar != null:
		_progress_bar.value = pct
	if _progress_label != null:
		_progress_label.text = text

func _hide_progress() -> void:
	if _progress_win != null:
		_progress_win.queue_free()
		_progress_win = null
		_progress_label = null
		_progress_bar = null
