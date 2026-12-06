extends RefCounted
# ==========================================================================
# 大电路合并器：把地图上**所有物品的电路**合成一份 Verilog（用户 m04164 第 2 条）。
#
# 原先是「每个物品各绑一份 .swcir，每拍各自跑」，接口靠方向链在相邻格之间
# 逐拍推送信号。现在改成：放置结束时把场上所有电路合并成一个大模块，
# 一次性算好每个接口接到哪里，之后不再逐拍匹配。
#
# 合并规则（都在 merge() 里一次算完）：
#   · clk        → 全局系统时钟端口（所有物品共用同一个 clk）
#   · 同名接口   → 直接并到同一根线上（Verilog 里就是同一个信号）
#   · 其余接口   → 按物品在地图上的位置关系接：A 的 output_east_0 接到它东邻
#                  B 的 input_west_0（方向对置，见 opposite()）
#   · led 输出   → 记下「哪个物品的哪个函数对应哪个 led_* 端口」，
#                  运行层据此把仿真输出分发回具体物品（见 led_map）
#
# 为什么是拼网表而不是拼文本：Verilog 里两个模块不能共享 wire，
# 想让它们真的连起来只能拼成同一个模块内部的连线。所以每条电路的
# SWNetlist 被整段拷进一张大网表，netId 整体偏移后重新接线。
#
# ⚠ SWNetlist.add_net 要求按 netId **升序**调用（net 下标就是 slot）。
#   合并时每条电路内部本来就升序，整段加上固定偏移后仍然升序，
#   所以「逐条拼」不会打乱顺序——这一点在 test_big_circuit 里有断言守住。
# ==========================================================================

const NETLIST := preload("res://circuit/sim/sw_netlist.gd")
const EMITTER := preload("res://circuit/export/sw_verilog_emitter.gd")

# 方向编号：0 上 1 右 2 下 3 左（与 SWDefine 的 SW_Dir 一致）
const DIR_WORDS := ["north", "east", "south", "west"]

# 大电路的模块名（Verilator 拿它当生成的 C++ 类名）
const MODULE_NAME := "big_circuit"

# 系统时钟端口名：所有物品共用
const CLK_PORT := "clk"

# 每条电路拷进大网表时 netId 的整体步长。取一个远大于常见 netId 的偶数，
# 保证不同电路的 netId 永远不会撞号（撞了 add_net 会覆盖下标映射）。
const NET_STRIDE := 100000


# 正对的方向：上↔下、左↔右。物品 A 的 output_east 接的是它东邻 B 的 input_west
static func opposite(dir: int) -> int:
	return (dir + 2) & 3


# 从接口名里抽出方向编号（input_west_0 / output_east_2）；没有方向词返回 -1
static func dir_of(name: String) -> int:
	for i in DIR_WORDS.size():
		if name.contains(DIR_WORDS[i]):
			return i
	return -1


# led 接口名里的「函数名」：led_out_1 → "1"、led_out_move_2 → "move_2"；不是 led 返回 ""
static func led_fn_of(iface: String) -> String:
	if iface.begins_with("led_out_"):
		return iface.substr(8)
	if iface.begins_with("led_in_"):
		return iface.substr(7)
	return ""


