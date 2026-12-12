class_name SWCircuitManager extends RefCounted

# ==========================================================================
# .swcir（纯电路文件）的导出 / 列举 / 加载。
#
# 一个 .swcir 与一个存档同名（user://saves/<存档名>.swcir），内容是该存档里
# **含接口元件的电路分组**：
#   电路分组 → SWNetlist（纯整数表）→ JSON
# 加载侧反向：JSON → SWNetlist.from_dict → SWCircuitBundle（可脱离实体跑拍）。
#
# 只导出「含 EXTERNAL_INPUT / EXTERNAL_OUTPUT 的电路」：普通存档不生成文件，
# 已有同名 .swcir 会被删掉（否则会留下上一次保存的旧电路）。
#
# 可用性判定：只要文件能读、且至少含 1 条电路就算可用。
# 接口名（clk / move / rotation / detect_* ...）和电路条数都不参与判定：一条电路接哪些
# 接口、一个文件里有几条电路，全交给玩家自己接线——机器人一拍会把文件内**所有含接口
# 的电路分组**都跑一遍（见 SWCircuitSet）。
# ==========================================================================

const BUNDLE := preload("res://circuit/sim/sw_circuit_bundle.gd")
# 多电路文件的复合 bundle（接口与 SWCircuitBundle 同名，实体层不用区分）
const CIRCUIT_SET := preload("res://circuit/sim/sw_circuit_set.gd")
# 导出器：保存电路时顺手把 Verilog 源码固化成文本
const SWVerilogEmitter := preload("res://circuit/export/sw_verilog_emitter.gd")

const FILE_EXT := ".swcir"

# 电路文件与存档同目录：读 DSH_TEST_SAVE_DIR（单元测试沙箱）的逻辑复用存档管理器，
# 避免两处各写一份、测试里一半走沙箱一半走真实存档。
static var DIR_PATH: String:
	get:
		return SWSaveManager._get_save_dir()

const VERSION := 1


# ===== 路径 =====
static func file_path(name: String) -> String:
	return DIR_PATH + "/" + name + FILE_EXT


# 单条电路的 Verilog 文件路径：**文件名必须等于模块名**。
# Verilator -Wall 的 DECLFILENAME 会检查这一点，编辑器侧跳转/工具链也依赖它。
static func verilog_file(name: String, module_name: String) -> String:
	return DIR_PATH + "/" + name + "__" + module_name + ".v"


# 存档对应的 Verilog 镜像目录（每条电路一个文件，见 write_verilog）
static func verilog_dir(name: String) -> String:
	return DIR_PATH + "/" + name + "_v"


static func _ensure_dir() -> void:
	if not DirAccess.dir_exists_absolute(DIR_PATH):
		DirAccess.make_dir_recursive_absolute(DIR_PATH)


#把建筑表编译成 .swcir 里的电路记录（**不落盘**）。
#分屏「改完结构立即同步到选中物品」用它当场编一份 bundle：写文件会破坏「不保存返回就回滚」。
static func build_records(save_name: String, builds: Array) -> Array:
	var records: Array = []
	var index: int = 0
	for group: Dictionary in _group_by_circuit(builds):
		var rec: Dictionary = _export_circuit(group["builds"], index, save_name)
		if rec.is_empty():
			continue
		records.append(rec)
		index += 1
	return records


#电路记录 → 可运行 bundle（单条 = SWCircuitBundle，多条 = SWCircuitSet，与 load_bundle 同口径）
static func bundle_from_records(records: Array):
	if records.is_empty():
		return null
	if records.size() == 1:
		return build_bundle(records[0])
	var pack = CIRCUIT_SET.new()
	for c: Dictionary in records:
		var b = build_bundle(c)
		if b != null:
			pack.add_bundle(b)
	return pack if not pack.is_empty() else null


#内存里按建筑表编译一份 bundle（不读写任何文件）。
#右侧活电路与左侧实体由此跑**同一种仿真**（都是编译出来的 bundle），时序样本才逐拍一致。
static func compile_from_builds(save_name: String, builds: Array):
	return bundle_from_records(build_records(save_name, builds))


