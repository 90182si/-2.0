class_name SWIoBatch extends RefCounted

# 数据链物品（LED / 主控）的位平面批量求值：同一条 .swcir 绑给很多台时，
# 把「第 b 台的一根线」压进 64 位字的第 b 位，一份表达式一次位运算算完 64 台。
#
# 为什么值得单开一套（而不是复用机器人的 SWBitBatchGroup）：
#   机器人那套的接口合同是 detect_* / move / rotation / clk，胶水（转置、动作位图、
#   检测码灌入）全绑在这些名字上；数据链物品只有 clk / led_in / data_out / led_out_*。
#   共用一个组只会让每台白跑一遍机器人那套逻辑，还得背它的 prepare 约束。
#
# 语义要和 SWCircuitBundle.tick_fast() 逐位一致（见 test_io_batch_parity）：
#   * 组合按编译期分段求值；
#   * 寄存器 clk 读本拍、D 读拍前快照，上升沿锁存，Q 翻了当拍再算一遍组合；
#   * 纹波接法（寄存器用别的寄存器 Q 当时钟）要连推多轮，直到寄存器状态不动 ——
#     这正是 SWCircuitBundle._cascade_regs 干的事，这里按子电路各做一遍；
#   * 有组合环（编译期 loop_slot_flags 非空）的再迭代到输出不再变。
const BIT_BATCH := preload("res://domain/circuit/sim/sw_bit_batch.gd")

const CASCADE_CAP: int = 12
const SETTLE_CAP: int = 6

var subs: Array = []          # SWCircuitBundle 模板（同一份 .swcir 的子电路）
var batches: Array = []       # 与 subs 一一对应
var supported: bool = true
var capacity: int = 0
var next_bit: int = 0

var _cascade := PackedByteArray()   # 每子电路：寄存器时钟是否来自别的寄存器
var _loop := PackedByteArray()      # 每子电路：编译期是否判定有组合环
var _seeds: Array = []              # 每子电路：模板读档时的源电平（新槽位照抄）
var _in_pairs: Dictionary = {}      # "sub|name" -> PackedInt32Array [sub,slot,...]
var _out_slots: Dictionary = {}     # "sub|name" -> PackedInt32Array [slot,...]
# 名字 -> 平坦下标 [bb 下标, slot*words+word, ...]。
# 每台每拍要写 2 次 clk、读 3~6 个输出：走 "sub|name" 字符串拼 key + 两层字典再算下标
# 实测 2.5~6.3us/次，几十台就是几百 us/拍 —— 所以按名字直接缓存到平面里的下标。
# words 变了（扩容）下标就全废，靠 gen 失效
var gen: int = 0
var _in_flat: Dictionary = {}
var _out_flat: Dictionary = {}

# ===== P4 原生组级胶水（opt-in，默认关）=====
# 把 tick() 的「多子电路整拍 + 级联/环收敛」收进 SWIoBatchGlue（C++）一次跨语言调用：
# 九张平面只 detach 一次，收敛的快照/比较是裸指针 memcmp（不再 GDScript duplicate()+==）。
# 语义与下面 GDScript 逐子电路 tick 逐位一致（test_io_native_glue 对拍把关）。
# 任一子电路没挂原生求值器 / 寄存器表没灌好 → _ensure_glue 返回 null，自动走 GDScript 兜底。
var native_tick_enabled: bool = false
var _glue = null
var _glue_gen: int = -1


func setup(tpl) -> void:
	subs = []
	if tpl != null:
		if tpl is SWCircuitSet:
			subs = tpl.bundles.duplicate()
		else:
			subs = [tpl]
	batches = []
	_cascade = PackedByteArray()
	_loop = PackedByteArray()
	_seeds = []
	_in_pairs = {}
	_out_slots = {}
	supported = true
	for sb in subs:
		var ex = null
		if sb.runtime != null and sb.runtime._expr_active:
			ex = sb.runtime.expr
		var bb = BIT_BATCH.new()
		bb.setup(ex, 0)
		if not bb.is_usable():
			supported = false
		batches.append(bb)
		_cascade.append(1 if sb._needs_cascade else 0)
		_loop.append(1 if sb._has_loop else 0)
		_seeds.append(sb.runtime.src_levels.duplicate() if sb.runtime != null else PackedInt32Array())


func is_usable() -> bool:
	return supported and not batches.is_empty()


# 同一份 .swcir 所有子电路的接口名合集（排序去重）。
# 实体层按名字建方向链/读口，名字表必须是合集 —— mcu.swcir 有两条子电路，
# 只看 subs[0] 会漏掉另一条上的口
var _names_in: Array = []
var _names_out: Array = []
var _names_built: bool = false