# ==========================================================================
# 主入口
# ==========================================================================
# parts 里每项是：
#   {
#     "key":  String,        # 物品标识（谁的电、报错和查表用）
#     "name": String,        # 可选，模块名前缀（默认用 key）
#     "netlist": SWNetlist,  # 这条电路的网表
#     "inputs":  [{name, dev, net_id}],   # 与 sw_circuit_manager 导出格式一致
#     "outputs": [{name, dev, net_id}],
#     "pos":  Vector2i,      # 物品在地图上的格子（决定接线关系）
#   }
#
# 返回：
#   {
#     "netlist": SWNetlist,   # 合并后的大网表（已 finalize）
#     "verilog": String,      # 成品 Verilog，可直接交 Verilator
#     "module":  String,
#     "ports":   Dictionary,  # {端口名: {dir: "input"/"output", net_id, keys: [...]}}
#     "bindings": Array,      # 每条接口接到哪个端口（含同名合并信息）
#     "led_map": Array,       # [{key, fn, port, iface}] led 输出对照表
#     "parts":   Array,       # 每条电路的 key/name/偏移（报错定位用）
#     "conflicts": Array,     # 接不上的地方（输入输出撞名等），空 = 干净
#   }
static func merge(parts: Array) -> Dictionary:
	var out: Dictionary = {
		"netlist": null, "verilog": "", "module": MODULE_NAME,
		"ports": {}, "bindings": [], "led_map": [], "parts": [], "conflicts": [],
	}
	if parts.is_empty():
		return out

	var big: SWNetlist = NETLIST.new()
	var shift: int = 0                       # 本段电路的 netId 偏移
	var port_of: Dictionary = {}             # 端口名 → netId
	var port_meta: Dictionary = {}           # 端口名 → {dir, keys}
	var bindings: Array = []
	var led_map: Array = []
	var part_recs: Array = []
	var conflicts: Array = []

	# ---- 0. 先算接线关系，再决定谁该被吸收 ----
	# 顺序很关键：位置接线要在**拷贝之前**就知道，这样被邻居接走的输入接口
	# 元件可以直接不拷进来（连元件带 net 一起省掉），而不是拷完之后再从
	# 网表里「摘」——摘除是顺序敏感的，先搬负载还是先解引脚结果不同，
	# 踩过一次：摘完残留一个 switch3 端口 + 一条「没接任何电线」的注释。
	var links: Dictionary = link_by_position(parts)
	# (key|接口名) → {src_key, src_iface}：这些输入接口被邻居的输出接管
	var absorbed: Dictionary = {}
	for spec in links.keys():
		absorbed[str(spec)] = true

	# 吸收后，接收方输入 net 上的负载要改接到发送方的 net 上。
	# 这里只做「记录」：netId 映射在拷贝阶段统一处理。
	# src_net_of[(接收方netId)] = 发送方netId（同一个 map，最终指向根）
	var rewired: Dictionary = {}
	for p2: Dictionary in parts:
		var key2: String = str(p2.get("key", "part"))
		var sh: int = _shift_of(key2, parts)
		for rec2 in p2.get("inputs", []):
			if not (rec2 is Dictionary):
				continue
			var spec2: String = "%s|%s" % [key2, str(rec2.get("name", ""))]
			if not absorbed.has(spec2):
				continue
			var link2: Dictionary = links[spec2]
			var src_key: String = str(link2["src_key"])
			var src_if: String = str(link2["src_iface"])
			var src_nid: int = -1
			for q: Dictionary in parts:
				if str(q.get("key", "")) != src_key:
					continue
				for orec in q.get("outputs", []):
					if str(orec.get("name", "")) == src_if:
						src_nid = int(orec.get("net_id", -1)) + _shift_of(src_key, parts)
						break
				break
			if src_nid < 0:
				continue
			rewired[int(rec2.get("net_id", -1)) + sh] = src_nid

	# 链式解析：A→B→C 要一路追到根，否则中途断线
	var rewired_root: Dictionary = {}
	for k in rewired.keys():
		var cur: int = int(k)
		var guard: int = 0
		while rewired.has(cur) and guard < 64:
			cur = int(rewired[cur])
			guard += 1
		rewired_root[int(k)] = cur

	for p: Dictionary in parts:
		var nl: SWNetlist = p.get("netlist", null)
		if nl == null or nl.dev_count() == 0:
			continue
		var key: String = str(p.get("key", "part"))
		var mod: String = EMITTER.sanitize_module_name(str(p.get("name", key)))

		# 本段里哪些接口元件要被跳过（被邻居接走了）
		var skip_dev: Dictionary = {}
		for recx in p.get("inputs", []):
			if not (recx is Dictionary):
				continue
			if absorbed.has("%s|%s" % [key, str(recx.get("name", ""))]):
				skip_dev[int(recx.get("dev", -1))] = true

		# ---- 1. 元件：整段拷进来，记下 dev 映射（被吸收的接口元件不拷） ----
		var dev_map: Dictionary = {}
		for d in nl.dev_count():
			if skip_dev.has(d):
				dev_map[d] = -1
				continue
			var nd: int = big.add_device(int(nl.dev_kind[d]),
					int(nl.dev_out_mask[d]), int(nl.dev_in_mask[d]))
			dev_map[d] = nd

		# ---- 2. net：加偏移后按原顺序进大网表（保持升序，add_net 的契约） ----
		# 被接线吸收的输入线没人再挂了，跳过它 —— 否则大网表里多一根
		# 没有任何引脚的空线（导出器会给它留一行注释，Verilator 会报 UNUSED）。
		var dead_nets: Dictionary = {}
		for recd in p.get("inputs", []):
			if not (recd is Dictionary):
				continue
			if absorbed.has("%s|%s" % [key, str(recd.get("name", ""))]):
				dead_nets[int(recd.get("net_id", -1))] = true
		for ni in nl.net_count():
			var raw_nid: int = int(nl.net_ids[ni])
			if dead_nets.has(raw_nid):
				continue
			big.add_net(raw_nid + shift)

		# ---- 3. 引脚：netId 整体 +shift；被接线改道的走 rewired_root ----
		for d in nl.dev_count():
			var nd2: int = int(dev_map[d])
			if nd2 < 0:
				continue
			for slot in 4:
				var nid: int = nl.pin_net(d, slot)
				if nid < 0:
					continue
				var mapped: int = nid + shift
				if rewired_root.has(mapped):
					mapped = int(rewired_root[mapped])
				big.set_pin(nd2, slot, mapped)
			if int(nl.dev_kind[d]) == NETLIST.DEV_REG:
				var c: int = int(nl.dev_clk_net[d])
				var dn: int = int(nl.dev_d_net[d])
				var r: int = int(nl.dev_reset_net[d])
				if c >= 0 and rewired_root.has(c + shift):
					c = int(rewired_root[c + shift]) - shift
				big.set_reg_pins(nd2,
						c + shift if c >= 0 else -1,
						dn + shift if dn >= 0 else -1,
						r + shift if r >= 0 else -1)

		# ---- 4. 驱动者 / 负载：小电路已 finalize 就读 CSR，否则按引脚推 ----
		_copy_edges(big, nl, dev_map, shift, rewired_root)

		# ---- 5. 接口 → 全局端口（被吸收的不再当端口） ----
		for side in [["inputs", false], ["outputs", true]]:
			var is_out: bool = bool(side[1])
			for rec in p.get(side[0], []):
				if not (rec is Dictionary):
					continue
				var iface: String = str(rec.get("name", ""))
				var nid2: int = int(rec.get("net_id", -1))
				var rd: int = int(rec.get("dev", -1))
				if iface.is_empty() or nid2 < 0 or not dev_map.has(rd):
					continue
				if int(dev_map[rd]) < 0:
					continue        # 被吸收的输入接口
				var mapped2: int = nid2 + shift
				if rewired_root.has(mapped2):
					mapped2 = int(rewired_root[mapped2])
				var port: String = EMITTER.sanitize_module_name(iface)
				var want_dir: String = "output" if is_out else "input"
				if port_of.has(port):
					# 同名接口：并到同一根线上。方向必须一致，
					# 一个 input 和一个 output 撞名就没法诚实地合并了
					var prev: Dictionary = port_meta[port]
					if str(prev["dir"]) != want_dir:
						conflicts.append("%s 的 %s(%s) 与 %s(%s) 撞名" % [
								key, iface, want_dir, prev["keys"][0], prev["dir"]])
					else:
						(prev["keys"] as Array).append(key)
					bindings.append({"key": key, "iface": iface, "port": port,
							"net_id": mapped2, "dir": want_dir, "joined": true,
							"dev": int(dev_map[rd])})
				else:
					port_of[port] = mapped2
					port_meta[port] = {"dir": want_dir, "keys": [key]}
					# 端口板：给接口元件打上角色，并挂上全局端口名
					_retag(big, int(dev_map[rd]), port, is_out)
					bindings.append({"key": key, "iface": iface, "port": port,
							"net_id": mapped2, "dir": want_dir, "joined": false,
							"dev": int(dev_map[rd])})
					var fn: String = led_fn_of(iface)
					if is_out and not fn.is_empty():
						led_map.append({"key": key, "fn": fn, "port": port, "iface": iface})

		part_recs.append({"key": key, "name": mod, "net_shift": shift,
				"net_count": nl.net_count(), "dev_count": nl.dev_count()})
		shift += NET_STRIDE

	# ---- 6. 系统时钟：所有物品共用一个 clk 端口 ----
	# 时钟源是个真元件（DEV_SOURCE），但它的输出 net 在每条电路里都不同。
	# 做法：造一根大网表里的时钟 net，把每个寄存器的时钟脚都指向它，
	# 再让时钟源元件驱动它。这样导出器看到的就是「clk 源 → 各寄存器」，
	# 不会再抱怨「clk 没接任何电线」。
	var clk_dev: int = big.add_device(NETLIST.DEV_SOURCE, 0b0001, 0)
	big.set_role(clk_dev, NETLIST.ROLE_INPUT, big.add_label(CLK_PORT))
	var clk_net: int = _ensure_clk_net(big)
	big.set_pin(clk_dev, 0, clk_net)
	big.add_driver(big.net_id_to_index.get(clk_net, 0), clk_dev)
	port_of[CLK_PORT] = clk_net
	port_meta[CLK_PORT] = {"dir": "input", "keys": []}

	big.finalize()

	var ports: Dictionary = {}
	for nm in port_of:
		var meta: Dictionary = port_meta[nm]
		ports[nm] = {"dir": str(meta["dir"]), "net_id": int(port_of[nm]),
				"keys": (meta["keys"] as Array).duplicate()}

	out["netlist"] = big
	out["ports"] = ports
	out["bindings"] = bindings
	out["led_map"] = led_map
	out["links"] = links
	out["parts"] = part_recs
	out["conflicts"] = conflicts
	out["verilog"] = str(EMITTER.new().emit_netlist(big, MODULE_NAME))
	return out


