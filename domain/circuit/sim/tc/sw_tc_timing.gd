class_name SWTCTiming extends RefCounted

# ==========================================================================
# TC 风格时序分析器（指南 §8）。对 SWTCSim 的拓扑做静态分析，不跑仿真：
#
# 1) longest_path_to_registers：以 net 下标记忆化 DFS，只沿组合门走，
#    遇到寄存器 D 脚终止并记录；遇到寄存器 Q 脚（线与合并到 Q net 的罕见
#    接法）按寄存器边界停止。D 脚所在 net 若还有别的扇出，路径可以继续穿过
#    它走到更远的 D —— 最长路径取所有分支的最大值（标准 STA 口径）。
# 2) 建立时间校验：path_delay ≤ clock.period（周期 = 2×half_period）。
#    三档：绿（余量 ≥2）/ 黄（余量 <2）/ 红（超周期，报超出量）。
#    外部时钟（clk net 无内部 clock）period=-1，标 "external" 不判档。
#    裸输入→D 的路径单独报（指南附录 A：10MHz 下裸 K 输入要建立时间违例，
#    提示加输入寄存器）。
# 3) 环振频率：DFS 检出的组合环，环内门延迟和 D → f_mhz = 1000/(2·D·5)
#    （指南 §8.3 / 附录 B：1 tick = 5ns）。环不在寄存器约束内，单独提示。
#
# 确定性：所有遍历按 net/gate/dff 下标升序；记忆化 + DFS 栈染色检环。
# ==========================================================================

const TICK_NS: float = 5.0        # 指南 §3 标称：1 delay = 5ns

var sim = null                    # SWTCSim（只读拓扑）

# 记忆化 DFS 状态
var memo: PackedInt32Array = PackedInt32Array()       # 每 net 的最长组合延迟
var next_gate: PackedInt32Array = PackedInt32Array()  # 每 net 最优扇出门（-1 无）
var _color: PackedInt32Array = PackedInt32Array()     # 0 未访 / 1 栈中 / 2 完成
var _stack_nets: Array = []
var _stack_gates: Array = []      # 进入该 net 的门（根为 -1）

var d_net_map: Dictionary = {}    # net 下标 -> Array[dff 下标]（D 脚终点）
var q_set: Dictionary = {}        # net 下标 -> true（Q 脚边界）

var cycles: Array = []            # [{nets:[ni], gates:[gi], delay:int}]
var reg_paths: Array = []         # 每 DFF：{dff, from_net, to_net, to_dff, delay, gates, nodes}
var input_paths: Array = []       # 每源：{src, from_net, to_net, to_dff, delay, gates, nodes}
var _analyzed: bool = false


# 主入口：分析并返回摘要（指南 §8.1 返回形状 + 扩展）。
func analyze(s) -> Dictionary:
	sim = s
	var net_n: int = sim.nets.size()
	memo = PackedInt32Array()
	memo.resize(net_n)
	next_gate = PackedInt32Array()
	next_gate.resize(net_n)
	next_gate.fill(-1)
	_color = PackedInt32Array()
	_color.resize(net_n)
	_stack_nets = []
	_stack_gates = []
	d_net_map = {}
	q_set = {}
	cycles = []
	reg_paths = []
	input_paths = []
	for di in sim.dffs.size():
		var f = sim.dffs[di]
		if f.d_net >= 0:
			if not d_net_map.has(f.d_net):
				d_net_map[f.d_net] = []
			d_net_map[f.d_net].append(di)
		if f.q_net >= 0:
			q_set[f.q_net] = true
	# 全 net 记忆化（升序，确定性）；环在 DFS 中检出
	for ni in net_n:
		_dist(ni, -1)
	# 寄存器 Q 起点
	for di in sim.dffs.size():
		var f = sim.dffs[di]
		if f.q_net < 0:
			reg_paths.append({"dff": di, "from_net": -1, "to_net": -1, "to_dff": -1,
					"delay": 0, "gates": [], "nodes": []})
			continue
		reg_paths.append(_path_from(f.q_net, di, -1))
	# 裸输入起点（源输出 net）
	for si in sim.src_devs.size():
		var best: Dictionary = {}
		for ni in sim.src_out_nets[si]:
			var p: Dictionary = _path_from(ni, -1, si)
			if best.is_empty() or int(p["delay"]) > int(best["delay"]):
				best = p
		if best.is_empty():
			best = {"src": si, "from_net": -1, "to_net": -1, "to_dff": -1,
					"delay": 0, "gates": [], "nodes": []}
		input_paths.append(best)
	_analyzed = true
	var worst: Dictionary = {}
	for p in reg_paths:
		if worst.is_empty() or int(p["delay"]) > int(worst["delay"]):
			worst = p
	var worst_in: Dictionary = {}
	for p in input_paths:
		if worst_in.is_empty() or int(p["delay"]) > int(worst_in["delay"]):
			worst_in = p
	return {
		"path_delay": int(worst.get("delay", 0)),
		"from": int(worst.get("dff", -1)),
		"to": int(worst.get("to_dff", -1)),
		"nodes": worst.get("nodes", []),
		"gates": worst.get("gates", []),
		"input_path_delay": int(worst_in.get("delay", 0)),
		"input_from": int(worst_in.get("src", -1)),
		"input_to": int(worst_in.get("to_dff", -1)),
		"cycle": not cycles.is_empty(),
		"cycles": cycles,
		"reg_paths": reg_paths,
		"input_paths": input_paths,
	}


