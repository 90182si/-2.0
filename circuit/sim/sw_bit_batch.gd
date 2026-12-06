class_name SWBitBatch extends RefCounted

# 位平面（bit-slice）批量求值：在**同一份 SWExprProgram** 上同时跑 N 个互不相干的实例。
#
# 为什么需要它：几十台机器人挂电路时每台每拍单独 tick 已压到 0.13ms/台，
# 但那是「台数 × 每台成本」线性增长，1 万台一拍要 1.2 秒。
# 这些机器人跑的是同一份网表，只有 clk / detect_res 这些**输入**不同（寄存器状态也不同），
# 于是把「一个 slot 的 1/0」压成「一个 64 位字的第 b 位 = 第 b 台」，
# 一条表达式一次位运算就同时算完 64 台 —— 688 条表达式 × 10000 台实测 4.6ms/遍。
#
# ⚠ 为什么建在 SWExprProgram 上而不是 gate 表：
#   生产默认走表达式后端（SWLogicRuntime._expr_active），实测两者在计数器电路上
#   多拍之后会分叉（gate 表 245 个 slot 与表达式后端不一致）。批量路径必须与
#   玩家实际看到的那条后端逐位一致，否则就是「机器人在多人场景里行为不一样」。
#
# 语义与 SWExprProgram.tick/apply_q/latch 严格一致（test_robot_bit_batch 逐位对拍）：
# - 组合：按编译期分好的 op 段（NOT / AND / ALIAS / CONST）逐字位运算；
# - 寄存器：clk 读本拍、D 读拍前快照；首拍只对齐不采样；上升沿（0→1）采样 q = D；
# - Q 本拍真的翻了就再算一遍组合，下游当拍即见新电平。

var expr: SWExprProgram = null
# 已分配容量对应的字数（每 slot 占 words 个字）
var words: int = 0
var slot_count: int = 0
# ⚠ 为什么用**单块缓冲原地求值**，而不是 ping-pong：
#   电路里的反馈环在拓扑序里被切开，环上节点读到的就是「自己上一拍的旧值」。
#   原地求值天然就是这个语义（没被本拍写到的 slot 保留上一拍结果）；
#   换成双缓冲后环上读到的是上上拍，实跪 47 个 slot 立即分叉。
var buf := PackedInt64Array()   # 单缓冲：本拍工作区，也是「上一拍结果」
var d_snap := PackedInt64Array() # 锁存用的 D 拍前快照（每寄存器 words 个字）
# 每寄存器三张平面：Q、上一次 clk、是否已对齐（-1 = 全部实例都已对齐）
var reg_q := PackedInt64Array()
var reg_clk := PackedInt64Array()
var reg_valid := PackedInt64Array()

# ===== 字级稳态跳过（opt-in）=====
# 每个 64 位字（64 台）记「是否需要求值」。判据必须是**真不动点**：
# 本拍无数据输入变化，且求值后整字没有任何 slot 变化。
# ⚠ 不能只看「Q 未翻」：单缓冲原地求值下反馈环节点读自己的旧值，
#   每拍求值都是一次迭代，输入/Q 不变时中间节点仍可能逐拍收敛（实测分叉）。
# 只跳 _apply_q/_eval（贵），_snap_d/_latch 仍全字跑（便宜，且保证稳态字的
# clk 相位持续更新、D 快照不陈旧，重新激活时不会误判上升沿/采错 D）。
# clk 写不记脏（全局每拍都翻）。
var steady_skip: bool = false
var _is_clk := PackedByteArray()
var _wact := PackedByteArray()   # 1 = 本拍要求值
var _wdirty := PackedByteArray() # 1 = 本拍有数据输入变化
var _wchg := PackedByteArray()   # 1 = 本拍求值后整字有 slot 变化
var _wsnap := PackedInt64Array() # 求值前快照（只拍活跃字，用于不动点判定）
var _partial: bool = false
var _wl: Array = []

# ===== 原生求值器（GDExtension，可选）=====
# 存在时整拍（快照/Q 写回/组合/锁存/稳态簿记）在 C++ 里跑；不存在时回退
# 下面的 GDScript 实现，两者逐位一致（test_robot_bit_batch 对拍把关）。
# 平面所有权仍在本对象：每拍按值交给 C++、算完逐个接回（每张一次 COW detach）。
var _native = null
var using_native: bool = false
var _native_active := PackedInt32Array()  # 活跃字下标缓冲（复用，空 = 全字）
var _native_regs_ok: bool = false         # 寄存器表已灌进原生（整拍快路径的前提）


