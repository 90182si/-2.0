class_name SWGroupFastForward extends RefCounted
# ============================================================================
# SWGroupFastForward —— IO 位平面组的「整组 K 拍快进」（重构 P2 核心引擎）
#
# 目标：一组绑同一份 .swcir 的数据链物品（LED/主控），在**输入冻结**且电路是
# **纯同步**（无纹波级联）的前提下，把整组寄存器一次性前进 K 个时钟周期，避免
# 逐拍跑 K 遍位平面求值。这是「自治电路达 100MHz 等效」的算力来源：玩家一帧里
# 电路虚拟跑了 K 拍，物品层只在帧末读一次最终输出。
#
# 与用户自有 SWFastForward 的关系：**只读组合，不改它**。
#   SWFastForward 在单份 SWExprProgram 上把「输入冻结后的下一状态函数 s'=f(s)」
#   分成四级（闭式/仿射矩阵幂/转移表+环/逐拍）。本引擎对每个子电路建一个
#   SWFastForward，再对位平面里每一台（每个 bit）查 state_after(s0, K)，把结果
#   写回 reg_q —— 一份转移表/闭式服务整组所有台。
#
# 安全边界（不满足就 prepare 返回 false，调用方回退逐拍，绝不静默算错）：
#   * 任一子电路有纹波级联（_cascade：寄存器 clk 依赖别的寄存器 Q）→ 不可跳。
#     SWFastForward 只建模主时钟寄存器（lock_q_slot），纹波寄存器不在其中，跳了会
#     漏推。这类留给 P4。寄存器自反馈（D=NOT Q 计数器）虽令 _has_loop=true，但被
#     锁存切开、f(s) 可建模，不拒绝。真·门级组合环（无寄存器切断）不在本期范围，
#     由对拍用例兜底（分叉即暴露）。
#   * 任一子电路落 Tier4（逐拍兜底）→ 跳了不省算力，直接回退。
#   * 非时钟源输入在各台之间不一致 → 一份 fixed 向量服务不了整组，回退。
#   * ff.k 必须等于该子电路寄存器总数（覆盖全部寄存器，否则有寄存器被漏跳）。
#
# 相位口径（与逐拍 SWIoBatch.tick() 严格对齐，由 test_group_fast_forward 对拍把关）：
#   约定调用前整组已对齐、停在低相位（reg_clk=0）。advance(K) 等价于逐拍跑 K 个
#   「clk=1 tick → clk=0 tick」整拍，末态仍停低相位。寄存器跳 K 个上升沿后，把
#   reg_clk 清 0、reg_valid 置已对齐，clk 源写 0 再跑一次 bb.tick()：clk=0 不产生
#   上升沿（rise=0），只刷新组合输出与稳态簿记，不额外推进状态。
#
# 正确性前提：寄存器 D 与时钟电平无关（标准同步寄存器，clk 只触发锁存）。
#   SWFastForward._next 用 clk=0 求 D，位平面在 clk=1 采样 D；D 与 clk 无关时两者
#   相等。若电路把 clk 接进 D 逻辑（如 NOT(clk) 驱动寄存器），对拍会分叉 —— 这种
#   电路应当被对拍用例钉死为「不可快进」，而不是硬跳。
# ============================================================================

const FF := preload("res://domain/circuit/sim/sw_fast_forward.gd")

# 回退开关（默认开；出问题可整组关掉退回逐拍，语义不变只是慢）
var enabled: bool = true

var group = null                 # SWIoBatch
var _ffs: Array = []             # 每子电路一个 SWFastForward
var _ready: bool = false
var last_tier_name: String = ""  # 排障：首个子电路的 tier 名
var fail_reason: String = ""     # 排障：prepare 失败原因（成功时清空）


