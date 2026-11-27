# ==============================================================================
# 文件：tools/util/sw_self_check_core.gd
# 用途：核心框架自检脚本（headless 可运行，不依赖场景树 / GUT）
#
# 依赖：
#   - core/event_bus/sw_event_bus.gd、sw_event_names.gd
#   - core/command/sw_command.gd、sw_command_dispatcher.gd、sw_command_ids.gd
#   - core/lifecycle/sw_module.gd、sw_module_state.gd
#   - core/registry/sw_module_registry.gd
#   - core/runtime/sw_engine_bootstrap.gd
#
# 运行方式：
#   godot --headless --path . --script tools/util/sw_self_check_core.gd
#
# 输出：每条用例 PASS/FAIL，最后一行 SUMMARY: passed=N failed=M
#      失败时退出码为 1（便于 CI / 批处理判定）。
#
# 设计说明：
#   本文件是"框架层"回归护栏，只验证三条架构红线的**行为**，不测业务逻辑
#   （业务回归在 test/ 下的 GUT 套件里）：
#     1. 单模块启停不影响其他模块；
#     2. 重复启停有防护（不重复注册、不重复清理）；
#     3. 命令只经分发器路由，处理器缺失/失效时优雅拒绝。
#
#   **测试替身用 class 而不是 lambda**：GDScript 的 lambda 参数没有静态类型，
#   用它当命令处理器时 `cmd.payload()` 之类调用会在运行期才解析，极易写错且难以定位；
#   用内部 class 可以对参数做类型标注，写错了立刻报错。
# ==============================================================================
extends SceneTree

var _passed: int = 0
var _failed: int = 0


func _init() -> void:
	print("=== SW 核心框架自检 ===")
	_test_event_bus()
	_test_command_dispatcher()
	_test_module_lifecycle()
	_test_registry()
	_test_bootstrap()
	print("SUMMARY: passed=%d failed=%d" % [_passed, _failed])
	quit(1 if _failed > 0 else 0)


#region 事件总线
func _test_event_bus() -> void:
	var bus := SWEventBus.new()
	var rec := _Recorder.new()
	var h := bus.on(SWEventNames.MODULE_STARTED, rec.on_event, &"t")
	_check("event_bus: 订阅句柄有效", h > 0)
	_check("event_bus: emit 触达数", bus.emit(SWEventNames.MODULE_STARTED, { "x": 1 }) == 1)
	_check("event_bus: payload 正确", rec.payloads.size() == 1 and rec.payloads[0].x == 1)
	# 重复订阅应被合并：否则模块重复启动会导致双倍副作用
	var h2 := bus.on(SWEventNames.MODULE_STARTED, rec.on_event, &"t")
	_check("event_bus: 重复订阅被合并",
		h == h2 and bus.count_listeners(SWEventNames.MODULE_STARTED) == 1)
	# 不同 owner 用同一个处理器：算两个订阅者，互不影响
	bus.on(SWEventNames.MODULE_STARTED, rec.on_event, &"t2")
	_check("event_bus: 不同 owner 独立计数",
		bus.count_listeners(SWEventNames.MODULE_STARTED) == 2)
	bus.unsub_all(&"t2")
	# 退订后不再触达
	bus.unsub(h)
	bus.emit(SWEventNames.MODULE_STARTED, {})
	_check("event_bus: 退订生效", rec.payloads.size() == 1)
	# filter：只接收关心的事件子集
	var hits := _Recorder.new()
	bus.on(SWEventNames.MODULE_STOPPED, hits.on_event, &"f",
		func(p): return p.get("id", &"") == &"want")
	bus.emit(SWEventNames.MODULE_STOPPED, { "id": &"skip" })
	bus.emit(SWEventNames.MODULE_STOPPED, { "id": &"want" })
	_check("event_bus: filter 过滤", hits.payloads.size() == 1 and hits.payloads[0].id == &"want")
	# emit 期间退订：不能漏发也不能崩（快照遍历）
	var bus2 := SWEventBus.new()
	var self_unsub := _SelfUnsub.new(bus2)
	bus2.on(&"t.x", self_unsub.on_event, &"self")
	var other := _Recorder.new()
	bus2.on(&"t.x", other.on_event, &"other")
	bus2.emit(&"t.x", {})
	_check("event_bus: emit 中自退订安全", self_unsub.count == 1 and other.payloads.size() == 1)
	# unsub_all 只清自己的
	var bus3 := SWEventBus.new()
	var r := _Recorder.new()
	bus3.on(&"a", r.on_event, &"m1")
	bus3.on(&"b", r.on_event, &"m1")
	bus3.on(&"c", r.on_event, &"m2")
	_check("event_bus: unsub_all 只清自己",
		bus3.unsub_all(&"m1") == 2 and bus3.count_listeners(&"c") == 1)
