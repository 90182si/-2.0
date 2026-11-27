class_name SWChainPeriodFF extends RefCounted
# ============================================================================
# SWChainPeriodFF —— 耦合链「周期快进」（重构 P2 扩展，虚拟 100MHz 的关键）
#
# 背景：P1/P2 的整组快进要求「输入冻结」，而 MCU→LED→LED… 这条耦合链每拍都有
# 方向口数据在流动，单组输入不冻结 → SWGroupFastForward 拒绝。但整条链作为一个
# **封闭同步系统**（无玩家输入变化、无机器人动作）其全状态必然进入周期循环：
# 实测 MCU+8LED 真实电路 transient 16 拍后进入 period=384 的环。
#
# 取巧点（玩家感知不到）：一旦测出周期 p 并录下环上每一拍的完整状态快照，
# 之后「前进 K 拍」= 直接_restore_环上第 (pos + K%p) 个快照 —— 代价是 O(状态字数)
# 的寄存器回填，**与 K 无关**。于是虚拟时钟想开多高开多高（100MHz 等效），物品层
# 每帧只读一次最终输出。余数 K%p 也用快照查表，不再逐拍跑（否则余数最坏 p-1 拍
# 在大场景里仍会爆帧预算）。
#
# 状态哈希口径：全 IO 组 reg_q 平面 + 每台 IO 全部输入口电平（在途数据）。每拍末
# （低相位）取哈希；环上快照也在低相位取，**reg_q/reg_clk/reg_valid 三张平面 + 全部
# 输入口**一并原样回填，再 mark_word_dirty 全字置脏 + group.tick() 刷组合输出，
# 与逐拍参考的末低相位完全同口径（由 test_chain_period_ff 对拍把关）。
#
# 安全边界（不满足 advance 返回 false，调用方回退逐拍，绝不静默算错）：
#   * 有机器人动作（非 IO 实体绑了电路）→ 世界状态在变，不是封闭系统 → 回退。
#   * 有非批量 IO 台 → 快照/回填只覆盖位平面组 → 回退。
#   * 检测超过 detect_cap 拍仍未入环 → disabled，退回逐拍（避免永久哈希开销）。
#   * 周期 > max_period → 快照表太大，disabled 回退。
#   * 占格代次 _dir_gen 变（加删/移动/换绑）→ 调用方 reset()。
#
# 与用户自有文件关系：只读组合 SWIoBatch / 实体层公开方法，不改 sw_fast_forward.gd。
# ============================================================================

var sys = null                    # 实体层 SWEntityLayerSystem（借其逐拍步进与组）
var enabled: bool = true          # 回退开关
var detect_cap: int = 8192        # 检测拍数上限（超过仍未入环则放弃）
var max_period: int = 4096        # 周期上限（快照表内存约束）

var period: int = 0               # 测出的周期（0=尚未入环）
var pos: int = 0                  # 当前在环上的相位 [0, period)
var disabled: bool = false        # 检测失败/周期过大 → 永久回退（直到 reset）
var perf_jumped: int = 0          # 累计「虚拟跳过」的拍数（诊断）
var last_advance_jumped: int = 0  # 本次 advance 里「虚拟跳过」的拍数（其余为实跑）。
                                  # 节拍器据此扣实算频率：检测期逐拍实跑不算虚拟，
                                  # 只有入环后的查表跳拍才扣，否则实算会被误计为 0。
var fail_reason: String = ""

var _last_gen: int = -1           # 上次见到的占格代次（调用方据此 reset）
var _groups: Array = []           # 稳定组序（_io_ents encounter 序去重）
var _ents: Array = []             # 稳定 IO 实体序（输入快照/回填用）
var _hist: Dictionary = {}        # 检测期：hash -> 拍号
var _snaps: Array = []            # 检测期：每拍末快照
var _detect_beats: int = 0        # 检测期累计跑过的拍数
var _cycle_snaps: Array = []      # 入环后：环上 period 个快照


func reset() -> void:
	period = 0
	pos = 0
	disabled = false
	fail_reason = ""
	_hist = {}
	_snaps = []
	_detect_beats = 0
	_cycle_snaps = []


func _collect() -> void:
	_groups = []
	_ents = []
	var seen: Dictionary = {}
	for e in sys._io_ents:
		_ents.append(e)
		var g = e.io_batch
		if g != null and not seen.has(g):
			seen[g] = true
			_groups.append(g)


# 状态 = 全组 reg_q 平面 + 每台 IO 的**全部输入口**电平。
# 耦合链里 input_west_* 由左邻 output_east 经方向链驱动、led_in 由 data_out 驱动，
# 都是「在途数据」，属于状态的一部分 —— 只哈希 reg_q+led_in 会漏掉 input_west，
# 回填后组合输出分叉（对拍拍 500 暴露过）。冻结的外部输入是参数，但其电平也入快照
# 一并回填，保证回填态与逐拍态逐位一致。
func _hash() -> int:
	var h: int = 1469598103934665603
	for g in _groups:
		for bb in g.batches:
			for w in bb.reg_q:
				h = (h ^ int(w)) * 1099511628211
	for e in _ents:
		for nm in e.bundle.input_names():
			h = (h ^ int(sys.call("read_input_level", e, nm))) * 1099511628211
	return h


