# ==============================================================================
# 文件：core/contract/sw_i_module.gd
# 用途：模块生命周期接口契约。
#
# 依赖：
#   - core/lifecycle/sw_module_state.gd（状态常量）
#
# 契约内容（最小可启停单元）：
#   set_context(bus, dispatcher) -> void
#   module_id() -> StringName
#   start() -> bool
#   stop() -> bool
#   state 属性（SWModuleState 常量之一）
#
# 说明：SWModule 基类已实现该契约并额外提供资源回收、重入防护等能力，
# 业务模块**应继承 SWModule 而不是直接实现本契约**——契约存在的意义是：
#   1. 写单元测试时可以对"任何实现了契约的东西"做启停验证；
#   2. 将来若出现非 RefCounted 的模块（如 Node 版），也能被注册表管理；
#   3. 文档里"模块必须实现什么"有唯一出处。
# ==============================================================================
class_name SWIModule
extends RefCounted

## 注入运行上下文（事件总线 + 命令分发器）。
func set_context(_event_bus: SWEventBus, _dispatcher: SWCommandDispatcher) -> void:
	assert(false, "SWIModule.set_context 未实现")

## 模块唯一 ID。
func module_id() -> StringName:
	assert(false, "SWIModule.module_id 未实现")
	return &""

## 启动。要求幂等：已在运行时返回 true。
func start() -> bool:
	assert(false, "SWIModule.start 未实现")
	return false

## 停止。要求幂等：未运行时返回 true。
func stop() -> bool:
	assert(false, "SWIModule.stop 未实现")
	return false

## 当前状态（SWModuleState 常量）。
func state() -> int:
	assert(false, "SWIModule.state 未实现")
	return SWModuleState.UNINITIALIZED
