class_name SWHudModule extends SWModule
# =============================================================================
# 文件：domain/hud/modules/sw_hud_module.gd
# 用途：HUD 层的引擎模块。把 SWHudLayerSystem 里"玩家意图"的那几个信号翻成事件，
#       把"HUD 显示刷新"那几件事包成命令，让 HUD 与建筑层 / 电路 / 存档彻底解耦。
#
# 依赖（单向，全部向下）：
#   core/lifecycle/sw_module.gd          模块基类（状态机 + 命令注册 + 事件订阅记账）
#   core/lifecycle/sw_module_ids.gd      模块 ID 枚举
#   core/command/sw_command_ids.gd    命令 ID 枚举
#   core/event_bus/sw_event_names.gd      事件名枚举
#   core/event_bus/sw_payload.gd          载荷取值助手
#   core/event_bus/sw_hud_signal_forward.gd  需要转发的 HUD 信号白名单
#   domain/build/define/sw_build_tool_catalog.gd  工具资源反查 ID
#
# 被谁依赖：只有 core/manager/sw_layer_manager.gd（装配层）会 new 它，
#           普通业务代码不应该 import 本文件。
#
# 设计要点（为什么这样做）：
#   1) 包装而不是重写：SWHudLayerSystem 里已经有经过测试的显示逻辑（面板开关、
#      表达式渲染、IO 名单增删），模块只负责"换一个说话方式"，不动显示实现。
#   2) 单向通信：HUD 只发"用户想干什么"（事件），只收"把某样东西显示出来"（命令）。
#      HUD 不认识建筑层、不认识电路、不认识存档，它只写别人的事件名/命令 ID。
#   3) 独立启停：stop() 只断桥、注销命令，**不销毁任何一个面板、不清空任何 UI 状态**；
#      重新 start() 能把桥重新装回来，界面照旧可用（只是不再对外发声）。
#   4) 鸭子类型持有系统：layer_system 故意不写类型标注，模块只通过 call() 访问，
#      这样 view/hud 与 view/hud/modules 之间不会产生编译期互相 preload。
# =============================================================================

const PAYLOAD := preload("res://core/event_bus/sw_payload.gd")
const TOOL_CATALOG := preload("res://domain/build/define/sw_build_tool_catalog.gd")
const HUD_FORWARDS := preload("res://core/event_bus/sw_hud_signal_forward.gd")

## 桥接用的信号名常量。**必须**与 SWHudSignalForward.LIST 完全一致。
## 之所以在这里再抄一份而不是直接引用 LIST：connect 需要的是字面量常量，
## 而用 `HUD_FORWARDS.LIST[i]` 下标去 connect 会让"少写一个名字"这类错误在
## 编译期查不出来；两处都是一行一个名字，肉眼可对，改时两处一起改。
const SIG_TOOL_SELECTED := &"tool_selected"
const SIG_SAVE_REQUESTED := &"save_requested"
const SIG_LOAD_REQUESTED := &"load_requested"
const SIG_IO_NAME_CHANGED := &"io_name_changed"
const SIG_IO_ROTATE_REQUESTED := &"io_rotate_requested"

## 命令参数键（集中定义，避免各处手写字符串拼错）。
const ARG_TOOL := &"tool"
const ARG_BUILD_DEFINE := &"build_define"
const ARG_BUILD := &"build"
const ARG_ENABLED := &"enabled"

## 被包装的 HUD 层系统。故意不标类型，见文件头"设计要点 4"。
var layer_system = null

## 已建立的非托管桥接：[{signal: StringName, callable: Callable}]
## 只在"图层没被装配层托管"时使用；托管时由图层自己转发（见 SWHudLayer）。
var _bridges: Array = []


# -----------------------------------------------------------------------------
# 模块身份
# -----------------------------------------------------------------------------

## 模块 ID（注册表/内核/命令日志里都用它标识本模块）。
func module_id() -> StringName:
	return SWModuleIds.HUD_LAYER


## 人类可读的模块名，只用于日志与调试输出。
func module_name() -> String:
	return "HUD 层"


# -----------------------------------------------------------------------------
# 公开接口
# -----------------------------------------------------------------------------

## 注入被包装的 HUD 层系统。
## 参数 system：SWHudLayerSystem 实例（鸭子类型），允许为 null（模块空转）。
## 返回：true 表示注入成功。
## 注意：在 start() 之前或之后调用都可以 —— 若模块已在运行，会立即补装桥接。
func attach_system(system) -> bool:
	if system == null:
		return false
	layer_system = system
	# 运行中补注入：把桥建起来，否则命令能执行但玩家操作不会变成事件。
	if is_active():
		_install_bridges()
	return true


