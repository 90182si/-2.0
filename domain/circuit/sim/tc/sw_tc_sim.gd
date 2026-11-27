class_name SWTCSim extends RefCounted

# ==========================================================================
# TC 风格门级事件驱动仿真内核（指南 §4~§6 的 CircuitSim）。
#
# 与旧内核（SWLogicRuntime + SWSignalEvalCPU 逐拍整表求值）的根本差别：
#   * 整数 sim_time，与帧率彻底解耦（从不乘 delta）；
#   * 门输出变化排 t+delay 的未来事件，不立即写回 net；
#   * 寄存器只在 clk net 上升沿事件里两相采样提交（指南 §4.5）；
#   * 每 net 一个 pending 槽（惯性延迟，天然抑制毛刺）；
#   * 时钟是预排周期事件（SWTCClock），不是 delta 累加；
#   * 组合环允许存在：环振是合法时钟源，settle 超限只标红 + warning，不禁环。
#
# 输入是 SWNetlist（纯整数网表，与旧内核同一份源真值），不经 SWGateProgram。
# 电气语义沿用项目定案：线与（net = AND 全部驱动）、浮空 = 0、多驱动合法。
#
# 确定性：一切遍历按数组下标升序（net/gate/dff/src 的 id 即下标，setup 按 dev
# 升序构建）；同刻事件按入堆 seq 排序。同起始状态 + 同操作序列 ⇒ 同结果，
# 与帧率 / 预算无关（指南 §5「确定性与性能解耦」）。
#
# 与指南伪代码的两处**有意偏差**（都在对应函数注释里写明理由）：
#   1. pop_min 返回四元组（多 seq），_apply_event 用 pending_seq 判惰性删除 ——
#      指南只比 time/value 会误放被覆盖的毛刺事件；
#   2. t_new 早于 pending_time 的事件按「覆盖」处理并计数，而不是丢弃 ——
#      指南假设统一门延迟；本项目源 / DFF 同刻提交（delay=0）与门 delay=1 混合，
#      早事件是合法的惯性取消（见 _schedule_net）。
#
# headless 跑测不重扫全局类缓存：外部引用本类一律 preload，不写类名。
# ==========================================================================

const Heap := preload("res://domain/circuit/sim/tc/sw_tc_event_heap.gdatlas/sw_atlas.gd")
const Net := preload("res://domain/circuit/sim/tc/sw_tc_net.gd")
const Gate := preload("res://domain/circuit/sim/tc/sw_tc_gate.gd")
const Dff := preload("res://domain/circuit/sim/tc/sw_tc_dff.gd")
const Clock := preload("res://domain/circuit/sim/tc/sw_tc_clock.gd")

# 没有内部时钟时 settle 的停止边界（int64 最大，等价 +∞）
const TIME_INF: int = 9223372036854775807

# ===== 拓扑（setup 后只读）=====
var nl: SWNetlist = null
var nets: Array = []                # SWTCNet，下标 = net slot（与网表 net_ids 同序）
var gates: Array = []               # SWTCGate，按 dev 升序
var dffs: Array = []                # SWTCDff，按 dev 升序（与编译器 reg_slots 同序）
var clocks: Array = []              # SWTCClock
var net_id_to_index: Dictionary = {}
var src_devs: PackedInt32Array = PackedInt32Array()     # 与 prog.input_devs 同序（驱动了 net 的源，dev 升序）
var dev_to_src: Dictionary = {}
var dev_to_dff: Dictionary = {}
var reg_devs: PackedInt32Array = PackedInt32Array()     # 与 dffs 平行
var src_out_nets: Array = []        # 每个源的输出 net 下标表（升序去重）
var gate_out_nets: Array = []       # 每个门的输出 net 下标表（升序去重）
var dff_out_nets: Array = []        # 每个 DFF 的 Q 输出 net 下标表（升序去重）
var led_inputs: Array = []          # 每个 LED 的输入 net 下标表（nl.led_devs 序，升序去重）

