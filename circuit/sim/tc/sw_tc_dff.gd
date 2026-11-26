class_name SWTCDff extends RefCounted

# ==========================================================================
# TC 风格 D 触发器（指南 §4.5 SimDff）。
#
# 只在 clk net 的上升沿事件里被采样，绝不当「带延迟的门」逐拍求值。
# 沿处理两相提交（SWTCSim._on_rising_edge）：先全部采 D，再统一写 Q ——
# 同一沿内所有寄存器看到的都是沿到来那一刻的旧值，链上寄存器不会互相穿透。
#
# en/rst 是指南给的可选引脚；本项目网表寄存器只有 CLK/D（SWNetlist.set_reg_pins），
# 所以 en_net/rst_net 恒 -1，sample() 退化为「采 D」。保留字段是为了指南语义完整，
# 将来网表加了使能/复位引脚不用改内核。
#
# 与旧内核（SWSignalEvalCPU.evaluate）的口径差异：旧内核 D 读「拍前快照 _prev」，
# 新内核 D 读「沿事件应用那一刻的 net 稳态值」。只要沿间电路已收敛（settle），
# 两者逐位一致 —— 这正是 test_tc_parity 的对拍前提。clk 经组合门再到 D 的
# 假时序接法是旧内核的语义缺陷，指南要修的就是它，对拍电路不选这种接法。
# ==========================================================================

var id: int = -1                    # DFF 序号 = 内核 dffs 数组下标（按 dev 升序，与编译器 reg 序一致）
var dev: int = -1                   # 网表 dev 下标
var d_net: int = -1
var clk_net: int = -1
var q_net: int = -1
var en_net: int = -1
var rst_net: int = -1
var q: int = 0


# 沿时刻采样：rst=1 → 0；en=0 → 保持旧 Q；否则采 D。D 未连接按 0。
func sample(nets: Array) -> int:
	if rst_net >= 0 and nets[rst_net].value == 1:
		return 0
	if en_net >= 0 and nets[en_net].value == 0:
		return q
	if d_net < 0:
		return 0
	return nets[d_net].value