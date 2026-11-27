# ==============================================================================
# 文件：core/event_bus/sw_build_signal_forward.gd
# 用途：**建筑层信号转发表**——列出「哪些 SWBuildLayerSystem 信号要翻译成总线事件」。
#
# 依赖：无（纯常量表）。被 view/build/sw_build_layer.gd 与
#       domain/build/modules/sw_build_module.gd 共同 preload。
#
# 为什么单独成文件：与 core/event_bus/sw_hold_signal_forward.gd 同理——信号一端
# （图层）负责 connect，翻译一端（模块）负责 match，两边共用一份清单才不会漂移。
#
# ⚠ 加信号时的配套动作：
#   1) 在这里加一行；
#   2) 在 SWBuildModule._publish_signal 的 match 里加对应 case；
#   3) 在 core/event_bus/sw_event_names.gd 里确认事件名已登记。
#
# ⚠ 注意方向：这里列的是**完成通知**类信号（发射 BUILD_PLACED / EDIT_BUILD_REQUESTED
# 之类）。建筑层**请求**（BUILD_PLACE / BUILD_REMOVE / ...）是从总线订阅进来的，
# 不走这张表——请求与完成用两组不同的事件名，是"不可能循环依赖"的结构保证。
# ==============================================================================
class_name SWBuildSignalForward extends RefCounted

## 需要转发的系统信号名（与 SWBuildLayerSystem 的 signal 声明逐字一致）。
const LIST: Array[StringName] = [
	# 左键点到接口元件：请求 HUD 打开名称编辑面板（转发为 CIRCUIT_PORT_EDIT_REQUESTED）
	&"edit_build_requested",
	# 开关/按钮的电平变了（不是结构改动，不打"电路已修改"标记）
	&"source_state_changed",
]
