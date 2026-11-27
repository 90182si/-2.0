extends GutTest
# 机器人场景复制/粘贴 + 剪贴板场景标识的验收：
#   Ctrl+C 把选中实体序列化成带 scene="robot" 标记的 JSON 写系统剪贴板并建手持预览；
#   Ctrl+V 读回 → 手持预览 → 左键落子还原 kind/dir/绑定电路；
#   两个场景的剪贴板串互不认账（电路 decode 拒 scene="robot"，机器人 decode 拒电路 marker/scene），
#   加标识之前复制的旧电路串（无 scene 字段）仍可按电路串粘贴。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix=test_robot_clipboard -gexit

const SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
const GRID: Vector2i = SwDefine.GRID_SIZE
const CLIP := preload("res://domain/circuit/sw_circuit_clipboard.gd")
const ROBOT_CLIP := preload("res://domain/entity/sw_robot_clipboard.gd")
const CIR_MANAGER := preload("res://domain/circuit/sw_cir_manager.gd")
const SESSION := preload("res://data/session/sw_session.gd")
var STATE_PATH: String = SWTestEnv.save_path("_robot_scene")

const IN_DEF: SWBuildDefine = preload("res://res/输入接口.tres")
const OUT_DEF: SWBuildDefine = preload("res://res/输出接口.tres")
const WIRE_DEF: SWBuildDefine = preload("res://res/电线A.tres")
const NOT_DEF: SWBuildDefine = preload("res://res/非门.tres")
const BOX_DEFINE: SWBuildDefine = preload("res://res/箱子.tres")

const FILE_A := "_robot_clip_a"

var scene: Node = null
var lm: SWLayerManager = null
var sys = null


func before_each() -> void:
	_clear_state_file()
	SESSION.reset()
	CLIP._test_mode = true
	CLIP._test_text = ""
	var packed: PackedScene = load(SCENE_PATH)
	assert_not_null(packed, "机器人场景加载失败: " + SCENE_PATH)
	if packed == null:
		return
	scene = packed.instantiate()
	add_child_autofree(scene)
	await wait_frames(3)
	lm = scene.get_node("SWLayerManager") as SWLayerManager
	sys = lm.get_layer_system("SWEntityLayer")
	var scene_tick: Node = scene.get_node_or_null("SWRobotTick")
	if scene_tick != null:
		scene_tick.call("pause")
	sys.beat_period_sec = 0.0


func after_each() -> void:
	if sys != null and sys.has_method("clear_entities"):
		sys.clear_entities()
	CIR_MANAGER.delete_file(FILE_A)
	SESSION.reset()
	_clear_state_file()
	CLIP._test_mode = false
	CLIP._test_text = ""
	sys = null
	lm = null
	scene = null


func _clear_state_file() -> void:
	if FileAccess.file_exists(STATE_PATH):
		DirAccess.remove_absolute(STATE_PATH)


# 造一条 clk->move / !clk->rotation 的 .swcir（与 test_robot_scene 同配方）
func _make_circuit() -> bool:
	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var specs: Array = [
		[Vector2i(0, 7), IN_DEF, "clk"],
		[Vector2i(0, 6), WIRE_DEF],
		[Vector2i(1, 6), WIRE_DEF],
		[Vector2i(1, 5), OUT_DEF, "move", 2],
		[Vector2i(0, 5), NOT_DEF],
		[Vector2i(0, 4), OUT_DEF, "rotation", 2],
	]
	var all: Array[SWBuildItemDefine] = []
	for s: Array in specs:
		var rot: int = int(s[3]) if s.size() > 3 else 0
		var b := SwDefine.SWBuildCreator((s[0] as Vector2i) * GRID, s[1], rot)
		if s.size() > 2:
			b.set("io_name", str(s[2]))
		if not mgr.addBuild(b):
			ctrl.free()
			return false
		all.append(b)
	ctrl.updateBuildCircuit(all)
	var ok: bool = CIR_MANAGER.export_all(FILE_A, mgr.getAllBuilds()) != ""
	ctrl.free()
	return ok


func _at(cell: Vector2i):
	return sys._occupied.get(cell * GRID, null)


