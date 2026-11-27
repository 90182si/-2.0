# ==============================================================================
# 文件：core/event_bus/sw_hud_signal_forward.gd
# 用途：**HUD 层信号转发表**——列出「哪些 SWHudLayerSystem 信号要翻译成总线事件」。
#
# 依赖：无（纯常量表）。被 view/hud/sw_hud_layer.gd 与
#       domain/hud/modules/sw_hud_module.gd 共同 preload。
#
# 为什么单独成文件：与 core/event_bus/sw_hold_signal_forward.gd、sw_build_signal_forward.gd
# 同理——信号一端（图层）负责 connect，翻译一端（模块）负责 match，两边共用一份
# 清单才不会漂移。
#
# ⚠ 加信号时的配套动作：
#   1) 在这里加一行；
#   2) 在 SWHudModule 里加同名 SIG_* 常量并登记进 _BRIDGE_SIGNALS；
#   3) 在 SWHudModule._publish_signal 的 match 里加对应 case；
#   4) 在 core/event_bus/sw_event_names.gd 里登记事件名。
#
# ⚠ 注意方向：这里列的全是**玩家意图**类信号（HUD 只负责"玩家想干什么"）。
# 反过来"让 HUD 显示什么"是命令（HUD_SET_EXPR_ENABLED / HUD_SHOW_IO_NAME_PANEL /
# HUD_REFRESH_EXPR），由外部经分发器下发。意图走事件、显示走命令，
# 两条方向不重叠，结构上不可能形成 HUD ↔ 其它模块的循环依赖。
# ==============================================================================
class_name SWHudSignalForward extends RefCounted

## 需要转发的系统信号名（与 SWHudLayerSystem 的 signal 声明逐字一致）。
const LIST: Array[StringName] = [
	# 玩家在工具栏点了某个建筑工具 → HUD_TOOL_SELECTED
	&"tool_selected",
	# 玩家点了存档按钮 → HUD_SAVE_REQUESTED
	&"save_requested",
	# 玩家点了读档按钮 → HUD_LOAD_REQUESTED
	&"load_requested",
	# 玩家在接口面板提交了改名 → HUD_IO_NAME_SUBMITTED
	&"io_name_changed",
	# 玩家在接口面板点了端口旋转 → HUD_IO_ROTATE_REQUESTED
	&"io_rotate_requested",
]
