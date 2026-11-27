extends GutTest

# 逐台检测码批量下沉（C++）vs GDScript 内联检测：整场景逐拍对拍。
# 占格表里既有机器人也有箱子，方向位图会随电路输出变化，所以 8 位码的
# 方向段与物品段都能被覆盖到；不只是比动作位图，连 codes / buf / 寄存器都逐字比。
const ENTITY_SYSTEM := preload("res://domain/entity/sw_entity_layer_system.gd")
const SAVE_NAME := "机器人测试2"
const PAD: int = 128
const BEATS: int = 12


func _w(cell: Vector2i) -> Vector2i:
	return cell * SwDefine.GRID_SIZE


func make_sys(gd_only: bool):
	var sys = ENTITY_SYSTEM.new()
	if gd_only:
		sys.force_gdscript_detect = true
	else:
		# 原生批量检测默认关闭（实测略慢），这里显式打开以覆盖这条路径
		sys.use_native_detect = true
		sys._init_detector()
	for i in PAD:
		var cell := Vector2i(1000 + (i % 20) * 4, 1000 + (i / 20) * 4)
		var r = sys.spawn_robot(_w(cell), i % 4)
		if r != null:
			sys.bind_circuit(r, SAVE_NAME)
	# 部分台的 8 个邻域全摆上箱子：不管电路这拍选哪个方向都会读到非空物品，
	# 物品码（ITEM_ROBOT / ITEM_BOX）两条分支都能被覆盖
	var dirs: Array[Vector2i] = [
		Vector2i(0, -1), Vector2i(1, -1), Vector2i(1, 0), Vector2i(1, 1),
		Vector2i(0, 1), Vector2i(-1, 1), Vector2i(-1, 0), Vector2i(-1, -1),
	]
	for i in range(0, PAD, 7):
		var cell := Vector2i(1000 + (i % 20) * 4, 1000 + (i / 20) * 4)
		for d in dirs:
			sys.spawn_box(_w(cell + d))
	return sys


func cmp_sys(a, b, phase: int) -> bool:
	var ga: Array = a.get("_groups").values()
	var gb: Array = b.get("_groups").values()
	if ga.size() != gb.size():
		assert_eq(ga.size(), gb.size(), "第 %d 拍组数不一致" % phase)
		return false
	for gi in ga.size():
		var x = ga[gi]
		var y = gb[gi]
		for pair in [[x._codes, y._codes, "_codes"],
				[x.dir_mask_by_bit, y.dir_mask_by_bit, "dir_mask_by_bit"],
				[x.act_mask_by_bit, y.act_mask_by_bit, "act_mask_by_bit"]]:
			if pair[0].size() != pair[1].size():
				assert_eq(pair[0].size(), pair[1].size(), "第 %d 拍 %s 长度不一致" % [phase, pair[2]])
				return false
			for k in pair[0].size():
				if pair[0][k] != pair[1][k]:
					assert_eq(pair[0][k], pair[1][k], "第 %d 拍 %s[%d] 分叉" % [phase, pair[2], k])
					return false
		for si in x.batches.size():
			var ba = x.batches[si]
			var bb = y.batches[si]
			if ba.buf.size() != bb.buf.size():
				assert_eq(ba.buf.size(), bb.buf.size(), "第 %d 拍 buf 长度不一致" % phase)
				return false
			for k in ba.buf.size():
				if ba.buf[k] != bb.buf[k]:
					assert_eq(ba.buf[k], bb.buf[k], "第 %d 拍子电路 %d buf[%d] 分叉" % [phase, si, k])
					return false
	var ea: Array = a.get("_entities")
	var eb: Array = b.get("_entities")
	if ea.size() != eb.size():
		assert_eq(ea.size(), eb.size(), "第 %d 拍实体数不一致" % phase)
		return false
	for i in ea.size():
		if ea[i].grid_pos != eb[i].grid_pos or int(ea[i].dir) != int(eb[i].dir):
			assert_eq(ea[i].grid_pos, eb[i].grid_pos, "第 %d 拍第 %d 台位置分叉" % [phase, i])
			return false
	return true


func test_detect_matches_gdscript() -> void:
	var sysA = make_sys(false)
	var sysB = make_sys(true)
	var seen_item: bool = false
	for phase in BEATS:
		sysA.step_beat_high()
		sysB.step_beat_high()
		if not cmp_sys(sysA, sysB, phase):
			return
		for g in sysA.get("_groups").values():
			for c in g._codes:
				if (c & SWRobotActions.ITEM_MASK) != 0:
					seen_item = true
					break
		sysA.step_beat_low()
		sysB.step_beat_low()
	assert_not_null(sysA.get("_beat_detect"), "C++ 批量检测器没挂上（dll 没加载？）")
	assert_null(sysB.get("_beat_detect"), "兜底系统不该挂 C++ 检测器")
	assert_true(seen_item, "没有任何台检测到实体/箱子，物品码路径没被覆盖")
