class_name SWTCNet extends RefCounted

# ==========================================================================
# TC 风格线网（指南 §4.2 SimNet）。
#
# value = 当前稳态值（渲染 / 读输出都读它）。
# 本项目电气语义沿用既有定案：线与（net = AND 全部驱动），浮空 = 下拉 0，
# 不引入 X/Z 态（指南 §7 的可选项里只取「线与 / 浮空」最小集，且与
# SWSignalEvalCPU 的空驱动 AND=0 完全同口径，保证新旧对拍零差异）。
#
# 驱动按类别分开存（下标都是内核数组下标，setup 时按 dev 升序追加，天然有序）：
#   driver_srcs   → SWTCSim.src_levels[i]
#   driver_gates  → gates[i]._last_out（调度时即提交，见指南 §4.4）
#   driver_dffs   → dffs[i].q
#   driver_clocks → clocks[i]._level
# 单驱动直接透传，多驱动才做 AND 归并（指南 §7「省一次函数调用」）。
#
# 惯性延迟：每 net 只有一个 pending 槽。新事件覆盖旧事件（旧堆条目靠
# pending_seq 失配被惰性跳过）。规则见 SWTCSim._schedule_net。
# ==========================================================================

var id: int = -1                    # 网表里的 netId（存档 / 排障用）
var value: int = 0                  # 当前稳态值 0/1

var driver_srcs: PackedInt32Array = PackedInt32Array()
var driver_gates: PackedInt32Array = PackedInt32Array()
var driver_dffs: PackedInt32Array = PackedInt32Array()
var driver_clocks: PackedInt32Array = PackedInt32Array()

var fanout_gates: PackedInt32Array = PackedInt32Array()   # 以本网为输入的门（升序）
var clk_dffs: PackedInt32Array = PackedInt32Array()       # 拿本网当 clk 的 DFF（升序）
var clock_index: int = -1           # 本网上挂的周期时钟（-1 = 无）

var pending_time: int = -1
var pending_value: int = -1
var pending_seq: int = -1

# 振荡观测（指南 §6：环振是合法时钟源，不能禁环，只能观测 + 标红）
var flip_count: int = 0
var last_flip_time: int = -1
var prev_flip_time: int = -1


func has_pending() -> bool:
	return pending_time >= 0


func clear_pending() -> void:
	pending_time = -1
	pending_value = -1
	pending_seq = -1


func driver_count() -> int:
	return driver_srcs.size() + driver_gates.size() + driver_dffs.size() + driver_clocks.size()


# 翻转记录：prev/last 两次翻转时差 ×2 = 振荡周期（tick），Phase C 换算 MHz 用
func record_flip(t: int) -> void:
	flip_count += 1
	prev_flip_time = last_flip_time
	last_flip_time = t


func osc_period() -> int:
	if prev_flip_time < 0 or last_flip_time < 0:
		return -1
	return (last_flip_time - prev_flip_time) * 2