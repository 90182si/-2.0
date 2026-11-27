# ==============================================================================
# 文件：core/registry/sw_module_registry.gd
# 用途：模块注册表与生命周期编排器。统一管理所有模块的注册、启动、停止、查询。
#
# 依赖：
#   - core/lifecycle/sw_module.gd（模块基类）
#   - core/lifecycle/sw_module_state.gd（状态枚举）
#   - core/event_bus/sw_event_bus.gd 与 core/command/sw_command_dispatcher.gd（通过 register 时注入给模块）
#   - 不依赖任何具体业务模块
#
# 设计要点：
#   1. **单一权威**：场景/引导器不再手工把十几个系统 new 出来再连线，
#      而是把模块注册进来，由注册表按依赖顺序启动。
#   2. **启动失败不拖垮全局**：某个模块 start() 返回 false 时，注册表记录原因并
#      继续启动其余模块（依赖它的模块会被标记为"依赖未满足"而跳过，而不是崩）。
#      这正是"单个模块启停不影响其他模块"的落点。
#   3. **逆序停止**：启动按依赖拓扑序，停止按反序，保证"依赖方先死"。
#   4. **依赖声明可选**：module_depends() 返回空表示无依赖，模块彼此仍可独立存在。
#      依赖只在"必须对方先启动才能工作"时声明（例如 HUD 需要命令分发器已就绪）。
#
# 使用方式（典型）：
#   var reg := SWModuleRegistry.new(bus, dispatcher)
#   reg.register(build_module)
#   reg.register(hold_module)
#   reg.start_all()      # 按序启动，失败不影响其他
#   ...
#   reg.stop_all()       # 逆序停止
# ==============================================================================
class_name SWModuleRegistry
extends RefCounted

var _event_bus: SWEventBus = null
var _dispatcher: SWCommandDispatcher = null
# module_id -> SWModule
var _modules: Dictionary = {}
# 启动顺序记录（停止时反转）
var _started: Array = []
# 单个模块的启动失败原因：module_id -> String
var _failures: Dictionary = {}


func _init(event_bus: SWEventBus = null, dispatcher: SWCommandDispatcher = null) -> void:
	_event_bus = event_bus
	_dispatcher = dispatcher


## 注册一个模块（不启动）。重复注册同 ID 返回 false。
## @return true = 注册成功
func register(module: SWModule) -> bool:
	if module == null:
		push_error("[SWModuleRegistry] register: module 为 null")
		return false
	var mid := module.module_id()
	if mid == &"":
		push_error("[SWModuleRegistry] register: 模块未声明 module_id")
		return false
	if _modules.has(mid):
		push_warning("[SWModuleRegistry] register: 模块 %s 已注册，忽略" % mid)
		return false
	# 注入上下文：模块之后的 listen/register_command 都依赖它
	module.set_context(_event_bus, _dispatcher)
	_modules[mid] = module
	return true


## 注销模块（会先停止它）。用于"彻底移除某功能"。
func unregister(module_id: StringName) -> bool:
	if not _modules.has(module_id):
		return false
	var module: SWModule = _modules[module_id]
	module.stop()
	_modules.erase(module_id)
	_started.erase(module_id)
	_failures.erase(module_id)
	return true


## 按 ID 取模块（**仅**用于调试面板 / 测试断言；业务代码禁止用它跨模块调用，
## 那是"模块直接互相依赖"的变种，会破坏低耦合约束）。
func get_module(module_id: StringName) -> SWModule:
	return _modules.get(module_id, null)


## 是否已注册。
func has_module(module_id: StringName) -> bool:
	return _modules.has(module_id)


## 启动全部已注册模块。
## @return 启动成功的模块数量
##
## 算法：对每个未启动模块做深度优先的依赖启动（先启依赖再启自己）。
## 依赖缺失或依赖启动失败 → 本模块跳过并记入 _failures，但不抛异常。
func start_all() -> int:
	var ok := 0
	for mid in _modules.keys():
		if _start_one(mid, {}):
			ok += 1
	return ok


## 停止全部模块（逆序）。
func stop_all() -> void:
	for i in range(_started.size() - 1, -1, -1):
		var mid: StringName = _started[i]
		var module: SWModule = _modules.get(mid, null)
		if module != null:
			module.stop()
	_started.clear()


## 启动单个模块（含其依赖）。
## @return true = 处于运行中
func start_module(module_id: StringName) -> bool:
	return _start_one(module_id, {})


## 停止单个模块（**不**连带停止它的依赖方——依赖方会在下次使用时报"不可用"，
## 但不会崩溃。这是与"级联停止"的取舍：级联停止会导致一个模块停用引发大片功能消失，
## 反向更难排查）。
func stop_module(module_id: StringName) -> bool:
	var module: SWModule = _modules.get(module_id, null)
	if module == null:
		return false
	var ok := module.stop()
	_started.erase(module_id)
	return ok


## 一次性状态快照：Array[{ id, name, state, enabled }]，供调试面板显示。
func snapshot() -> Array:
	var out: Array = []
	for mid in _modules.keys():
		var m: SWModule = _modules[mid]
		out.append({
			"id": mid,
			"name": m.module_name(),
			"state": m.state,
			"state_label": m.state_label(),
			"enabled": m.enabled,
			"error": m.last_error(),
		})
	return out


## 启动失败的模块列表：Array[{ id, reason }]。
func failures() -> Array:
	var out: Array = []
	for mid in _failures.keys():
		out.append({ "id": mid, "reason": _failures[mid] })
	return out


#region 内部
## 深度优先启动。visiting 用于检测依赖环（A 依赖 B、B 依赖 A）——
## 环会让启动无限递归，必须在第一次遇到时就打断并告警。
func _start_one(module_id: StringName, visiting: Dictionary) -> bool:
	var module: SWModule = _modules.get(module_id, null)
	if module == null:
		_failures[module_id] = "未注册"
		return false
	if module.state == SWModuleState.RUNNING:
		return true
	if visiting.has(module_id):
		push_error("[SWModuleRegistry] 检测到依赖环: %s" % str(visiting.keys()))
		_failures[module_id] = "依赖环"
		return false
	visiting[module_id] = true
	for dep in module.module_depends():
		if not _modules.has(dep):
			# 依赖未注册：记录但不阻断——模块可能自己在 _on_start 里做兜底
			push_warning("[SWModuleRegistry] %s 依赖的 %s 未注册" % [module_id, dep])
			continue
		if not _start_one(dep, visiting):
			_failures[module_id] = "依赖 %s 启动失败" % dep
			visiting.erase(module_id)
			return false
	visiting.erase(module_id)
	var ok := module.start()
	if ok:
		if not _started.has(module_id):
			_started.append(module_id)
		_failures.erase(module_id)
	else:
		_failures[module_id] = module.last_error()
	return ok
#endregion
