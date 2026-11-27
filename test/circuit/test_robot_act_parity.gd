extends GutTest

# 低相位「动作执行 / 占格搬移」整批下沉（SWBeatAct）与 GDScript 逐台路径的对拍。
#
# 为什么值得单独一个文件：动作路径里有三类很容易写错的语义
#   1) TABLE 顺序（rotation 在 move 之前，所以「同拍先转再走」走的是新朝向）
#   2) 推箱（箱前被占要整次失败、机器人跟到箱子原格、push 动作机器人自己不动）
#   3) 占格表搬移（同一拍 A 走进 B 刚腾出的格 / 机器人跟进箱子原格）
# 这些写错了表现只是「大批量场景行为怪」，肉眼很难发现，所以随机跑几百拍逐拍对拍。
#
# 另外 C++ 持有一份**权威占格镜像**，它和 GDScript 的 _occupied 必须逐格一致；
# 一旦漂移，检测码和后续移动都会错，所以每拍都把镜像全量 dump 出来比一遍。

const ENTITY_SYSTEM := preload("res://domain/entity/sw_entity_layer_system.gd")
const N_ROBOTS: int = 12
const N_BOXES: int = 10
const BEATS: int = 300
const SEED: int = 20261116


func _w(cell: Vector2i) -> Vector2i:
	return cell * SwDefine.GRID_SIZE


# 占格表签名：格子 -> uid/是否箱子（排序后拼字符串，两边可直接比）
func occ_sig(sys) -> String:
	var occ: Dictionary = sys.get("_occupied")
	var out: Array = []
	for cell in occ.keys():
		var e = occ[cell]
		if e == null:
			out.append("%d,%d=null" % [cell.x, cell.y])
		else:
			out.append("%d,%d=%d/%d" % [cell.x, cell.y, int(e.uid), 1 if e.is_box else 0])
	out.sort()
	return "|".join(out)


# C++ 镜像签名：与 occ_sig 同格式，便于直接比
func mirror_sig(sys) -> String:
	var act = sys.get("_beat_act")
	if act == null:
		return "<no-act>"
	var d: Array = act.dump_cells()
	var keys: PackedInt64Array = d[0]
	var vals: PackedInt64Array = d[1]
	var out: Array = []
	for i in keys.size():
		var c: Vector2i = ENTITY_SYSTEM._unpack_cell(keys[i])
		var v: int = vals[i]
		out.append("%d,%d=%d/%d" % [c.x, c.y, v >> 1, v & 1])
	out.sort()
	return "|".join(out)


func make_system(gd_only: bool):
	var sys = ENTITY_SYSTEM.new()
	if gd_only:
		sys.force_gdscript_act = true
	return sys


const DIR4_VECS_LOCAL: Array[Vector2i] = [
	Vector2i(0, -1), Vector2i(1, 0), Vector2i(0, 1), Vector2i(-1, 0),
]


# 同一套布局：机器人 4x3 排开，箱子摆在每台正前方一格
func populate(sys) -> Array:
	var robots: Array = []
	for i in N_ROBOTS:
		var r = sys.spawn_robot(_w(Vector2i(100 + (i % 4) * 3, 100 + (i / 4) * 3)), i % 4)
		if r != null:
			robots.append(r)
	var placed: int = 0
	for i in robots.size():
		if placed >= N_BOXES:
			break
		var r = robots[i]
		var ahead: Vector2i = r.grid_pos + DIR4_VECS_LOCAL[int(r.dir)] * SwDefine.GRID_SIZE
		if sys.spawn_box(ahead) != null:
			placed += 1
	return robots


# 把「本拍要动的台 + 动作位图」塞进待执行队列。
# _act_ents 是 Array[SWRobotEntity]（强类型），不能直接赋普通 Array，要先转一次。
func queue_actions(sys, ents: Array, masks: PackedInt32Array) -> void:
	var typed: Array[SWRobotEntity] = []
	typed.assign(ents)
	sys._act_ents = typed
	sys._act_masks = masks


