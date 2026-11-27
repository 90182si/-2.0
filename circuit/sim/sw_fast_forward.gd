class_name SWFastForward extends RefCounted
# ============================================================================
# SWFastForward —— 封装电路的「N 周期快速前进」四级策略
#
# 目标：给定一个含寄存器的封装电路，在输入冻结的前提下，一次性求出 N 个时钟
# 周期后的寄存器状态，避免逐拍模拟 N 次。
#
# 数学模型：状态向量 s = 全部寄存器 Q（k bit）。输入固定后，一个周期（一次上升沿）
# 的下一状态函数为 s' = f(s)：把 Q=s、clk=0 代入组合 DAG，读各寄存器 D 即得 s'。
# 求 s(N) 就是对 f 做「快速幂」。四级按性价比分发：
#
#   Tier1 结构闭式   O(1)        计数器 / 分频 / 移位（ANF 模式识别）
#   Tier2 仿射矩阵幂 O(k²logN)   f 为 GF(2) 仿射（ANF 无 ≥2 次项）→ 增广矩阵快速幂
#   Tier3 转移表+环  O(1) 查询   k≤16：建 2^k 转移表，函数图分解「尾+环」
#   Tier4 逐拍兜底   O(N)        其余：黑盒 f 迭代（位并行模拟的标量等价）
#
# 前提与边界：
#   * 输入必须在跳转期间冻结（base_vals）。输入若随世界反馈变化，整体不可跳。
#   * 任意非线性大电路没有通用捷径（复杂度理论的墙），落 Tier4。
#   * ANF 展开有尺寸上限，超限自动放弃 Tier1/2，落 Tier3/4。
#
# 正确性由 test_fast_forward.gd 对拍把关：state_after(s0,N) 必须等于逐拍 f 迭代 N 次。
# ============================================================================

const EX_NOT := 1
const EX_AND := 2
const EX_CONST := 3
const EX_ALIAS := 4

# ANF 单个 slot 的单项式上限：超过即放弃符号分析（防指数膨胀）
const MAX_ANF := 4096
# Tier3 状态空间上限：2^16 = 65536（转移表 ~256KB，完整结构 ~1.2MB）
const MAX_T3_K := 16

var prog: SWExprProgram = null
var k: int = 0
var q_slots := PackedInt32Array()
var d_slots := PackedInt32Array()
var clk_slot: int = -1
var base_vals := PackedInt32Array()   # 输入冻结、clk=0；Q 每次调用时覆盖
var _scratch := PackedInt32Array()    # 复用的求值缓冲，避免每拍 duplicate

var tier: int = 4
var tier_name: String = "sim"

# Tier1
var t1_kind: String = ""      # counter / shift_left / shift_right / none
var t1_serial: int = 0
# Tier2：增广矩阵 (k+1)² 的 2^i 幂，每行是一个 int 位掩码
var t2_powers: Array = []
# Tier3
var t3_next := PackedInt32Array()
var t3_mu := PackedInt32Array()
var t3_pos := PackedInt32Array()
var t3_cid := PackedInt32Array()
var t3_cycles: Array = []


# ---------------------------------------------------------------------------
# 入口：prog 为已编译的表达式程序；fixed 为长度=slot_count 的输入电平（源/clk）。
# 返回是否成功建立（k 过大且非仿射/非结构时仍会落 Tier4，返回 true）。
# ---------------------------------------------------------------------------
func setup(p: SWExprProgram, fixed: PackedInt32Array) -> bool:
	prog = p
	if prog == null:
		return false
	q_slots = prog.lock_q_slot
	d_slots = prog.lock_d_slot
	k = q_slots.size()
	clk_slot = -1
	if prog.lock_clk_slot.size() > 0:
		clk_slot = prog.lock_clk_slot[0]
	base_vals = fixed.duplicate()
	if base_vals.size() < prog.slot_count:
		base_vals.resize(prog.slot_count)
	if clk_slot >= 0:
		base_vals[clk_slot] = 0
	_scratch = base_vals.duplicate()
	if k == 0:
		tier = 1
		t1_kind = "none"
		tier_name = "closed(empty)"
		return true
	_classify()
	return true


