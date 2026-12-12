class_name SWHoldLayer extends SWLayer

# 信号转发表（契约层数据）：图层与手持层模块共用同一份清单，避免两处漂移
const HOLD_SIGNAL_FORWARDS := preload("res://core/event_bus/sw_hold_signal_forward.gd")
# 装配层：只在"取本图层对应的模块"时用到一个静态查询，不产生反向依赖
#（SWLayerManager 引用图层与模块，图层引用它的静态方法，C#/GDScript 都不构成循环实例化）
const LAYER_MANAGER := preload("res://core/manager/sw_layer_manager.gd")

@onready var sw_draw_manager: SWDrawManager = $SWDrawManager
@onready var sw_draw_manager_shadow: SWDrawManager = $SWDrawManager2
@onready var select_rect: ColorRect = $SelectRect

@export var hold_shadow_define:SWBuildDefine
@export var hold_spring_frequency_hz: float = 6.0
@export var hold_damping_ratio: float = 0.7
@export var hold_max_substep: float = 1.0 / 60.0
# 节流后发出，系统转发为 select_by_rect
signal selectBuildsByRect(rect: Rect2)

# Tab 会被 GUI 的焦点切换先吃掉（点过工具栏按钮后焦点还在按钮上，Tab 走的是 ui_focus_next），
# 根本到不了 _unhandled_input。手持单根电线A/B 时在 GUI 之前截一次；
# 文本框（蓝图命名等）自己要用 Tab，跳过。
func _input(event: InputEvent) -> void:
	var ek := event as InputEventKey
	if ek == null or not ek.pressed or ek.is_echo() or ek.keycode != KEY_TAB:
		return
	if layer_system == null or layer_system.enable == false:
		return
	var focus_owner := get_viewport().gui_get_focus_owner()
	if focus_owner is LineEdit or focus_owner is TextEdit:
		return
	if layer_system.handle_input(ek):
		get_viewport().set_input_as_handled()

# =========================================================
# 给 SWHoldLayerSystem 的视图接口
# =========================================================
func get_hold_shadow_define() -> SWBuildDefine:
	return hold_shadow_define
func get_mouse_world_pos() -> Vector2:
	var viewport := get_viewport()
	var mouse_pos := viewport.get_mouse_position()
	## 视口坐标转为世界坐标（canvas 坐标）
	var world_pos = SWCommon.GetGlobalPosByViewPos(mouse_pos,viewport)
	return world_pos
func get_mouse_grid_world_pos() -> Vector2i:
	var world_pos := get_mouse_world_pos()
	return SWCommon.GetGridPos(Vector2i(world_pos))
func get_anchor_pos(worldPos: Vector2) -> Vector2i:
	var centerOffset = sw_draw_manager_shadow.getHoldCenter()
	return SWCommon.GetGridPos(Vector2i(worldPos - centerOffset + Vector2(SWDefine.GRID_SIZE / 2)))
func show_hold(draw_data:SWDrawData,shadow_data:SWDrawData) -> void:
	sw_draw_manager.setHoldBuild(draw_data)
	sw_draw_manager_shadow.setHoldBuild(shadow_data)
# 安装分帧准备好的手持数据（复制/剪切）：两份克隆由调用方一起分批建好，
# make_visible=false 时区块照常建、只是先不上屏，等构建完再统一显示
func install_hold_prepared(draw_data:SWDrawData,shadow_data:SWDrawData,make_visible:bool) -> void:
	set_hold_visible(make_visible)
	show_hold(draw_data,shadow_data)
func clear_hold() -> void:
	sw_draw_manager.setHoldBuild(null)
	sw_draw_manager_shadow.setHoldBuild(null)
# 手持预览显隐：隐藏时对之后新建的区块同样生效
func set_hold_visible(enable:bool) -> void:
	sw_draw_manager.set_visible(enable)
	sw_draw_manager_shadow.set_visible(enable)
# 手持预览是否已构建完毕（两个绘制层都没有待处理任务/卸载中的区块）
func is_hold_render_idle() -> bool:
	return sw_draw_manager.is_idle() and sw_draw_manager_shadow.is_idle()
# 还差多少个区块没建出来（供准备进度条使用）
func get_hold_pending_count() -> int:
	return sw_draw_manager.get_pending_task_count() + sw_draw_manager_shadow.get_pending_task_count()
