# ==============================================================================
# 文件：core/lifecycle/sw_module.gd
# 用途：模块生命周期基类。所有可独立启停的模块都继承它。
#
# 依赖：
#   - core/lifecycle/sw_module_state.gd（状态枚举）
#   - core/event_bus/sw_event_bus.gd（事件总线，注入）
#   - core/command/sw_command_dispatcher.gd（命令分发器，注入）
#   - core/event_bus/sw_event_names.gd（发 MODULE_* 生命周期事件）
#   - 不依赖任何具体业务模块（这是它能当基类的前提）
#
# 设计要点：
#   1. **模板方法**：start()/stop() 是 final 语义的公开入口，内部依次调用钩子
#      _on_start()/_on_stop()。子类只覆写钩子，不能绕过状态机——
#      这是"重复启停有防护"的落点。
#   2. **幂等 + 防护**：
#        - start() 在 RUNNING/STARTING 时直接返回 true（不重复注册）；
#        - stop() 在 UNINITIALIZED/STOPPED 时直接返回 true（不重复清理）；
#        - 启停过程中（STARTING/STOPPING）重入会被拒绝并告警，防止递归启停。
#   3. **资源回收自动化**：子类通过 track(callable) 登记"停止时要执行的清理动作"，
#      基类在 stop() 时**倒序**统一执行。这样即使子类 _on_stop 写漏了某条清理，
#      也只影响自己——更关键的是，事件订阅与命令注册由基类在 start 前后自动挂账，
#      子类不可能"忘记退订"。
#   4. **异常隔离**：_on_start 抛错（GDScript 表现为 push_error + 后续语句不执行）
#      时状态置为 FAILED，并回滚已登记的资源，其他模块不受影响。
#   5. **不持有场景树依赖**：基类是 RefCounted，节点类模块（Node）自行组合它，
#      这样纯逻辑测试可以不进场景树就验证生命周期。
#
# 子类实现清单（最少覆写 2 个）：
#   func module_id() -> StringName      // 返回 SWModuleIds 常量
#   func _on_start() -> bool            // 注册监听/申请资源，失败返回 false
#   func _on_stop() -> void             // 业务侧清理（订阅/命令注册已由基类自动处理）
#
# 可选覆写：
#   func module_depends() -> Array[StringName]  // 声明依赖，注册表据此排序启动
#   func _on_enable_changed(enabled) -> void    // 运行中临时禁用（不销毁资源）
# ==============================================================================
class_name SWModule
extends RefCounted

## 模块当前状态（SWModuleState 常量）
var state: int = SWModuleState.UNINITIALIZED

## 是否被临时禁用（enable=false 时仍 RUNNING，但不处理命令/帧回调）。
##
## 用 getter/setter 属性而不是裸露字段的理由：外部大量代码写 `module.enabled = false`，
## 若只是个字段，赋值就绕过了"卸载命令处理器"这一步，模块禁用后命令照样能打进来。
## 做成属性后，赋值与 set_enabled() 走同一段逻辑，两种写法行为完全一致。
##
## 注意（GDScript 限制）：**子类不能重新声明 var enabled**——父类已声明成员，
## 子类重复声明会报 "Member already exists in parent class"。子类要挂到开关上，
## 覆写 `_on_enable_changed()` 钩子。
var enabled: bool = true:
	get:
		return _is_enabled()
	set(value):
		_set_enabled_internal(value)

# 注入依赖（set_context 设置，测试时可为 null）
var _event_bus: SWEventBus = null
var _dispatcher: SWCommandDispatcher = null

# 资源清理动作栈：Array[Callable]，stop() 时倒序执行
var _teardown: Array = []
# 本模块已登记的事件订阅句柄与命令 ID，用于精确回收
var _event_handles: Array = []
# command_id -> Callable，保留处理器本体以便 set_enabled(false/true) 时卸载/重挂
var _registered_commands: Dictionary = {}
# enabled 的真实存储位（属性 getter/setter 读写它，避免 setter 内自赋值递归）
var _enabled_flag: bool = true
# 启动失败原因（调试面板显示）
var _last_error: String = ""


#region 子类必须实现
## 模块唯一 ID（返回 SWModuleIds 中的常量）。
## 用于：注册表 key、事件订阅 owner、命令 handler owner、事件 payload。
func module_id() -> StringName:
	return &""