# 某条电路在大网表里的 netId 偏移（= 它前面所有电路 net 数之和取整到 NET_STRIDE）
static func _shift_of(key: String, parts: Array) -> int:
	var sh: int = 0
	for p: Dictionary in parts:
		if str(p.get("key", "part")) == key:
			return sh
		var nl: SWNetlist = p.get("netlist", null)
		if nl != null and nl.dev_count() > 0:
			sh += NET_STRIDE
	return -1


# 合并后 netId → 该接口所在的 (key, 接口名)
static func _iface_index(bindings: Array, dir: String) -> Dictionary:
	var idx: Dictionary = {}
	for bg in bindings:
		if str(bg["dir"]) != dir:
			continue
		idx["%s|%s" % [str(bg["key"]), str(bg["iface"])]] = int(bg["net_id"])
	return idx


# 把位置关系算出来的连线真正落到大网表上。
#
# 关键：两个接口要连通，**不是**再拉一根线把它们绑在一起（Verilog 里没有
# 「连一下」这种语法），而是让接收方读到发送方那根 net 上 —— 即把接收方
# 输入 net 上的负载整体搬到发送方的输出 net 上，接收方那根线就此空掉。
# 空掉的 net 没有负载，导出器自然不会为它生成任何语句。
#
# ⚠ 这一步跑在 finalize() **之前**，CSR 表还不存在（net_load_offs 是空的），
#   所以负载一律按引脚现推：某元件的输入脚挂在 recv_nid 上，它就是负载。
static func _apply_links(big: SWNetlist, parts: Array, _port_of: Dictionary,
		_port_meta: Dictionary, bindings: Array, _led_map: Array) -> Dictionary:
	# link_by_position 给的是 {接收方key|接收方接口: {src_key, src_iface}}
	var links: Dictionary = link_by_position(parts)
	var conflicts: Array = []
	var applied: Dictionary = {}
	var ins: Dictionary = _iface_index(bindings, "input")
	var outs: Dictionary = _iface_index(bindings, "output")

	for spec in links.keys():
		var link: Dictionary = links[spec]
		var recv_nid: int = int(ins.get(str(spec), -1))
		var send_nid: int = int(outs.get("%s|%s" % [str(link["src_key"]), str(link["src_iface"])], -1))
		if recv_nid < 0 or send_nid < 0:
			continue
		if recv_nid == send_nid:
			applied[spec] = link["src_iface"]
			continue
		var dst_i: int = big.net_id_to_index.get(send_nid, -1)
		if dst_i < 0:
			conflicts.append("接线失败：%s 或 %s 不在大网表里" % [spec, link["src_iface"]])
			continue
		# 把挂在接收方那根线上的所有「输入脚」改指向发送方那根线，
		# 并把它们的元件登记成发送方那根线的负载。
		for d in big.dev_count():
			for slot in 4:
				if big.pin_net(d, slot) != recv_nid:
					continue
				# 只搬「读」的脚；驱动脚留在原处（驱动方不该被接线改掉）
				if (int(big.dev_out_mask[d]) >> slot) & 1 == 1:
					continue
				big.set_pin(d, slot, send_nid)
				big.add_load(dst_i, d)
		applied[spec] = link["src_iface"]
	return {"links": applied, "conflicts": conflicts}