func get_hold_draw_data() -> SWDrawData:
	return sw_draw_manager.getHoldBuild()
func get_shadow_draw_data() -> SWDrawData:
	return sw_draw_manager_shadow.getHoldBuild()
func set_hold_draw_pos(world_pos:Vector2) -> void:
	sw_draw_manager.setHoldBuildsPos(world_pos)
	sw_draw_manager_shadow.setHoldBuildsPos(world_pos)
func refresh_hold_render(chunk_positions: Array) -> void:
	sw_draw_manager.recalcHoldCenter()
	sw_draw_manager_shadow.recalcHoldCenter()
	sw_draw_manager.updataAllChunks()
	sw_draw_manager_shadow.updataAllChunks()
	if not chunk_positions.is_empty():
		sw_draw_manager.updataChunks(chunk_positions)
		sw_draw_manager_shadow.updataChunks(chunk_positions)
# ---- 电线拖拽预览线 ----
# 世界坐标下的折线（挂在手持层节点上，与 SelectRect 同一坐标系），
# 合法=绿、非法=红：红色表示这一笔松手也不会落子（障碍跨不过去或端点被占）
const PREVIEW_COLOR_OK := Color(0.35, 1.0, 0.5, 0.8)
const PREVIEW_COLOR_BAD := Color(1.0, 0.22, 0.2, 0.85)
var _wire_preview: Line2D = null

func _ensure_wire_preview() -> Line2D:
	if _wire_preview != null:
		return _wire_preview
	_wire_preview = Line2D.new()
	#宽度按格子尺寸的一小半，看起来就像一根加粗的电线；世界坐标所以随缩放一起变
	_wire_preview.width = float(SWDefine.GRID_SIZE.x) * 0.26
	_wire_preview.joint_mode = Line2D.LINE_JOINT_ROUND
	_wire_preview.begin_cap_mode = Line2D.LINE_CAP_ROUND
	_wire_preview.end_cap_mode = Line2D.LINE_CAP_ROUND
	_wire_preview.antialiased = true
	#预览要压住手持与地块，但不能盖住 HUD（HUD 在独立 CanvasLayer 上）
	_wire_preview.z_index = 200
	_wire_preview.visible = false
	add_child(_wire_preview)
	return _wire_preview

func show_wire_preview(points: PackedVector2Array, valid: bool) -> void:
	var line := _ensure_wire_preview()
	line.points = points
	line.default_color = PREVIEW_COLOR_OK if valid else PREVIEW_COLOR_BAD
	line.visible = true

func hide_wire_preview() -> void:
	if _wire_preview != null:
		_wire_preview.visible = false

#预览线当前颜色与显隐（测试与排障用：红色 = 这一笔松手不会落子）
func get_wire_preview_color() -> Color:
	return _wire_preview.default_color if _wire_preview != null else Color.TRANSPARENT
func is_wire_preview_visible() -> bool:
	return _wire_preview != null and _wire_preview.visible

# ---- 框选矩形 ----
func set_select_rect_origin(pos: Vector2, color: Color) -> void:
	select_rect.color = color
	select_rect.position = pos
func update_select_rect(from_pos: Vector2, to_pos: Vector2) -> Rect2:
	select_rect.size = (to_pos - from_pos).abs()
	select_rect.position = Vector2(minf(from_pos.x, to_pos.x), minf(from_pos.y, to_pos.y))
	return select_rect.get_rect()
func get_select_rect() -> Rect2:
	return select_rect.get_rect()
func show_select_rect() -> void:
	select_rect.visible = true
func hide_select_rect() -> void:
	select_rect.size = Vector2.ZERO
	select_rect.visible = false
func reset_select_color() -> void:
	select_rect.color = Color(0.557, 1.0, 1.0, 0.3)
# ---- 框选节流 ----
func request_select_by_rect(rect: Rect2) -> void:
	_handle_optimized_select_builds(get_mouse_world_pos(), rect)
func reset_select_throttle() -> void:
	_last_mouse_pos_for_select = Vector2.ZERO
	_last_emit_select_rect = Rect2(0, 0, 0, 0)
	_pending_select_rect = Rect2(0, 0, 0, 0)
	if _select_throttle_timer != null and not _select_throttle_timer.is_stopped():
		_select_throttle_timer.stop()

