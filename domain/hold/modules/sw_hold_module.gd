# ==============================================================================
# 文件：domain/hold/modules/sw_hold_module.gd
# 用途：**手持层模块**。把 SWHoldLayerSystem（手持预览 / 放置擦除输入 / 电线拖拽
#       规划 / 框选）包进统一的 SWModule 生命周期，并把它的对外通信全部改走
#       「命令系统 + 事件总线」。
#
# 依赖（均为"注入"，不直接 new / 不直接引用对方实现）：
#   - core/lifecycle/sw_module.gd             模块基类（生命周期 / 状态机 / 自动回收）
#   - core/command/sw_command_ids.gd       本模块注册的命令 ID
#   - core/event_bus/sw_event_names.gd         本模块发布与订阅的事件名
#   - core/event_bus/sw_payload.gd             payload/args 取值助手
#   - domain/build/define/sw_build_tool_catalog.gd  工具 ID <-> .tres 资源翻译
#   - 注入：view/hold/sw_hold_layer_system.gd（被包装的业务对象，本模块**不**import它）
#
# 设计要点（改代码前务必先读）：
#   1. **包装而不是重写**：SWHoldLayerSystem 有 600+ 行放置/拖拽/框选逻辑，且被
#      回归用例直接断言（test_robot_clipboard.gd 读 `sys.hold_system._hold_builds` 等）。
#      本模块只在它外面加"生命周期 + 命令 + 事件"三件事，内部算法一行不动，
#      从而保证重构不会改变玩法行为。
#   2. **单向通信**：本模块不 import 任何业务模块，只做两件事——
#        发出事件（HOLD_* / BUILD_*）与订阅命令（HOLD_*）。
#      建筑层、实体层想接手持层，靠订阅事件；想指挥手持层，靠下发命令。
#      这样"手持层 <-> 建筑层"从直接信号连线变成两条单向通道，任一侧停摆另一侧照常运行。
#   3. **独立启停**：stop() 后系统的事件信号不再外发、命令处理器全部注销、
#      手持预览被清空；其余模块只看到"不再有手持事件"，不会崩溃。
#      start() 时按需补挂信号转发（幂等），不会重复连接。
#   4. **不持有场景树任何节点**：视图（SWHoldLayer）仍由旧装配层（SWLayerManager）
#      attach；本模块只持有系统对象本身。所以纯逻辑测试可以 new 一个系统 + new 本模块
#      直接验证命令与事件，不需要实例化场景。
# ==============================================================================
class_name SWHoldModule
extends SWModule

## 工具目录：把 StringName 工具 ID 翻译成 SWBuildDefine（.tres 资源）。
const TOOL_CATALOG := preload("res://domain/build/define/sw_build_tool_catalog.gd")
## 信号适配器：把"Godot 系统信号"接到本模块的 _publish_signal（见该文件头的坑位说明）。
const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")
## 放置批/擦除批在 payload 里的键名（与建筑层订阅方约定的契约）。
const ARG_BUILDS: StringName = &"builds"
const ARG_POSITIONS: StringName = &"positions"
const ARG_REPLACE: StringName = &"replace"
const ARG_BUILD: StringName = &"build"

# ---------------------------------------------------------------- 注入依赖
## 被包装的手持层系统（SWHoldLayerSystem 实例）。**刻意不标注类型**：
## 标注成 SWHoldLayerSystem 会形成 view/hold -> view/hold/modules 的反向编译依赖，
## 破坏"模块只依赖基类与契约"的分层；这里只用鸭子类型调用系统已有的公开方法。
var layer_system = null

# ---------------------------------------------------------------- 信号转发登记
## 已登记过转发的事件桥（Array[Dictionary]，每项 {signal_name, callable}）。
## stop() 时按这张表精确断开，避免"停一次漏拆一处"。
var _bridges: Array = []
## 是否已安装桥接（幂等标志：重复 start() 不重复 connect）
var _bridged: bool = false


# ==============================================================================
# region 生命周期钩子（由 SWModule 的状态机调用，外部不要直接调）
# ==============================================================================
## 模块唯一 ID。
func module_id() -> StringName:
	return SWModuleIds.HOLD_LAYER


## 人类可读名（日志用）。
func module_name() -> String:
	return "手持层"


