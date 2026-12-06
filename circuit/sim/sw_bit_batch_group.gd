class_name SWBitBatchGroup extends RefCounted

# 「同一份 .swcir」的机器人共享的批量求值上下文。
# 每条子电路一个 SWBitBatch，实例位（bit）就是机器人在这组里的槽位；
# 接口名 → 子电路下标 的索引与 SWCircuitSet 的做法一致（多分组时同名口可能分散在多条子电路）。
#
# 用法（实体层）：
#   var bit: int = grp.alloc_bit()
#   grp.write_bits(grp.res_flat, grp.res_offs, bit, code, 7)
#   grp.tick()
#   var bits: int = grp.read_bits(grp.out_flat, grp.out_offs, bit)
#
# 为什么把「名字解析」预展开成扁平表：上千台时每台每拍要读 6 个、写 8 个口，
# 逐次 Dictionary 查名字就是 14 万次哈希/拍；预解析之后每台只是按下标位移。

# 显式 preload：新加的 class_name 在 headless（测试/CI）里没进 global class cache，
# 直接写 SWBitBatch.new() 会报 not declared
const BIT_BATCH := preload("res://circuit/sim/sw_bit_batch.gd")

var source = null          # SWCircuitBundle 或 SWCircuitSet（只读：取 prog / 接口表）
var subs: Array = []       # 子电路（SWCircuitBundle）
var batches: Array = []    # 与 subs 一一对应的 SWBitBatch
var capacity: int = 0      # 已分配的槽位上限
var next_bit: int = 0      # 下一个可用槽位（单调递增，删实体不回收）
# 是否有子电路带寄存器：带寄存器的组不能按「输入相同 → 输出相同」去重
var has_registers: bool = false
# 是否全部子电路都能批量求值（表达式后端）：有一条第不上就整组退回逐台
var supported: bool = true

# name -> [子电路下标]，以及 (子电路下标) -> (name -> slots)
var _in_idx: Dictionary = {}
var _out_idx: Dictionary = {}
var _in_slots: Array = []
var _out_slots: Array = []

