extends GutTest
# 电路 → Verilog 导出器验收。
#   ① 手工搭的网表：核对导出文本里的语义（与门空输入恒 1、灯泡 OR、寄存器高电平清零…）
#   ② 真实存档：导出整份文本并做结构与语义自检
#
# 注意：断言失败信息会用 mini_message 里的**短消息**，不要把生成的多行 Verilog 直接喂给
# assert_*（GutTest 会把整段文本刷进报告，反而看不到真正原因）。
#
# 跑法：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit \
#         -gprefix=test_verilog_emitter -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const EMITTER_SCRIPT := preload("res://circuit/export/sw_verilog_emitter.gd")
const EXPORT_SCRIPT := preload("res://circuit/net/sw_netlist_export.gd")
const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const NOT_DEF: SWBuildDefine = preload("res://res/非门.tres")
const SAVES := ["ledbug2", "加法器3", "测试寄存器"]

var harness = null


func before_each() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)


func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null


# ==========================================================================
# ① 手工网表：文本语义
# ==========================================================================
# 模块名要能直接当 Verilator 的文件名 / C++ 类名用：
# 中文、空格、连字符、数字开头、Verilog 关键字都必须被洗干净。
func test_module_name_is_sanitized_for_verilator() -> void:
	assert_eq(EMITTER_SCRIPT.sanitize_module_name("robot 主控"), "robot", "中文与空格应被剥掉")
	assert_eq(EMITTER_SCRIPT.sanitize_module_name("my-bot.v2"), "my_bot_v2", "连字符/点应换成下划线")
	assert_eq(EMITTER_SCRIPT.sanitize_module_name("7seg"), "m_7seg", "数字开头要补前缀")
	assert_eq(EMITTER_SCRIPT.sanitize_module_name("module"), "module_m", "关键字要加后缀")
	assert_eq(EMITTER_SCRIPT.sanitize_module_name("   "), "circuit", "空名退回默认")

	var code: String = EMITTER_SCRIPT.new().emit_netlist(_build_not_led_netlist(), "My Bot")
	assert_true(code.contains("module my_bot("), "模块名应被清洗后写进文本")


# 接口元件的端口名必须用电路里定义好的名字（input_north_0 / output_south_0），
# 而且输入、输出两边都要进端口列表；纯组合电路不该凭空多出 clk。
func test_io_ports_keep_their_defined_names() -> void:
	var a := SWDefine.SWBuildCreator(Vector2i(0, 0), IN_DEF)
	a.set("io_name", "input_north_0")
	var c := SWDefine.SWBuildCreator(Vector2i(2, 0), OUT_DEF)
	c.set("io_name", "output_south_0")
	var code: String = EMITTER_SCRIPT.new().emit_netlist(
			EXPORT_SCRIPT.new().export_netlist([a, c]))
	_assert_has_line(code, "input wire  input_north_0", "输入接口应沿用定义名")
	_assert_has_line(code, "output wire output_south_0", "输出接口应沿用定义名")
	assert_false(code.contains("input wire  clk"), "纯组合电路不该凭空多出 clk 端口")
	assert_eq(_port_names(code).size(), 2, "端口列表里应当只有玩家画的那两个口")


# 交换角色：把同一对接口接成「输出接口 → 输入接口」，两边都必须仍然在列表里
func test_both_io_sides_are_listed_even_without_logic() -> void:
	var a := SWDefine.SWBuildCreator(Vector2i(0, 0), IN_DEF)
	a.set("io_name", "input_east_2")
	var b := SWDefine.SWBuildCreator(Vector2i(1, 0), NOT_DEF)
	var c := SWDefine.SWBuildCreator(Vector2i(2, 0), OUT_DEF)
	c.set("io_name", "output_west_1")
	var code: String = EMITTER_SCRIPT.new().emit_netlist(
			EXPORT_SCRIPT.new().export_netlist([a, b, c]))
	var ins := 0
	var outs := 0
	for nm in _port_names(code):
		if nm.begins_with("input_"):
			ins += 1
		elif nm.begins_with("output_"):
			outs += 1
	assert_eq(ins, 1, "输入接口应出现在端口列表里")
	assert_eq(outs, 1, "输出接口应出现在端口列表里")