func setup(e: SWExprProgram, capacity: int) -> void:
	expr = e
	words = 0
	buf = PackedInt64Array()
	d_snap = PackedInt64Array()
	reg_q = PackedInt64Array()
	reg_clk = PackedInt64Array()
	reg_valid = PackedInt64Array()
	slot_count = 0 if e == null else e.value_space()
	_is_clk = PackedByteArray()
	_is_clk.resize(slot_count)
	if e != null:
		for s in e.lock_clk_slot:
			if s >= 0 and s < slot_count:
				_is_clk[s] = 1
	_attach_native()
	ensure_capacity(capacity)


# 挂接原生批量求值器：段表布局与 SWExprProgram.attach_native 完全一致。
# 单 Array 传参（多 packed array 形参会坏栈，见 SWExprEval::upload 注释）
func _attach_native() -> void:
	_native = null
	using_native = false
	if expr == null or not ClassDB.class_exists("SWBitBatchEval"):
		return
	var ev = ClassDB.instantiate("SWBitBatchEval")
	if ev == null:
		return
	var tables: Array = [
		expr.op_seg_kind, expr.op_seg_start, expr.op_seg_count,
		expr.seg_dst, expr.seg_src0, expr.seg_src1,
		expr.seg_n, expr.seg_off, expr.seg_const,
		expr.src_flat, expr.extra_start, expr.extra_dst,
		expr.primary, expr.expr_count,
	]
	if not ev.upload(tables):
		return
	# 整拍快路径还要寄存器元数据（q/clk/d slot，按寄存器序号对齐）
	_native_regs_ok = bool(ev.upload_regs([
			expr.lock_q_slot, expr.lock_clk_slot, expr.lock_d_slot]))
	_native = ev
	using_native = true


func is_usable() -> bool:
	return expr != null and slot_count > 0


# 扩容（保留已有个例的寄存器状态）：台数只增不减时走这里
func ensure_capacity(capacity: int) -> void:
	var w: int = (maxi(capacity, 1) + 63) >> 6
	if w <= words:
		return
	var old_words: int = words
	var nbuf := PackedInt64Array()
	nbuf.resize(slot_count * w)
	if old_words > 0:
		for s in slot_count:
			var src: int = s * old_words
			var dst: int = s * w
			for k in old_words:
				nbuf[dst + k] = buf[src + k]
	buf = nbuf
	var rn: int = expr.reg_count() if expr != null else 0
	var nq := PackedInt64Array()
	nq.resize(rn * w)
	var nclk := PackedInt64Array()
	nclk.resize(rn * w)
	var nvalid := PackedInt64Array()
	nvalid.resize(rn * w)
	var ndsnap := PackedInt64Array()
	ndsnap.resize(rn * w)
	if old_words > 0:
		for i in rn:
			for k in old_words:
				nq[i * w + k] = reg_q[i * old_words + k]
				nclk[i * w + k] = reg_clk[i * old_words + k]
				nvalid[i * w + k] = reg_valid[i * old_words + k]
				ndsnap[i * w + k] = d_snap[i * old_words + k]
	reg_q = nq
	reg_clk = nclk
	reg_valid = nvalid
	d_snap = ndsnap
	var old_w: int = _wact.size()
	_wact.resize(w)
	_wdirty.resize(w)
	_wchg.resize(w)
	for x in range(old_w, w):
		_wact[x] = 1
		_wdirty[x] = 1
	_wsnap.resize(slot_count * w)
	words = w


# 清掉一台（实例位）的全部状态：删机器人后它那个 bit 变成「无输入无输出」的空洞。
# 槽位不回收（回收要搬动上万台的状态），空洞只在 64 位字里占一 bit，忽略不计
func clear_bit(bit: int) -> void:
	if words <= 0:
		return
	var o: int = bit >> 6
	var m: int = 1 << (bit & 63)
	var im: int = ~m
	for s in slot_count:
		var base: int = s * words + o
		buf[base] = buf[base] & im
	var rn: int = expr.reg_count() if expr != null else 0
	for i in rn:
		var k: int = i * words + o
		reg_q[k] = reg_q[k] & im
		reg_clk[k] = reg_clk[k] & im
		reg_valid[k] = reg_valid[k] & im
	if steady_skip:
		# 清位改了输入电平，该字必须重新求值
		_wdirty[o] = 1
		_wact[o] = 1


