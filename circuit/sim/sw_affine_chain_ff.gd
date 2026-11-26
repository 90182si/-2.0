class_name SWAffineChainFF extends RefCounted
# ============================================================================
# SWAffineChainFF —— 耦合链「组合仿射矩阵幂快进」（重构 P2 扩展，主场景虚拟高频）
#
# 背景：周期快进（SWChainPeriodFF）对短周期闭环可达虚拟 GHz，但 MCU→LED… 长移位
# 链的周期随链长指数爆炸（8LED p=384、16LED p=3072、88LED ~4×10¹¹），周期检测不可行。
# 结构探针实测：LED 子电路 tier=2（GF(2) 仿射，k=12，无纹波/环）、MCU sub0 tier=2
# （k=3，纹波）—— **整条链的拍间映射全是 GF(2) 仿射**。于是把全链状态组合成一份大
# 仿射映射 s' = A·s ⊕ b，用增广矩阵快速幂 M^K 直跳任意 K，**绕开指数周期检测**。
#
# 状态向量：全组所有「活跃位」的 reg_q ⊕ reg_clk（reg_valid 对齐后恒 -1，是常数不入
# 状态）。把 reg_clk 一并纳入是因为 MCU 纹波级的 reg_clk 随状态变，是真正的状态位；
# 只取 reg_q 会让拍间映射不闭合。输入冻结（自治链无世界反馈）时 f(s) 为 GF(2) 仿射。
#
# 提取方式（黑盒探针，不依赖网表解析）：
#   z = f(0)；对每个基向量 e_j 探针得 f(e_j)，列 A_j = f(e_j) ⊕ z。
#   叠加性抽检 f(e_j⊕e_l) == f(e_j)⊕f(e_l)⊕z 验证仿射；不满足 → disabled 回退。
#   增广矩阵 M = [[A,b],[0,1]]（D+1 维，多字位掩码行），M^K·[s0,1] = [s(K),1]。
#
# 代价：提取 D+1 次整链拍（一次性）；矩阵幂预计算 O(D²·words·logK)；每次跳 O(D·words·logK)。
# 大场景（88LED D≈2118）的提取/幂预计算需原生加速（P4），本期 max_dim 限额内纯 GDScript
# 验证正确性（MCU+8LED D=198 可用）。正确性由 test_affine_chain_ff 对拍把关。
#
# 安全边界（advance 返回 false 一拍不动，调用方回退逐拍）：
#   * 有机器人动作 / 非批量 IO 台 → 回退。
#   * 状态维 D > max_dim → 回退（待原生）。
#   * 叠加性抽检失败（非仿射）→ disabled 回退。
#   * 占格代次 _dir_gen 变 → 调用方 reset()。
#
# 与用户自有文件关系：只读组合 SWIoBatch / 实体层公开方法，不改 sw_fast_forward.gd。
# ============================================================================

var sys = null
var enabled: bool = true
var max_dim: int = 1024           # 状态维上限（常量位剪枝后；超过快速回退，避免大链提取尖峰）
var disabled: bool = false
var perf_jumped: int = 0
var last_advance_jumped: int = 0  # 本次 advance 里「虚拟跳」的拍数（其余为提取/实跑）
var fail_reason: String = ""
var dim: int = 0                  # 状态维 D（reg_q 活跃位 + reg_clk 活跃位）
var tier_name: String = ""

var _last_gen: int = -1
var _groups: Array = []
var _ents: Array = []
var _qmap: Array = []             # 全局 q 位 idx -> [bb, reg, bit]
var _clkmap: Array = []           # 全局 clk 位 idx -> [bb, reg, bit]
var _base_inputs: Array = []      # 每台 IO 冻结输入电平
var _const_entries: Array = []    # 剪枝掉的常量位 [bb,reg,bit,is_clk,val]，跳拍后写恒定值
var _words: int = 0               # 状态字数 ceil(D/64)
var _awords: int = 0              # 增广字数 ceil((D+1)/64)
var _powers: Array = []           # M^(2^p)，每项 Array[PackedInt64Array 行]
var _ready: bool = false
var _probe_beats: int = 0         # 提取累计探针拍数（诊断）


func reset() -> void:
	disabled = false
	fail_reason = ""
	_ready = false
	_powers = []
	_qmap = []
	_clkmap = []
	_base_inputs = []
	_const_entries = []
	dim = 0
	_probe_beats = 0
	tier_name = ""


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


func _step_beat() -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


