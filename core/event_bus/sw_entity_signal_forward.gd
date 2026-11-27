# ==============================================================================
# 文件：core/event_bus/sw_entity_signal_forward.gd
# 用途：**实体层信号转发表**——列出「哪些 SWEntityLayerSystem 信号要翻译成总线事件」。
#
# 依赖：无（纯常量表）。被 view/entity/sw_entity_layer.gd 与
#       entity/modules/sw_entity_module.gd 共同 preload。
#
# 为什么单独成文件：与 sw_hold_signal_forward.gd / sw_build_signal_forward.gd /
# sw_hud_signal_forward.gd 同一套机制——信号一端负责 connect，翻译一端负责 match，
# 两边共用一份清单才不会漂移。
#
# ⚠ 加信号时的配套动作：
#   1) 在这里加一行；
#   2) 在 SWEntityModule._publish_signal 的 match 里加对应 case；
#   3) 在 core/event_bus/sw_event_names.gd 里登记事件名。
#
# ⚠ 方向说明：这里列的全是**完成通知**（选中变了、增删完了）。
# 实体层接收的"请求"（放置/擦除/绑定）是从总线订阅进来的，不走这张表。
# ==============================================================================
class_name SWEntitySignalForward extends RefCounted

## 需要转发的系统信号名（与 SWEntityLayerSystem 的 signal 声明逐字一致）。
const LIST: Array[StringName] = [
	# 单选了某一台 → ENTITY_SELECTED{entity}
	&"entity_selected",
	# 选中被清空 → ENTITY_SELECTION_CLEARED{}
	&"selection_cleared",
	# 框选得到多台 → ENTITY_SELECTION_MULTI_CHANGED{entities}
	&"selection_multi_changed",
	# 实体增删完成 → ENTITY_LIST_CHANGED{count}
	&"entities_changed",
]