func reset_all() -> void:
	buf.fill(0)
	d_snap.fill(0)
	reg_q.fill(0)
	reg_clk.fill(0)
	reg_valid.fill(0)
	if steady_skip:
		_wdirty.fill(1)
		_wact.fill(1)
		_wchg.fill(1)


# 写一个源 slot 的第 bit 位（clk / detect_res 这类来自机器人自身的输入）
func write_slot_bit(slot: int, bit: int, level: int) -> void:
	if slot < 0 or slot >= slot_count or words <= 0:
		return
	var o: int = slot * words + (bit >> 6)
	var m: int = 1 << (bit & 63)
	if steady_skip and _is_clk[slot] == 0:
		var widx: int = bit >> 6
		var old: int = (buf[o] >> (bit & 63)) & 1
		if old != (1 if level != 0 else 0):
			_wdirty[widx] = 1
			_wact[widx] = 1
	if level != 0:
		buf[o] = buf[o] | m
	else:
		buf[o] = buf[o] & ~m


# 外部直写 buf 后补记脏（flush_res_codes 整字拷检测码用）：该字下拍必须重新求值
func mark_word_dirty(x: int) -> void:
	if x >= 0 and x < words:
		_wdirty[x] = 1
		_wact[x] = 1


# 读一个 slot 的第 bit 位（读的是本拍结果）
func read_slot_bit(slot: int, bit: int) -> int:
	if slot < 0 or slot >= slot_count or words <= 0:
		return 0
	return int((buf[slot * words + (bit >> 6)] >> (bit & 63)) & 1)


# ===== 九张平面搬运（跨语言调用前拼装 / 调用后接回）=====
# SWIoBatchGlue 按固定序收发这九张。在类内集中搬而不是外面逐个 `bb.xxx`，
# 是因为从外部访问是动态属性查表：27 次读写实测 ~26 µs/拍，占 io 记账一成多；
# 在类内是静态访问（属性已带类型），同一批操作降到几 µs。
# 按下标写入「本批次的平面段」（planes 已 resize 到 9*批次，idx = 本批次序号）
func append_planes(planes: Array, steadies: PackedByteArray, idx: int) -> void:
	var base: int = idx * 9
	planes[base] = buf
	planes[base + 1] = d_snap
	planes[base + 2] = reg_q
	planes[base + 3] = reg_clk
	planes[base + 4] = reg_valid
	planes[base + 5] = _wsnap
	planes[base + 6] = _wact
	planes[base + 7] = _wdirty
	planes[base + 8] = _wchg
	steadies[idx] = 1 if steady_skip else 0


# 接回胶水返回的九张平面（base 为本次批次在本类平面段里的起点）
func take_planes(out: Array, base: int) -> void:
	buf = out[base + 0]
	d_snap = out[base + 1]
	reg_q = out[base + 2]
	reg_clk = out[base + 3]
	reg_valid = out[base + 4]
	_wsnap = out[base + 5]
	_wact = out[base + 6]
	_wdirty = out[base + 7]
	_wchg = out[base + 8]


# 一拍：D 快照 → Q 写回 → 组合 → 锁存（Q 翻了就再跑一遍组合）
func tick() -> void:
	if expr == null or words <= 0:
		return
	# 原生整拍快路径：快照/求值/锁存/稳态簿记全在 C++ 里走完，
	# 九张平面按值交出、算完逐个接回（引用交换）。语义与下面兜底逐条一致
	if _native != null and _native_regs_ok:
		var out: Array = _native.tick_planes([
				buf, d_snap, reg_q, reg_clk, reg_valid,
				_wsnap, _wact, _wdirty, _wchg],
				words, slot_count, steady_skip)
		buf = out[0]
		d_snap = out[1]
		reg_q = out[2]
		reg_clk = out[3]
		reg_valid = out[4]
		_wsnap = out[5]
		_wact = out[6]
		_wdirty = out[7]
		_wchg = out[8]
		return
	if steady_skip:
		_wl.clear()
		for x in words:
			if _wact[x] != 0:
				_wl.append(x)
		_partial = _wl.size() < words
		_wchg.fill(0)
		# 求值前快照（只拍活跃字）：求值后逐字比对，零变化才是真不动点
		var w: int = words
		for s in slot_count:
			var base: int = s * w
			for x in _wl:
				_wsnap[base + x] = buf[base + x]
	else:
		_partial = false
	_snap_d()
	_apply_q()
	_eval()
	if steady_skip:
		_mark_changed()
	if _latch():
		_apply_q()
		_eval()
		if steady_skip:
			_mark_changed()
	if steady_skip:
		for x in words:
			# 无输入变化且求值零变化 = 真不动点 → 下拍跳过；否则保持活跃
			_wact[x] = 0 if (_wdirty[x] == 0 and _wchg[x] == 0) else 1
			_wdirty[x] = 0


