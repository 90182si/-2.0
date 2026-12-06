extends RefCounted

# ==========================================================================
# 电路 → Verilog-2001 文本导出器（L2 服务层：只读网表，产出字符串，不回写任何游戏状态）
#
# 输入 SWNetlist（纯整数表，见 circuit/sim/sw_netlist.gd），输出可直接喂 iverilog 的 .v 文本。
# 触发点只有一个：电路界面右下角的「Verilog 代码框」（view/hud/sw_verilog_panel.gd）
# 在玩家改完电路后**防抖**跑一次；绝不进每 tick 路径（SPEC-02 §6.6）。
#
# 语义口径（与组件求值逐条对齐，改这里之前先去读对应组件）：
#   DEV_SOURCE（时钟 / 按钮 / 开关 / 外部输入接口）：边界写入口 → 一个 input 端口
#   DEV_NOT   ：非门        out = ~in
#   DEV_AND   ：其余组合门  out = &{已接线的输入脚}      （一根都没接 = 恒 1）
#   DEV_REG   ：寄存器      always @(posedge clk 或 negedge rst_n) 采样 D（引擎是高电平清零）
#   DEV_LED   ：灯泡        out = |{全部接线方向}        （任一输入高就亮）
#   net       ：单驱动恒等，多驱动按线与（AND）归并，无驱动按「默认上拉约定」恒 0
#
# ========== 三段式：建图 → 化简 → 排序输出 ==========
# 不能一边遍历网表一边拼文本：那样输出的顺序是「net 表 → 元件表」的存储顺序，
# 和读者心里的「从输入往输出读」不一致，而且没有任何化简余地。
# 所以先把每个 net 的电平建成表达式节点（_build），在节点上做代数化简（_simplify），
# 最后按依赖排序展开成 assign（_flatten）。
#
# ========== 化简规则（与 circuit/compile/sw_gate_optimizer.gd 同一套，逐位等价） ==========
#   1. NOT(NOT(x))  → x        ← 双非门抵消，玩家最想看到的化简
#   2. AND(x)       → x        ← 单输入线与就是直通
#   3. AND(x, x)    → AND(x)   ← 去重
#   4. AND(…, 0)    → 0        ← 线与里有恒 0 项，整体恒 0
#   5. AND(…, 1)    → 丢掉恒 1 项
#   6. OR(x)        → x        ← 灯泡同理
#   7. OR(x, x)     → OR(x)    ← 去重
#   8. OR(…, 1)     → 1        ← 有灯就常亮
#   9. OR(…, 0)     → 丢掉恒 0 项
# 只做这些**代数恒等式**：不合并同类子表达式、不吸收（x | x&y）、不做卡诺图 ——
# 那些要么改变读者对电路的认知，要么需要全局重写，收益远小于风险。
#
# 命名规则（全部落在 [a-z_][a-z0-9_]* 且不以数字开头，中文只进注释）：
#   接口元件用玩家起的接口名（move / rotation / detect_sig_0 …），
#   时钟元件统一并成 clk 端口，其余元件用类型前缀 + 同前缀序号（switch0 / not1 / g2 / reg3 / led4）。
#   刻意**不用** CircuitComponentType 的枚举数值命名：枚举值会变，名字不该跟着变。
#
# 输出约定：所有输出的**最后一行**是问题清单 / 电路摘要（`// ok: …` 或 `// 需注意: …`），
# 界面把它显示在标题栏上，玩家不用读代码就能知道这份代码有没有坑。
# ==========================================================================

# 名字前缀（下标 = SWNetlist.DEV_*；LED 用专门的前缀）
const KIND_PREFIX: Array[String] = ["bit", "clock", "not", "gate", "reg", "led"]
#「由谁写进去的」：源按引擎分的三类给不同前缀，读代码时一眼能看出该谁驱动它
const SRC_CLOCK := "clock"
const SRC_BUTTON := "btn"
const SRC_SWITCH := "switch"
const SRC_PORT := "in"          # 外部输入接口没名字时的兜底前缀
const UNNAMED_OUT := "out"      # 外部输出接口没名字时的兜底前缀
const REG_PREFIX := "reg"
# 紧凑寄存器：每 REG_BITS 个 1bit 寄存器挤进一个整数，读写都用偏移。
# 16 位是 Verilog 整数最自然的宽度，也够一屏看清。
const REG_BITS := 16
# 打包变量的前缀。**不能**用 "reg"：寄存器自己的兜底名就是 reg0/reg1…
# （见 _prefix_of），撞车会生成 `assign reg0 = reg0[0];` 这种自引用。
const REG_PACK_PREFIX := "regs"
const GATE_PREFIX := "g"        # AND 类组合门（网表里和底下的元件可能不是 1:1）
const NOT_PREFIX := "not"
const LED_PREFIX := "led"
const WIRE_PREFIX := "n"        # 内部 net（多驱动归并后的线上电平）
# 单驱动的 net 不产生 wire：驱动名字直接用，多驱动才需要这个前缀

# 时钟端点：电路里所有时钟元件并成这一根
const CLK_PORT := "clk"
# 引擎里寄存器复位是**高电平**异步清零（SWBuildComponentCircuitRegister.evaluate：
# 南向 reset=1 期间 Q 恒 0）。Verilog 侧反过来暴露一个低有效的 rst_n，注释里写明
const RESET_PORT := "rst_n"

# 默认模块名。Verilator 会用 module 名给生成的 C++ 类命名，
# 所以多物品合成的大电路会各自传自己的名字进来（见 sanitize_module_name）。
const DEFAULT_MODULE := "circuit"
# 不能当模块名的保留字（只需挡住我们真会撞上的那批：接口名清洗后可能长成这些）
const RESERVED_WORDS := [
	"module", "endmodule", "input", "output", "inout", "wire", "reg", "assign",
	"always", "begin", "end", "if", "else", "case", "endcase", "function",
	"endfunction", "initial", "posedge", "negedge", "or", "and", "not", "xor",
	"buf", "signed", "unsigned", "parameter", "localparam", "generate",
	"endgenerate", "for", "while", "repeat", "forever", "task", "endtask",
	"integer", "real", "time", "wait", "disable", "fork", "join",
]

# 寄存器是纯内部变量（玩家明确要求），不对外提供读写口，这两个后缀已废弃

# 表达式节点种类
const E_TERM := 0    # 叶子：已经是一个名字或常量
const E_NOT := 1     # 非门
const E_AND := 2     # 与（多驱动线与折叠也在这一层）
const E_OR := 3      # 或（灯泡）

# 化简迭代上限：正常电路两三轮回合，这里只是死循环保险
const MAX_SIMPLIFY_PASSES := 16

# ========== 中止开关（后台导出被玩家的下一次改动顶掉时用） ==========
# 代码框的导出跑在 WorkerThreadPool 上，玩家每改一下电路就换代一次。
# 上一轮必须能**中途停下**：WorkerThreadPool 不能强杀任务，如果只能等它跑完，
# 新的一轮就得排在它后面，大电路上等于「改一下要等上一整趟算完」。
# 所以每 ABORT_CHECK_MASK+1 次循环问一次回调——Callable 调用本身有开销，
# 问太勤（每次循环都问）会把正常导出拖慢好几成。
const ABORT_CHECK_MASK := 0x3F
var _abort_check: Callable = Callable()
var _aborted: bool = false
var _abort_ticks: int = 0

# dev → 名字。用 Array 而不是 PackedStringArray：本文件是按路径 preload 使用的，
# 新建脚本的 class_name 缓存不一定刷新，退回内建类型最稳
var _names: Array = []
var _is_port: PackedByteArray = []          # dev → 1 = 已经是模块端口
var _port_in: PackedStringArray = []        # input 端口名（排序后输出）
var _port_out: PackedStringArray = []       # output 端口名
var _wire: PackedStringArray = []           # wire / reg 声明行
var _body: PackedStringArray = []           # assign / always 语句
var _notes: PackedStringArray = []          # 「需注意」条目（显示在标题栏）
var _used_names: Dictionary = {}            # 去重表
# 导出的模块名。Verilator 拿它当生成的 C++ 类名，多物品大电路按物品拼名字
var _module: String = DEFAULT_MODULE
# 隐式 wire 登记表：assign 的左边如果是没声明过的内部名，压到这里，
# 组装时统一补一行 `wire ...`。Verilog 允许隐式 net，但 Verilator 用
# `default_nettype none` 或 -Wall 下会报错，我们主动声明干净。
var _implicit: PackedStringArray = []
# 一条语句都没有的输出端口（玩家的输出接口接了个空线）：补一条恒 0，
# 否则 Verilator -Wall 报 UNDRIVEN。
var _undriven_outs: PackedStringArray = []

# ========== 表达式图 ==========
# 平行数组，节点号就是下标。不用 Dictionary 存节点：几千次化简里字典开销明显。
var _kinds: PackedByteArray = []
var _kids: Array = []                # 每个元素 PackedInt32Array（AND/OR 的项、NOT 的唯一输入）
var _terms: PackedStringArray = []   # E_TERM 的文本
var _is_const: PackedByteArray = []  # E_TERM → 1 表示常量
var _const_val: PackedByteArray = [] # 常量值（0/1）
var _memo: Dictionary = {}           # 结构键 → 节点号（同构节点只建一个）
var _comments: Dictionary = {}       # 节点号 → 行尾说明（第一次建立时给的才算）
# net 下标 → 电平节点号（-1 未建 / -2 正在建）
var _net_node: PackedInt32Array = []
# dev → 该元件的输出节点号（只有灯泡这种不驱动 net 的元件才单独记）
var _dev_node: Dictionary = {}
# 被合并掉的节点号 → 它现在等价的节点号（化简后同构表达式只留一份语句）
var _alias: Dictionary = {}
# 被引用两次以上、值得单独占一条 wire 的节点号集合（其余就地内联）
var _shared: Dictionary = {}
# dev → 该元件输出对应的节点号（反查行尾注释用）
var _node_dev: Dictionary = {}
# 节点号 → 它由哪个元件产生（面板靠它做「悬停元件 → 代码行」定位）
var _node_src: Dictionary = {}
# 元件名 → dev（寄存器打包按名字反查）
var _name_dev: Dictionary = {}
# 语句行号 → 来源元件 dev。**行号以最终文本为准**（_compose 拼完全部行后再折算），
# 因为前面插了几行标题注释、端口表行数也随端口数变，_body 的下标跟最终行号对不上。
var _body_dev: Dictionary = {}
var _line_map: Dictionary = {}          # 最终行号（0 基）→ dev
# 反查索引：dev 升序 / 对应最小行号，二分用（见 line_of_dev）
var _dev_keys: PackedInt32Array = []
var _dev_lines: PackedInt32Array = []
var _kinds_final: PackedByteArray = []  # 化简后仍是「运算符」的节点（用来算化简了多少步）