func _snapshot() -> Dictionary:
	var regs: Array = []
	var clks: Array = []
	var valids: Array = []
	for g in _groups:
		var aq: Array = []
		var ac: Array = []
		var av: Array = []
		for bb in g.batches:
			aq.append(bb.reg_q.duplicate())
			ac.append(bb.reg_clk.duplicate())
			av.append(bb.reg_valid.duplicate())
		regs.append(aq)
		clks.append(ac)
		valids.append(av)
	var inputs: Array = []
	for e in _ents:
		var lv := PackedInt32Array()
		for nm in e.bundle.input_names():
			lv.append(int(sys.call("read_input_level", e, nm)))
		inputs.append(lv)
	return {"regs": regs, "clks": clks, "valids": valids, "inputs": inputs}


func _restore(snap: Dictionary) -> void:
	for gi in _groups.size():
		var g = _groups[gi]
		for bi in g.batches.size():
			var bb = g.batches[bi]
			# reg_q / reg_clk / reg_valid 三张平面都按快照原样回填。
			# ⚠ 不能把 reg_clk 清 0 / reg_valid 置 -1：LED 组有纹波级联（_cascade），
			# 末低相位的 reg_clk 本就带着「数据时钟」的最后电平；清 0 会让下一次
			# group.tick() 的级联把这些寄存器再锁存一遍 → reg_q 超出快照态分叉
			# （对拍拍 751 暴露：快照本身正确，回填后 live reg_q 却变了）。
			bb.reg_q = snap["regs"][gi][bi].duplicate()
			bb.reg_clk = snap["clks"][gi][bi].duplicate()
			bb.reg_valid = snap["valids"][gi][bi].duplicate()
			# 直写 reg_q 不会自动置脏：稳态跳过（_wact）会让上一态判为不动点的字
			# 继续被跳过 → buf 陈旧、组合输出分叉。强制全字置脏，下一 tick 全量重算。
			for x in bb.words:
				bb.mark_word_dirty(x)
	for ei in _ents.size():
		var e = _ents[ei]
		var names: Array = e.bundle.input_names()
		var lv: PackedInt32Array = snap["inputs"][ei]
		for i in names.size():
			e.bundle.set_input(names[i], int(lv[i]))
	for g in _groups:
		g.tick()
	sys.call("_chain_refresh_outputs")


func _step_beat() -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


# 前进 n 个整拍。返回 true 表示「已精确前进 n 拍」（实跑或虚拟跳），调用方据此
# beat_count += n 并跳过逐拍循环；返回 false 表示「一拍没动」，调用方走逐拍。
func advance(n: int) -> bool:
	fail_reason = ""
	if not enabled or disabled or sys == null or n <= 0:
		fail_reason = "disabled/null/n<=0"
		return false
	if sys._io_ents.is_empty():
		fail_reason = "no io ents"
		return false
	# 封闭系统前提：无机器人动作、全部 IO 台批量
	for e in sys._entities:
		if not e.is_io and e.bundle != null:
			fail_reason = "robot action present"
			return false
	for e in sys._io_ents:
		if e.io_batch == null or e.bundle != e.io_slot:
			fail_reason = "non-batched io"
			return false
	last_advance_jumped = 0
	_collect()
	# 已入环：余数也查快照表，O(状态字数) 与 n 无关
	if period > 0:
		var r: int = n % period
		if r > 0:
			_restore(_cycle_snaps[(pos + r) % period])
		pos = (pos + r) % period
		# 整段 n 拍都是查表回填（含余数 r，余数也查表不逐拍跑）→ 全算虚拟跳。
		perf_jumped += n
		last_advance_jumped += n
		return true
	# 检测期：逐拍跑 + 哈希 + 录快照，直到入环 / 跑完 n / 超 cap
	var run: int = 0
	while run < n:
		_step_beat()
		run += 1
		_detect_beats += 1
		var h: int = _hash()
		if _hist.has(h):
			var start: int = int(_hist[h])
			var p: int = (_detect_beats - 1) - start
			if p <= 0 or p > max_period:
				disabled = true
				fail_reason = "period %d out of range" % p
				_run_plain(n - run)
				return true
			# 环上快照 = _snaps[start .. start+p-1]；当前态 == _snaps[start] == 环[0]
			_cycle_snaps = _snaps.slice(start, start + p)
			period = p
			pos = 0
			_hist = {}
			_snaps = []
			var rem: int = n - run
			var r: int = rem % period
			if r > 0:
				_restore(_cycle_snaps[r])
			pos = r
			# run 拍是实跑检测；rem 拍（含余数）全查表回填 → 虚拟跳。
			perf_jumped += rem
			last_advance_jumped += rem
			return true
		_hist[h] = _detect_beats - 1
		_snaps.append(_snapshot())
		if _detect_beats > detect_cap:
			disabled = true
			fail_reason = "detect cap exceeded"
			_run_plain(n - run)
			return true
	return true


func _run_plain(n: int) -> void:
	for i in n:
		_step_beat()