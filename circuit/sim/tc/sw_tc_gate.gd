class_name SWTCGate extends RefCounted

# ==========================================================================
# TC 风格组合门（指南 §4.4 SimGate）。
#
# 本项目网表只有两种组合元件：DEV_NOT / DEV_AND（SWNetlist），所以 kind
# 只取 KIND_NOT / KIND_AND。指南里的 NAND/OR/XOR 是通用示例，不落地。
#
# delay 单位 = tick（整数仿真时间）。标称：1 tick = 5ns（指南 §3），
# 门默认 delay=1。输出变化不立即写回 net，而是排 t+delay 的未来事件。
#
# _last_out = 最近一次「已调度」的输出值（调度时即更新，指南 §4.4 伪代码），
# 不是 net 上的稳态值 —— 多驱动线与归并时读的就是它。-1 = 还没求值过（上电哨兵）。
# 「输出没变就 return」是性能第一道闸（指南 §4.4 / §9）。
# ==========================================================================

const KIND_NOT: int = 0
const KIND_AND: int = 1

var id: int = -1                    # 门序号 = 内核 gates 数组下标
var dev: int = -1                   # 网表 dev 下标（排障 / 高亮用）
var kind: int = KIND_AND
var delay: int = 1
var in_nets: PackedInt32Array = PackedInt32Array()   # 输入 net 下标（按引脚 dir 序，与编译器同）
var out_net: int = -1               # 输出 net 下标
var _last_out: int = -1


# 读输入 net 的稳态值求值。NOT 取首个输入；AND = 全部输入相与（空输入 = 0，
# 与 SWSignalEvalCPU 的「空驱动 AND 恒 0」同口径）。
func eval(nets: Array) -> int:
	if kind == KIND_NOT:
		if in_nets.is_empty():
			return 1
		return 1 - nets[in_nets[0]].value
	var v: int = 1
	if in_nets.is_empty():
		return 0
	for ni in in_nets:
		v = v & nets[ni].value
		if v == 0:
			break
	return v