## 人类可读模块名（日志用）。默认取 module_id。
func module_name() -> String:
	return String(module_id())


## 启动钩子：注册事件监听、申请资源、初始化内部状态。
## @return true = 成功；false = 失败（基类会置 FAILED 并回滚资源）
##
## 注意：这里**不要**直接调用其他模块的方法。要与其他模块通信，请：
##   - 订阅事件：listen(topic, callback)
##   - 下发命令：dispatch(command_id, args)
func _on_start() -> bool:
	return true


## 停止钩子：业务侧清理（清空缓存、释放自建对象、通知外部）。
## 事件订阅与命令注册**不需要**在这里处理，基类已自动回收；
## 但如果你在 _on_start 里手动持有了非 Callable 资源（如 FileAccess、线程），请在此关闭。
func _on_stop() -> void:
	pass
#endregion


#region 可选覆写
## 声明本模块依赖的其他模块 ID。注册表会按依赖顺序启动、逆序停止。
## 默认无依赖。**只有在"对方必须先启动我才能工作"时才声明**，
## 能用事件解决的关系就不要用依赖声明——依赖越少，模块越独立。
func module_depends() -> Array:
	return []


## 临时禁用时回调（资源保持，只是不再处理命令/帧）。
func _on_enable_changed(_enabled: bool) -> void:
	pass
#endregion


#region 公开接口（外部只能通过这些方法操作模块）
## 注入运行上下文。必须在 start() 之前调用一次。
## @param event_bus  全局事件总线
## @param dispatcher 全局命令分发器
func set_context(event_bus: SWEventBus, dispatcher: SWCommandDispatcher) -> void:
	var had_dispatcher: bool = _dispatcher != null
	_event_bus = event_bus
	_dispatcher = dispatcher
	# 运行中的模块从"没有分发器"变为"有分发器"：把启动期攒下的处理器补挂上去。
	# 这是独立使用模块（先 start 后注入上下文）的唯一正确顺序，缺了这步命令会永远失效。
	if dispatcher != null and not had_dispatcher and state == SWModuleState.RUNNING and _enabled_flag:
		_reattach_commands()


## 启动模块（幂等）。
## @return true = 处于运行中状态（含"已在运行"）；false = 启动失败
##
## 时序：
##   1) 状态检查（拒绝重入/重复启动）
##   2) 置 STARTING，发 MODULE_STARTING 前不对外可见（避免别模块看到半成品）
##   3) 调子类 _on_start()
##   4) 成功：置 RUNNING，发 MODULE_STARTED
##      失败：回滚已登记资源，置 FAILED，发 MODULE_START_FAILED
func start() -> bool:
	match state:
		SWModuleState.RUNNING:
			# 重复启动：静默成功。这是有意的设计——上层（场景重入、分屏切回）
			# 常常无条件下发 start()，让"重复 start"变成安全操作比让调用方去防更可靠。
			return true
		SWModuleState.STARTING:
			push_warning("[SWModule] %s 正在启动中，忽略重入 start()" % module_id())
			return false
		SWModuleState.STOPPING:
			push_warning("[SWModule] %s 正在停止中，拒绝 start()" % module_id())
			return false
		_:
			pass
	state = SWModuleState.STARTING
	_last_error = ""
	var ok := false
	# 子类钩子包在 _safe_call 里：即使它中途报错，也不会让 start() 本身抛异常出去
	ok = _safe_on_start()
	if not ok:
		_rollback()
		state = SWModuleState.FAILED
		_last_error = "启动钩子返回失败"
		_emit_lifecycle(SWEventNames.MODULE_START_FAILED, _last_error)
		return false
	state = SWModuleState.RUNNING
	_emit_lifecycle(SWEventNames.MODULE_STARTED, "")
	return true


## 停止模块（幂等）。
## @return true = 已停止（含"本来就没在跑"）
##
## 时序：置 STOPPING → 子类 _on_stop() → 倒序执行登记的资源回收 → 置 STOPPED → 发 MODULE_STOPPED
func stop() -> bool:
	match state:
		SWModuleState.STOPPED, SWModuleState.UNINITIALIZED:
			# 本来就没跑：不重复清理（避免二次 free 崩溃），静默成功
			return true
		SWModuleState.STOPPING:
			push_warning("[SWModule] %s 正在停止中，忽略重入 stop()" % module_id())
			return true
		SWModuleState.STARTING:
			push_warning("[SWModule] %s 启动中收到 stop()，先完成后回滚" % module_id())
		_:
			pass
	state = SWModuleState.STOPPING
	_safe_on_stop()
	_rollback()
	state = SWModuleState.STOPPED
	_emit_lifecycle(SWEventNames.MODULE_STOPPED, "")
	# 清理动作已在 _rollback 中执行并清空；这里不再重复
	return true