# 常用接口的预解析表（实体层直接持有引用，避免每拍重建）
var act_flat := PackedInt32Array()
var act_offs := PackedInt32Array()
var dir_flat := PackedInt32Array()
var dir_offs := PackedInt32Array()
var res_flat := PackedInt32Array()
var res_offs := PackedInt32Array()
var clk_flat := PackedInt32Array()
# flush/fill/转置的预解析目标（prepare 时建，ensure_capacity 时重建）：
# 热循环里不再 batches[flat[k]] 跨对象索引 + 乘法算 base，直接拿引用与偏移。
# _flush_tgt 按口序：[bb 引用, slot 基偏移] 交替；_clk_tgt 同布局
var _flush_tgt: Array = []
var _clk_tgt: Array = []
# clk 口的 slot 版目标（[bb 引用, slot 号] 交替，每条子电路一个）：
# 兜底路径整拍打包用 —— tick_beat 要的是 slot 号，不是 _clk_tgt 里的字基偏移。
# 没 clk 口的子电路不在表里（它 clk 不翻，照旧跑两遍 tick）。
var _clk_slot_tgt: Array = []
# 转置快路径的三对 [bb 引用, slot 基偏移]（动作/方向各一份）
var _act_tgt: Array = []
var _dir_tgt: Array = []
# 每条子电路的源初值快照（按 input_slots 序）：电路里的开关/按钮初始电平。
# 新槽位必须先种上它，否则会以全 0 参与运算 —— 实测首个分叉就是某寄存器的 D
# （它依赖一个默认非 0 的源），首拍就与逐台路径不一致
var _src_seed: Array = []
# 共享模板 bundle：批量求值的实体 e.bundle 都指向它（只用来读名字/接口，**从不 tick**）。
# 上万台各持一份 runtime 光是加载就要命，它们的状态全在下面的位平面上
var template = null
# 第 bit 台本拍的 8 位检测码（set_res_code 先存，flush_res_codes 一次摊到平面）
var _codes := PackedInt32Array()
# 检测码临时平面（每个口 words 个字）：先清 0 再置 1，最后整字拷进各子电路
var _res_planes := PackedInt64Array()
# 每台的动作位图 / 方向位图（第 bit 台 = 一个 int，第 j 位 = names[j]，位序同 prepare 传入的名单）。
# 为什么要转置：上万台时实体层每台每拍都要读这两张图（动作在低相位、方向在高相位），
# 直接读位平面是 3 次跨对象 PackedArray 索引（实测 2.3us/台 = 23ms），
# 转置一遍是「词级」的：每个 64 位字一次拿出来，64 台纯位运算摊完（实测 3ms/遍）
var act_mask_by_bit := PackedInt32Array()
var dir_mask_by_bit := PackedInt32Array()
# ===== 组级高相位胶水（GDExtension，可选）=====
# 存在时一次跨语言调用完成：flush 检测码 → clk=0/1 填充 → 所有子电路两次整拍
# → 动作位图转置；方向位图的拍首转置也走同一个类。不存在（或任何一条子电路
# 没挂原生求值器）时回退到下面的 GDScript 实现，两者逐位一致。
var _glue = null
var using_glue: bool = false
var force_gdscript_glue: bool = false   # 对拍 / 排障时强制走兜底
var glue_bit_base: int = 7              # DETECT_COUNT - 1，setup 时固化
var _steady_flags := PackedByteArray()  # 每子电路一个稳态跳过开关
# 快路径实际命中次数（排障 / 探针确认没悄悄回退到兜底）
var glue_hits: int = 0
var glue_dir_hits: int = 0
# 实体层把「第几组」写进来：批量检测时用它定位方向位图与 codes 平面
var detect_id: int = 0
# 本拍被实体层扫到过的代号：实体层每拍 `touch_gen` 一增，首位撞上的实体把组记进活跃表。
# 为什么不直接用字典记「本拍有实体的组」：上万台每台一次字典写就是 15ms
var touch_gen: int = 0


func setup(src) -> void:
	source = src
	template = src
	subs = []
	if src == null:
		return
	if src is SWCircuitSet:
		subs = src.bundles.duplicate()
	else:
		subs = [src]
	batches = []
	_in_idx = {}
	_out_idx = {}
	_in_slots = []
	_out_slots = []
	_src_seed = []
	has_registers = false
	supported = true
	_glue = null
	using_glue = false
	glue_hits = 0
	glue_dir_hits = 0
	_steady_flags = PackedByteArray()
	_steady_flags.resize(subs.size())
	for i in subs.size():
		var sb = subs[i]
		var bb := BIT_BATCH.new()
		# 批量建在表达式后端上（与生产一致，见 sw_bit_batch.gd 头部说明）
		var ex = null
		if sb.runtime != null and sb.runtime._expr_active:
			ex = sb.runtime.expr
		bb.setup(ex, 0)
		if not bb.is_usable():
			supported = false
		batches.append(bb)
		_in_slots.append(sb.input_slots)
		_out_slots.append(sb.output_slots)
		# 快照源初值：模板 bundle 自己不会再 tick，但外边可能拿它当逐台场景的实例，
		# 所以拷一份，不跟着变
		if sb.runtime != null:
			_src_seed.append(sb.runtime.src_levels.duplicate())
		else:
			_src_seed.append(PackedInt32Array())
		for n in sb.input_slots.keys():
			var key: String = str(n)
			if not _in_idx.has(key):
				_in_idx[key] = []
			(_in_idx[key] as Array).append(i)
		for n in sb.output_slots.keys():
			var key: String = str(n)
			if not _out_idx.has(key):
				_out_idx[key] = []
			(_out_idx[key] as Array).append(i)
		if sb.prog != null and not sb.prog.reg_slots.is_empty():
			has_registers = true