# 图层是否由装配层（SWLayerManager）托管：由 SWLayer._enter_tree 置位。
# 与 SWBuildLayer.managed_by_layer_manager 同义，见那边的注释（保持一致，避免
# 两个图层用两套约定）。置位后图层内部信号才会被转换成总线事件。
var managed_by_layer_manager: bool = false

func create_layer_system() -> SWLayerSystem:
	return SWHoldLayerSystem.new()

func _ready() -> void:
	sw_draw_manager.setDrawMode(SWDefine.GridDrawMode.ByHold)
	sw_draw_manager_shadow.setDrawMode(SWDefine.GridDrawMode.HoldShadow)
	sw_draw_manager.useName = "Hold"
	sw_draw_manager_shadow.useName = "Shadow"
	select_rect.set_visible(false)
	# 初始化优化定时器
	_setup_select_optimization()
	# 托管模式下把系统信号转成总线事件（详见 region 注释）
	#⚠ 不能在这里同步调用：子节点 _ready 先于父节点（SWLayerManager）跑，
	#  此刻 layer_system 还是 null，早装会静默不生效。延后一帧等装配层接上系统。
	call_deferred("_install_module_hooks")


# =========================================================
# 托管模式：把本图层系统的事件信号转成总线事件
# =========================================================
# 为什么在这里做而不是在 SWHoldModule 里：
#   装配层（SWLayerManager）在 **本图层 _ready 之后** 才建模块，模块无法在
#   _on_start() 里连接一个还不存在的系统。而图层自己 _ready 时系统已经注入
#   （SWLayerManager 先走 create_layer_system + attach_view，再 add_child 本节点）。
#   让"拥有信号的一端"负责转发，时序上天然成立，也避免了模块与图层互相等待。
#
# 为什么要判 managed_by_layer_manager：
#   没有装配层时（测试里手工 new 的系统、或图层被单独拖进场景）模块会自己连
#   系统信号；若两边都转，同一事件会被投递两遍。
const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")
var _hooked_system: SWLayerSystem = null
# 每条转发记录 {signal, callable}，_exit_tree 时精确断开
var _module_hooks: Array = []

## 需要转成总线事件的系统信号清单（与 SWHoldModule._BRIDGE_SIGNALS 一致）。
## 有了它，系统新增一个信号只要往这里加一行，不用改回调里的 match。
## 列表是"数据"不是"实现"，所以放在契约层 core/event 下，两边 preload 同一份，
## 不会出现"两处清单漂移、某个信号漏转发"这种静默失败。
const _MODULE_SIGNAL_FORWARD: Array[StringName] = HOLD_SIGNAL_FORWARDS.LIST

## 安装转发：幂等（重复调用不会重复连接）。
func _install_module_hooks() -> void:
	if not managed_by_layer_manager:
		return
	if _hooked_system != null or layer_system == null:
		return
	_hooked_system = layer_system
	for signal_name: StringName in _MODULE_SIGNAL_FORWARD:
		if not _hooked_system.has_signal(signal_name):
			continue
		var cb := SIGNAL_BRIDGE.make(_hooked_system, signal_name, Callable(self, "_forward_publish"))
		_hooked_system.connect(signal_name, cb)
		_module_hooks.append({ "signal": signal_name, "callable": cb })

## 卸载转发：图层退出树时调用（系统在 SWLayer._exit_tree 里被 detach，信号不会再有）。
func _remove_module_hooks() -> void:
	if _hooked_system != null:
		for row: Dictionary in _module_hooks:
			var cb: Callable = row["callable"]
			if _hooked_system.is_connected(row["signal"], cb):
				_hooked_system.disconnect(row["signal"], cb)
	_module_hooks.clear()
	_hooked_system = null

## 统一转发入口：把系统信号的散参数交给模块翻译成事件。
## 这里只负责"找到模块"，翻译规则全部在模块里（唯一的一处实现）。
func _forward_publish(key: StringName, a = null, b = null, c = null) -> void:
	var module = get_module()
	if module != null and module.has_method("_publish_signal"):
		module.call("_publish_signal", key, a, b, c)

## 取本图层对应的引擎模块（由装配层注入；没有装配层时为 null）。
func get_module():
	return LAYER_MANAGER.find_module_of(self)

