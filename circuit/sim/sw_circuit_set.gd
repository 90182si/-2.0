class_name SWCircuitSet extends RefCounted

# ==========================================================================
# 一个 .swcir 里可能有**多条互不相连的电路分组**（每条分组至少含一个接口元件）。
# 机器人一侧的口径：只要分组里出现接口元件，这条分组就得跟着节拍一起跑 ——
# 例如「一条 clk 驱动的时序电路 + 8 条 开关→detect_sig_<k> 的组合电路」，
# 合起来才构成一个完整的机器人控制器。
#
# 本类把多条 SWCircuitBundle 打包成一个**接口同名的复合 bundle**：
#   - 写输入：广播给每条子电路（没有该接口名的子电路静默忽略）
#   - 跑一拍：逐条 tick（各持独立 runtime / 寄存器状态，互不影响）
#   - 读输出：任一条子电路为高即 1（同一输出名出现在多条电路里时按 OR 合并）
#
# 这样实体层 / HUD / 时序图都不用区分「单电路」与「多电路」：
# load_bundle 单电路时仍返回原生 SWCircuitBundle，多电路时返回本类，
# 两者方法名完全一致（duck typing）。
# ==========================================================================

# 每条元素都是 SWCircuitBundle
var bundles: Array = []

# ===== 整拍原生快路径（与 SWCircuitBundle 同名同口径，duck typing）=====
# use_beat=false 强制整包走慢路径（对拍基准用；_no_beat 会递归到每条子电路）
var use_beat: bool = true
# prepare_beat 的聚合结果说明（失败时列出每条失败子电路的原因）
var beat_reason: String = ""

# name -> 拥有该接口的子电路下标（建一次，加电路时失效）。
# 为什么需要：一个 .swcir 里常有十几条分组（用户实测 17 条），而 clk 只接在其中一条上。
# 原实现每次 set_input / output_level / has_output 都广播给全部子电路，
# 几十台机器人 × 每拍十几次读写时全是白跑的字典查。
var _in_index: Dictionary = {}
var _out_index: Dictionary = {}
var _names_in: Array = []
var _names_out: Array = []
var _index_dirty: bool = true


func add_bundle(b) -> void:
	if b != null:
		bundles.append(b)
		_index_dirty = true


func size() -> int:
	return bundles.size()


func is_empty() -> bool:
	return bundles.is_empty()


# ===== 接口查询（取并集） =====
func has_input(name: String) -> bool:
	_ensure_index()
	return _in_index.has(name)


func has_output(name: String) -> bool:
	_ensure_index()
	return _out_index.has(name)


# 返回的数组**调用方只读、不要改**（内部缓存，不再每次新建）
func input_names() -> Array:
	_ensure_index()
	return _names_in


func output_names() -> Array:
	_ensure_index()
	return _names_out


# ===== 命令入 / 结果出 =====
# 写输入电平：只发给**真持这个接口**的那几条子电路（同名的才广播）
func set_input(name: String, level: int) -> void:
	_ensure_index()
	var idxs = _in_index.get(name, null)
	if idxs == null:
		return
	for i in idxs:
		bundles[i].set_input(name, level)


# 读回当前写入的输入电平：任一子电路为 1 即 1（多条电路接同一名字时按 OR）
func input_level(name: String) -> int:
	_ensure_index()
	var idxs = _in_index.get(name, null)
	if idxs == null:
		return 0
	for i in idxs:
		if int(bundles[i].input_level(name)) != 0:
			return 1
	return 0


# 一拍里把每条子电路都跑一遍。返回最后一条的结果（调用方不依赖返回值，
# 需要逐条结果时直接遍历 bundles）
func tick():
	var last = null
	for b in bundles:
		last = b.tick()
	return last


# 同上，但不打包差分结果（机器人侧用：没人读 SWSimResult）
func tick_fast() -> void:
	for b in bundles:
		b.tick_fast()


# 读输出电平：任一条子电路为高即 1
func output_level(name: String) -> int:
	_ensure_index()
	var idxs = _out_index.get(name, null)
	if idxs == null:
		return 0
	for i in idxs:
		if int(bundles[i].output_level(name)) != 0:
			return 1
	return 0


# 批量读：位图第 i 位 = names[i] 的电平（任一子电路为高即置位）
func read_output_bits(names: Array) -> int:
	_ensure_index()
	var m: int = 0
	for i in names.size():
		var idxs = _out_index.get(str(names[i]), null)
		if idxs == null:
			continue
		for b in idxs:
			if int(bundles[b].output_level(str(names[i]))) != 0:
				m |= 1 << i
				break
	return m


