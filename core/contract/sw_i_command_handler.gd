# ==============================================================================
# 文件：core/contract/sw_i_command_handler.gd
# 用途：命令处理器接口契约。
#
# 依赖：
#   - core/command/sw_command.gd（命令基类，仅作为参数类型）
#
# 契约内容：一个"能处理命令"的东西必须提供
#   handle_command(ctx: Dictionary, command: SWCommand) -> bool
# 分发器注册时接受的是裸 Callable，本契约的作用是：
#   1. 给"注册处"一个统一的写法（SWModule.register_command 内部就是把它包成 Callable）；
#   2. 让 IDE/阅读者一眼看出处理器签名，不需要去翻分发器实现。
#
# 返回值约定（很重要）：
#   true  = 命令已被处理并生效
#   false = 未生效（分发器会发 COMMAND_FAILED 事件，撤销栈不入栈）
#   处理器**不应**抛异常；遇到非法参数请返回 false 并通过事件上报原因。
# ==============================================================================
class_name SWICommandHandler
extends RefCounted


## 处理一条命令。
## @param _ctx     执行上下文 { event_bus, dispatcher, args }
## @param _command 命令对象（可读 payload() 做参数解释）
## @return true = 成功
func handle_command(_ctx: Dictionary, _command: SWCommand) -> bool:
	assert(false, "SWICommandHandler.handle_command 未实现")
	return false


## 本处理器负责的命令 ID 列表。用于自检：
## 分发器注册时可以核对"注册的 ID 确实在这个列表里"，防止挂错处理器。
func handled_command_ids() -> Array:
	return []