# 建立状态位映射（reg_q 活跃位 + reg_clk 活跃位）与冻结输入。
func _build_map() -> void:
	_qmap = []
	_clkmap = []
	for g in _groups:
		var nb: int = g.next_bit
		for bb in g.batches:
			var k: int = bb.expr.reg_count()
			for r in k:
				for b in nb:
					_qmap.append([bb, r, b])
			for r in k:
				for b in nb:
					_clkmap.append([bb, r, b])
	dim = _qmap.size() + _clkmap.size()
	_words = (dim + 63) >> 6
	_awords = (dim + 1 + 63) >> 6
	_base_inputs = []
	for e in _ents:
		var lv := PackedInt32Array()
		for nm in e.bundle.input_names():
			lv.append(int(sys.call("read_input_level", e, nm)))
		_base_inputs.append(lv)


func _read_state() -> PackedInt64Array:
	var s := PackedInt64Array()
	s.resize(_words)
	for idx in _qmap.size():
		var m: Array = _qmap[idx]
		var bb = m[0]
		if bb.reg_bit(int(m[1]), int(m[2])) != 0:
			s[idx >> 6] |= (1 << (idx & 63))
	var qn: int = _qmap.size()
	for idx in _clkmap.size():
		var m: Array = _clkmap[idx]
		var bb = m[0]
		var r: int = int(m[1])
		var b: int = int(m[2])
		var v: int = (bb.reg_clk[r * bb.words + (b >> 6)] >> (b & 63)) & 1
		if v != 0:
			var gi: int = qn + idx
			s[gi >> 6] |= (1 << (gi & 63))
	return s


func _write_state(s: PackedInt64Array) -> void:
	for idx in _qmap.size():
		var m: Array = _qmap[idx]
		var bb = m[0]
		var r: int = int(m[1])
		var b: int = int(m[2])
		var wi: int = r * bb.words + (b >> 6)
		var mask: int = 1 << (b & 63)
		var v: int = (s[idx >> 6] >> (idx & 63)) & 1
		if v != 0:
			bb.reg_q[wi] |= mask
		else:
			bb.reg_q[wi] &= ~mask
	var qn: int = _qmap.size()
	for idx in _clkmap.size():
		var m: Array = _clkmap[idx]
		var bb = m[0]
		var r: int = int(m[1])
		var b: int = int(m[2])
		var wi: int = r * bb.words + (b >> 6)
		var mask: int = 1 << (b & 63)
		var gi: int = qn + idx
		var v: int = (s[gi >> 6] >> (gi & 63)) & 1
		if v != 0:
			bb.reg_clk[wi] |= mask
		else:
			bb.reg_clk[wi] &= ~mask
		bb.reg_valid[wi] = -1
	# 剪枝掉的常量位写恒定值（reg_q/reg_clk），保证输出/灯色与逐拍一致
	for ce in _const_entries:
		var bb = ce[0]
		var wi: int = int(ce[1]) * bb.words + (int(ce[2]) >> 6)
		var mask: int = 1 << (int(ce[2]) & 63)
		var arr: PackedInt64Array = bb.reg_clk if bool(ce[3]) else bb.reg_q
		if int(ce[4]) != 0:
			arr[wi] |= mask
		else:
			arr[wi] &= ~mask
		if bool(ce[3]):
			bb.reg_valid[wi] = -1
	for g in _groups:
		for bb in g.batches:
			for x in bb.words:
				bb.mark_word_dirty(x)


func _restore_inputs() -> void:
	for ei in _ents.size():
		var e = _ents[ei]
		var names: Array = e.bundle.input_names()
		var lv: PackedInt32Array = _base_inputs[ei]
		for i in names.size():
			e.bundle.set_input(names[i], int(lv[i]))


# 清零 GDScript 簿记缓存：方向链「上次推送值」dir_sent + 脏集 _io_dirty。
# 探针之间必须清，否则 _step_dir_links 按旧 sent 跳过推送、_flush_io_dirty 漏补算，
# f(s) 会依赖上一探针的历史 → 非确定 → 叠加性失败。位平面稳态跳过由 _write_state
# 的 mark_word_dirty 强制全量重算，无需在此处理。
func _reset_bookkeeping() -> void:
	for e in sys._dir_ents:
		if e == null:
			continue
		for d in e.dir_sent.size():
			var sent = e.dir_sent[d]
			if sent == null:
				continue
			for i in sent.size():
				sent[i] = [-1, 0]
	sys._io_dirty = []