# 只读接口（外部输出接口 / 灯泡这类一个 net 都不驱动的元件）读到别人驱动的线时，
# 它的端口必须拿到上游表达式，而不是退化成 `1'b0`。
#
# 踩过的坑：`_node_of_dev_out` 对这类元件落回 `_new_term(自身名字)`，于是
# 「接口自己驱动自己读的那根线」变成自引用，导出成
#   assign output_east_0 = 1'b0;  // 这个输出接口在电路里没有接任何驱动
# 而别处还在 `~(output_east_0)` 读它 —— 玩家看到的正是这种自相矛盾的组合。
func test_readonly_output_interface_forwards_its_upstream() -> void:
	var nl := SWNetlist.new()
	var btn := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(btn, SWNetlist.ROLE_INPUT, nl.add_label("switch_a"))
	var gate := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	# 只读接口：四个脚全是输入，一个 net 都不驱动
	var out0 := nl.add_device(SWNetlist.DEV_NOT, 0, 0b1111)
	nl.set_role(out0, SWNetlist.ROLE_OUTPUT, nl.add_label("output_east_0"))
	var out2 := nl.add_device(SWNetlist.DEV_NOT, 0, 0b1111)
	nl.set_role(out2, SWNetlist.ROLE_OUTPUT, nl.add_label("output_east_2"))
	var i_btn: int = nl.add_net(10)
	var i_mid: int = nl.add_net(20)
	nl.set_pin(btn, 0, 10)
	nl.add_driver(i_btn, btn)
	nl.set_pin(gate, 1, 10)     # 右入 ← switch_a
	nl.set_pin(gate, 0, 20)     # 上出 → net20
	nl.add_driver(i_mid, gate)
	nl.set_pin(out0, 3, 20)     # 接口读 net20
	nl.add_load(i_mid, out0)
	nl.set_pin(out2, 1, 20)
	nl.add_load(i_mid, out2)
	nl.finalize()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl, "probe_readonly")
	_assert_has_line(code, "assign output_east_0 ", "输出接口应拿到上游与门的表达式")
	assert_false(code.contains("1'b0;  // 这个输出接口"),
			"只读接口读到有驱动的线时不该退化成恒 0: " + code)
	assert_false(code.contains("组合环"), "只读接口不该被当成自引用（组合环）: " + _last(code))


# 开关(源) → 非门 → 灯泡
func test_not_gate_and_led_shapes() -> void:
	var nl: SWNetlist = _build_not_led_netlist()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	_assert_has_line(code, "input wire  btn_a", "input wire  btn_a")
	# 灯泡整个不参与代码生成（玩家定的语义）：它连的这条链上除了端口没有别的读者，
	# 于是整条链都是死代码，一条 assign 都不该剩。
	assert_eq(_count_prefix(code, "assign "), 0, "灯泡不生成代码，这条链应当整体消掉")
	# 端口只留下 btn_a：没有寄存器就既不该有 clk，也不该有 lamp
	assert_true(_last(code) == "// ok: 3 元件 / 1 端口 / 0 语句", "干净电路的摘要行不对: " + _last(code))
	assert_false(code.contains("input wire  clk"), "没有寄存器的电路不该有 clk 端口")
	assert_false(code.contains("lamp"), "灯泡不该出现在端口表里")
	for nm in _port_names(code):
		assert_true(_is_ident(nm), "端口名不合法: [" + nm + "]")


# 只有一个灯泡的电路：没有端口、没有语句，但 Verilator 不接受空的端口列表，
# 所以补一条 name-only 的 unused 端口（有名字、有分号，任何工具都不会挑刺）。
func test_module_without_ports_is_still_valid() -> void:
	var nl := SWNetlist.new()
	var led := nl.add_device(SWNetlist.DEV_LED, 0, 0b1111)
	nl.set_role(led, SWNetlist.ROLE_OUTPUT, nl.add_label("lamp"))
	nl.finalize()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	_assert_has_line(code, "module circuit(", "module circuit(")
	_assert_has_line(code, "input wire  unused", "空电路要补一个占位端口")
	_assert_has_line(code, ");", "端口列表要以 ); 收尾")
	_assert_has_line(code, "endmodule", "endmodule")
	assert_eq(_count_prefix(code, "assign "), 0, "唯一读者是灯泡，不该有语句")


