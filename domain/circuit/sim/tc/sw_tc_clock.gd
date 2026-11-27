class_name SWTCClock extends RefCounted

# ==========================================================================
# TC 风格周期时钟（指南 §4.6 SimClock）。
#
# 时钟是**预排周期事件**，不是 sim_time += delta：每次沿事件被应用时，
# schedule_next() 把下一个沿排进堆（t + half_period），自我 perpetuating。
# 玩家拖频率滑块 = 改 half_period（标称 1 tick = 5ns：half_period=10 →
# 周期 20 tick = 100ns = 10MHz；half_period=100 → 1MHz）。
#
# 时钟挂在某根 net 上，作为该 net 的一个驱动（线与归并时读 _level）。
# 拿这根 net 当 clk 的 DFF 由 net.clk_dffs 自然触发 —— 不需要指南里
# clock.registers 那份名单（本项目寄存器可以拿任意 net 当 clk，含纹波接法）。
# ==========================================================================

var id: int = -1
var net_index: int = -1
var half_period: int = 10
var running: bool = true
var _level: int = 0
var next_edge: int = -1             # 下一个沿的仿真时刻（settle 的停止边界）


# 排下一个沿：翻电平 → 预排事件。由 SWTCSim 在沿事件应用时调用。
# 返回 [t, level] 供内核排事件（_level 在调度时即提交，与门 _last_out 同口径）。
func schedule_next(t: int) -> Array:
	if not running:
		return []
	_level = 1 - _level
	next_edge = t + half_period
	return [next_edge, _level]