# 黑盒探针：从状态 s 跑一整拍，读回下一状态。输入冻结、reg_valid 归一、簿记清零，确定性。
func _probe(s: PackedInt64Array) -> PackedInt64Array:
	_write_state(s)
	_restore_inputs()
	_reset_bookkeeping()
	_step_beat()
	_probe_beats += 1
	return _read_state()


func _xor(a: PackedInt64Array, b: PackedInt64Array) -> PackedInt64Array:
	var r := PackedInt64Array()
	r.resize(a.size())
	for i in a.size():
		r[i] = a[i] ^ b[i]
	return r


func _get_bit(s: PackedInt64Array, i: int) -> int:
	return (s[i >> 6] >> (i & 63)) & 1


# 提取仿射矩阵并验证叠加性。成功置 _ready。
func _extract() -> bool:
	var zero := PackedInt64Array()
	zero.resize(_words)
	var z: PackedInt64Array = _probe(zero)
	# 列 A_j = f(e_j) ⊕ z
	var cols: Array = []
	for j in dim:
		var ej := PackedInt64Array()
		ej.resize(_words)
		ej[j >> 6] = 1 << (j & 63)
		var nj: PackedInt64Array = _probe(ej)
		cols.append(_xor(nj, z))
	# 叠加性抽检（前若干对 + 跨度对）：f(ej⊕el) == f(ej)⊕f(el)⊕z
	var pairs: Array = []
	for j in mini(dim, 8):
		for l in range(j + 1, mini(dim, 8)):
			pairs.append([j, l])
	if dim > 8:
		pairs.append([0, dim - 1])
		pairs.append([dim / 2, dim - 1])
	for pr in pairs:
		var j: int = pr[0]
		var l: int = pr[1]
		var ejl := PackedInt64Array()
		ejl.resize(_words)
		ejl[j >> 6] |= 1 << (j & 63)
		ejl[l >> 6] |= 1 << (l & 63)
		var got: PackedInt64Array = _probe(ejl)
		# 期望 = cols[j] ⊕ cols[l] ⊕ z
		var want: PackedInt64Array = _xor(_xor(cols[j], cols[l]), z)
		if str(got) != str(want):
			fail_reason = "not affine (superposition fails at %d,%d)" % [j, l]
			return false
	# 常量位剪枝：下一态恒定的状态位（A 的整行全 0）不参与动态，从状态向量里去掉，
	# 把它对其它行的贡献折进常数列 b。长链（MCU+100LED）里大量寄存器位是常量/死位，
	# 剪枝后状态维 D 大幅缩小，矩阵幂才付得起（否则 D≈数千、纯 GDScript 幂预计算太慢）。
	var acc := PackedInt64Array()
	acc.resize(_words)
	for j in dim:
		var cj: PackedInt64Array = cols[j]
		for x in _words:
			acc[x] |= cj[x]
	var keep: Array = []
	var const_val: Dictionary = {}
	for i in dim:
		if _get_bit(acc, i) == 0:
			const_val[i] = _get_bit(z, i)
		else:
			keep.append(i)
	if keep.is_empty():
		fail_reason = "all state bits constant"
		return false
	# 被剪掉的常量位：跳拍后也要把它们写成恒定值（否则残留探针值污染输出/灯色）
	var old_q0: int = _qmap.size()
	_const_entries = []
	for c in const_val:
		var m: Array
		var is_clk: bool = c >= old_q0
		if is_clk:
			m = _clkmap[c - old_q0]
		else:
			m = _qmap[c]
		_const_entries.append([m[0], int(m[1]), int(m[2]), is_clk, int(const_val[c])])
	# 重建状态位映射（只留 kept 位，q 在前 clk 在后，顺序不变）
	var old_q: int = _qmap.size()
	var nq: Array = []
	var nc: Array = []
	for i in keep:
		if i < old_q:
			nq.append(_qmap[i])
		else:
			nc.append(_clkmap[i - old_q])
	_qmap = nq
	_clkmap = nc
	var old_dim: int = dim
	dim = keep.size()
	_words = (dim + 63) >> 6
	_awords = (dim + 1 + 63) >> 6
	var newidx: Dictionary = {}
	for ni in keep.size():
		newidx[keep[ni]] = ni
	# 增广矩阵 M（D'+1 行）：行 i 的位 j = A[i][j]；常数列 = z_i ⊕ 折入的常量位贡献
	var M: Array = []
	for oi in keep:
		var i: int = newidx[oi]
		var row := PackedInt64Array()
		row.resize(_awords)
		for oj in keep:
			if _get_bit(cols[oj], oi) != 0:
				var j: int = newidx[oj]
				row[j >> 6] |= 1 << (j & 63)
		var b: int = _get_bit(z, oi)
		for c in const_val:
			if _get_bit(cols[c], oi) != 0:
				b ^= int(const_val[c])
		if b != 0:
			row[dim >> 6] |= 1 << (dim & 63)
		M.append(row)
	var last := PackedInt64Array()
	last.resize(_awords)
	last[dim >> 6] = 1 << (dim & 63)
	M.append(last)
	_powers = [M]
	_ready = true
	tier_name = "affine-matrix(%d/%d)" % [dim, old_dim]
	return true