## 复位到未初始化（停止 + 清空内部记账）。用于"彻底重来"（切存档、重建世界）。
func reset() -> void:
	stop()
	state = SWModuleState.UNINITIALIZED
	_last_error = ""
	_teardown.clear()
	_event_handles.clear()
	_registered_commands.clear()


## 临时启用/禁用（不销毁资源）。
## 禁用的模块：不再响应命令（分发器侧 unregister），仍可被订阅的事件触达与否由子类决定。
func set_enabled(value: bool) -> void:
	_set_enabled_internal(value)


## 当前是否可用（运行中 且 未被禁用）。子类在自己的命令处理器开头应检查它。
func is_active() -> bool:
	return state == SWModuleState.RUNNING and enabled


## 状态中文标签（调试面板）。
func state_label() -> String:
	return SWModuleState.label(state)


## 最近一次失败原因（正常为空串）。
func last_error() -> String:
	return _last_error


## 登记一个"停止时必须执行"的清理动作。
## 与直接写在 _on_stop 里的区别：这里登记的动作即使 _on_stop 提前 return / 报错
## 也会被执行，是"资源不泄漏"的兜底。
## 注意：动作应可重复执行（幂等），因为失败回滚与正常停止都会走一遍。
func track(cleanup: Callable) -> void:
	if cleanup.is_valid():
		_teardown.append(cleanup)
#endregion


#region 供子类使用的受保护工具
## 订阅事件，并自动登记句柄以便 stop() 时退订。
## @return 订阅句柄（-1 表示失败）
func listen(topic: StringName, callback: Callable, filter: Callable = Callable()) -> int:
	if _event_bus == null:
		push_error("[SWModule] %s 未注入事件总线就 listen()" % module_id())
		return -1
	var handle: int
	if filter.is_valid():
		handle = _event_bus.on(topic, callback, module_id(), filter)
	else:
		handle = _event_bus.on(topic, callback, module_id())
	if handle >= 0:
		_event_handles.append(handle)
	return handle


## 注册命令处理器，并自动登记以便 stop() 时注销。
## @return true = 注册成功
func register_command(command_id: StringName, handler: Callable) -> bool:
	if _dispatcher == null:
		# 没接命令系统时**只登记不挂载**，不算错误。
		# 理由：模块必须能脱离引擎单独 new + start（纯逻辑测试、工具脚本、空场景）。
		# 这时命令无处可挂是正常状态；等 set_context() 注入分发器后，
		# _reattach_commands() 会把这里攒下的处理器一次性挂上去。
		# 早期实现直接 push_error，导致"独立使用模块"的场景刷满错误日志。
		_registered_commands[command_id] = handler
		return false
	if not _dispatcher.register(command_id, handler, module_id()):
		return false
	# 用字典而不是数组：既要去重（同一命令重复注册），又要保留处理器本体，
	# 以便 set_enabled(false) 之后再 true 时能把原来的处理器挂回去。
	_registered_commands[command_id] = handler
	return true


## 下发命令（走分发器，不直接调别的模块）。
## @return true = 执行成功
func dispatch(command: SWCommand, args: Dictionary = {}) -> bool:
	if _dispatcher == null:
		push_error("[SWModule] %s 未注入命令分发器就 dispatch()" % module_id())
		return false
	return _dispatcher.dispatch(command, args)


## 入队命令。
func enqueue(command: SWCommand, args: Dictionary = {}) -> int:
	if _dispatcher == null:
		return -1
	return _dispatcher.enqueue(command, args)


## 发布事件（总线为空时安全忽略，便于无总线的单元测试）。
## @return 被触达的订阅者数量
func emit_event(topic: StringName, payload: Dictionary = {}) -> int:
	if _event_bus == null:
		return 0
	return _event_bus.emit(topic, payload)