## 取回被包装的系统（给装配层做生命周期对账用，业务代码不应使用）。
func get_layer_system():
	return layer_system


# -----------------------------------------------------------------------------
# 生命周期钩子（由 SWModule 基类在对应时机调用）
# -----------------------------------------------------------------------------

## 启动：装桥 → 注册命令。
## 返回 true 表示启动继续；这里即使没有系统也返回 true（模块空转，命令会被拒绝），
## 因为"HUD 缺席"不该让整个场景启动失败。
func _on_start() -> bool:
	_install_bridges()
	_register_commands()
	if layer_system == null:
		push_warning("[SWHudModule] 未注入 HUD 系统，模块空转（命令会被拒绝执行）")
	return true


## 停止：拆桥即可。
## 命令处理器由基类 _rollback() 统一注销，这里不用重复写。
## **刻意不清理** UI 状态（面板可见性、表达式文本、IO 名单）：
## 停模块是"停止对外通信"，不是"把界面清空"，否则再次 start() 后玩家看到的是空面板。
func _on_stop() -> void:
	_remove_bridges()


## 启用/禁用开关变化。
## 禁用时拆桥，让 HUD 安静下来；启用时把桥装回去。
func _on_enable_changed(value: bool) -> void:
	if value:
		_install_bridges()
	else:
		_remove_bridges()


# -----------------------------------------------------------------------------
# 命令注册
# -----------------------------------------------------------------------------

## 注册本模块负责执行的全部命令。
## 每条命令都是 (命令ID, 处理器)——处理器返回 false 表示"这次没做成"，
## 分发器据此把命令标成 FAILED 并保留在日志里。
func _register_commands() -> void:
	register_command(SWCommandIds.HUD_SET_EXPR_ENABLED, _cmd_set_expr_enabled)
	register_command(SWCommandIds.HUD_SHOW_IO_NAME_PANEL, _cmd_show_io_name_panel)
	register_command(SWCommandIds.HUD_HIDE_IO_NAME_PANEL, _cmd_hide_io_name_panel)
	register_command(SWCommandIds.HUD_REFRESH_EXPR, _cmd_refresh_expr)


## 命令处理器签名统一为 func(ctx: Dictionary, command: SWCommand) -> bool。
## ctx 里可用键：event_bus / dispatcher / args（见 SWCommandIds 文件头）。

