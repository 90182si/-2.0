# ==============================================================================
# 文件：domain/build/modules/sw_build_module.gd
# 用途：**建筑层模块**。把 SWBuildLayerSystem（建筑增删/框选/剪贴板/后台分片任务/
#       时钟与 IO 端口/电路重建）包进统一的 SWModule 生命周期，让它的输入输出
#       全部走「命令系统 + 事件总线」。
#
# 依赖（全部为基类 + 契约，业务对象由外部注入）：
#   - core/lifecycle/sw_module.gd              模块基类（生命周期 / 状态机 / 自动回收）
#   - core/command/sw_command_ids.gd        本模块注册的命令 ID
#   - core/event_bus/sw_event_names.gd          发布/订阅的事件名
#   - core/event_bus/sw_payload.gd              payload/args 取值助手
#   - 注入：view/build/sw_build_layer_system.gd（被包装对象，**不 import**）
#
# 数据流（重构后的目标形态）：
#
#     HOLD 模块 --(事件 BUILD_PLACE/BUILD_REMOVE/BUILD_SELECT_RECT)--> 本模块订阅
#     本模块 --(事件 BUILD_PLACED/BUILD_SELECTION_CHANGED/...)--> HUD / 实体层 / 存档
#     外部 --(命令 BUILD_*)--> 分发器 --(处理器)--> 本模块 --> 系统
#
# 设计要点：
#   1. **事件到系统方法的转发放在本模块**（见 _bridge_table）。系统里原有的
#      `on_hold_idle_builds()` 等公开入口一行不改，回归用例继续可用。
#   2. **不订阅自己发的事件**：本模块发 BUILD_PLACED（完成通知），绝不订阅
#      BUILD_PLACE（请求）。请求与完成分成两组名字，循环依赖在结构上就不可
#      能出现——这也是"模块间禁止直接互调"能落地的前提。
#   3. **停模块即静默**：stop() 后不再订阅 BUILD_PLACE 等请求，
#      手持层继续工作但"放不进去"；建筑层自己的系统状态（地图上已有建筑）不动。
# ==============================================================================
class_name SWBuildModule
extends SWModule

const ARG_BUILDS: StringName = &"builds"
const ARG_POSITIONS: StringName = &"positions"
const ARG_REPLACE: StringName = &"replace"
const ARG_RECT: StringName = &"rect"
## 完成通知类信号的转发表（与 SWBuildLayer 共用同一份数据，避免两处漂移）
const BUILD_SIGNAL_FORWARDS := preload("res://core/event_bus/sw_build_signal_forward.gd")
## 信号适配器：把"Godot 系统信号"接到本模块的 _publish_signal（见该文件头的坑位说明）。
const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")

## 被包装的建筑层系统（SWBuildLayerSystem）。鸭子类型调用，原因同手持层模块。
var layer_system = null

## 已安装的事件桥（Array[Dictionary]，每项 {topic, handle}），stop 时逐个退订。
var _subs: Array = []

## 非托管模式下直连系统信号的登记（Array[Dictionary]，每项 {signal, callable}）
var _sys_bridges: Array = []


# ==============================================================================
# region 生命周期钩子
# ==============================================================================
func module_id() -> StringName:
	return SWModuleIds.BUILD_LAYER


func module_name() -> String:
	return "建筑层"


## 启动：订阅上游请求事件 + 注册命令。
##
## 注意订阅与命令的差异：命令由基类自动回收，事件句柄这里显式记账
## （listen() 已自动登记到基类账本里，这里的 _subs 只是为了让
##  "重新启用时精确重装"这件事可读，见 attach_system）。
func _on_start() -> bool:
	_install_bridges()
	_register_commands()
	if layer_system == null:
		push_warning("[SWBuildModule] 未注入建筑层系统，模块空转（命令会被拒绝执行）")
	return true


## 停止：退订上游请求事件。
##
## 系统本身**不**被清空：地图上已有的建筑属于游戏数据，不该因为停一个模块就消失。
func _on_stop() -> void:
	_remove_bridges()


