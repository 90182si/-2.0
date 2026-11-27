# ==============================================================================
# 文件：core/command/sw_command_dispatcher.gd
# 用途：命令分发器——命令系统的唯一入口。负责路由、排队、撤销、事件上报。
#
# 依赖：
#   - core/command/sw_command.gd（命令基类）
#   - core/event_bus/sw_event_bus.gd（发 COMMAND_* 事件；由外部注入，可为 null）
#   - core/event_bus/sw_event_names.gd（事件名常量）
#
# 设计要点：
#   1. **单一入口**：外部（HUD / 快捷键 / 场景脚本 / 测试）只调 dispatch(命令)，
#      不直接调用任何模块的内部函数。模块之间也因此不需要互相持有引用。
#   2. **处理器注册表**：command_id -> 处理器 Callable。处理器是业务模块自己注册的
#      （在模块 start() 里注册、stop() 里注销），因此"模块停用则命令自动无人处理"，
#      无需分发器知道模块是否存在。
#   3. **两种执行模式**：
#        - run(命令)：立即执行，用于拖拽/悬浮等需要即时反馈的交互。
#        - enqueue(命令)：入队，由 drain(时间预算) 每帧推进，用于批量/异步操作，
#          保证同帧内多个操作严格按入队顺序执行，且可限制单帧耗时。
#   4. **撤销栈**：只记录 can_undo() 为 true 且执行成功的命令；超出 max_undo 自动丢弃最旧。
#      撤销失败不得破坏栈的一致性——先检查 can_undo 再出栈。
#   5. **异常隔离**：单个命令执行失败只影响它自己，处理器抛错（返回 false / push_error）
#      会被记录并发 COMMAND_FAILED，分发器继续工作。这是"单模块异常不拖垮全局"的落点。
#
# 线程约定：主线程。enqueue 可从任意线程调用（内部用 call_deferred 回主线程 drain），
#          但命令对象本身不应跨线程共享。
# ==============================================================================
class_name SWCommandDispatcher
extends RefCounted

## 单帧排空预算（微秒）。超过即停止，剩余命令留到下一帧——
## 避免一次批量装载（如读取上千个建筑）卡住主线程一整帧。
const DEFAULT_DRAIN_BUDGET_USEC: int = 4000
## 撤销栈默认上限。太大内存吃紧，太小用户撤销体验差；200 步是常见编辑器量级。
const DEFAULT_MAX_UNDO: int = 200

# 命令 ID -> Callable(handler(ctx: Dictionary, command: SWCommand) -> bool)
var _handlers: Dictionary = {}
# 待执行队列（FIFO）
var _queue: Array = []
# 撤销栈（Array[SWCommand]，栈顶在末尾）
var _undo_stack: Array = []
# 重做栈（可选功能；命令执行新的操作时清空）
var _redo_stack: Array = []
var _max_undo: int = DEFAULT_MAX_UNDO

var _event_bus: SWEventBus = null
# 统计：便于性能面板显示"本帧多少命令"
var _stat_executed: int = 0
var _stat_failed: int = 0
var _stat_rejected: int = 0


## 构造：注入事件总线（可为 null，用于纯逻辑测试）。
func _init(event_bus: SWEventBus = null) -> void:
	_event_bus = event_bus


## 替换事件总线（Bootstrap 在总线就绪后调用）。
func set_event_bus(bus: SWEventBus) -> void:
	_event_bus = bus


## 注册命令处理器。
## @param command_id 命令 ID（SWCommandIds 常量）
## @param handler    func(ctx: Dictionary, command: SWCommand) -> bool
## @param owner      注册方模块 ID；模块 stop() 时用 unregister_all(owner) 一次清空
## @return 是否注册成功（重复注册同一 ID 返回 false，避免两个模块抢同一条命令）
func register(command_id: StringName, handler: Callable, owner: StringName = &"") -> bool:
	if command_id == &"" or not handler.is_valid():
		push_error("[SWCommandDispatcher] register: 参数非法 %s" % command_id)
		return false
	if _handlers.has(command_id):
		var prev: Dictionary = _handlers[command_id]
		push_warning("[SWCommandDispatcher] register: 命令 %s 已被 %s 注册，忽略本次（%s）"
			% [command_id, prev.owner, owner])
		return false
	_handlers[command_id] = { "handler": handler, "owner": owner }
	return true


## 注销单个命令处理器。
func unregister(command_id: StringName) -> bool:
	return _handlers.erase(command_id)


