class_name SWCommandBase extends SWCommand

# ==========================================================================
# 「带参函数式命令」基类——改造既有系统的通用胶水
#
# 背景（为什么需要它）：
#   项目里四个重点模块（Build / Hold / Entity / RobotTick）合计有 400 多个
#   公开方法，且大量测试与场景脚本直接调它们。一次性把它们全部改写成
#   "一个命令一个类"既不现实，也会让既有回归基线失去可比性。
#
#   折中方案（本类）：命令对象**声明** `command_id` 与 `args`，执行时投递到
#   目标模块注册的处理器。这样：
#     - 外部（HUD / 快捷键 / 脚本 / 回放）从此只认"命令 ID + args"；
#     - 模块内部实现完全不必知道自己被谁调用；
#     - 需要撤销能力的命令，再派生一个真正持有快照的子类（见各模块 commands/）。
#
# 依赖：SWCommand（基类）。
#
# 注意：
#   - 本类**不实现 execute()**，它只是数据结构。真正的执行者是分发器：
#     分发器按 command_id 找到处理器并通过 ctx["args"] 把本对象的 args 递过去。
#   - `payload()` 返回 args 的**只读副本**：日志/回放会序列化它，让外部拿到引用
#     会诱导对方直接改参数，破坏"命令不可变"的前提。
# ==========================================================================

var _command_id: StringName = &""
var _display_name: String = ""
var _args: Dictionary = {}
var _tag: StringName = &""

## 构造一条命令。
## 入参 cmd_id：必须是 SWCommandIds 里的常量；
##      display：日志/UI 上显示的名字，留空则用 cmd_id；
##      args：递给处理器的参数表（见 SWCommandIds 每条的契约）；
##      tag：命令分类标签（如 &"ui" / &"hotkey" / &"replay"），用于统计与过滤。
func _init(cmd_id: StringName, display: String = "", args: Dictionary = {}, tag: StringName = &"") -> void:
	_command_id = cmd_id
	_display_name = display if not display.is_empty() else String(cmd_id)
	_args = args.duplicate()
	_tag = tag

func command_id() -> StringName:
	return _command_id

func display_name() -> String:
	return _display_name

func tag() -> StringName:
	return _tag

## 命令参数（副本）。处理器通过 ctx["args"] 拿到的是同一份内容的另一份拷贝。
func payload() -> Dictionary:
	return _args.duplicate()

## 可撤销性：函数式命令默认**不可撤销**——它只描述"做什么"，不持有"改之前是什么"。
## 需要撤销能力的操作，请派生真正带快照的子类覆写本方法与 undo()。
func can_undo() -> bool:
	return false

## 校验：默认放行。派生类可在这里做前置检查（例如必填参数缺失），
## 返回非空字符串 = 拒绝执行（分发器发 COMMAND_REJECTED，不会惊动处理器）。
func validate(_ctx: Dictionary) -> String:
	if _command_id == &"":
		return "命令 ID 为空"
	return ""

## 执行：函数式命令自身不执行，交给分发器路由到处理器。
func execute(_ctx: Dictionary) -> bool:
	# 正常情况下分发器根本不会调用到这里（它直接调处理器并传入 args），
	# 走到这里说明有人绕过分发器直接 execute()——那是最需要拦下的错误用法。
	push_error("[SWCommandBase] 命令 %s 必须经 SWCommandDispatcher 分发，不能直接 execute()" % _command_id)
	return false

func _to_string() -> String:
	return "SWCommandBase[%s args=%s]" % [_command_id, _args]
