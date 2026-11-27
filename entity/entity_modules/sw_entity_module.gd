class_name SWEntityModule extends SWModule
# =============================================================================
# 文件：entity/modules/sw_entity_module.gd
# 用途：机器人场景的**实体层引擎模块**。包装 SWEntityLayerSystem（3500+ 行、负责
#       机器人/箱子/LED/MCU 的增删改查、选中、电路绑定、逐拍推进与渲染刷新），
#       把它改造成"命令执行者 + 事件发布者"，使场景根 / HUD / 手持层都不必直接认识它。
#
# 依赖（全部向下，无反向引用）：
#   core/lifecycle/sw_module.gd              模块基类（状态机 + 命令注册 + 订阅记账）
#   core/lifecycle/sw_module_ids.gd          模块 ID 枚举
#   core/command/sw_command_ids.gd        命令 ID 枚举
#   core/event_bus/sw_event_names.gd          事件名枚举
#   core/event_bus/sw_payload.gd              载荷取值助手
#   core/event_bus/sw_entity_signal_forward.gd 实体层信号白名单（与图层侧共用）
#   core/event_bus/sw_signal_bridge.gd        信号→事件适配器（避免 bind 参数错位）
#
# 被谁依赖：只有装配侧（SWLayerManager / SWRobotScene）会 new 它并注入系统。
#
# 设计要点：
#   1) **只包一层壳，不搬算法**：逐拍推进（step_beat_high/low）、批量快进、
#      渲染脏块刷新这些热路径一个字节都不动 —— 它们被节拍器以每秒几十次的频率调用，
#      任何"改成走命令"的想法都会把热路径变成字符串查表 + 字典分配。
#      模块只接管"外部一次性动作"（放置、删除、选中、绑定、存档）。
#   2) 热路径直连保留：节拍器（SWRobotTickModule）通过 bind_entity_system() 拿到的是
#      **系统对象本身**，而不是模块。这是有意的：节拍器 ↔ 实体层是同一场景内的
#      确定性数据流，不是跨模块协作，硬套事件总线只会掉帧。
#   3) 系统信号 → 事件：选中变化等"通知"由本模块翻译后发出去，
#      场景根订阅事件而不是 connect 系统信号，于是机器人场景根不再 import 实体层。
#   4) 独立启停：stop() 只退订 + 断桥，**不清空实体表、不释放渲染资源**——
#      世界数据不该因为停一个模块就消失；重新 start() 一切照旧。
# =============================================================================

const PAYLOAD := preload("res://core/event_bus/sw_payload.gd")
const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")
const ENTITY_FORWARDS := preload("res://core/event_bus/sw_entity_signal_forward.gd")

## 命令参数键（集中定义，避免各处手写字符串拼错）。
const ARG_BUILDS := &"builds"
const ARG_POSITIONS := &"positions"
const ARG_REPLACE := &"replace"
const ARG_RECT := &"rect"
const ARG_SUBTRACT := &"subtract"
const ARG_ENTITY := &"entity"
const ARG_ENTITIES := &"entities"
const ARG_CIRCUIT_FILE := &"circuit_file"
const ARG_GRID_POS := &"grid_pos"
const ARG_COUNT := &"count"
const ARG_PATH := &"path"
const ARG_ENABLED := &"enabled"

## 被包装的实体层系统。用鸭子类型持有（不 import 系统脚本），
## 好处是纯逻辑测试可以 new 一个假系统充当它。
var layer_system = null

## 已建立的事件订阅：[{topic: StringName, handle: int}]
var _subs: Array = []
## 已建立的系统信号桥：[{signal: StringName, callable: Callable}]
## 只在"系统未被装配层托管"时使用。
var _sys_bridges: Array = []


# -----------------------------------------------------------------------------
# 模块身份
# -----------------------------------------------------------------------------

## 模块 ID（注册表/内核/命令日志里都用它标识本模块）。
func module_id() -> StringName:
	return SWModuleIds.ENTITY_LAYER


## 人类可读的模块名，只用于日志与调试输出。
func module_name() -> String:
	return "实体层"


