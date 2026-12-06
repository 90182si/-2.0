extends GutTest
# 大电路：带寄存器时系统 clk 必须真的接到 always 敏感列表上。

const BIG := preload("res://circuit/export/sw_big_circuit.gd")


func _make_reg_part(key: String, pos: Vector2i, net_base: int) -> Dictionary:
	var nl := SWNetlist.new()
	var src := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)
	var reg := nl.add_device(SWNetlist.DEV_REG, 0b0001, 0b1110)
	nl.set_role(src, SWNetlist.ROLE_INPUT, nl.add_label("input_north_0"))
	var i_d: int = nl.add_net(net_base)
	var i_q: int = nl.add_net(net_base + 1)
	nl.add_driver(i_d, src)
	nl.add_load(i_d, reg)
	nl.add_driver(i_q, reg)
	nl.set_pin(src, 0, net_base)
	nl.set_pin(reg, 0, net_base + 1)     # Q 在上
	nl.set_pin(reg, 2, net_base)         # D 在下
	nl.set_reg_pins(reg, -1, net_base, -1)   # clk 先不接，靠系统时钟补
	nl.finalize()
	return {
		"key": key, "netlist": nl,
		"inputs": [{"name": "input_north_0", "dev": src, "net_id": net_base}],
		"outputs": [],
		"pos": pos,
	}


func test_system_clock_reaches_registers() -> void:
	var a: Dictionary = _make_reg_part("a", Vector2i(0, 0), 100)
	var b: Dictionary = _make_reg_part("b", Vector2i(1, 0), 200)
	var res: Dictionary = BIG.merge([a, b])
	var code: String = str(res["verilog"])
	# 每条寄存器都要进 always 块，且敏感列表用的是全局 clk
	assert_true(code.contains("always @(posedge clk"), "寄存器应挂在系统时钟上")
	assert_eq(code.count("always @"), 1, "同一时钟的寄存器应合成一个 always 块")
	assert_true(code.contains("clk"), "应出现 clk")
	# 时钟端口必须存在且是输入
	var ports: Dictionary = res["ports"]
	assert_true(ports.has("clk"), "应有 clk 端口")
	assert_eq(ports.get("clk", {}).get("dir", ""), "input", "clk 应是输入")
	print("[[P]] " + code.replace("\n", "\n[[P]] "))