# net ni 起（不含 ni 自身作为终点的 0 延迟候选）的最长组合门延迟。
# D 脚终点：0 候选 + 继续扇出（同一 net 可能再到更远的 D）。
# Q 脚边界：停止（寄存器隔断组合路径）。
func _dist(ni: int, via_gi: int) -> int:
	if _color[ni] == 2:
		return memo[ni]
	if _color[ni] == 1:
		_record_cycle(ni, via_gi)
		return 0
	_color[ni] = 1
	_stack_nets.append(ni)
	_stack_gates.append(via_gi)
	var best: int = 0
	var best_g: int = -1
	if d_net_map.has(ni):
		best = 0                    # 路径可以就此终止在 D 脚
	if not q_set.has(ni):
		var fo: PackedInt32Array = sim.nets[ni].fanout_gates
		for gi in fo:
			var g = sim.gates[gi]
			for out_ni in sim.gate_out_nets[gi]:
				var d: int = g.delay + _dist(out_ni, gi)
				if d > best:
					best = d
					best_g = gi
	_color[ni] = 2
	_stack_nets.pop_back()
	_stack_gates.pop_back()
	memo[ni] = best
	next_gate[ni] = best_g
	return best


func _record_cycle(ni: int, closing_gi: int) -> void:
	var pos: int = _stack_nets.find(ni)
	if pos < 0:
		return
	var cn: Array = []
	var cg: Array = []
	var delay: int = 0
	# 环 = 栈上 ni..顶 的 net；闭合边 closing_gi 从栈顶 net 回到 ni，
	# 替换 ni 自身的「外部进入门」（栈 pos 处的 via 不属于环）。
	cg.append(closing_gi)
	if closing_gi >= 0:
		delay += sim.gates[closing_gi].delay
	for k in range(pos, _stack_nets.size()):
		cn.append(_stack_nets[k])
		if k > pos:
			var gi: int = _stack_gates[k]
			cg.append(gi)
			if gi >= 0:
				delay += sim.gates[gi].delay
	# 去重：同一组 net 的环只记一次
	cn.sort()
	for c in cycles:
		var prev: Array = c["nets"].duplicate()
		prev.sort()
		if prev == cn:
			return
	cycles.append({"nets": cn, "gates": cg, "delay": delay})