## 右上角表达式面板总开关。args: {enabled: bool}
func _cmd_set_expr_enabled(ctx: Dictionary, command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = SWPayload.get_dictionary(ctx, &"args")
	var value: bool = SWPayload.get_bool(args, ARG_ENABLED, true)
	# 用 call() 而不是直接调方法：系统是鸭子类型，方法缺失时应返回 false 而不是崩。
	if not layer_system.has_method("set_expr_enabled"):
		return false
	layer_system.call("set_expr_enabled", value)
	return true


## 弹出接口元件改名面板。args: {build: SWBuildItemDefine}
func _cmd_show_io_name_panel(ctx: Dictionary, command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = SWPayload.get_dictionary(ctx, &"args")
	var build: Variant = SWPayload.get_object(args, ARG_BUILD)
	# 没有元件时不弹空面板：这是"请求不成立"，按失败上报而不是静默成功。
	if build == null:
		return false
	if not layer_system.has_method("show_io_name_panel"):
		return false
	layer_system.call("show_io_name_panel", build)
	return true


## 收起改名面板。args: {}
func _cmd_hide_io_name_panel(_ctx: Dictionary, _command: SWCommand) -> bool:
	if not _require_system():
		return false
	if not layer_system.has_method("hide_io_name_panel"):
		return false
	layer_system.call("hide_io_name_panel")
	return true


## 刷新右上角悬浮表达式面板。args: {build: SWBuildItemDefine}（null = 收起）
func _cmd_refresh_expr(ctx: Dictionary, command: SWCommand) -> bool:
	if not _require_system():
		return false
	var args: Dictionary = SWPayload.get_dictionary(ctx, &"args")
	var build: Variant = SWPayload.get_object(args, ARG_BUILD)
	if not layer_system.has_method("on_hover_build_changed"):
		return false
	# 传 null 就是收起面板 —— 这是该系统本来的约定，模块照搬不做二次判断。
	layer_system.call("on_hover_build_changed", build)
	return true


# -----------------------------------------------------------------------------
# 信号 → 事件 桥接
# -----------------------------------------------------------------------------

## 桥接表：图层信号名 → 本模块的翻译实现（统一走 _publish_signal 的 key）。
const _BRIDGE_SIGNALS: Array[StringName] = [
	SIG_TOOL_SELECTED,
	SIG_SAVE_REQUESTED,
	SIG_LOAD_REQUESTED,
	SIG_IO_NAME_CHANGED,
	SIG_IO_ROTATE_REQUESTED,
]


## 装配层是否已接管转发。
## 托管时图层自己会把系统信号转成事件（SWHudLayer._forward_system_signal），
## 模块必须**不要再连一遍**，否则同一次点击会发两次事件（比如存档弹两次框）。
func _layer_bridges_module() -> bool:
	if layer_system == null:
		return false
	# 注意：不能写 bool(layer_system.get("x")) —— GDScript 里对象没有 bool 构造函数，
	# 会抛 "Nonexistent 'bool' constructor" 运行时错误并拖垮同进程后续测试。
	var flag: Variant = layer_system.get("managed_by_layer_manager")
	return flag is bool and flag == true


## 装桥。幂等：重复调用不会重复 connect。
func _install_bridges() -> void:
	if not is_active() or layer_system == null:
		return
	if _layer_bridges_module():
		# 托管模式：转发由图层做，模块只保留翻译实现供图层回调。
		return
	if not _bridges.is_empty():
		return
	for signal_name: StringName in _BRIDGE_SIGNALS:
		if not layer_system.has_signal(signal_name):
			# 系统版本比模块旧（或信号被改名）：警告后跳过，不影响其它信号。
			push_warning("[SWHudModule] HUD 系统缺少信号: %s" % signal_name)
			continue
		var cb := Callable(self, "_on_system_signal").bind(signal_name)
		layer_system.connect(signal_name, cb)
		_bridges.append({"signal": signal_name, "callable": cb})


## 拆桥。逐个 disconnect，最后清表。
func _remove_bridges() -> void:
	if layer_system == null:
		_bridges.clear()
		return
	for item: Dictionary in _bridges:
		var signal_name: StringName = item["signal"]
		var cb: Callable = item["callable"]
		# is_connected 兜底：系统可能先一步被释放或自己断开了。
		if layer_system.is_connected(signal_name, cb):
			layer_system.disconnect(signal_name, cb)
	_bridges.clear()


## 非托管模式下系统信号的接收端（托管模式下由图层调用 _publish_signal）。
func _on_system_signal(a = null, _b = null, _c = null, key: StringName = &"") -> void:
	_publish_signal(key, a, _b, _c)


## 把一次系统回调翻译成事件总线上的事件。
##
## 这是**唯一的翻译实现**：托管模式（图层转发）与非托管模式（模块自己连）共用它，
## 所以两种装配方式下事件载荷一定一致 —— 少一处实现就少一处口径漂移。
##
## 参数：
##   key —— 系统信号名（SIG_* 常量）
##   a/b/c —— 信号自带的参数，按信号不同而不同
func _publish_signal(key: StringName, a = null, _b = null, _c = null) -> void:
	# 停用/已停止期间一律不发声：模块一停，HUD 立刻"闭嘴"。
	if not is_active():
		return
	match key:
		SIG_TOOL_SELECTED:
			# a 是 SWBuildDefine（工具资源）。反查稳定 ID 后再发，
			# 让下游只认 ID、不认"中文资源名"这种会随美术改名的东西。
			var define: Variant = a
			var tool_id: StringName = SWBuildToolIds.NONE
			if define != null:
				tool_id = TOOL_CATALOG.tool_id_of(define)
			publish_event(SWEventNames.HUD_TOOL_SELECTED, {
				ARG_TOOL: tool_id,
				ARG_BUILD_DEFINE: define,
			})
		SIG_SAVE_REQUESTED:
			publish_event(SWEventNames.HUD_SAVE_REQUESTED, {})
		SIG_LOAD_REQUESTED:
			publish_event(SWEventNames.HUD_LOAD_REQUESTED, {})
		SIG_IO_NAME_CHANGED:
			# 只转发"用户意图"；真正改网表由电路模块执行 CIRCUIT_RENAME_PORT。
			publish_event(SWEventNames.HUD_IO_NAME_SUBMITTED, {ARG_BUILD: a})
		SIG_IO_ROTATE_REQUESTED:
			publish_event(SWEventNames.HUD_IO_ROTATE_REQUESTED, {ARG_BUILD: a})
		_:
			push_warning("[SWHudModule] 未知的桥接键: %s" % key)


# -----------------------------------------------------------------------------
# 内部工具
# -----------------------------------------------------------------------------

## 执行命令前的统一闸门：模块必须是"运行中且启用"，且系统已注入。
## 返回 false 时调用方直接 return false（分发器会记录为拒绝/失败）。
func _require_system() -> bool:
	if not is_active():
		return false
	if layer_system == null:
		push_warning("[SWHudModule] HUD 系统未注入，命令被拒绝")
		return false
	return true