# ===== 状态 =====
var heap = Heap.new()
var sim_time: int = 0
var src_levels: PackedInt32Array = PackedInt32Array()
var oscillating_nets: PackedInt32Array = PackedInt32Array()   # 最近一次 settle 超限时的振荡 net
var limit_hit: bool = false         # run_until / step_budget 是否撞了事件上限

# ===== 统计（性能 / 排障用，不参与仿真语义）=====
var events_applied: int = 0
var events_stale: int = 0
var events_pruned: int = 0
var early_overwrites: int = 0
var gate_evals: int = 0
var gate_schedules: int = 0
var edges_sampled: int = 0


# ==========================================================================
# 构建：SWNetlist → 内核拓扑 + 上电种子
# initial_src_levels 按源序号（src_devs 序），initial_q 按 DFF 序号（reg_devs 序）
# quiet=true：只建拓扑不排上电种子事件（接管用：状态由调用方直写，
# 避免 clk 初值=1 在 t=0 造出假上升沿把搬来的寄存器冲掉）。
# ==========================================================================
func setup(netlist: SWNetlist, initial_src_levels: Array = [], initial_q: Array = [], quiet: bool = false) -> void:
	nl = netlist
	nets = []
	gates = []
	dffs = []
	clocks = []
	net_id_to_index = {}
	src_devs = PackedInt32Array()
	dev_to_src = {}
	dev_to_dff = {}
	reg_devs = PackedInt32Array()
	src_out_nets = []
	gate_out_nets = []
	dff_out_nets = []
	led_inputs = []
	heap = Heap.new()
	sim_time = 0
	oscillating_nets = PackedInt32Array()
	limit_hit = false
	events_applied = 0
	events_stale = 0
	events_pruned = 0
	early_overwrites = 0
	gate_evals = 0
	gate_schedules = 0
	edges_sampled = 0

	var net_n: int = nl.net_count()
	var dev_n: int = nl.dev_count()
	for ni in net_n:
		var net = Net.new()
		net.id = nl.net_ids[ni]
		nets.append(net)
		net_id_to_index[nl.net_ids[ni]] = ni

	# 第一遍：按 dev 升序建门 / DFF / 源（下标顺序 = 确定性遍历顺序）
	var dev_to_gate: Dictionary = {}
	for dev in dev_n:
		var kind: int = nl.dev_kind[dev]
		if kind == SWNetlist.DEV_NOT or kind == SWNetlist.DEV_AND:
			var g = Gate.new()
			g.id = gates.size()
			g.dev = dev
			g.kind = Gate.KIND_NOT if kind == SWNetlist.DEV_NOT else Gate.KIND_AND
			g.delay = 1
			var im: int = nl.dev_in_mask[dev]
			for d in 4:
				if (im & (1 << d)) != 0:
					var ni: int = int(net_id_to_index.get(nl.pin_net(dev, d), -1))
					if ni >= 0:
						g.in_nets.append(ni)
			dev_to_gate[dev] = g.id
			gates.append(g)
			gate_out_nets.append([])
			# 扇出登记（去重：同一 net 接两个输入引脚只调度一次）
			for ni in g.in_nets:
				var fo: PackedInt32Array = nets[ni].fanout_gates
				if fo.is_empty() or fo[fo.size() - 1] != g.id:
					nets[ni].fanout_gates.append(g.id)
		elif kind == SWNetlist.DEV_REG:
			var f = Dff.new()
			f.id = dffs.size()
			f.dev = dev
			f.d_net = int(net_id_to_index.get(nl.dev_d_net[dev], -1))
			f.clk_net = int(net_id_to_index.get(nl.dev_clk_net[dev], -1))
			dev_to_dff[dev] = f.id
			dffs.append(f)
			reg_devs.append(dev)
			dff_out_nets.append([])
			if f.clk_net >= 0:
				nets[f.clk_net].clk_dffs.append(f.id)
		elif kind == SWNetlist.DEV_SOURCE:
			# 与编译器 _nl_is_driver 同判据：只有真驱动了本电路 net 的源才占源序号
			var drives: bool = false
			var om: int = nl.dev_out_mask[dev]
			for d in 4:
				if (om & (1 << d)) != 0 and net_id_to_index.has(nl.pin_net(dev, d)):
					drives = true
					break
			if not drives:
				continue
			var si: int = src_devs.size()
			src_devs.append(dev)
			dev_to_src[dev] = si
			src_out_nets.append([])

	# 第二遍：驱动关系从网表 CSR 读（与编译器同一份 net_driver_flat，保证线与口径一致）
	for ni in net_n:
		var net = nets[ni]
		var lo: int = nl.net_driver_offs[ni]
		var hi: int = nl.net_driver_offs[ni + 1]
		for k in range(lo, hi):
			var dv: int = nl.net_driver_flat[k]
			var kind2: int = nl.dev_kind[dv]
			if kind2 == SWNetlist.DEV_SOURCE:
				var si2: int = int(dev_to_src.get(dv, -1))
				if si2 >= 0:
					net.driver_srcs.append(si2)
					_append_uniq(src_out_nets[si2], ni)
			elif kind2 == SWNetlist.DEV_NOT or kind2 == SWNetlist.DEV_AND:
				var gi: int = int(dev_to_gate.get(dv, -1))
				if gi >= 0:
					net.driver_gates.append(gi)
					_append_uniq(gate_out_nets[gi], ni)
			elif kind2 == SWNetlist.DEV_REG:
				var di: int = int(dev_to_dff.get(dv, -1))
				if di >= 0:
					net.driver_dffs.append(di)
					_append_uniq(dff_out_nets[di], ni)
		net.driver_srcs.sort()
		net.driver_gates.sort()
		net.driver_dffs.sort()
	for di in dffs.size():
		if not dff_out_nets[di].is_empty():
			dffs[di].q_net = dff_out_nets[di][0]
	for gi in gates.size():
		if not gate_out_nets[gi].is_empty():
			gates[gi].out_net = gate_out_nets[gi][0]

	# LED 输入表（与编译器同口径：读全部 4 个引脚方向，去重升序，OR 汇聚）
	for ld in nl.led_devs:
		var arr := PackedInt32Array()
		for d in 4:
			var ni2: int = int(net_id_to_index.get(nl.pin_net(ld, d), -1))
			if ni2 >= 0:
				arr.append(ni2)
		arr.sort()
		var uniq := PackedInt32Array()
		for s in arr:
			if uniq.is_empty() or uniq[uniq.size() - 1] != s:
				uniq.append(s)
		led_inputs.append(uniq)

	# 初始电平 / 寄存器初值
	src_levels = PackedInt32Array()
	src_levels.resize(src_devs.size())
	src_levels.fill(0)
	for i in mini(initial_src_levels.size(), src_levels.size()):
		src_levels[i] = 1 if int(initial_src_levels[i]) != 0 else 0
	for i in mini(initial_q.size(), dffs.size()):
		dffs[i].q = 1 if int(initial_q[i]) != 0 else 0

	# 上电种子：先全部门求值一次（net 全 0），再按各自延迟提交初始驱动值。
	# NOT(0)=1 会在 t=1 排事件 → 反相环自然起振；稳定电路 settle() 后收敛。
	if not quiet:
		for g in gates:
			g._last_out = g.eval(nets)
		for si in src_devs.size():
			if src_levels[si] != 0:
				_commit_source(si, 0)
		for di in dffs.size():
			if dffs[di].q != 0:
				_commit_dff(di, 0)
		for gi in gates.size():
			_commit_gate(gi, gates[gi].delay)


