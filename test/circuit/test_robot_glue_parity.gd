extends GutTest

# 组级高相位胶水（C++）vs GDScript 兜底：逐字对拍。
#
# 与 test_robot_bit_batch 的区别：那个用例走 grp.tick()（单次整拍），
# 这里走实体层实际用的 prepare / refresh_dir_masks / set_res_code / step_high
# 链路 —— flush 检测码、clk 两次填充、两次整拍、动作/方向转置、稳态簿记
# 全都要逐字一致（含多条子电路、扩容后的 words 变化）。
const GROUP := preload("res://domain/circuit/sim/sw_bit_batch_group.gd")
const SAVE_NAME := "机器人测试2"
const N: int = 24
const BEATS: int = 10


func make_group(force_gd: bool):
	var grp := GROUP.new()
	grp.force_gdscript_glue = force_gd
	grp.setup(SWCirManager.load_bundle(SAVE_NAME))
	grp.prepare(SWRobotActions.ACTION_NAMES, SWRobotActions.SIG_DIR_NAMES,
			SWRobotActions.RES_PORT_NAMES, SWRobotActions.DETECT_COUNT - 1)
	return grp


func compare_planes(gA, gB, phase: int) -> void:
	for si in gA.batches.size():
		var bA = gA.batches[si]
		var bB = gB.batches[si]
		for pair in [[bA.buf, bB.buf, "buf"], [bA.d_snap, bB.d_snap, "d_snap"],
				[bA.reg_q, bB.reg_q, "reg_q"], [bA.reg_clk, bB.reg_clk, "reg_clk"],
				[bA.reg_valid, bB.reg_valid, "reg_valid"], [bA._wsnap, bB._wsnap, "_wsnap"],
				[bA._wact, bB._wact, "_wact"], [bA._wdirty, bB._wdirty, "_wdirty"],
				[bA._wchg, bB._wchg, "_wchg"]]:
			var pA = pair[0]
			var pB = pair[1]
			if pA.size() != pB.size():
				assert_eq(pA.size(), pB.size(), "子电路 %d 第 %d 拍 %s 长度不一致" % [si, phase, pair[2]])
				return
			for o in pA.size():
				if pA[o] != pB[o]:
					assert_eq(pA[o], pB[o], "子电路 %d 第 %d 拍 %s[%d] 分叉" % [si, phase, pair[2], o])
					return
	for i in N:
		if gA.dir_mask_by_bit[i] != gB.dir_mask_by_bit[i]:
			assert_eq(gA.dir_mask_by_bit[i], gB.dir_mask_by_bit[i],
					"第 %d 台第 %d 拍方向位图不一致" % [i, phase])
			return
		if gA.act_mask_by_bit[i] != gB.act_mask_by_bit[i]:
			assert_eq(gA.act_mask_by_bit[i], gB.act_mask_by_bit[i],
					"第 %d 台第 %d 拍动作位图不一致" % [i, phase])
			return


func run_both(gA, gB, phases: int) -> void:
	var bb: int = SWRobotActions.DETECT_COUNT - 1
	for phase in phases:
		for i in N:
			# 每台不同的检测码，且每拍都变：res 平面、稳态脏标记都会真的被改写
			var code: int = (i * 37 + phase * 29) & 0xFF
			gA.set_res_code(i, code)
			gB.set_res_code(i, code)
		gA.refresh_dir_masks()
		gB.refresh_dir_masks()
		gA.step_high(bb)
		gB.step_high(bb)
		compare_planes(gA, gB, phase)


func test_glue_matches_gdscript() -> void:
	var gA = make_group(false)
	var gB = make_group(true)
	assert_true(gA.using_glue, "原生组级胶水没挂上（dll 没加载 / setup 被拒？）")
	assert_false(gB.using_glue, "兜底组不该挂原生胶水")
	for i in N:
		gA.alloc_bit()
		gB.alloc_bit()
	run_both(gA, gB, BEATS)
	assert_gt(gA.glue_hits, 0, "整组高相位没真正走 C++ 快路径")
	assert_gt(gA.glue_dir_hits, 0, "方向转置没真正走 C++ 快路径")
	assert_eq(gB.glue_hits, 0, "兜底组不该命中 C++ 快路径")


# 稳态跳过 + 扩容（words 从 1 变 4）之后：C++ 每拍从 buf 尺寸推 w，不该走叉
func test_glue_steady_and_grow() -> void:
	var gA = make_group(false)
	var gB = make_group(true)
	gA.set_steady_skip(true)
	gB.set_steady_skip(true)
	for i in N:
		gA.alloc_bit()
		gB.alloc_bit()
	run_both(gA, gB, 5)
	# 扩容不改接口表，C++ 侧靠 buf 尺寸自己认新字数
	gA.ensure_capacity(200)
	gB.ensure_capacity(200)
	assert_eq(gA.batches[0].words, gB.batches[0].words, "扩容后字数不一致")
	run_both(gA, gB, 5)