# 大网表里的时钟 net。
#
# 所有物品共用同一个系统时钟，所以不能各用各的 clk —— 那样合并后会有
# N 个时钟源互相打架。做法：造一根专门的大网表时钟线，把所有寄存器的
# 时钟脚统一改指它，再让唯一的时钟源元件驱动它。
static func _ensure_clk_net(big: SWNetlist) -> int:
	# add_net 要求 netId 严格升序，得排在现有所有 net 之后
	var top: int = 0
	for ni in big.net_count():
		top = maxi(top, int(big.net_ids[ni]))
	var nid: int = top + 1
	big.add_net(nid)
	for d in big.dev_count():
		if int(big.dev_kind[d]) == NETLIST.DEV_REG:
			var c: int = int(big.dev_clk_net[d])
			if c >= 0 and c != nid:
				big.set_reg_pins(d, nid, int(big.dev_d_net[d]), int(big.dev_reset_net[d]))
	return nid


# 把小电路的驱动者/负载拷进大网表。
# 小电路若已 finalize（from_dict 出来的都 finalize 过），CSR 表就是权威来源；
# 否则按引脚推：源元件的输出脚驱动、其余元件所有接线的脚都算负载。
#
# dev_map 里值为 -1 表示该元件被位置接线吸收掉了（没拷进来），要跳过。
# rewired_root 是「接收方 netId → 发送方 netId」的链式解析表（按大网表 netId）。
static func _copy_edges(big: SWNetlist, nl: SWNetlist, dev_map: Dictionary, shift: int,
		rewired_root: Dictionary) -> void:
	var finalized: bool = nl.net_driver_offs.size() == nl.net_count() + 1
	for ni in nl.net_count():
		var big_ni: int = big.net_id_to_index.get(int(nl.net_ids[ni]) + shift, -1)
		if big_ni < 0:
			continue
		if finalized:
			var dc: int = nl.driver_count(ni)
			for k in dc:
				var dv: int = nl.driver_dev(ni, k)
				if dev_map.has(dv) and int(dev_map[dv]) >= 0:
					big.add_driver(big_ni, int(dev_map[dv]))
			var lo: int = int(nl.net_load_offs[ni])
			var hi: int = int(nl.net_load_offs[ni + 1])
			for k in range(lo, hi):
				var lv: int = int(nl.net_load_flat[k])
				if dev_map.has(lv) and int(dev_map[lv]) >= 0:
					big.add_load(big_ni, int(dev_map[lv]))
		else:
			var nid: int = int(nl.net_ids[ni])
			for d in nl.dev_count():
				var big_d: int = int(dev_map.get(d, -1))
				if big_d < 0:
					continue
				for slot in 4:
					if nl.pin_net(d, slot) != nid:
						continue
					var is_out: bool = (int(nl.dev_out_mask[d]) >> slot) & 1 == 1
					if is_out:
						big.add_driver(big_ni, big_d)
					else:
						big.add_load(big_ni, big_d)


