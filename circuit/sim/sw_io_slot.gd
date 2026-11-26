class_name SWIoSlot extends RefCounted

# 数据链物品在「位平面批量」里的那一位，冒充成一份 bundle 让实体层继续鸭子调用。
# 求值不在自己身上做（tick_fast 是空操作）：一台一算就退化成逐台路径了，
# 真正的推进由实体层每相位对整组调一次 SWIoBatch.tick()。

# 不写 SWIoBatch 类型：本文件是新增的，class_name 要等编辑器扫描后才会进
# global_script_class_cache，用类型标注会在「还没被编辑器扫过」的机器上直接编译失败
var group = null
var bit: int = -1
# 模板 bundle：接口名 / 接口清单这类静态信息直接问它
var tpl = null
# 本台各输入口最后一次写进来的电平（input_level 要能读回来）
var _lvl: Dictionary = {}
# 名字 -> 平面基底下标（组里算一次就够）；带组容量代次校验，扩容后要重取
var _in_fl: Dictionary = {}
var _out_fl: Dictionary = {}
var _gen: int = -1


func attach(g, b: int, template) -> void:
	group = g
	bit = b
	tpl = template
	_lvl = {}
	_in_fl = {}
	_out_fl = {}
	_gen = -1


# 缓存失效：组扩容会重排平面下标
func _flats(cache: Dictionary, name: String, write: bool) -> PackedInt32Array:
	if group.gen != _gen:
		_gen = group.gen
		cache.clear()
	var fl = cache.get(name, null)
	if fl != null:
		return fl
	fl = group.in_flats(name) if write else group.out_flats(name)
	cache[name] = fl
	return fl


# ===== 接口清单（模板 + 组里同一条 .swcir 的**全部**子电路）=====
# 不能只问 tpl：一个 .swcir 可能有多条子电路（mcu.swcir 就两条），
# 名字分散在不同子电路上；只取 subs[0] 会漏掉 output_east_2 这种口，
# 实体层建方向链时就会少一条，那个口永远收不到信号。
func _union_names(want_out: bool) -> Array:
	if group == null:
		if tpl == null:
			return []
		return tpl.output_names() if want_out else tpl.input_names()
	return group.union_names(want_out)


func input_names() -> Array:
	return _union_names(false)


func output_names() -> Array:
	return _union_names(true)


func has_input(name: String) -> bool:
	return input_names().has(name)


func has_output(name: String) -> bool:
	return output_names().has(name)


# ===== 写输入 =====
func set_input(name: String, level: int) -> void:
	if group == null or not group.supported:
		return
	var v: int = 1 if level != 0 else 0
	# 电平没变就不写：本台的位在平面里已经是这个值，写一次就是一次位运算 + 字典。
	# 必须是「写过这个口」才敢跳过：没写过时平面里是 _seed_bit 灌的模板电平，
	# 可能与调用方眼里的默认 0 不同，跳了就会把种子电平一直留在那儿。
	if _lvl.has(name) and int(_lvl[name]) == v:
		return
	_lvl[name] = v
	var fl: PackedInt32Array = _flats(_in_fl, name, true)
	var n: int = fl.size()
	if n == 0:
		return
	var wi: int = bit >> 6
	var m: int = 1 << (bit & 63)
	var im: int = ~m
	var i: int = 0
	while i < n:
		var buf: PackedInt64Array = group.batches[fl[i]].buf
		var o: int = fl[i + 1] + wi
		if v != 0:
			buf[o] = buf[o] | m
		else:
			buf[o] = buf[o] & im
		i += 2


func write_input_bits(names: Array, code: int, bit_base: int) -> void:
	for i in names.size():
		set_input(str(names[i]), (code >> (bit_base - i)) & 1)


func input_level(name: String) -> int:
	return int(_lvl.get(name, 0))


# ===== 求值：由组统一推进 =====
func tick_fast() -> void:
	pass


func settle(_max_iter: int = 0) -> int:
	return 0


# ===== 读输出 =====
func output_level(name: String) -> int:
	if group == null:
		return 0
	var fl: PackedInt32Array = _flats(_out_fl, name, false)
	var n: int = fl.size()
	if n == 0:
		return 0
	var wi: int = bit >> 6
	var sh: int = bit & 63
	var i: int = 0
	while i < n:
		var buf: PackedInt64Array = group.batches[fl[i]].buf
		if int((buf[fl[i + 1] + wi] >> sh) & 1) != 0:
			return 1
		i += 2
	return 0


func read_output_bits(names: Array) -> int:
	if group == null:
		return 0
	var m: int = 0
	for i in names.size():
		if output_level(names[i]) != 0:
			m |= 1 << i
	return m


func reg_q_text() -> String:
	if group == null:
		return "-"
	return group.reg_text(bit)


# ===== 寄存器状态搬运（分屏接管边界）=====
func snapshot_regs() -> PackedInt32Array:
	if group == null:
		return PackedInt32Array()
	return group.snapshot_regs(bit)


func apply_reg_state(st: PackedInt32Array) -> void:
	if group == null or st.is_empty():
		return
	group.apply_reg_state(bit, st)