func _on_enable_changed(value: bool) -> void:
	if value:
		_install_bridges()
	else:
		_remove_bridges()
# endregion


# ==============================================================================
# region 公开接口
# ==============================================================================
## 注入被包装的系统（可在 start 前/后调用）。
func attach_system(system) -> bool:
	if system == layer_system:
		return is_active()
	_remove_bridges()
	layer_system = system
	if state == SWModuleState.RUNNING and enabled:
		_install_bridges()
	return is_active()


## 当前被包装的系统（只读用途；写操作走命令）。
func get_layer_system():
	return layer_system


## 后台任务（粘贴/删除/读档）是否在进行：期间禁止再发新任务与保存。
func is_job_running() -> bool:
	if layer_system == null or not is_active():
		return false
	return bool(layer_system.call("is_job_running"))


## 剪贴板准备（复制/剪切分帧克隆）是否在进行。
func is_clipboard_busy() -> bool:
	if layer_system == null or not is_active():
		return false
	return bool(layer_system.call("is_clipboard_busy"))


## 当前选中的建筑数量（HUD 用）。
func get_selection_count() -> int:
	if layer_system == null:
		return 0
	var sel: Variant = layer_system.get("_selected_builds")
	return (sel as Dictionary).size() if sel is Dictionary else 0
# endregion


# ==============================================================================
# region 事件桥：订阅"上游请求"事件
# ==============================================================================
func _install_bridges() -> void:
	if layer_system == null or not _subs.is_empty():
		return
	# 托管模式（正式场景）：系统信号由 SWBuildLayer 转发进来，
	# 本模块若再连一遍会**重复投递**同一事件，所以这里什么都不接。
	# 判定规则集中在 _layer_bridges_module()，与手持层模块保持一致。
	if not _layer_bridges_module():
		# 未托管（测试手工 new 的系统 / 图层被单独用）：自己连系统信号，
		# 让"完成通知"依然能到总线（例如 edit_build_requested -> CIRCUIT_PORT_EDIT_REQUESTED）
		for signal_name: StringName in BUILD_SIGNAL_FORWARDS.LIST:
			if not layer_system.has_signal(signal_name):
				continue
			var sys_cb := SIGNAL_BRIDGE.make(layer_system, signal_name, Callable(self, "_publish_signal"))
			if not sys_cb.is_valid():
				continue
			layer_system.connect(signal_name, sys_cb)
			_sys_bridges.append({ "signal": signal_name, "callable": sys_cb })
	# 这些是**请求**语义的事件（手持层发出）：只有本模块认领。
	# 用 filter 把"来源是自己"的情况挡掉，避免未来有人把同一事件名复用成完成通知时打转。
	_subs.append({
		"topic": SWEventNames.BUILD_PLACE,
		"handle": listen(SWEventNames.BUILD_PLACE, _on_build_place),
	})
	_subs.append({
		"topic": SWEventNames.BUILD_REMOVE,
		"handle": listen(SWEventNames.BUILD_REMOVE, _on_build_remove),
	})
	_subs.append({
		"topic": SWEventNames.BUILD_SELECT_RECT,
		"handle": listen(SWEventNames.BUILD_SELECT_RECT, _on_build_select_rect),
	})
	_subs.append({
		"topic": SWEventNames.BUILD_DESELECT_RECT,
		"handle": listen(SWEventNames.BUILD_DESELECT_RECT, _on_build_deselect_rect),
	})
	_subs.append({
		"topic": SWEventNames.HOLD_PLACE_ENDED,
		"handle": listen(SWEventNames.HOLD_PLACE_ENDED, _on_hold_place_ended),
	})
	_subs.append({
		"topic": SWEventNames.HOLD_ERASE_ENDED,
		"handle": listen(SWEventNames.HOLD_ERASE_ENDED, _on_hold_erase_ended),
	})
	_subs.append({
		"topic": SWEventNames.HOLD_CLEARED,
		"handle": listen(SWEventNames.HOLD_CLEARED, _on_hold_cleared),
	})