# 黑盒下一状态：Q=s、clk=0 跑组合，读 D。
func _next(s: int) -> int:
	var v := _scratch
	for i in k:
		v[q_slots[i]] = (s >> i) & 1
	if clk_slot >= 0:
		v[clk_slot] = 0
	prog.evaluate(v)
	var out: int = 0
	for i in k:
		var d: int = d_slots[i]
		if d >= 0 and v[d] != 0:
			out |= (1 << i)
	return out


func current_state() -> int:
	var s: int = 0
	var st := prog.lock_state
	for i in k:
		if st.size() > i * 2 and st[i * 2] != 0:
			s |= (1 << i)
	return s


# 前进 n 个周期并提交回 prog 的寄存器状态（last_clk 置 1，续接真实节拍）。
func advance(n: int) -> int:
	var s := state_after(current_state(), n)
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	q.resize(k)
	lc.resize(k)
	for i in k:
		q[i] = (s >> i) & 1
		lc[i] = 1
	prog.set_lock_state(q, lc)
	return s


# ---------------------------------------------------------------------------
# 分发：ANF → Tier1/Tier2；否则 Tier3/Tier4
# ---------------------------------------------------------------------------
func _classify() -> void:
	var anf = _build_anf()
	if anf != null:
		if _try_tier1(anf):
			return
		if _try_tier2(anf):
			return
	if k <= MAX_T3_K:
		_build_tier3()
		tier = 3
		tier_name = "cycle-table"
	else:
		tier = 4
		tier_name = "sim"


# ---------------------------------------------------------------------------
# ANF（GF(2) 代数正规形）：每个 slot = {单项式掩码:1}，常数项掩码=0。
# 变量 = k 个寄存器 Q；其余源/clk 视为常数。AND=单项式按位或（x&x=x），XOR=对称差。
# ---------------------------------------------------------------------------
func _build_anf():
	var anf: Array = []
	anf.resize(prog.slot_count)
	for s in prog.slot_count:
		anf[s] = {}
	# 外部值：Q=单变量单项式；clk/源=常数
	for i in k:
		anf[q_slots[i]] = { (1 << i): 1 }
	for s in prog.slot_count:
		if prog.slot_expr[s] == -1 and anf[s].is_empty():
			anf[s] = { 0: 1 } if base_vals[s] != 0 else {}
	for ei in prog.order:
		var op: int = prog.ops[ei]
		var off: int = prog.src_offs[ei]
		var ln: int = prog.src_lens[ei]
		var dst: int = prog.primary[ei]
		var res = null
		if op == EX_CONST:
			res = { 0: 1 } if prog.const_val[ei] != 0 else {}
		elif op == EX_ALIAS:
			res = (anf[prog.src_flat[off]] as Dictionary).duplicate()
		elif op == EX_NOT:
			res = (anf[prog.src_flat[off]] as Dictionary).duplicate()
			_xor_const(res)
		elif op == EX_AND:
			res = { 0: 1 }
			for j in ln:
				res = _mul(res, anf[prog.src_flat[off + j]])
				if res == null:
					return null
		else:
			res = {}
		if res.size() > MAX_ANF:
			return null
		anf[dst] = res
	# 只取 D 的 ANF
	var out: Array = []
	for i in k:
		out.append(anf[d_slots[i]])
	return out


func _xor_const(a: Dictionary) -> void:
	if a.has(0):
		a.erase(0)
	else:
		a[0] = 1


func _mul(a: Dictionary, b: Dictionary):
	var r: Dictionary = {}
	for ma in a.keys():
		for mb in b.keys():
			var m: int = ma | mb
			if r.has(m):
				r.erase(m)
			else:
				r[m] = 1
			if r.size() > MAX_ANF:
				return null
	return r