# 预解析实体层每拍要用的那几个口（动作 / 方向 / 检测码 / 时钟）。
# 不解析成扁平表的话每台每拍光查名字就要十几万次哈希
func prepare(act_names: Array, dir_names: Array, res_names: Array, bit_base: int = 7) -> void:
	var a: Dictionary = resolve_outputs(act_names)
	act_flat = a["flat"]
	act_offs = a["offs"]
	var d: Dictionary = resolve_outputs(dir_names)
	dir_flat = d["flat"]
	dir_offs = d["offs"]
	var r: Dictionary = resolve_inputs(res_names)
	res_flat = r["flat"]
	res_offs = r["offs"]
	var c: Dictionary = resolve_inputs(["clk"])
	clk_flat = c["flat"]
	glue_bit_base = bit_base
	_rebuild_targets()
	_attach_glue()


# 挂接组级胶水：所有接口表都是 [sub, slot] 交替的扁平表，直接交给 C++ 存副本。
# 不灌 words —— C++ 每拍从 buf 尺寸推，扩容后无需重建。
func _attach_glue() -> void:
	_glue = null
	using_glue = false
	if force_gdscript_glue or batches.is_empty():
		return
	if not ClassDB.class_exists("SWBitBatchGlue"):
		return
	var evals: Array = []
	var slot_counts := PackedInt32Array()
	for bb in batches:
		if not bb.using_native or bb._native == null or not bb._native_regs_ok:
			return
		evals.append(bb._native)
		slot_counts.append(bb.slot_count)
	var g = ClassDB.instantiate("SWBitBatchGlue")
	if g == null:
		return
	if not g.setup([evals, slot_counts, res_offs, res_flat, clk_flat,
			dir_offs, dir_flat, act_offs, act_flat, glue_bit_base]):
		return
	_glue = g
	using_glue = true


# 预解析 flush/fill/转置的目标对（bb 引用 + slot 基偏移）。
# 字数变化（扩容）后基偏移会变，ensure_capacity 里要重建
func _rebuild_targets() -> void:
	_flush_tgt = _pairs_to_targets(res_flat, res_offs)
	_clk_tgt = _pairs_to_targets(clk_flat, null)
	_rebuild_clk_slot_targets()
	_act_tgt = _transpose_targets(act_flat, act_offs)
	_dir_tgt = _transpose_targets(dir_flat, dir_offs)


# clk 口按子电路去重：同一个 bb 只留第一个 slot（一个输入口只对应一个源槽）
func _rebuild_clk_slot_targets() -> void:
	_clk_slot_tgt = []
	var seen: Dictionary = {}
	var k: int = 0
	while k < clk_flat.size():
		var bi: int = clk_flat[k]
		if not seen.has(bi):
			seen[bi] = true
			_clk_slot_tgt.append(batches[bi])
			_clk_slot_tgt.append(clk_flat[k + 1])
		k += 2


func _pairs_to_targets(flat: PackedInt32Array, offs) -> Array:
	var out: Array = []
	var w: int = (maxi(capacity, 1) + 63) >> 6
	if offs == null:
		var k: int = 0
		while k < flat.size():
			out.append(batches[flat[k]])
			out.append(flat[k + 1] * w)
			k += 2
		return out
	for i in offs.size() - 1:
		var k: int = offs[i]
		var e2: int = offs[i + 1]
		while k < e2:
			out.append(batches[flat[k]])
			out.append(flat[k + 1] * w)
			k += 2
	return out


# 转置快路径要求恰好 3 个名字、每名 1 条子电路 1 个 slot；不满足返回空（走慢路径）
func _transpose_targets(flat: PackedInt32Array, offs: PackedInt32Array) -> Array:
	if offs.size() != 4 or offs[1] != 2 or offs[2] != 4 or offs[3] != 6:
		return []
	var w: int = (maxi(capacity, 1) + 63) >> 6
	return [
		batches[flat[0]], flat[1] * w,
		batches[flat[2]], flat[3] * w,
		batches[flat[4]], flat[5] * w,
	]