func union_names(want_out: bool) -> Array:
	if not _names_built:
		_names_built = true
		var si := {}
		var so := {}
		for sb in subs:
			if sb == null:
				continue
			for nm in sb.input_names():
				si[str(nm)] = true
			for nm in sb.output_names():
				so[str(nm)] = true
		_names_in = si.keys()
		_names_in.sort()
		_names_out = so.keys()
		_names_out.sort()
	return _names_out if want_out else _names_in


func alloc_bit() -> int:
	next_bit += 1
	ensure_capacity(next_bit)
	_seed_bit(next_bit - 1)
	return next_bit - 1


func ensure_capacity(n: int) -> void:
	if n <= capacity:
		return
	capacity = n
	for bb in batches:
		bb.ensure_capacity(n)
	# 字数（每槽几个 64 位字）变了，平坦下标全废
	gen += 1
	_in_flat = {}
	_out_flat = {}


func clear_bit(bit: int) -> void:
	for bb in batches:
		bb.clear_bit(bit)


func reset_all() -> void:
	next_bit = 0
	for bb in batches:
		bb.reset_all()


# 给新槽位种上源初值与寄存器初值。
# 源：只写非 0 的（0 本来就是默认态）；寄存器：必须照抄模板 —— .swcir 里存着存档时的
# Q / 时钟相位，不种的话新槽位从「全 0 + 未对齐」起跑，和逐台 bundle 的第一步就对不上
func _seed_bit(bit: int) -> void:
	for i in subs.size():
		var lv: PackedInt32Array = _seeds[i]
		if lv.is_empty():
			continue
		var sb = subs[i]
		if sb.prog == null:
			continue
		var ins: PackedInt32Array = sb.prog.input_slots
		var bb = batches[i]
		var n: int = mini(lv.size(), ins.size())
		for k in n:
			if lv[k] != 0:
				bb.write_slot_bit(ins[k], bit, 1)
	var st := PackedInt32Array()
	for sb in subs:
		var s = sb.call("snapshot_regs") if sb.has_method("snapshot_regs") else null
		if s is PackedInt32Array:
			st.append_array(s)
	if not st.is_empty():
		apply_reg_state(bit, st)


# ===== 单个口读写 =====
# 输入：名字 -> (子电路, slot) 对。bundle.input_slots 存的是**源序号**，
# 真正的 slot 在 prog.input_slots[源序号]
func _in_pair(si: int, name: String) -> PackedInt32Array:
	var key: String = str(si) + "|" + name
	var got = _in_pairs.get(key, null)
	if got != null:
		return got
	var out := PackedInt32Array()
	var sb = subs[si]
	var tbl: Dictionary = sb.input_slots
	if tbl.has(name) and sb.prog != null:
		var src_idx: int = int(tbl[name])
		if src_idx >= 0 and src_idx < sb.prog.input_slots.size():
			out.append(si)
			out.append(int(sb.prog.input_slots[src_idx]))
	_in_pairs[key] = out
	return out


func _out_slot(si: int, name: String) -> PackedInt32Array:
	var key: String = str(si) + "|" + name
	var got = _out_slots.get(key, null)
	if got != null:
		return got
	var out := PackedInt32Array()
	var tbl: Dictionary = subs[si].output_slots
	if tbl.has(name):
		for s in tbl[name]:
			out.append(int(s))
	_out_slots[key] = out
	return out


func write_input(name: String, bit: int, lv: int) -> void:
	var v: int = 1 if lv != 0 else 0
	for si in subs.size():
		var pair: PackedInt32Array = _in_pair(si, name)
		if pair.is_empty():
			continue
		batches[pair[0]].write_slot_bit(pair[1], bit, v)


func read_output(name: String, bit: int) -> int:
	for si in subs.size():
		var slots: PackedInt32Array = _out_slot(si, name)
		if slots.is_empty():
			continue
		var bb = batches[si]
		for s in slots:
			if bb.read_slot_bit(s, bit) != 0:
				return 1
	return 0


# 位图：第 i 位 = names[i] 的输出电平
func read_outputs(names: Array, bit: int) -> int:
	return read_levels(names, bit)


# ===== 快路径：名字 -> 平面基底下标（每槽起点），写/读只做一次位运算 =====
# 返回 [bb 下标, slot*words, bb 下标, slot*words, ...]：真正的下标是 base + (bit >> 6)
func in_flats(name: String) -> PackedInt32Array:
	return _in_flat_of(name)


func out_flats(name: String) -> PackedInt32Array:
	return _out_flat_of(name)


# 一个输出名在头 64 位上的取值（每位一个 bit）。
# 用途：方向信号 / 显示色这类「一整组台都要读同一个名字」的地方，
# 整组只读一次平面字，再让每台自己抽那一位 —— 省掉每台一次的字典查找。
func output_mask(name: String) -> int:
	var fl: PackedInt32Array = _out_flat_of(name)
	var n: int = fl.size()
	if n == 0:
		return 0
	var m: int = 0
	var i: int = 0
	while i < n:
		var buf: PackedInt64Array = batches[fl[i]].buf
		m |= int(buf[fl[i + 1]])
		i += 2
	return m


