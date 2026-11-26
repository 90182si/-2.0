extends GutTest
# 回归：加载带 clk 输入接口的存档后，电线颜色要跟着方波翻。
# 口径：电线最终色 = palette[level]，level 来自信号纹理里该 net 的槽位像素；
# 所以「电线跟不跟」直接看 net.curSignal 与纹理像素是否随 clk 翻转。
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix test_clk_wire_after_load -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const SESSION := preload("res://core/manager/sw_session.gd")
const GRID: Vector2i = SwDefine.GRID_SIZE

func _save_data() -> Dictionary:
	return {"builds": [
		{"pos": {"x": 0, "y": 2 * GRID.y}, "def": "输入接口", "rot": 0,
				"state": {"io_name": "clk"}},
		{"pos": {"x": 0, "y": GRID.y}, "def": "电线A", "rot": 0},
		{"pos": {"x": 0, "y": 0}, "def": "输出接口", "rot": 2,
				"state": {"io_name": "move"}},
	]}

func _boot() -> Array:
	SESSION.reset()
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	harness.build_layer.load_save_data(_save_data())
	await get_tree().process_frame
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	harness.force_load_all_chunks()
	harness.flush_draw_queue()
	return [harness, sys]

# 拨到「该翻了」再等几帧：让系统自己的 tick 完成 翻转+求值+纹理刷新
func _flip(sys) -> void:
	sys._io_last_usec = Time.get_ticks_usec() - sys.IO_HALF_USEC
	for i in 3:
		await get_tree().process_frame

# 所有 net 的 [curSignal, 纹理像素] 快照
func _snapshot(sys) -> Dictionary:
	var out: Dictionary = {}
	var tex = SWSignalTexture.instance
	var arr: Array = sys.circuit_control._netById
	for id in range(arr.size()):
		var net = arr[id]
		if net == null:
			continue
		var px: float = -1.0
		if tex != null:
			px = tex.image.get_pixel(id % SWSignalTexture.TEX_COLS, id / SWSignalTexture.TEX_COLS).r
		out[int(id)] = [int(net.curSignal), px]
	return out

func _toggles(seq: Array) -> int:
	var n: int = 0
	for i in range(1, seq.size()):
		if seq[i] != seq[i - 1]:
			n += 1
	return n

func test_wire_color_follows_clk_before_and_after_load() -> void:
	var r = await _boot()
	var harness = r[0]
	var sys: SWBuildLayerSystem = r[1]
	var in_build: SWBuildItemDefine = harness.get_build(Vector2i(0, 2 * GRID.y))
	assert_not_null(in_build)
	assert_eq(sys.io_input_arr.size(), 1, "clk 口要登记")

	# 阶段 A：初次加载后连翻 4 次
	var seq_sig: Array = []
	var seq_px: Array = []
	var levels: Array = []
	for i in 4:
		await _flip(sys)
		var snap: Dictionary = _snapshot(sys)
		levels.append(int(in_build.level))
		var keys: Array = snap.keys()
		keys.sort()
		var line: String = "A%d lv=%d" % [i, int(in_build.level)]
		for k in keys:
			line += " net%d=%s" % [k, str(snap[k])]
			if i == 0:
				seq_sig.append(snap[k][0])
				seq_px.append(snap[k][1])
			else:
				# 只追第一个 net（电线所在网）；多 net 时逐 net 记
				pass
		gut.p(line)
	# 逐 net 统计翻转：重跑采样序列太贵，改用每 net 的历史
	# （上面只记了首帧，这里补：直接再翻 4 次并逐 net 累积）
	var hist: Dictionary = {}
	for i in 4:
		await _flip(sys)
		var snap: Dictionary = _snapshot(sys)
		for k in snap:
			if not hist.has(k):
				hist[k] = []
			hist[k].append(snap[k])
	var tog_sig: int = 0
	var tog_px: int = 0
	for k in hist:
		var s: Array = []
		var p: Array = []
		for v in hist[k]:
			s.append(v[0])
			p.append(v[1])
		tog_sig = maxi(tog_sig, _toggles(s))
		tog_px = maxi(tog_px, _toggles(p))
		gut.p("A hist net%d sig=%s px=%s" % [k, str(s), str(p)])
	assert_gt(tog_sig, 0, "初载后 net 电平要随 clk 翻")
	assert_gt(tog_px, 0, "初载后信号纹理（电线颜色来源）要随 clk 翻")

	# 阶段 B：模拟玩家「加载存档」——同一份数据再读一次
	harness.build_layer.load_save_data(_save_data())
	await get_tree().process_frame
	harness.force_load_all_chunks()
	harness.flush_draw_queue()
	in_build = harness.get_build(Vector2i(0, 2 * GRID.y))
	assert_eq(sys.io_input_arr.size(), 1, "读档后 clk 口仍要登记")
	assert_eq(str(in_build.get("io_name")), "clk", "读档后名字要还原")
	var hist2: Dictionary = {}
	var lv2: Array = []
	for i in 4:
		await _flip(sys)
		lv2.append(int(in_build.level))
		var snap: Dictionary = _snapshot(sys)
		for k in snap:
			if not hist2.has(k):
				hist2[k] = []
			hist2[k].append(snap[k])
	var tog_sig2: int = 0
	var tog_px2: int = 0
	for k in hist2:
		var s: Array = []
		var p: Array = []
		for v in hist2[k]:
			s.append(v[0])
			p.append(v[1])
		tog_sig2 = maxi(tog_sig2, _toggles(s))
		tog_px2 = maxi(tog_px2, _toggles(p))
		gut.p("B hist net%d sig=%s px=%s" % [k, str(s), str(p)])
	gut.p("B levels=%s" % str(lv2))
	assert_gt(tog_sig2, 0, "读档后 net 电平要随 clk 翻（电线颜色的仿真侧）")
	assert_gt(tog_px2, 0, "读档后信号纹理要随 clk 翻（电线颜色的渲染侧）")