# 给一台机器人分配槽位（位置用完不回收：回收要搬动上万台的状态，空洞只剩一个 bit）
func alloc_bit() -> int:
	# 容量不够才扩，且一次扩到 2 倍：逐台绑定时每 64 台一次扩容要逐槽拷贝平面，
	# 翻倍后只扩 log2(台数) 次
	if next_bit >= capacity:
		ensure_capacity(maxi(next_bit + 1, capacity * 2))
	var b: int = next_bit
	next_bit += 1
	if b >= _codes.size():
		_codes.resize(next_bit)
	_seed_bit(b)
	return b


# ------- 批量接口（实体层每拍调这几个，不逐台走） -------
# 记一台的检测码：只写内存，整组 flush 时一次摊到平面上。
# 为什么不在 set_res_code 里就写：逐台写 8 个位 = 上万台 8 万次跨对象索引，
# 集中成一层循环后每台只剩 8 次纯位运算
func set_res_code(bit: int, code: int) -> void:
	if bit >= 0 and bit < _codes.size():
		_codes[bit] = code


# 读回某台本拍记下的检测码（分屏镜像 / 排障用）。
# 批量路径下模板 bundle 的输入槽不随本台更新，这里才是权威值
func get_res_code(bit: int) -> int:
	if bit >= 0 and bit < _codes.size():
		return _codes[bit]
	return 0


func flush_res_codes(bit_base: int) -> void:
	if res_flat.is_empty():
		return
	var names: int = res_offs.size() - 1
	var n: int = mini(_codes.size(), next_bit)
	# 字数由容量推算（各组 batch 的 ensure_capacity 是同一批调用的，words 必然相同）
	var w: int = (maxi(capacity, 1) + 63) >> 6
	# 先进临时平面（全清 0），再把为 1 的位 OR 上去。
	# 这样 c == 0 的台可以整台跳过 8 次位判断——大多数机器人的检测码本来就是 0（前方空地）
	if _res_planes.size() != names * w:
		_res_planes.resize(names * w)
	_res_planes.fill(0)
	for bit in n:
		var c: int = _codes[bit]
		if c == 0:
			continue
		var o: int = bit >> 6
		var m: int = 1 << (bit & 63)
		for i in names:
			if ((c >> (bit_base - i)) & 1) != 0:
				_res_planes[i * w + o] = _res_planes[i * w + o] | m
	# 最后整字拷进各自子电路的平面（每口只搬 words 个字，不按台）。
	# 直写 buf 绕过了 write_slot_bit 的脏标记，这里逐字比旧值：真变了才记脏。
	# 预解析目标没建（没走 prepare 的测试路径）时退回按 flat 索引
	var use_tgt: bool = not _flush_tgt.is_empty()
	var ti: int = 0
	for i in names:
		var k: int = res_offs[i]
		var e2: int = res_offs[i + 1]
		while k < e2:
			var bb = _flush_tgt[ti] if use_tgt else batches[res_flat[k]]
			var base: int = _flush_tgt[ti + 1] if use_tgt else res_flat[k + 1] * bb.words
			for x in w:
				var nv: int = _res_planes[i * w + x]
				if bb.steady_skip and bb.buf[base + x] != nv:
					bb.mark_word_dirty(x)
				bb.buf[base + x] = nv
			k += 2
			ti += 2


# 每拍刷两张「按台展开」的位图：方向位图必须在组 tick **之前**（读上一拍输出），
# 动作位图在 tick **之后**。实体层直接按下标取，不再走方法
func refresh_action_masks() -> void:
	_transpose(act_flat, act_offs, true)


func refresh_dir_masks() -> void:
	# 拍首：只读各子电路 buf，C++ 一次转置出「每台一个 int」（不触发 COW）
	if using_glue and _glue != null:
		var bufs: Array = []
		for bb in batches:
			bufs.append(bb.buf)
		var dm: PackedInt32Array = _glue.transpose_dir(bufs, next_bit)
		if dm.size() == next_bit:
			dir_mask_by_bit = dm
			glue_dir_hits += 1
			return
	_transpose(dir_flat, dir_offs, false)