# 批量写位：names[i] 写 (code >> (bit_base - i)) & 1，只发给持该接口的子电路
func write_input_bits(names: Array, code: int, bit_base: int) -> void:
	_ensure_index()
	for i in names.size():
		var key: String = str(names[i])
		var idxs = _in_index.get(key, null)
		if idxs == null:
			continue
		var v: int = (code >> (bit_base - i)) & 1
		for b in idxs:
			bundles[b].set_input(key, v)


func reset() -> void:
	for b in bundles:
		b.reset()


# 各子电路的寄存器 Q 串用 "/" 串起来；全都没有寄存器时返回 "-"
func reg_q_text() -> String:
	var parts := PackedStringArray()
	for b in bundles:
		var t: String = str(b.reg_q_text())
		if t == "-":
			continue
		parts.append(t)
	if parts.is_empty():
		return "-"
	return "/".join(parts)


func describe() -> String:
	return "set(%d) in=%s out=%s" % [bundles.size(), str(input_names()), str(output_names())]


# ===== 寄存器状态搬运（分屏接管边界用；与 SWCircuitBundle 同名同口径）=====
# 返回每条子电路一份 stride2 数组，顺序与 .swcir 里的电路顺序一致
func snapshot_regs() -> Array:
	var out: Array = []
	for b in bundles:
		out.append(b.snapshot_regs())
	return out


# 每子电路一份源电平快照（序 = 源序号）。给「状态跟着物品走」采集开关/按钮电平用
func source_snapshots() -> Array:
	var out: Array = []
	for b in bundles:
		out.append(b.source_snapshot())
	return out


# 每子电路整批写源电平（条数对不上按较小者写，-1 跳过）
func apply_source_snapshots(list: Array) -> void:
	for i in mini(list.size(), bundles.size()):
		bundles[i].apply_source_levels(list[i])


# 按每条子电路的现值续跑（条数对不上就整批不写，宁可重置也不要错位灌值）
func apply_reg_states(list: Array) -> void:
	if list.size() != bundles.size():
		return
	for i in bundles.size():
		bundles[i].apply_reg_state(list[i])


# ===== 整拍原生快路径转发 =====
# 逐条建桥；**全部**成功才算成功。任何一条失败（例如含组合环路）整包退回慢路径：
# 慢路径对每条子电路都正确，快路径只在每条都能整拍下沉时才等价。
func prepare_beat(action_names: Array, sig_names: Array, res_names: Array) -> bool:
	var ok: bool = not bundles.is_empty()
	var reasons := PackedStringArray()
	for i in bundles.size():
		var b = bundles[i]
		if not bool(b.prepare_beat(action_names, sig_names, res_names)):
			ok = false
			reasons.append("[%d]%s" % [i, str(b.beat_reason)])
	beat_reason = ("ok(all %d)" % bundles.size()) if ok else "; ".join(reasons)
	return ok


# 全部子电路都就绪才走快路径（部分建桥失败时 beat_ready=false → 整包慢路径）
func beat_ready() -> bool:
	if not use_beat or bundles.is_empty():
		return false
	for b in bundles:
		if not bool(b.beat_ready()):
			return false
	return true


# 方向码按位 OR：各子电路的 sig 权重都是 2 的幂（sig_0 权 4），
# OR 各 dir 等价于「同名 sig 任一子电路为高即置位」再加权，与输出 OR 同口径
func beat_sig_dir() -> int:
	var dir: int = 0
	for b in bundles:
		dir |= int(b.beat_sig_dir())
	return dir


# 检测码广播给每条子电路（与 write_input_bits 同口径），动作位图按位 OR。
# 子电路互不相连、各持独立状态，顺序跑与慢路径逐条 tick 等价
func beat_step_high(code: int) -> int:
	var m: int = 0
	for b in bundles:
		m |= int(b.beat_step_high(code))
	return m


func beat_step_low() -> void:
	for b in bundles:
		b.beat_step_low()


# ===== 内部 =====
# 接口名 -> 子电路下标的索引（惰性重建；名字清单同时排好序）
func _ensure_index() -> void:
	if not _index_dirty:
		return
	_index_dirty = false
	_in_index.clear()
	_out_index.clear()
	_names_in = []
	_names_out = []
	for i in bundles.size():
		var b = bundles[i]
		for n in b.input_names():
			var k: String = str(n)
			if not _in_index.has(k):
				_in_index[k] = []
				_names_in.append(k)
			(_in_index[k] as Array).append(i)
		for n in b.output_names():
			var k: String = str(n)
			if not _out_index.has(k):
				_out_index[k] = []
				_names_out.append(k)
			(_out_index[k] as Array).append(i)
	_names_in.sort()
	_names_out.sort()