# 一个输入名在头 64 位上的当前取值（每位一个 bit），与 output_mask 同口径但读输入平面。
# 用途：级联推格批量比对「右邻 led_in 现值」，整组只读一次，避免逐台 input_level。
func input_mask(name: String) -> int:
	var fl: PackedInt32Array = _in_flat_of(name)
	var n: int = fl.size()
	if n == 0:
		return 0
	var m: int = 0
	var i: int = 0
	while i < n:
		var buf: PackedInt64Array = batches[fl[i]].buf
		m |= int(buf[fl[i + 1]])
		i += 2
	return m


# 一个输出名在**全部字**上的取值（output_mask 只给头 64 位字；>64 台的组需要第 2+ 字）。
# 返回 PackedInt64Array，第 wi 个字 = 该名字所有平面基底 buf[base+wi] 的按位 OR。
# 方向链 SoA 原生扫描用：每组每名只算一次（小数组），C++ 内循环按 (bit>>6) 取字抽位。
func output_words(name: String) -> PackedInt64Array:
	var fl: PackedInt32Array = _out_flat_of(name)
	var out := PackedInt64Array()
	if fl.is_empty():
		return out
	var w: int = batches[fl[0]].words
	out.resize(w)
	var i: int = 0
	while i < fl.size():
		var buf: PackedInt64Array = batches[fl[i]].buf
		var base: int = fl[i + 1]
		var wi: int = 0
		while wi < w:
			out[wi] = int(out[wi]) | int(buf[base + wi])
			wi += 1
		i += 2
	return out


func _in_flat_of(name: String) -> PackedInt32Array:
	var got = _in_flat.get(name, null)
	if got != null:
		return got
	var out := PackedInt32Array()
	for si in subs.size():
		var pair: PackedInt32Array = _in_pair(si, name)
		if pair.size() < 2:
			continue
		var bb = batches[pair[0]]
		var slot: int = pair[1]
		if slot < 0 or slot >= bb.slot_count or bb.words <= 0:
			continue
		out.append(pair[0])
		out.append(slot * bb.words)
	_in_flat[name] = out
	return out


func _out_flat_of(name: String) -> PackedInt32Array:
	var got = _out_flat.get(name, null)
	if got != null:
		return got
	var out := PackedInt32Array()
	for si in subs.size():
		var slots: PackedInt32Array = _out_slot(si, name)
		var bb = batches[si]
		if slots.is_empty() or bb.words <= 0:
			continue
		for s in slots:
			if s < 0 or s >= bb.slot_count:
				continue
			out.append(si)
			out.append(s * bb.words)
	_out_flat[name] = out
	return out


func write_level(name: String, bit: int, lv: int) -> void:
	var fl: PackedInt32Array = _in_flat_of(name)
	if fl.is_empty():
		return
	var wi: int = bit >> 6
	var m: int = 1 << (bit & 63)
	var im: int = ~m
	var i: int = 0
	while i < fl.size():
		var buf: PackedInt64Array = batches[fl[i]].buf
		var o: int = fl[i + 1] + wi
		if lv != 0:
			buf[o] = buf[o] | m
		else:
			buf[o] = buf[o] & im
		i += 2


func read_level(name: String, bit: int) -> int:
	var fl: PackedInt32Array = _out_flat_of(name)
	if fl.is_empty():
		return 0
	var wi: int = bit >> 6
	var sh: int = bit & 63
	var i: int = 0
	while i < fl.size():
		var buf: PackedInt64Array = batches[fl[i]].buf
		if int((buf[fl[i + 1] + wi] >> sh) & 1) != 0:
			return 1
		i += 2
	return 0


func read_levels(names: Array, bit: int) -> int:
	var m: int = 0
	for i in names.size():
		if read_level(names[i], bit) != 0:
			m |= 1 << i
	return m


# ===== 一拍求值（含级联 / 环路收敛）=====
# 懒建原生胶水：所有子电路都挂了原生求值器且寄存器表就绪才建；扩容（gen 变）重建。
func _ensure_glue():
	if not native_tick_enabled:
		return null
	if batches.is_empty():
		return null
	if _glue != null and _glue_gen == gen:
		return _glue
	if not ClassDB.class_exists("SWIoBatchGlue"):
		return null
	var evals: Array = []
	var scs := PackedInt32Array()
	for bb in batches:
		if not bb.using_native or not bb._native_regs_ok or bb._native == null:
			return null
		evals.append(bb._native)
		scs.append(bb.slot_count)
	var glue = ClassDB.instantiate("SWIoBatchGlue")
	if glue == null:
		return null
	if not glue.setup([evals, scs, _cascade, _loop]):
		return null
	_glue = glue
	_glue_gen = gen
	return _glue