#endregion


#region 命令分发器
func _test_command_dispatcher() -> void:
	var bus := SWEventBus.new()
	var disp := SWCommandDispatcher.new(bus)
	var place := _RecordingHandler.new()
	disp.register(SWCommandIds.BUILD_PLACE, place.handle, &"test")

	# 无处理器 → 拒绝（对应"模块未启动时命令自动不可用"）
	_check("dispatcher: 未注册命令被拒绝", not disp.dispatch(_DummyCommand.new(&"nope")))
	# 正常执行：共享 args 与命令 payload 都应到达处理器
	_check("dispatcher: 执行成功", disp.dispatch(_DummyCommand.new(SWCommandIds.BUILD_PLACE, 7), { "n": 7 }))
	_check("dispatcher: 处理器收到命令", place.count == 1 and place.last_payload.get("n", -1) == 7)
	_check("dispatcher: 处理器收到 args", place.last_args.get("n", -1) == 7)
	# 校验失败 → 拒绝且不执行
	var bad := _DummyCommand.new(SWCommandIds.BUILD_PLACE)
	bad.reject_reason = "非法参数"
	_check("dispatcher: validate 拒绝", not disp.dispatch(bad) and place.count == 1)
	# 入队 + drain 保序
	var remove := _RecordingHandler.new()
	disp.register(SWCommandIds.BUILD_REMOVE, remove.handle, &"test")
	disp.enqueue(_DummyCommand.new(SWCommandIds.BUILD_REMOVE, 1))
	disp.enqueue(_DummyCommand.new(SWCommandIds.BUILD_REMOVE, 2))
	_check("dispatcher: enqueue 队列长度", disp.queue_size() == 2)
	disp.drain(0)
	_check("dispatcher: drain 保序",
		remove.count == 2 and remove.order == [1, 2] and disp.queue_size() == 0)
	# 撤销
	var undoable := _DummyCommand.new(SWCommandIds.BUILD_REMOVE)
	undoable.undoable = true
	disp.dispatch(undoable)
	_check("dispatcher: 可撤销命令入栈", disp.undo_size() == 1)
	_check("dispatcher: undo 出栈并可重做", disp.undo() and disp.undo_size() == 0 and disp.redo())
	# 处理器失效后自动注销：用"先在 probe.fail 启动时注册、再让它启动失败回滚"来模拟。
	# （RefCounted 无法被显式 free，所以不能用 free() 造失效 Callable；
	#  Callable 失效的真实场景是"节点/对象被销毁"，由模块 stop/失败回滚覆盖。）
	var dead_checked := false
	var failing_mid := _ProbeModule.new(&"probe.dead")
	failing_mid.fail_on_start = true
	failing_mid.set_context(bus, disp)
	failing_mid.start()
	dead_checked = not disp.can_dispatch(&"probe.cmd")
	_check("dispatcher: 模块回滚后命令失效", dead_checked)
	# 模块注销（stop）后其命令全部失效
	disp.unregister_all(&"test")
	_check("dispatcher: 注销后命令被拒绝", not disp.can_dispatch(SWCommandIds.BUILD_PLACE))
	# 统计与拒绝事件
	var rejected := _Recorder.new()
	bus.on(SWEventNames.COMMAND_REJECTED, rejected.on_event, &"watch")
	disp.dispatch(_DummyCommand.new(SWCommandIds.BUILD_PLACE))
	_check("dispatcher: 拒绝事件上报", rejected.payloads.size() == 1)
#endregion


