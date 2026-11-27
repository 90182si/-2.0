class_name SWIOCatalog extends RefCounted

# ==========================================================================
# 接口元件可选名称清单（唯一手动扩展点）
#
# 输入接口（EXTERNAL_INPUT）只能选 INPUT_NAMES 里的名字；
# 输出接口（EXTERNAL_OUTPUT）只能选 OUTPUT_NAMES 里的名字。
# 想加新名字：直接往下面两个数组里加一行即可 —— HUD 的名称下拉框会跟着变，
# 不用改面板代码。
#
# 输出名若同时出现在机器人动作表（scene/entity/sw_robot_actions.gd）里，
# 机器人每拍就会把这个输出电平当成一个动作执行；不登记的输出名只当时序信号看。
# 检测通道是成对的：输出 detect_sig_<位> 拼方向码，输入 detect_res_<位> 收 8 位码。
# 两边都是「编号小的在左（最高位）」：sig_0/sig_1/sig_2 权重 4/2/1（后 5 位保留），
# res_0..2 = 方向码，res_3..7 = 物品码（权重 16/8/4/2/1）。
# ==========================================================================

# 输入接口可选名（电平由边界层/机器人写入）
# detect_res_0..7 = 检测码的 8 位（编号小的在左）：前 3 位方向码、后 5 位物品码，由机器人写
const INPUT_NAMES: Array[String] = [
	"clk",
	"detect_res_0", "detect_res_1", "detect_res_2", "detect_res_3",
	"detect_res_4", "detect_res_5", "detect_res_6", "detect_res_7",
	#数据线：LED 的左边邻居每拍把它自己的 data_out 电平写进来（见 SWEntityLayerSystem 的
	#「数据链物品」region）。没有左邻居时恒为 0
	"led_in",
]
# 输出接口可选名（机器人读它做动作；顺序即下拉框顺序）
# push 是**事件输出**：不是绑定合同的必备项（合同仍是 move + rotation），
# 但名字必须出现在这里，HUD 下拉框才能选出来，机器人那边才有事件可接。
# detect_sig_0..2 = 告诉机器人本拍要检测哪个**绝对方向**（0 北 / 2 东 / 6 西…），
# 编号小的口是高位（sig_0=4、sig_1=2、sig_2=1），sig_3..7 保留；
# 它们不是动作（不进动作表），只是把检测结果的选择权交给电路。
const OUTPUT_NAMES: Array[String] = [
	"move", "rotation", "push",
	"detect_sig_0", "detect_sig_1", "detect_sig_2", "detect_sig_3",
	"detect_sig_4", "detect_sig_5", "detect_sig_6", "detect_sig_7",
	#LED 的显示颜色：3 位，编号小的在左（led_out_0 = 权重 4），取值 0..7 对应
	#SWRobotActions.LED_COLORS 那 8 个颜色（0 = 灭）
	"led_out_0", "led_out_1", "led_out_2",
	#数据线输出：每拍一个电平，喂给右边邻居的 led_in。
	#MCU 用它当主控输出；LED 用它把数据继续往右转发（级联）
	"data_out",
]

# 引脚类型显示名（下标 = SWDefine.CircuitPinType）
const PIN_TYPE_NAMES: Array[String] = ["无", "输入", "输出"]
# 方向显示名（下标 = SWDefine.SW_Dir）
const DIR_NAMES: Array[String] = ["上", "右", "下", "左"]

# 是不是接口元件（只这两类有 io_name）
static func is_port(comp_type: int) -> bool:
	return comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT \
			or comp_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT

# 某类接口元件的可选名清单（基础系统名 + 运行时自定义名）；非接口元件返回空数组
static func options_for(comp_type: int) -> Array[String]:
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
		return all_input_names()
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		return all_output_names()
	return []

# 「输入」/「输出」；非接口元件返回空串
static func kind_name(comp_type: int) -> String:
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
		return "输入"
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		return "输出"
	return ""

static func dir_name(dir: int) -> String:
	if dir < 0 or dir >= DIR_NAMES.size():
		return "?"
	return DIR_NAMES[dir]

static func pin_type_name(pin_type: int) -> String:
	if pin_type < 0 or pin_type >= PIN_TYPE_NAMES.size():
		return "?"
	return PIN_TYPE_NAMES[pin_type]

# 元件定义的悬停说明（HUD 工具栏 tooltip 用）：
# 第一行元件名，接口元件再补「可选名称」，最后每个引脚一行「方向: 输入/输出」
static func describe_define(def: SWBuildDefine) -> String:
	if def == null:
		return ""
	var lines := PackedStringArray([def.buildName])
	var kind: String = kind_name(def.circuit_component_type)
	if not kind.is_empty():
		lines.append("%s接口：左键点击元件可改名" % kind)
		var opts: Array[String] = options_for(def.circuit_component_type)
		lines.append("可选名称：" + ", ".join(PackedStringArray(opts)))
	#寄存器的两个输入脚从图标上看不出区别（都是「输入」），接反了 Q 就永远不翻。
	#这里把逻辑脚写清楚：CLK 和 D 一颠倒，分频电路会静默失效
	if def.circuit_component_type == SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
		lines.append("逻辑脚：上 = CLK　左 = D　右 = Q（跟着旋转一起转）")
	elif def.circuit_component_type == SWDefine.CircuitComponentType.NOT_GATE:
		lines.append("逻辑脚：下 = 输入　上 = 输出")
	if def.build_pin != null:
		for pin: SWBuildPinDefine in def.build_pin:
			lines.append("%s: %s" % [dir_name(pin.pin_dir), pin_type_name(pin.pin_define)])
	return "\n".join(lines)


