class_name SWJitRunner extends RefCounted

# 电路 JIT 子线程运行器（电路界面先接线，见 docs/子线程JIT电路仿真实施方案.md §3）。
#
# 分工：
#   * 主线程：setup() 一次性 compile 机器码 → start()；之后每帧 poll() 拿整块状态快照
#     （全部 slot 电平 + 寄存器 last_clk），交给 SWCircuitControl 回填显示；
#     源值（按钮/开关）变化时 submit() 原子换输入缓冲。
#   * 子线程：按 chunk/gap 一直跑机器码，每个 chunk 末发布「LED + 状态区」快照
#     （seq 协议：奇数=正在写，偶数=稳定；主线程撕裂时退化为尽力读）。
#
# 为什么只收「唯一内置时钟元件」的电路：
#   JIT 没有内部时钟原语（clk_slots 留空，与 test_jit_parity 同口径），相位差异靠
#   submit 的两份输入表达（一份 clk=0、一份 clk=1）。内置 ClockSiggen 的相位由本模块
#   全权接管；外部 clk 输入口（io_name=="clk"）的方波是主线程 _drive_io_inputs 产生的，
#   子线程拿不到它的相位，所以那种电路不启用、回退主线程路径。
#
# 为什么不是所有电路都启用：
#   1) 无时钟 / 多时钟电路 clk_slot<0，主线程批量推进本来就不敢动它们；
#   2) 纯逻辑/GPU 路径（cyc 之外的引擎）语义不同，先不碰；
#   3) 任何 setup 失败都只影响这一条电路（返回 false，调用方回退）。

const DISPATCH_HZ: float = 30.0      # 与 SWBuildLayerSystem 的高频档分界一致
const BATCH_GAP_USEC: int = 31250    # 高频档目标周期（≈32Hz，含本次 chunk 耗时）
const MAX_CHUNK_CYCLES: int = 100000 # SWCircuitRunner.MAX_CHUNK_CYCLES

var circuit = null
var prog: SWGateProgram = null
var jit = null          # SWCircuitJit
var runner = null       # SWCircuitRunner

# JIT 状态区布局（get_state_layout 的五个数）
var slot_count: int = 0      # 生产 net/comp 槽数（回填只认这一段）
var final_slots: int = 0     # slot 区总长（含多源 AND 折叠出来的临时槽）
var out_ofs: int = 0
var lclk_ofs: int = 0
var reg_count: int = 0
var reg_q_slots := PackedInt32Array()
var reg_clk_slots := PackedInt32Array()

var clk_index: int = -1      # 时钟在 prog.input_slots 里的下标（-1 = 没接管）
var _last_total_cycles: int = 0
var _last_submit := PackedByteArray()

# 一次性编译并启动子线程。失败返回 false（调用方回退主线程路径，不重试）。
# p_seed 是主线程当前状态（slots / 寄存器 Q / last_clk）：接管那一刻从它接着跑。
# 不传就是全 0 起点（对拍用例用）；生产电路必须传，否则接管瞬间寄存器全归零，
# 玩家会看到灯全灭、计数器从头开始。
func setup(p_circuit, p_prog: SWGateProgram, p_clk_index: int, p_seed: Dictionary = {}) -> bool:
	if not ClassDB.class_exists("SWCircuitJit") or not ClassDB.class_exists("SWCircuitRunner"):
		return false
	if p_prog == null or p_prog.slot_count <= 0:
		return false
	circuit = p_circuit
	prog = p_prog
	clk_index = p_clk_index
	jit = SWCircuitJit.new()
	var err: int = jit.compile(jit_tables(prog))
	if err != OK:
		jit = null
		return false
	var layout: PackedInt32Array = jit.get_state_layout()
	if layout.size() < 5:
		jit = null
		return false
	final_slots = int(layout[0])
	slot_count = int(layout[1])
	out_ofs = int(layout[2])
	lclk_ofs = int(layout[3])
	reg_count = int(layout[4])
	var rs: PackedInt32Array = jit.get_reg_slots()
	reg_q_slots.resize(reg_count)
	reg_clk_slots.resize(reg_count)
	for i in reg_count:
		reg_q_slots[i] = int(rs[i * 2])
		reg_clk_slots[i] = int(rs[i * 2 + 1])
	if p_seed.is_empty():
		jit.reset_state()
	else:
		jit.set_state(_seed_state(p_seed))
	runner = SWCircuitRunner.new()
	# 快照字节必须在 start 之前设（缓冲在 start 里分配）：整块状态区，
	# 主线程按 get_state_layout 切 slot 区与 lclk 区。
	runner.set_snapshot_bytes(jit.get_state_size())
	if not runner.start(jit, 1, BATCH_GAP_USEC, 0):
		runner = null
		jit = null
		return false
	runner.set_low_priority(true)
	_last_total_cycles = 0
	_last_submit = PackedByteArray()
	return true