# GF(2) 多字矩阵乘 R = A·B（行位掩码：R[i] = ⊕_{j∈A[i]} B[j]）
func _mat_mul(A: Array, B: Array) -> Array:
	var n: int = A.size()
	var w: int = _awords
	var R: Array = []
	for i in n:
		var acc := PackedInt64Array()
		acc.resize(w)
		var a: PackedInt64Array = A[i]
		for x in w:
			var bits: int = a[x]
			while bits != 0:
				var low: int = bits & -bits
				var j: int = x * 64 + _bit_index(low)
				var bj: PackedInt64Array = B[j]
				for y in w:
					acc[y] ^= bj[y]
				bits &= bits - 1
		R.append(acc)
	return R


func _bit_index(bit: int) -> int:
	var i: int = 0
	while (1 << i) != bit:
		i += 1
	return i


# v' = M·v（GF(2)，v 为增广状态字数组）
func _mat_vec(M: Array, v: PackedInt64Array) -> PackedInt64Array:
	var out := PackedInt64Array()
	out.resize(_awords)
	for i in M.size():
		var row: PackedInt64Array = M[i]
		var p: int = 0
		for x in _awords:
			var t: int = row[x] & v[x]
			while t != 0:
				p ^= 1
				t &= t - 1
		if p != 0:
			out[i >> 6] |= 1 << (i & 63)
	return out


func _state_after(s0: PackedInt64Array, n: int) -> PackedInt64Array:
	var need: int = 0
	var t: int = n
	while t > 0:
		need += 1
		t >>= 1
	while _powers.size() < need:
		var last: Array = _powers[_powers.size() - 1]
		_powers.append(_mat_mul(last, last))
	# 增广 v = [s0, 1]
	var v := PackedInt64Array()
	v.resize(_awords)
	for x in _words:
		v[x] = s0[x]
	v[dim >> 6] |= 1 << (dim & 63)
	var i: int = 0
	var nn: int = n
	while nn > 0:
		if (nn & 1) != 0:
			v = _mat_vec(_powers[i], v)
		nn >>= 1
		i += 1
	# 取低 D 位
	var r := PackedInt64Array()
	r.resize(_words)
	for x in _words:
		r[x] = v[x]
	# 清掉第 D 位（若落在最后一个字内）
	var hi: int = dim & 63
	if hi != 0:
		r[_words - 1] &= (1 << hi) - 1
	return r


# 前进 n 整拍：仿射矩阵幂直跳。返回 true=已精确前进 n 拍；false=一拍没动（回退）。
func advance(n: int) -> bool:
	fail_reason = ""
	last_advance_jumped = 0
	if not enabled or disabled or sys == null or n <= 0:
		fail_reason = "disabled/null/n<=0"
		return false
	if sys._io_ents.is_empty():
		fail_reason = "no io ents"
		return false
	for e in sys._entities:
		if not e.is_io and e.bundle != null:
			fail_reason = "robot action present"
			return false
	for e in sys._io_ents:
		if e.io_batch == null or e.bundle != e.io_slot:
			fail_reason = "non-batched io"
			return false
	_collect()
	var pb0: int = _probe_beats
	if not _ready:
		_build_map()
		if dim == 0:
			fail_reason = "empty state"
			return false
		if dim > max_dim:
			fail_reason = "dim %d > max_dim %d (needs native)" % [dim, max_dim]
			disabled = true
			return false
		if not _extract():
			disabled = true
			return false
	var s0: PackedInt64Array = _read_state()
	var sN: PackedInt64Array = _state_after(s0, n)
	_write_state(sN)
	_restore_inputs()
	for g in _groups:
		g.tick()
	sys.call("_chain_refresh_outputs")
	perf_jumped += n
	last_advance_jumped = n - (_probe_beats - pb0)
	return true