extends GutTest
# 寄存器纹波级联回归（实体 bundle 的 tick_fast 契约）
#
# 背景：真实电路里常见「下一级寄存器的 clk 接上一级寄存器的 Q」（纹波计数器）。
# 引擎一次 evaluate() 只按拍前快照锁存一层，所以第一级新 Q 只有在**再算一轮**之后
# 才会被第二级看到。SWCircuitBundle.tick_fast() 必须把这个收敛补上（_cascade_regs），
# 否则实体每拍只推一级：时序图里 output_east_1/2 会一个比一个慢半拍、和电路界面不一致。
#
# 这里不摆编辑器几何（寄存器 CLK/D/Q 引脚随 rotation 旋转，摆线太脆），
# 直接用 SWNetlist 的构造 API 手工搭一条 N 级链：
#   SOURCE(clk) -> REG0.CLK
#   SOURCE(1)   -> 每级 D
#   REG_i.Q     -> REG_{i+1}.CLK
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://_tmp_gut.tscn -- res://test/circuit/test_register_cascade.gd

const STAGES: int = 4
const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT


# 搭一条 STAGES 级链，返回 {bundle, out_names}
func _make_chain(stages: int = STAGES) -> Dictionary:
	var nl := SWNetlist.new()
	# net id：1 = clk、2 = 常 1、3+i = 第 i 级 Q
	var net_clk: int = 1
	var net_one: int = 2
	var q_nets: Array[int] = []
	for i in stages:
		q_nets.append(3 + i)

	# dev 0 = clk 源，dev 1 = 常 1 源，dev 2+i = 第 i 级寄存器
	var dev_clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var dev_one: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var regs: Array[int] = []
	for i in stages:
		var dev: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
				(1 << DIR_CLK) | (1 << DIR_D))
		nl.set_pin(dev, DIR_Q, q_nets[i])
		nl.set_reg_pins(dev, net_clk if i == 0 else q_nets[i - 1], net_one)
		regs.append(dev)
	nl.set_pin(dev_clk, DIR_Q, net_clk)
	nl.set_pin(dev_one, DIR_Q, net_one)

	nl.add_label("clk")
	nl.set_role(dev_clk, SWNetlist.ROLE_INPUT, 0)
	nl.add_label("d")
	nl.set_role(dev_one, SWNetlist.ROLE_INPUT, 1)
	for i in stages:
		nl.add_label("q%d" % i)
		nl.set_role(regs[i], SWNetlist.ROLE_OUTPUT, 2 + i)

	# net 必须按 netId 升序登记（net 下标就是 slot）
	var ni_clk: int = nl.add_net(net_clk)
	var ni_one: int = nl.add_net(net_one)
	var ni_q: Array[int] = []
	for i in stages:
		ni_q.append(nl.add_net(q_nets[i]))
	nl.add_driver(ni_clk, dev_clk)
	nl.add_driver(ni_one, dev_one)
	for i in stages:
		nl.add_driver(ni_q[i], regs[i])
	nl.finalize()

	var ins: Array = [{"name": "clk", "dev": dev_clk}, {"name": "d", "dev": dev_one}]
	var outs: Array = []
	for i in stages:
		outs.append({"name": "q%d" % i, "dev": regs[i]})
	var src_levels: Array = [{"dev": dev_clk, "level": 0}, {"dev": dev_one, "level": 1}]

	var bundle := SWCircuitBundle.new()
	bundle.setup_from_netlist(nl, ins, outs, src_levels)
	var names: Array[String] = []
	for i in stages:
		names.append("q%d" % i)
	return {"bundle": bundle, "names": names}


func _read_q(bundle, names: Array[String]) -> Array[int]:
	var out: Array[int] = []
	for nm in names:
		out.append(int(bundle.output_level(nm)))
	return out


# 一次上升沿之后，整条链必须立刻到位：不能只推第一级
func test_rising_edge_propagates_through_whole_chain_in_one_tick() -> void:
	var d: Dictionary = _make_chain()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]

	# 低相位：让引擎对齐 last_clk
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	assert_eq(_read_q(bundle, names), [0, 0, 0, 0], "clk=0 时整条链应保持 0")

	# 上升沿：一拍之内四级都要锁存到 1
	bundle.set_input("clk", 1)
	bundle.tick_fast()
	assert_eq(_read_q(bundle, names), [1, 1, 1, 1],
			"一次 tick_fast 必须推完整条纹波链（只推第一级 = 实体每拍慢半拍的那个 bug）")


# 收敛之后不能再「偷偷」变：同样的输入连 tick 几次，读数必须稳定
func test_settled_chain_is_idempotent() -> void:
	var d: Dictionary = _make_chain()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]

	bundle.set_input("clk", 0)
	bundle.tick_fast()
	bundle.set_input("clk", 1)
	bundle.tick_fast()
	var first: Array[int] = _read_q(bundle, names)
	assert_eq(first, [1, 1, 1, 1], "上升沿后应全 1")

	for i in 3:
		bundle.tick_fast()
		assert_eq(_read_q(bundle, names), first, "无新边沿时第 %d 次重复 tick 不应改变状态" % (i + 1))


# 下降沿不能推进链：clk 1->0 只落电平，不改 Q
func test_falling_edge_does_not_advance_chain() -> void:
	var d: Dictionary = _make_chain()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]

	bundle.set_input("clk", 0)
	bundle.tick_fast()
	bundle.set_input("clk", 1)
	bundle.tick_fast()
	assert_eq(_read_q(bundle, names), [1, 1, 1, 1], "上升沿后应全 1")

	bundle.set_input("clk", 0)
	bundle.tick_fast()
	assert_eq(_read_q(bundle, names), [1, 1, 1, 1], "下降沿不应改变 Q")