# 给接口元件打角色 + 挂全局端口名（接口在合并后就是大模块的一个端口）
static func _retag(big: SWNetlist, dev: int, port: String, is_out: bool) -> void:
	if dev < 0 or dev >= big.dev_count():
		return
	big.set_role(dev, NETLIST.ROLE_OUTPUT if is_out else NETLIST.ROLE_INPUT, big.add_label(port))


# ==========================================================================
# 位置关系接线：谁接到谁
# ==========================================================================
# 合并不负责「信号怎么走」——它只负责把端口腾出来。真正把 A 的
# output_east_0 和东邻 B 的 input_west_0 接在一起的是这里：
# 返回 {接收方 key + "|" + 接收方接口名 : 发送方端口名}。
#
# parts 需要带 "pos"（格子坐标）和 "inputs"/"outputs"。
# 没有邻居可接的输入、或没人接的输出，原样保留成「外部端口」，
# 由运行层（led_out_* 分发 / 玩家操作）负责驱动或读取。
static func link_by_position(parts: Array) -> Dictionary:
	# 格子 → 该格上的物品 key
	var at: Dictionary = {}
	for p: Dictionary in parts:
		if not p.has("pos"):
			continue
		at[_pos_key(p["pos"])] = str(p.get("key", ""))

	# key → 该物品各方向的 output 接口
	var outs: Dictionary = {}
	for p: Dictionary in parts:
		if not p.has("pos"):
			continue
		var key: String = str(p.get("key", ""))
		var by_dir: Dictionary = {}
		for rec in p.get("outputs", []):
			if not (rec is Dictionary):
				continue
			var nm: String = str(rec.get("name", ""))
			var d: int = dir_of(nm)
			if d < 0:
				continue
			if not by_dir.has(d):
				by_dir[d] = []
			(by_dir[d] as Array).append(nm)
		outs[key] = by_dir

	var links: Dictionary = {}
	for p: Dictionary in parts:
		if not p.has("pos"):
			continue
		var key: String = str(p.get("key", ""))
		var pos: Vector2i = p["pos"]
		for rec in p.get("inputs", []):
			if not (rec is Dictionary):
				continue
			var nm: String = str(rec.get("name", ""))
			var d: int = dir_of(nm)
			if d < 0:
				continue
			# 这个输入口朝哪儿，发送方就在那个方向的邻格里
			var npos: Vector2i = pos + _step(d)
			var nkey: String = str(at.get(_pos_key(npos), ""))
			if nkey.is_empty():
				continue
			var peer_outs: Dictionary = outs.get(nkey, {})
			var want: int = opposite(d)
			var from: Array = peer_outs.get(want, [])
			if from.is_empty():
				continue
			# 同名优先（input_west_0 ↔ output_west_0），否则取第一个
			var pick: String = ""
			for cand in from:
				if _strip_prefix(str(cand)) == _strip_prefix(nm):
					pick = str(cand)
					break
			if pick.is_empty():
				pick = str(from[0])
			links[key + "|" + nm] = {"src_key": nkey, "src_iface": pick}
	return links


static func _step(dir: int) -> Vector2i:
	match dir:
		0: return Vector2i(0, -1)
		1: return Vector2i(1, 0)
		2: return Vector2i(0, 1)
		3: return Vector2i(-1, 0)
	return Vector2i.ZERO


static func _pos_key(p) -> String:
	var v: Vector2i = p
	return "%d,%d" % [v.x, v.y]


# input_west_0 / output_west_0 → west_0（比接口名时去掉方向前缀）
static func _strip_prefix(nm: String) -> String:
	if nm.begins_with("input_"):
		return nm.substr(6)
	if nm.begins_with("output_"):
		return nm.substr(7)
	return nm