var _clock_count: int = 0
var _clock_port: bool = false   # 模块是否需要 clk 端口
var _reg_count: int = 0
var _reg_devs: Array = []       # 已发过 always 块的寄存器 dev（按网表顺序）
var _reg_slot: Dictionary = {}  # 寄存器名 → 位序号（打包成整数时用）
var _reg_words: PackedStringArray = []   # 打包变量名（regs0 / regs1 …，经 _unique 分配）
var _reg_slot_name: Dictionary = {}      # 寄存器名 → 它所在的打包变量名
var _reg_pins: Array = []                # 接位语句（登记后由 _flatten 按依赖顺序发）
var _src_count: int = 0
var _gate_count: int = 0        # 网表里实打实的组合门数量（化简前，用于摘要）
var _renamed: int = 0           # 接口名撞车退化成序号名的次数
var _written: int = 0           # 最终写出来的 assign 条数

# ========== 展开阶段的状态 ==========
var _node_name: Dictionary = {}  # 节点号 → 已分配的名字
var _emitted: Dictionary = {}    # 节点号 → 已发过语句
var _stack: Dictionary = {}      # 正在展开的节点（成环保护）
var _internal_seq: int = 0


# ==========================================================================
# 对外入口
# ==========================================================================
# 电路建筑列表 → Verilog 文本。内部自己导出网表，界面层不需要先编译一遍。
# builds 里电线 / 无电路组件的建筑会被 SWNetlistExport 自动跳过。
func emit_builds(builds: Array, module_name: String = DEFAULT_MODULE) -> String:
	_line_map = {}
	_dev_keys = PackedInt32Array()
	_dev_lines = PackedInt32Array()
	_set_module(module_name)
	_aborted = false
	_abort_ticks = 0
	if builds.is_empty():
		return _empty_circuit_text()
	if _abort_now():
		return ""
	return emit_netlist(SWNetlistExport.new().export_netlist(builds), module_name)


# 网表 → Verilog 文本（测试 / 离线工具的直接入口）
func emit_netlist(nl: SWNetlist, module_name: String = DEFAULT_MODULE) -> String:
	_reset(nl)
	_line_map = {}
	_dev_keys = PackedInt32Array()
	_dev_lines = PackedInt32Array()
	_set_module(module_name)
	_aborted = false
	_abort_ticks = 0
	if nl.dev_count() == 0:
		return _empty_circuit_text()
	# 每个阶段之间都问一次「这一轮还算不算数」。被中止时返回空串，
	# 调用方（后台作业）会按代号把这份结果整个丢掉，不会显示出去。
	_assign_names(nl)
	if _abort_now():
		return ""
	_build(nl)
	if _abort_now():
		return ""
	_simplify()
	if _abort_now():
		return ""
	_flatten(nl)
	if _abort_now():
		return ""
	var text: String = _compose(nl)
	if _aborted:
		return ""
	_build_line_index()
	return text


# ==========================================================================
# 中止开关
# ==========================================================================
# 注册中止检查：回调返回 true 表示「这一轮已经作废」，导出会尽快收工（返回空串）。
# 不注册 = 永不中止（同步导出与测试走的就是这条路）。
func set_abort_check(cb: Callable) -> void:
	_abort_check = cb
	_aborted = false
	_abort_ticks = 0


# 这一轮是不是被中止了（返回空串时用它区分「电路本来就空」和「被顶掉」）
func was_aborted() -> bool:
	return _aborted


# 阶段边界上的检查：每次都真问（一轮导出只有几次，开销可以忽略）
func _abort_now() -> bool:
	if _aborted:
		return true
	if _abort_check.is_valid() and bool(_abort_check.call()):
		_aborted = true
	return _aborted


# 循环体内的检查：攒够 ABORT_CHECK_MASK+1 次才真问（见文件头常量处的说明）
func _check_abort() -> bool:
	if _aborted:
		return true
	if not _abort_check.is_valid():
		return false
	_abort_ticks += 1
	if (_abort_ticks & ABORT_CHECK_MASK) != 0:
		return false
	return _abort_now()