# 与门一根输入都没接 = 恒 1（引擎只 AND 已接线的输入脚，空集合的 all() 为真）
func test_and_gate_without_input_is_constant_one() -> void:
	var nl := SWNetlist.new()
	# 与门只有上方向是输出，其余三个方向都是输入，但一根都没接线
	var g := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	var led := nl.add_device(SWNetlist.DEV_LED, 0, 0b1111)
	var i0: int = nl.add_net(20)
	nl.add_driver(i0, g)
	nl.add_load(i0, led)
	nl.set_pin(g, 0, 20)
	nl.set_pin(led, 2, 20)
	nl.finalize()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	# 空输入与门 = 恒 1；灯泡读一个恒 1 → 化简成恒亮。整条链折成一个常量，
	# 所以这里不该再出现「1'b1」以外的 assign，也不该有悬空未定义的引用。
	assert_true(_count_prefix(code, "assign") <= 1, "化简后不该有多余语句: " + _last(code))
	assert_true(not code.contains("~("), "空输入与门不该产出非门")


# 寄存器：always 块 + 低有效复位
# 四个引脚的世界方向（寄存器不旋转时 = 参考方向）：
#   上 CLK、左 D、右 Q、下 RESET
func test_register_emits_always_block() -> void:
	var nl := SWNetlist.new()
	var clk := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(clk, SWNetlist.ROLE_INPUT, nl.add_label("clk"))
	var d_in := nl.add_device(SWNetlist.DEV_SOURCE, 0b0010, 0)   # 左出，接到寄存器左侧
	nl.set_role(d_in, SWNetlist.ROLE_INPUT, nl.add_label("din"))
	var reg := nl.add_device(SWNetlist.DEV_REG, 0b0010, 0b1101)  # 右出；上左下入（不含右）
	# net id 与下标一致（升序 add），下标供 add_driver/add_load 用，id 供 set_pin 用
	var NET_CLK := 30   # ni 0
	var NET_D := 31     # ni 1
	var NET_Q := 32     # ni 2
	var NET_RST := 33   # ni 3
	nl.add_net(NET_CLK)
	nl.add_net(NET_D)
	nl.add_net(NET_Q)
	nl.add_net(NET_RST)
	nl.add_driver(0, clk)    # clk 源驱动时钟线
	nl.add_driver(1, d_in)   # din 源驱动 D 线
	nl.add_driver(3, reg)    # 寄存器自己驱动复位线（只为让这根线非悬空，测试够用）
	nl.add_driver(2, reg)    # 寄存器驱动 Q 线
	nl.set_pin(clk, 0, NET_CLK)
	nl.set_pin(d_in, 3, NET_D)
	nl.set_pin(reg, 0, NET_CLK)    # 上 = CLK
	nl.set_pin(reg, 3, NET_D)      # 左 = D
	nl.set_pin(reg, 1, NET_Q)      # 右 = Q
	nl.set_pin(reg, 2, NET_RST)    # 下 = RESET
	nl.set_reg_pins(reg, NET_CLK, NET_D, NET_RST)
	nl.finalize()
	var em := EMITTER_SCRIPT.new()
	var code: String = em.emit_netlist(nl)
	# 敏感表必须是「posedge clk」（不是 posedge 1'b0：那说明 net 归并晚于寄存器块）
	_assert_has_line(code, "always @(posedge clk", "always 块以 clk 上升沿为敏感")
	_assert_has_line(code, "or negedge", "有复位线时应出现 negedge 分支")
	# D 接的是 din 源（单驱动 net = 直通），化简后就是 din 本身
	_assert_has_line(code, "<= din;", "寄存器的 D 应接到 din")
	# 寄存器是纯内部变量：不进端口表，也没有任何外部读写口
	assert_false(code.contains("reg0_wr"), "寄存器不该有外部写入口")
	assert_false(code.contains("reg0_we"), "寄存器不该有写使能口")
	assert_false(code.contains("output wire reg0"), "寄存器不该作为输出端口")
	for nm in _port_names(code):
		assert_false(nm.begins_with("reg"), "端口表里不该出现寄存器: " + nm)


# 空电路也给一段可读文本
func test_empty_circuit() -> void:
	var code: String = EMITTER_SCRIPT.new().emit_builds([])
	_assert_has_line(code, "module circuit(", "module circuit(")
	assert_true(_last(code) == "// ok: 空电路", "空电路摘要: " + _last(code))