func _exit_tree() -> void:
	# 先拆转发再让基类 detach 系统：系统对象此时仍有效，能安全 disconnect。
	# 场景树内部搬迁（分屏接管/返回全屏）时例外：钩子要留着，之后没人会重装
	if not SW_SESSION.relocating_scene:
		_remove_module_hooks()
	super._exit_tree()
	
func on_view_rect_changed(viewRect:Rect2,speedVec:Vector2) -> void:
	sw_draw_manager.on_view_rect_changed(viewRect,speedVec)
	sw_draw_manager_shadow.on_view_rect_changed(viewRect,speedVec)
	super.on_view_rect_changed(viewRect,speedVec)


#region 优化相关函数
# 优化相关变量
var _select_throttle_timer: Timer = null
var _last_select_emit_time: int = 0
var _select_emit_interval: int = 100  # 毫秒
var _pending_select_rect: Rect2 = Rect2(0,0,0,0)
var _last_mouse_pos_for_select: Vector2 = Vector2.ZERO
var _select_distance_threshold: float = 15.0  # 像素
var _last_emit_select_rect: Rect2 = Rect2(0,0,0,0)
# 优化相关函数
func _setup_select_optimization() -> void:
	"""设置选择优化定时器"""
	if _select_throttle_timer == null:
		_select_throttle_timer = Timer.new()
		_select_throttle_timer.one_shot = true
		_select_throttle_timer.timeout.connect(_on_select_throttle_timeout)
		add_child(_select_throttle_timer)
	_select_throttle_timer.wait_time = _select_emit_interval / 1000.0
func _on_select_throttle_timeout() -> void:
	"""选择节流定时器回调"""
	if _pending_select_rect != Rect2(0,0,0,0):
		_emit_select_builds_signal(_pending_select_rect)
		_pending_select_rect = Rect2(0,0,0,0)
		_last_select_emit_time = Time.get_ticks_msec()
func _handle_optimized_select_builds(mouse_pos: Vector2, current_rect: Rect2) -> void:
	"""处理优化的选择构建信号"""
	# 检查距离阈值
	if _last_mouse_pos_for_select != Vector2.ZERO:
		var distance = _last_mouse_pos_for_select.distance_to(mouse_pos)
		if distance < _select_distance_threshold:
			return  # 距离太近，忽略
	
	# 检查时间节流
	var current_time = Time.get_ticks_msec()
	if current_time - _last_select_emit_time >= _select_emit_interval:
		_emit_select_builds_signal(current_rect)
		_last_mouse_pos_for_select = mouse_pos
		_last_select_emit_time = current_time
	else:
		# 保存到待处理队列
		_pending_select_rect = current_rect
		if _select_throttle_timer != null:
			if not _select_throttle_timer.is_stopped():
				_select_throttle_timer.stop()
			_select_throttle_timer.start()
		_last_mouse_pos_for_select = mouse_pos
func _emit_select_builds_signal(rect: Rect2) -> void:
	"""发射选择构建信号，避免重复发射相同内容"""
	if _last_emit_select_rect != rect:
		selectBuildsByRect.emit(rect)
		_last_emit_select_rect = rect
# 优化参数调整函数
func set_select_emit_interval(interval_ms: int) -> void:
	"""动态调整选择发射间隔"""
	_select_emit_interval = interval_ms
	if _select_throttle_timer != null:
		_select_throttle_timer.wait_time = interval_ms / 1000.0
func set_select_distance_threshold(threshold: float) -> void:
	"""动态调整选择距离阈值"""
	_select_distance_threshold = threshold
func get_select_optimization_stats() -> Dictionary:
	"""获取选择优化统计信息"""
	return {
		"emit_interval": _select_emit_interval,
		"distance_threshold": _select_distance_threshold,
		"last_emit_time_ago": Time.get_ticks_msec() - _last_select_emit_time,
		"has_pending_emit": _pending_select_rect != Rect2(0,0,0,0)
	}
#endregion

# =========================================================
# 迁移期兼容：旧调用方改完后整块删除
# =========================================================

func isHoldEmpty() -> bool:
	var system := layer_system as SWHoldLayerSystem
	return system.is_hold_empty() if system != null else true