# -----------------------------------------------------------------------------
# 公开接口（只读查询；写操作一律走命令）
# -----------------------------------------------------------------------------

## 注入被包装的实体层系统。可在 start() 前后调用。
## 返回 true 表示注入成功；换系统时会先把旧系统的桥拆干净。
func attach_system(system) -> bool:
	if system == layer_system:
		return is_active()
	_remove_bridges()
	layer_system = system
	if state == SWModuleState.RUNNING and enabled:
		_install_bridges()
	return system != null


## 取回被包装的系统（装配层做对账用）。**业务代码不要用它做写操作**。
func get_layer_system():
	return layer_system


## 实体总数（没有系统时返回 0）。
func get_entity_count() -> int:
	if layer_system == null or not layer_system.has_method("get_entity_count"):
		return 0
	return int(layer_system.call("get_entity_count"))


## 当前选中数（没有系统时返回 0）。
func get_selection_count() -> int:
	if layer_system == null or not layer_system.has_method("get_selection_count"):
		return 0
	return int(layer_system.call("get_selection_count"))


## 读取某个实体的时间线数据（供 HUD 计时面板用；无系统返回 null）。
func get_timing_entity():
	if layer_system == null or not layer_system.has_method("get_timing_entity"):
		return null
	return layer_system.call("get_timing_entity")


# -----------------------------------------------------------------------------
# 生命周期钩子
# -----------------------------------------------------------------------------

## 启动：订阅上游请求事件 → 装系统信号桥 → 注册命令。
## 没有系统也返回 true（模块空转，命令会被拒绝并留下日志），
## 因为"实体层缺席"不该让整个机器人场景启动失败。
func _on_start() -> bool:
	_register_commands()
	_install_bridges()
	if layer_system == null:
		push_warning("[SWEntityModule] 未注入实体层系统，模块空转（命令会被拒绝执行）")
	return true


## 停止：退订事件 + 断系统信号桥。
## **刻意不清空**实体表、选中、渲染缓存 —— 见文件头设计要点 4。
func _on_stop() -> void:
	_remove_bridges()


## 启用/禁用：禁用时闭嘴（拆桥），启用时把桥装回来。
func _on_enable_changed(value: bool) -> void:
	if value:
		_install_bridges()
	else:
		_remove_bridges()


# -----------------------------------------------------------------------------
# 命令注册
# -----------------------------------------------------------------------------

## 注册本模块负责执行的全部命令。
func _register_commands() -> void:
	register_command(SWCommandIds.ENTITY_PLACE, _cmd_place)
	register_command(SWCommandIds.ENTITY_REMOVE_AT, _cmd_remove_at)
	register_command(SWCommandIds.ENTITY_CLEAR_ALL, _cmd_clear_all)

	register_command(SWCommandIds.ENTITY_SELECT_AT, _cmd_select_at)
	register_command(SWCommandIds.ENTITY_SET_SELECTED, _cmd_set_selected)
	register_command(SWCommandIds.ENTITY_CLEAR_SELECTION, _cmd_clear_selection)
	register_command(SWCommandIds.ENTITY_SELECT_RECT, _cmd_select_rect)
	register_command(SWCommandIds.ENTITY_SET_BOX_SELECT_GATE, _cmd_set_box_select_gate)

	register_command(SWCommandIds.ENTITY_COPY_SELECTION, _cmd_copy_selection)
	register_command(SWCommandIds.ENTITY_CUT_SELECTION, _cmd_cut_selection)
	register_command(SWCommandIds.ENTITY_DELETE_SELECTION, _cmd_delete_selection)
	register_command(SWCommandIds.ENTITY_PASTE_CLIPBOARD, _cmd_paste_clipboard)

	register_command(SWCommandIds.ENTITY_BIND_CIRCUIT, _cmd_bind_circuit)
	register_command(SWCommandIds.ENTITY_BIND_CIRCUIT_MULTI, _cmd_bind_circuit_multi)
	register_command(SWCommandIds.ENTITY_FAST_FORWARD_IO, _cmd_fast_forward_io)

	register_command(SWCommandIds.ENTITY_SAVE_STATE, _cmd_save_state)
	register_command(SWCommandIds.ENTITY_LOAD_STATE, _cmd_load_state)
	register_command(SWCommandIds.ENTITY_REFRESH_RENDER, _cmd_refresh_render)
	register_command(SWCommandIds.ENTITY_GET_AT, _cmd_get_at)

	# ⚠ ENTITY_STEP_BEAT 故意**不**在这里注册：
	#   单拍推进必须与节拍器的相位/降频状态保持一致，属于节拍器的职责，
	#   由 SWRobotTickModule 提供（见 sw_robot_tick_module.gd 的 ROBOT_STEP_ONCE）。
	#   若这里也注册一份，两个模块会抢同一个 ID，分发器的"一个 ID 一个处理器"
	#   约束就会被打破（后注册的静默覆盖前一个）。