# 内部中间信号不再写 wire 声明（用户明确要求）。
# Verilog-2001 里模块内未声明的标识符会被隐式当成 1bit wire，
# 所以 n0 / n1 这类中间量直接 assign 就能跑通，声明纯属噪音。
func test_internal_wires_are_declared_for_verilator() -> void:
	# 目标形状：非门的输出被两个「不同」的父表达式各读一次，
	# 于是它必须落地成一个有名字的中间量（n0），而不是被就地内联两次。
	#   nt = ~btn_a；g1 = N_NOT & N_B；g2 = N_NOT & N_C
	# 注意别让两个父表达式化简成同一个东西（那样会被合并掉），也别让任何两个
	# 元件互相读对方的输出（手搭网表很容易搭出互喂环）。
	var nl := SWNetlist.new()
	var sw := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)      # 上出
	nl.set_role(sw, SWNetlist.ROLE_INPUT, nl.add_label("btn_a"))
	var bx := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(bx, SWNetlist.ROLE_INPUT, nl.add_label("btn_b"))
	var cx := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(cx, SWNetlist.ROLE_INPUT, nl.add_label("btn_c"))
	var nt := nl.add_device(SWNetlist.DEV_NOT, 0b0001, 0b0100)    # 上出 / 下入
	var g1 := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)    # 上出 / 左&右&下入
	var g2 := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	# 灯泡不再生成代码，只用灯泡当读者的话整条链都会被消成死代码。
	# 这里额外接两个 ROLE_OUTPUT 的元件，让「共用中间量」这条链真正露出到模块外面。
	# 不能用 DEV_LED 冒充输出接口——灯泡类型一律跳过，导出会变成空模块（踩过）。
	var o1 := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	var o2 := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)
	nl.set_role(o1, SWNetlist.ROLE_OUTPUT, nl.add_label("out1"))
	nl.set_role(o2, SWNetlist.ROLE_OUTPUT, nl.add_label("out2"))

	var N_A: int = 50
	var N_B: int = 51
	var N_C: int = 52
	var N_NOT: int = 53    # 非门驱动 —— 会被 g1、g2 各读一次
	var N_G1: int = 54
	var N_G2: int = 55
	var i_a: int = nl.add_net(N_A)
	var i_b: int = nl.add_net(N_B)
	var i_c: int = nl.add_net(N_C)
	var i_not: int = nl.add_net(N_NOT)
	var i_g1: int = nl.add_net(N_G1)
	var i_g2: int = nl.add_net(N_G2)
	nl.add_driver(i_a, sw)
	nl.add_driver(i_b, bx)
	nl.add_driver(i_c, cx)
	nl.add_driver(i_not, nt)
	nl.add_driver(i_g1, g1)
	nl.add_driver(i_g2, g2)

	nl.set_pin(sw, 0, N_A)
	nl.set_pin(bx, 0, N_B)
	nl.set_pin(cx, 0, N_C)
	nl.set_pin(nt, 2, N_A)      # 非门下入 ← btn_a
	nl.set_pin(nt, 0, N_NOT)    # 非门上出 → N_NOT
	nl.set_pin(g1, 3, N_NOT)    # 与门1 左入 ← 非门输出（第 1 次）
	nl.set_pin(g1, 1, N_B)      # 与门1 右入 ← btn_b
	nl.set_pin(g1, 0, N_G1)
	nl.set_pin(g2, 3, N_NOT)    # 与门2 左入 ← 非门输出（第 2 次）
	nl.set_pin(g2, 1, N_C)      # 与门2 右入 ← btn_c
	nl.set_pin(g2, 0, N_G2)
	# out1 / out2 是输出接口：它们接在 g1 / g2 的输出线上，把这两条链露到模块外。
	# 这样 g1 仍然只被 out1 读，非门的两个父表达式也还各读一次，共用中间量才留得住。
	nl.set_pin(g2, 0, N_G2)
	nl.set_pin(o1, 2, N_G1)
	nl.set_pin(o2, 2, N_G2)

	nl.add_load(i_a, nt)
	nl.add_load(i_not, g1)
	nl.add_load(i_not, g2)
	nl.add_load(i_b, g1)
	nl.add_load(i_c, g2)
	nl.add_load(i_g1, o1)
	nl.add_load(i_g2, o2)
	nl.finalize()

	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	# Verilator 在 default_nettype none / -Wall 下把隐式 net 当错误，
	# 所以中间量必须显式声明成 wire（用户要求「符合 Verilator 规则」）。
	assert_true(_count_prefix(code, "wire ") >= 1, "内部中间信号应有 wire 声明: " + code)
	# 共用中间量确实起了名字，且被引用到（不是全内联）
	assert_true(code.count("n0") >= 2, "共用中间量应被定义一次、引用至少一次: " + code)
	# 灯泡既不出现端口表、也不产生语句
	assert_false(code.contains("lamp1"), "灯泡不该出现在端口表里")
	assert_false(code.contains("lamp2"), "灯泡不该出现在端口表里")
	pass_test(code)
	# 没有寄存器时不该出现 reg 声明
	assert_true(not code.contains("reg  "), "没有寄存器时不该出现 reg 声明")