# 接管助手：按当前 net 值把全部门求值一次写提交值（不排事件）。
# 配合 quiet setup + 全 net 基线直写使用：门提交值与接管前的收敛态一致。
func seed_gates() -> void:
	for g in gates:
		g._last_out = g.eval(nets)


# 接管助手：数据（src_levels / dffs[].q / 全 net 基线）就位后调用一次。
# 源 / DFF 输出 net 按归并真值**直写基线**（不排事件 → t=0 无假沿：全新 bundle
# 初值 clk=1 时与旧内核首拍「只对齐不采样」同口径）；门提交值按基线后 net 求值，
# 再按延迟提交（运行中接管 net 已在真值 → 全空操作；全新 bundle NOT(0)=1 在
# t=delay 落地，与旧内核第一拍一致）。
func commit_all_initial() -> void:
	for si in src_devs.size():
		for ni in src_out_nets[si]:
			nets[ni].value = _resolve(ni)
	for di in dffs.size():
		for ni in dff_out_nets[di]:
			nets[ni].value = _resolve(ni)
	seed_gates()
	for gi in gates.size():
		_commit_gate(gi, gates[gi].delay)


# ==========================================================================
# 命令入
# ==========================================================================
func set_source(si: int, level: int) -> void:
	if si < 0 or si >= src_levels.size():
		return
	var v: int = 1 if level != 0 else 0
	if src_levels[si] == v:
		return
	src_levels[si] = v
	_commit_source(si, sim_time)


