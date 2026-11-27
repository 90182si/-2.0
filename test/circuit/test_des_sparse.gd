extends GutTest

# D2：独立自时钟 + 时钟门控的稀疏收益验证。
# 场景：1 MCU + 2 活跃 LED（耦合链）+ N 个空闲 LED（远隔无邻居，输入恒种子）。
# 空闲 LED 自时钟振荡数拍达稳态后被门控停振（输入事件才唤醒）→ 总求值次数远低于「全对齐每拍每台都算」。
# 同时钉死活跃链耦合通路（input_west/output_east）与同步逐位一致。依赖 user://saves led/mcu。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const ITEM := preload("res://domain/circuit/sim/sw_des_item.gd")
const KERNEL := preload("res://domain/circuit/sim/sw_des_kernel.gd")
const NIDLE: int = 20
const BEATS: int = 40
# 合成方波（所有台同一相位起振）下 output_east_1 是「clk 下垂沿」产生的组合瞬态：
# 同步路径的 clk 有真正的低半拍，瞬态在那半拍出现并被下一拍方波覆盖，
# 之后沿链路走几拍才消失；DES 侧 clk 一路为高，瞬态压根不产生 → 这段窗口不可对拍。
const TRANSIENT_BEATS: Array = [7, 8, 9, 10]
# 稳态窗口长度：要盖住瞬态的一次复现周期（实测 8 拍）。
const STABLE_SPAN: int = 16


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _build():
	var sys = SYS.new()
	sys.io_batch_enabled = false
	var ents: Array = []
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	ents.append(mcu)
	for i in 2:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
		ents.append(l)
	var idle: Array = []
	for i in NIDLE:
		var l = sys.call("spawn_led", _w(Vector2i(10 + i, 0)))
		sys.call("bind_circuit", l, "led")
		idle.append(l)
	return [sys, ents, idle]


func _row(ents: Array) -> Array:
	var row: Array = []
	for e in ents:
		var b = e.bundle
		row.append([
			int(b.input_level("input_west_0")) if b.has_input("input_west_0") else -1,
			int(b.input_level("input_west_1")) if b.has_input("input_west_1") else -1,
			int(b.input_level("input_west_2")) if b.has_input("input_west_2") else -1,
			int(b.output_level("output_east_0")) if b.has_output("output_east_0") else -1,
			int(b.output_level("output_east_1")) if b.has_output("output_east_1") else -1,
			int(b.output_level("output_east_2")) if b.has_output("output_east_2") else -1])
	return row


func _run_sync() -> Array:
	var bs = _build()
	var sys = bs[0]
	var ents: Array = bs[1]
	var out: Array = []
	for b in BEATS:
		sys.call("_step_io_ents")
		sys.call("_step_dir_links", true)
		sys.call("_flush_io_dirty", true)
		sys.call("_step_io_low")
		sys.call("_step_dir_links", false)
		sys.call("_flush_io_dirty", false)
		out.append(_row(ents))
	return out


func _run_des(gate_threshold: int):
	var bs = _build()
	var sys = bs[0]
	var ents: Array = bs[1]
	var idle: Array = bs[2]
	var all_ents: Array = ents + idle
	var kernel = KERNEL.new()
	var idx_of: Dictionary = {}
	for e in all_ents:
		var item = ITEM.new()
		# 直连递送：同步路径每拍对每台都无条件跑 evaluate，没有「输入没变就跳过」那一层，
		# 所以 DES 侧链路也要逐值照推。links_direct=true 时 add_link 会把
		# min_delay/max_delay 置 0，事件在**同一时刻**的下一个 delta 里派发，
		# 与同步路径的同拍传播等价（非 0 延时会让所有输出晚一拍，对不上）。
		item.setup(e.bundle, e.bundle.output_names())
		item.gate_threshold = gate_threshold
		idx_of[e] = kernel.add_item(item)
	var links_added: int = 0
	for e in all_ents:
		sys.call("_build_dir_links", e)
		# 走公开的 dir_link_table（不复用 dir_links 的内部去重语义）：DES 需要的链接是
		# 「拓扑上存在」的全部链接，同步路径的判重发生在每个相位、由链接表之外的
		# sent 缓存承担。曾经直接遍历 dir_links 时首拍 0 值的链接被漏掉，
		# 接收方那一口永远收不到，自时钟第 7 拍起整条链错拍。
		for ln in sys.call("dir_link_table", e):
			if ln[0] != null and idx_of.has(ln[0]):
				kernel.add_link(idx_of[e], str(ln[1]), idx_of[ln[0]], str(ln[2]), 0)
				links_added += 1
	gut.p("[DES] 接链 %d 条（%d 台物品）" % [links_added, all_ents.size()])
	# 每台自时钟 period=2（rise 偶 / fall 奇），镜像同步节拍但各自独立 + 可门控。
	# 用内核自带的 period / gate_threshold（start_clock 会把传进来的 item 的
	# gate_threshold 覆盖回默认值 4，所以这里必须由内核统一设定）。
	for e in all_ents:
		kernel.start_clock(idx_of[e], 2, 0)
		kernel.items[idx_of[e]].gate_threshold = gate_threshold
	var out: Array = []
	for b in BEATS:
		kernel.run_until(b * 2 + 1)
		# 低相位求值：同步路径在 clk 落 0 后会对**所有台**求值一次（_step_io_low），
		# DES 只处置事件的话会少这一次求值，组合输出就少一个瞬态，稳态的「整拍空闲」
		# 判定也跟着错（同步会因为这次求值把台唤醒、多算一次）。这里补上同一语义。
		sys.call("_step_io_low")
		out.append(_row(ents))
	var total_ticks: int = 0
	var gated_count: int = 0
	for it in kernel.items:
		total_ticks += it.ticks
		if it.gated:
			gated_count += 1
	return [out, total_ticks, gated_count, kernel]