# ---------- 复制：场景标识 + 电路侧拒收 ----------
func test_copy_writes_scene_tagged_string_and_circuit_side_rejects() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 1)
	var r2 = sys.spawn_robot(Vector2i(4, 2) * GRID, 0)
	assert_not_null(r1)
	assert_not_null(r2)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	var changed: int = sys.select_rect(Rect2(
		Vector2(2 * GRID.x, 2 * GRID.y), Vector2(3 * GRID.x, 1 * GRID.y)))
	assert_eq(changed, 2, "框选应选中两台机器人")
	assert_true(sys.copy_selection(), "复制应成功")
	var text: String = CLIP.read_clipboard()
	var parsed: Dictionary = JSON.parse_string(text)
	assert_eq(str(parsed.get("scene", "")), "robot", "剪贴板串必须带 robot 场景标识")
	assert_eq(int(parsed.get(ROBOT_CLIP.MARKER, 0)), ROBOT_CLIP.VERSION)
	assert_eq(ROBOT_CLIP.decode(text).size(), 2, "机器人侧应解出两条记录")
	assert_eq(CLIP.decode(text).size(), 0, "电路侧必须拒收机器人串")
	assert_true(sys.get_selected_entities().is_empty(), "复制后选区应收起")
	assert_false(sys.hold_system.is_hold_empty(), "复制后应立即建手持预览")


# ---------- 粘贴：四类实体 kind/dir/绑定电路按锚点还原 ----------
func test_paste_restores_kinds_dirs_circuits_at_anchor() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 1)
	var led = sys.spawn_led(Vector2i(4, 2) * GRID)
	var mcu = sys.spawn_mcu(Vector2i(6, 2) * GRID)
	var box = sys.spawn_box(Vector2i(3, 4) * GRID)
	assert_not_null(r1)
	assert_not_null(led)
	assert_not_null(mcu)
	assert_not_null(box)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	mcu.dir = 2
	var text: String = ROBOT_CLIP.encode([r1, led, mcu, box], Vector2i(4, 3))
	sys.clear_entities()
	CLIP.write_clipboard(text)
	assert_true(sys.paste_clipboard(), "粘贴应成功")
	var builds: Array = sys.hold_system._hold_builds
	assert_eq(builds.size(), 4, "手持预览应含四条模板")
	var anchor: Vector2i = Vector2i(10, 10) * GRID
	sys.on_hold_idle_builds(builds, [anchor])
	# center=(4,3)：rel = (-2,-1)/(0,-1)/(2,-1)/(-1,1)
	var pr = _at(Vector2i(8, 9))
	var pl = _at(Vector2i(10, 9))
	var pm = _at(Vector2i(12, 9))
	var pb = _at(Vector2i(9, 11))
	assert_not_null(pr, "机器人没落在锚点+偏移格")
	assert_not_null(pl, "LED 没落在锚点+偏移格")
	assert_not_null(pm, "主控没落在锚点+偏移格")
	assert_not_null(pb, "箱子没落在锚点+偏移格")
	assert_eq(str(pr.kind), "robot")
	assert_eq(str(pl.kind), "led")
	assert_eq(str(pm.kind), "mcu")
	assert_eq(str(pb.kind), "box")
	assert_eq(int(pr.dir), 1, "机器人朝向没还原")
	assert_eq(int(pm.dir), 2, "主控朝向没还原")
	assert_eq(str(pr.circuit_file), FILE_A, "绑定电路没跟着粘贴恢复")
	assert_eq(str(pl.circuit_file), "", "没绑的实体不该被误绑")
	assert_eq(str(pb.circuit_file), "", "箱子不该被误绑")


# ---------- 编解码规则：双向跨场景拒绝 + 旧串兼容 ----------
func test_cross_scene_and_legacy_decode_rules() -> void:
	var wire := SwDefine.SWBuildCreator(Vector2i.ZERO, WIRE_DEF, 0)
	var circuit_text: String = CLIP.encode([wire], Vector2i.ZERO)
	assert_eq(ROBOT_CLIP.decode(circuit_text).size(), 0, "机器人侧必须拒收电路串")
	CLIP.write_clipboard(circuit_text)
	assert_false(sys.paste_clipboard(), "电路串在机器人场景粘贴应失败")
	assert_true(sys.hold_system.is_hold_empty(), "拒收后不该留下手持预览")
	# 加标识之前的旧电路串（无 scene 字段）仍按电路串兼容
	var legacy: String = JSON.stringify({
		CLIP.MARKER: CLIP.VERSION,
		"builds": [{"def": "电线A", "rot": 0, "pos": {"x": 0, "y": 0}}],
	})
	assert_eq(CLIP.decode(legacy).size(), 1, "旧版电路串应兼容")
	#  marker 对但 scene 不符：两边都拒
	var forged_circuit: String = JSON.stringify({
		CLIP.MARKER: CLIP.VERSION, "scene": "robot",
		"builds": [{"def": "电线A", "rot": 0, "pos": {"x": 0, "y": 0}}],
	})
	assert_eq(CLIP.decode(forged_circuit).size(), 0, "scene=robot 的电路 marker 串应拒收")
	var forged_robot: String = JSON.stringify({
		ROBOT_CLIP.MARKER: ROBOT_CLIP.VERSION, "scene": "circuit",
		"entities": [{"kind": "robot", "pos": {"x": 0, "y": 0}, "dir": 0, "circuit": ""}],
	})
	assert_eq(ROBOT_CLIP.decode(forged_robot).size(), 0, "scene=circuit 的机器人 marker 串应拒收")
	# 空串/空白串在 parse 之前就返回 []（喂非法 JSON 会让引擎 push_error，GUT 记意外错误）
	assert_eq(CLIP.decode("").size(), 0)
	assert_eq(ROBOT_CLIP.decode("   ").size(), 0)
	# 未知 kind 的记录在 decode 就丢：保证记录与模板/电路数组逐条对齐
	var unknown: String = JSON.stringify({
		ROBOT_CLIP.MARKER: ROBOT_CLIP.VERSION, "scene": "robot",
		"entities": [
			{"kind": "robot", "pos": {"x": 0, "y": 0}, "dir": 0, "circuit": ""},
			{"kind": "alien", "pos": {"x": 1, "y": 0}, "dir": 0, "circuit": ""},
		],
	})
	var recs: Array = ROBOT_CLIP.decode(unknown)
	assert_eq(recs.size(), 1, "未知 kind 应被丢弃")
	assert_eq(ROBOT_CLIP.records_to_builds(recs).size(), 1)
	assert_eq(ROBOT_CLIP.circuits_of(recs).size(), 1)