## 按模块批量注销（模块 stop() 必调，保证停用后该模块不再被命令触达）。
## @return 注销数量
func unregister_all(owner: StringName) -> int:
	var removed := 0
	for cid in _handlers.keys():
		if _handlers[cid].owner == owner:
			_handlers.erase(cid)
			removed += 1
	return removed


## 是否有人能处理该命令（UI 可据此置灰按钮，避免下发必然被拒绝的命令）。
func can_dispatch(command_id: StringName) -> bool:
	return _handlers.has(command_id)


## 立即执行一条命令（同步，用于需要即时反馈的交互）。
## @param command 命令对象
## @param args    业务参数，会放进 ctx["args"]
## @param record_undo 是否允许记入撤销栈（拖拽预览类操作通常传 false）
## @return true = 执行成功
func dispatch(command: SWCommand, args: Dictionary = {}, record_undo: bool = true) -> bool:
	if command == null:
		push_error("[SWCommandDispatcher] dispatch: command 为 null")
		return false
	#【合并命令对象自带的参数】调用方有两种写法，必须都成立：
	#  ① dispatch(cmd, { "enabled": false })  —— 参数放第二个形参
	#  ② dispatch(SWCommandBase.new(id, name, { "enabled": false })) —— 参数放命令对象里
	#曾经只认 ①：写法 ② 的处理器会从 ctx.args 读到一个空字典，于是所有可选参数都
	#悄悄落到默认值上——表现为"命令执行成功了，但没生效"（例如框选闸门永远读成
	#true，手持工具时仍能起框选）。这里以命令对象自带参数为底、形参覆盖，两种写法
	#语义一致。命令对象没带 payload() 时（返回 {}）行为与旧版完全一致。
	var merged: Dictionary = args
	var own: Dictionary = command.payload()
	if not own.is_empty():
		merged = own.duplicate()
		for k: Variant in args.keys():
			merged[k] = args[k]
	var ctx := _make_ctx(merged)
	return _execute(command, ctx, record_undo)


## 入队一条命令（异步，按 FIFO 在 drain() 中执行）。
## @return 队列长度；-1 表示参数非法
func enqueue(command: SWCommand, args: Dictionary = {}) -> int:
	if command == null:
		push_error("[SWCommandDispatcher] enqueue: command 为 null")
		return -1
	#入队也要做与 dispatch 相同的参数合并：否则同一条命令"直接下发能用、入队就不生效"，
	#这种不一致排查起来极费时间（参数静默落回默认值，全程不报错）。
	var merged: Dictionary = args
	var own: Dictionary = command.payload()
	if not own.is_empty():
		merged = own.duplicate()
		for k: Variant in args.keys():
			merged[k] = args[k]
	_queue.append({ "command": command, "args": merged })
	_emit(SWEventNames.COMMAND_ENQUEUED, {
		"command_id": command.command_id(),
		"command_name": command.display_name(),
		"queue_size": _queue.size(),
	})
	return _queue.size()


## 排空队列（每个 tick 调用一次）。
## @param budget_usec 单帧耗时预算（微秒），<=0 表示不限
## @return 本次实际执行的命令数量
func drain(budget_usec: int = DEFAULT_DRAIN_BUDGET_USEC) -> int:
	var start := Time.get_ticks_usec()
	var done := 0
	while not _queue.is_empty():
		var item: Dictionary = _queue[0]
		_queue.remove_at(0)
		_execute(item.command, _make_ctx(item.args), true)
		done += 1
		if budget_usec > 0 and Time.get_ticks_usec() - start >= budget_usec:
			# 预算耗尽：剩余命令留到下一帧。队列不丢，只是延后。
			break
	return done


## 撤销最近一条可撤销命令。
## @return true = 撤销成功
func undo() -> bool:
	if _undo_stack.is_empty():
		return false
	# 从栈顶往下找第一条"现在仍可撤销"的命令：
	# 命令对象可能在执行后因世界状态变化而变得不可撤销（例如目标建筑已被删），
	# 这时应跳过而不是强行撤销导致状态错乱。
	for i in range(_undo_stack.size() - 1, -1, -1):
		var command: SWCommand = _undo_stack[i]
		if not command.can_undo():
			continue
		var ctx := _make_ctx({})
		if command.undo(ctx):
			_undo_stack.remove_at(i)
			_redo_stack.append(command)
			_emit(SWEventNames.COMMAND_UNDONE, {
				"command_id": command.command_id(),
				"command_name": command.display_name(),
			})
			return true
		# 撤销失败：记录下来但不移除，便于排查；连续失败由调用方决定是否清栈
		push_error("[SWCommandDispatcher] undo 失败: %s" % command.display_name())
		return false
	return false