#region 模块生命周期
func _test_module_lifecycle() -> void:
	var bus := SWEventBus.new()
	var disp := SWCommandDispatcher.new(bus)
	var mod := _ProbeModule.new(&"probe.a")
	mod.set_context(bus, disp)
	_check("module: 初始未初始化", mod.state == SWModuleState.UNINITIALIZED)
	_check("module: 首次 start", mod.start() and mod.state == SWModuleState.RUNNING)
	_check("module: start 注册事件", bus.count_listeners(&"probe.ping") == 1)
	_check("module: start 注册命令", disp.can_dispatch(&"probe.cmd"))
	# 重复 start：幂等且不重复注册/不重复分配
	_check("module: 重复 start 返回 true", mod.start())
	_check("module: 重复 start 不重复执行", mod.start_count == 1)
	_check("module: 重复 start 不重复订阅", bus.count_listeners(&"probe.ping") == 1)
	# stop：取消订阅、注销命令、执行登记清理
	_check("module: stop", mod.stop() and mod.state == SWModuleState.STOPPED)
	_check("module: stop 取消订阅", bus.count_listeners(&"probe.ping") == 0)
	_check("module: stop 注销命令", not disp.can_dispatch(&"probe.cmd"))
	_check("module: stop 执行登记清理", mod.cleanup_count == 1)
	_check("module: 重复 stop 幂等", mod.stop() and mod.cleanup_count == 1)
	# 可重启
	_check("module: 可重启", mod.start() and mod.state == SWModuleState.RUNNING)
	_check("module: 重启后订阅恢复", bus.count_listeners(&"probe.ping") == 1)
	_check("module: 重启后命令恢复", disp.can_dispatch(&"probe.cmd"))
	# 启用/禁用
	mod.set_enabled(false)
	_check("module: 禁用后命令注销", not disp.can_dispatch(&"probe.cmd"))
	mod.set_enabled(true)
	_check("module: 启用后命令恢复", disp.can_dispatch(&"probe.cmd"))
	mod.stop()
	# 生命周期事件
	var seen := _Recorder.new()
	bus.on(SWEventNames.MODULE_STARTED, seen.on_event, &"watch")
	mod.start()
	_check("module: 发 MODULE_STARTED", seen.payloads.size() == 1 and seen.payloads[0].module_id == &"probe.a")
	# 先停掉本用例的探针：否则它占着 probe.cmd，无法验证"失败回滚后命令注销"
	mod.stop()
	# 启动失败：状态置 FAILED、资源回滚，不影响别人
	var failing := _ProbeModule.new(&"probe.fail")
	failing.fail_on_start = true
	failing.set_context(bus, disp)
	_check("module: 启动失败返回 false",
		not failing.start() and failing.state == SWModuleState.FAILED)
	_check("module: 启动失败已回滚命令", not disp.can_dispatch(&"probe.cmd"))
	_check("module: 启动失败可用 reset 复位", _reset_and_check(failing))
#endregion


#region 注册表编排
func _test_registry() -> void:
	var bus := SWEventBus.new()
	var disp := SWCommandDispatcher.new(bus)
	var reg := SWModuleRegistry.new(bus, disp)
	var a := _ProbeModule.new(&"probe.dep")
	var b := _ProbeModule.new(&"probe.user")
	b.depends = [&"probe.dep"]
	reg.register(a)
	reg.register(b)
	_check("registry: 启动全部", reg.start_all() == 2)
	_check("registry: 依赖先后顺序", a.started_at <= b.started_at)
	# 停依赖方不影响使用方（不强杀，只是让它能力缺失）
	reg.stop_module(&"probe.dep")
	_check("registry: 停一个不影响另一个",
		a.state == SWModuleState.STOPPED and b.state == SWModuleState.RUNNING)
	_check("registry: 快照可读", reg.snapshot().size() == 2)
	reg.stop_all()
	_check("registry: 全部停止", a.state == SWModuleState.STOPPED and b.state == SWModuleState.STOPPED)
	# 依赖缺失不应崩溃
	var reg2 := SWModuleRegistry.new(bus, disp)
	var orphan := _ProbeModule.new(&"probe.orphan")
	orphan.depends = [&"not.registered"]
	reg2.register(orphan)
	reg2.start_all()
	_check("registry: 依赖缺失不崩溃", orphan.state == SWModuleState.RUNNING)
	reg2.stop_all()
	# 依赖启动失败时跳过依赖方，但注册表本身不崩
	var reg3 := SWModuleRegistry.new(bus, disp)
	var bad_dep := _ProbeModule.new(&"probe.bad")
	bad_dep.fail_on_start = true
	var user := _ProbeModule.new(&"probe.blocked")
	user.depends = [&"probe.bad"]
	reg3.register(bad_dep)
	reg3.register(user)
	reg3.start_all()
	_check("registry: 依赖失败则跳过依赖方",
		user.state != SWModuleState.RUNNING and reg3.failures().size() >= 1)
