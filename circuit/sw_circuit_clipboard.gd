class_name SWCircuitClipboard extends RefCounted
## 电路复制/粘贴的结构化剪贴板编解码（纯函数，无副作用，可单测）。
##
## 复制时把选中建筑序列化成一段带格式标记的 JSON 字符串写进系统剪贴板
## （DisplayServer.clipboard_set）；粘贴(Ctrl+V)时读回（clipboard_get）→decode→
## records_to_builds 还原成临时「源建筑」数组，再交给建筑层既有的
## _start_clipboard_job 克隆进手持层。位置存的是相对选中中心的偏移，粘贴时以
## 原点为中心重建，放置手感与复制一致。
##
## 字段口径与存档 core/manager/sw_save_manager.gd save_builds 对齐
## （def=buildName / rot / comp_type / circuit_on / signal_state / in_loop / state），
## 但不含绝对坐标与隧道配对 id（隧道粘贴后不配对，交放置时的几何重配，与读档同口径）。

const MARKER := "sw_circuit_clip"
const VERSION := 1
## 场景标识：剪贴板内容只允许被对应场景粘贴（机器人场景的串带 scene="robot"，
## 走 SWRobotClipboard 的独立 marker）。旧版串没有 scene 字段，按电路串兼容。
const SCENE := "circuit"

## 剪贴板读写统一走这里：headless 下 DisplayServer 剪贴板是空操作（set 不存、get 返 ""），
## 测试置 _test_mode=true 用内存串替代，产品路径（_test_mode=false）仍是真实系统剪贴板。
static var _test_mode: bool = false
static var _test_text: String = ""

static func write_clipboard(text: String) -> void:
	if _test_mode:
		_test_text = text
	else:
		DisplayServer.clipboard_set(text)

static func read_clipboard() -> String:
	if _test_mode:
		return _test_text
	return DisplayServer.clipboard_get()

## 选中建筑 → 结构化字符串。center 为选中中心，pos 存相对偏移。
## states（可选）用于覆盖建筑自身的 save_state()：手持预览克隆不建电路组件，
## 接口名 / 开关 / 锁存状态只存在建筑层的 _clip_states 里，编码时要按克隆取回。
static func encode(builds: Array, center: Vector2i, states: Dictionary = {}) -> String:
	var arr: Array = []
	for b in builds:
		if b == null or b.buildDefine == null:
			continue
		var rel: Vector2i = b.buildAxisPos - center
		# LED 的实时电平在 currentSignal()，其余元件用静态 signal_state（与存档同口径）。
		# 手持预览克隆不建电路组件，取实时电平会顺手把组件建出来，所以只信静态字段
		var sig: int = int(b.signal_state)
		if not bool(b.is_preview) and b.has_method("currentSignal"):
			sig = int(b.currentSignal())
		var st: Dictionary
		if states.has(b):
			st = states[b]
		else:
			st = b.save_state()
		arr.append({
			"def": str(b.buildDefine.buildName),
			"rot": int(b.rotation),
			"pos": {"x": rel.x, "y": rel.y},
			"comp_type": int(b.buildDefine.circuit_component_type),
			"circuit_on": bool(b.circuit_on),
			"signal_state": sig,
			"in_loop": bool(b.in_loop),
			"state": st,
		})
	return JSON.stringify({MARKER: VERSION, "scene": SCENE, "builds": arr})

## 字符串 → 记录数组（相对 pos）。非法/空/格式不符一律返回 []，绝不抛错。
static func decode(text: String) -> Array:
	if text.strip_edges() == "":
		return []
	# 用实例 parse 而非 parse_string：后者对非法串 push_error，
	# 剪贴板里本来就是任意用户文本，decode 的合同是「非法一律 []、不出声」
	var j := JSON.new()
	if j.parse(text) != OK:
		return []
	var parsed: Variant = j.data
	if not (parsed is Dictionary):
		return []
	if int(parsed.get(MARKER, 0)) != VERSION:
		return []
	# 跨场景拒绝：机器人场景复制的串（scene="robot"）不许进电路粘贴；
	# 缺省视为电路串，兼容加标识之前复制的旧剪贴板内容
	if str(parsed.get("scene", SCENE)) != SCENE:
		return []
	var builds: Variant = parsed.get("builds", null)
	if not (builds is Array):
		return []
	var out: Array = []
	for r in builds:
		if not (r is Dictionary):
			continue
		var dn: Variant = r.get("def", "")
		if not (dn is String) or dn == "":
			continue
		out.append(r)
	return out

## 按名字解析建筑定义（res://res/<名>.tres + 别名回退），与读档同一套口径。
static func resolve_def(def_name: String, alias: Dictionary) -> SWBuildDefine:
	var path := "res://res/" + def_name + ".tres"
	if not ResourceLoader.exists(path) and alias.has(def_name):
		path = "res://res/" + str(alias[def_name]) + ".tres"
	if ResourceLoader.exists(path):
		return load(path) as SWBuildDefine
	return null

## 记录数组 → 临时源建筑（相对 pos，未入图）。供 _start_clipboard_job 再次克隆。
## 用 preview=false 完整建组件：寄存器 save_state 依赖电路组件读 q，预览体会丢状态。
## 解析不到定义的记录跳过（不阻断整段粘贴）。
static func records_to_builds(records: Array, alias: Dictionary) -> Array[SWBuildItemDefine]:
	var out: Array[SWBuildItemDefine] = []
	for r in records:
		var def := resolve_def(str(r.get("def", "")), alias)
		if def == null:
			continue
		var p: Dictionary = r.get("pos", {})
		var pos := Vector2i(int(p.get("x", 0)), int(p.get("y", 0)))
		var b := SWDefine.SWBuildCreator(pos, def, int(r.get("rot", 0)))
		b.circuit_on = bool(r.get("circuit_on", false))
		b.signal_state = int(r.get("signal_state", SWDefine.CircuitSignal.NONE))
		b.in_loop = bool(r.get("in_loop", false))
		b.load_state(r.get("state", {}))
		out.append(b)
	return out