# 建立整组快进。fixed_per_sub 可选：每子电路的冻结源电平（长度=slot_count）；
# 缺省时从位平面第 0 台的非时钟源读，并校验各台一致。返回是否可快进。
func prepare(g, fixed_per_sub: Array = []) -> bool:
	group = g
	_ffs = []
	_ready = false
	last_tier_name = ""
	fail_reason = ""
	if not enabled or g == null:
		fail_reason = "disabled/null"
		return false
	if not g.is_usable() or g.next_bit <= 0:
		fail_reason = "group unusable or empty"
		return false
	var nb: int = g.next_bit
	for i in g.subs.size():
		# 纹波级联（寄存器 clk 依赖别的寄存器 Q）：SWFastForward 只跳主时钟寄存器
		# （lock_q_slot），纹波寄存器不在其中，跳了会漏推 → 回退逐拍。
		# 注意：寄存器自反馈（D=NOT Q 这类计数器）会令 _has_loop=true，但那是 sequential
		# 反馈、被锁存切开，f(s) 完全能建模 → 不在拒绝之列（否则计数器全被误杀）。
		if g._cascade[i] != 0:
			fail_reason = "sub%d ripple cascade" % i
			return false
		var bb = g.batches[i]
		if bb.expr == null or bb.words <= 0:
			fail_reason = "sub%d no expr" % i
			return false
		var fixed: PackedInt32Array
		if i < fixed_per_sub.size() and fixed_per_sub[i] is PackedInt32Array:
			fixed = fixed_per_sub[i]
		else:
			fixed = _frozen_sources(bb, nb)
			if fixed.is_empty():
				fail_reason = "sub%d inputs diverge across bits" % i
				return false
		var ff = FF.new()
		if not ff.setup(bb.expr, fixed):
			fail_reason = "sub%d ff.setup failed" % i
			return false
		if ff.tier == 4:
			fail_reason = "sub%d tier4" % i
			return false
		if ff.k != bb.expr.reg_count():
			fail_reason = "sub%d k=%d != reg_count=%d" % [i, ff.k, bb.expr.reg_count()]
			return false
		if i == 0:
			last_tier_name = ff.tier_name
		_ffs.append(ff)
	_ready = true
	return true


func can_advance() -> bool:
	return _ready


# 整组前进 n 个整拍（n 个上升沿），末态停低相位。返回是否真的执行了快进。
func advance(n: int) -> bool:
	if not _ready or n <= 0:
		return false
	var nb: int = group.next_bit
	for i in group.subs.size():
		var bb = group.batches[i]
		var ff = _ffs[i]
		var k: int = ff.k
		var w: int = bb.words
		# 逐台查 state_after，把 K 拍后的 Q 写回位平面
		for b in nb:
			var wi: int = b >> 6
			var sh: int = b & 63
			var m: int = 1 << sh
			var im: int = ~m
			var s0: int = 0
			for r in k:
				if int((bb.reg_q[r * w + wi] >> sh) & 1) != 0:
					s0 |= 1 << r
			var sN: int = ff.state_after(s0, n)
			for r in k:
				var idx: int = r * w + wi
				if ((sN >> r) & 1) != 0:
					bb.reg_q[idx] |= m
				else:
					bb.reg_q[idx] &= im
				bb.reg_clk[idx] &= im   # 末相位低
		# 整字置「已对齐」（reg_valid=-1 = 全部实例已对齐，与 _latch 同口径）
		for r in k:
			for x in w:
				bb.reg_valid[r * w + x] = -1
		# clk 源写 0：下面 group.tick() 在 clk=0 下不产生上升沿，只刷新组合输出
		for cs in bb.expr.lock_clk_slot:
			for b in nb:
				bb.write_slot_bit(cs, b, 0)
	# 整组跑一次 tick（clk=0）：无上升沿不推进状态，只把组合输出刷新到 Q=sN，
	# 并走 _loop 收敛（与逐拍参考的末低相位 group.tick() 完全同口径）。
	group.tick()
	return true


# 从位平面第 0 台读非时钟源电平作为冻结向量；校验所有台在这些源上一致。
# 返回空数组表示「各台输入不一致，不可整组快进」。
# 跳过两类 slot：时钟源（每拍都翻）与寄存器 Q（lock_q_slot）—— Q 是**状态**不是
# 冻结输入，各台初态本就不同，SWFastForward._build_anf 把 Q 当变量、不当常数。
func _frozen_sources(bb, nb: int) -> PackedInt32Array:
	var ex = bb.expr
	var sc: int = ex.slot_count
	var w: int = bb.words
	var skip := {}
	for cs in ex.lock_clk_slot:
		skip[cs] = true
	for qs in ex.lock_q_slot:
		skip[qs] = true
	var out := PackedInt32Array()
	out.resize(sc)
	for s in sc:
		# 外部源：slot_expr == -1（与 SWFastForward._build_anf 同判据）
		if ex.slot_expr[s] != -1 or skip.has(s):
			continue
		var v0: int = int((bb.buf[s * w] >> 0) & 1)
		for b in nb:
			var v: int = int((bb.buf[s * w + (b >> 6)] >> (b & 63)) & 1)
			if v != v0:
				return PackedInt32Array()
		out[s] = v0
	return out