func set_source_dev(dev: int, level: int) -> void:
	set_source(int(dev_to_src.get(dev, -1)), level)


func set_all_sources(vals: PackedInt32Array) -> void:
	for i in mini(vals.size(), src_levels.size()):
		set_source(i, vals[i])


# 接管边界 / 读档灌初值：直接写寄存器 Q 并排同刻 Q net 事件（不触发时钟沿）。
# 与 setup 的 initial_q 不同：那个在上电种子期生效，这个在运行中任意时刻生效。
func set_reg_q(di: int, q: int) -> void:
	if di < 0 or di >= dffs.size():
		return
	var v: int = 1 if q != 0 else 0
	if dffs[di].q == v:
		return
	dffs[di].q = v
	_commit_dff(di, sim_time)


# 接管边界：直接写 net 基线（不记翻转、不触发沿），再排一个当前时刻的归并事件，
# 让线与在下次 settle 收敛到驱动真值。等价旧内核 init_reg_state 的 last_clk 对齐：
# 把 clk net 摆到接管前的电平，避免接管后第一拍误判出一个 0→1 沿。
# schedule=false：纯直写（全 net 搬运时用，门提交值还没就位，排归并会写出假值）。
func set_net_baseline(ni: int, v: int, schedule: bool = true) -> void:
	if ni < 0 or ni >= nets.size():
		return
	nets[ni].value = 1 if v != 0 else 0
	if schedule:
		_schedule_net(ni, sim_time, _resolve(ni))


# 挂一个周期时钟到 netId 上（Phase B）。返回时钟序号；net 不在本电路返回 -1。
func add_clock(net_id: int, half_period: int = 10, start_level: int = 0) -> int:
	var ni: int = int(net_id_to_index.get(net_id, -1))
	if ni < 0:
		return -1
	var net = nets[ni]
	if not net.driver_srcs.is_empty() or not net.driver_gates.is_empty() or not net.driver_dffs.is_empty():
		push_warning("[SWTCSim] add_clock: net=%d 已有其他驱动，线与归并可能压住时钟电平（时钟 net 应独占驱动）" % net.id)
	var c = Clock.new()
	c.id = clocks.size()
	c.net_index = ni
	c.half_period = maxi(1, half_period)
	c._level = 1 if start_level != 0 else 0
	c.running = true
	clocks.append(c)
	nets[ni].driver_clocks.append(c.id)
	nets[ni].clock_index = c.id
	var ce: Array = c.schedule_next(sim_time)
	if not ce.is_empty():
		_schedule_net(ni, ce[0], _resolve(ni))
	return c.id