func tick() -> void:
	# P4 原生快路径：整组多子电路整拍 + 收敛一次 C++ 调用（默认关）。
	var glue = _ensure_glue()
	if glue != null:
		var planes: Array = []
		var steadies := PackedByteArray()
		for bb in batches:
			planes.append(bb.buf)
			planes.append(bb.d_snap)
			planes.append(bb.reg_q)
			planes.append(bb.reg_clk)
			planes.append(bb.reg_valid)
			planes.append(bb._wsnap)
			planes.append(bb._wact)
			planes.append(bb._wdirty)
			planes.append(bb._wchg)
			steadies.append(1 if bb.steady_skip else 0)
		var out: Array = glue.tick_group(planes, steadies)
		if out.size() > 0 and bool(out[0]):
			for i in batches.size():
				var bb = batches[i]
				var base: int = 1 + i * 9
				bb.buf = out[base + 0]
				bb.d_snap = out[base + 1]
				bb.reg_q = out[base + 2]
				bb.reg_clk = out[base + 3]
				bb.reg_valid = out[base + 4]
				bb._wsnap = out[base + 5]
				bb._wact = out[base + 6]
				bb._wdirty = out[base + 7]
				bb._wchg = out[base + 8]
			return
		# ok=false：尺寸/就绪校验没过，落回 GDScript 兜底（绝不静默算错）
	for i in batches.size():
		var bb = batches[i]
		bb.tick()
		if _cascade[i] != 0:
			var it: int = 0
			while it < CASCADE_CAP:
				var before: PackedInt64Array = bb.reg_q.duplicate()
				bb.tick()
				if bb.reg_q == before:
					break
				it += 1
		if _loop[i] != 0:
			var li: int = 0
			while li < SETTLE_CAP:
				var prev: PackedInt64Array = bb.buf.duplicate()
				bb.tick()
				if bb.buf == prev:
					break
				li += 1


# ===== 寄存器状态（分屏接管 / 存档边界用）=====
# 单子电路时与 SWCircuitBundle.snapshot_regs() 同形：stride2 = [q, last_clk]
func reg_count() -> int:
	var n: int = 0
	for bb in batches:
		n += 0 if bb.expr == null else bb.expr.reg_count()
	return n


func snapshot_regs(bit: int) -> PackedInt32Array:
	var out := PackedInt32Array()
	for bb in batches:
		if bb.expr == null:
			continue
		var w: int = maxi(bb.words, 1)
		for r in bb.expr.reg_count():
			out.append(int((bb.reg_q[r * w + (bit >> 6)] >> (bit & 63)) & 1))
			out.append(int((bb.reg_clk[r * w + (bit >> 6)] >> (bit & 63)) & 1))
	return out


func apply_reg_state(bit: int, st: PackedInt32Array) -> void:
	if st.is_empty():
		return
	var k: int = 0
	for bb in batches:
		if bb.expr == null:
			continue
		var rc: int = bb.expr.reg_count()
		if k + rc * 2 > st.size():
			return
		var w: int = maxi(bb.words, 1)
		var mask: int = 1 << (bit & 63)
		var wi: int = bit >> 6
		for r in rc:
			var q: int = int(st[k]) & 1
			var lc: int = int(st[k + 1])
			k += 2
			var qi: int = r * w + wi
			if q != 0:
				bb.reg_q[qi] |= mask
			else:
				bb.reg_q[qi] &= ~mask
			# reg_valid 的语义是「已对齐过至少一次」（GDScript 兜底路径里写的是 -1，原生路径下
			# 任何非 0 都算已对齐），不是「有效/无效」：置 0 会让首拍只对齐不采样。
			# last_clk < 0 = 还没对齐 → 清掉该位；>= 0 = 已对齐 → 置位，并把时钟相位置成
			# 「当前是高还是低」（非 0 即高，原生回读可能是 -1/-2 这类掩码，判定只看真假）
			if lc < 0:
				bb.reg_valid[(r * w) + wi] &= ~mask
				bb.reg_clk[qi] &= ~mask
			else:
				bb.reg_valid[r * w + wi] |= mask
				if lc != 0:
					bb.reg_clk[qi] |= mask
				else:
					bb.reg_clk[qi] &= ~mask


# 寄存器 Q 串（排障 / 面板用，高位在后），与 SWCircuitBundle.reg_q_text() 同序
func reg_text(bit: int) -> String:
	var parts := PackedStringArray()
	var idx: int = reg_count() - 1
	var vals: PackedInt32Array = snapshot_regs(bit)
	while idx >= 0:
		parts.append(str(vals[idx * 2]))
		idx -= 1
	if parts.is_empty():
		return "-"
	return "".join(parts)