# 把主线程当前状态打成 JIT 的完整状态区（布局见 sw_circuit_jit.cpp 的 _state_size）：
#   [slot 0..final) [prev final..final+slot) [out] [state] [lclk] [qhist]
# 灌 slot/prev/lclk/qhist 四段；state 段（JIT 自己的相位/计数镜像）留 0，
# 与 reset_state() 同口径——它由机器码在首拍自行建立。
func _seed_state(seed: Dictionary) -> PackedByteArray:
	var slots: PackedInt32Array = seed.get("slots", PackedInt32Array())
	var q: PackedInt32Array = seed.get("q", PackedInt32Array())
	var lc: PackedInt32Array = seed.get("lc", PackedInt32Array())
	var st := PackedByteArray()
	st.resize(jit.get_state_size())
	# slot 区：当前 net/comp 值
	for i in mini(slots.size(), final_slots):
		st[i] = slots[i] & 1
	# prev 区 = 当前值：首拍不制造「全都从 0 变 1」的假变化
	for i in mini(slots.size(), slot_count):
		st[final_slots + i] = slots[i] & 1
	# lclk 区：-1（未采样）按 0，与 expr 的 lastClk=NONE 同口径
	for i in reg_count:
		var v: int = lc[i] if i < lc.size() else 0
		st[lclk_ofs + i] = (v & 1) if v >= 0 else 0
	# qhist：两份历史各 reg_count 字节（前半相位 0、后半相位 1，见 _emit_program）
	var qo: int = lclk_ofs + reg_count
	for i in reg_count:
		var qv: int = (q[i] & 1) if i < q.size() else 0
		st[qo + i] = qv
		st[qo + reg_count + i] = qv
	return st

# 设定值 → 子线程节拍。gap 统一是**目标周期**（worker 会自动扣掉本次 chunk 耗时）：
#   ≤30Hz：一周期两相位，但 JIT run(chunk) 一次就是整拍，所以 gap 取整周期 1/hz；
#   >30Hz：与主线程同口径，gap=31250µs，chunk=hz/30 拍（单拍预算交给子线程，
#          主线程不再受 CLOCK_FRAME_BUDGET_USEC 限制——这正是接线的收益）。
func set_rate(hz: float) -> void:
	if runner == null:
		return
	var chunk: int
	var gap: int
	if hz <= DISPATCH_HZ:
		chunk = 1
		gap = maxi(1, int(round(1000000.0 / maxf(hz, 1.0))))
	else:
		chunk = clampi(int(hz / DISPATCH_HZ), 1, MAX_CHUNK_CYCLES)
		gap = BATCH_GAP_USEC
	if runner.get_chunk() != chunk:
		runner.set_chunk(chunk)
	if runner.get_gap_us() != gap:
		runner.set_gap_us(gap)

# 提交源值（按 prog.input_slots 序）。时钟输入强制低相位 0 / 高相位 1，
# 其它输入两相位同值（按钮/开关在整拍内恒定）。值没变就不提交，省一次加锁。
func submit(vals: PackedInt32Array) -> void:
	if runner == null or prog == null:
		return
	var n: int = prog.input_slots.size()
	if n <= 0:
		return
	var both := PackedByteArray()
	both.resize(n * 2)
	for i in mini(n, vals.size()):
		var v: int = vals[i] & 1
		both[i] = v
		both[n + i] = v
	if clk_index >= 0 and clk_index < n:
		both[clk_index] = 0
		both[n + clk_index] = 1
	if both == _last_submit:
		return
	_last_submit = both
	runner.submit_inputs(both)

# 主线程每帧读一份快照。返回：
#   { "slots": PackedInt32Array(slot_count), "reg_state": PackedInt32Array(reg_count*2),
#     "cycles": 自上次 poll 以来子线程推进的整拍数 }
# 快照未就绪（首个 chunk 还没发布）返回空字典，调用方本拍退回主线程路径。
func poll() -> Dictionary:
	if runner == null:
		return {}
	var st: PackedByteArray = runner.get_state_snapshot()
	if st.size() < slot_count or slot_count <= 0:
		return {}
	var slots := PackedInt32Array()
	slots.resize(slot_count)
	for i in slot_count:
		slots[i] = st[i] & 1
	var rs := PackedInt32Array()
	rs.resize(reg_count * 2)
	for i in reg_count:
		var qs: int = reg_q_slots[i]
		rs[i * 2] = slots[qs] if qs >= 0 and qs < slot_count else 0
		var li: int = lclk_ofs + i
		rs[i * 2 + 1] = (st[li] & 1) if li >= 0 and li < st.size() else 0
	var total: int = int(runner.get_total_cycles())
	var delta: int = total - _last_total_cycles
	if delta < 0:
		delta = 0
	_last_total_cycles = total
	return {"slots": slots, "reg_state": rs, "cycles": delta}

func is_alive() -> bool:
	return runner != null and runner.is_running()

func stop() -> void:
	if runner != null:
		runner.stop()
	runner = null
	jit = null
	prog = null

# JIT compile 的 17 个表。out_slots 留空：LED/输出口显示全部走 slot 区回填，
# 不走 get_outputs 的 OUT 区（省得再维护一份「哪个 slot 是输出口」的表）。
# clk_slots 留空：生产电路不用 JIT 内部时钟（PI_CLOCK 在 gate 之后写槽，
# 第一拍的 net 会被 gate 先用旧值覆盖），相位差异靠 submit 的输入双份表达。
# ALIAS(OP_REG=3) 行由 reg_q/reg_d/reg_c 声明，这里过滤掉（与 test_jit_parity 同口径）。
#
# static：代码显示面板的「汇编」页也要按**同一口径**编译才能看到真正的机器码，
# 不能另写一份（口径一歪，面板里显示的就不是实际在跑的那段代码）。
static func jit_tables(p: SWGateProgram) -> Array:
	var g := PackedInt32Array()
	for k in p.gate_count:
		var o: int = k * SWGateProgram.STRIDE
		if p.gates[o] == SWGateProgram.OP_REG:
			continue
		for t in SWGateProgram.STRIDE:
			g.append(p.gates[o + t])
	var empty := PackedInt32Array()
	return [g, g.size() / SWGateProgram.STRIDE, p.slot_count, p.input_slots, empty,
			p.reg_slots, p.reg_d_slots, p.reg_clk_slots, empty,
			empty, empty, empty, empty, empty, empty, empty, empty]