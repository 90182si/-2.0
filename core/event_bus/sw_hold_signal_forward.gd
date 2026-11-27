# ==============================================================================
# 文件：core/event_bus/sw_hold_signal_forward.gd
# 用途：**手持层信号转发表**——列出「哪些 SWHoldLayerSystem 信号要翻译成总线事件」。
#
# 依赖：无（纯常量表）。被 view/hold/sw_hold_layer.gd 与
#       domain/hold/modules/sw_hold_module.gd 共同 preload。
#
# 为什么单独成文件（而不是各写一份常量）：
#   转发这件事需要"发信号的一端"（图层）与"翻译事件的一端"（模块）行为一致：
#     - 图层据此决定 connect 哪些信号；
#     - 模块据此决定 match 里要覆盖哪些 case（也据此在非托管模式下自己连）。
#   两边各写一份字符串清单，早晚会漂移，而漂移的表现是"某个信号静默不转发"，
#   最难排查。所以把清单提成数据契约，加一个新信号只改这一个文件。
#
# ⚠ 加信号时的配套动作：
#   1) 在这里加一行；
#   2) 在 SWHoldModule._publish_signal 的 match 里加对应 case（否则会走
#      push_warning("未知的桥接键") —— 故意可见，不静默吞掉）；
#   3) 在 core/event_bus/sw_event_names.gd 里确认事件名已登记。
# ==============================================================================
class_name SWHoldSignalForward extends RefCounted

## 需要转发的系统信号名（与 SWHoldLayerSystem 的 signal 声明逐字一致）。
const LIST: Array[StringName] = [
	&"hold_idle_builds",
	&"hold_remove_builds",
	&"select_builds_by_rect",
	&"deselect_builds_by_rect",
	&"drag_started",
	&"drag_ended",
	&"place_drag_ended",
	&"erase_drag_ended",
	&"hover_build_changed",
	&"hold_cleared",
	&"hold_state_changed",
]
