extends GutTest

# 位平面批量求值 vs 逐台 SWCircuitBundle 对拍：
# 同一份 .swcir、N 台、每台输入序列不同（寄存器状态会分化），
# 每拍每台的输出位图必须完全一致 —— 这是批量路径的**正确性**底线。
const SAVE_NAME := "机器人测试2"
const N: int = 24
const BEATS: int = 12
# 新 class_name 在 headless 里没进 global class cache，统一走 preload
const GROUP := preload("res://circuit/sim/sw_bit_batch_group.gd")


func _all_names() -> Array:
	var names: Array = SWRobotActions.ACTION_NAMES.duplicate()
	names.append_array(SWRobotActions.SIG_DIR_NAMES)
	return names


func test_bitbatch_matches_bundle() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	assert_not_null(src, "电路没加载出来")

	var grp := GROUP.new()
	grp.setup(src)
	assert_eq(grp.subs.size(), 17, "子电路条数不对（存档换了？）")
	assert_true(grp.has_registers, "这份存档应当有寄存器子电路")

	var names: Array = _all_names()
	var ro: Dictionary = grp.resolve_outputs(names)
	var ri: Dictionary = grp.resolve_inputs(SWRobotActions.RES_PORT_NAMES)
	var clk_in: Dictionary = grp.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var in_flat: PackedInt32Array = ri["flat"]
	var in_offs: PackedInt32Array = ri["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]
	assert_gt(out_flat.size(), 0, "输出口没解析出来")
	assert_gt(in_flat.size(), 0, "detect_res 口没解析出来")
	assert_gt(clk_flat.size(), 0, "clk 口没解析出来")

	# 参考实现：每台一份独立 bundle（状态互不影响）
	var refs: Array = []
	for i in N:
		var b = SWCircuitManager.load_bundle(SAVE_NAME)
		assert_not_null(b, "第 %d 台的电路没加载出来" % i)
		refs.append(b)
		grp.alloc_bit()

	for phase in BEATS:
		# 每台给不同的 detect 码 + 不同的 clk 序列：寄存器状态会真正分化
		for i in N:
			var code: int = (i * 37 + phase * 11) & 0xFF
			grp.write_bits(in_flat, in_offs, i, code, SWRobotActions.DETECT_COUNT - 1)
			refs[i].write_input_bits(SWRobotActions.RES_PORT_NAMES, code,
					SWRobotActions.DETECT_COUNT - 1)

		# 一拍两次 tick：clk 先 0 后 1（与 step_beat_high 同序）
		for clk in [0, 1]:
			for i in N:
				# 奇数台在奇数拍不抬起 clk：让它们的寄存器停在别的状态
				var lv: int = clk
				if (i & 1) == 1 and (phase & 1) == 1:
					lv = 0
				grp.write_pair(clk_flat, i, lv)
				refs[i].set_input("clk", lv)
			grp.tick()
			for i in N:
				refs[i].tick_fast()

		for i in N:
			var exp: int = refs[i].read_output_bits(names)
			var got: int = grp.read_bits(out_flat, out_offs, i)
			assert_eq(got, exp, "第 %d 台第 %d 拍输出位图不一致（%s）" % [
					i, phase, names])


# 扩容不能丢寄存器状态：先跑几拍，再扩容，再继续跑，结果应与参考一致
func test_bitbatch_grow_keeps_state() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	var grp := GROUP.new()
	grp.setup(src)
	var names: Array = _all_names()
	var ro: Dictionary = grp.resolve_outputs(names)
	var clk_in: Dictionary = grp.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]

	var ref = SWCircuitManager.load_bundle(SAVE_NAME)
	grp.alloc_bit()

	# 第一阶段：跑 6 拍把寄存器推到某个状态
	for phase in 6:
		for clk in [0, 1]:
			grp.write_pair(clk_flat, 0, clk)
			ref.set_input("clk", clk)
			grp.tick()
			ref.tick_fast()

	# 扩容到 200 台（words 从 1 变 4）
	grp.ensure_capacity(200)
	assert_eq(grp.capacity, 200, "容量没扩上去")

	# 第二阶段：接着跑，老实例状态必须还在
	for phase in 6:
		for clk in [0, 1]:
			grp.write_pair(clk_flat, 0, clk)
			ref.set_input("clk", clk)
			grp.tick()
			ref.tick_fast()
		assert_eq(grp.read_bits(out_flat, out_offs, 0), ref.read_output_bits(names),
				"扩容后第 %d 拍输出漂了（寄存器状态没搬过去）" % phase)


