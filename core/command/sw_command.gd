# ==============================================================================
# 文件：core/command/sw_command.gd
# 用途：命令对象基类。所有"改变状态的操作"都封装成命令子类，由命令分发器统一调度。
#
# 依赖：无（纯逻辑基类，不依赖场景树 / 事件总线 / 业务模块）
#
# 为什么要有命令对象（而不是直接函数调用）：
#   1. 可撤销：把"怎么做"和"怎么回退"成对写在一起，撤销逻辑不会散落各处。
#   2. 可排队 / 可调度：同一帧内的多次操作按顺序执行，避免操作交错导致状态错乱。
#   3. 可审计 / 可回放：命令是可序列化的意图（见 to_record），便于日志、回放、测试。
#   4. 解耦：发起方（HUD 按钮、快捷键、脚本）和目标模块之间不再直接引用，
#      只依赖"命令 ID + 参数"，由分发器路由到注册的处理器。
#
# 子类约定：
#   - 覆写 command_id()（返回 SWCommandIds 中的常量，用于路由与事件上报）
#   - 覆写 execute(ctx) -> bool
#   - 覆写 can_undo() / undo(ctx) 若需要撤销
#   - 覆写 validate(ctx) -> String 做前置校验（返回空串表示通过）
#   - 覆写 payload() 供日志
#
# ctx（执行上下文）约定：Dictionary，至少包含
#   { "event_bus": SWEventBus, "dispatcher": SWCommandDispatcher, "args": Dictionary }
#   args 是调用方传入的业务参数，由处理器自行解释。
# ==============================================================================
class_name SWCommand
extends RefCounted

## 命令唯一标识（StringName）。**必须**由子类覆写为 SWCommandIds 中的常量。
## 为什么用 StringName 而不是 class 类型做路由：StringName 可序列化、可入日志、
## 可跨进程传输，且让"外部注册处理器"成为可能（命令系统不必要知道所有命令类）。
func command_id() -> StringName:
	return &""


## 人类可读名称，用于日志与调试面板。默认取 command_id。
func display_name() -> String:
	return String(command_id())


## 前置校验：返回空串表示可以执行，非空为拒绝原因。
## 关键设计：**校验与执行分离**，让分发器能在真正执行前给出明确的拒绝原因，
## 并把"被拒绝"当作正常结果上报事件，而不是抛异常。
## @param _ctx 执行上下文（子类可用它访问当前世界状态快照 / 参数）
func validate(_ctx: Dictionary) -> String:
	return ""


## 执行命令。
## @param ctx 执行上下文，见文件头
## @return true = 成功；false = 失败（分发器会发 COMMAND_FAILED 事件）
##
## 注意：executor 内部不允许直接改其他模块的状态——应通过 ctx["event_bus"] 发事件，
## 或通过 ctx["dispatcher"] 再下发子命令。这是保证模块低耦合的红线。
func execute(_ctx: Dictionary) -> bool:
	push_error("[SWCommand] 未实现 execute(): %s" % command_id())
	return false


## 是否支持撤销。默认不支持（很多操作如"保存"本身不可逆）。
func can_undo() -> bool:
	return false


## 撤销上一次 execute 的副作用。
## 仅当 can_undo() 为 true 时由分发器调用。
## @return true = 撤销成功
func undo(_ctx: Dictionary) -> bool:
	return false


## 业务参数快照，用于日志 / 回放。
## 子类应返回可 JSON 化的 Dictionary（Vector2i 之类请转成数组）。
func payload() -> Dictionary:
	return {}


## 命令分类标签，供分发器做"同类互斥 / 批量合并"等扩展策略使用。
## 例如返回 &"build.edit"，分发器可配置"同一帧同标签只保留最后一条"。
func tag() -> StringName:
	return &""


## 调试字符串。
func _to_string() -> String:
	return "<SWCommand %s>" % display_name()