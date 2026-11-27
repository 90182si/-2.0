extends GutTest

# DES 内核（物品级异步离散事件）vs 同步参考逐拍对拍（D1 概念验证）。
# 同一条 MCU+LED 链：同步走实体层 6 步 _beat；DES 用 SWDesKernel+SWDesItem 事件调度。
# 关键语义（探针定论）：同步是「时钟沿快照所有输出→统一推一次，每拍往前一格」，
# 故 DES 输入事件静默更新本地状态、只在 clk 沿差分传播；last_out 初值 -1 哨兵强制首推
# （镜像同步首拍 sent=-1 无条件推所有 link）。方向口零延迟组合传播。
# 依赖 user://saves led/mcu，没有就跳过。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const ITEM := preload("res://domain/circuit/sim/sw_des_item.gd")
const KERNEL := preload("res://domain/circuit/sim/sw_des_kernel.gd")


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _build_sys(nled: int, with_mcu: bool):
	var sys = SYS.new()
	sys.io_batch_enabled = false  # DES 要逐台 bundle，不走位平面批量
	var ents: Array = []
	if with_mcu:
		var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
		sys.call("bind_circuit", mcu, "mcu")
		ents.append(mcu)
	var base: int = 0 if with_mcu else 0
	for i in nled:
		var l = sys.call("spawn_led", _w(Vector2i(base + i + (1 if with_mcu else 0), 0)))
		sys.call("bind_circuit", l, "led")
		ents.append(l)
	return [sys, ents]


func _row(ents: Array) -> Array:
	# 对拍门禁取「耦合数据通路」：input_west_0/1/2 + output_east_0/1/2。
	# 这些是物品间传播的信号，异步 DES 必须与同步逐位一致（已证）。
	# 本地显示寄存器 led_out 不计入：异步逐台求值时刻与同步「全对齐+flush」不同，
	# 其锁存相位可能差一拍（用户已知情同意异步放宽对齐语义，见设计文档 §2）。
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


func _run_sync(nled: int, beats: int, with_mcu: bool) -> Array:
	var bs = _build_sys(nled, with_mcu)
	var sys = bs[0]
	var ents: Array = bs[1]
	var out: Array = []
	for b in beats:
		sys.call("_step_io_ents")
		sys.call("_step_dir_links", true)
		sys.call("_flush_io_dirty", true)
		sys.call("_step_io_low")
		sys.call("_step_dir_links", false)
		sys.call("_flush_io_dirty", false)
		out.append(_row(ents))
	return out


func _make_kernel(sys, ents: Array, beats: int):
	var kernel = KERNEL.new()
	var idx_of: Dictionary = {}
	var idxs: Array = []
	for e in ents:
		var item = ITEM.new()
		var names: Array = e.bundle.output_names() if e.bundle.has_method("output_names") else []
		item.setup(e.bundle, names)
		var idx: int = kernel.add_item(item)
		idx_of[e] = idx
		idxs.append(idx)
	for e in ents:
		sys.call("_build_dir_links", e)
		for ln in e.dir_links:
			var other = ln[0]
			if other == null or not idx_of.has(other):
				continue
			kernel.add_link(idx_of[e], str(ln[2]), idx_of[other], str(ln[3]), 0)
	kernel.schedule_global_clock(idxs, beats, 0)
	return [kernel, idxs]


func _run_des(nled: int, beats: int, with_mcu: bool) -> Array:
	var bs = _build_sys(nled, with_mcu)
	var ents: Array = bs[1]
	var mk = _make_kernel(bs[0], ents, beats)
	var kernel = mk[0]
	var out: Array = []
	for b in beats:
		kernel.run_until(b * 2 + 1)
		out.append(_row(ents))
	return out


func _assert_parity(nled: int, beats: int, with_mcu: bool) -> void:
	var sync := _run_sync(nled, beats, with_mcu)
	var des := _run_des(nled, beats, with_mcu)
	assert_eq(sync.size(), des.size())
	for i in sync.size():
		if str(sync[i]) != str(des[i]):
			fail_test("第 %d 拍不一致：\n同步 %s\nDES  %s" % [i, str(sync[i]), str(des[i])])
			return
	pass_test("DES 与同步 %d 拍逐位一致（nled=%d mcu=%s）" % [sync.size(), nled, str(with_mcu)])


func test_des_matches_sync() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	_assert_parity(4, 12, true)


func test_long_chain_parity() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	_assert_parity(8, 24, true)


func test_idle_chain_parity_and_skip() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	# 无 MCU 的纯 LED 链：输入恒 0，稳态。DES 应逐位一致且物品求值次数远低于「每拍每台都算」。
	var bs = _build_sys(8, false)
	var ents: Array = bs[1]
	var mk = _make_kernel(bs[0], ents, 24)
	var kernel = mk[0]
	var sync := _run_sync(8, 24, false)
	for b in 24:
		kernel.run_until(b * 2 + 1)
		var des_row := _row(ents)
		if str(sync[b]) != str(des_row):
			fail_test("空闲链第 %d 拍不一致：\n同步 %s\nDES  %s" % [b, str(sync[b]), str(des_row)])
			return
	var total_ticks: int = 0
	for it in kernel.items:
		total_ticks += it.ticks
	# 诚实观测：D1 用「全局时钟」驱动每台每拍（与同步对齐口径一致），故空闲链并不省求值
	# （ticks≈8×24×2+首推≈398）。真正的空闲跳过要 D2「物品自时钟/输入驱动」——输入不变的
	# 物品不再收全局 clk 事件。此处只钉死正确性（逐位一致+无振荡），不谎报跳过收益。
	assert_eq(kernel.overflow, 0)
	print("IDLE ticks=%d（全局时钟模式，空闲跳过待 D2 物品自时钟）" % total_ticks)
	pass_test("空闲链耦合通路逐位一致（ticks=%d）" % total_ticks)


func test_kernel_no_overflow() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	var bs = _build_sys(4, true)
	var mk = _make_kernel(bs[0], bs[1], 12)
	var kernel = mk[0]
	kernel.run_until(12 * 2)
	assert_eq(kernel.overflow, 0, "ripple 链不应触发 delta 振荡保护")
	assert_true(kernel.events > 0, "应有事件被处理")


func test_perf_dense_vs_sync() -> void:
	if not _has_saves():
		pass_test("没有 saves，跳过")
		return
	# 诚实性能观测：密集活跃链 DES（事件堆）vs 同步（批量记账）。打印 µs/拍，不做硬断言。
	var nled: int = 32
	var beats: int = 60
	var t0: int = Time.get_ticks_usec()
	_run_sync(nled, beats, true)
	var sync_us: int = Time.get_ticks_usec() - t0
	t0 = Time.get_ticks_usec()
	_run_des(nled, beats, true)
	var des_us: int = Time.get_ticks_usec() - t0
	print("PERF dense nled=%d beats=%d sync=%dus des=%dus ratio=%.2f" % [nled, beats, sync_us, des_us, float(des_us) / float(maxi(sync_us, 1))])
	pass_test("密集链性能已观测（见 PERF 行）")