func _remove_bridges() -> void:
	for row: Dictionary in _subs:
		var handle: int = row["handle"]
		if handle >= 0 and event_bus() != null:
			event_bus().unsub(handle)
	_subs.clear()
	# 非托管模式下直连的系统信号也要断开，否则停模块后仍在往总线发
	if layer_system != null:
		for row: Dictionary in _sys_bridges:
			var cb: Callable = row["callable"]
			if layer_system.is_connected(row["signal"], cb):
				layer_system.disconnect(row["signal"], cb)
	_sys_bridges.clear()


## 是否由图层负责转发系统信号（托管模式）。
## 与 SWHoldModule._layer_bridges_module() 同一口径：两条转发路径必须严格二选一。
## （get() 返回 Variant，不能直接 bool(...)——对象上无该构造函数会运行时报错。）
func _layer_bridges_module() -> bool:
	if layer_system == null:
		return false
	# 标记在**图层**（SWLayer 子类）上，不在系统上：系统是纯逻辑对象，不该知道谁装配了它。
	var view_node: Variant = layer_system.get("view")
	if view_node == null or not (view_node is Node):
		return false
	var flag: Variant = (view_node as Node).get("managed_by_layer_manager")
	return flag is bool and flag == true


## 非托管模式下的系统信号回调：统一交给 _publish_signal 翻译。
##
## ⚠ **绝不加 key 参数**：Godot 的 Callable.bind() 永远把绑定参数**追加在最后**，
## 所以 2 参数信号(tool_selected 之类)会派发成 (a, b, key) —— 绑定键落到 b 而不是
## 第三个位置。写成交错的 (a, b, key) 会让 key 恒为空，match 全落 default，
## 表现为"事件一个都不发"（曾踩过一次）。这里只接前三个实参，键由 _forward_system_signal
## （绑定在最后一个位置，因为它的签名末尾正好是 key）负责。托管模式下图层走的是
## _forward_system_signal(a, b, c, signal_name) —— 那个函数的 key 在第四位，与签名对齐，安全。
func _on_system_signal(a = null, b = null, c = null) -> void:
	push_warning("[SWBuildModule] 内部桥接回调被调用：托管模式下应由图层转发，"
		+ "请检查 _layer_bridges_module() 判定与 _install_bridges() 的分支")
	# 这里拿不到键名，但三个实参足以按形状区分：Array 只可能来自放置/擦除，
	# Rect2 只可能来自框选，SWBuildItemDefine 只可能来自"编辑元件请求"。
	# 之所以不直接 return：万一图层的 managed 标记还没置位，事件也要发得出去。
	_publish_by_shape(a, b, c)


## 按实参形状推断事件种类（仅在拿不到键名时的兜底）。
func _publish_by_shape(a = null, b = null, c = null) -> void:
	if a is Array:
		# 放置：(builds, positions, replace) / 擦除：(positions,)
		if b is Array:
			_publish_signal(&"hold_idle_builds", a, b, c)
		else:
			_publish_signal(&"hold_remove_builds", a, null, null)
	elif a is Rect2:
		_publish_signal(&"select_builds_by_rect", a, null, null)
	elif a != null:
		_publish_signal(&"edit_build_requested", a, null, null)