# 整拍打包：clk 写 0/1 两个相位一次跨语言调用跑完（原生 tick_beat）。
# 语义 = 「clk 写 0; tick(); clk 写 1; tick()」逐位一致（test_bit_batch_multi 对拍）。
# 省的是每拍第二次 Array 往返与九张平面的二次 detach —— 上千台时这份搬运能占到
# 每拍成本的一半。⚠ clk_slot 必须是真时钟源：写 clk 按约定不记脏（与组层 fill_flat 同口径）。
func tick_beat(clk_slot: int) -> void:
	if expr == null or words <= 0 or clk_slot < 0 or clk_slot >= slot_count:
		return
	if _native != null and _native_regs_ok and _native.has_method("tick_beat"):
		var out: Array = _native.tick_beat([
				buf, d_snap, reg_q, reg_clk, reg_valid,
				_wsnap, _wact, _wdirty, _wchg],
				words, slot_count, steady_skip, clk_slot)
		buf = out[0]
		d_snap = out[1]
		reg_q = out[2]
		reg_clk = out[3]
		reg_valid = out[4]
		_wchg = out[8]
		# steady 关时原生不碰 _wsnap（返回的是传进去的同一个引用），但兜底换
		# 实现时尺寸仍要对，这里只在 steady 开启时接回，避免接成空数组
		if steady_skip:
			_wsnap = out[5]
		_wact = out[6]
		_wdirty = out[7]
		return
	var base: int = clk_slot * words
	for x in words:
		buf[base + x] = 0
	tick()
	for x in words:
		buf[base + x] = -1
	tick()


# 求值后与快照比对：任何 slot 变了就记该字「未收敛」（含反馈环的逐拍迭代）。
# 字主序 + 早退：活跃字大多在前几个 slot 就能判出变化，不用扫完全部 slot
func _mark_changed() -> void:
	var w: int = words
	for x in _wl:
		if _wchg[x] != 0:
			continue
		for s in slot_count:
			var o: int = s * w + x
			if buf[o] != _wsnap[o]:
				_wchg[x] = 1
				break


# 锁存的 D 要读「拍前值」：组合会把 D 所在 slot 覆盖掉，所以先拍一张。
# ⚠ 必须全字拍（不能只拍活跃字）：_latch 全字跑，被跳过的字若 d_snap 陈旧
# （极端：从未求值过的字快照还是全 0），上升沿会采错 D。快照只是每寄存器
# 搬 words 个字，比 _eval 便宜几个量级，不构成跳过收益的损失
func _snap_d() -> void:
	var d_slots := expr.lock_d_slot
	var w: int = words
	for i in d_slots.size():
		var s: int = d_slots[i]
		if s < 0:
			for x in w:
				d_snap[i * w + x] = 0
			continue
		for x in w:
			d_snap[i * w + x] = buf[s * w + x]