# ---------------------------------------------------------------------------
# Tier1：结构闭式
# ---------------------------------------------------------------------------
func _try_tier1(anf: Array) -> bool:
	# 计数器（递增）：D0=1⊕Q0；Di=Qi⊕AND(Q0..Q(i-1))
	var is_counter := true
	for i in k:
		var want: Dictionary
		if i == 0:
			want = { 0: 1, 1: 1 }
		else:
			want = { (1 << i): 1, ((1 << i) - 1): 1 }
		if not _same(anf[i], want):
			is_counter = false
			break
	if is_counter:
		tier = 1; t1_kind = "counter"; tier_name = "closed(counter)"
		return true
	# 移位右：Di=Q(i+1)，末位=常数 serial
	var sr := true
	var serial_r: int = -1
	for i in k:
		if i < k - 1:
			if not _same(anf[i], { (1 << (i + 1)): 1 }):
				sr = false; break
		else:
			serial_r = _const_of(anf[i])
			if serial_r < 0:
				sr = false; break
	if sr:
		tier = 1; t1_kind = "shift_right"; t1_serial = serial_r
		tier_name = "closed(shift_r)"; return true
	# 移位左：Di=Q(i-1)，首位=常数 serial
	var sl := true
	var serial_l: int = -1
	for i in k:
		if i > 0:
			if not _same(anf[i], { (1 << (i - 1)): 1 }):
				sl = false; break
		else:
			serial_l = _const_of(anf[i])
			if serial_l < 0:
				sl = false; break
	if sl:
		tier = 1; t1_kind = "shift_left"; t1_serial = serial_l
		tier_name = "closed(shift_l)"; return true
	return false


func _const_of(a: Dictionary) -> int:
	if a.is_empty():
		return 0
	if a.size() == 1 and a.has(0):
		return 1
	return -1


func _same(a: Dictionary, b: Dictionary) -> bool:
	if a.size() != b.size():
		return false
	for m in b.keys():
		if not a.has(m):
			return false
	return true


# ---------------------------------------------------------------------------
# Tier2：仿射 → GF(2) 增广矩阵快速幂
# ---------------------------------------------------------------------------
func _try_tier2(anf: Array) -> bool:
	for i in k:
		for m in anf[i].keys():
			# 出现 ≥2 次项 → 非仿射
			if m != 0 and (m & (m - 1)) != 0:
				return false
	var n: int = k + 1
	var M := PackedInt64Array()
	M.resize(n)
	for i in k:
		var row: int = 0
		for j in k:
			if anf[i].has(1 << j):
				row |= (1 << j)
		if anf[i].has(0):
			row |= (1 << k)
		M[i] = row
	M[k] = (1 << k)
	t2_powers = [M]
	tier = 2
	tier_name = "affine-matrix"
	return true


func _mat_mul(A: PackedInt64Array, B: PackedInt64Array) -> PackedInt64Array:
	var n: int = A.size()
	var R := PackedInt64Array()
	R.resize(n)
	for i in n:
		var acc: int = 0
		var a: int = A[i]
		while a != 0:
			var j: int = a & -a
			var idx: int = _bit_index(j)
			acc ^= B[idx]
			a &= a - 1
		R[i] = acc
	return R


func _bit_index(bit: int) -> int:
	var i: int = 0
	while (1 << i) != bit:
		i += 1
	return i


func _mat_vec(M: PackedInt64Array, v: int) -> int:
	var out: int = 0
	for i in M.size():
		var x: int = M[i] & v
		var p: int = 0
		while x != 0:
			p ^= 1
			x &= x - 1
		if p != 0:
			out |= (1 << i)
	return out