# ---------- 换工具丢携带电路：普通工具连刷不误绑 ----------
func test_hold_tool_switch_drops_carried_circuit() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 0)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	var text: String = ROBOT_CLIP.encode([r1], Vector2i(2, 2))
	sys.clear_entities()
	CLIP.write_clipboard(text)
	assert_true(sys.paste_clipboard(), "单条粘贴应成功")
	assert_eq(sys._clip_circuits.size(), 1, "单条粘贴应携带一条电路")
	# 换回普通箱子工具：携带的电路残值必须清掉
	sys.hold_system.set_hold_tool(BOX_DEFINE)
	assert_true(sys._clip_circuits.is_empty(), "换工具后携带电路应清空")
	var builds: Array = sys.hold_system._hold_builds
	sys.on_hold_idle_builds(builds, [Vector2i(5, 5) * GRID])
	var b = _at(Vector2i(5, 5))
	assert_not_null(b, "箱子没落下")
	assert_eq(str(b.kind), "box")
	assert_eq(str(b.circuit_file), "", "普通工具落子不该误绑粘贴残值")


# ---------- 剪切：先序列化再删源，粘贴可还原；Ctrl+X 走键盘分支 ----------
func test_cut_removes_selection_and_paste_restores() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 1)
	var led = sys.spawn_led(Vector2i(4, 2) * GRID)
	var keep = sys.spawn_robot(Vector2i(8, 8) * GRID, 0)
	assert_not_null(r1)
	assert_not_null(led)
	assert_not_null(keep)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	assert_true(sys.bind_circuit(led, FILE_A), "绑定失败")
	var changed: int = sys.select_rect(Rect2(
		Vector2(2 * GRID.x, 2 * GRID.y), Vector2(3 * GRID.x, 1 * GRID.y)))
	assert_eq(changed, 2, "框选应选中两台")
	assert_true(sys.cut_selection(), "剪切应成功")
	assert_null(_at(Vector2i(2, 2)), "剪切的源机器人没删掉")
	assert_null(_at(Vector2i(4, 2)), "剪切的源 LED 没删掉")
	assert_not_null(_at(Vector2i(8, 8)), "未选中的机器人被误删")
	assert_eq(sys._entities.size(), 1, "应只剩未选中那台")
	assert_true(sys.get_selected_entities().is_empty(), "剪切后选区应收起")
	assert_false(sys.hold_system.is_hold_empty(), "剪切后应立即建手持预览")
	var text: String = CLIP.read_clipboard()
	assert_eq(str(JSON.parse_string(text).get("scene", "")), "robot", "剪切串必须带 robot 标识")
	assert_eq(CLIP.decode(text).size(), 0, "电路侧必须拒收剪切串")
	# 粘贴到新锚点：center=(3,2)，rel=(-1,0)/(1,0)
	assert_true(sys.paste_clipboard(), "粘贴应成功")
	var builds: Array = sys.hold_system._hold_builds
	assert_eq(builds.size(), 2, "手持预览应含两条模板")
	sys.on_hold_idle_builds(builds, [Vector2i(10, 10) * GRID])
	var pr = _at(Vector2i(9, 10))
	var pl = _at(Vector2i(11, 10))
	assert_not_null(pr, "机器人没落在锚点+偏移格")
	assert_not_null(pl, "LED 没落在锚点+偏移格")
	assert_eq(int(pr.dir), 1, "机器人朝向没还原")
	assert_eq(str(pr.circuit_file), FILE_A, "绑定电路没跟着剪切粘贴恢复")
	assert_eq(str(pl.circuit_file), FILE_A, "LED 绑定没跟着剪切粘贴恢复")
	# Ctrl+X 键盘分支：选中剩下那台再按剪贴板键应删掉它
	var changed2: int = sys.select_rect(Rect2(
		Vector2(8 * GRID.x, 8 * GRID.y), Vector2(GRID.x, GRID.y)))
	assert_eq(changed2, 1, "框选应选中剩下那台")
	var ek := InputEventKey.new()
	ek.keycode = KEY_X
	ek.ctrl_pressed = true
	ek.pressed = true
	assert_true(sys.handle_input(ek), "Ctrl+X 应走剪切分支")
	assert_null(_at(Vector2i(8, 8)), "键盘剪切没删掉选中实体")
	# 空选区剪切返回 false 且不碰剪贴板
	CLIP._test_text = "sentinel"
	assert_false(sys.cut_selection(), "空选区剪切应失败")
	assert_eq(CLIP.read_clipboard(), "sentinel", "失败的剪切不该覆盖剪贴板")


