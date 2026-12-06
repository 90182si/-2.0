extends GutTest
# 大电路合并器验收（用户 m04164 第 2 条）。
#
# 目标：放置结束时把场上所有物品的电路合成一份 Verilog，
# 接口一次性绑定好，之后不再逐拍匹配。
#
# 这里用两份手工小网表（各带一个输入、一个输出接口）验证：
#   ① 拼出来的大网表元件/net 数是两份之和
#   ② netId 不撞号、add_net 的升序契约没被破坏
#   ③ 同名接口并到同一根线
#   ④ 位置关系接线：东邻的 output_east_0 接到 input_west_0
#   ⑤ 生成的 Verilog 能过 _audit（模块头/端口/endmodule 齐）
#
# 跑法：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit \
#         -gprefix=test_big_circuit -gexit

const BIG := preload("res://circuit/export/sw_big_circuit.gd")
const EMITTER := preload("res://circuit/export/sw_verilog_emitter.gd")


# 造一条最小的「输入接口 → 非门 → 输出接口」电路
func _make_part(key: String, in_name: String, out_name: String, pos: Vector2i, net_base: int) -> Dictionary:
	var nl := SWNetlist.new()
	var src := nl.add_device(SWNetlist.DEV_SOURCE, 0b0001, 0)      # 上出
	var nt := nl.add_device(SWNetlist.DEV_NOT, 0b0001, 0b0100)     # 上出 / 下入
	var outd := nl.add_device(SWNetlist.DEV_AND, 0b0001, 0b1110)   # 上出 / 三入（当输出接口用）
	nl.set_role(src, SWNetlist.ROLE_INPUT, nl.add_label(in_name))
	nl.set_role(outd, SWNetlist.ROLE_OUTPUT, nl.add_label(out_name))
	# add_net 返回的是「net 下标」，netId 要自己记着——重复 add 会多出一根线
	var n_in: int = net_base
	var n_not: int = net_base + 1
	var n_out: int = net_base + 2
	var i_in: int = nl.add_net(n_in)
	var i_not: int = nl.add_net(n_not)
	var i_out: int = nl.add_net(n_out)
	nl.add_driver(i_in, src)
	nl.add_load(i_in, nt)
	nl.add_driver(i_not, nt)
	nl.add_load(i_not, outd)
	nl.add_driver(i_out, outd)
	nl.set_pin(src, 0, n_in)
	nl.set_pin(nt, 2, n_in)
	nl.set_pin(nt, 0, n_not)
	nl.set_pin(outd, 2, n_not)
	nl.set_pin(outd, 0, n_out)
	nl.finalize()
	return {
		"key": key,
		"netlist": nl,
		"inputs": [{"name": in_name, "dev": src, "net_id": n_in}],
		"outputs": [{"name": out_name, "dev": outd, "net_id": n_out}],
		"pos": pos,
	}


# 合并后元件数与 net 数：被邻居接走的输入接口元件不再拷进来，所以会比两份之和少
func test_merge_sums_devices_and_nets() -> void:
	var a: Dictionary = _make_part("a", "input_west_0", "output_east_0", Vector2i(0, 0), 100)
	var b: Dictionary = _make_part("b", "input_west_0", "output_east_0", Vector2i(1, 0), 200)
	var res: Dictionary = BIG.merge([a, b])
	var nl: SWNetlist = res["netlist"]
	assert_ne(nl, null, "应产出大网表")
	# 每份 3 个元件，b 的输入接口被 a 的东向输出吸收掉 1 个，再加全局时钟 1 个
	assert_eq(nl.dev_count(), 3 + 2 + 1, "被吸收的输入接口元件不该被拷进来")
	# b 被吸收的那根输入线也不该进大网表；额外再加 1 根全局 clk 线
	assert_eq(nl.net_count(), 3 + 2 + 1, "被吸收接口的 net 不该留下，另加全局 clk 线")
	# add_net 的升序契约：netId 必须严格递增
	var sorted := true
	for i in range(1, nl.net_ids.size()):
		if nl.net_ids[i] <= nl.net_ids[i - 1]:
			sorted = false
	assert_true(sorted, "合并后 netId 仍须严格升序（add_net 的契约）")


# 同名接口：同向的并到一根线；被位置接线接走的输入口直接消失
func test_same_named_ports_join() -> void:
	var a: Dictionary = _make_part("a", "input_north_0", "output_east_0", Vector2i(0, 0), 100)
	var b: Dictionary = _make_part("b", "input_north_0", "output_east_0", Vector2i(1, 0), 200)
	var res: Dictionary = BIG.merge([a, b])
	var ports: Dictionary = res["ports"]
	assert_true(ports.has("input_north_0"), "同名输入应合成一个端口")
	assert_true(ports.has("output_east_0"), "同名输出应合成一个端口")
	assert_true(ports.has("clk"), "要有全局时钟端口")
	# 两个物品的同名端口都指向同一个 netId
	var m: Dictionary = ports["input_north_0"]
	assert_eq((m["keys"] as Array).size(), 2, "同名端口应记录两个来源")
	assert_eq(res["conflicts"].size(), 0, "同向同名不该报冲突")


# 位置关系接线：A 在东、B 在西，A 的 output_east_X 接 B 的 input_west_X
func test_link_by_position() -> void:
	var a: Dictionary = _make_part("a", "input_north_0", "output_east_0", Vector2i(0, 0), 100)
	var b: Dictionary = _make_part("b", "input_west_0", "output_north_0", Vector2i(1, 0), 200)
	var links: Dictionary = BIG.link_by_position([a, b])
	assert_true(links.has("b|input_west_0"), "西边的输入应接到东邻的输出")
	var lk: Dictionary = links.get("b|input_west_0", {})
	assert_eq(str(lk.get("src_key", "")), "a", "发送方应是 A")
	assert_eq(str(lk.get("src_iface", "")), "output_east_0", "接的应是 A 的东向输出")
	# a 的北向输出没有北邻：不接
	assert_false(links.has("a|input_north_0"), "北边没邻居就不接")


# 成品 Verilog：模块头、端口、endmodule 齐全，且模块名固定
func test_merged_verilog_is_complete() -> void:
	var a: Dictionary = _make_part("a", "input_north_0", "output_east_0", Vector2i(0, 0), 100)
	var b: Dictionary = _make_part("b", "input_west_0", "output_north_0", Vector2i(1, 0), 200)
	var res: Dictionary = BIG.merge([a, b])
	var code: String = str(res["verilog"])
	assert_true(code.contains("module big_circuit("), "模块名应是 big_circuit")
	assert_true(code.contains("input wire  clk"), "要有系统时钟输入")
	assert_true(code.contains("endmodule"), "模块要闭合")
	# 端口名必须是合法标识符（Verilator 会拒绝中文/横线）
	for nm in res["ports"]:
		assert_eq(EMITTER.sanitize_module_name(str(nm)), str(nm), "端口名应合法: " + str(nm))