# ---------------------------------------------------------------------------
# Tier3：转移表 + 函数图「尾+环」分解
# ---------------------------------------------------------------------------
func _build_tier3() -> void:
	var S: int = 1 << k
	t3_next.resize(S)
	for s in S:
		t3_next[s] = _next(s)
	t3_mu.resize(S)
	t3_pos.resize(S)
	t3_cid.resize(S)
	var color := PackedInt32Array()
	color.resize(S)
	for s in S:
		if color[s] == 2:
			continue
		var path: Array = []
		var u: int = s
		while color[u] == 0:
			color[u] = 1
			path.append(u)
			u = t3_next[u]
		if color[u] == 1:
			var idx: int = path.find(u)
			var cyc := PackedInt32Array()
			for j in range(idx, path.size()):
				cyc.append(path[j])
			var cid: int = t3_cycles.size()
			t3_cycles.append(cyc)
			for j in cyc.size():
				var c: int = cyc[j]
				t3_mu[c] = 0
				t3_pos[c] = j
				t3_cid[c] = cid
				color[c] = 2
			for j in range(idx - 1, -1, -1):
				var t: int = path[j]
				_set_tail(t, t3_next[t])
				color[t] = 2
		else:
			for j in range(path.size() - 1, -1, -1):
				var t: int = path[j]
				_set_tail(t, t3_next[t])
				color[t] = 2


func _set_tail(t: int, nxt: int) -> void:
	t3_mu[t] = t3_mu[nxt] + 1
	# 尾状态走 mu 步后落在 nxt 所在的环位置：pos 必须继承 nxt 的环内位置，
	# 否则 _t3 用 (pos + n - mu) % lam 会从环首而非真实入口起算（尾状态错拍）。
	t3_pos[t] = t3_pos[nxt]
	t3_cid[t] = t3_cid[nxt]


# ---------------------------------------------------------------------------
# 查询：s0 出发 n 个周期后的状态
# ---------------------------------------------------------------------------
func state_after(s0: int, n: int) -> int:
	if n <= 0 or k == 0:
		return s0
	match tier:
		1:
			return _t1(s0, n)
		2:
			return _t2(s0, n)
		3:
			return _t3(s0, n)
		_:
			var s: int = s0
			for _i in n:
				s = _next(s)
			return s


func _t1(s0: int, n: int) -> int:
	var mask: int = (1 << k) - 1
	match t1_kind:
		"counter":
			return (s0 + n) & mask
		"shift_right":
			if n >= k:
				return mask if t1_serial != 0 else 0
			var keep: int = s0 >> n
			var fill: int = (((1 << n) - 1) << (k - n)) if t1_serial != 0 else 0
			return keep | fill
		"shift_left":
			if n >= k:
				return mask if t1_serial != 0 else 0
			var keep: int = (s0 << n) & mask
			var fill: int = ((1 << n) - 1) if t1_serial != 0 else 0
			return keep | fill
		_:
			return s0


func _t2(s0: int, n: int) -> int:
	# 按需扩幂表到 n 的最高位
	var need: int = 0
	var t: int = n
	while t > 0:
		need += 1
		t >>= 1
	while t2_powers.size() < need:
		var last: PackedInt64Array = t2_powers[t2_powers.size() - 1]
		t2_powers.append(_mat_mul(last, last))
	var v: int = s0 | (1 << k)
	var i: int = 0
	var nn: int = n
	while nn > 0:
		if (nn & 1) != 0:
			v = _mat_vec(t2_powers[i], v)
		nn >>= 1
		i += 1
	return v & ((1 << k) - 1)


func _t3(s0: int, n: int) -> int:
	var mu: int = t3_mu[s0]
	if n < mu:
		var s: int = s0
		for _i in n:
			s = t3_next[s]
		return s
	var cid: int = t3_cid[s0]
	var cyc: PackedInt32Array = t3_cycles[cid]
	var lam: int = cyc.size()
	var idx: int = (t3_pos[s0] + (n - mu)) % lam
	return cyc[idx]