# 回归（真实读档走分帧 async）：分帧让帧期间区块可能先烘实例块，那时电路还没重建，
# 电线端子的 net 引用会烘成 null（net_id=-1）；电路重建后若不失效渲染缓存，
# 电线就永远采样「无 net」⇒ 颜色静止，而帧槽/自采样槽每拍重写照常闪。
# 这里用 on_progress 回调在「建筑建完、电路未重建」的窗口强制烘一次区块，确定性复现。
func test_wire_instance_net_slot_after_async_load() -> void:
	SESSION.reset()
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var flag: Dictionary = {"baked": false}
	await harness.layer_manager.buildSystem.load_save_data_async(_save_data(), func(_p: float, _t: String) -> void:
		if not flag["baked"] and _t == "整理网络":
			flag["baked"] = true
			harness.force_load_all_chunks()
			harness.flush_draw_queue()
			var w = harness.get_build(Vector2i(0, GRID.y))
			if w != null:
				var b: PackedFloat32Array = w.getRenderableCompoent().getInstanceBlock(
						float(w.buildAxisPos.x), float(w.buildAxisPos.y),
						float(GRID.x), float(GRID.y), w.buildState.mask_color)
				var s: Array = []
				for i in range(0, b.size(), 16):
					s.append(int(b[i + 13]))
				gut.p("mid-load wire slots=%s" % str(s)))
	await get_tree().process_frame
	harness.force_load_all_chunks()
	harness.flush_draw_queue()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var wire: SWBuildItemDefine = harness.get_build(Vector2i(0, GRID.y))
	assert_not_null(wire)
	var cir = wire.getCircuitCompoent()
	var live_id: int = -1
	for d in 4:
		var n = cir.pinNetMap.get(d, null)
		if n != null:
			live_id = n.netId
	assert_gt(live_id, -1, "重建后电线端子要挂 net")
	var rend = wire.getRenderableCompoent()
	var block: PackedFloat32Array = rend.getInstanceBlock(
			float(wire.buildAxisPos.x), float(wire.buildAxisPos.y),
			float(GRID.x), float(GRID.y), wire.buildState.mask_color)
	var slots: Array = []
	for i in range(0, block.size(), 16):
		slots.append(int(block[i + 13]))
	gut.p("wire instance net_id slots=%s live=%d" % [str(slots), live_id])
	assert_true(slots.has(live_id), "电线实例槽位要等于重建后的 netId（分帧先烘会烘成 -1 且不失效）")
	var hist: Dictionary = {}
	for i in 4:
		await _flip(sys)
		var snap: Dictionary = _snapshot(sys)
		for k in snap:
			if not hist.has(k):
				hist[k] = []
			hist[k].append(snap[k][1])
	var tog: int = 0
	for k in hist:
		tog = maxi(tog, _toggles(hist[k]))
	assert_gt(tog, 0, "async 读档后信号纹理要随 clk 翻")