func set_clock_running(ci: int, running: bool) -> void:
	if ci < 0 or ci >= clocks.size():
		return
	clocks[ci].running = running
	if running:
		var c = clocks[ci]
		var ce: Array = c.schedule_next(sim_time)
		if not ce.is_empty():
			_schedule_net(c.net_index, ce[0], _resolve(c.net_index))


# ==========================================================================
# 推进
# ==========================================================================
# 组合收敛（指南 §6）：跑到堆空或下一时钟沿为止（沿事件留在堆里不执行）。
# 超限 = 存在振荡环：标红 + warning，返回 false（环振合法，不禁环）。
func settle(max_steps: int = 100000) -> bool:
	var steps: int = 0
	var edge_limit: int = next_clock_edge_time()
	oscillating_nets = PackedInt32Array()
	while not heap.is_empty():
		var ev: Array = heap.peek_min()
		if ev[0] >= edge_limit:
			break
		heap.pop_min()
		_apply_event(ev[0], ev[1], ev[2], ev[3])
		steps += 1
		if steps >= max_steps:
			_mark_oscillation(ev[1])
			return false
	return true


# 推进到 t_end（含）：跨时钟沿也照跑。返回应用的事件数；撞上限置 limit_hit。
func run_until(t_end: int, max_events: int = 1000000) -> int:
	var n: int = 0
	limit_hit = false
	while not heap.is_empty():
		var ev: Array = heap.peek_min()
		if ev[0] > t_end:
			break
		heap.pop_min()
		_apply_event(ev[0], ev[1], ev[2], ev[3])
		n += 1
		if n >= max_events:
			limit_hit = true
			push_warning("[SWTCSim] run_until 事件上限 %d（t_end=%d），可能存在振荡环" % [max_events, t_end])
			break
	# 没有事件也要流逝时间：堆空 / 堆顶晚于 t_end 时，sim_time 同样推进到 t_end
	# （整数时间轴与事件解耦；撞上限提前停则停在最后应用的事件时刻）
	if not limit_hit:
		sim_time = maxi(sim_time, t_end)
	return n


func advance(dt: int, max_events: int = 1000000) -> int:
	return run_until(sim_time + dt, max_events)


# 倍速 × 帧预算（指南 §5 主循环的合合原语）：朝 sim_time+dt 推进，但受
# max_events / max_ms 双预算钳制——预算只决定「这一帧跑多久」，不改变结果。
# 返回应用的事件数；预算先于目标耗尽时置 limit_hit（sim_time 停在最后事件时刻，
# 是合法前缀，下一帧接着跑）；堆空 / 堆顶晚于目标则 sim_time 流逝到目标（空闲也走时间）。
func advance_budget(dt: int, max_events: int = 5000, max_ms: float = 4.0) -> int:
	var t_end: int = sim_time + dt
	var t0: int = Time.get_ticks_msec()
	var n: int = 0
	limit_hit = false
	while not heap.is_empty():
		if n >= max_events or float(Time.get_ticks_msec() - t0) > max_ms:
			limit_hit = true
			break
		var ev: Array = heap.peek_min()
		if ev[0] > t_end:
			break
		heap.pop_min()
		_apply_event(ev[0], ev[1], ev[2], ev[3])
		n += 1
	if not limit_hit:
		sim_time = maxi(sim_time, t_end)
	return n


# 帧驱动便捷式（指南 §5「倍速 = 每帧推进多少仿真时间」）：把 UI 倍速
# speed_target（仿真秒 / 真实秒）× 真实帧间隔 dt_sec 换算成仿真 tick 预算，
# 再走 advance_budget 的双预算。1 tick = 5ns（TICK_NS），故
# ticks = dt_sec × speed_target / 5e-9。预算只影响跑多久，结果与帧率无关。
func step_frame(dt_sec: float, speed_target: float = 1.0,
		max_events: int = 5000, max_ms: float = 4.0) -> int:
	var ticks: int = int(dt_sec * speed_target / 5e-9)
	if ticks <= 0:
		return 0
	return advance_budget(ticks, max_events, max_ms)


