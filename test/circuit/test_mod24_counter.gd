extends GutTest
# 备选方案验收：纯 5 位同步模 24 计数器（0…23 循环），检 23 同步归零。
#
# 设计（全部寄存器共用按钮时钟 clk）：
#   进位   e_0 = 1；e_1 = q0；e_2 = q0&q1；e_3 = e_2&q2；e_4 = e_3&q3
#   次态   next_i = q_i ⊕ e_i，XOR 用 AND+NOT 搭：x⊕y = !(!(x&!y) & !(!x&y))
#   回绕   W = q4 & !q3 & q2 & q1 & q0   （23 = 0b10111）
#   激励   D_i = next_i & !W             （W=1 那一沿全 D=0 → 下一拍归 0）
#
# 不摆编辑器几何（引脚随 rotation 旋转、摆线太脆，同 test_register_cascade 口径），
# 直接用 SWNetlist 构造 API 搭网表，验证按 24 次按钮逐拍 0…23→0。
#
# 跑法：godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_mod24_counter.gd

const D_LEFT: int = SWDefine.SW_Dir.LEFT
const D_UP: int = SWDefine.SW_Dir.UP
const D_RIGHT: int = SWDefine.SW_Dir.RIGHT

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


func _not(a: int) -> int:
	var out := _new_net()
	var dev := nl.add_device(SWNetlist.DEV_NOT, 1 << D_RIGHT, 1 << D_LEFT)
	nl.set_pin(dev, D_LEFT, a)
	nl.set_pin(dev, D_RIGHT, out)
	nl.add_driver(nl.net_id_to_index[out], dev)
	return out


func _and2(a: int, b: int) -> int:
	var out := _new_net()
	var dev := nl.add_device(SWNetlist.DEV_AND, 1 << D_RIGHT, (1 << D_LEFT) | (1 << D_UP))
	nl.set_pin(dev, D_LEFT, a)
	nl.set_pin(dev, D_UP, b)
	nl.set_pin(dev, D_RIGHT, out)
	nl.add_driver(nl.net_id_to_index[out], dev)
	return out


func _reg(clk: int, d: int, label: String) -> Dictionary:
	var q := _new_net()
	var dev := nl.add_device(SWNetlist.DEV_REG, 1 << D_RIGHT, (1 << D_UP) | (1 << D_LEFT))
	nl.set_pin(dev, D_RIGHT, q)
	nl.set_reg_pins(dev, clk, d)
	nl.set_role(dev, SWNetlist.ROLE_OUTPUT, nl.add_label(label))
	nl.add_driver(nl.net_id_to_index[q], dev)
	return {"dev": dev, "net": q}


# 搭 5 位同步模 24，返回 {bundle, names}
func _make_mod24() -> Dictionary:
	nl = SWNetlist.new()
	_next_net = 100
	var clk := _src("clk", 0)
	var one := _src("one", 1)

	# 先建 5 个寄存器占位（Q net 已知），D 稍后接：先算组合需要 q，故先建 reg 拿 q net
	var regs: Array = []
	for i in 5:
		regs.append(_reg(clk.net, -1, "q%d" % i))
	var q: Array = []
	for r in regs:
		q.append(r["net"])

	# 进位链
	var e: Array = [one.net, q[0]]
	e.append(_and2(q[0], q[1]))
	e.append(_and2(e[2], q[2]))
	e.append(_and2(e[3], q[3]))

	# 回绕 W = e_3 & q4 & !q3，其中 e_3 = q0&q1&q2（不含 q3！23=0b10111 的 q3=0）
	var nq3 := _not(q[3])
	var w_hi := _and2(q[4], nq3)
	var w := _and2(e[3], w_hi)
	var nw := _not(w)

	# 每 bit：next = q⊕e，D = next & !W
	var names: Array[String] = []
	for i in 5:
		var ne := _not(e[i])
		var nq := _not(q[i])
		var t1 := _and2(q[i], ne)
		var t2 := _and2(nq, e[i])
		var nt1 := _not(t1)
		var nt2 := _not(t2)
		var nor := _and2(nt1, nt2)
		var next := _not(nor)
		var d := _and2(next, nw)
		nl.set_reg_pins(regs[i]["dev"], clk.net, d)
		names.append("q%d" % i)

	# 登记负载：每个 dev 的输入 pin / 寄存器 clk/d 都是其所连 net 的负载，
	# 否则编译器会把「没有负载」的门当_unused_剪掉，D 永远算不出来
	for dev in nl.dev_kind.size():
		for dir in 4:
			var nid: int = nl.pin_net(dev, dir)
			if nid >= 0:
				nl.add_load(nl.net_id_to_index[nid], dev)
		if nl.dev_kind[dev] == SWNetlist.DEV_REG:
			var c: int = nl.dev_clk_net[dev]
			var dd: int = nl.dev_d_net[dev]
			if c >= 0:
				nl.add_load(nl.net_id_to_index[c], dev)
			if dd >= 0:
				nl.add_load(nl.net_id_to_index[dd], dev)

	nl.finalize()
	var ins: Array = [{"name": "clk", "dev": clk["dev"]}, {"name": "one", "dev": one["dev"]}]
	var outs: Array = []
	for i in 5:
		outs.append({"name": names[i], "dev": regs[i]["dev"]})
	var src_levels: Array = [{"dev": clk["dev"], "level": 0}, {"dev": one["dev"], "level": 1}]
	var bundle := SWCircuitBundle.new()
	bundle.setup_from_netlist(nl, ins, outs, src_levels)
	return {"bundle": bundle, "names": names}


func _value(bundle, names: Array[String]) -> int:
	var v := 0
	for i in names.size():
		v += int(bundle.output_level(names[i])) << i
	return v


# 按一次按钮 = 一个上升沿 + 一个下降沿；返回沿后的计数值
func _press(bundle, names: Array[String]) -> int:
	bundle.set_input("clk", 1)
	bundle.tick_fast()
	var v := _value(bundle, names)
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	return v


func test_counts_0_to_23_then_wraps() -> void:
	var d := _make_mod24()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	assert_eq(_value(bundle, names), 0, "初始为 0")
	# 两整圈：1…23, 0, 1…23, 0
	for cycle in 2:
		for expect in range(1, 24):
			assert_eq(_press(bundle, names), expect,
					"第 %d 圈第 %d 次按下应计到 %d" % [cycle, expect, expect])
		assert_eq(_press(bundle, names), 0, "第 %d 圈计满 23 后应回绕到 0" % cycle)


func test_wrap_only_at_23_not_earlier() -> void:
	var d := _make_mod24()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	# 走到 15（0b01111，低四位全 1 但 q4=0）：不应回绕，应到 16
	for expect in range(1, 16):
		_press(bundle, names)
	assert_eq(_value(bundle, names), 15)
	assert_eq(_press(bundle, names), 16, "15→16 不该被检 23 误归零")
	# 走到 23 再回绕
	for expect in range(17, 24):
		assert_eq(_press(bundle, names), expect)
	assert_eq(_press(bundle, names), 0)


func test_idle_ticks_do_not_advance() -> void:
	var d := _make_mod24()
	var bundle = d["bundle"]
	var names: Array[String] = d["names"]
	bundle.set_input("clk", 0)
	bundle.tick_fast()
	_press(bundle, names)
	_press(bundle, names)
	var v := _value(bundle, names)
	assert_eq(v, 2)
	for i in 5:
		bundle.tick_fast()
		assert_eq(_value(bundle, names), v, "无新边沿重复 tick 不应推进计数")