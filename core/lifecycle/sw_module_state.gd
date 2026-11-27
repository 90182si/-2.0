# ==============================================================================
# 文件：core/lifecycle/sw_module_state.gd
# 用途：模块生命周期状态枚举 + 中文标签（调试面板 / 日志用）
#
# 依赖：无（纯枚举常量）
#
# 状态机（唯一合法迁移路径，违者由 SWModule 内部拒绝并告警）：
#
#   UNINITIALIZED --start()--> STARTING --> RUNNING
#        ^                        |            |
#        |                     (异常)        stop()
#        |                        v            v
#        +------- reset() ---- FAILED      STOPPING --> STOPPED
#                                                  |
#                                              start() （允许重启）
#                                                  v
#                                              STARTING
#
# 关键设计：STOPPED 与 UNINITIALIZED 是两个不同状态。
#   - UNINITIALIZED 表示"从未创建过内部资源"，start() 需要完整初始化；
#   - STOPPED 表示"曾经运行过、资源已释放"，start() 走的是重建路径。
#   分开是为了让 stop() 之后再次 start() 有明确语义（可重启），
#   也避免"停止后再停止"这类误用被当成"未初始化"。
# ==============================================================================
class_name SWModuleState
extends RefCounted

## 未初始化：模块对象已创建，但未分配资源、未订阅事件。
const UNINITIALIZED := 0
## 启动中：正在注册监听/申请资源，尚未完成。此阶段收到命令应按"未就绪"拒绝。
const STARTING := 1
## 运行中：可正常接收事件与命令。
const RUNNING := 2
## 停止中：正在取消监听/释放资源。
const STOPPING := 3
## 已停止：资源已释放，可被再次 start()。
const STOPPED := 4
## 启动失败：初始化过程中出错，需 reset() 后重试。
const FAILED := 5


## 状态 -> 中文标签。集中在这里而不是散落在各处 sprintf，
## 保证调试面板、日志、文档说的是同一套说法。
static func label(state: int) -> String:
	match state:
		UNINITIALIZED: return "未初始化"
		STARTING: return "启动中"
		RUNNING: return "运行中"
		STOPPING: return "停止中"
		STOPPED: return "已停止"
		FAILED: return "启动失败"
		_: return "未知(%d)" % state


## 是否处于"可以接收命令/事件"的状态。
static func is_active(state: int) -> bool:
	return state == RUNNING


## 是否处于"需要清理资源"的状态（stop() 是否真的有事可做）。
static func needs_cleanup(state: int) -> bool:
	return state == RUNNING or state == STARTING or state == FAILED


## 是否已进入终态（不会再自行变化，需要外部动作才能离开）。
## 用途：注册表在启动失败后判断"这个模块是否还需要人工重试"。
static func is_terminal(state: int) -> bool:
	return state == STOPPED or state == FAILED