# ===== 导出 =====
# 把存档里所有含接口元件的电路写成同名 .swcir。
# 返回写入的文件路径；空串表示「没有可导出的电路」（此时顺带清掉旧文件）。
#
# 每条电路记录里同时存一份 **Verilog 源码**（"verilog" 字段）：
# 机器人/物品绑定的时候直接拿这份源码去 Verilator 编译，
# 而不是运行时再从网表重新拼一遍代码（那样两边实现一旦漂移，
# 游戏里跑的电路和代码框里看到的就是两份东西了）。
static func export_all(save_name: String, builds: Array) -> String:
	var path: String = file_path(save_name)
	var records: Array = build_records(save_name, builds)
	if records.is_empty():
		# 这里可能是「曾经有接口电路、现在删掉了」：旧文件必须一起消失
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
		return ""
	_ensure_dir()
	var data: Dictionary = {
		"version": VERSION,
		"source_save": save_name,
		"circuits": records,
	}
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		push_error("[SWCircuitManager] 无法写入电路文件: %s (%s)" % [path, str(FileAccess.get_open_error())])
		return ""
	f.store_string(JSON.stringify(data, "\t"))
	f.close()
	# 同时落一份可读的 .v（同名同目录）。这是给人看的镜像：
	# 真正驱动仿真的是 .swcir 里的 verilog 字段，这个文件坏掉/被删掉都不影响运行。
	write_verilog(save_name, records)
	return path


# .swcir 里每条电路记录的模块名（Verilator 拿它当生成的 C++ 类名）。
# 一个存档里有多条电路，模块名必须各不相同，否则 Verilator 会报重复定义。
static func circuit_module_name(save_name: String, index: int) -> String:
	var base: String = SWVerilogEmitter.sanitize_module_name(save_name)
	# 单条电路的存档不加后缀：模块名就等于存档名，最直观
	return base + ("" if index == 0 else "_" + str(index))


# 把电路记录写成 Verilog 镜像：**每条电路一个 .v，文件名 = 模块名**。
# 多条电路不再塞进同一个文件——Verilator -Wall 会对一个文件里的多个 module
# 报 MULTITOP（多个顶层），而且 DECLFILENAME 要求文件名与模块名一致。
# 返回写出的文件路径列表（按记录顺序）；没写出返回空数组。
static func write_verilog(save_name: String, records: Array) -> PackedStringArray:
	var out := PackedStringArray()
	var dir: String = verilog_dir(save_name)
	# 先清掉上次的镜像，避免删掉的电路还留着一个孤儿 module
	if DirAccess.dir_exists_absolute(dir):
		for f: String in DirAccess.get_files_at(dir):
			if f.get_extension() == "v":
				DirAccess.remove_absolute(dir + "/" + f)
	for rec in records:
		var v: String = str(rec.get("verilog", ""))
		if v.is_empty():
			continue
		var mn: String = str(rec.get("module", ""))
		if mn.is_empty():
			continue
		out.append(mn + ".v")
	if out.is_empty():
		return out
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	for i in records.size():
		var v2: String = str(records[i].get("verilog", ""))
		var mn2: String = str(records[i].get("module", ""))
		if v2.is_empty() or mn2.is_empty():
			continue
		var f2: FileAccess = FileAccess.open(dir + "/" + mn2 + ".v", FileAccess.WRITE)
		if f2 == null:
			push_error("[SWCircuitManager] 无法写入 Verilog: %s" % (dir + "/" + mn2 + ".v"))
			continue
		f2.store_string(v2)
		f2.close()
	return out