# 单步到下一个时钟沿（含沿上的两相提交与同刻纹波）。无内部时钟时退化为 settle。
func run_until_next_edge(max_events: int = 1000000) -> bool:
	var et: int = next_clock_edge_time()
	if et == TIME_INF:
		return settle()
	run_until(et, max_events)
	return not limit_hit


# 帧预算推进（指南 §5 双预算）：只影响跑多久，不影响结果。返回应用的事件数。
func step_budget(max_events: int = 5000, max_ms: float = 4.0) -> int:
	var t0: int = Time.get_ticks_msec()
	var n: int = 0
	limit_hit = false
	while n < max_events:
		if Time.get_ticks_msec() - t0 > max_ms:
			break
		if heap.is_empty():
			break
		var ev: Array = heap.pop_min()
		_apply_event(ev[0], ev[1], ev[2], ev[3])
		n += 1
	if n >= max_events and not heap.is_empty():
		limit_hit = true
	return n


func next_clock_edge_time() -> int:
	var best: int = TIME_INF
	for c in clocks:
		if c.running and c.next_edge >= 0 and c.next_edge < best:
			best = c.next_edge
	return best


# ==========================================================================
# 事件应用与调度（内核热路径）
# ==========================================================================
func _apply_event(t: int, ni: int, _v: int, seq: int) -> void:
	sim_time = t
	var net = nets[ni]
	# 惰性删除：被覆盖的旧事件 seq 失配，直接跳过（偏差 1，见头注释）
	if net.pending_seq != seq or net.pending_time != t:
		events_stale += 1
		return
	net.clear_pending()
	# 应用时按驱动现值重新归并：多驱动 net 上某个驱动在事件 firing 前又变了，
	# 携带值可能过期，重新归并才是正确的线与现值（单驱动时与携带值恒等）
	var resolved: int = _resolve(ni)
	if resolved == net.value:
		events_pruned += 1
		return
	var old: int = net.value
	net.value = resolved
	net.record_flip(t)
	events_applied += 1
	# 升序遍历扇出（确定性）
	for gi in net.fanout_gates:
		_schedule_gate_output(gi, t)
	# 上升沿 → 两相提交（纹波计数器靠同刻事件链天然推进，无需旧内核 _cascade_regs）
	if old == 0 and resolved == 1:
		_on_rising_edge(ni, t)
	# 周期时钟：沿事件应用后预排下一个沿
	if net.clock_index >= 0:
		var c = clocks[net.clock_index]
		if c.running:
			var ce: Array = c.schedule_next(t)
			if not ce.is_empty():
				_schedule_net(ni, ce[0], _resolve(ni))


func _schedule_net(ni: int, t_new: int, v: int) -> void:
	var net = nets[ni]
	if net.has_pending():
		if t_new < net.pending_time:
			# 偏差 2（见头注释）：源 / DFF delay=0 与门 delay=1 混合时，
			# 早于 pending 的事件是合法的惯性取消（新驱动状态吃掉旧脉冲），
			# 按覆盖处理并计数，不丢弃。统一门延迟的纯门电路里此分支不可达。
			early_overwrites += 1
		net.pending_time = t_new
		net.pending_value = v
		net.pending_seq = heap.push(t_new, ni, v)
		return
	if v == net.value:
		return                          # 无翻转可排（剪枝）
	net.pending_time = t_new
	net.pending_value = v
	net.pending_seq = heap.push(t_new, ni, v)