# 同一时钟/复位的多个寄存器合并进一个 always 块（用户贴图要求）。
# 之前每个寄存器各发一个 always @(posedge clk) … end，几块一模一样的代码很难读。
func test_registers_with_same_clock_share_one_always_block() -> void:
	var nl := SWNetlist.new()
	var clk := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(clk, SWNetlist.ROLE_INPUT, nl.add_label("clk"))
	var d1 := nl.add_device(SWNetlist.DEV_SOURCE, 0b0010, 0)
	nl.set_role(d1, SWNetlist.ROLE_INPUT, nl.add_label("d1"))
	var d2 := nl.add_device(SWNetlist.DEV_SOURCE, 0b0010, 0)
	nl.set_role(d2, SWNetlist.ROLE_INPUT, nl.add_label("d2"))
	var r1 := nl.add_device(SWNetlist.DEV_REG, 0b0010, 0b1101)
	var r2 := nl.add_device(SWNetlist.DEV_REG, 0b0010, 0b1101)
	var NET_CLK := 40
	var NET_D1 := 41
	var NET_D2 := 42
	var NET_Q1 := 43
	var NET_Q2 := 44
	nl.add_net(NET_CLK)
	nl.add_net(NET_D1)
	nl.add_net(NET_D2)
	nl.add_net(NET_Q1)
	nl.add_net(NET_Q2)
	nl.add_driver(0, clk)
	nl.add_driver(1, d1)
	nl.add_driver(2, d2)
	nl.add_driver(3, r1)
	nl.add_driver(4, r2)
	for r in [r1, r2]:
		nl.set_pin(r, 0, NET_CLK)
	nl.set_pin(r1, 3, NET_D1)
	nl.set_pin(r1, 1, NET_Q1)
	nl.set_pin(r1, 2, NET_Q2)      # 两个寄存器共用一个复位线
	nl.set_pin(r2, 3, NET_D2)
	nl.set_pin(r2, 1, NET_Q2)
	nl.set_pin(r2, 2, NET_Q2)
	nl.set_pin(d1, 3, NET_D1)
	nl.set_pin(d2, 3, NET_D2)
	nl.set_reg_pins(r1, NET_CLK, NET_D1, NET_Q2)
	nl.set_reg_pins(r2, NET_CLK, NET_D2, NET_Q2)
	nl.finalize()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	assert_eq(_count_prefix(code, "always @"), 1, "时钟相同的寄存器应合并成一个 always 块: " + code)
	# 复位分支用的是共用 if/else，而不是每个寄存器各一行 if
	assert_eq(_count_prefix(code, "if ("), 1, "合并后只该有一个复位判断")
	_assert_has_line(code, "<= d1;", "第一个寄存器的赋值要在块里")
	_assert_has_line(code, "<= d2;", "第二个寄存器的赋值要在块里")