# 一条电路分组 → 文件里的一条记录（没有接口元件返回空字典）
static func _export_circuit(members: Array, index: int, save_name: String) -> Dictionary:
	var module_name: String = circuit_module_name(save_name, index)
	var ex := SWNetlistExport.new()
	var nl: SWNetlist = ex.export_netlist(members)
	var ins: Array = []
	var outs: Array = []
	for b in members:
		if b == null or b.buildDefine == null:
			continue
		var t: int = b.buildDefine.circuit_component_type
		if t != SWDefine.CircuitComponentType.EXTERNAL_INPUT \
				and t != SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
			continue
		# dev 下标 = 网表元件顺序（导出器跳过电线/无电路组件的建筑）
		var dev: int = ex.dev_builds.find(b)
		if dev < 0:
			continue
		var nets: PackedInt32Array = nl.nets_of(dev)
		var rec: Dictionary = {
			"name": str(b.get("io_name")),
			"dev": dev,
			"nets": Array(nets),
			"net_id": int(nets[0]) if nets.size() > 0 else -1,
		}
		if t == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
			ins.append(rec)
		else:
			outs.append(rec)
	if ins.is_empty() and outs.is_empty():
		return {}
	#源元件的初始电平：机器人侧拿不到世界，必须随文件存。
	#少了这一段，加载后所有内部开关/按钮/时钟都是 0，
	#「拿开关当常量 1」的电路（带使能的计数器等）会永远输出 0。
	var sources: Array = []
	for dev in nl.src_devs:
		var sb = ex.dev_builds[dev] if dev < ex.dev_builds.size() else null
		sources.append({"dev": dev, "level": _source_level(sb)})
	#名称排序：同一个存档导出两次要得到逐字节相同的文件（否则版本管理里全是噪声）
	ins.sort_custom(func(a, b) -> bool: return str(a["name"]) < str(b["name"]))
	outs.sort_custom(func(a, b) -> bool: return str(a["name"]) < str(b["name"]))
	return {"index": index, "inputs": ins, "outputs": outs, "sources": sources,
			"regs": _regs_of(members, ex, nl), "netlist": nl.to_dict(),
			# 固化成 Verilog 源码一起存：绑定端直接拿去给 Verilator 编译，
			# 运行时不再从网表重新拼代码（避免两边实现漂移）
			"verilog": str(SWVerilogEmitter.new().emit_netlist(nl, module_name)),
			"module": module_name}


#寄存器现值：机器人侧读档后要能「接着上次那一刻」跑，而不是从 0 重来。
#下标用 netlist 元件序（与 inputs/outputs/sources 同一套 dev 编号），按 dev 升序保证
#同一存档导出两次逐字节相同
static func _regs_of(members: Array, ex, nl: SWNetlist) -> Array:
	var out: Array = []
	for b in members:
		if b == null or b.buildDefine == null:
			continue
		if b.buildDefine.circuit_component_type != SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
			continue
		var dev: int = ex.dev_builds.find(b)
		if dev < 0:
			continue
		var st: Dictionary = b.call("save_state") if b.has_method("save_state") else {}
		out.append({"dev": dev, "q": int(st.get("q", 0)), "clk": int(st.get("clk", 0))})
	out.sort_custom(func(a, b) -> bool: return int(a["dev"]) < int(b["dev"]))
	return out


#源元件当前电平（导出到 .swcir 的 sources 段）
#按定义类型分派而不是按类名：headless 下类名全局缓存可能未刷新
static func _source_level(b) -> int:
	if b == null or b.buildDefine == null:
		return 0
	match b.buildDefine.circuit_component_type:
		SWDefine.CircuitComponentType.EXTERNAL_INPUT:
			return 1 if int(b.get("level")) != 0 else 0
		SWDefine.CircuitComponentType.CLOCK:
			return 1 if int(b.get("curSig")) == int(SWDefine.CircuitSignal.HIGH) else 0
		SWDefine.CircuitComponentType.BUTTON, SWDefine.CircuitComponentType.SWITCH:
			return 1 if bool(b.get("pressed")) else 0
	return 0


# builds → 按所属电路分组（顺序按 circuitID，保证导出确定性）
static func _group_by_circuit(builds: Array) -> Array:
	var by: Dictionary = {}
	for b in builds:
		if b == null:
			continue
		var cir = b.circuit
		if cir == null:
			continue
		if not by.has(cir):
			by[cir] = []
		(by[cir] as Array).append(b)
	var cirs: Array = by.keys()
	cirs.sort_custom(func(a, b) -> bool: return a.circuitID < b.circuitID)
	var out: Array = []
	for c in cirs:
		out.append({"circuit": c, "builds": by[c]})
	return out


# ===== 列举 / 读取 =====
static func list_files() -> Array[String]:
	_ensure_dir()
	var names: Array[String] = []
	var dir: DirAccess = DirAccess.open(DIR_PATH)
	if dir == null:
		return names
	dir.list_dir_begin()
	var fn: String = dir.get_next()
	while fn != "":
		if not dir.current_is_dir() and fn.ends_with(FILE_EXT):
			names.append(fn.substr(0, fn.length() - FILE_EXT.length()))
		fn = dir.get_next()
	dir.list_dir_end()
	names.sort()
	return names


static func file_exists(name: String) -> bool:
	return FileAccess.file_exists(file_path(name))