## 启动：先把系统信号接到事件总线，再注册命令处理器。
##
## 顺序理由：先桥接信号再注册命令，保证"命令引发的手持变化"立刻能被订阅方看到；
## 反过来则会出现"命令执行完了但没有事件"的空窗。
func _on_start() -> bool:
	_install_bridges()
	_register_commands()
	if layer_system == null:
		# 没有系统不是致命错误：纯逻辑环境里可以先 start 再注入（见 attach_system）。
		# 但要对调用方可见地告警，避免"模块起来了却什么也不干"难以排查。
		push_warning("[SWHoldModule] 未注入手持层系统，模块空转（命令会被拒绝执行）")
	return true


## 停止：断开信号桥、清空手持预览。
##
## 命令处理器与事件订阅由基类 _rollback() 统一注销，这里不必（也不该）重复处理。
func _on_stop() -> void:
	_remove_bridges()
	# 停模块时把手持清空：否则界面上会留着一块"冻结"的预览，
	# 而没有任何模块还能响应它（点击不再落子），玩家会以为卡死了。
	if layer_system != null and layer_system.has_method("clear_hold_for_prepare"):
		layer_system.call("clear_hold_for_prepare")


## 临时禁用/启用：禁用时先收掉手持，避免"看得见却点不动"。
func _on_enable_changed(value: bool) -> void:
	if value:
		_install_bridges()
	elif layer_system != null and layer_system.has_method("clear_hold_for_prepare"):
		layer_system.call("clear_hold_for_prepare")
# endregion


# ==============================================================================
# region 公开接口（外部只能通过这里使用手持层模块）
# ==============================================================================
## 注入被包装的系统。可在 start 之前或之后调用（之后调用会立刻补装桥接）。
## @param system SWHoldLayerSystem 实例（鸭子类型，见字段注释）
## @return 注入后模块是否已就绪（运行中且系统可用）
func attach_system(system) -> bool:
	if system == layer_system:
		return is_active()
	# 换系统：先把旧系统的桥拆干净，否则旧系统的事件会继续往总线里灌
	_remove_bridges()
	layer_system = system
	if state == SWModuleState.RUNNING and enabled:
		_install_bridges()
	return is_active()


## 当前被包装的系统（外部拿它做只读查询/测试；**写操作请走命令**）。
func get_layer_system():
	return layer_system


## 手持是否为空（机器人场景把它当框选闸门）。系统缺失时按"空"处理，与历史行为一致。
func is_hold_empty() -> bool:
	if layer_system == null or not is_active():
		return true
	return bool(layer_system.call("is_hold_empty"))


## 是否有放置拖拽正在进行（建筑层据此推迟电路求值）。模块停用时一律 false。
func is_place_drag_active() -> bool:
	if layer_system == null or not is_active():
		return false
	return bool(layer_system.call("is_place_drag_active"))


## 当前手持内容的只读快照（供 HUD / 调试面板查询）。
func get_hold_builds() -> Array:
	if layer_system == null:
		return []
	return layer_system.get("_hold_builds").duplicate()


## 设置框选归属开关（true = 本层自己框选建筑；false = 交给实体层框选机器人）。
func set_rect_select_enabled(value: bool) -> void:
	if layer_system != null:
		layer_system.set("rect_select_enabled", value)
# endregion


# ==============================================================================
# region 命令处理器（签名：func(ctx: Dictionary, command: SWCommand) -> bool）
#   ctx 含 event_bus / dispatcher / args；返回 true = 执行成功。
#   所有处理器统一先查 is_active()：模块被禁用或停止时命令直接失败，
#   分发器会把它记为 REJECTED，不会静默变成"假成功"。
# ==============================================================================
func _register_commands() -> void:
	register_command(SWCommandIds.HOLD_SET_TOOL, _cmd_set_tool)
	register_command(SWCommandIds.HOLD_ROTATE, _cmd_rotate)
	register_command(SWCommandIds.HOLD_CLEAR, _cmd_clear)
	register_command(SWCommandIds.HOLD_SET_TUNNEL_MODE, _cmd_set_tunnel_mode)
	register_command(SWCommandIds.HOLD_SET_RECT_SELECT, _cmd_set_rect_select)
	register_command(SWCommandIds.HOLD_SET_BUILDS, _cmd_set_builds)
	register_command(SWCommandIds.HOLD_INSTALL_PREPARED, _cmd_install_prepared)
	register_command(SWCommandIds.HOLD_COMMIT, _cmd_commit)