# 玩家真实存档（user://saves/0-2_3次循环电路）：async 读档 + 重建窗口内先烘，
# 电线实例槽位必须等于重建后的 netId，且 clk 方波要能翻到信号纹理。
func test_real_save_wires_follow_clk() -> void:
	var data: Dictionary = SWSaveManager.load_builds("0-2_3次循环电路")
	if data.is_empty():
		gut.p("存档不存在，跳过")
		return
	SESSION.reset()
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var flag: Dictionary = {"baked": false}
	await harness.layer_manager.buildSystem.load_save_data_async(data, func(_p: float, _t: String) -> void:
		if not flag["baked"] and _t == "整理网络":
			flag["baked"] = true
			harness.force_load_all_chunks()
			harness.flush_draw_queue())
	await get_tree().process_frame
	harness.force_load_all_chunks()
	harness.flush_draw_queue()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	assert_gt(sys.io_input_arr.size(), 0, "存档里要有 clk 输入口")
	var stale: int = 0
	var checked: int = 0
	for build in sys.build_manager.getAllBuilds():
		if build.buildDefine.circuit_component_type != SwDefine.CircuitComponentType.WIRE:
			continue
		var cir = build.getCircuitCompoent()
		var live: int = -1
		for d in 4:
			var n = cir.pinNetMap.get(d, null)
			if n != null:
				live = n.netId
		if live < 0:
			continue
		checked += 1
		if checked > 60:
			break
		var block: PackedFloat32Array = build.getRenderableCompoent().getInstanceBlock(
				float(build.buildAxisPos.x), float(build.buildAxisPos.y),
				float(GRID.x), float(GRID.y), build.buildState.mask_color)
		var ok: bool = false
		for i in range(0, block.size(), 16):
			if int(block[i + 13]) == live:
				ok = true
		if not ok:
			stale += 1
	gut.p("real save wires checked=%d stale=%d" % [checked, stale])
	assert_eq(stale, 0, "真实存档读档后电线实例槽位不能停在 -1/旧 net")
	var hist: Dictionary = {}
	var lv: Array = []
	var clk = null
	for b in sys.io_input_arr.keys():
		if str(b.get("io_name")) == "clk":
			clk = b
			break
	assert_not_null(clk, "存档里要有名为 clk 的输入口")
	# 读档当期：全部已登记 net 的纹理电平必须等于 curSignal（含不进编译 prog 的纯连线岛）
	var mism := 0
	for nid in sys.circuit_control._netById.size():
		var nt = sys.circuit_control._netById[nid]
		if nt == null or nt.netId < 0:
			continue
		var want: float = 1.0 if nt.curSignal == SwDefine.CircuitSignal.HIGH else 0.0
		var got: float = SWSignalTexture.instance.image.get_pixel(
				nid % SWSignalTexture.TEX_COLS, nid / SWSignalTexture.TEX_COLS).r
		if not is_equal_approx(got, want):
			mism += 1
	assert_eq(mism, 0, "读档后信号纹理要与全部 net 当期电平一致")
	for i in 4:
		await _flip(sys)
		lv.append(int(clk.get("level")))
		var snap: Dictionary = _snapshot(sys)
		for k in snap:
			if not hist.has(k):
				hist[k] = []
			hist[k].append(snap[k])
	gut.p("real save clk io=%s levels=%s nets=%d cull_skip=%d cull_state=%d" % [
			str(clk.get("io_name")), str(lv), hist.size(),
			sys.circuit_control.dbg_cull_skipped, sys.circuit_control.dbg_cull_stateful])
	var tog: int = 0
	var shown: int = 0
	for k in hist:
		var s: Array = []
		var p: Array = []
		for v in hist[k]:
			s.append(v[0])
			p.append(v[1])
		tog = maxi(tog, _toggles(p))
		if shown < 6:
			shown += 1
			gut.p("real net%d sig=%s px=%s" % [k, str(s), str(p)])
	assert_gt(tog, 0, "真实存档读档后信号纹理要随 clk 翻")
