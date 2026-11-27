# ==============================================================================
# 文件：core/runtime/sw_engine_bootstrap.gd
# 用途：引擎引导器。创建"基础设施"三件套（事件总线 / 命令分发器 / 模块注册表），
#       并把它们分发给所有模块。它是全局唯一的装配点（composition root）。
#
# 依赖：
#   - core/event_bus/sw_event_bus.gd
#   - core/command/sw_command_dispatcher.gd
#   - core/registry/sw_module_registry.gd
#   - core/lifecycle/sw_module.gd
#   - core/event_bus/sw_event_names.gd（发引导完成事件）
#   - 不依赖任何业务模块（业务模块由场景侧注册进来）
#
# 为什么需要它：
#   1. 消除"每个场景各自 new 一堆单例"的重复装配（原 SWRobotScene/SWLogicScene
#      的 _init 里都手写了 SWStyleTexture/SWSignalTexture/SWObjectPool 的创建）。
#   2. 让"谁依赖谁"变成显式代码而不是隐式约定：这里是唯一能看到全貌的地方。
#   3. 便于测试：测试可直接 new 一个 Bootstrap 并替换 event_bus，不进场景树。
#
# 使用方式：
#   var bootstrap := SWEngineBootstrap.new()
#   bootstrap.setup()                       # 创建基础设施
#   bootstrap.get_registry().register(mod)  # 场景侧注册自己的模块
#   bootstrap.start()                       # 启动全部
#   ...
#   bootstrap.shutdown()                    # 逆序停止并释放
# ==============================================================================
class_name SWEngineBootstrap
extends RefCounted

# 单帧命令排空预算（微秒）。与 SWCommandDispatcher.DEFAULT_DRAIN_BUDGET_USEC 同步，
# 单独留一个常量是为了让引导器可以按"当前是否低电量模式"调整。
const DEFAULT_COMMAND_BUDGET_USEC: int = 4000

var _event_bus: SWEventBus = null
var _dispatcher: SWCommandDispatcher = null
var _registry: SWModuleRegistry = null
var _ready: bool = false


## 创建基础设施。可重复调用（第二次直接返回，避免重复分配）。
## @param reuse_bus 可选：外部已有总线（测试注入假总线时用）
## @return true = 就绪
func setup(reuse_bus: SWEventBus = null) -> bool:
	if _ready:
		return true
	_event_bus = reuse_bus if reuse_bus != null else SWEventBus.new()
	_dispatcher = SWCommandDispatcher.new(_event_bus)
	_registry = SWModuleRegistry.new(_event_bus, _dispatcher)
	_ready = true
	return true


## 启动全部已注册模块。
## @return 成功启动的模块数
func start() -> int:
	if not _ready:
		setup()
	return _registry.start_all()


## 每帧驱动：排空命令队列。
## 场景的 _process 里调用（或由 SWRobotTick 的物理帧驱动，二选一，不要都调）。
## @return 本帧执行的命令数
func tick_commands(budget_usec: int = DEFAULT_COMMAND_BUDGET_USEC) -> int:
	if not _ready:
		return 0
	var n := _dispatcher.drain(budget_usec)
	_dispatcher.reset_stats()
	return n


## 关闭：逆序停止全部模块、清空队列与事件订阅。
## 幂等：重复调用安全。
func shutdown() -> void:
	if not _ready:
		return
	# 顺序：先断命令（防止停止过程中新命令进来打乱状态），再停模块，最后清总线
	_dispatcher.clear_queue()
	_registry.stop_all()
	_dispatcher.clear_history()
	_event_bus.clear()
	_ready = false


## 是否已就绪。
func is_ready() -> bool:
	return _ready


## 公开访问器（业务侧只允许读取，不应直接 new 这些基础设施）。
func get_event_bus() -> SWEventBus:
	return _event_bus


func get_dispatcher() -> SWCommandDispatcher:
	return _dispatcher


func get_registry() -> SWModuleRegistry:
	return _registry


## 调试：一行摘要，便于在崩溃日志里定位"当时谁活着"。
func describe() -> String:
	if not _ready:
		return "<SWEngineBootstrap 未初始化>"
	var parts := PackedStringArray()
	for row in _registry.snapshot():
		parts.append("%s=%s" % [row.id, row.state_label])
	return "SWEngineBootstrap[%s]" % ", ".join(parts)