func test_act_matches_gdscript() -> void:
	var a = make_system(false)
	var b = make_system(true)
	assert_not_null(a.get("_beat_act"), "原生动作执行器没挂上（dll 没加载？）")
	var ra: Array = populate(a)
	var rb: Array = populate(b)
	assert_eq(ra.size(), N_ROBOTS, "机器人没放齐")
	assert_eq(rb.size(), N_ROBOTS, "参考组机器人没放齐")
	assert_eq(occ_sig(a), occ_sig(b), "初始占格表就不一致")

	var rng := RandomNumberGenerator.new()
	rng.seed = SEED
	for beat in BEATS:
		var acts_a: Array = []
		var acts_b: Array = []
		var masks := PackedInt32Array()
		for k in ra.size():
			var m: int = rng.randi() % 8
			if m == 0:
				continue
			acts_a.append(ra[k])
			acts_b.append(rb[k])
			masks.append(m)
		queue_actions(a, acts_a, masks)
		queue_actions(b, acts_b, masks.duplicate())
		assert_eq(a._act_ents.size(), acts_a.size(), "第 %d 拍待执行队列没塞进去" % beat)
		var ma: int = a.step_beat_low()
		var mb: int = b.step_beat_low()
		if ma != mb:
			assert_eq(ma, mb, "第 %d 拍移动数不一致（原生 vs GDScript）" % beat)
			return
		for k in ra.size():
			var ea = ra[k]
			var eb = rb[k]
			if ea.grid_pos != eb.grid_pos or int(ea.dir) != int(eb.dir):
				assert_eq(str(ea.grid_pos) + "/" + str(ea.dir),
						str(eb.grid_pos) + "/" + str(eb.dir),
						"第 %d 拍第 %d 台位置/朝向不一致" % [beat, k])
				return
		var oa: String = occ_sig(a)
		var ob: String = occ_sig(b)
		if oa != ob:
			assert_eq(oa, ob, "第 %d 拍占格表不一致" % beat)
			return
		var ms: String = mirror_sig(a)
		if ms != oa:
			assert_eq(ms, oa, "第 %d 拍 C++ 占格镜像与 GDScript 占格表漂移" % beat)
			return
	assert_gt(int(a.get("act_hits")), 0, "整批原生执行一次都没走到")
	assert_eq(int(b.get("act_hits")), 0, "参考组不该走原生路径")


# 高相位之后（放/删/清场）的占格变更必须增量同步进镜像：
# 这类变更不走 apply，只能靠 _occ_mark 的增量表，漏一笔镜像就永久漂移。
func test_mirror_tracks_spawn_and_remove() -> void:
	var a = make_system(false)
	assert_not_null(a.get("_beat_act"), "原生动作执行器没挂上")
	var robots: Array = populate(a)
	assert_eq(robots.size(), N_ROBOTS, "机器人没放齐")
	# 放置走的是非动作路径（增量表），要等下一次高相位才灌进镜像
	a.step_beat_high()
	assert_eq(mirror_sig(a), occ_sig(a), "初始镜像不一致")

	var rng := RandomNumberGenerator.new()
	rng.seed = SEED + 7
	for beat in 40:
		var acts: Array = []
		var masks := PackedInt32Array()
		for k in robots.size():
			if not robots[k].alive:
				continue
			var m: int = rng.randi() % 8
			if m == 0:
				continue
			acts.append(robots[k])
			masks.append(m)
		queue_actions(a, acts, masks)
		a.step_beat_high()
		a.step_beat_low()
		assert_eq(mirror_sig(a), occ_sig(a), "第 %d 拍镜像漂移" % beat)

	# 放一批新箱子 + 删两台机器人 + 删一个箱子：全走非动作路径
	var added: int = 0
	for i in 6:
		if a.spawn_box(_w(Vector2i(120 + i, 120))) != null:
			added += 1
	assert_gt(added, 0, "新箱子一个都没放上")
	var victim_r = robots[0]
	var victim_b = null
	for cell in a.get("_occupied").keys():
		var e = a.get("_occupied")[cell]
		if e != null and e.is_box:
			victim_b = e
			break
	assert_true(a.remove_entity(victim_r), "删机器人失败")
	if victim_b != null:
		assert_true(a.remove_entity(victim_b), "删箱子失败")
	a.step_beat_high()
	assert_eq(mirror_sig(a), occ_sig(a), "放/删之后镜像没跟上")

	# 再跑一段：新箱子要能被推、被删的台不能被搬回占格表
	for beat in 40:
		var acts: Array = []
		var masks := PackedInt32Array()
		for k in robots.size():
			if not robots[k].alive:
				continue
			var m: int = rng.randi() % 8
			if m == 0:
				continue
			acts.append(robots[k])
			masks.append(m)
		queue_actions(a, acts, masks)
		a.step_beat_high()
		a.step_beat_low()
		assert_eq(mirror_sig(a), occ_sig(a), "恢复段第 %d 拍镜像漂移" % beat)
		for k in robots.size():
			if robots[k].alive:
				assert_ne(a.get("_occupied").get(robots[k].grid_pos, null), null,
						"活着的机器人必须在自己格里")