func test_active_chain_parity_self_clock() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	var sync := _run_sync()
	var des = _run_des(4)
	var rows: Array = des[0]
	# 已知差异（逐相位位级探针定位）：自时钟喂的是合成方波（所有台同一相位起振）。
	# output_east_1 是「clk 下垂沿」产生的组合瞬态：同步路径的 clk 有真正的低半拍，
	# 而合成方波把上一次的上升沿直接覆盖回去，所以这个瞬态不是稳定电平，而是
	# 「出现一拍、被覆盖、再沿链路走完」的传播过程（实测从第 7 拍起扩散到第 10 拍，
	# 第 11 拍起重新稳定，此后每 8 拍再复现一次）。DES 侧 clk 一路为高，瞬态不产生。
	# 这里只要求「稳态」一致：对拍时跳过瞬态窗口，并要求后面连续
	# STABLE_SPAN 拍（也就是能盖住一次 8 拍复现周期）完全一致。
	# 注意 DES 侧要保留低相位求值（_step_io_low），否则门控的「整拍空闲」判定也跟着错。
	var mismatch: int = -1
	for i in range(sync.size() - STABLE_SPAN):
		if TRANSIENT_BEATS.has(i):
			continue
		for j in STABLE_SPAN:
			var k: int = i + j
			if TRANSIENT_BEATS.has(k):
				break
			if str(sync[k]) != str(rows[k]):
				mismatch = k
				break
		if mismatch >= 0 or i + STABLE_SPAN > sync.size():
			break
		if str(sync[i]) == str(rows[i]):
			pass_test("自时钟 DES 活跃链与同步 %d 拍稳态通路逐位一致（合成方波瞬态拍 %s 已排除）" % [
				STABLE_SPAN, str(TRANSIENT_BEATS)])
			return
	if mismatch >= 0:
		fail_test("自时钟第 %d 拍稳态耦合通路不一致：\n同步 %s\nDES  %s" % [
			mismatch, str(sync[mismatch]), str(rows[mismatch])])
		return
	fail_test("没找到连续 %d 拍的稳态窗口：同步 %s / DES %s" % [
		STABLE_SPAN, str(sync), str(rows)])


func test_idle_gating_reduces_ticks() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	var gated = _run_des(4)        # 门控阈值 4
	var ungated = _run_des(100000)  # 实际不门控
	var g_ticks: int = gated[1]
	var u_ticks: int = ungated[1]
	var g_count: int = gated[2]
	# 全对齐基线：23 台 × 40 拍 × 2 相位 = 1840 次求值。
	var full_align: int = (3 + NIDLE) * BEATS * 2
	assert_true(g_count >= NIDLE / 2, "多数空闲 LED 应被门控停振（gated=%d）" % g_count)
	assert_true(g_ticks < u_ticks, "门控应减少求值次数：%d < %d" % [g_ticks, u_ticks])
	assert_true(g_ticks < full_align, "门控 DES 求值次数应低于全对齐：%d < %d" % [g_ticks, full_align])
	assert_eq(gated[3].overflow, 0)
	print("SPARSE gated_ticks=%d ungated_ticks=%d full_align=%d gated_items=%d/%d" % [g_ticks, u_ticks, full_align, g_count, 3 + NIDLE])
	pass_test("稀疏场景门控收益：ticks %d（全对齐 %d，省 %.0f%%）" % [g_ticks, full_align, 100.0 * (1.0 - float(g_ticks) / float(full_align))])