# 模块名要能进 Verilog 标识符、还要能被 Verilator 当文件名用：
# 只留 [a-z0-9_]，首字符不能是数字。多物品合成的大电路会按物品名拼名字，
# 名字里出现中文/空格/连字符都会让 Verilator 直接拒绝，所以一律在这里洗。
static func sanitize_module_name(raw: String) -> String:
	var s: String = raw.strip_edges().to_lower()
	var out: String = ""
	var last_sep: bool = false
	for i in s.length():
		var ch: String = s[i]
		if (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9"):
			out += ch
			last_sep = false
		elif ch == "_" or ch == "-" or ch == "." or ch == " ":
			# 分隔符一并折叠成一个下划线，避免 "a  b" 变成 "a__b"、末尾拖个 "_"
			if not out.is_empty() and not last_sep:
				out += "_"
				last_sep = true
		# 其余（中文、标点、emoji…）直接丢掉
	while out.ends_with("_"):
		out = out.substr(0, out.length() - 1)
	if out.is_empty():
		return DEFAULT_MODULE
	if out[0] >= "0" and out[0] <= "9":
		out = "m_" + out
	# Verilog 关键字不能当模块名（Verilator 会报 syntax error）
	if RESERVED_WORDS.has(out):
		out += "_m"
	return out


func _set_module(raw: String) -> void:
	_module = sanitize_module_name(raw)


# 最终行号（0 基）→ 来源元件 dev。没有归属的行不在表里。
func line_map() -> Dictionary:
	return _line_map


# 元件 dev → 它在导出里的第一行（0 基），没有对应代码就返回 -1。
# 走的是与 line_map() 同一张表，所以两者永远一致。
#
# 端口元件（输入/输出接口）自己通常没有语句行 —— 它的名字只在端口表里出现一次。
# 这时返回 -1 让界面去高亮端口声明行，比硬指到别的元件那行更诚实。
func line_of_dev(dev: int) -> int:
	if dev < 0:
		return -1
	if _dev_keys.is_empty():
		_build_line_index()
	# 按 dev 升序排好的平行数组，二分查找
	var lo: int = 0
	var hi: int = _dev_keys.size() - 1
	while lo <= hi:
		var mid: int = (lo + hi) >> 1
		var d: int = _dev_keys[mid]
		if d == dev:
			return int(_dev_lines[mid])
		if d < dev:
			lo = mid + 1
		else:
			hi = mid - 1
	return -1


# 把 _line_map 摊成「dev 升序 / 对应最小行号」两条平行数组，二分反查要用。
# 某个元件有多行（寄存器同时有 always 体和接位语句）时取最靠上那行。
#
# ⚠ 不能拿「行号数组」直接二分找 dev：行号升序不等于 dev 升序，
#   那样二分会落到错的位置（踩过：整张表都返回 -1）。
func _build_line_index() -> void:
	var best: Dictionary = {}
	for ln in _line_map.keys():
		var d: int = int(_line_map[ln])
		var l: int = int(ln)
		if not best.has(d) or l < int(best[d]):
			best[d] = l
	var devs: Array = best.keys()
	devs.sort()
	_dev_keys = PackedInt32Array()
	_dev_lines = PackedInt32Array()
	for d in devs:
		_dev_keys.append(int(d))
		_dev_lines.append(int(best[d]))


# 没有电路时的占位文本（界面在电路被清空时也显示它，而不是空白）
func _empty_circuit_text() -> String:
	return "\n".join(PackedStringArray([
		"// 电路为空：先摆元件（开关 / 非门 / 寄存器 / 灯泡），这里会实时生成 Verilog",
		"module %s(" % _module,
		"    input wire  unused",
		");",
		"endmodule",
		"",
		"// ok: 空电路",
	])) + "\n"


func _reset(nl: SWNetlist) -> void:
	_names.clear()
	_is_port = PackedByteArray()
	_port_in = PackedStringArray()
	_port_out = PackedStringArray()
	_wire = PackedStringArray()
	_body = PackedStringArray()
	_notes = PackedStringArray()
	_used_names = {}
	_implicit = PackedStringArray()
	_undriven_outs = PackedStringArray()
	_kinds = PackedByteArray()
	_kids = []
	_terms = PackedStringArray()
	_is_const = PackedByteArray()
	_const_val = PackedByteArray()
	_memo = {}
	_comments = {}
	_node_src = {}
	_name_dev = {}
	_body_dev = {}
	_line_map = {}
	_kinds_final = PackedByteArray()
	_net_node = PackedInt32Array()
	_net_node.resize(nl.net_count())
	_net_node.fill(-1)
	_dev_node = {}
	_alias = {}
	_shared = {}
	_node_dev = {}
	_node_name = {}
	_emitted = {}
	_stack = {}
	_reg_devs = []
	_reg_slot = {}
	_reg_words = PackedStringArray()
	_reg_slot_name = {}
	_reg_pins = []
	_clock_count = 0
	_clock_port = false
	_reg_count = 0
	_src_count = 0
	_gate_count = 0
	_renamed = 0
	_written = 0
	_internal_seq = 0
	_names.resize(nl.dev_count())
	_is_port.resize(nl.dev_count())
	_is_port.fill(0)


# ==========================================================================
# 第 1 步 给每个元件发名字（和它是不是端口无关）
#
# 为什么先发名字再收端口：端口名要和 wire 名抢同一个命名空间。
# 先收端口再发 wire 名的话，「接口叫 n7、内部走线也叫 n7」这种撞车就发现不了。
# ==========================================================================
func _assign_names(nl: SWNetlist) -> void:
	for dev in nl.dev_count():
		if _check_abort():
			return
		if _is_clock(nl, dev):
			_clock_count += 1
	# 接口名先占坑：接口名是玩家在面板里起的，优先级最高，撞车也只换后面来的那个。
# **源元件一律按输入端口处理**，不管 role 是不是 ROLE_INTERNAL：
# 它的电平来自引擎外部（玩家拨开关），不声明成 input 就会在代码里凭空出现
# 一个未定义标识符（踩过：加法器3 的 switch0..switch9 全没进端口表）。
	for dev in nl.dev_count():
		var role: int = nl.role_of(dev)
		var is_source: bool = nl.dev_kind[dev] == SWNetlist.DEV_SOURCE
		# 灯泡是纯装饰，不进端口表也不生成代码（玩家定的语义：led 完全消失）。
		# 它连着的逻辑如果只喂给灯泡，会因为没有读者而被整体消掉。
		var is_led: bool = nl.dev_kind[dev] == SWNetlist.DEV_LED
		if is_led:
			continue
		if role == SWNetlist.ROLE_INTERNAL and not is_source:
			continue
		var raw: String = nl.label_name(dev)
		var nm: String = _sanitize(raw)
		if nm.is_empty():
			nm = _fallback_port_name(nl, dev, role == SWNetlist.ROLE_INPUT or is_source)
		elif _is_clock(nl, dev):
			# 时钟元件统一叫 clk：多出来的也接到这根线上（标题栏会提示）
			nm = CLK_PORT
		elif _used_names.has(nm):
			_renamed += 1
			nm = _unique(nm + "_" + str(dev))
		else:
			_used_names[nm] = dev
		_names[dev] = nm
		_used_names[nm] = dev
		_is_port[dev] = 1
		var is_in: bool = role == SWNetlist.ROLE_INPUT or is_source
		# 源元件对外是进线端口，其余设备元件是只读的 output
		if is_in:
			_port_in.append(nm)
		else:
			_port_out.append(nm)
		if nm == CLK_PORT and is_in:
			_clock_port = true
	# 其余元件：类型前缀 + 同前缀内序号（与接口名/走线名共用去重表）
	var counters: Dictionary = {}
	for dev in nl.dev_count():
		if _is_port[dev] == 1:
			continue
		var prefix: String = _prefix_of(nl, dev, nl.dev_kind[dev])
		var k: int = int(counters.get(prefix, 0))
		counters[prefix] = k + 1
		_names[dev] = _unique(prefix + str(k))
		if nl.dev_kind[dev] == SWNetlist.DEV_SOURCE:
			_src_count += 1
	# 名字 → 元件：寄存器打包要按名字反查它属于哪个 dev（面板定位也要用）
	for dev2 in _names.size():
		_name_dev[str(_names[dev2])] = dev2
	# clk 端口只在「电路里真有寄存器」时才需要：没寄存器的纯组合电路
	# 凭空多一个 clk 端口，端口列表就和玩家画的电路对不上了。
	# （早先这里写的是 `_clock_port = _clock_port or not _port_in.has(CLK_PORT)`，
	#   等于无条件为 true，任何电路都会多出一个 clk 端口。）
	if _clock_port and not _port_in.has(CLK_PORT):
		_port_in.insert(0, CLK_PORT)
	_reg_ports(nl)
	_port_in.sort()
	_port_out.sort()


# 寄存器是**纯内部变量**（玩家明确要求）：
# 既不进端口表，也不对外读可写——它就是电路里的一个状态位，
# 只在模块内部由 always 块采样 D，外面看不到也改不了。
func _reg_ports(_nl: SWNetlist) -> void:
	pass


# 寄存器的 Q 输出接在哪根 net 上（哪个输出脚接了线就算哪根；没有就 -1）
func _reg_q_net(nl: SWNetlist, dev: int) -> int:
	for d in 4:
		if (nl.dev_out_mask[dev] & (1 << d)) == 0:
			continue
		var nid: int = nl.pin_net(dev, d)
		if nid >= 0:
			return nid
	return -1


func _prefix_of(nl: SWNetlist, dev: int, kind: int) -> String:
	match kind:
		SWNetlist.DEV_SOURCE:
			return SRC_CLOCK if _is_clock(nl, dev) else SRC_SWITCH
		SWNetlist.DEV_REG:
			return REG_PREFIX
		SWNetlist.DEV_NOT:
			return NOT_PREFIX
		SWNetlist.DEV_LED:
			return LED_PREFIX
		SWNetlist.DEV_AND:
			return GATE_PREFIX
	return KIND_PREFIX[SWNetlist.DEV_UNKNOWN]


# 接口没名字（或名字全是不合法字符）时的兜底：输入口 in<dev>、输出口 out<dev>、灯泡 led<dev>
func _fallback_port_name(nl: SWNetlist, dev: int, is_input: bool) -> String:
	var base: String = SRC_PORT if is_input else UNNAMED_OUT
	if nl.dev_kind[dev] == SWNetlist.DEV_LED:
		base = LED_PREFIX
	elif nl.dev_kind[dev] == SWNetlist.DEV_SOURCE:
		# 源元件没起名字时保留语义前缀（开关 / 按钮），不要退化成 in<序号>：
		# 玩家看到 switch0 就知道是自己在面板上拨的那个开关。
		base = SRC_CLOCK if _is_clock(nl, dev) else SRC_SWITCH
	return _unique(base + str(dev))


func _unique(base: String) -> String:
	var nm: String = base
	var i: int = 1
	while _used_names.has(nm):
		nm = base + "_" + str(i)
		i += 1
	_used_names[nm] = true
	return nm


# 时钟类源：统一并成模块的 clk 端口。判据是接口名叫 clk（玩家放的时钟输入口）。
func _is_clock(nl: SWNetlist, dev: int) -> bool:
	return _sanitize(nl.label_name(dev)) == CLK_PORT


# ==========================================================================
# 第 2 步 建表达式图
# ==========================================================================
func _new_node(kind: int, kids: PackedInt32Array, comment: String) -> int:
	var id: int = _kinds.size()
	_kinds.append(kind)
	_kids.append(kids)
	_terms.append("")
	_is_const.append(0)
	_const_val.append(0)
	if not comment.is_empty():
		_comments[id] = comment
	return id


func _new_term(name: String) -> int:
	var id: int = _new_node(E_TERM, PackedInt32Array(), "")
	_terms[id] = name
	return id


func _new_const(v: int) -> int:
	var key: String = "c%d" % v
	if _memo.has(key):
		return int(_memo[key])
	var id: int = _new_node(E_TERM, PackedInt32Array(), "")
	_terms[id] = "1'b%d" % v
	_is_const[id] = 1
	_const_val[id] = v
	_memo[key] = id
	return id


# 建一个 NOT/AND/OR。同构算子只建一次（建图期就顺手做了「同参数去重」）。
# AND/OR 是可交换的：键里的操作数要排序，否则 a&b 与 b&a 会被当成两个节点，
# 化简后就会在文本里出现两条一模一样的 assign（踩过：加法器里 n2 与 n4 重复）。
func _make_op(kind: int, kids: PackedInt32Array, comment := "") -> int:
	if kids.is_empty():
		# 空 AND = 恒 1（那一路本来就没条件）；空 OR = 恒 0（没接任何灯源）
		return _new_const(1 if kind == E_AND else 0)
	var key: String = _op_key(kind, kids)
	if _memo.has(key):
		return int(_memo[key])
	var id: int = _new_node(kind, kids, comment)
	_memo[key] = id
	return id


func _op_key(kind: int, kids: PackedInt32Array) -> String:
	var parts := PackedStringArray()
	for k in kids:
		parts.append(str(k))
	var s: String = ",".join(parts)
	if kind == E_AND or kind == E_OR:
		var sorted := kids.duplicate()
		sorted.sort()
		var sp := PackedStringArray()
		for k in sorted:
			sp.append(str(k))
		s = ",".join(sp)
	return "%d:%s" % [kind, s]


# 节点是不是常量，是的话值是多少（不是常量返回 -1）
func _const_of(n: int) -> int:
	if _kinds[n] == E_TERM and _is_const[n] == 1:
		return int(_const_val[n])
	return -1


# 每个 net 的电平建成节点。寄存器 Q 与源是图的入口（叶子），不往里展开。
func _build(nl: SWNetlist) -> void:
	for dev in nl.dev_count():
		var kind: int = nl.dev_kind[dev]
		if kind == SWNetlist.DEV_NOT or kind == SWNetlist.DEV_AND:
			_gate_count += 1
		if _check_abort():
			return
	# 按 net 顺序建，但依赖关系是任意序的：元件读的输入 net 可能排在它自己的输出
	# 后面（网表按 netId 排，跟拓扑无关）。所以 _build_net 必须是**递归**的，
	# 遇到没建好的 net 就地往下建；寄存器 Q 与源是叶子，把反馈环切在时序边界上。
	for ni in nl.net_count():
		if _check_abort():
			return
		if _net_node[ni] < 0:
			_build_net(nl, ni)
	# 灯泡不驱动任何 net（它只有输入脚），所以永远不会在上面那轮里被建到。
	# 它的电平是它自己的 OR 节点，必须单独建，否则导出时灯泡凭空消失。
	for dev in nl.led_devs:
		if _dev_node.has(dev):
			continue
		_dev_node[dev] = _make_op(E_OR, _input_nodes(nl, dev, true), "灯泡：任一输入为高即亮")


func _build_net(nl: SWNetlist, ni: int) -> int:
	# 已经建好就返回同一个节点：同一根 net 必须对应同一个节点，
	# 否则化简会把它当成两个不同的中间量，白白多出一条语句。
	if _net_node[ni] >= 0:
		return _net_node[ni]
	# -2 = 「正在建」：说明撞上组合环了（net A 的驱动里读到了 net A）。
	# 这时不能返回 -2 本身——那不是合法节点号，调用方（_input_nodes / _build_net_owner）
	# 拿到它放进 _kids 会一路扩散，最后在 _expr_text 里递归到栈溢出。
	# 环上的电流没有确定值，按「未驱动约定」给恒 0 兜底，并把这个问题记进标题栏。
	if _net_node[ni] == -2:
		_notes.append("组合环：net 自己读自己，环上的线按 0 处理")
		return _new_const(0)
	var cnt: int = nl.driver_count(ni)
	if cnt == 0:
		# 悬空 net（SPEC-02 §6 的「默认上拉约定」）：恒 0。
		_net_node[ni] = _new_const(0)
		return _net_node[ni]
	# 先占位成 -2（「正在建」），避免组合环把递归撑爆；真成环时它就是常量兜底
	_net_node[ni] = -2
	var node: int = _build_net_owner(nl, ni, cnt)
	if node < 0:
		node = _new_const(0)
	_net_node[ni] = node
	return node


func _build_net_owner(nl: SWNetlist, ni: int, cnt: int) -> int:
	if cnt == 1:
		return _node_of_dev_out(nl, nl.driver_dev(ni, 0))
	var kids := PackedInt32Array()
	var names := PackedStringArray()
	for k in cnt:
		var dv: int = nl.driver_dev(ni, k)
		kids.append(_node_of_dev_out(nl, dv))
		names.append(_dev_comment(nl, dv))
	return _make_op(E_AND, kids, "线与：" + " & ".join(names))


func _sole_driver_of(nl: SWNetlist, ni: int) -> int:
	# net 上唯一的驱动元件号（没有或多于一个都返回 -1）。
	# 只读元件的转发逻辑用它判断「这根线是不是我自己在驱」，
	# 是的话再转发就会绕回自引用。
	if ni < 0:
		return -1
	if nl.driver_count(ni) != 1:
		return -1
	return int(nl.driver_dev(ni, 0))


func _node_of_dev_out(nl: SWNetlist, dev: int) -> int:
	if dev < 0 or dev >= _names.size():
		return _new_const(0)
	var kind: int = nl.dev_kind[dev]
	var node: int = -1
	# 只读元件（外部输出接口、灯泡这类一个 net 都不驱动的）：它不是信号源，
	# 它「输出」的是它读到的那个值。当成自身名字返回会变成
	# `n = n` 的自引用 —— 导出里就是「组合环：net 自己读自己，环上的线按 0 处理」，
	# 玩家看到的是 `assign output_east_0 = 1'b0;` 外加一句「没有接任何驱动」。
	# 所以这里转发到它读的 net，让输出端口拿到真正的上游表达式。
	if nl.dev_out_mask[dev] == 0:
		var nid_ro: int = _first_input_net(nl, dev)
		if nid_ro >= 0:
			var ni_ro: int = int(nl.net_id_to_index.get(nid_ro, -1))
			var owner: int = _sole_driver_of(nl, ni_ro) if ni_ro >= 0 else -1
			# 只有「驱动者不是它自己」时才转发，否则又绕回自引用
			if ni_ro >= 0 and owner != dev:
				var fwd: int = _build_net(nl, ni_ro)
				if fwd >= 0:
					if not _node_dev.has(dev):
						_node_dev[dev] = fwd
					if not _node_src.has(fwd):
						_node_src[fwd] = dev
					return fwd
	match kind:
		SWNetlist.DEV_SOURCE, SWNetlist.DEV_REG:
			# 源 / 寄存器 Q：边界上的叶子，不再往里展开
			node = _new_term(str(_names[dev]))
		SWNetlist.DEV_NOT:
			var nid: int = _first_input_net(nl, dev)
			var ni: int = int(nl.net_id_to_index.get(nid, -1)) if nid >= 0 else -1
			var arg: int = _build_net(nl, ni) if ni >= 0 else _new_const(0)
			node = _make_op(E_NOT, PackedInt32Array([arg]), "非门")
		SWNetlist.DEV_AND:
			node = _make_op(E_AND, _input_nodes(nl, dev, false), "与门")
		SWNetlist.DEV_LED:
			node = _make_op(E_OR, _input_nodes(nl, dev, true), "灯泡：任一输入为高即亮")
	if node < 0:
		node = _new_term(str(_names[dev]))
	# 记下反查表，_dev_of_node 用它给语句配行尾注释
	if not _node_dev.has(dev):
		_node_dev[dev] = node
	# 节点 → 来源元件：面板靠它做「悬停元件 → 代码行」定位。
	# **用 if not has**：同一个元件可能被建两次（别名字典先命中过一次），
	# 保留第一次的归属才是这条语句真正的出处。
	if not _node_src.has(node):
		_node_src[node] = dev
	return node


# 门输入脚上的 net 节点（按引脚顺序，去重）。
# is_led = false 时只认 in_mask 里声明的输入脚；灯泡四向全是输入口，读「接了线的任意方向」。
func _input_nodes(nl: SWNetlist, dev: int, is_led: bool) -> PackedInt32Array:
	var out := PackedInt32Array()
	for d in 4:
		var net_id: int = nl.pin_net(dev, d)
		if net_id < 0:
			continue
		if not is_led and (nl.dev_in_mask[dev] & (1 << d)) == 0:
			continue
		var ni: int = int(nl.net_id_to_index.get(net_id, -1))
		if ni < 0:
			continue
		var n: int = _build_net(nl, ni)
		# n 理论上总是 >= 0（_build_net 保证），但成环时它可能是兜底的 0 常量；
		# 重复项要去掉，否则化简前的中间表示里会出现同一个操作数几百份。
		if n >= 0 and not out.has(n):
			out.append(n)
	return out


# 非门只有一个输入脚（参考坐标 DOWN，世界方向随旋转），取第一个接线的输入脚
func _first_input_net(nl: SWNetlist, dev: int) -> int:
	for d in 4:
		if (nl.dev_in_mask[dev] & (1 << d)) == 0:
			continue
		var net_id: int = nl.pin_net(dev, d)
		if net_id >= 0:
			return net_id
	return -1


func _dev_comment(nl: SWNetlist, dev: int) -> String:
	var nm: String = str(_names[dev])
	match nl.dev_kind[dev]:
		SWNetlist.DEV_SOURCE: return nm + "（源）"
		SWNetlist.DEV_NOT: return nm + "（非门）"
		SWNetlist.DEV_REG: return nm + "（寄存器 Q）"
		SWNetlist.DEV_AND: return nm + "（与门）"
		SWNetlist.DEV_LED: return nm + "（灯泡）"
	return nm


# ==========================================================================
# 第 3 步 化简：在图上折到不动点
#
# 节点只会引用更早建的节点（建图自底向上），所以按序号扫一遍就是拓扑序。
# 一个节点被化简后，引用它的父节点在**下一轮**才能受益，所以反复折直到零改动。
# 每个节点化简后仍然是一个独立节点、编号不变 —— 只是它指向的东西变了，
# 这样已建立的引用不会悬空。
# ==========================================================================
func _simplify() -> void:
	var passes: int = 0
	while passes < MAX_SIMPLIFY_PASSES:
		if _abort_now():
			return
		var changed: int = 0
		for n in _kinds.size():
			if _check_abort():
				return
			changed += _simplify_node(n)
		if changed == 0:
			break
		passes += 1
	# 化简会让原本不同的节点「撞成」同一形态（比如两个都折成 ~x），
	# 这里再合并一遍，免得文本里出现两条一模一样的 assign。
	_merge_identical()
	_kinds_final = PackedByteArray()
	_kinds_final.resize(_kinds.size())
	for n in _kinds.size():
		_kinds_final[n] = 1 if _kinds[n] != E_TERM else 0


# 把形态完全相同的运算符节点合并成最早的那个（等价节点只留一份语句）
func _merge_identical() -> void:
	var seen: Dictionary = {}
	var redirect: Dictionary = {}
	for n in _kinds.size():
		if _check_abort():
			return
		if _kinds[n] == E_TERM:
			continue
		var key: String = _op_key(_kinds[n], _kids[n])
		if seen.has(key):
			redirect[n] = int(seen[key])
			continue
		seen[key] = n
	if redirect.is_empty():
		return
	# 重定向：所有指向被合并节点的引用都改成指向保留者。
	# 不能只 _adopt（拷贝形态）—— 父节点里存的还是旧 id，文本里就会出现
	# 「同一个表达式写两遍」和「先引用后定义」（踩过：灯泡排在它的线之前）。
	for n in _kinds.size():
		if _kinds[n] == E_TERM:
			continue
		var kids: PackedInt32Array = _kids[n]
		var changed: bool = false
		for i in kids.size():
			var k: int = kids[i]
			if redirect.has(k):
				kids[i] = _resolve_redirect(redirect, k)
				changed = true
		if changed:
			_kids[n] = kids
	# 被合并掉的节点直接降级成「叶子别名」：它不再是独立表达式，
	# _flatten 见到 E_TERM 就不会给它单独发 assign（否则会写出 n4 = n0 这种空转）。
	# 同时把 net / 器件索引一起改指保留者，端口表才能拿到正确的节点。
	for src in redirect.keys():
		var dst: int = _resolve_redirect(redirect, int(src))
		_kinds[src] = E_TERM
		_is_const[src] = 0
		_terms[src] = "@alias"
		_kids[src] = PackedInt32Array()
		_alias[src] = dst
	for i in _net_node.size():
		var nn: int = _net_node[i]
		if nn >= 0 and _alias.has(nn):
			_net_node[i] = _resolve_redirect(redirect, nn)
	for dev in _dev_node.keys():
		var dn: int = int(_dev_node[dev])
		if dn >= 0 and _alias.has(dn):
			_dev_node[dev] = _resolve_redirect(redirect, dn)


# 顺着重定向表一路跟到底（A→B→C 取 C）
func _resolve_redirect(redirect: Dictionary, n: int) -> int:
	var cur: int = n
	var guard: int = 0
	while redirect.has(cur) and guard < 64:
		var nxt: int = int(redirect[cur])
		if nxt == cur:
			break
		cur = nxt
		guard += 1
	return cur


# 顺着别名一路跟到底（被合并掉的节点最终指向保留下来的那个）
func _resolve_alias(n: int) -> int:
	var cur: int = n
	var guard: int = 0
	while _alias.has(cur) and guard < 64:
		var nxt: int = int(_alias[cur])
		if nxt == cur:
			break
		cur = nxt
		guard += 1
	return cur


func _simplify_node(n: int) -> int:
	var kind: int = _kinds[n]
	if kind == E_TERM:
		return 0
	var kids: PackedInt32Array = _kids[n]
	if kind == E_NOT:
		if kids.is_empty():
			return 0
		var a: int = kids[0]
		# 规则 1：NOT(NOT(x)) → x
		if _kinds[a] == E_NOT and not _kids[a].is_empty():
			_adopt(n, int(_kids[a][0]))
			return 1
		return 0
	# AND / OR：去常量、去重、单输入直通
	var is_and: bool = kind == E_AND
	var kept := PackedInt32Array()
	var changed: int = 0
	for kid in kids:
		var c: int = _const_of(kid)
		if c >= 0:
			# 规则 4/8：AND 里有 0 → 整体 0；OR 里有 1 → 整体 1
			if (c == 0) == is_and:
				_adopt(n, _new_const(0 if is_and else 1))
				return 1
			# 规则 5/9：恒等项（AND 里的 1 / OR 里的 0）直接丢掉
			changed += 1
			continue
		if kept.has(kid):
			changed += 1     # 规则 3/7：去重
			continue
		kept.append(kid)
	if changed == 0:
		return 0
	if kept.is_empty():
		# 项全被丢掉：AND 恒 1、OR 恒 0
		_adopt(n, _new_const(1 if is_and else 0))
		return 1
	if kept.size() == 1:
		# 规则 2/6：单输入直通
		_adopt(n, kept[0])
		return 1
	_kids[n] = kept
	return 1


# 让节点 n「变成」节点 m：拷贝 m 的形态。
# 不删节点、不改编号：n 可能已经被父节点引用，编号必须稳定。
# 注意 _kids 要 duplicate：PackedInt32Array 是引用语义，直接共享会让后续
# 改 n 的子节点时把 m 也一起改掉（踩过一次，表现为化简结果错乱）。
func _adopt(n: int, m: int) -> void:
	if m == n:
		return
	_kinds[n] = _kinds[m]
	var src: PackedInt32Array = _kids[m]
	_kids[n] = src.duplicate()
	_terms[n] = _terms[m]
	_is_const[n] = _is_const[m]
	_const_val[n] = _const_val[m]
	if _comments.has(m) and not _comments.has(n):
		_comments[n] = _comments[m]


# ==========================================================================
# 第 4 步 展开成语句（按依赖顺序）
#
# 只有「有名字的、被别处读到的」节点才需要写出来：
#   · 端口（输入 / 输出 / 灯泡）：名字固定，直接 assign
#   · 寄存器 Q：已有 reg 声明，不 assign，只在 always 里赋值
#   · 其余内部节点：第一次被引用时分配 wire 名 n<序号>，全篇同名
# 顺序靠递归保证：发一条语句前，先把它的输入全部发出去（先定义、后使用）。
# 化简后没人读的中间量自然不写 —— 这就是玩家要的「化简」。
# ==========================================================================
# ==========================================================================
# 第 4 步 拓扑排序：先排电路，再按排好的顺序生成代码
#
# 之前的做法是「生成时靠递归深度倒推先后」，本质是试探：
# 深度相同的两个门谁先谁后取决于遍历顺序，寄存器接位更是只能靠
# 「登记得早」把它们挤到前面。玩家看到的就是「先用后定义」。
#
# 现在显式分两遍：
#   ① 拓扑排序：从源元件（接口输入 / 源 / 寄存器 Q）出发，沿 net 往下走，
#      一个元件的所有输入都被访问过，才轮到它 —— 这就是 Kahn 算法。
#      走不完的（组合环）用深度兜底，并在摘要里报出来。
#   ② 按排好的顺序生成语句：轮到谁就发谁，不需要再各自找依赖。
# ==========================================================================
func _topo_order(nl: SWNetlist) -> Array:
	var order: Array = []          # 排好的元件（dev 下标）
	var indeg: Dictionary = {}     # dev → 还没排队的输入数
	var out_nets: Dictionary = {}  # dev → 它驱动的 net 下标数组
	for dev in nl.dev_count():
		indeg[dev] = 0
		out_nets[dev] = []
	# 每个元件「还在等几个输入」= 它读的 net 里有几个是被别的元件驱动的
	for dev in nl.dev_count():
		var wait: int = 0
		for slot_idx in 4:
			var nid: int = nl.pin_net(dev, slot_idx)
			if nid < 0:
				continue
			var ni: int = int(nl.net_id_to_index.get(nid, -1))
			if ni < 0:
				continue
			# 一根线有多个驱动（线与）时，要等所有驱动。
			# **排除自己驱动自己**：接口输入 / 源元件两根脚常接在同一根线上
			# （引擎里「一进一出」的写法），寄存器 Q 与自己的 D 环回也是常见的；
			# 把这些算进入度，源元件就永远进不了队列，整张图退化成登记顺序
			# （踩过：ready 为空，拓扑排序直接被兜底分支接管）。
			for drv in _net_drivers(nl, ni):
				if int(drv) != dev:
					wait += 1
		indeg[dev] = wait
	# 反查：driver → 它驱动的 net 下标
	for ni in nl.net_count():
		var drivers: PackedInt32Array = _net_drivers(nl, ni)
		for d in drivers:
			var list: Array = out_nets.get(int(d), [])
			if not list.has(ni):
				list.append(ni)
			out_nets[int(d)] = list
	# 起点：不读任何被驱动 net 的元件（接口输入、悬空源）
	var ready: Array = []
	for dev in nl.dev_count():
		if int(indeg[dev]) == 0:
			ready.append(dev)
	var seq: int = 0
	while not ready.is_empty():
		var dev: int = int(ready.pop_front())
		order.append(dev)
		for ni in (out_nets[dev] as Array):
			for load in _net_loads(nl, int(ni)):
				var ld: int = int(load)
				if not indeg.has(ld):
					continue
				indeg[ld] = int(indeg[ld]) - 1
				if int(indeg[ld]) == 0:
					ready.append(ld)
		seq += 1
	# 组合环上的元件永远等不到：按剩余输入数当「深度」兜底补在后面，
	# 保证每个元件都被发出一次（否则元件凭空消失）
	if order.size() < nl.dev_count():
		var rest: Array = []
		for dev in nl.dev_count():
			if not order.has(dev):
				rest.append(dev)
		rest.sort_custom(func(a, b): return int(indeg[a]) < int(indeg[b]))
		order.append_array(rest)
	return order


func _net_drivers(nl: SWNetlist, ni: int) -> PackedInt32Array:
	# 直接读 SWNetlist 预建好的驱动表，不要自己遍历 4 个脚去猜哪脚是输出：
	# 猜错（把灯泡算成驱动、或漏掉源元件）会让入度永远不归零，
	# 整个拓扑排序退化成「原登记顺序」。net_driver_offs 的长度是 net 数 + 1。
	var out := PackedInt32Array()
	if ni < 0 or ni >= nl.net_count():
		return out
	for k in nl.driver_count(ni):
		var d: int = nl.driver_dev(ni, k)
		if d >= 0 and not out.has(d):
			out.append(d)
	return out


func _driver_count(nl: SWNetlist, ni: int) -> int:
	return _net_drivers(nl, ni).size()


func _net_loads(nl: SWNetlist, ni: int) -> PackedInt32Array:
	var out := PackedInt32Array()
	if ni < 0 or ni >= nl.net_count():
		return out
	for dev in nl.dev_count():
		for slot_idx in 4:
			var nid: int = nl.pin_net(dev, slot_idx)
			# nid < 0 是「这个脚没接线」，不能走 net_id_to_index 查询：
			# 查不到时 get() 返回兜底的 -1，会跟 ni = -1 撞上，把没接线的脚
			# 当成接在这根 net 上 —— 入度全虚高，拓扑排序退化成登记顺序。
			if nid < 0:
				continue
			if int(nl.net_id_to_index.get(nid, -1)) != ni:
				continue
			if not _pin_is_output(nl, dev, slot_idx) and not out.has(dev):
				out.append(dev)
	return out


# 元件的第 slot 个脚是不是输出。用构建时记录的 dev_out_mask / dev_in_mask，
# 不猜形状位：灯泡的 in/out 掩码都能是 0，形状靠不住（踩过：把灯泡当驱动）。
func _pin_is_output(nl: SWNetlist, dev: int, slot_idx: int) -> bool:
	if (nl.dev_out_mask[dev] & (1 << slot_idx)) != 0:
		return true
	if (nl.dev_in_mask[dev] & (1 << slot_idx)) != 0:
		return false
	# 掩码里都没有：只有源元件当驱动，其余当负载
	return nl.dev_kind[dev] == SWNetlist.DEV_SOURCE


func _flatten(nl: SWNetlist) -> void:
	# 1) 悬空元件（四个脚都没接线）：端口表里必须有它，否则玩家会以为导出漏了
	_emit_empty_ports(nl)
	if _check_abort():
		return
	# 2) 先定好「哪些中间量要单独起名字」，**必须在任何语句生成之前**：
	#    _expr_text 生成文本时靠 _node_name 判断该引用名字还是就地展开。
	#    顺序错的话，寄存器的 D 端会先被 _emit_node 起个名发一条 assign，
	#    紧接着 _expr_text 又把它内联展开 —— 结果留下一条没人引用的 wire
	#    （Verilator -Wall 报 UNUSEDSIGNAL，踩过）。
	_shared = _live_nodes(nl)
	for n in _shared.keys():
		_name_of(int(n))
	# 3) 寄存器块（D 与复位可能依赖组合逻辑，_ensure 会先把依赖发出去）
	_declare_regs(nl)
	# 3b) 有寄存器就必须有 clk 端口：_clock_text 在拼接敏感列表时已经
	#     把它们统一写成 clk 了，端口表里少了它代码就编译不过。
	#     放在这里（而不是 _assign_names 里）是因为这一步才知道寄存器个数。
	if _reg_count > 0 and not _port_in.has(CLK_PORT):
		_port_in.insert(0, CLK_PORT)
		_port_in.sort()
	# 4) 拓扑排序：先排电路，再按顺序生成代码
	var topo: Array = _topo_order(nl)
	# 5) 端口根节点也起名（端口必须有自己的名字，不能被内联掉）
	var roots: Array = []
	var root_names: Array = []
	for dev in topo:
		if _check_abort():
			return
		var dk: int = nl.dev_kind[int(dev)]
		# 源元件是边界叶子、寄存器单独在 always 块里处理、灯泡整个不参与生成
		if dk == SWNetlist.DEV_SOURCE or dk == SWNetlist.DEV_REG:
			continue
		if dk == SWNetlist.DEV_LED:
			continue
		if _is_port[int(dev)] != 1:
			continue
		var node: int = _port_node(nl, int(dev))
		if node < 0:
			continue
		roots.append(node)
		root_names.append(str(_names[int(dev)]))
	for node in roots:
		_name_of(_resolve_alias(int(node)))
	# 5) 寄存器接位：只读打包变量（叶子），放在最前面满足「先定义后使用」
	if not _reg_pins.is_empty():
		for pin in _reg_pins:
			_body.append(str(pin["text"]))
		_body.append("")
	# 6) 组合逻辑：**按拓扑顺序**发，先定义后使用由排序保证，不再靠深度倒推
	for i in roots.size():
		_emit_node(int(roots[i]), str(root_names[i]), "")
	# 7) 共享内部量里还没有语句的，补发一条（端口语句可能已经带出来了）
	for ni in nl.net_count():
		if _check_abort():
			return
		var node2: int = _net_node[ni]
		if node2 < 0:
			continue
		node2 = _resolve_alias(node2)
		if _emitted.has(node2) or _kinds[node2] == E_TERM:
			continue
		if not _shared.has(node2):
			continue
		_emit_node(node2, "", "")
	# 8) 类型未知的元件：写一行注释占位，避免「元件凭空消失」
	for dev in nl.dev_count():
		if nl.dev_kind[dev] == SWNetlist.DEV_UNKNOWN:
			_body.append("// %s 元件类型未知（电路里可能混进了非电路建筑），已跳过" % str(_names[dev]))


# 灯泡个数只用于摘要里说明「N 个灯泡没生成代码」
func _count_leds(nl: SWNetlist) -> int:
	var c: int = 0
	for dev in nl.dev_count():
		if nl.dev_kind[dev] == SWNetlist.DEV_LED:
			c += 1
	return c


# 算出「值得单独写成一条 assign」的节点：从端口/寄存器输入出发遍历，
# 记录每个节点被引用几次。被引用 ≥2 次的中间量才单独落地，
# 只用一次的直接内联到父表达式里（这是玩家要的「化简」，少一层 wire）。
func _live_nodes(nl: SWNetlist) -> Dictionary:
	var uses: Dictionary = {}
	var todo: Array = []
	# 根：所有会「露出」到模块外面的东西 —— 只有真正的输出端口。
	# 灯泡不算根（玩家定的语义：led 完全消失），所以只喂给灯泡的整条链
	# 都会被判定成死代码而不生成。
	for dev in nl.dev_count():
		var kind: int = nl.dev_kind[dev]
		if kind == SWNetlist.DEV_SOURCE or kind == SWNetlist.DEV_REG:
			continue
		if kind == SWNetlist.DEV_LED:
			continue
		if _is_port[dev] != 1:
			continue
		var node: int = _port_node(nl, dev)
		if node >= 0:
			todo.append(node)
	# 寄存器也是「读者」：它的 D / 复位输入必须写出来
	for dev in nl.reg_devs:
		for nid in [nl.dev_d_net[dev], nl.dev_reset_net[dev]]:
			var ni: int = int(nl.net_id_to_index.get(nid, -1))
			if ni >= 0 and _net_node[ni] >= 0:
				todo.append(_net_node[ni])
	# 第一次遍历：从根部向下数每个节点被引用几次
	var seen_root: Dictionary = {}
	while not todo.is_empty():
		var n: int = _resolve_alias(int(todo.pop_back()))
		uses[n] = int(uses.get(n, 0)) + 1
		if seen_root.has(n):
			continue      # 已经展开过它的子节点，不用重复数
		seen_root[n] = true
		if _kinds[n] == E_TERM:
			continue
		for kid in _kids[n]:
			todo.append(int(kid))
	var shared: Dictionary = {}
	for n in uses.keys():
		# 被引用两次以上、且不是叶子 —— 这种共享中间量才值得起名字
		if int(uses[n]) >= 2 and _kinds[int(n)] != E_TERM:
			shared[int(n)] = true
	return shared


# 节点 n 的所有「已经被起了名字」的后代（不含自己），按依赖深度从深到浅。
# 匿名中间节点会被内联，所以要穿过去往下找。
func _named_descendants(n: int) -> Array:
	var out: Array = []
	var seen: Dictionary = {}
	var stack: Array = [n]
	while not stack.is_empty():
		var cur: int = _resolve_alias(int(stack.pop_back()))
		if seen.has(cur):
			continue
		seen[cur] = true
		if _kinds[cur] == E_TERM:
			continue
		for kid in _kids[cur]:
			var k: int = _resolve_alias(int(kid))
			if k == n or seen.has(k):
				continue
			if _node_name.has(k) and _kinds[k] != E_TERM:
				out.append(k)
			stack.append(k)
	out.sort_custom(func(a, b): return _depth_of(int(a)) > _depth_of(int(b)))
	return out


# 反查：这个节点是哪个元件驱动的（拿来做行尾注释）
func _dev_of_node(nl: SWNetlist, node: int) -> int:
	node = _resolve_alias(node)
	for dev in _node_dev.keys():
		if int(_node_dev[dev]) == node:
			return int(dev)
	return -1


# 节点在表达式树里的深度（叶子 0）：用来决定先发谁，让「先定义后使用」读起来顺
func _depth_of(n: int) -> int:
	n = _resolve_alias(n)
	if _kinds[n] == E_TERM:
		return 0
	var best: int = 0
	for kid in _kids[n]:
		best = maxi(best, _depth_of(int(kid)) + 1)
	return best


# 端口元件对应的节点
#
# 输出接口元件接到一根线上时，它「看见」的是那根线上的电平，而这根线可能
# 没有别人驱动（空驱动 = 0），它自己才挂了根空 net 当出口。所以顺序是：
#   ① 它读的、且已有表达式的 net —— 真正的值都在这里
#   ② 它自己驱动的那根 net —— 没有前者的退路（例如它是唯一驱动者）
#   ③ _dev_node 兜底（只有输入的元件，例如灯泡）
# 踩过：只认 ② 会让输出接口导出成 `output wire out1` 却一条语句都没有。
func _port_node(nl: SWNetlist, dev: int) -> int:
	# **先看输出脚**：输出接口（以及被标成 ROLE_OUTPUT 的与门 / 非门）的语义是
	# 「把它算出来的值送到模块外」，所以取的是**它驱动的 net**。
	# 反过来先扫 in_mask 会把与门端口读成它自己的输入（out1 变成了 btn_a 的直通），
	# 整条组合链就悄悄没了。
	for d in 4:
		if (nl.dev_out_mask[dev] & (1 << d)) == 0:
			continue
		var nid: int = nl.pin_net(dev, d)
		if nid < 0:
			continue
		var ni: int = int(nl.net_id_to_index.get(nid, -1))
		if ni >= 0 and _build_net(nl, ni) >= 0:
			return _build_net(nl, ni)
	# 没驱动任何 net 的输出接口（它的线在网表里没人驱动 = 常量 0）：退回它读的 net
	for d in 4:
		if (nl.dev_in_mask[dev] & (1 << d)) == 0:
			continue
		var nid_in: int = nl.pin_net(dev, d)
		if nid_in < 0:
			continue
		var ni_in: int = int(nl.net_id_to_index.get(nid_in, -1))
		if ni_in >= 0 and _build_net(nl, ni_in) >= 0:
			return _build_net(nl, ni_in)
	# 灯泡这类「只有输入」的端口：它不驱动任何 net，节点在 _build 里单独建好了
	return int(_dev_node.get(dev, -1))


func _port_comment(nl: SWNetlist, dev: int) -> String:
	var label: String = nl.label_name(dev)
	var tail: String = ""
	if not label.is_empty() and _sanitize(label) != label:
		tail = "（接口名：%s）" % label
	match nl.dev_kind[dev]:
		SWNetlist.DEV_LED: return "灯泡：任一输入为高就亮" + tail
		SWNetlist.DEV_NOT: return "非门" + tail
		SWNetlist.DEV_AND: return "与门" + tail
	return "输出" + tail


# 把节点 n 写成一条 assign（名字取 nm，空则自动分配）。
# 先递归把子节点的语句发出去，保证「先定义、后使用」。
func _emit_node(n: int, nm: String, comment: String) -> void:
	if n < 0:
		return
	# 别名节点：自己不是独立表达式，落到它等价的节点上（同构表达式只写一条 assign）
	if _alias.has(n):
		n = _resolve_alias(n)
	if _emitted.has(n):
		# 已经发过：端口要的是同一个东西，补一条直通 assign 让它有名字
		if not nm.is_empty() and str(_node_name.get(n, "")) != nm:
			var t1: String = ("  // " + comment) if not comment.is_empty() else ""
			var rhs: String = _expr_text(n) if _kinds[n] == E_TERM else _name_of(n)
			_put_body("assign %s = %s;%s" % [_pad(nm), rhs, t1], n)
			_node_name[n] = nm
			_written += 1
		return
	if _stack.has(n):
		return      # 成环：标题栏会报，这里不递归下去
	_stack[n] = true
	# 先把「有名字的」后代全部发出去（不只是直接子节点）：
	# 中间可能隔着若干个被内联的匿名节点，而它们里面的命名节点也必须
	# 排在自己前面，否则文本里就是「先用后定义」（踩过：led0 引用了
	# 排在它下面的 n14）。_inline 会把匿名节点就地展开，所以这里要一路找下去。
	if _kinds[n] != E_TERM:
		for k in _named_descendants(n):
			if not _emitted.has(k):
				_emit_node(k, "", "")
	_stack.erase(n)
	_emitted[n] = true
	if _kinds[n] == E_TERM:
		if not nm.is_empty():
			_node_name[n] = nm
		return
	var target: String = nm
	if target.is_empty():
		target = _name_of(n)
		if comment.is_empty():
			comment = str(_comments.get(n, ""))
	_node_name[n] = target
	var tail: String = ("  // " + comment) if not comment.is_empty() else ""
	_put_body("assign %s = %s;%s" % [_pad(target), _expr_text(n), tail], n)
	_written += 1


# 往正文里追加一行，并记下它由哪个元件产生。
# 元件从节点反查（_node_src 在建图时填好），别名要先解析到底。
func _put_body(line: String, node: int = -1) -> void:
	var idx: int = _body.size()
	_body.append(line)
	if node < 0:
		return
	var dev: int = int(_node_src.get(_resolve_alias(node), -1))
	if dev >= 0:
		_body_dev[idx] = dev


# 节点的名字：内部量第一次被引用时分配一个 wire 名
func _name_of(n: int) -> String:
	if _node_name.has(n):
		return str(_node_name[n])
	var kind: int = _kinds[n]
	var nm: String
	if kind == E_TERM:
		nm = _terms[n]
	else:
		nm = _new_wire(WIRE_PREFIX + str(_internal_seq))
		_internal_seq += 1
	_node_name[n] = nm
	return nm


func _new_wire(base: String) -> String:
	# 只起名字。声明由 _compose 统一补：这里登记一下，组装时按
	# 「不是端口、也不是寄存器」过滤后写一组 wire 声明（Verilator 要求显式）。
	var nm: String = _unique(base)
	_implicit.append(nm)
	return nm


# 节点的文本：叶子就是名字；AND/OR 作为操作数时加括号（NOT 自带括号）。
# 运算符优先级：~ > & > |，所以 AND 套 OR 时 OR 要括号，OR 套 AND 不必。
#
# 已经单独发过语句的子表达式（有 wire 名）直接引用名字，不再就地展开：
# 否则一个中间量被两处用到，就会在两条 assign 里各抄一份，越读越乱，
# 而且「先定义后使用」的阅读顺序也没了。
func _expr_text(n: int) -> String:
	if _alias.has(n):
		n = _resolve_alias(n)
	var kind: int = _kinds[n]
	if kind == E_TERM:
		return _terms[n]
	var parts := PackedStringArray()
	for kid in _kids[n]:
		var k: int = int(kid)
		var s: String = _operand_text(k, kind)
		if kind == E_AND and _kinds[k] == E_OR and not _has_wire(k):
			s = "(" + s + ")"
		parts.append(s)
	if kind == E_NOT:
		return "~(" + (parts[0] if not parts.is_empty() else "1'b0") + ")"
	return (" & " if kind == E_AND else " | ").join(parts)


# 操作数文本：有 wire 名就用名字（已经是一个独立信号），否则就地展开
func _operand_text(k: int, _parent_kind: int) -> String:
	if _has_wire(k):
		return _name_of(k)
	return _expr_text(k)


# 这个节点是否已经作为独立信号存在（有自己的 wire 名 / 是叶子）
func _has_wire(k: int) -> bool:
	if _kinds[k] == E_TERM:
		return true
	return _node_name.has(k)


# ==========================================================================
# 悬空端口 / 寄存器
# ==========================================================================
# 四个脚都没接电线的元件不产生任何语句，但端口表里必须有它。
func _emit_empty_ports(nl: SWNetlist) -> void:
	for dev in nl.dev_count():
		var wired: bool = false
		for d in 4:
			if nl.pin_net(dev, d) >= 0:
				wired = true
				break
		if wired:
			continue
		var nm: String = str(_names[dev])
		if nl.dev_kind[dev] == SWNetlist.DEV_LED:
			# 灯泡不生成代码：它只是「看一眼这根线」的观察点。
			# 没接线就什么也不写，不再发 `assign led = 1'b0;`。
			continue
		_body.append("// %s 没接任何电线，按 0 处理" % nm)


func _declare_regs(nl: SWNetlist) -> void:
	# 按「时钟 / 复位」分组：同一组寄存器共用一条敏感列表，写进同一个 always 块。
	# 之前每个寄存器各发一个 always @(posedge clk) begin … end，几个寄存器就是
	# 几块几乎一样的代码，读起来非常吵（用户贴图要求合并）。
	# 分组键必须带上敏感列表的全部内容：时钟或复位不同的寄存器不能塞进同一个块，
	# 否则复位/采样时机就错了。
	var groups: Array = []          # [{sens, has_rst, rst, regs: [{nm, d}]}]
	var index: Dictionary = {}      # 分组键 → groups 下标
	var order: Array = []           # 寄存器按出现顺序，打包成整数时用它定偏移
	for dev in nl.reg_devs:
		_reg_count += 1
		var nm: String = str(_names[dev])
		# 自环自检：D 端直接读自己的 Q 那根线，导出后 always 里就是
		# `regs0[i] <= reg<N>;` 而 `assign reg<N> = regs0[i];`，
		# 两者互相定义，综合/仿真都会炸。写出来仍然照原样，但必须提示玩家。
		if nl.dev_d_net[dev] >= 0 and nl.dev_d_net[dev] == _reg_q_net(nl, dev):
			_notes.append("寄存器 %s 的 D 端直接读自己的 Q（自环），导出后这条寄存器不会变化" % nm)
		var d_node: int = _net_node_of(nl, nl.dev_d_net[dev])
		var r_node: int = _net_node_of(nl, nl.dev_reset_net[dev])
		# D / 复位只取表达式文本，**不在这里 _emit_node**：
		# 该单独成 wires 的中间量已经由 _flatten 第 2 步统一起名了，
		# 这里再 _emit_node 一次会给临时节点分配多余的名字（留下没人引用的 wire）。
		var d: String = _expr_text(d_node) if d_node >= 0 else "1'b0"
		var c: String = _clock_text(nl, nl.dev_clk_net[dev])
		var has_rst: bool = nl.dev_reset_net[dev] >= 0 and r_node >= 0
		var r: String = _expr_text(r_node) if has_rst else ""
		var sens: String = "posedge " + c
		if has_rst:
			sens += " or negedge " + r
		if not index.has(sens):
			index[sens] = groups.size()
			groups.append({"sens": sens, "has_rst": has_rst, "rst": r, "regs": []})
		(groups[int(index[sens])]["regs"] as Array).append({"nm": nm, "d": d, "dev": dev})
		order.append(nm)

	# ---- 紧凑打包：每 16 个 1bit 寄存器挤进一个整数，读写都靠偏移 ----
	# 玩家要的是「一个电路只占几个寄存器」而不是几百个 1bit 变量。
	# 偏移只取决于寄存器在电路里出现的顺序，与时钟分组无关（读的时候要跨组取）。
	# 打包后变量类型变了（1bit → 16bit），而模块端口是 wire，所以每个寄存器
	# 都要补一条 assign 把对应那一位「接线」到原来的名字上，
	# 下游电路（以及输出端口）完全不用改。
	var slot: Dictionary = {}       # 寄存器名 → 位序号
	for i in order.size():
		slot[str(order[i])] = i
	_reg_slot = slot
	# 打包变量的名字和寄存器名、端口名共用去重表，不能直接拼 "reg0"：
	# 寄存器自己就叫 reg0（_prefix_of 给 DEV_REG 的前缀），撞上就成了
	# `assign reg0 = reg0[0];` 这种自引用。所以单独走 _unique 拿名。
	for w in (order.size() + REG_BITS - 1) / REG_BITS:
		_reg_words.append(_unique(REG_PACK_PREFIX + str(w)))
	# **先按序号算组号再填表**：不能反过来源 _reg_word() 查表——
	# 那时表还是空的，兜底会返回第 0 组，于是所有寄存器都指向 regs0
	# （踩过：reg16 读成了 regs0[0]）。
	for i in order.size():
		_reg_slot_name[str(order[i])] = str(_reg_words[i / REG_BITS])
	# 声明的偏移：紧凑排布，只有最高位那组可能不满。
	# **必须带位宽**：Verilator 按 `reg regs0;` 当 1bit 向量，
	# 后面写 regs0[3] 直接越界（4 个以上寄存器就编不过）。
	# 位宽写在名字**前面**（`reg [3:0] regs0;`），写在后面就成了数组声明。
	for w in _reg_words.size():
		var lo: int = w * REG_BITS
		var hi: int = mini(order.size() - 1, lo + REG_BITS - 1)
		var span: int = hi - lo
		# 只有一个寄存器时 span = 0，但代码里照样写 regs0[0] —— 位选要求这个
		# 变量有位宽，所以一律声明成 `[span:0]`，不能因为 span 是 0 就省掉。
		var wide: String = "[%d:0] " % span
		_wire.append("reg  %s%s;  // 紧凑寄存器[%d:%d]" % [wide, str(_reg_words[w]), lo, hi])
	# 接位：把打包变量里的那一位转发到同名输出端口上，外部就能看到寄存器当前值。
	# 寄存器对外**只读**：值存在电路内部的打包整数里，不开放外部写入
	# （玩家确认过：能存在内部就不用管它）。
	# **不能在这里直接写进 _body**：组合逻辑要到 _flatten 第 4 步才按依赖顺序发，
	# 先插进去的话，读这些寄存器的非门会排在接位之前——读起来是「先用后定义」
	# （用户贴图指出的就是这个）。所以只登记，由 _flatten 统一排序后发出。
	for i in order.size():
		var nm3: String = str(order[i])
		var nm_pad: String = _pad(nm3)
		# 这个名字只会出现在这条 assign 的左边，不走 _new_wire，
		# 不登记的话 Verilator 会报 IMPLICIT（隐式建 net）。
		if not _implicit.has(nm3):
			_implicit.append(nm3)
		_reg_pins.append({
			"nm": nm3,
			"text": "assign %s = %s;  // 寄存器当前值" % [nm_pad, _reg_slice(nm3)],
			"dev": int(_name_dev.get(nm3, -1)),
		})

	for g in groups:
		var items: Array = g["regs"]
		# always 块头没有归属（它是整组的容器），块里每条寄存器赋值才挂到那个寄存器上
		_body.append("always @(%s) begin" % str(g["sens"]))
		if bool(g["has_rst"]):
			# 复位在前、正常赋值在后：同一个块里的寄存器共用一次 if/else
			_body.append("    if (!%s) begin  // 引擎复位是高电平，这里取反成低有效" % str(g["rst"]))
			for it in items:
				_put_body("        %s;" % _reg_assign(str(it["nm"]), "1'b0", it), -1)
				_body_dev[_body.size() - 1] = int(it["dev"])
			_body.append("    end else begin")
			for it in items:
				_put_body("        %s;" % _reg_write_stmt(str(it["nm"]), str(it["d"])))
				_body_dev[_body.size() - 1] = int(it["dev"])
			_body.append("    end")
		else:
			for it in items:
				_put_body("    %s;" % _reg_write_stmt(str(it["nm"]), str(it["d"])))
				_body_dev[_body.size() - 1] = int(it["dev"])
		_body.append("end")
		_body.append("")


# 一个寄存器的采样语句：寄存器是纯内部变量，所以这里就是单纯的 D 采样
func _reg_write_stmt(nm: String, d: String) -> String:
	return _reg_assign(nm, d, {})


# 寄存器 nm 那一组的打包变量名（名字在 _declare_regs 里经 _unique 分配）
func _reg_word(nm: String) -> String:
	if _reg_slot_name.has(nm):
		return str(_reg_slot_name[nm])
	if _reg_words.is_empty():
		return REG_PACK_PREFIX + "0"
	return str(_reg_words[0])


func _reg_bit(nm: String) -> int:
	return int(_reg_slot.get(nm, 0)) % REG_BITS


# 读一个寄存器：直接对打包变量做常量偏移的位选。
# 偏移必须是**组内**偏移（全局序号 % 16），不是全局序号：
# 直接用全局序号会让第 17 个寄存器去读 regs0[16]（越界），
# 而它其实在 regs1[0] 上——踩过，表现是所有寄存器都指向第一个整数。
# Verilog 也不允许 `word[i]` 这种变量位选、不允许对拼接结果再取位，
# 所以偏移只能写成字面量。
func _reg_slice(nm: String) -> String:
	return "%s[%d]" % [_reg_word(nm), _reg_bit(nm)]


# 复位/时钟这根线上的名字：敏感列表里不能写 `regs0[1]`（向量位选不能进
# always 敏感列表），所以统一引用接位 assign 出来的那条 1bit 名字——
# 它和打包变量的那一位是同一个信号，取沿的效果完全一样。
func _reg_edge_name(nm: String) -> String:
	return nm


# 整个 always 块写回一位：非阻塞赋值里只能字面写位选 v[w]，不能用 `&` 位运算——
# v[3:0] & {16{..}} 只改低 4 位、其余位不变，那是「恰好」而不是「正确」，
# 换个偏移就错位了。
func _reg_assign(nm: String, value: String, _it: Dictionary) -> String:
	return "%s[%d] <= %s" % [_reg_word(nm), _reg_bit(nm), value]


# 时钟脚：时钟元件统一并成 clk 端口；否则取驱动它的那根 net 的文本。
func _clock_text(nl: SWNetlist, net_id: int) -> String:
	if _clock_port:
		return CLK_PORT
	var n: int = _net_node_of(nl, net_id)
	if n < 0:
		return CLK_PORT
	_emit_node(n, "", "")
	return _expr_text(n)


# netId → 节点（找不到 / 悬空返回 -1）
func _net_node_of(nl: SWNetlist, net_id: int) -> int:
	if net_id < 0:
		return -1
	var ni: int = int(nl.net_id_to_index.get(net_id, -1))
	if ni < 0:
		return -1
	var n: int = _net_node[ni]
	return n if n >= 0 else -1


# ==========================================================================
# 组装文本
# ==========================================================================
# 正文里是否用到了这个名字。按「标识符边界」判断：
# 名字后面必须紧跟非 [a-z0-9_] 的字符，否则 n1 会命中 n10。
# 直接扫正文原文比切 token 可靠：`assign out1 = btn_b & btn_a;` 里
# btn_a 后面是 `;`，btn_b 后面是空格，两种都要能认出来。
func _is_identifier_used(nm: String, body_text: String) -> bool:
	if nm.is_empty():
		return false
	var at: int = body_text.find(nm)
	while at >= 0:
		var after: int = at + nm.length()
		if after >= body_text.length() or not _is_ident_char(body_text[after]):
			# 前面也不能是标识符字符，否则 xbtn_a 会被误认成 btn_a
			if at == 0 or not _is_ident_char(body_text[at - 1]):
				return true
		at = body_text.find(nm, at + 1)
	return false


func _is_ident_char(c: String) -> bool:
	return (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") \
		or (c >= "0" and c <= "9") or c == "_"


func _compose(nl: SWNetlist) -> String:
	var out := PackedStringArray()
	out.append("// ============================================================")
	out.append("// 由「无限地图」电路实时生成（只读导出，改代码不会回写电路）")
	out.append("// %d 个元件 / %d 根 net：源 %d、组合门 %d、寄存器 %d、灯泡 %d" % [
			nl.dev_count(), nl.net_count(), _src_count, _gate_count, _reg_count, _count_leds(nl)])
	out.append("// clk = 引擎的一拍（上升沿采样寄存器）；寄存器复位是高电平异步清零，代码里写成低有效 rst_n")
	out.append("// ============================================================")
	if _clock_count > 0:
		out.append("// 电路里有 %d 个时钟元件：统一由模块端口 clk 驱动" % _clock_count)
	if _folded() > 0:
		out.append("// 已化简 %d 步：双非门抵消、恒等项去掉、重复项合并后的结果直接写在这里" % _folded())
	var ports := PackedStringArray()
	# 输入端口全部保留：接口是玩家在电路里定义好的对外契约，
	# 哪怕当前逻辑没读它，也不能从这个模块的接口上消失
	# （外部按名字绑线，少一个口就等于接口变了）。
	# 这种「声明了没用」的端口 Verilator -Wall 会报 UNUSEDSIGNAL —— 那是
	# 玩家电路本身没用到，不是导出器的问题，用 -Wno-UNUSEDSIGNAL 关掉即可。
	# 按名字去重：同一个信号不能既声明成 input 又声明成 output（Verilog 会报重复声明）
	for nm in _port_in:
		if not ports.has(nm):
			ports.append(nm)
	for nm in _port_out:
		if not ports.has(nm):
			ports.append(nm)
	# Verilator 不接受端口列表全空：纯寄存器/纯灯泡的电路自然一个端口都没有，
	# 这时补一条 name-only 的 ANSI 声明，既有名字又有分号，任何工具都不会挑刺。
	var pad_port: bool = ports.is_empty()
	if pad_port:
		ports.append("unused")
	var pw: int = 3
	for nm in ports:
		pw = maxi(pw, str(nm).length())
	out.append("module %s(" % _module)
	for i in ports.size():
		var nm2: String = ports[i]
		var dir: String = "output wire " if _port_out.has(nm2) else "input wire  "
		var sep: String = "," if i < ports.size() - 1 else " "
		var pad: String = " ".repeat(maxi(1, pw - nm2.length()))
		out.append("    %s%s%s%s" % [dir, nm2, pad, sep])
	out.append(");")
	out.append("")
	# 没有任何语句驱动的输出端口要补一条恒 0：
	# 玩家的电路可能是「输出接口接了根线，但线的另一头没接东西」，
	# 那种端口在网表里没有驱动者，Verilator -Wall 会报 UNDRIVEN。
	#
	# 但**别处读过它的输出端口不能补**：那会把这个端口变成「一个信号被
	# 别处读着、又被 assign 成常量」，语义上等于悄悄改成了恒 0，
	# 把玩家电路里「这个接口根本没接驱动」的真问题藏起来。
	# 那种情况留给 Verilator 报 UNDRIVEN，让问题显式暴露。
	var driven_out: Dictionary = {}
	for ln in _body:
		if _check_abort():
			return ""
		var s: String = str(ln)
		if s.begins_with("assign "):
			var eq: int = s.find("=")
			if eq > 7:
				driven_out[s.substr(7, eq - 7).strip_edges()] = true
	# 正文里以「标识符」形式出现过的名字（右值、always 块里都算）视为「被读过」
	var read_names: Dictionary = {}
	for ln in _body:
		if _check_abort():
			return ""
		var s2: String = str(ln)
		var i: int = 0
		var ln_len: int = s2.length()
		while i < ln_len:
			var ch: int = s2.unicode_at(i)
			var is_head: bool = (ch >= 97 and ch <= 122) or (ch >= 65 and ch <= 90) or ch == 95
			if not is_head:
				i += 1
				continue
			var j: int = i + 1
			while j < ln_len:
				var c2: int = s2.unicode_at(j)
				var is_body: bool = is_head or (c2 >= 48 and c2 <= 57)
				if not is_body:
					break
				j += 1
			var word: String = s2.substr(i, j - i)
			var kw: bool = word == "assign" or word == "wire" or word == "reg" or word == "always" or word == "begin" or word == "end" or word == "posedge" or word == "negedge" or word == "if" or word == "else" or word == "module" or word == "endmodule"
			if not kw:
				read_names[word] = true
			i = j
	for nm in _port_out:
		if driven_out.has(nm):
			continue
		if read_names.has(str(nm)):
			continue
		_undriven_outs.append(str(nm))
	# 内部 wire 显式声明。Verilog 允许隐式 net，但 Verilator 在
	# `default_nettype none` / -Wall 下会把隐式 net 当错误，所以这里主动声明。
	# 只声明不冲突的内部名：端口名已经在端口表里，regsN 是 reg 不能重复声明。
	var declared: Dictionary = {}
	for nm3 in _port_in:
		declared[nm3] = true
	for nm3 in _port_out:
		declared[nm3] = true
	for nm3 in _reg_words:
		declared[nm3] = true
	var extra := PackedStringArray()
	# 只声明**真的被写到左边**的内部名。
	# _implicit 是「起过名字」的登记表，但一个节点起了名字之后仍可能因为
	# 化简/内联而没生成语句 —— 那种名字声明出来就是一个没人用的 wire，
	# Verilator -Wall 会报 UNUSED。所以这里按 _body 里实际出现的 assign 目标过滤。
	var used_lhs: Dictionary = {}
	for ln in _body:
		var s: String = str(ln)
		if not s.begins_with("assign "):
			continue
		var eq: int = s.find("=")
		if eq <= 7:
			continue
		used_lhs[s.substr(7, eq - 7).strip_edges()] = true
	for nm3 in _implicit:
		if declared.has(nm3) or not used_lhs.has(nm3):
			continue
		declared[nm3] = true
		extra.append(nm3)
	extra.sort()
	# 注意：_wire 里只剩 reg 声明（紧凑寄存器）。
	# 声明段只在这些「真正需要声明」的东西存在时才插入，免得输出里留一排空行。
	if not _wire.is_empty():
		for w in _wire:
			out.append(w)
		if not extra.is_empty():
			out.append("")
	if not extra.is_empty():
		if _wire.is_empty():
			out.append("")
		out.append("// 内部信号")
		for nm3 in extra:
			out.append("wire %s;" % _pad(nm3))
		out.append("")
	# 正文起点：到这一步 out 里已经有标题 + 端口表 + 声明段，
	# _body 的下标要整体加上这个偏移才是最终文本的行号
	var body_origin: int = out.size()
	for s in _body:
		out.append(s)
	# 没有驱动的输出端口：补一条恒 0 语句（见上面 driven_out 的说明）
	if not _undriven_outs.is_empty():
		if not out.is_empty() and not str(out[out.size() - 1]).is_empty():
			out.append("")
		for nm in _undriven_outs:
			out.append("assign %s = 1'b0;  // 这个输出接口在电路里没有接任何驱动，恒 0" % _pad(nm))
		out.append("")
	# 折算「最终行号 → 元件」：面板拿它做悬停定位
	_line_map = {}
	for idx in _body_dev.keys():
		_line_map[body_origin + int(idx)] = int(_body_dev[idx])
	out.append("")
	out.append("endmodule")
	out.append("")
	out.append("// " + _status_line(nl))
	# 末尾补换行：POSIX 3.206 要求文本文件以换行结尾，
	# Verilator -Wall 的 EOFNEWLINE 会为此报警告。
	return "\n".join(out) + "\n"


# 化简掉了多少步：网表里原本有这么多组合门 / 线与 net，最后只写出这么几条 assign
func _folded() -> int:
	var raw: int = _gate_count
	var emitted_ops: int = 0
	for n in _emitted.keys():
		if _kinds[int(n)] != E_TERM:
			emitted_ops += 1
	return maxi(0, raw - emitted_ops)


# 标题栏那一行：优先报问题，没问题就报规模
func _status_line(nl: SWNetlist) -> String:
	var problems := PackedStringArray()
	for s in _notes:
		if not s.is_empty():
			problems.append(s)
	var loops: int = _loop_nets_of(nl)
	if loops > 0:
		problems.append("检测到 %d 根 net 在组合环里（仿真里会迭代到稳态，综合工具会报环）" % loops)
	if _renamed > 0:
		problems.append("%d 个接口名与别的元件重名，已改用序号名" % _renamed)
	if _clock_count > 1:
		problems.append("%d 个时钟元件并成了同一个 clk 端口（各时钟频率不同时代码只能取其一）" % _clock_count)
	if not problems.is_empty():
		return "需注意: " + "；".join(problems)
	var packed: String = ""
	if _reg_slot.size() > 0:
		# 寄存器不再是 N 个 1bit 变量，而是 ceil(N/16) 个 16bit 整数，
		# 摘要里要写清楚，否则玩家会以为导出漏了寄存器
		packed = " / %d 个寄存器压成 %d 个整数" % [_reg_slot.size(), _reg_words.size()]
	return "ok: %d 元件 / %d 端口 / %d 语句%s" % [
			nl.dev_count(), _port_in.size() + _port_out.size(), _written, packed]


# ==========================================================================
# 组合环检测：dev 读的 net → 驱动它的组合 dev → 它的输出 net …
# 与求值内核同一口径（寄存器是时序屏障，不往回走）：
# 能回到出发点的 net 就在环上。
# ==========================================================================
func _loop_nets_of(nl: SWNetlist) -> int:
	var on_loop: int = 0
	for start in nl.net_count():
		if _net_reaches(nl, start):
			on_loop += 1
	return on_loop


# 从 start 出发，顺着「net → 读它的组合门 → 它的输出 net」走，看能不能回到 start
func _net_reaches(nl: SWNetlist, start: int) -> bool:
	var start_id: int = int(nl.net_ids[start]) if start < nl.net_ids.size() else -1
	if start_id < 0:
		return false
	var seen: Dictionary = {start: true}
	var stack := PackedInt32Array([start])
	var guard: int = 0
	var dev_n: int = nl.dev_count()
	while not stack.is_empty():
		guard += 1
		if guard > 200000:
			return false
		var ni: int = stack[stack.size() - 1]
		stack.remove_at(stack.size() - 1)
		var nid: int = int(nl.net_ids[ni])
		for dev in dev_n:
			if nl.dev_kind[dev] == SWNetlist.DEV_REG:
				continue
			# 这个门读不作 ni？
			var reads: bool = false
			for d in 4:
				if (nl.dev_in_mask[dev] & (1 << d)) == 0:
					continue
				if nl.pin_net(dev, d) == nid:
					reads = true
					break
			if not reads:
				continue
			for d in 4:
				if (nl.dev_out_mask[dev] & (1 << d)) == 0:
					continue
				var out_id: int = nl.pin_net(dev, d)
				if out_id < 0:
					continue
				if out_id == start_id:
					return true
				var out_ni: int = int(nl.net_id_to_index.get(out_id, -1))
				if out_ni < 0 or seen.has(out_ni):
					continue
				seen[out_ni] = true
				stack.append(out_ni)
	return false


# ==========================================================================
# 小工具
# ==========================================================================
# 标识符消毒：Verilog 只认 [a-z_][a-z0-9_]*，中文/空格/标点一律剔掉
func _sanitize(raw: String) -> String:
	var s: String = raw.strip_edges().to_lower()
	var out := PackedStringArray()
	for i in s.length():
		var c: String = s[i]
		var ok: bool = (c >= "a" and c <= "z") or (c >= "0" and c <= "9") or c == "_"
		if ok:
			out.append(c)
		elif not out.is_empty():
			out.append("_")
	var nm: String = "".join(out)
	while nm.ends_with("_"):
		nm = nm.substr(0, nm.length() - 1)
	while nm.contains("__"):
		nm = nm.replace("__", "_")
	if nm.is_empty():
		return ""
	if nm[0] >= "0" and nm[0] <= "9":
		nm = "x" + nm
	return nm


# 左侧对齐：名字补齐到固定宽度，让等号成列
func _pad(nm: String, width := 14) -> String:
	if nm.length() >= width:
		return nm + " "
	return nm + " ".repeat(width - nm.length())