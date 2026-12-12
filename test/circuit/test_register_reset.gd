extends GutTest
# 寄存器 reset（南向 DOWN，高电平异步清零）验收。
# 用 SWNetlist 构造 API 搭「clk / d / reset 三源 + 单寄存器 + Q 输出」，
# 验证：reset=1 异步清 0（无需时钟沿）；reset=0 恢复锁存；未接 reset 不影响既有语义。
const D_LEFT: int = SWDefine.SW_Dir.LEFT
const D_UP: int = SWDefine.SW_Dir.UP
const D_RIGHT: int = SWDefine.SW_Dir.RIGHT
const D_DOWN: int = SWDefine.SW_Dir.DOWN

var nl: SWNetlist
var _next_net: int = 100

func _new_net() -> int:
	_next_net += 1
	nl.add_net(_next_net)
	return _next_net

func _src(label: String, level: int) -> Dictionary:
	var net := _new_net()
	var dev := nl.add_device(SWNetlist.DEV_SOURCE, 1 << D_RIGHT, 0)
	nl.set_pin(dev, D_RIGHT, net)
	nl.set_role(dev, SWNetlist.ROLE_INPUT, nl.add_label(label))
	nl.add_driver(nl.net_id_to_index[net], dev)
	return {"dev": dev, "net": net, "level": level}

# with_reset=false 时不接 reset（dev_reset_net 保持 -1），验证向后兼容
func _make(with_reset: bool) -> Dictionary:
	nl = SWNetlist.new()
	_next_net = 100
	var clk := _src("clk", 0)
	var d := _src("d", 0)
	var rst := _src("reset", 0)
	var q := _new_net()
	var reg := nl.add_device(SWNetlist.DEV_REG, 1 << D_RIGHT, (1 << D_UP) | (1 << D_LEFT) | (1 << D_DOWN))
	nl.set_pin(reg, D_RIGHT, q)
	nl.set_role(reg, SWNetlist.ROLE_OUTPUT, nl.add_label("q"))
	nl.add_driver(nl.net_id_to_index[q], reg)
	if with_reset:
		nl.set_reg_pins(reg, clk.net, d.net, rst.net)
	else:
		nl.set_reg_pins(reg, clk.net, d.net)
	# 负载登记
	for dev in nl.dev_kind.size():
		for dir in 4:
			var nid: int = nl.pin_net(dev, dir)
			if nid >= 0:
				nl.add_load(nl.net_id_to_index[nid], dev)
		if nl.dev_kind[dev] == SWNetlist.DEV_REG:
			for nid in [nl.dev_clk_net[dev], nl.dev_d_net[dev], nl.dev_reset_net[dev]]:
				if nid >= 0:
					nl.add_load(nl.net_id_to_index[nid], dev)
	nl.finalize()
	var ins: Array = [{"name": "clk", "dev": clk.dev}, {"name": "d", "dev": d.dev}, {"name": "reset", "dev": rst.dev}]
	var outs: Array = [{"name": "q", "dev": reg}]
	var src_levels: Array = [{"dev": clk.dev, "level": 0}, {"dev": d.dev, "level": 0}, {"dev": rst.dev, "level": 0}]
	var bundle := SWCircuitBundle.new()
	bundle.setup_from_netlist(nl, ins, outs, src_levels)
	return {"bundle": bundle}

func _press(bundle, d_level: int) -> int:
	# 先稳定 D（clk=0 一拍建立拍前基线），再给上升沿——同步采样读的是沿前结清值
	bundle.set_input("d", d_level)
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	bundle.set_input("clk", 1)
	bundle.tick_fast()
	var v: int = bundle.output_level("q")
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	return v

func test_reset_async_clears_without_clock_edge() -> void:
	var bundle = _make(true)["bundle"]
	bundle.tick_fast()
	assert_eq(bundle.output_level("q"), 0, "初始 0")
	assert_eq(_press(bundle, 1), 1, "reset=0 时 d=1 上升沿锁存 1")
	# 拉高 reset：不给时钟沿，Q 应立即清 0
	bundle.set_input("reset", 1)
	bundle.tick_fast()
	assert_eq(bundle.output_level("q"), 0, "reset=1 异步清 0（无时钟沿）")
	# reset 保持高，即使来上升沿也清 0
	assert_eq(_press(bundle, 1), 0, "reset=1 期间上升沿仍清 0")
	# 回 0 后恢复锁存
	bundle.set_input("reset", 0)
	bundle.tick_fast()
	assert_eq(_press(bundle, 1), 1, "reset 回 0 后恢复锁存")

func test_reset_low_is_transparent() -> void:
	var bundle = _make(true)["bundle"]
	bundle.set_input("reset", 0)
	for expect in [1, 0, 1, 1, 0]:
		assert_eq(_press(bundle, expect), expect, "reset=0 透明锁存 d=%d" % expect)

func test_unconnected_reset_noop() -> void:
	var bundle = _make(false)["bundle"]
	assert_eq(_press(bundle, 1), 1, "未接 reset 正常锁存 1")
	# 即使 reset 源拉高也不影响（没接线）
	bundle.set_input("reset", 1)
	bundle.tick_fast()
	assert_eq(bundle.output_level("q"), 1, "未接 reset 时拉高源不清 0")
	assert_eq(_press(bundle, 0), 0, "未接 reset 正常锁存 0")