# 寄存器改成紧凑整数：16 位一组，读用位选、写用位选，声明只有整数变量
# 用户原话：「寄存器改为紧凑型整数，16位一组，取值和赋值都用偏移」
func test_registers_are_packed_into_16bit_words() -> void:
	var nl := SWNetlist.new()
	# 20 个寄存器：应该压成 2 个 16bit 整数（regs0 / regs1）
	var regs: Array = []
	var nets: Array = []
	for i in 20:
		var src := nl.add_device(SWNetlist.DEV_SOURCE, 0b0010, 0)
		nl.set_role(src, SWNetlist.ROLE_INPUT, nl.add_label("d%d" % i))
		regs.append(src)
	var clk := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	nl.set_role(clk, SWNetlist.ROLE_INPUT, nl.add_label("clk"))
	var rlist: Array = []
	for i in 20:
		rlist.append(nl.add_device(SWNetlist.DEV_REG, 0b0010, 0))
	var net_id: int = 60
	for i in 20:
		nl.add_net(net_id + i)          # D 线
	for i in 20:
		nl.add_net(net_id + 20 + i)     # Q 线
	nl.add_net(net_id + 40)             # CLK
	nl.add_driver(0, clk)
	nl.set_pin(clk, 3, net_id + 40)
	for i in 20:
		nl.add_driver(1 + i, regs[i])
		nl.add_driver(21 + i, rlist[i])
		nl.set_pin(regs[i], 3, net_id + i)
		nl.set_pin(rlist[i], 0, net_id + 40)
		nl.set_pin(rlist[i], 3, net_id + i)
		nl.set_pin(rlist[i], 1, net_id + 20 + i)
		nl.set_reg_pins(rlist[i], net_id + 40, net_id + i, -1)
	nl.finalize()
	var code: String = EMITTER_SCRIPT.new().emit_netlist(nl)
	# 2 个打包变量，而不是 20 个 1bit 变量
	assert_eq(_count_prefix(code, "reg  "), 2, "20 个寄存器应压成 2 个 16bit 整数: " + code)
	# 读：接位 assign 用位选
	_assert_has_line(code, "[0];", "读寄存器要用位选")
	# 写：always 里也是位选，而且第 17 个寄存器要落在**第二组**的偏移 0 上
	# （踩过：查表顺序写反，20 个寄存器全指向 regs0）
	_assert_has_line(code, "[15] <= ", "第 16 个寄存器用第一组的偏移 15")
	_assert_has_line(code, "[0] <= ", "第 17 个寄存器用第二组的偏移 0")
	assert_true(not code.contains("1bit 寄存器"), "不该再有 1bit 寄存器声明: " + code)


# ==========================================================================
# ② 真实存档：整份文本的结构与语义自检
# ==========================================================================
func test_emit_all_saves() -> void:
	await harness.boot_game()
	var checked := 0
	var bad := PackedStringArray()
	for save_name in SAVES:
		var data: Dictionary = await harness.load_save(save_name)
		if data.is_empty():
			bad.append(save_name + ": 存档加载失败")
			continue
		var ctrl = harness.build_layer.layer_system.circuit_control
		var guard := 0
		while guard < 3000 and ctrl._cpu_backends.is_empty():
			guard += 1
			await get_tree().process_frame
		for c in ctrl._cpu_backends.keys():
			if c == null or c.buildArr == null or c.buildArr.is_empty():
				continue
			var tag := "%s/circuit#%s" % [save_name, str(c.circuitID)]
			var code: String = EMITTER_SCRIPT.new().emit_builds(c.buildArr)
			var err := _audit(code)
			if not err.is_empty():
				bad.append(tag + ": " + err)
				# 第一份出错的文本落盘，方便直接打开看
				if bad.size() == 1:
					var f := FileAccess.open(SWTestEnv.save_path("verilog_dump_" + save_name, "v"), FileAccess.WRITE)
					if f != null:
						f.store_string(code)
						f.close()
			checked += 1
	assert_true(checked > 0, "没有可导出的电路（存档缺失？）")
	assert_eq(bad, PackedStringArray(), "导出文本自检失败（明细见列表）")
	pass_test("已导出并自检 %d 个电路" % checked)