# 整组高相位（实体层 step_beat_high 每拍调一次）：检测码已在 _codes 里凑齐，
# 剩下的纯平面操作一次交给 C++。ok=false（表没就绪 / 尺寸变了）就整段回退。
func step_high(bit_base: int) -> void:
	if using_glue and _glue != null and bit_base == glue_bit_base:
		var planes: Array = []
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
		var out: Array = _glue.step_high(planes, _codes, next_bit, _steady_flags)
		if out.size() >= 2 + batches.size() * 9 and bool(out[0]):
			act_mask_by_bit = out[1]
			var k: int = 2
			for bb in batches:
				bb.buf = out[k]
				bb.d_snap = out[k + 1]
				bb.reg_q = out[k + 2]
				bb.reg_clk = out[k + 3]
				bb.reg_valid = out[k + 4]
				bb._wsnap = out[k + 5]
				bb._wact = out[k + 6]
				bb._wdirty = out[k + 7]
				bb._wchg = out[k + 8]
				k += 9
			glue_hits += 1
			return
	flush_res_codes(bit_base)
	# 整拍打包：每条子电路自己的 clk 低/高两相位一次跨语言往返（tick_beat）。
	# 子电路之间没有共享连线，所以「每条低+高」与原来的「所有低 → 所有高」等价；
	# 省的是每拍 2×N 次 Array 往返与九张平面的二次 detach。
	# 没 clk 口的子电路 clk 不翻，照旧跑两遍 tick（与 fill_flat 的不写行为同口径）。
	if _clk_slot_tgt.is_empty():
		fill_flat(clk_flat, 0)
		tick()
		fill_flat(clk_flat, 1)
		tick()
	else:
		var clk_of_bb: Dictionary = {}
		var t: int = 0
		while t < _clk_slot_tgt.size():
			clk_of_bb[_clk_slot_tgt[t]] = int(_clk_slot_tgt[t + 1])
			t += 2
		for i in batches.size():
			var bb = batches[i]
			if clk_of_bb.has(bb):
				bb.tick_beat(int(clk_of_bb[bb]))
			else:
				bb.tick()
				bb.tick()
	refresh_action_masks()


# 位平面 -> 「每台一个 int」的转置。
# 快路径：恰好 3 个名字、每个名字只对应 1 条子电路 1 个 slot（实体层要的动作/方向口都是这种），
# 这时整词取出来，64 台的 3 个位一起摊；慢路径（多子电路同名口）才回到逐台循环。
func _transpose(flat: PackedInt32Array, offs: PackedInt32Array, is_act: bool) -> void:
	var n: int = next_bit
	if is_act:
		if act_mask_by_bit.size() < n:
			act_mask_by_bit.resize(n)
		act_mask_by_bit.fill(0)
	else:
		if dir_mask_by_bit.size() < n:
			dir_mask_by_bit.resize(n)
		dir_mask_by_bit.fill(0)
	if n <= 0:
		return
	var w: int = (maxi(capacity, 1) + 63) >> 6
	var names: int = offs.size() - 1
	var tgt: Array = _act_tgt if is_act else _dir_tgt
	if not tgt.is_empty():
		var b0 = tgt[0]
		var s0: int = tgt[1]
		var b1 = tgt[2]
		var s1: int = tgt[3]
		var b2 = tgt[4]
		var s2: int = tgt[5]
		for o in w:
			var lo: int = o << 6
			if lo >= n:
				break
			var hi: int = mini(lo + 64, n)
			var v0: int = b0.buf[s0 + o]
			var v1: int = b1.buf[s1 + o]
			var v2: int = b2.buf[s2 + o]
			#整词全 0（大多数机器人的大多数口）直接跳，连位都不用拆
			if (v0 | v1 | v2) == 0:
				continue
			for k in range(lo, hi):
				var sh: int = k & 63
				var m: int = ((v0 >> sh) & 1) | (((v1 >> sh) & 1) << 1) | (((v2 >> sh) & 1) << 2)
				if m == 0:
					continue
				if is_act:
					act_mask_by_bit[k] = m
				else:
					dir_mask_by_bit[k] = m
		return
	#慢路径：同一个名字可能落在多条子电路上，任一对为 1 就算这一位是 1
	for k in n:
		var o: int = k >> 6
		var sh: int = k & 63
		var m: int = 0
		for j in names:
			var e2: int = offs[j + 1]
			var p: int = offs[j]
			while p < e2:
				var bb = batches[flat[p]]
				if ((bb.buf[flat[p + 1] * w + o] >> sh) & 1) != 0:
					m |= 1 << j
					break
				p += 2
		if m == 0:
			continue
		if is_act:
			act_mask_by_bit[k] = m
		else:
			dir_mask_by_bit[k] = m