# ==========================================================================
# 运行时自定义名（全局共享叠加层）
#
# 上面两个 const 是基础系统名；这里叠加一份**运行时可编辑**的自定义名清单，
# 由 HUD 名称面板的「添加 / 删除」按钮维护，所有电路 / 存档共用。
# 自定义名和系统名一样受保护：SWIODirection.is_system_name 认它们，因此不参与
# 按方向自动重排（旋转 / 读档后名字不变）。
#
# 持久化到 user://io_custom_names.json：读档时会跑 _reassign_port_names，
# 自定义名必须在那时就被认出来才不会被覆盖，所以跨重启也要在。
# 测试可把 custom_store_path 指到临时文件再 reset_custom_names() 隔离，
# 避免污染真实清单。
# ==========================================================================
static var custom_store_path: String = "user://io_custom_names.json"
static var _custom_loaded: bool = false
static var _custom_input: Array[String] = []
static var _custom_output: Array[String] = []

static func _ensure_custom_loaded() -> void:
	if _custom_loaded:
		return
	_custom_loaded = true
	_custom_input = []
	_custom_output = []
	if not FileAccess.file_exists(custom_store_path):
		return
	var f := FileAccess.open(custom_store_path, FileAccess.READ)
	if f == null:
		return
	var data: Variant = JSON.parse_string(f.get_as_text())
	f.close()
	if typeof(data) != TYPE_DICTIONARY:
		return
	for n: Variant in data.get("input", []):
		var s := str(n)
		if not s.is_empty() and not _custom_input.has(s):
			_custom_input.append(s)
	for n: Variant in data.get("output", []):
		var s := str(n)
		if not s.is_empty() and not _custom_output.has(s):
			_custom_output.append(s)

static func _save_custom() -> void:
	var f := FileAccess.open(custom_store_path, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify({"input": _custom_input, "output": _custom_output}))
	f.close()

# 某类接口的自定义名（副本）
static func custom_names_for(comp_type: int) -> Array[String]:
	_ensure_custom_loaded()
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
		return _custom_input.duplicate()
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		return _custom_output.duplicate()
	return []

# 是不是自定义名（输入或输出清单里都查）
static func is_custom_name(n: String) -> bool:
	_ensure_custom_loaded()
	return _custom_input.has(n) or _custom_output.has(n)

# 基础系统名 + 自定义名（去重，自定义名排在后面）
static func all_input_names() -> Array[String]:
	_ensure_custom_loaded()
	var a := INPUT_NAMES.duplicate()
	for n: String in _custom_input:
		if not a.has(n):
			a.append(n)
	return a

static func all_output_names() -> Array[String]:
	_ensure_custom_loaded()
	var a := OUTPUT_NAMES.duplicate()
	for n: String in _custom_output:
		if not a.has(n):
			a.append(n)
	return a

# 校验自定义名：非空、仅字母 / 数字 / 下划线、不能以方向自动名前缀开头
#（避免与 output_<dir>_<n> / input_<dir>_<n> 混淆）、不与已有系统名 / 自定义名重复。
# 前缀硬编码而非引用 SWIODirection，避免两个类互相引用造成加载顺序问题。
static func is_valid_custom_name(n: String) -> bool:
	if n.is_empty():
		return false
	if n.begins_with("output_") or n.begins_with("input_"):
		return false
	for c: String in n:
		if not (c in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"):
			return false
	if INPUT_NAMES.has(n) or OUTPUT_NAMES.has(n):
		return false
	if is_custom_name(n):
		return false
	return true

# 添加自定义名（校验失败返回 false）；成功即落盘
static func add_custom_name(comp_type: int, n: String) -> bool:
	_ensure_custom_loaded()
	n = n.strip_edges()
	if not is_valid_custom_name(n):
		return false
	if comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT:
		_custom_input.append(n)
	elif comp_type == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		_custom_output.append(n)
	else:
		return false
	_save_custom()
	return true

# 删除自定义名（系统名不在清单里，find<0 返回 false）；成功即落盘
static func remove_custom_name(comp_type: int, n: String) -> bool:
	_ensure_custom_loaded()
	var arr: Array[String] = _custom_input \
			if comp_type == SWDefine.CircuitComponentType.EXTERNAL_INPUT else _custom_output
	var k := arr.find(n)
	if k < 0:
		return false
	arr.remove_at(k)
	_save_custom()
	return true

# 测试用：清空自定义名并落盘
static func reset_custom_names() -> void:
	_ensure_custom_loaded()
	_custom_input = []
	_custom_output = []
	_save_custom()