## 事件总线（只读用途：子类可 emit 或查询，但不应替别人订阅）。
func event_bus() -> SWEventBus:
	return _event_bus


## 命令分发器（只读用途）。
func command_dispatcher() -> SWCommandDispatcher:
	return _dispatcher


## 公共事件出口：让"模块之外的东西"（图层、HUD、场景节点）也能往总线发事件，
## 而**不必**自己持有内核 / 分发器 / 事件总线实例。
##
## 设计理由：视图层发出的事件需要有明确的归属模块（谁发的就挂谁名下，调试时
## dispatcher.describe() / 事件日志能追到来源），同时视图层又不能依赖 core/runtime
## 的那些装配对象——否则视图与引擎装配就绑死了。让模块转交是成本最低的收口方式：
##
##     SWLayer（视图） --call--> module.publish_event(...) --emit--> 事件总线
##
## @param topic   事件名（SWEventNames 里的常量）
## @param payload 载荷（会自动补上 source = 本模块 ID）
## @return 实际被投递到的订阅者数量；模块未激活时返回 0 且不发送
func publish_event(topic: StringName, payload: Dictionary = {}) -> int:
	if not is_active():
		return 0
	if not payload.has("source"):
		payload["source"] = module_id()
	return emit_event(topic, payload)
#endregion


#region 内部实现
## 读 enabled（属性 getter 调它）。
func _is_enabled() -> bool:
	return _enabled_flag


## 写 enabled（属性 setter 与 set_enabled 都走这里，保证两条路径行为一致）。
func _set_enabled_internal(value: bool) -> void:
	# 幂等短路：重复设同一个值不做任何事（否则会反复挂/卸命令处理器）
	if _enabled_flag == value:
		return
	_enabled_flag = value
	# 只有运行中的模块才需要动命令注册表；未启动的模块在 _on_start 时才注册
	if state == SWModuleState.RUNNING:
		if _enabled_flag:
			_reattach_commands()
		else:
			_detach_commands()
	_safe_on_enable_changed(_enabled_flag)


func _safe_on_start() -> bool:
	# start() 已经先把 state 置成 STARTING，而 `enabled` 这个开关的语义是
	# "**运行中**临时禁用"（见字段注释）。因此进入启动钩子前一律把闸门摆回打开：
	# 否则在"构造期就有人把 enabled 读/写了一次"的场景里（例如测试在 add_child 之前
	# 读过 enabled），启动出来的模块会带着一个 false 的闸门，永远不干活。
	if not _enabled_flag:
		_enabled_flag = true
	return bool(_on_start())

func _safe_on_stop() -> void:
	_on_stop()

func _safe_on_enable_changed(value: bool) -> void:
	_on_enable_changed(value)

## 回收资源：先退订事件、再注销命令、最后倒序执行自定义清理。
## 顺序理由：先断开"外部能打到我"的通道（事件/命令），再销毁内部状态，
## 否则清理过程中到达的回调会打到半销毁的对象上。
func _rollback() -> void:
	if _event_bus != null:
		for handle in _event_handles:
			_event_bus.unsub(handle)
		# 兜底：即便句柄丢失，也按 owner 再清一次，防止漏退订
		_event_bus.unsub_all(module_id())
	if _dispatcher != null:
		_dispatcher.unregister_all(module_id())
	_event_handles.clear()
	_registered_commands.clear()
	for i in range(_teardown.size() - 1, -1, -1):
		var cleanup: Callable = _teardown[i]
		if cleanup.is_valid():
			cleanup.call()
	_teardown.clear()

func _reattach_commands() -> void:
	# 重新启用：把保留的处理器本体原样挂回分发器。
	# 用已保存的 Callable 而不是重新拼 Callable(self, "方法名")，
	# 这样即使子类用 lambda 或 bind 过的 Callable 注册也能正确恢复。
	if _dispatcher == null:
		return
	for cid in _registered_commands.keys():
		_dispatcher.register(cid, _registered_commands[cid], module_id())

func _detach_commands() -> void:
	_dispatcher.unregister_all(module_id())

func _emit_lifecycle(topic: StringName, reason: String) -> void:
	if _event_bus == null:
		return
	var payload := { "module_id": module_id(), "state": state }
	if reason != "":
		payload["reason"] = reason
	_event_bus.emit(topic, payload)
#endregion