# 整组同值写一个口（clk 每拍全组都是同一个电平）：搬 words 个字 vs 上万台各写 1 位。
# ⚠ 只用于 clk：clk 写不记脏（全局每拍都翻，记了等于没跳）；数据口请走 write_bits
func fill_flat(flat: PackedInt32Array, level: int) -> void:
	var v: int = -1 if level != 0 else 0
	# clk 专用：预解析目标直接拿（_clk_tgt 与 clk_flat 同布局）
	var tgt: Array = _clk_tgt if flat == clk_flat else []
	if not tgt.is_empty():
		var t: int = 0
		while t < tgt.size():
			var bb = tgt[t]
			var base: int = tgt[t + 1]
			for x in bb.words:
				bb.buf[base + x] = v
			t += 2
		return
	var k: int = 0
	while k < flat.size():
		var bb = batches[flat[k]]
		var base: int = flat[k + 1] * bb.words
		for x in bb.words:
			bb.buf[base + x] = v
		k += 2


# 给新槽位种上源初值（只写非 0 的，0 本来就是默认态）
func _seed_bit(bit: int) -> void:
	for i in subs.size():
		var lv: PackedInt32Array = _src_seed[i]
		if lv.is_empty():
			continue
		var sub = subs[i]
		if sub.runtime == null or sub.runtime.prog == null:
			continue
		var ins: PackedInt32Array = sub.runtime.prog.input_slots
		var bb = batches[i]
		var n: int = mini(lv.size(), ins.size())
		for k in n:
			if lv[k] != 0:
				bb.write_slot_bit(ins[k], bit, 1)


# 分屏右屏开关/按钮即时同步：把每子电路的源电平整批写进所有实例的源 slot，
# 并更新 _src_seed 让之后新绑的槽位也种新值。源 slot 是输入平面，写了下拍即生效。
func apply_source_snapshot(snaps: Array) -> void:
	for i in mini(snaps.size(), subs.size()):
		var lv: PackedInt32Array = snaps[i]
		var sub = subs[i]
		if sub.runtime == null or sub.runtime.prog == null:
			continue
		var ins: PackedInt32Array = sub.runtime.prog.input_slots
		var bb = batches[i]
		var n: int = mini(lv.size(), ins.size())
		if i < _src_seed.size():
			var seed: PackedInt32Array = _src_seed[i]
			for k in mini(n, seed.size()):
				if lv[k] >= 0:
					seed[k] = 1 if lv[k] != 0 else 0
		for k in n:
			if lv[k] < 0:
				continue  # -1 = 时钟/外部输入，不由右屏开关决定
			var v: int = 1 if lv[k] != 0 else 0
			for bit in capacity:
				bb.write_slot_bit(ins[k], bit, v)


# ===== 单台（单 bit）状态灌入：电路界面把某台物品的状态交还给它自己时用 =====
# 与上面整组接口的区别：只写**这一位**，其它台不受影响 —— 这是「电路状态只影响
# 选中物品」的基础。整组接口仍留给「结构改动」这类真正全局的操作。

# 把一份源电平写进某台的源 slot（按子电路分包，-1 = 时钟/外部输入，不碰）。
# 返回值：真的写过至少一个源时为 true
func apply_source_bits(snaps: Array, bit: int) -> bool:
	if bit < 0:
		return false
	var wrote: bool = false
	for i in mini(snaps.size(), subs.size()):
		var lv: PackedInt32Array = snaps[i]
		var sub = subs[i]
		if sub.runtime == null or sub.runtime.prog == null:
			continue
		var ins: PackedInt32Array = sub.runtime.prog.input_slots
		var bb = batches[i]
		var n: int = mini(lv.size(), ins.size())
		for k in n:
			if lv[k] < 0:
				continue
			bb.write_slot_bit(ins[k], bit, 1 if lv[k] != 0 else 0)
			wrote = true
	return wrote