# 组合求值：按 op 段逐字位运算。
# ⚠ 这里**不能**把 buf 取成局部变量：PackedInt64Array 是写时复制，
#   局部别名一写就整块复制（1 万台 = 880KB × 每段），必须直接索引成员
func _eval() -> void:
	# 原生快路径：整遍三重循环在 C++ 里跑。active 空 = 全字；部分活跃时传字下标。
	# ⚠ buf 会被 C++ 写时复制后返回新引用，必须接回成员；不能先取局部别名
	if _native != null:
		if _partial:
			_native_active.resize(_wl.size())
			for i in _wl.size():
				_native_active[i] = _wl[i]
		else:
			_native_active.resize(0)
		buf = _native.eval(buf, words, _native_active)
		return
	var starts := expr.op_seg_start
	var counts := expr.op_seg_count
	var kinds := expr.op_seg_kind
	var d_all := expr.seg_dst
	var s0_all := expr.seg_src0
	var s1_all := expr.seg_src1
	var n_all := expr.seg_n
	var off_all := expr.seg_off
	var c_all := expr.seg_const
	var flat_all := expr.src_flat
	var w: int = words
	# 稳态跳过：只求值活跃字（_wl），其余字的 buf 保留上拍结果（不动点，值本来就对）
	var wit = _wl if _partial else range(w)
	for seg in kinds.size():
		var kind: int = kinds[seg]
		var base: int = starts[seg]
		var end: int = base + counts[seg]
		if kind == SWExprProgram.EX_NOT:
			for k in range(base, end):
				var d: int = d_all[k] * w
				var s0: int = s0_all[k] * w
				for x in wit:
					buf[d + x] = ~buf[s0 + x]
		elif kind == SWExprProgram.EX_AND:
			for k in range(base, end):
				var d: int = d_all[k] * w
				var ln: int = n_all[k]
				if ln == 2:
					var s0: int = s0_all[k] * w
					var s1: int = s1_all[k] * w
					for x in wit:
						buf[d + x] = buf[s0 + x] & buf[s1 + x]
				elif ln == 1:
					var s0: int = s0_all[k] * w
					for x in wit:
						buf[d + x] = buf[s0 + x]
				elif ln == 0:
					for x in wit:
						buf[d + x] = 0
				else:
					var off: int = off_all[k]
					var s0: int = flat_all[off] * w
					for x in wit:
						buf[d + x] = buf[s0 + x]
					for j in range(1, ln):
						var sp: int = flat_all[off + j] * w
						for x in wit:
							buf[d + x] = buf[d + x] & buf[sp + x]
		elif kind == SWExprProgram.EX_ALIAS:
			for k in range(base, end):
				var d: int = d_all[k] * w
				var s0: int = s0_all[k] * w
				for x in wit:
					buf[d + x] = buf[s0 + x]
		else:   # EX_CONST
			for k in range(base, end):
				var d: int = d_all[k] * w
				var v: int = 0
				if c_all[k] != 0:
					v = -1
				for x in wit:
					buf[d + x] = v
	# 附加写目标：同一表达式服务的其余 slot 跟着主目标走
	var extra_n: int = expr.extra_dst.size()
	if extra_n > 0:
		var xd := expr.extra_dst
		var xs := expr.extra_start
		var pri := expr.primary
		for i in expr.expr_count:
			var s: int = xs[i]
			var e2: int = xs[i + 1]
			if s == e2:
				continue
			var p: int = pri[i] * w
			for j in range(s, e2):
				var dd: int = xd[j] * w
				for x in wit:
					buf[dd + x] = buf[p + x]


# 把已锁存的 Q 写进工作区（组合读到的就是它）
func _apply_q() -> void:
	var q_slots := expr.lock_q_slot
	var w: int = words
	var it = _wl if _partial else range(w)
	for i in q_slots.size():
		var d: int = q_slots[i] * w
		var s: int = i * w
		for x in it:
			buf[d + x] = reg_q[s + x]


# 锁存：clk 读本拍（buf），D 读拍前快照（d_snap）。返回是否有寄存器 Q 真的翻了
func _latch() -> bool:
	var q_slots := expr.lock_q_slot
	var clk_slots := expr.lock_clk_slot
	var d_slots := expr.lock_d_slot
	var w: int = words
	var changed: bool = false
	for i in q_slots.size():
		var clk_slot: int = clk_slots[i]
		var d_slot: int = d_slots[i]
		var base: int = i * w
		for x in w:
			var clk_v: int = 0 if clk_slot < 0 else buf[clk_slot * w + x]
			# ⚠ d_snap 是按**寄存器序号**紧凑存的（每寄存器 w 个字），不是按 slot 编号
			var d_v: int = 0 if d_slot < 0 else d_snap[i * w + x]
			# 首拍（valid = 0）只对齐 last_clk，不采样
			var rise: int = reg_valid[base + x] & ~reg_clk[base + x] & clk_v
			var q_old: int = reg_q[base + x]
			var q_new: int = (q_old & ~rise) | (d_v & rise)
			if q_new != q_old:
				changed = true
				if steady_skip:
					# 被跳过的字也可能在上升沿翻 Q（clk 不记脏）：
					# 补进活跃列表并补拍快照，否则第二遍组合不覆盖它，
					# 下游晚一拍见新 Q，且不动点比对会拿陈旧快照误判
					if _partial and _wact[x] == 0:
						_wl.append(x)
						_wact[x] = 1
						for s in slot_count:
							_wsnap[s * w + x] = buf[s * w + x]
			reg_q[base + x] = q_new
			reg_clk[base + x] = clk_v
			reg_valid[base + x] = -1
	return changed


# 寄存器 Q 电平（排障/对拍用）
func reg_bit(i: int, bit: int) -> int:
	if expr == null or i < 0 or i >= expr.reg_count() or words <= 0:
		return 0
	return int((reg_q[i * words + (bit >> 6)] >> (bit & 63)) & 1)