# 删掉的槽位不能影响别人：清 bit 后其它实例输出不变
func test_bitbatch_clear_bit_isolated() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	var grp := GROUP.new()
	grp.setup(src)
	var names: Array = _all_names()
	var ro: Dictionary = grp.resolve_outputs(names)
	var clk_in: Dictionary = grp.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]

	var ref = SWCircuitManager.load_bundle(SAVE_NAME)
	grp.alloc_bit()
	grp.alloc_bit()

	for phase in 6:
		for clk in [0, 1]:
			for bit in 2:
				grp.write_pair(clk_flat, bit, clk)
			ref.set_input("clk", clk)
			grp.tick()
			ref.tick_fast()
	# 清掉 bit 1（模拟删机器人）
	grp.clear_bit(1)
	for phase in 6:
		for clk in [0, 1]:
			grp.write_pair(clk_flat, 0, clk)
			ref.set_input("clk", clk)
			grp.tick()
			ref.tick_fast()
		assert_eq(grp.read_bits(out_flat, out_offs, 0), ref.read_output_bits(names),
				"清掉空槽位后其它实例漂了（第 %d 拍）" % phase)


# 字级稳态跳过开启后，逐台对拍底线不变（与 test_bitbatch_matches_bundle 同序列）
func test_bitbatch_steady_skip_matches_bundle() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	assert_not_null(src, "电路没加载出来")
	var grp := GROUP.new()
	grp.setup(src)
	grp.set_steady_skip(true)

	var names: Array = _all_names()
	var ro: Dictionary = grp.resolve_outputs(names)
	var ri: Dictionary = grp.resolve_inputs(SWRobotActions.RES_PORT_NAMES)
	var clk_in: Dictionary = grp.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var in_flat: PackedInt32Array = ri["flat"]
	var in_offs: PackedInt32Array = ri["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]

	var refs: Array = []
	for i in N:
		var b = SWCircuitManager.load_bundle(SAVE_NAME)
		assert_not_null(b, "第 %d 台的电路没加载出来" % i)
		refs.append(b)
		grp.alloc_bit()

	for phase in BEATS:
		for i in N:
			var code: int = (i * 37 + phase * 11) & 0xFF
			grp.write_bits(in_flat, in_offs, i, code, SWRobotActions.DETECT_COUNT - 1)
			refs[i].write_input_bits(SWRobotActions.RES_PORT_NAMES, code,
					SWRobotActions.DETECT_COUNT - 1)
		for clk in [0, 1]:
			for i in N:
				var lv: int = clk
				if (i & 1) == 1 and (phase & 1) == 1:
					lv = 0
				grp.write_pair(clk_flat, i, lv)
				refs[i].set_input("clk", lv)
			grp.tick()
			for i in N:
				refs[i].tick_fast()
		for i in N:
			var exp: int = refs[i].read_output_bits(names)
			var got: int = grp.read_bits(out_flat, out_offs, i)
			assert_eq(got, exp, "steady_skip 第 %d 台第 %d 拍输出不一致" % [i, phase])


# 冻结→真的跳过→再激活：输入冻结后无寄存器子电路的字必须进入跳过态，
# 冻结期间输出仍与逐台参考一致；输入再变后必须立刻重新求值
func test_bitbatch_steady_skip_freeze_reactivate() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	var grp := GROUP.new()
	grp.setup(src)
	grp.set_steady_skip(true)
	var names: Array = _all_names()
	var ro: Dictionary = grp.resolve_outputs(names)
	var ri: Dictionary = grp.resolve_inputs(SWRobotActions.RES_PORT_NAMES)
	var clk_in: Dictionary = grp.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var in_flat: PackedInt32Array = ri["flat"]
	var in_offs: PackedInt32Array = ri["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]

	var refs: Array = []
	for i in N:
		refs.append(SWCircuitManager.load_bundle(SAVE_NAME))
		grp.alloc_bit()

	var code: int = 0x5A
	var skipped_seen: bool = false
	# 4 拍热身（码在变）+ 8 拍冻结 + 4 拍再变
	for phase in 16:
		if phase >= 4 and phase < 12:
			code = 0x5A
		else:
			code = (phase * 29 + 7) & 0xFF
		for i in N:
			grp.write_bits(in_flat, in_offs, i, code, SWRobotActions.DETECT_COUNT - 1)
			refs[i].write_input_bits(SWRobotActions.RES_PORT_NAMES, code,
					SWRobotActions.DETECT_COUNT - 1)
		for clk in [0, 1]:
			for i in N:
				grp.write_pair(clk_flat, i, clk)
				refs[i].set_input("clk", clk)
			grp.tick()
			for i in N:
				refs[i].tick_fast()
		for i in N:
			assert_eq(grp.read_bits(out_flat, out_offs, i), refs[i].read_output_bits(names),
					"冻结/再激活第 %d 台第 %d 拍输出漂了" % [i, phase])
		# 冻结段里必须真的有字被跳过（无寄存器子电路的字：输入不动+无 Q 可翻）
		if phase >= 5 and phase < 12:
			for bb in grp.batches:
				if bb.expr.reg_count() == 0 and bb.words > 0 and bb._wact[0] == 0:
					skipped_seen = true
	assert_true(skipped_seen, "冻结 8 拍后没有任何字进入跳过态（稳态判定没生效？）")


# 原生批量求值器 vs GDScript 兜底：同一份网表、同一输入序列，
# 每拍后整块 buf 逐字相等（C++ 移植的逐位底线，含稳态跳过的部分活跃字路径）
func test_bitbatch_native_matches_gdscript() -> void:
	var src = SWCircuitManager.load_bundle(SAVE_NAME)
	var gA := GROUP.new()
	gA.setup(src)
	var gB := GROUP.new()
	gB.setup(SWCircuitManager.load_bundle(SAVE_NAME))
	# B 组强制走 GDScript 兜底；A 组有原生就用原生（没有则本用例退化为自比，
	# 由下面的 assert 明示）
	var native_seen: bool = false
	for bb in gA.batches:
		if bb.using_native:
			native_seen = true
	for bb in gB.batches:
		bb._native = null
		bb.using_native = false
	gA.set_steady_skip(true)
	gB.set_steady_skip(true)

	var names: Array = _all_names()
	var ro: Dictionary = gA.resolve_outputs(names)
	var ri: Dictionary = gA.resolve_inputs(SWRobotActions.RES_PORT_NAMES)
	var clk_in: Dictionary = gA.resolve_inputs(["clk"])
	var out_flat: PackedInt32Array = ro["flat"]
	var out_offs: PackedInt32Array = ro["offs"]
	var in_flat: PackedInt32Array = ri["flat"]
	var in_offs: PackedInt32Array = ri["offs"]
	var clk_flat: PackedInt32Array = clk_in["flat"]
	for i in N:
		gA.alloc_bit()
		gB.alloc_bit()

	for phase in BEATS:
		for i in N:
			var code: int = (i * 37 + phase * 11) & 0xFF
			gA.write_bits(in_flat, in_offs, i, code, SWRobotActions.DETECT_COUNT - 1)
			gB.write_bits(in_flat, in_offs, i, code, SWRobotActions.DETECT_COUNT - 1)
		for clk in [0, 1]:
			for i in N:
				var lv: int = clk
				if (i & 1) == 1 and (phase & 1) == 1:
					lv = 0
				gA.write_pair(clk_flat, i, lv)
				gB.write_pair(clk_flat, i, lv)
			gA.tick()
			gB.tick()
		# 逐子电路整块 buf 比对（比只比输出口更严：中间 slot 也得分毫不差）
		for si in gA.batches.size():
			var bA = gA.batches[si]
			var bB = gB.batches[si]
			assert_eq(bA.buf.size(), bB.buf.size(), "buf 长度不一致")
			var bad: int = -1
			for o in bA.buf.size():
				if bA.buf[o] != bB.buf[o]:
					bad = o
					break
			assert_eq(bad, -1, "子电路 %d 第 %d 拍 buf 分叉（首个坏字 %d）" % [si, phase, bad])
			# 整拍下沉后寄存器平面与稳态簿记也由 C++ 写：同样逐字比
			for pair in [[bA.reg_q, bB.reg_q, "reg_q"], [bA.reg_clk, bB.reg_clk, "reg_clk"],
					[bA.reg_valid, bB.reg_valid, "reg_valid"], [bA.d_snap, bB.d_snap, "d_snap"],
					[bA._wact, bB._wact, "_wact"]]:
				var pA = pair[0]
				var pB = pair[1]
				var bad2: int = -1
				for o in pA.size():
					if pA[o] != pB[o]:
						bad2 = o
						break
				assert_eq(bad2, -1, "子电路 %d 第 %d 拍 %s 分叉（首个坏字 %d）" % [si, phase, pair[2], bad2])
	assert_true(native_seen, "原生求值器没挂上（dll 没加载？本用例没验到 C++ 路径）")