# 线与归并：AND 全部驱动提交值；空驱动 = 0（浮空低）。单驱动直接透传。
func _resolve(ni: int) -> int:
	var net = nets[ni]
	var ng: int = net.driver_gates.size()
	var nd: int = net.driver_dffs.size()
	var ns: int = net.driver_srcs.size()
	var nc: int = net.driver_clocks.size()
	var total: int = ng + nd + ns + nc
	if total == 0:
		return 0
	if total == 1:
		if ng == 1:
			var gv: int = gates[net.driver_gates[0]]._last_out
			return 0 if gv < 0 else gv
		if nd == 1:
			return dffs[net.driver_dffs[0]].q
		if ns == 1:
			return src_levels[net.driver_srcs[0]]
		return clocks[net.driver_clocks[0]]._level
	var v: int = 1
	for si in net.driver_srcs:
		v = v & src_levels[si]
		if v == 0:
			return 0
	for gi in net.driver_gates:
		var gv2: int = gates[gi]._last_out
		v = v & (0 if gv2 < 0 else gv2)
		if v == 0:
			return 0
	for di in net.driver_dffs:
		v = v & dffs[di].q
		if v == 0:
			return 0
	for ci in net.driver_clocks:
		v = v & clocks[ci]._level
		if v == 0:
			return 0
	return v


func _schedule_gate_output(gi: int, t: int) -> void:
	var g = gates[gi]
	gate_evals += 1
	var out_v: int = g.eval(nets)
	if out_v == g._last_out:
		return                          # 输出没变不产生事件（性能第一道闸）
	g._last_out = out_v
	gate_schedules += 1
	_commit_gate(gi, t + g.delay)


func _commit_gate(gi: int, t: int) -> void:
	for ni in gate_out_nets[gi]:
		_schedule_net(ni, t, _resolve(ni))


func _commit_source(si: int, t: int) -> void:
	for ni in src_out_nets[si]:
		_schedule_net(ni, t, _resolve(ni))


func _commit_dff(di: int, t: int) -> void:
	for ni in dff_out_nets[di]:
		_schedule_net(ni, t, _resolve(ni))


# 上升沿两相提交（指南 §4.5）：阶段 1 全部采 D（读沿时刻旧值），阶段 2 统一写 Q，
# Q 变化排同刻事件（seq 在本沿之后）→ 同沿不穿透，纹波链同刻逐级推进。
func _on_rising_edge(ni: int, t: int) -> void:
	var clks: PackedInt32Array = nets[ni].clk_dffs
	if clks.is_empty():
		return
	edges_sampled += 1
	var staged: Array = []
	for di in clks:
		staged.append([di, dffs[di].sample(nets)])
	for pair in staged:
		var di2: int = pair[0]
		var new_q: int = pair[1]
		var f = dffs[di2]
		if new_q != f.q:
			f.q = new_q
			_commit_dff(di2, t)


func _mark_oscillation(culprit_ni: int) -> void:
	var osc := PackedInt32Array()
	for ni in nets.size():
		if nets[ni].has_pending() or ni == culprit_ni:
			osc.append(ni)
	oscillating_nets = osc
	push_warning("[SWTCSim] settle 超限：振荡环路 net=%d（环振是合法时钟源，未禁环；振荡 net 数=%d）" % [culprit_ni, osc.size()])


# ==========================================================================
# 查询出
# ==========================================================================
func net_value(ni: int) -> int:
	if ni < 0 or ni >= nets.size():
		return 0
	return nets[ni].value


func net_value_by_id(net_id: int) -> int:
	return net_value(int(net_id_to_index.get(net_id, -1)))


func net_pending(ni: int) -> Array:
	if ni < 0 or ni >= nets.size():
		return [-1, -1]
	var net = nets[ni]
	return [net.pending_time, net.pending_value]


func reg_q(di: int) -> int:
	if di < 0 or di >= dffs.size():
		return 0
	return dffs[di].q


func reg_q_dev(dev: int) -> int:
	return reg_q(int(dev_to_dff.get(dev, -1)))


func src_level(si: int) -> int:
	if si < 0 or si >= src_levels.size():
		return 0
	return src_levels[si]


# LED = 输入 net 的 OR（与旧内核 led_group_level 同口径）
func led_level(led_index: int) -> int:
	if led_index < 0 or led_index >= led_inputs.size():
		return 0
	for ni in led_inputs[led_index]:
		if nets[ni].value != 0:
			return 1
	return 0