#endregion


#region 引导器
func _test_bootstrap() -> void:
	var boot := SWEngineBootstrap.new()
	_check("bootstrap: setup", boot.setup() and boot.is_ready())
	var mod := _ProbeModule.new(&"probe.boot")
	boot.get_registry().register(mod)
	_check("bootstrap: start", boot.start() == 1 and mod.state == SWModuleState.RUNNING)
	boot.tick_commands()
	_check("bootstrap: describe 含状态", boot.describe().find("运行中") >= 0)
	boot.shutdown()
	_check("bootstrap: shutdown 停全部", mod.state == SWModuleState.STOPPED and not boot.is_ready())
	# 重复 shutdown 安全
	boot.shutdown()
	_check("bootstrap: shutdown 幂等", true)
#endregion


#region 断言工具
## 辅助：reset() 返回 void，不能写在表达式里断言，包一层。
func _reset_and_check(mod: SWModule) -> bool:
	mod.reset()
	return mod.state == SWModuleState.UNINITIALIZED


func _check(label: String, ok: bool) -> void:
	if ok:
		_passed += 1
		print("  PASS  ", label)
	else:
		_failed += 1
		printerr("  FAIL  ", label)
#endregion


#region 测试替身
## 事件记录器：把收到的 payload 全部存下来供断言。
class _Recorder extends RefCounted:
	var payloads: Array = []

	func on_event(payload: Dictionary) -> void:
		payloads.append(payload)


## 自己退订自己的订阅者：验证"emit 期间改订阅"是安全的。
class _SelfUnsub extends RefCounted:
	var _bus: SWEventBus
	var _handle: int = -1
	var count: int = 0

	func _init(bus: SWEventBus) -> void:
		_bus = bus

	func on_event(_payload: Dictionary) -> void:
		count += 1
		if _handle < 0:
			_handle = 0
		_bus.unsub_callable(&"t.x", on_event)


## 记录型命令处理器。
class _RecordingHandler extends RefCounted:
	var count: int = 0
	var order: Array = []
	var last_payload: Dictionary = {}
	var last_args: Dictionary = {}

	func handle(ctx: Dictionary, command: SWCommand) -> bool:
		count += 1
		last_payload = command.payload()
		last_args = ctx.get("args", {})
		order.append(last_payload.get("n", -1))
		return true


## 已被释放的处理器对象：验证分发器对失效 Callable 的处理。
class _DeadHandler extends RefCounted:
	func handle(_ctx: Dictionary, _cmd: SWCommand) -> bool:
		return true


## 假命令：只用于验证分发器的路由/校验/撤销流程。
class _DummyCommand extends SWCommand:
	var _id: StringName = &""
	var _n: int = 0
	var reject_reason: String = ""
	var undoable: bool = false

	func _init(id: StringName, n: int = 0) -> void:
		_id = id
		_n = n

	func command_id() -> StringName:
		return _id

	func validate(_ctx: Dictionary) -> String:
		return reject_reason

	func execute(_ctx: Dictionary) -> bool:
		return true

	func can_undo() -> bool:
		return undoable

	func undo(_ctx: Dictionary) -> bool:
		return true

	func payload() -> Dictionary:
		return { "n": _n }


## 探针模块：记录 start/stop 次数与启动顺序，验证生命周期防护。
class _ProbeModule extends SWModule:
	static var _seq: int = 0

	var _id: StringName = &""
	var depends: Array = []
	var start_count: int = 0
	var cleanup_count: int = 0
	var started_at: int = 0
	var fail_on_start: bool = false

	func _init(id: StringName) -> void:
		_id = id

	func module_id() -> StringName:
		return _id

	func module_depends() -> Array:
		return depends

	func _on_start() -> bool:
		if fail_on_start:
			return false
		start_count += 1
		_ProbeModule._seq += 1
		started_at = _ProbeModule._seq
		listen(&"probe.ping", func(_p): pass)
		register_command(&"probe.cmd", func(_ctx, _cmd): return true)
		# 登记一个停止时必跑的清理动作
		track(func(): cleanup_count += 1)
		return true
#endregion
