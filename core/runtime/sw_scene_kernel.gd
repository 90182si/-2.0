class_name SWSceneKernel extends Node

# ==============================================================================
# 文件：core/runtime/sw_scene_kernel.gd
# 用途：**场景级装配根**（composition root）。挂在场景根节点下，持有引擎引导器
#       与系统管理器，并对外提供"注册模块 / 启停模块 / 每帧驱动"的稳定入口。
#
# 依赖：
#   - core/runtime/sw_engine_bootstrap.gd（事件总线 + 命令分发器 + 模块注册表）
#   - core/lifecycle/sw_module.gd（模块基类）
#   - core/system/sw_system_manager.gd（既有的帧驱动系统管理，未改造的旧系统仍走它）
#
# 为什么要有它（而不是让每个场景自己 new 一堆）：
#   1. 场景脚本（SWRobotScene / SWLogicScene / SWSplitScene）原先各自 _init 里手写
#      单例与系统装配，重复且容易漂移。装配逻辑收进这里，场景只剩"我要哪些模块"。
#   2. 子节点（如 SWRobotTick）需要拿到总线/分发器才能注册命令。让子节点向上
#      遍历父链找 `engine_kernel` 属性，比让场景 inject 每个子节点更不易漏。
#   3. 测试可以直接 new 一个 Kernel 加进树，不必实例化整个游戏场景。
#
# 关键约束：
#   - **场景节点自己 add_child(Kernel) 后立即调用 start()**，不能要求外部（测试）
#     先手动启动——测试都是 instantiate() + add_child() 后直接断言。
#   - 单个模块启停失败不得影响其他模块：启动由注册表逐个进行并各自记账。
# ==============================================================================

## 场景内核的固定节点名（便于 get_node 调试与日志定位）。
const NODE_NAME: StringName = &"SWSceneKernel"

## 会话状态表（只用于区分"场景树内部搬迁"与"真正退出"，见 _exit_tree）。
const SW_SESSION := preload("res://data/session/sw_session.gd")

## 引擎引导器（事件总线 / 命令分发器 / 模块注册表三件套）。
var bootstrap: SWEngineBootstrap = null
## 既有帧驱动系统管理器（未改造的旧 SWSystem 仍挂在这里跑）。
var system_manager: SWSystemManager = null

var _started: bool = false


func _ready() -> void:
	name = NODE_NAME
	# 延迟到场景就绪后再驱动是安全的：命令队列本来就是"下一帧执行"语义。
	set_process(true)
	set_physics_process(false)


## 创建基础设施（幂等）。
## @param reuse_bus 可选：外部已有事件总线（测试注入用）
## @return true = 就绪
func setup(reuse_bus: SWEventBus = null) -> bool:
	if bootstrap == null:
		bootstrap = SWEngineBootstrap.new()
	if system_manager == null:
		system_manager = SWSystemManager.new()
	return bootstrap.setup(reuse_bus)


## 注册一个业务模块（不启动）。可重复注册同一模块实例（第二次返回 false）。
## @return true = 注册成功
func register_module(module: SWModule) -> bool:
	if bootstrap == null:
		setup()
	return bootstrap.get_registry().register(module)


## 注销一个业务模块（先停止再摘除）。
func unregister_module(module: SWModule) -> bool:
	if bootstrap == null or module == null:
		return false
	return bootstrap.get_registry().unregister(module.module_id())


## 启动全部已注册模块（按依赖拓扑序，失败不打断其他模块）。
## @return 成功启动的模块数
func start() -> int:
	if bootstrap == null:
		setup()
	var n := bootstrap.start()
	_started = true
	return n


## 停止全部模块（逆序），并停掉系统管理器。幂等。
func stop() -> void:
	if not _started:
		return
	if bootstrap != null:
		bootstrap.shutdown()
	if system_manager != null:
		system_manager.clear()
	_started = false


## 是否已启动。
func is_started() -> bool:
	return _started


## 单独启停某个模块：用于调试面板 / 灰度开关。
## 语义：停止一个模块**不会**连带停止依赖它的模块（它们会在下次使用时被拒绝执行），
## 这样一次误点不会让整片功能消失。
func set_module_running(module_id: StringName, running: bool) -> bool:
	if bootstrap == null:
		return false
	var reg := bootstrap.get_registry()
	return reg.start_module(module_id) if running else reg.stop_module(module_id)


func get_event_bus() -> SWEventBus:
	return bootstrap.get_event_bus() if bootstrap != null else null


func get_dispatcher() -> SWCommandDispatcher:
	return bootstrap.get_dispatcher() if bootstrap != null else null


## 每帧驱动：排空命令队列。命令本身是"下一帧执行"语义，放在 _process 里最直观。
func _process(_delta: float) -> void:
	if bootstrap != null:
		bootstrap.tick_commands()


func _exit_tree() -> void:
	# 场景树内部搬迁（机器人场景进/出分屏壳）不是真退出：节点只是换了父节点，
	# 系统管理器和已启动的模块都要原地留着继续跑。
	#
	# 为什么必须在这里也判一次：SWRobotScene._exit_tree() 虽然已经靠
	# SESSION.relocating_scene 拦住了自己的清理，但**子节点的 _exit_tree 不受父节点影响**，
	# 内核作为场景的子节点照样会收到。若这里无条件 stop()，搬迁那一刻
	# system_manager.clear() 会把 _running 置 false 并清空全部系统，
	# 相机系统的 frame() 从此不再被调用 → flush_view_update() 永不执行 →
	# 中键拖动只累加 _view_pending 却推不动画面（表现为"要缩放一下才更新"）。
	# （内核对 SESSION 的依赖只用于这个判断，不引入反向依赖：SESSION 是纯数据表）
	if SW_SESSION.relocating_scene:
		return
	stop()


## 调试摘要：一行看清"当时谁活着"。
func describe() -> String:
	if bootstrap == null:
		return "<SWSceneKernel 未初始化>"
	return bootstrap.describe()