## 重做（撤销的逆操作）。仅当命令子类实现 redo() 时可用。
## 默认实现：重新 execute 一次。失败则不出栈。
func redo() -> bool:
	if _redo_stack.is_empty():
		return false
	var command: SWCommand = _redo_stack.back()
	var ok := _execute(command, _make_ctx({}), true)
	if ok:
		_redo_stack.pop_back()
	return ok


## 清空撤销/重做历史（切换存档、切换场景时必须调用，否则会跨存档撤销）。
func clear_history() -> void:
	_undo_stack.clear()
	_redo_stack.clear()


## 清空待执行队列（进入新场景时丢弃上场景残留命令）。
func clear_queue() -> void:
	_queue.clear()


## 队列长度（调试面板 / 测试断言用）。
func queue_size() -> int:
	return _queue.size()


## 撤销栈长度。
func undo_size() -> int:
	return _undo_stack.size()


## 统计快照：{ executed, failed, rejected }（自上次 reset_stats 起）。
func stats() -> Dictionary:
	return {
		"executed": _stat_executed,
		"failed": _stat_failed,
		"rejected": _stat_rejected,
	}


## 重置统计计数（每帧结束由上层调用）。
func reset_stats() -> void:
	_stat_executed = 0
	_stat_failed = 0
	_stat_rejected = 0


## 调试：列出已注册命令 ID 及注册方。
func describe() -> PackedStringArray:
	var out := PackedStringArray()
	var keys := _handlers.keys()
	keys.sort()
	for cid in keys:
		out.append("%s <- %s" % [cid, _handlers[cid].owner])
	return out


#region 内部
## 构造执行上下文。args 是业务参数，event_bus/dispatcher 供处理器回发事件或下发子命令。
func _make_ctx(args: Dictionary) -> Dictionary:
	return {
		"event_bus": _event_bus,
		"dispatcher": self,
		"args": args,
	}


## 统一的执行流程：路由 → 校验 → 执行 → 记账 → 发事件。
## 任何一步失败都不会向调用方抛异常，只返回 false 并发出对应事件。
func _execute(command: SWCommand, ctx: Dictionary, record_undo: bool) -> bool:
	var cid := command.command_id()
	if cid == &"":
		push_error("[SWCommandDispatcher] 命令未声明 command_id: %s" % command)
		return false
	if not _handlers.has(cid):
		# 无人处理：视为拒绝（常见于对应模块未启动）。发事件让 UI 能提示"功能不可用"。
		_stat_rejected += 1
		_emit(SWEventNames.COMMAND_REJECTED, {
			"command_id": cid,
			"command_name": command.display_name(),
			"reason": "无处理器（对应模块可能未启动）",
		})
		return false
	var owner: StringName = _handlers[cid].owner
	var reason := command.validate(ctx)
	if reason != "":
		_stat_rejected += 1
		_emit(SWEventNames.COMMAND_REJECTED, {
			"command_id": cid,
			"command_name": command.display_name(),
			"reason": reason,
		})
		return false
	_emit(SWEventNames.COMMAND_DISPATCHED, {
		"command_id": cid,
		"command_name": command.display_name(),
		"owner": owner,
	})
	var handler: Callable = _handlers[cid].handler
	if not handler.is_valid():
		# 处理器所属对象已被释放（模块异常销毁）：注销掉这个失效注册，
		# 避免后续每条同类命令都撞上它。
		_handlers.erase(cid)
		_stat_failed += 1
		_emit(SWEventNames.COMMAND_FAILED, {
			"command_id": cid,
			"command_name": command.display_name(),
			"reason": "处理器已失效（所属模块可能已销毁）",
		})
		return false
	var ok := bool(handler.call(ctx, command))
	if not ok:
		_stat_failed += 1
		_emit(SWEventNames.COMMAND_FAILED, {
			"command_id": cid,
			"command_name": command.display_name(),
			"reason": "处理器返回失败",
		})
		return false
	_stat_executed += 1
	if record_undo and command.can_undo():
		_undo_stack.append(command)
		# 新操作使重做链失效（标准编辑器行为）
		_redo_stack.clear()
		while _undo_stack.size() > _max_undo:
			_undo_stack.remove_at(0)
	_emit(SWEventNames.COMMAND_COMPLETED, {
		"command_id": cid,
		"command_name": command.display_name(),
	})
	return true


func _emit(topic: StringName, payload: Dictionary) -> void:
	if _event_bus != null:
		_event_bus.emit(topic, payload)
#endregion