# ==========================================================================
# 工具
# ==========================================================================
# 一段导出文本的结构/语义自检，返回 "" 表示没问题
func _audit(code: String) -> String:
	if not code.contains("\nmodule circuit("):
		return "缺少 module 头"
	if not code.contains("\nendmodule"):
		return "缺少 endmodule"
	if _count_prefix(code, "module ") != 1 or _count_prefix(code, "endmodule") != 1:
		return "module/endmodule 不配对"
	var ids: Dictionary = {}
	for nm in _port_names(code):
		if not _is_ident(nm):
			return "端口名不合法: [" + nm + "]"
		if ids.has(nm):
			return "端口重名: " + nm
		ids[nm] = true
	for line in code.split("\n"):
		var s: String = line.strip_edges()
		if s.begins_with("assign "):
			if not (s.ends_with(";") or s.contains(";  //") or s.contains("; //")):
				return "assign 缺分号: " + s
			# 语句里左边的目的地不许出现中文
			var lhs: String = s.substr(7).split(" ")[0]
			if not _is_ident(lhs):
				return "assign 目标名不合法: " + lhs
		elif s.begins_with("always @"):
			if not s.ends_with("begin"):
				return "always 块格式异常: " + s
	var last: String = _last(code)
	if not (last.begins_with("// ok:") or last.begins_with("// 需注意:")):
		return "摘要行异常: " + last
	return ""


func _port_names(code: String) -> PackedStringArray:
	var out := PackedStringArray()
	for line in code.split("\n"):
		var s: String = line
		if not s.begins_with("    "):
			continue
		var t: String = s.strip_edges()
		var is_in: bool = t.begins_with("input wire")
		if not is_in and not t.begins_with("output wire"):
			continue
		var rest: String = t.substr(11 if is_in else 12).strip_edges()
		var nm: String = rest.trim_suffix(",").strip_edges()
		if not nm.is_empty():
			out.append(nm)
	return out


func _is_ident(s: String) -> bool:
	if s.is_empty():
		return false
	for i in s.length():
		var ch: String = s[i]
		var ok: bool = (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9") or ch == "_"
		if not ok:
			return false
		if i == 0 and ch >= "0" and ch <= "9":
			return false
	return true


# 断言文本里有某一行包含 needle。失败时只报 needle 本身（不刷整段 Verilog）
func _assert_has_line(code: String, needle: String, hint: String = "") -> void:
	var found := false
	for line in code.split("\n"):
		if line.contains(needle):
			found = true
			break
	assert_true(found, "文本里应有 [" + needle + "]" + ("：" + hint if not hint.is_empty() else ""))



func _last(code: String) -> String:
	# 导出文本以换行结尾（Verilator EOFNEWLINE），所以末尾会有一个空元素
	var lines := code.split("\n")
	var i: int = lines.size() - 1
	while i >= 0 and lines[i].strip_edges().is_empty():
		i -= 1
	return lines[i] if i >= 0 else ""


func _count_prefix(code: String, prefix: String) -> int:
	var c := 0
	for line in code.split("\n"):
		if line.strip_edges().begins_with(prefix):
			c += 1
	return c


# 最小的「源 → 非门 → 灯泡」网表：灯泡读的那条链没有别的读者，
# 所以灯泡不生成代码后整条链都是死代码，导出一个只有端口、没有语句的模块。
# 模块名/端口表这类纯文本规则的用例用它当底图。
func _build_not_led_netlist() -> SWNetlist:
	var nl := SWNetlist.new()
	var sw := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)      # 上出
	var nt := nl.add_device(SWNetlist.DEV_NOT, 0b0001, 0b0100)    # 上出 / 下入（方向 2）
	var led := nl.add_device(SWNetlist.DEV_LED, 0, 0b1111)
	nl.set_role(sw, SWNetlist.ROLE_INPUT, nl.add_label("btn_a"))
	# 真实网表里灯泡一定带 ROLE_OUTPUT（sw_netlist_export 会标），这里照抄
	nl.set_role(led, SWNetlist.ROLE_OUTPUT, nl.add_label("lamp"))
	# add_driver/add_load 吃的是 net **下标**（add_net 的返回值），set_pin/set_reg_pins 吃的是 net **id**
	var i1: int = nl.add_net(10)
	var i2: int = nl.add_net(11)
	nl.add_driver(i1, sw)
	nl.add_load(i1, nt)
	nl.set_pin(sw, 0, 10)    # 源从上出
	nl.set_pin(nt, 2, 10)    # 非门从下入
	nl.add_driver(i2, nt)
	nl.add_load(i2, led)
	nl.set_pin(nt, 0, 11)    # 非门从上出
	nl.set_pin(led, 2, 11)   # 灯泡从下读
	nl.finalize()
	return nl