func led_level_dev(dev: int) -> int:
	var idx: int = nl.led_devs.find(dev)
	return led_level(idx)


# 寄存器 Q 摘要（与 bundle.reg_q_text 同口径：高位在后）
func reg_q_text() -> String:
	if dffs.is_empty():
		return "-"
	var parts := PackedStringArray()
	var i: int = dffs.size() - 1
	while i >= 0:
		parts.append(str(dffs[i].q))
		i -= 1
	return "".join(parts)


# stride2 [q, last_clk]，与 runtime.reg_state 同形（last_clk 取 clk net 现值，
# 供分屏接管边界搬运；TC 内部沿检测靠事件翻转，不依赖 last_clk）
func reg_state_compat() -> PackedInt32Array:
	var out := PackedInt32Array()
	out.resize(dffs.size() * 2)
	for i in dffs.size():
		out[i * 2] = dffs[i].q
		var cn: int = dffs[i].clk_net
		out[i * 2 + 1] = nets[cn].value if cn >= 0 else 0
	return out


# ==========================================================================
# 快照 / 恢复 / 复位（确定性回放、存档）
# ==========================================================================
func snapshot() -> Dictionary:
	var net_states: Array = []
	for net in nets:
		net_states.append([net.value, net.pending_time, net.pending_value, net.pending_seq,
				net.flip_count, net.last_flip_time, net.prev_flip_time])
	var gate_states := PackedInt32Array()
	for g in gates:
		gate_states.append(g._last_out)
	var dff_states := PackedInt32Array()
	for f in dffs:
		dff_states.append(f.q)
	var clock_states: Array = []
	for c in clocks:
		clock_states.append([c._level, c.next_edge, 1 if c.running else 0, c.half_period])
	return {
		"sim_time": sim_time,
		"src_levels": src_levels.duplicate(),
		"nets": net_states,
		"gates": gate_states,
		"dffs": dff_states,
		"clocks": clock_states,
		"heap": heap.dump(),
	}


func load_state(d: Dictionary) -> void:
	sim_time = int(d.get("sim_time", 0))
	src_levels = d.get("src_levels", src_levels)
	var net_states: Array = d.get("nets", [])
	for i in mini(net_states.size(), nets.size()):
		var s: Array = net_states[i]
		var net = nets[i]
		net.value = int(s[0])
		net.pending_time = int(s[1])
		net.pending_value = int(s[2])
		net.pending_seq = int(s[3])
		net.flip_count = int(s[4])
		net.last_flip_time = int(s[5])
		net.prev_flip_time = int(s[6])
	var gate_states: PackedInt32Array = d.get("gates", PackedInt32Array())
	for i in mini(gate_states.size(), gates.size()):
		gates[i]._last_out = gate_states[i]
	var dff_states: PackedInt32Array = d.get("dffs", PackedInt32Array())
	for i in mini(dff_states.size(), dffs.size()):
		dffs[i].q = dff_states[i]
	var clock_states: Array = d.get("clocks", [])
	for i in mini(clock_states.size(), clocks.size()):
		var cs: Array = clock_states[i]
		clocks[i]._level = int(cs[0])
		clocks[i].next_edge = int(cs[1])
		clocks[i].running = int(cs[2]) != 0
		clocks[i].half_period = int(cs[3])
	heap.load_dump(d.get("heap", {}))
	limit_hit = false


func reset() -> void:
	if nl != null:
		setup(nl)


# ===== 内部小工具 =====
# arr 必须是 Array（引用类型）：PackedInt32Array 是值类型，传进函数 append 不回写。
# 调用方保证 v 按升序到达（net 下标升序遍历），只查末尾即可去重。
static func _append_uniq(arr: Array, v: int) -> void:
	if arr.is_empty() or arr[arr.size() - 1] != v:
		arr.append(v)