static func load_file(name: String) -> Dictionary:
	var path: String = file_path(name)
	if not FileAccess.file_exists(path):
		return {}
	var f: FileAccess = FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var text: String = f.get_as_text()
	f.close()
	var json := JSON.new()
	if json.parse(text) != OK:
		push_error("[SWCircuitManager] 电路文件解析失败: " + path)
		return {}
	var data = json.data
	if not data is Dictionary:
		return {}
	if int(data.get("version", 0)) != VERSION:
		push_error("[SWCircuitManager] 电路文件版本不兼容: %s (v%s)" % [path, str(data.get("version", 0))])
		return {}
	return data


# 面板用摘要：能不能加载、为什么不能、接口清单
# 注意：接口清单是**所有电路的并集**，只给面板显示用，不作为可用性依据
static func summarize(name: String) -> Dictionary:
	var info: Dictionary = {
		"name": name,
		"exists": file_exists(name),
		"circuit_count": 0,
		"inputs": [],
		"outputs": [],
		"usable": false,
		"reason": "",
	}
	var data: Dictionary = load_file(name)
	if data.is_empty():
		info["reason"] = "文件不存在或解析失败"
		return info
	var circuits: Array = data.get("circuits", [])
	info["circuit_count"] = circuits.size()
	if circuits.is_empty():
		info["reason"] = "文件里没有电路"
		return info
	info["inputs"] = _names_of_all(circuits, "inputs")
	info["outputs"] = _names_of_all(circuits, "outputs")
	info["usable"] = true
	return info


# ===== 加载 =====
# 一条电路记录 → 可运行的 SWCircuitBundle（不做可用性校验，面板层自己判断）。
# 注意：返回类型故意不写 SWCircuitBundle —— 新建脚本的类名不在 headless 的全局类缓存里，
# 写了会直接解析失败（同项目里其它 new 类一律走 preload 的约定）
static func build_bundle(circuit: Dictionary):
	var nd: Dictionary = circuit.get("netlist", {})
	if nd.is_empty():
		return null
	var nl: SWNetlist = SWNetlist.from_dict(nd)
	var bundle = BUNDLE.new()
	bundle.setup_from_netlist(nl, circuit.get("inputs", []), circuit.get("outputs", []),
			circuit.get("sources", []))
	#老文件没有 sources 段：内部开关/按钮电平无从得知，只能全部按 0。
	#依赖「开关当常量 1」的电路会因此整片恒 0，提示重新保存一次存档
	if not circuit.has("sources") and not nl.src_devs.is_empty():
		push_warning("[SWCircuitManager] 第 %s 条电路是旧版文件（无源电平），内部开关/按钮按 0 处理；重新保存一次存档即可修复" % str(circuit.get("index", 0)))
	#寄存器现值：有 regs 段就按它续跑（旧文件没有这段，保持上电初值）
	if circuit.has("regs"):
		bundle.call("apply_regs", circuit.get("regs", []))
	return bundle


# 按文件加载：不可用的文件返回 null（不可用只指文件缺失 / 解析失败 / 文件里没有电路）
# 单电路 → 原生 SWCircuitBundle；多电路 → SWCircuitSet（一拍里逐条跑，输出取并集），
# 两者方法名一致，调用方无感
static func load_bundle(name: String):
	#不要先 summarize 再 load_file：两者都会把整份文件读出来 + 解析一遍 JSON，
	#而放置一台机器人就要跑一次 load_bundle，白读的那一遍纯浪费（~1ms/台）
	var data: Dictionary = load_file(name)
	var circuits: Array = data.get("circuits", [])
	if circuits.is_empty():
		return null
	if circuits.size() == 1:
		return build_bundle(circuits[0])
	var pack = CIRCUIT_SET.new()
	for c: Dictionary in circuits:
		var b = build_bundle(c)
		if b != null:
			pack.add_bundle(b)
	return pack if not pack.is_empty() else null


static func delete_file(name: String) -> bool:
	var path: String = file_path(name)
	if not FileAccess.file_exists(path):
		return true
	return DirAccess.remove_absolute(path) == OK


static func _names_of(list) -> Array:
	var out: Array = []
	for e in list:
		if e is Dictionary:
			out.append(str(e.get("name", "")))
	return out


# 多条电路的接口名 → 并集（去重 + 排序，面板显示用）
static func _names_of_all(circuits: Array, key: String) -> Array:
	var seen: Dictionary = {}
	for c in circuits:
		if not (c is Dictionary):
			continue
		for n in _names_of((c as Dictionary).get(key, [])):
			seen[n] = true
	var out: Array = seen.keys()
	out.sort()
	return out
