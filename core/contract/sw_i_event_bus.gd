# ==============================================================================
# 文件：core/contract/sw_i_event_bus.gd
# 用途：事件总线接口契约（面向接口设计的落点之一）
#
# 依赖：无
#
# 为什么有了 SWEventBus 还要这个：
#   1. 契约先行：模块只应依赖"能 on/unsub/emit 的东西"，而不是具体实现。
#      这样测试可以塞一个记录用的假总线，运行时可以不换一行代码换成"带日志的总线"。
#   2. 自检：SWEventBus 在 _init 里用 klass_implements 校验自己符合契约，
#      避免"改了实现忘记改契约"导致文档与代码脱节。
#
# GDScript 的接口约定：
#   抽象方法用 `assert(false)` 占位；子类（实现方）必须全部覆写，
#   否则调用到未覆写的方法会立即报错，属于"快速失败"。
#   注意：GDScript 没有从"接口类"继承的实现方式，实现方**不要** extends 本文件，
#   只需方法签名一致即可（鸭子类型 + klass_implements 双重保障）。
# ==============================================================================
class_name SWIEventBus
extends RefCounted


## 订阅事件。
## @return 订阅句柄；失败返回 -1
func on(_topic: StringName, _callable: Callable, _owner: StringName = &"", _filter: Callable = Callable()) -> int:
	assert(false, "SWIEventBus.on 未实现")
	return -1


## 按句柄退订。
func unsub(_handle: int) -> bool:
	assert(false, "SWIEventBus.unsub 未实现")
	return false


## 按 owner 批量退订。
func unsub_all(_owner: StringName) -> int:
	assert(false, "SWIEventBus.unsub_all 未实现")
	return 0


## 发布事件。
func emit(_topic: StringName, _payload: Dictionary = {}) -> int:
	assert(false, "SWIEventBus.emit 未实现")
	return 0


## 查询有效订阅者数量。
func count_listeners(_topic: StringName) -> int:
	assert(false, "SWIEventBus.count_listeners 未实现")
	return 0


## 清空全部订阅。
func clear() -> void:
	assert(false, "SWIEventBus.clear 未实现")