# =============================================================================
# region 命令处理器
#   统一签名：func(ctx: Dictionary, command: SWCommand) -> bool
#   ctx 里可用键：event_bus / dispatcher / args
#   返回 false = 这次没做成（分发器记为 FAILED，命令仍留在日志里）。
# =============================================================================

## ENTITY_PLACE：把一批模板落成实体。args: {builds, positions, replace}
func _cmd_place(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var builds: Array = PAYLOAD.get_array(args, ARG_BUILDS)
	var positions: Array = PAYLOAD.get_array(args, ARG_POSITIONS)
	var replace: bool = PAYLOAD.get_bool(args, ARG_REPLACE, false)
	if positions.is_empty():
		return false
	layer_system.call("on_hold_idle_builds", builds, positions, replace)
	_publish_entity_count()
	return true


## ENTITY_REMOVE_AT：擦掉若干格上的实体。args: {positions}
func _cmd_remove_at(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var positions: Array = PAYLOAD.get_array(args, ARG_POSITIONS)
	if positions.is_empty():
		return false
	layer_system.call("on_hold_remove_builds", positions)
	_publish_entity_count()
	return true


## ENTITY_CLEAR_ALL：清空全部实体。
## 这是破坏性操作，所以**不提供撤销**（命令的 can_undo 默认为 false）。
func _cmd_clear_all(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("clear_entities")
	_publish_entity_count()
	return true


## ENTITY_SELECT_AT：按网格坐标点选。args: {grid_pos: Vector2i}
## 该格没有实体时返回 false（"点空了"不是成功）。
func _cmd_select_at(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var pos: Vector2i = PAYLOAD.get_vec2i(args, ARG_GRID_POS, Vector2i.ZERO)
	return bool(layer_system.call("select_at", pos))


## ENTITY_SET_SELECTED：把指定实体设为选中（additive 由调用方用框选命令表达）。
## args: {entity}
func _cmd_set_selected(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var e: Variant = PAYLOAD.get_object(args, ARG_ENTITY)
	if e == null:
		return false
	return bool(layer_system.call("set_selected", e))


## ENTITY_CLEAR_SELECTION：清空选中。
func _cmd_clear_selection(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	return bool(layer_system.call("clear_selection"))


## ENTITY_SELECT_RECT：框选。args: {rect: Rect2, subtract: bool}
## 返回"是否选中了至少一个"；框到空区域返回 false。
func _cmd_select_rect(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var rect: Rect2 = PAYLOAD.get_rect2(args, ARG_RECT, Rect2())
	var subtract: bool = PAYLOAD.get_bool(args, ARG_SUBTRACT, false)
	var n: int = int(layer_system.call("select_rect", rect, subtract))
	return n > 0


## ENTITY_SET_BOX_SELECT_GATE：框选闸门。args: {enabled}
##
## 为什么要这个命令：手持层拿着工具时那一笔是拿去放置的，不该变成框选。
## 机器人场景原来直接把 hold_system 塞进实体层（反向依赖），现在改由装配侧在
## 手持层状态变化时下发一条命令，实体层只认"闸门开/关"，不认识手持层。
func _cmd_set_box_select_gate(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var on: bool = PAYLOAD.get_bool(args, ARG_ENABLED, true)
	if not layer_system.has_method("set_box_select_gate"):
		return false
	# 闸门开放 = "允许框选" = 恒真 Callable；关闭 = 用一个恒假 Callable 顶替。
	var gate := Callable(self, "_always_allow") if on else Callable(self, "_always_deny")
	layer_system.call("set_box_select_gate", gate)
	return true


## ENTITY_COPY_SELECTION / CUT / DELETE / PASTE：选区剪贴板。
## 空选区时系统方法本身返回 false，正好与"没做成"语义一致。
func _cmd_copy_selection(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	return bool(layer_system.call("copy_selection"))


func _cmd_cut_selection(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var ok := bool(layer_system.call("cut_selection"))
	if ok:
		_publish_entity_count()
	return ok


func _cmd_delete_selection(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var ok := bool(layer_system.call("delete_selection"))
	if ok:
		_publish_entity_count()
	return ok


func _cmd_paste_clipboard(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var ok := bool(layer_system.call("paste_clipboard"))
	if ok:
		_publish_entity_count()
	return ok


## ENTITY_BIND_CIRCUIT：给单个实体绑定电路。args: {entity, circuit_file}
func _cmd_bind_circuit(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var e: Variant = PAYLOAD.get_object(args, ARG_ENTITY)
	var file_name: String = PAYLOAD.get_string(args, ARG_CIRCUIT_FILE, "")
	if e == null or file_name == "":
		return false
	return bool(layer_system.call("bind_circuit", e, file_name))


## ENTITY_BIND_CIRCUIT_MULTI：批量绑定。args: {entities, circuit_file}
## 绑上一台就算成功（部分成功也是成功，逐台的失败由系统自己打日志）。
func _cmd_bind_circuit_multi(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var entities: Array = PAYLOAD.get_array(args, ARG_ENTITIES)
	var file_name: String = PAYLOAD.get_string(args, ARG_CIRCUIT_FILE, "")
	if entities.is_empty() or file_name == "":
		return false
	var bound := 0
	for e: Variant in entities:
		if e == null:
			continue
		if bool(layer_system.call("bind_circuit", e, file_name)):
			bound += 1
	return bound > 0


## ENTITY_FAST_FORWARD_IO：把 IO 仿真快进到稳态。args: {count: int（可选，默认 1）}
func _cmd_fast_forward_io(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var n: int = PAYLOAD.get_int(args, ARG_COUNT, 1)
	return bool(layer_system.call("try_fast_forward_io", n))


## ENTITY_SAVE_STATE：存档。args: {path（可选）}
func _cmd_save_state(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var path: String = PAYLOAD.get_string(args, ARG_PATH, "")
	if path == "":
		return bool(layer_system.call("save_state"))
	return bool(layer_system.call("save_state", path))


## ENTITY_LOAD_STATE：读档。args: {path（可选）}
## 返回载入的实体数 > 0 才算成功（空存档也算成功过一次，所以用 >= 0 但要系统存在）。
func _cmd_load_state(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var path: String = PAYLOAD.get_string(args, ARG_PATH, "")
	var n := 0
	if path == "":
		n = int(layer_system.call("load_state"))
	else:
		n = int(layer_system.call("load_state", path))
	_publish_entity_count()
	return n > 0


## ENTITY_REFRESH_RENDER：整屏重刷（缩放/换渲染后端后调用）。
func _cmd_refresh_render(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("refresh_all_render")
	return true


## ENTITY_GET_AT：只读查询，便于脚本化流程"先问再动"。args: {grid_pos}
## 作为命令而不是普通方法：入队后天然与其它操作串行，不会读到"半完成状态"。
func _cmd_get_at(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	if not layer_system.has_method("get_entity_at"):
		return false
	var args: Dictionary = PAYLOAD.get_dictionary(ctx, &"args")
	var pos: Vector2i = PAYLOAD.get_vec2i(args, ARG_GRID_POS, Vector2i.ZERO)
	var e: Variant = layer_system.call("get_entity_at", pos)
	# 查不到实体也算"命令执行成功"（查询本身没失败），结果通过事件回报。
	publish_event(SWEventNames.ENTITY_QUERIED, {ARG_GRID_POS: pos, ARG_ENTITY: e})
	return e != null


# endregion


# =============================================================================
# region 事件订阅（上游请求 → 系统方法）
#   请求与完成用两组不同的事件名，本模块只订阅"请求"，只发"完成"，
#   所以结构上不可能出现自己发自己收的循环。
# =============================================================================

func _install_bridges() -> void:
	if layer_system == null:
		return
	if _subs.is_empty():
		_subs.append({ "topic": SWEventNames.ENTITY_PLACE_REQUESTED,
			"handle": listen(SWEventNames.ENTITY_PLACE_REQUESTED, _on_place_requested) })
		_subs.append({ "topic": SWEventNames.ENTITY_REMOVE_REQUESTED,
			"handle": listen(SWEventNames.ENTITY_REMOVE_REQUESTED, _on_remove_requested) })
		_subs.append({ "topic": SWEventNames.ENTITY_HOLD_CLEARED,
			"handle": listen(SWEventNames.ENTITY_HOLD_CLEARED, _on_hold_cleared) })
		# 绑定电路的两条请求：场景根 / HUD 面板发出，本模块执行
		_subs.append({ "topic": SWEventNames.ENTITY_CIRCUIT_BIND_REQUESTED,
			"handle": listen(SWEventNames.ENTITY_CIRCUIT_BIND_REQUESTED, _on_bind_requested) })
		_subs.append({ "topic": SWEventNames.ENTITY_CIRCUIT_BIND_MULTI_REQUESTED,
			"handle": listen(SWEventNames.ENTITY_CIRCUIT_BIND_MULTI_REQUESTED, _on_bind_multi_requested) })
	# 系统信号 → 事件（选中变化等"完成通知"）
	if _sys_bridges.is_empty() and not _layer_bridges_module():
		for signal_name: StringName in ENTITY_FORWARDS.LIST:
			# ⚠ 必须用 SWSignalBridge 生成与信号参数个数一致的适配器：
			#   Callable.bind() 的参数永远追加在实参之后，直接 bind 键名会让键落到
			#   错误位置（1 参信号时键会顶掉真正的实参），而且不会报错——静默失效。
			var cb := SIGNAL_BRIDGE.make(layer_system, signal_name, Callable(self, "_publish_signal"))
			if not cb.is_valid():
				continue
			layer_system.connect(signal_name, cb)
			_sys_bridges.append({ "signal": signal_name, "callable": cb })


func _remove_bridges() -> void:
	for row: Dictionary in _subs:
		var handle: int = row["handle"]
		if handle >= 0 and event_bus() != null:
			event_bus().unsub(handle)
	_subs.clear()
	if layer_system != null:
		for row: Dictionary in _sys_bridges:
			var cb: Callable = row["callable"]
			if layer_system.is_connected(row["signal"], cb):
				layer_system.disconnect(row["signal"], cb)
	_sys_bridges.clear()


## 系统是否由装配层托管（托管时由图层负责转发，本模块不能再连一遍，否则重复投递）。
## 标记在**图层节点**上，不在系统上：系统是纯逻辑对象，不该知道谁装配了它。
func _layer_bridges_module() -> bool:
	if layer_system == null:
		return false
	var view_node: Variant = layer_system.get("view")
	if view_node == null or not (view_node is Node):
		return false
	var flag: Variant = (view_node as Node).get("managed_by_layer_manager")
	return flag is bool and flag == true


## ENTITY_PLACE_REQUESTED：手持层落子 → 实体层放置。
func _on_place_requested(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var builds: Array = PAYLOAD.get_array(payload, ARG_BUILDS)
	#【这里**不要**加"是不是自己发的"守卫】
	#  曾经有一版写 `if payload.get("source") == SWModuleIds.HOLD_LAYER: return`，
	#  本意是防自环。实际上不存在自环：本模块只在 _on_system_signal（被直连那条
	#  旧路径）里直调系统，而托管模式下图层负责转发、模块不直连；即便非托管模式，
	#  模块也是"收到系统信号→发事件"，不会再把事件转回系统。
	#  那行守卫反而因为本文件根本没 preload sw_module_ids.gd 而求值异常，
	#  把**所有**落子请求都吞掉（机器人放不出来，且不报错）。已删除，勿再加回。
	var positions: Array = PAYLOAD.get_array(payload, ARG_POSITIONS)
	var replace: bool = PAYLOAD.get_bool(payload, ARG_REPLACE, false)
	if positions.is_empty():
		return
	layer_system.call("on_hold_idle_builds", builds, positions, replace)
	_publish_entity_count()


## ENTITY_REMOVE_REQUESTED：手持层擦除 → 删实体。
func _on_remove_requested(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var positions: Array = PAYLOAD.get_array(payload, ARG_POSITIONS)
	if positions.is_empty():
		return
	layer_system.call("on_hold_remove_builds", positions)
	_publish_entity_count()


## ENTITY_HOLD_CLEARED：手持清空 → 丢掉粘贴携带的电路绑定残值。
func _on_hold_cleared(_payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	if layer_system.has_method("_on_hold_cleared"):
		layer_system.call("_on_hold_cleared")


## ENTITY_CIRCUIT_BIND_REQUESTED：{entity, circuit_file}
func _on_bind_requested(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var e: Variant = PAYLOAD.get_object(payload, ARG_ENTITY)
	var file_name: String = PAYLOAD.get_string(payload, ARG_CIRCUIT_FILE, "")
	if e == null or file_name == "":
		return
	layer_system.call("bind_circuit", e, file_name)


## ENTITY_CIRCUIT_BIND_MULTI_REQUESTED：{entities, circuit_file}
func _on_bind_multi_requested(payload: Dictionary) -> void:
	if not is_active() or layer_system == null:
		return
	var entities: Array = PAYLOAD.get_array(payload, ARG_ENTITIES)
	var file_name: String = PAYLOAD.get_string(payload, ARG_CIRCUIT_FILE, "")
	if entities.is_empty() or file_name == "":
		return
	for e: Variant in entities:
		if e != null:
			layer_system.call("bind_circuit", e, file_name)


# endregion


# =============================================================================
# region 系统信号 → 事件（唯一的翻译实现）
#   托管模式（图层转发）与非托管模式（模块自己连）共用 _publish_signal，
#   两种装配方式下事件载荷必然一致。
# =============================================================================

func _publish_signal(key: StringName, a = null, _b = null, _c = null) -> void:
	# 模块停止/禁用期一律不发声。
	if not is_active():
		return
	match key:
		&"entity_selected":
			publish_event(SWEventNames.ENTITY_SELECTED, {ARG_ENTITY: a})
		&"selection_cleared":
			publish_event(SWEventNames.ENTITY_SELECTION_CLEARED, {})
		&"selection_multi_changed":
			publish_event(SWEventNames.ENTITY_SELECTION_MULTI_CHANGED, {ARG_ENTITIES: a})
		&"entities_changed":
			# 系统只在增删后发这个信号；数量作为载荷一并带上，订阅方不必再回查。
			publish_event(SWEventNames.ENTITY_LIST_CHANGED, {"count": get_entity_count()})
		_:
			push_warning("[SWEntityModule] 未知的桥接键: %s" % key)


## 增删类操作统一在结尾报一次数量，订阅方（HUD/统计面板）无需各自回查。
func _publish_entity_count() -> void:
	publish_event(SWEventNames.ENTITY_LIST_CHANGED, {"count": get_entity_count()})


# endregion


# =============================================================================
# region 内部工具
# =============================================================================

## 执行命令前的统一闸门：模块必须运行中且启用，且系统已注入。
func _require_system() -> bool:
	if not is_active():
		return false
	if layer_system == null:
		push_warning("[SWEntityModule] 实体层系统未注入，命令被拒绝")
		return false
	return true


## 恒真 / 恒假闸门：供 ENTITY_SET_BOX_SELECT_GATE 使用。
## 用 Callable 而不是传 bool，是为了兼容系统中已有的 `Callable.is_valid()/call()` 判定。
func _always_allow() -> bool:
	return true


func _always_deny() -> bool:
	return false

# endregion
