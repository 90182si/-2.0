# ==============================================================================
# 文件：core/contract/sw_i_input_handler.gd
# 用途：输入处理接口契约（图层/相机等需要接管鼠标键盘的模块实现它）。
#
# 依赖：无（仅 Godot 内置 InputEvent）
#
# 为什么单独抽出来：
#   现有代码里 view/base/sw_layer.gd 与 camera/sw_camera_2d.gd 各自调用
#   `layer_system.handle_input(event)`。这条隐式约定一旦被破坏（改名/改签名），
#   只有运行时才会炸。抽成契约后：
#     1. 哪个模块能收输入一目了然；
#     2. 测试可以对着契约写，而不依赖具体实现类名。
#
# 签名兼容性硬约束：
#   测试代码 test/circuit/test_robot_scene.gd:407/767、test_wire_drag_place.gd:313、
#   test_robot_clipboard.gd:274 直接调用 holdSystem.handle_input(event)。
#   因此**必须**保留 `handle_input(event: InputEvent) -> bool` 这个名字与签名。
#
# 返回值语义：true = 已消费（后续输入处理器不应再处理，用于实现"点击穿透"控制）。
# ==============================================================================
class_name SWIInputHandler
extends RefCounted


## 处理一个输入事件。
## @param _event 原始输入事件（InputEventMouseButton / InputEventKey / ...）
## @return true = 已消费
func handle_input(_event: InputEvent) -> bool:
	assert(false, "SWIInputHandler.handle_input 未实现")
	return false


## 输入优先级：数值大的先收到事件（同一帧内按优先级降序分发）。
## 例如"正在拖拽"的图层应临时提高优先级，吃掉后续事件。
func input_priority() -> int:
	return 0