## HOLD_SET_TOOL：换手持工具。
## args: {tool: StringName 工具 ID（SWBuildToolIds），或 build_define: SWBuildDefine}
## args 为空 = 空手（等价 HOLD_CLEAR）。
func _cmd_set_tool(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var define: Variant = args.get(&"build_define", null)
	if define == null:
		var tool_id: StringName = SWPayload.get_string_name(args, &"tool", &"")
		if tool_id != &"":
			define = TOOL_CATALOG.resolve_tool(tool_id)
	layer_system.call("set_hold_tool", define)
	return true


## HOLD_ROTATE：旋转手持内容。
## args: {clockwise: bool = true, times: int（默认 1）}
func _cmd_rotate(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var times: int = SWPayload.get_int(args, &"times", 1)
	if not SWPayload.get_bool(args, &"clockwise", true):
		# 逆时针 = 顺时针转 3 次（一次 90°）。这里用"多转几圈"而不是引入负数反向索引，
		# 是为了让系统内部的旋转算法保持单一方向，不会因为反向而漏刷区块缓存。
		times *= 3
	layer_system.call("rotate_hold", times)
	return true


## HOLD_CLEAR：清空手持（并恢复预览可见性）。
func _cmd_clear(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	layer_system.call("set_hold_tool", null)
	return true


## HOLD_SET_TUNNEL_MODE：隧道旋转模式（放置后自动再转两次）。
## args: {enabled: bool}
func _cmd_set_tunnel_mode(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var value: bool = SWPayload.get_bool(ctx.get("args", {}), &"enabled", false)
	layer_system.call("set_tunnel_mode", value)
	emit_event(SWEventNames.HOLD_TOOL_CHANGED, {
		"tunnel_mode": value,
		"module_id": module_id(),
	})
	return true


## HOLD_SET_RECT_SELECT：框选归属开关。
## args: {enabled: bool}
func _cmd_set_rect_select(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	set_rect_select_enabled(SWPayload.get_bool(ctx.get("args", {}), &"enabled", true))
	return true


## HOLD_SET_BUILDS：直接以一组已存在的建筑当手持内容（复制/剪切后还原用）。
## args: {builds: Array[SWBuildItemDefine], center: Vector2i}
func _cmd_set_builds(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var builds: Array = SWPayload.get_array(args, ARG_BUILDS)
	var center: Vector2i = SWPayload.get_vec2i(args, &"center", Vector2i.ZERO)
	layer_system.call("set_hold_builds", builds, center)
	return true


## HOLD_INSTALL_PREPARED：挂接"已经分帧建好"的手持数据（大范围复制/剪切准备协程用）。
## 【不可撤销】：一旦挂上，外部拿不到原来的 draw_data 引用，无法回滚到旧手持，
## 所以 can_undo 由命令对象自己回报 false（见 SWHoldInstallPreparedCommand）。
## args: {draw_data: SWDrawData, shadow_data: SWDrawData, make_visible: bool = false}
func _cmd_install_prepared(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = ctx.get("args", {})
	var draw_data: Variant = args.get(&"draw_data", null)
	var shadow_data: Variant = args.get(&"shadow_data", null)
	var make_visible: bool = SWPayload.get_bool(args, &"make_visible", false)
	layer_system.call("install_prepared_hold", draw_data, shadow_data, make_visible)
	return true


## HOLD_COMMIT：把当前手持内容提交为一次放置（等价于在鼠标处按左键）。
##
## 为什么需要它：外部（例如快捷栏双击、脚本化教学）想"放一个"时，
## 不该伪造 InputEvent 去骗输入管线——那会把触摸/鼠标状态一起搞乱。
## args: {cell: Vector2i（可选，默认用手持当前对齐的鼠标格）}
func _cmd_commit(ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	var builds: Array = get_hold_builds()
	if builds.is_empty():
		return false
	var args: Dictionary = ctx.get("args", {})
	var cell: Vector2i = SWPayload.get_vec2i(args, &"cell", Vector2i.ZERO)
	var positions: Array = [cell]
	layer_system.emit_signal("hold_idle_builds", builds, positions, false)
	return true
# endregion


# ==============================================================================
# region 信号 -> 事件桥（模块内私有）
#   SWHoldLayerSystem 仍是 Godot 信号驱动（它的输入管线在 SWLayer._unhandled_input 里），
#   这里把它对外的 10 个业务信号翻译成总线事件。翻译层集中在 _BRIDGE_SIGNALS 里，
#   加一个新信号只需要往表里加一行，不需要在系统里散布 emit_event。
#
#   ⚠ 转发方向由图层决定，不在这里：
#     - 装配层托管（SWHoldLayer.managed_by_layer_manager == true，即正式场景）
#       → 图层在 _ready 里把自己系统的信号转成"发射本模块事件"
#         (SWHoldLayer._install_module_hooks -> module.publish_event)；
#       本模块**不再**直接连系统信号，否则同一事件会走两条路径投递两遍。
#     - 未托管（测试里手工 new 的系统，或图层被单独拖进场景）
#       → 没有图层帮忙转发，由本模块自己连系统信号（_install_bridges）。
#   两条路径的判定用 _layer_bridges_module()，集中一处，改协议只改这里。
# ==============================================================================
## 是否由图层负责桥接（见上方说明）。
##
## 注意 get() 返回 Variant，直接写 bool(...) 在对象上没有对应构造函数会报
## "Nonexistent 'bool' constructor"——必须先落到 Variant 局部变量再判类型。
func _layer_bridges_module() -> bool:
	if layer_system == null:
		return false
	# 标记在**图层**（SWLayer 子类）上，不在系统上：系统是纯逻辑对象，不该知道谁装配了它。
	var view_node: Variant = layer_system.get("view")
	if view_node == null or not (view_node is Node):
		return false
	var flag: Variant = (view_node as Node).get("managed_by_layer_manager")
	return flag is bool and flag == true


func _install_bridges() -> void:
	if _bridged or layer_system == null:
		return
	if _layer_bridges_module():
		# 图层托管：转发由图层完成，模块只管订阅（不能重复投递）
		return
	# ⚠ 先置 _bridged 再连：connect 失败也**不要**回滚这个标志，
	# 否则每次调用都会重连一遍已经连上的信号（重复投递），且排查时看不出问题。
	# 真连不上的信号由 SWSignalBridge.make 返回空 Callable 自然跳过。
	_bridged = true
	for signal_name: StringName in _BRIDGE_SIGNALS:
		if not layer_system.has_signal(signal_name):
			continue
		# ⚠ 必须用 SWSignalBridge 生成"参数个数与信号一致"的适配器，
		# 不能直接 .bind(signal_name)：bind 的参数永远追加在最后，键会落到错误位置。
		var cb := SIGNAL_BRIDGE.make(layer_system, signal_name, Callable(self, "_publish_signal"))
		if not cb.is_valid():
			continue
		layer_system.connect(signal_name, cb)
		_bridges.append({ "signal": signal_name, "callable": cb })


## 惰性补桥：系统可能在模块 start() 之后才被注入（装配层建模块的时序就是如此）。
## _on_system_signal 之外的任何入口都不该调用它；调用方应在本模块"每帧会被调到"的
## 地方调一次（本模块没有帧钩子，所以由 attach_system / _on_start / 命令入口兜底）。
func ensure_bridges() -> void:
	if is_active() and not _layer_bridges_module() and _bridges.is_empty():
		_install_bridges()


func _remove_bridges() -> void:
	if layer_system != null:
		for row: Dictionary in _bridges:
			var cb: Callable = row["callable"]
			if layer_system.is_connected(row["signal"], cb):
				layer_system.disconnect(row["signal"], cb)
	_bridges.clear()
	_bridged = false


## 需要翻译成总线事件的系统信号清单（Godot 信号名）。
## 与图层侧的转发表（SWHoldLayer._MODULE_SIGNAL_FORWARD）必须保持一致，
## 两处都读这份清单的语义：这里决定"连哪些信号"，那边决定"转发哪些信号"。
const _BRIDGE_SIGNALS: Array[StringName] = [
	&"hold_idle_builds",
	&"hold_remove_builds",
	&"select_builds_by_rect",
	&"deselect_builds_by_rect",
	&"drag_started",
	&"drag_ended",
	&"place_drag_ended",
	&"erase_drag_ended",
	&"hover_build_changed",
	&"hold_cleared",
	&"hold_state_changed",
]


## 统一回调：把 Godot 信号的散参数翻译成总线事件。
##
## 注意：本函数**不再**从 bind 拿键（那样键会落到错误的参数位置，见 _bind_signal）。
## 现在只剩一个用途——调试期的统一入口，键为空时直接忽略。
func _on_system_signal(_a = null, _b = null, _c = null, _key: StringName = &"") -> void:
	push_warning("[SWHoldModule] _on_system_signal 被直连调用：请改用 _bind_signal() 生成转发器")


## 信号参数 -> 总线事件（唯一的一处翻译逻辑，图层与模块两条路径共用）。
##
## @param key 系统信号名（见 _BRIDGE_SIGNALS）
## @param a/b/c 该信号的散参数（按 Godot 信号声明顺序）
func _publish_signal(key: StringName, a = null, b = null, c = null) -> void:
	if not is_active():
		return
	match key:
		&"hold_idle_builds":
			publish_event(SWEventNames.BUILD_PLACE, {
				ARG_BUILDS: a,
				ARG_POSITIONS: b,
				ARG_REPLACE: c,
			})
			#同一笔落子，两个消费方各收到一条同名含义的请求：
			#  电路场景 -> BUILD_PLACE（建筑层建元件）
			#  机器人场景 -> ENTITY_PLACE_REQUESTED（实体层放机器人/箱子/MCU）
			#为什么不是一条事件两个订阅者：两者"落的是什么"语义不同（建筑 vs 实体），
			#事件名要能被订阅者独立解释；合在一起就得让建筑层认识实体层。
			publish_event(SWEventNames.ENTITY_PLACE_REQUESTED, {
				ARG_BUILDS: a,
				ARG_POSITIONS: b,
				ARG_REPLACE: c,
			})
		&"hold_remove_builds":
			publish_event(SWEventNames.BUILD_REMOVE, {
				ARG_POSITIONS: a,
			})
			publish_event(SWEventNames.ENTITY_REMOVE_REQUESTED, {
				ARG_POSITIONS: a,
			})
		&"select_builds_by_rect":
			publish_event(SWEventNames.BUILD_SELECT_RECT, { "rect": a })
		&"deselect_builds_by_rect":
			publish_event(SWEventNames.BUILD_DESELECT_RECT, { "rect": a })
		&"drag_started":
			publish_event(SWEventNames.HOLD_DRAG_STARTED, { "kind": &"place" })
		&"drag_ended":
			emit_event(SWEventNames.HOLD_DRAG_ENDED, { "kind": &"place" })
		&"place_drag_ended":
			publish_event(SWEventNames.HOLD_PLACE_ENDED, {})
		&"erase_drag_ended":
			publish_event(SWEventNames.HOLD_ERASE_ENDED, {})
		&"hover_build_changed":
			publish_event(SWEventNames.HOLD_HOVER_CHANGED, { ARG_BUILD: a })
		&"hold_cleared":
			publish_event(SWEventNames.HOLD_CLEARED, {})
			#实体层靠这条清掉"手持里携带的绑定电路残值"
			publish_event(SWEventNames.ENTITY_HOLD_CLEARED, {})
		&"hold_state_changed":
			#手持**内容**变了（含从空变非空）。用 HOLD_TOOL_CHANGED 承载：
			#语义上是"当前手持的工具/内容变了，外部该重新读 is_hold_empty()"。
			publish_event(SWEventNames.HOLD_TOOL_CHANGED, {
				"empty": layer_system.call("is_hold_empty") if layer_system != null else true,
			})
		_:
			# 未来的信号名写错时留一条可见线索，而不是静默吞掉
			push_warning("[SWHoldModule] 未知的桥接键: %s" % String(key))
# endregion


# ==============================================================================
# region 内部工具
# ==============================================================================
## 命令处理器的统一前置检查：模块必须运行中、未被禁用、且已注入系统。
## @return true = 可以继续执行
func _require_system() -> bool:
	if not is_active():
		return false
	if layer_system == null:
		push_warning("[SWHoldModule] 未注入手持层系统，命令被拒绝")
		return false
	return true
# endregion