# 把一份寄存器状态写进某台的寄存器平面（stride2 = [q, last_clk]）。
# last_clk = -1（还没对齐）落成「有效位 0」，与读档路径同口径
func apply_reg_bits(regs: Array, bit: int) -> bool:
	if bit < 0:
		return false
	var word: int = bit >> 6
	var sh: int = bit & 63
	var m: int = 1 << sh
	var wrote: bool = false
	for i in mini(regs.size(), batches.size()):
		var st: PackedInt32Array = regs[i]
		var bb = batches[i]
		if bb.reg_q.is_empty() or st.size() % 2 != 0:
			continue
		var rn: int = st.size() / 2
		if rn > bb.reg_q.size() / bb.words:
			rn = bb.reg_q.size() / bb.words
		var touched: bool = false
		for r in rn:
			var base: int = r * bb.words + word
			if base >= bb.reg_q.size() or base >= bb.reg_clk.size():
				break
			var q: int = 1 if st[r * 2] != 0 else 0
			var lc: int = st[r * 2 + 1]
			var q_new: int = (bb.reg_q[base] & ~m) | (m if q != 0 else 0)
			var c_new: int = bb.reg_clk[base] & ~m
			if lc > 0:
				c_new |= m
			# Q 或 last_clk 变了 → 这个字需要重算，否则稳态跳过的字会一直吐旧值
			if q_new != bb.reg_q[base] or c_new != bb.reg_clk[base]:
				touched = true
			bb.reg_q[base] = q_new
			bb.reg_clk[base] = c_new
			if base < bb.reg_valid.size():
				# 对齐过就保持 -1（有效），没对齐的按 -1 落成 0（无效）
				bb.reg_valid[base] = -1 if lc >= 0 else 0
			wrote = true
		if touched and word < bb.words:
			bb.mark_word_dirty(word)
	return wrote


# 读某台的源电平（每子电路一份 PackedInt32Array，序 = 源序号；-1 = 时钟/外部输入，
# 与逐台路径的 bundle.source_snapshot 同口径）。批量台的源在组平面上，模板读到的是 0
func source_snapshot_of_bit(bit: int) -> Array:
	var out: Array = []
	for i in subs.size():
		var a := PackedInt32Array()
		var sub = subs[i]
		if bit >= 0 and sub.runtime != null and sub.runtime.prog != null:
			var ins: PackedInt32Array = sub.runtime.prog.input_slots
			var bb = batches[i]
			for k in ins.size():
				a.append(bb.read_slot_bit(ins[k], bit))
		out.append(a)
	return out


# 读某台的寄存器状态（每子电路一份 stride2 = [q, last_clk]）。
# 批量台的寄存器在 reg_q / reg_clk 两个平面里，逐台路径从 runtime.reg_state 读
func reg_snapshot_of_bit(bit: int) -> Array:
	var out: Array = []
	for bb in batches:
		var a := PackedInt32Array()
		if bit >= 0 and not bb.reg_q.is_empty() and bb.words > 0:
			var word: int = bit >> 6
			var sh: int = bit & 63
			var n: int = bb.prog.reg_count() if bb.prog != null else 0
			for r in n:
				var base: int = r * bb.words + word
				if base >= bb.reg_q.size():
					break
				a.append(int((bb.reg_q[base] >> sh) & 1))
				a.append(int((bb.reg_clk[base] >> sh) & 1))
		out.append(a)
	return out


func ensure_capacity(n: int) -> void:
	if n <= capacity:
		return
	capacity = n
	for bb in batches:
		bb.ensure_capacity(n)
	# 字数变了：预解析目标里的 slot 基偏移要重建
	_rebuild_targets()


