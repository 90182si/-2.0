# ==============================================================================
# 文件：core/lifecycle/sw_module_ids.gd
# 用途：模块 ID 常量集中定义（模块注册表、事件 owner、命令 handler owner 都靠它）
#
# 依赖：无（纯常量）
#
# 命名格式：<领域>.<模块名>，全小写 + 下划线，用点号表示所属领域。
#
# 为什么集中：
#   模块 ID 被"事件订阅的 owner""命令处理器的 owner""注册表的 key"三处使用。
#   如果各写字符串，模块改名时必然漏改，导致 stop() 时取消不掉自己注册的东西——
#   这正是"模块启停互相影响"的典型成因。集中成常量后改名有编译期保护。
# ==============================================================================
class_name SWModuleIds
extends RefCounted

# core 层
const EVENT_BUS := &"core.event_bus"
const COMMAND_DISPATCHER := &"core.command_dispatcher"
const MODULE_REGISTRY := &"core.module_registry"
const SYSTEM_MANAGER := &"core.system_manager"

# 业务层
const BUILD_LAYER := &"layer.build"
const HOLD_LAYER := &"layer.hold"
const MAP_LAYER := &"layer.map"
const HUD_LAYER := &"layer.hud"
const ENTITY_LAYER := &"layer.entity"
const CAMERA := &"view.camera"
const ROBOT_TICK := &"entity.robot_tick"
const SAVE := &"data.save"
const CIRCUIT := &"domain.circuit"

# 输出口径说明（写给将来加模块的人）：
#   上层业务模块（VIEW/HUD 等）如果需要"在某些模块运行起来之后才生效"，就覆盖
#   SWModule.module_depends() 声明依赖；**不要**在模块内部互相 new / 互相 call。
#   存在依赖时，注册表会按拓扑序启动、逆序停止，单个模块 stop() 不会级联停依赖方
#   （联动的决策权留给调用方，见 SWSceneKernel.set_module_running 的注释）。
