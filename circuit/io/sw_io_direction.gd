class_name SWIODirection extends RefCounted

# ==========================================================================
# 接口元件的「方向命名」规则（唯一定义处）
#
# 朝向 -> 名字里的方向，取的是**对置方向**：
#   电路端子朝北(N)的输出接口 = 在机器人界面「向南输出」 -> output_south_*
#   电路端子朝北(N)的输入接口 = 在机器人界面「由南往北输入」 -> input_south_*
# 这样一对接口（朝北的输出 / 朝南的输入）端子正好相对，名字是 south / north，
# 于是 output_south_3 天然对应邻居的 input_north_3。
#
# 名字格式：<output_|input_><north|east|south|west>_<序号>
#   序号在同类型 + 同方向里从 0 连续编号，删除中间那个之后后面的往前补
#   （由 SWBuildLayerSystem._reassign_port_names 统一维护）。
#
# 系统保留名（clk / move / rotation / push / detect_* / led_* / data_out）**不参与**
# 这套编号：它们没有方向性，接口怎么转都还是原来那个名字、原来那个语义。
# ==========================================================================

# 下标 = 朝向 / 方向（SWDefine.SW_Dir：0 上/北，1 右/东，2 下/南，3 左/西）
const DIR_WORDS: Array[String] = ["north", "east", "south", "west"]

const OUTPUT_PREFIX: String = "output_"
const INPUT_PREFIX: String = "input_"

# 朝向 -> 名字里的方向下标（对置：+2）
static func name_dir(facing: int) -> int:
	return posmod(facing + 2, 4)

static func dir_word(d: int) -> String:
	if d < 0 or d >= DIR_WORDS.size():
		return ""
	return DIR_WORDS[d]

# 方向中文名（面板显示用）：和 DIR_WORDS 同下标
const DIR_CN: Array[String] = ["北", "东", "南", "西"]

static func dir_cn(d: int) -> String:
	if d < 0 or d >= DIR_CN.size():
		return "?"
	return DIR_CN[d]

# 朝向 -> 名字方向词；越界给空串
static func facing_word(facing: int) -> String:
	return dir_word(name_dir(facing))

# 自动名：output_south_3 / input_north_0
static func auto_name(is_output: bool, dir_idx: int, index: int) -> String:
	return (OUTPUT_PREFIX if is_output else INPUT_PREFIX) + dir_word(dir_idx) + "_" + str(index)

# 解析自动名：{is_output, dir, index}；不是这个格式返回空字典。
# 「是不是系统名」不要用它判断 —— 名字解析只认格式，系统名走 is_system_name
static func parse(n: String) -> Dictionary:
	var is_out: bool = n.begins_with(OUTPUT_PREFIX)
	var is_in: bool = n.begins_with(INPUT_PREFIX)
	if not is_out and not is_in:
		return {}
	var head: String = OUTPUT_PREFIX if is_out else INPUT_PREFIX
	var rest: String = n.substr(head.length())
	var us: int = rest.rfind("_")
	if us <= 0 or us >= rest.length() - 1:
		return {}
	var word: String = rest.substr(0, us)
	var num: String = rest.substr(us + 1)
	if not num.is_valid_int():
		return {}
	var d: int = DIR_WORDS.find(word)
	if d < 0:
		return {}
	return {"is_output": is_out, "dir": d, "index": int(num)}

# 从自动名里取序号（output_south_3 -> 3）；不是自动名返回 -1。
# 读档时用来给「只存了名字」的旧存档倒推次序键，保证升级前后编号不变
static func name_index(n: String) -> int:
	var p: Dictionary = parse(n)
	if p.is_empty():
		return -1
	return int(p["index"])

# 系统保留名：clk / move / rotation / push / detect_* / led_* / data_out，
# 以及运行时自定义名（SWIOCatalog 叠加层）。
# 这些名字既不自动生成、也不参与编号，旋转 / 读档后保持不变
static func is_system_name(n: String) -> bool:
	if n.is_empty():
		return false
	return SWIOCatalog.INPUT_NAMES.has(n) or SWIOCatalog.OUTPUT_NAMES.has(n) \
			or SWIOCatalog.is_custom_name(n)

# 名字归哪一类：1 = 输出类、0 = 输入类、-1 = 认不出
# （含自定义名：自定义输出名归输出类，自定义输入名归输入类）
static func is_output_name(n: String) -> bool:
	return SWIOCatalog.all_output_names().has(n) or n.begins_with(OUTPUT_PREFIX)

static func is_input_name(n: String) -> bool:
	return SWIOCatalog.all_input_names().has(n) or n.begins_with(INPUT_PREFIX)