# GUI 端口点来自 .tres 的 build_pin（静态），必须含南向输入脚，否则界面上看不到 reset
func test_tres_has_down_reset_pin() -> void:
	var def: SWBuildDefine = preload("res://res/1bit寄存器.tres")
	var found := false
	for p in def.build_pin:
		if int(p.pin_dir) == SWDefine.SW_Dir.DOWN and int(p.pin_define) == SWDefine.CircuitPinType.INPUT:
			found = true
	assert_true(found, "1bit寄存器.tres 应含南向(DOWN)输入脚 reset")

# 鼠标旁端口提示：四个逻辑脚的角色 / 输入输出 / 世界方向必须写全
func test_port_describe_lists_logical_pins() -> void:
	var def: SWBuildDefine = preload("res://res/1bit寄存器.tres")
	var reg: SWBuildItemDefine = SWBuildRegister1Bit.new(Vector2i.ZERO, def, 0)
	var text: String = SWExprDescribe.describe_register_ports(reg)
	assert_true(text.contains("上↑ clk（输入）"), text)
	assert_true(text.contains("左← D  （输入）"), text)
	assert_true(text.contains("右→ Q  （输出）"), text)
	assert_true(text.contains("下↓ clr（输入）"), text)
	# 未接线：Q 是锁存初值 0，输入脚写「悬空」
	assert_true(text.contains("右→ Q  （输出） 0"), text)
	assert_true(text.contains("上↑ clk（输入） 悬空"), text)

# 端口方向跟着旋转一起转：四个朝向逐一对照（世界方向 = 参考方向 + rotation）
func test_port_describe_follows_rotation() -> void:
	var def: SWBuildDefine = preload("res://res/1bit寄存器.tres")
	# 每个朝向的期望行（参考方向：clk=上、D=左、Q=右、clr=下）
	var expect:Array = [
		["上↑ clk（输入）", "左← D  （输入）", "右→ Q  （输出）", "下↓ clr（输入）"],
		["右→ clk（输入）", "上↑ D  （输入）", "下↓ Q  （输出）", "左← clr（输入）"],
		["下↓ clk（输入）", "右→ D  （输入）", "左← Q  （输出）", "上↑ clr（输入）"],
		["左← clk（输入）", "下↓ D  （输入）", "上↑ Q  （输出）", "右→ clr（输入）"],
	]
	for rot in 4:
		var reg: SWBuildItemDefine = SWBuildRegister1Bit.new(Vector2i.ZERO, def, rot)
		var text: String = SWExprDescribe.describe_register_ports(reg)
		for i in 4:
			assert_true(text.contains(expect[rot][i]), "rot=%d 缺行：%s\n%s" % [rot, expect[rot][i], text])

# 读电平也要按旋转后的世界方向找 net：rot=1 时 clk 在 RIGHT、D 在 UP
func test_port_describe_levels_follow_rotation() -> void:
	var def: SWBuildDefine = preload("res://res/1bit寄存器.tres")
	var reg: SWBuildItemDefine = SWBuildRegister1Bit.new(Vector2i.ZERO, def, 1)
	var comp := reg.getCircuitCompoent() as SWBuildComponentCircuitRegister
	var clk_net := SWNet.new()
	clk_net.curSignal = SWDefine.CircuitSignal.HIGH
	var d_net := SWNet.new()
	d_net.curSignal = SWDefine.CircuitSignal.LOW
	comp.pinNetMap[SWDefine.SW_Dir.RIGHT] = clk_net
	comp.pinNetMap[SWDefine.SW_Dir.UP] = d_net
	comp.invalidateDirMasks()
	var text: String = SWExprDescribe.describe_register_ports(reg)
	assert_true(text.contains("右→ clk（输入） 1"), text)
	assert_true(text.contains("上↑ D  （输入） 0"), text)
	# 没接的 clr 仍在旋转后的左面，保持「悬空」
	assert_true(text.contains("左← clr（输入） 悬空"), text)

# 非寄存器元件不该弹端口提示
func test_port_describe_empty_for_other_builds() -> void:
	var def: SWBuildDefine = preload("res://res/非门.tres")
	var gate: SWBuildItemDefine = SWDefine.SWBuildCreator(Vector2i.ZERO, def, 0)
	assert_eq(SWExprDescribe.describe_register_ports(gate), "")
	assert_eq(SWExprDescribe.describe_register_ports(null), "")


func test_reset_tc_kernel() -> void:
	var bundle = _make(true)["bundle"]
	bundle.enable_tc(true)
	bundle.tick_fast()
	assert_eq(_press(bundle, 1), 1, "TC：reset=0 锁存 1")
	bundle.set_input("reset", 1)
	bundle.tick_fast()
	assert_eq(bundle.output_level("q"), 0, "TC：reset=1 异步清 0")
	bundle.set_input("reset", 0)
	bundle.tick_fast()
	assert_eq(_press(bundle, 1), 1, "TC：reset 回 0 恢复锁存")