## BUILD_PLACE：放置一批（模板 × 格子笛卡尔积）。切到系统线程里同步建立任务即可，
## 真正的克隆与入图由系统的分片循环在后续帧完成（不阻塞本帧）。
func _on_build_place(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var builds: Array = SWPayload.get_array(payload, ARG_BUILDS)
	var positions: Array = SWPayload.get_array(payload, ARG_POSITIONS)
	if builds.is_empty() or positions.is_empty():
		return
	var replace: bool = SWPayload.get_bool(payload, ARG_REPLACE, false)
	layer_system.call("on_hold_idle_builds", builds, positions, replace)
	_emit_selection()


## BUILD_REMOVE：擦掉若干格上的建筑（按住右键连刷会连续触发）。
func _on_build_remove(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var positions: Array = SWPayload.get_array(payload, ARG_POSITIONS)
	if positions.is_empty():
		return
	layer_system.call("on_hold_remove_builds", positions)


## BUILD_SELECT_RECT：框选加选（Ctr+左键拖）。
func _on_build_select_rect(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var rect: Rect2 = SWPayload.get_rect2(payload, ARG_RECT)
	layer_system.call("on_select_by_rect", rect)
	_emit_selection()


## BUILD_DESELECT_RECT：框选减选（Ctrl+右键拖）。
func _on_build_deselect_rect(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var rect: Rect2 = SWPayload.get_rect2(payload, ARG_RECT)
	layer_system.call("on_deselect_by_rect", rect)
	_emit_selection()


## 放置拖拽结束：把按住期间攒下的建筑一次性求值（系统的既有行为）。
func _on_hold_place_ended(_payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	layer_system.call("on_place_drag_ended")
	_emit_selection()


## 擦除拖拽结束：统一做电路善后。
func _on_hold_erase_ended(_payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	layer_system.call("on_erase_drag_ended")


## 手持被清空：系统里也要把暂存的拖拽记账收掉。
func _on_hold_cleared(_payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	layer_system.call("on_drag_ended")
# endregion


# ==============================================================================
# region 命令处理器
# ==============================================================================
func _register_commands() -> void:
	register_command(SWCommandIds.BUILD_PLACE, _cmd_place)
	register_command(SWCommandIds.BUILD_REMOVE, _cmd_remove)
	register_command(SWCommandIds.BUILD_SELECT_BY_RECT, _cmd_select_by_rect)
	register_command(SWCommandIds.BUILD_DESELECT_BY_RECT, _cmd_deselect_by_rect)
	register_command(SWCommandIds.BUILD_CLEAR, _cmd_clear)
	register_command(SWCommandIds.BUILD_PASTE, _cmd_paste)
	register_command(SWCommandIds.BUILD_COPY_SELECTION, _cmd_copy)
	register_command(SWCommandIds.BUILD_CUT_SELECTION, _cmd_cut)
	register_command(SWCommandIds.BUILD_DELETE_SELECTION, _cmd_delete_selection)
	register_command(SWCommandIds.BUILD_CLICK_AT, _cmd_click_at)
	register_command(SWCommandIds.BUILD_LOAD_SAVE, _cmd_load_save)


## BUILD_PLACE（命令形态）：与事件形态等价，方便脚本/测试主动放置。
## args: {builds, positions, replace: bool}
func _cmd_place(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var builds: Array = SWPayload.get_array(args, ARG_BUILDS)
	var positions: Array = SWPayload.get_array(args, ARG_POSITIONS)
	if builds.is_empty() or positions.is_empty():
		# 参数非法按"拒绝"上报，而不是当成成功——否则调用方无从发现自己的错误
		return false
	layer_system.call("on_hold_idle_builds", builds, positions,
			SWPayload.get_bool(args, ARG_REPLACE, false))
	return true


## BUILD_REMOVE：擦除指定格子。
## args: {positions: Array[Vector2i]}
func _cmd_remove(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var positions: Array = SWPayload.get_array(ctx.get("args", {}), ARG_POSITIONS)
	if positions.is_empty():
		return false
	layer_system.call("on_hold_remove_builds", positions)
	return true


## BUILD_SELECT_BY_RECT：世界坐标矩形框选。
## args: {rect: Rect2, subtract: bool = false}
func _cmd_select_by_rect(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var rect: Rect2 = SWPayload.get_rect2(args, ARG_RECT)
	if SWPayload.get_bool(args, &"subtract", false):
		layer_system.call("on_deselect_by_rect", rect)
	else:
		layer_system.call("on_select_by_rect", rect)
	return true


## BUILD_DESELECT_BY_RECT：框选减选。
func _cmd_deselect_by_rect(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("on_deselect_by_rect", SWPayload.get_rect2(ctx.get("args", {}), ARG_RECT))
	return true


## BUILD_CLEAR：清空整个地图上的建筑（不可撤销，命令对象自己回报 can_undo=false）。
func _cmd_clear(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("clear_all_builds")
	return true


## BUILD_PASTE：把剪贴板内容粘贴到当前选中/中心位置（系统内部分帧执行）。
func _cmd_paste(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("_do_paste")
	return true


## BUILD_COPY_SELECTION：复制当前选中的建筑到剪贴板（分帧克隆）。
func _cmd_copy(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	if get_selection_count() == 0:
		return false
	layer_system.call("_do_copy")
	return true


## BUILD_CUT_SELECTION：剪切当前选中的建筑。
func _cmd_cut(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	if get_selection_count() == 0:
		return false
	layer_system.call("_do_cut")
	return true


## BUILD_DELETE_SELECTION：删除当前选中的建筑。
func _cmd_delete_selection(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	if get_selection_count() == 0:
		return false
	layer_system.call("_do_delete_selected")
	return true


## BUILD_CLICK_AT：模拟在地图某格按一次左键（按钮/开关翻转、接口元件弹面板）。
## args: {grid_pos: Vector2i}
## 这是"按钮/开关"最常用的一条：HUD 或脚本不必伪造 InputEvent。
func _cmd_click_at(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var pos: Vector2i = SWPayload.get_vec2i(ctx.get("args", {}), &"grid_pos", Vector2i(-9999, -9999))
	if pos == Vector2i(-9999, -9999):
		return false
	# click_build_at 返回 false = 这一格没东西可点，如实上报
	return bool(layer_system.call("click_build_at", pos))


## BUILD_LOAD_SAVE：读档重建建筑表（异步分片，进度走 BUILD_JOB_PROGRESS 事件）。
## args: {data: Dictionary（SWSaveManager.load_builds 的产物）}
##
## 注意：这里只负责"把数据灌进建筑表"，读档的完整流程（读盘/相机/存档名）
## 仍由装配层（SWLayerManager）掌控——那涉及磁盘与窗口，不属于建筑层职责。
func _cmd_load_save(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var data: Variant = ctx.get("args", {}).get(&"data", null)
	if not data is Dictionary:
		return false
	layer_system.call("load_save_data_async", data, Callable(self, "_on_load_progress"))
	return true
# endregion


# ==============================================================================
# region 完成通知（系统 -> 总线）
# ==============================================================================
## 把"选中集合变化"发给总线（HUD 刷新选中信息用）。
func _emit_selection() -> void:
	emit_event(SWEventNames.BUILD_SELECTION_CHANGED, {
		"count": get_selection_count(),
		"source": module_id(),
	})


## 读档进度回调：转成事件，HUD 的进度条订阅它，不必认识建筑层。
func _on_load_progress(percent: float, text: String) -> void:
	emit_event(SWEventNames.BUILD_JOB_PROGRESS, {
		"percent": percent,
		"text": text,
		"source": module_id(),
	})


## 系统信号 -> 总线事件的翻译（**唯一实现**）。
##
## 两条调用路径共用它，保证语义只有一份：
##   1. 图层托管时：SWBuildLayer._forward_system_signal() -> 这里；
##   2. 未托管时（测试里手工 new 的系统）：本模块 _install_bridges() 自己连系统信号 -> 这里。
##
## @param key 系统信号名（见 core/event_bus/sw_build_signal_forward.gd 的 LIST）
## @param a 该信号的第一个参数（信号声明顺序）
func _publish_signal(key: StringName, a = null, _b = null, _c = null) -> void:
	if not is_active():
		return
	match key:
		&"edit_build_requested":
			publish_event(SWEventNames.CIRCUIT_PORT_EDIT_REQUESTED, { "build": a })
		&"source_state_changed":
			publish_event(SWEventNames.CIRCUIT_SOURCE_STATE_CHANGED, {})
		_:
			# 表里加了信号却忘了在这里加 case：故意留可见告警，不静默吞掉
			push_warning("[SWBuildModule] 未知的桥接键: %s" % String(key))
# endregion


# ==============================================================================
# region 内部工具
# ==============================================================================
func _require_system() -> bool:
	if not is_active():
		return false
	if layer_system == null:
		push_warning("[SWBuildModule] 未注入建筑层系统，命令被拒绝")
		return false
	return true
# endregion