func clear_bit(bit: int) -> void:
	for bb in batches:
		bb.clear_bit(bit)


func reset_all() -> void:
	for bb in batches:
		bb.reset_all()


func tick() -> void:
	for bb in batches:
		bb.tick()


# 字级稳态跳过开关（opt-in）：输入不变且 Q 不动点的 64 位字下拍跳过组合求值
func set_steady_skip(on: bool) -> void:
	_steady_flags.resize(batches.size())
	for i in batches.size():
		batches[i].steady_skip = on
		_steady_flags[i] = 1 if on else 0


func has_output(name: String) -> bool:
	return _out_idx.has(name)


func has_input(name: String) -> bool:
	return _in_idx.has(name)


# ---------- 预解析：把一批名字展开成 [batch?, slot?] 交替的扁平表 ----------
# offs[i] .. offs[i+1] 是第 i 个名字在 flat 里的区间（每对 = batch 下标 + slot）
func resolve_outputs(names: Array) -> Dictionary:
	var flat := PackedInt32Array()
	var offs := PackedInt32Array()
	offs.append(0)
	for n in names:
		var idxs = _out_idx.get(str(n), null)
		if idxs != null:
			for si in idxs:
				var slots = (_out_slots[si] as Dictionary).get(str(n), null)
				if slots == null:
					continue
				for s in slots:
					flat.append(int(si))
					flat.append(int(s))
		offs.append(flat.size())
	return {"flat": flat, "offs": offs}


func resolve_inputs(names: Array) -> Dictionary:
	var flat := PackedInt32Array()
	var offs := PackedInt32Array()
	offs.append(0)
	for n in names:
		var idxs = _in_idx.get(str(n), null)
		if idxs != null:
			for si in idxs:
				var tbl = _in_slots[si]
				if not (tbl as Dictionary).has(str(n)):
					continue
				# ⚠ bundle.input_slots 存的是「源序号」（set_input 按它写 src_levels），
				# 不是 slot 编号；真正的 slot 在 prog.input_slots[源序号] 里
				var src_idx: int = int((tbl as Dictionary)[str(n)])
				var prog: SWGateProgram = subs[si].prog
				if prog == null or src_idx < 0 or src_idx >= prog.input_slots.size():
					continue
				flat.append(int(si))
				flat.append(int(prog.input_slots[src_idx]))
		offs.append(flat.size())
	return {"flat": flat, "offs": offs}


# 读：返回位图，第 i 位 = names[i] 在 bit 这台的输出电平
func read_bits(flat: PackedInt32Array, offs: PackedInt32Array, bit: int) -> int:
	var m: int = 0
	for i in offs.size() - 1:
		var e: int = offs[i + 1]
		var k: int = offs[i]
		while k < e:
			if batches[flat[k]].read_slot_bit(flat[k + 1], bit) != 0:
				m |= 1 << i
				break
			k += 2
	return m


# 写：names[i] 写 (code >> (bit_base - i)) & 1
func write_bits(flat: PackedInt32Array, offs: PackedInt32Array, bit: int, code: int, bit_base: int) -> void:
	for i in offs.size() - 1:
		var v: int = (code >> (bit_base - i)) & 1
		var e: int = offs[i + 1]
		var k: int = offs[i]
		while k < e:
			batches[flat[k]].write_slot_bit(flat[k + 1], bit, v)
			k += 2


# 单口读写（clk 这类每拍都要动的口用：预解析后只有一对）
func write_pair(flat: PackedInt32Array, bit: int, level: int) -> void:
	var k: int = 0
	while k < flat.size():
		batches[flat[k]].write_slot_bit(flat[k + 1], bit, level)
		k += 2


# 寄存器 Q 串（排障用）：按寄存器序号取某台的 Q 电平
func reg_bit(i: int, bit: int) -> int:
	for bb in batches:
		if bb.prog == null:
			continue
		for r in bb.prog.reg_slots.size():
			return bb.reg_bit(r, bit)   # 只在单子电路/首条有寄存器时有意义
	return 0