# 从起点 net 展开最长路径（起点自身可能是 D 脚 = 0 延迟直达）。
func _path_from(start_ni: int, di: int, si: int) -> Dictionary:
	var best: int = 0
	var best_g: int = -1
	if d_net_map.has(start_ni):
		best = 0                    # Q 直连 D（移位寄存器）：0 延迟
	var fo: PackedInt32Array = sim.nets[start_ni].fanout_gates
	for gi in fo:
		var g = sim.gates[gi]
		for out_ni in sim.gate_out_nets[gi]:
			var d: int = g.delay + memo[out_ni]
			if d > best:
				best = d
				best_g = gi
	var nodes: Array = [start_ni]
	var gs: Array = []
	var ni: int = start_ni
	var gi2: int = best_g
	while gi2 >= 0:
		var g2 = sim.gates[gi2]
		gs.append(gi2)
		var best_out: int = -1
		var best_d: int = -1
		for out_ni in sim.gate_out_nets[gi2]:
			var d2: int = g2.delay + memo[out_ni]
			if d2 > best_d:
				best_d = d2
				best_out = out_ni
		ni = best_out
		nodes.append(ni)
		gi2 = next_gate[ni]
	var to_dff: int = -1
	if d_net_map.has(ni):
		to_dff = int(d_net_map[ni][0])
	return {"dff": di, "src": si, "from_net": start_ni, "to_net": ni,
			"to_dff": to_dff, "delay": best, "gates": gs, "nodes": nodes}


# 建立时间校验（指南 §8.2）。period>=0 时统一用给定周期；否则按各 DFF
# clk net 上的内部时钟反算（2×half_period），无内部时钟标 external。
# 返回 {entries:[{dff, delay, period, margin, status, overshoot}],
#       input_entries:[...], worst_status, violations:[...]}
func setup_report(period: int = -1) -> Dictionary:
	assert(_analyzed, "先 analyze() 再 setup_report()")
	var entries: Array = []
	var violations: Array = []
	var worst_status: String = "green"
	for p in reg_paths:
		var e: Dictionary = _entry(p, period)
		entries.append(e)
		if e["status"] == "red":
			violations.append(e)
			worst_status = "red"
		elif e["status"] == "yellow" and worst_status != "red":
			worst_status = "yellow"
	var input_entries: Array = []
	for p in input_paths:
		var e2: Dictionary = _entry(p, period)
		e2["bare_input"] = true
		input_entries.append(e2)
		if e2["status"] == "red":
			violations.append(e2)
			worst_status = "red"
		elif e2["status"] == "yellow" and worst_status != "red":
			worst_status = "yellow"
	return {"entries": entries, "input_entries": input_entries,
			"worst_status": worst_status, "violations": violations}


func _entry(p: Dictionary, period: int) -> Dictionary:
	var per: int = period
	if per < 0:
		per = _period_of_path(p)
	var delay: int = int(p["delay"])
	var status: String
	var margin: int = 0
	var overshoot: int = 0
	if per < 0:
		status = "external"
	else:
		margin = per - delay
		if margin < 0:
			status = "red"
			overshoot = -margin
		elif margin < 2:
			status = "yellow"
		else:
			status = "green"
	return {"dff": int(p.get("dff", -1)), "src": int(p.get("src", -1)),
			"delay": delay, "period": per, "margin": margin,
			"status": status, "overshoot": overshoot,
			"to_dff": int(p.get("to_dff", -1)), "nodes": p.get("nodes", [])}


# 路径终点的 DFF 的 clk net 上的内部时钟周期；外部驱动返回 -1。
func _period_of_path(p: Dictionary) -> int:
	var to_di: int = int(p.get("to_dff", -1))
	if to_di < 0:
		return -1
	var f = sim.dffs[to_di]
	if f.clk_net < 0:
		return -1
	var ci: int = sim.nets[f.clk_net].clock_index
	if ci < 0:
		return -1
	return 2 * sim.clocks[ci].half_period


# 环振频率读数（指南 §8.3）：[{nets, delay, f_mhz}]
func ring_frequencies() -> Array:
	var out: Array = []
	for c in cycles:
		var d: int = int(c["delay"])
		out.append({"nets": c["nets"], "delay": d, "f_mhz": freq_mhz(2 * d)})
	return out


# 周期窗口（tick）→ 等效频率 MHz（指南附录 B：1 tick = 5ns）。
static func freq_mhz(period_ticks: int) -> float:
	if period_ticks <= 0:
		return 0.0
	return 1000.0 / (float(period_ticks) * TICK_NS)