# ---------- Delete 一键删选中：不写剪贴板、不建手持 ----------
func test_delete_key_removes_selection_without_clipboard() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 1)
	var led = sys.spawn_led(Vector2i(4, 2) * GRID)
	var keep = sys.spawn_robot(Vector2i(8, 8) * GRID, 0)
	assert_not_null(r1)
	assert_not_null(led)
	assert_not_null(keep)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	var changed: int = sys.select_rect(Rect2(
		Vector2(2 * GRID.x, 2 * GRID.y), Vector2(3 * GRID.x, 1 * GRID.y)))
	assert_eq(changed, 2, "框选应选中两台")
	CLIP._test_text = "sentinel"
	var ek := InputEventKey.new()
	ek.keycode = KEY_DELETE
	ek.pressed = true
	assert_true(sys.handle_input(ek), "Delete 应走一键删除分支")
	assert_null(_at(Vector2i(2, 2)), "选中的机器人没删掉")
	assert_null(_at(Vector2i(4, 2)), "选中的 LED 没删掉")
	assert_not_null(_at(Vector2i(8, 8)), "未选中的机器人被误删")
	assert_eq(sys._entities.size(), 1, "应只剩未选中那台")
	assert_true(sys.get_selected_entities().is_empty(), "删除后选区应收起")
	assert_eq(CLIP.read_clipboard(), "sentinel", "Delete 不该写剪贴板")
	assert_true(sys.hold_system.is_hold_empty(), "Delete 不该建手持预览")
	# 空选区：函数与键盘分支都返回 false，不吃键
	assert_false(sys.delete_selection(), "空选区删除应失败")
	var ek2 := InputEventKey.new()
	ek2.keycode = KEY_DELETE
	ek2.pressed = true
	assert_false(sys.handle_input(ek2), "空选区 Delete 不该吃键")


# ---------- 组旋转不打乱电路对齐 ----------
func test_group_rotate_keeps_circuit_alignment() -> void:
	assert_true(_make_circuit(), "电路文件没造出来")
	var r1 = sys.spawn_robot(Vector2i(2, 2) * GRID, 0)
	var r2 = sys.spawn_robot(Vector2i(3, 2) * GRID, 0)
	assert_true(sys.bind_circuit(r1, FILE_A), "绑定失败")
	var text: String = ROBOT_CLIP.encode([r1, r2], Vector2i(2, 2))
	sys.clear_entities()
	CLIP.write_clipboard(text)
	assert_true(sys.paste_clipboard(), "组粘贴应成功")
	sys.hold_system.rotate_hold(1)
	var builds: Array = sys.hold_system._hold_builds
	var anchor: Vector2i = Vector2i(10, 10) * GRID
	sys.on_hold_idle_builds(builds, [anchor])
	# 旋转绕组中心转，rel(0,0) 也会挪：按旋转后的模板偏移逐索引对电路
	#（_rot_hold 只改 rot/偏移不改序，_clip_circuits 仍按记录序对齐）
	var expect: Array[String] = [FILE_A, ""]
	for i in builds.size():
		var cell: Vector2i = (anchor + (builds[i] as SWBuildItemDefine).buildAxisPos) / GRID
		var e = _at(cell)
		assert_not_null(e, "第 %d 条模板没落子" % i)
		if e != null:
			assert_eq(str(e.circuit_file), expect[i], "旋转后电路对齐乱了（索引 %d）" % i)
	assert_eq(sys._entities.size(), 2, "应只落下两台")
