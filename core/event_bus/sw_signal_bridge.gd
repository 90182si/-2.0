# ==============================================================================
# 文件：core/event_bus/sw_signal_bridge.gd
# 用途：把「Godot 系统信号」适配成「总线事件转发」的**唯一**工具函数。
#
# 依赖：无（纯函数 + Godot 基础类型）。
# 被谁用：view/hold/sw_hold_layer.gd、view/build/sw_build_layer.gd、
#          view/hud/sw_hud_layer.gd（托管模式下的图层转发），
#          domain/hold/modules/sw_hold_module.gd（非托管模式下的模块自连）。
#
# ------------------------------------------------------------------------------
# 为什么需要它（这是一个真实踩过的坑，务必读懂再动）：
#
#   Godot 的 `Callable.bind(x)` 把 x **追加在实参之后**，而不是插在指定位置。
#   于是下面这种"看起来对"的写法是**错的**：
#
#       system.connect(&"drag_started", Callable(self, "_forward").bind(&"drag_started"))
#       func _forward(a = null, b = null, c = null, key: StringName = &"") -> void
#
#   对 0 参数信号 drag_started()，实参是空的，键落在 a —— 碰巧能用；
#   对 1 参数信号 hover_build_changed(build)，实参是 (build)，键落在 b，key 恒为空；
#   对 2 参数以上信号，键落在第 3/4 位，key 同样恒为空。
#   结果就是"事件一个都不发"，而且是**静默**的（没有报错，match 落 default）。
#
#   本工具的做法：先读信号的实际 arity，再生成 arity 相同的适配闭包，
#   键由闭包捕获 —— 参数位置从此与信号签名严格一致，加信号也不会踩坑。
# ------------------------------------------------------------------------------
class_name SWSignalBridge extends RefCounted

## 为一个具体信号生成"键已固化"的转发 Callable。
##
## 参数：
##   source        —— 发出信号的对象（任意 Object，通常是某个 *LayerSystem）
##   signal_name   —— 信号名
##   sink          —— 接收翻译结果的可调用对象，签名约定 sink.call(key, a, b, c)；
##                    实际上它是模块的 `_publish_signal`（鸭子类型，故用 Callable）
## 返回：
##   Callable —— 可直接 connect 到 source 的 signal_name 上；参数个数与信号一致。
##
## 注意：
##   - 若 source 上找不到该信号，返回空 Callable（is_valid() == false），调用方应跳过。
##   - 最多适配 3 个参数（本项目所有业务信号都 ≤ 3 个实参）；更多参数走 3 参数分支并
##     丢弃多余实参，宁可少传也不要把实参位置搞错。
static func make(source: Object, signal_name: StringName, sink: Callable) -> Callable:
	if source == null or not source.has_signal(signal_name):
		return Callable()
	var arity := signal_arity(source, signal_name)
	match arity:
		0:
			return func() -> void: sink.call(signal_name)
		1:
			return func(a = null) -> void: sink.call(signal_name, a)
		2:
			return func(a = null, b = null) -> void: sink.call(signal_name, a, b)
		_:
			return func(a = null, b = null, c = null) -> void:
				sink.call(signal_name, a, b, c)


## 读信号声明的实参个数（找不到返回 0）。
static func signal_arity(source: Object, signal_name: StringName) -> int:
	if source == null:
		return 0
	for info: Dictionary in source.get_signal_list():
		if StringName(info.get("name", &"")) == signal_name:
			var decl: Array = info.get("args", [])
			return decl.size()
	return 0
