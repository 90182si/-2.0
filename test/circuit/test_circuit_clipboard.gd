extends GutTest
# 电路复制/粘贴改「结构化字符串进系统剪贴板」的验收：
#   复制(Ctrl+C)/剪切(Ctrl+X) 把选中建筑序列化成带格式标记的 JSON 写进系统剪贴板，
#   手持预览照旧立即建；粘贴(Ctrl+V) 从剪贴板读回 → 还原成临时源建筑 → 克隆进手持层。
#   位置存相对选中中心的偏移，粘贴以原点为中心重建，放置手感与复制一致。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_circuit_clipboard.gd

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const CLIP := preload("res://domain/circuit/sw_circuit_clipboard.gd")
const SESSION := preload("res://data/session/sw_session.gd")

const GRID: Vector2i = SwDefine.GRID_SIZE
const ALIAS: Dictionary = {"输出接口move": "输出接口", "输出接口rotation": "输出接口"}
const HIGH: int = SwDefine.CircuitSignal.HIGH
const LOW: int = SwDefine.CircuitSignal.LOW

var harness = null


func before_each() -> void:
	SESSION.reset()
	# headless 系统剪贴板是空操作：开内存剪贴板替身，每例先清空避免串味
	CLIP._test_mode = true
	CLIP._test_text = ""


func after_each() -> void:
	if harness != null:
		harness.shutdown_game()
		harness = null
	CLIP._test_mode = false
	CLIP._test_text = ""


func _boot() -> void:
	harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()


func _def(name: String) -> SWBuildDefine:
	return load("res://res/" + name + ".tres") as SWBuildDefine


func _mk(name: String, pos: Vector2i, rot: int = 0) -> SWBuildItemDefine:
	return SwDefine.SWBuildCreator(pos, _def(name), rot)


# 等复制/粘贴的分帧克隆作业跑完（带场景树时 _start_clipboard_job 是异步的）
func _wait_clip(sys: SWBuildLayerSystem) -> void:
	var guard := 0
	while sys.is_clipboard_busy() and guard < 600:
		guard += 1
		await get_tree().process_frame


# ---------- 纯编解码：保真 ----------

func test_encode_decode_roundtrip_basic() -> void:
	var a := _mk("输出接口", Vector2i(128, 256), 3)
	var b := _mk("输入接口", Vector2i(0, 0), 0)
	var center := Vector2i(64, 128)
	var text := CLIP.encode([a, b], center)
	var recs := CLIP.decode(text)
	assert_eq(recs.size(), 2, "两条建筑都要编解码回来")
	assert_eq(str(recs[0]["def"]), "输出接口")
	assert_eq(int(recs[0]["rot"]), 3)
	assert_eq(str(recs[1]["def"]), "输入接口")
	# pos 是相对中心的偏移
	assert_eq(int(recs[0]["pos"]["x"]), 128 - 64)
	assert_eq(int(recs[0]["pos"]["y"]), 256 - 128)
	assert_eq(int(recs[1]["pos"]["x"]), 0 - 64)


func test_relative_positions_various() -> void:
	var center := Vector2i(1000, -2000)
	var builds: Array = []
	var poss := [Vector2i(1000, -2000), Vector2i(1128, -1872), Vector2i(872, -2128)]
	for p in poss:
		builds.append(_mk("非门", p, 1))
	var recs := CLIP.decode(CLIP.encode(builds, center))
	assert_eq(recs.size(), 3)
	for i in 3:
		assert_eq(int(recs[i]["pos"]["x"]), poss[i].x - center.x)
		assert_eq(int(recs[i]["pos"]["y"]), poss[i].y - center.y)


func test_records_to_builds_preserves_io_name() -> void:
	var out := _mk("输出接口", Vector2i(128, 128), 3)
	out.load_state({"io_name": "my_out", "order": 2})
	var recs := CLIP.decode(CLIP.encode([out], Vector2i.ZERO))
	var rebuilt := CLIP.records_to_builds(recs, ALIAS)
	assert_eq(rebuilt.size(), 1)
	assert_eq(str(rebuilt[0].get("io_name")), "my_out", "自定义接口名要保真")
	assert_eq(int(rebuilt[0].port_order), 2, "端子序号要保真")
	assert_eq(rebuilt[0].buildAxisPos, Vector2i(128, 128))
	assert_eq(int(rebuilt[0].rotation), 3)


func test_register_q_preserved() -> void:
	var reg := _mk("1bit寄存器", Vector2i(256, 256), 0)
	reg.load_state({"q": HIGH, "clk": LOW})
	# 源建筑本身能读出 q（preview=false 完整建组件）
	assert_eq(int(reg.save_state().get("q", -1)), HIGH, "寄存器源状态前提")
	var recs := CLIP.decode(CLIP.encode([reg], Vector2i.ZERO))
	var rebuilt := CLIP.records_to_builds(recs, ALIAS)
	assert_eq(rebuilt.size(), 1)
	assert_eq(int(rebuilt[0].save_state().get("q", -1)), HIGH, "粘贴重建后寄存器 Q 不能丢")


func test_signal_state_passthrough() -> void:
	# 非 LED 元件没有 currentSignal()：encode 直接取静态 signal_state
	var gate := _mk("非门", Vector2i(0, 0), 0)
	gate.signal_state = HIGH
	var recs := CLIP.decode(CLIP.encode([gate], Vector2i.ZERO))
	assert_eq(int(recs[0]["signal_state"]), HIGH, "元件电平要进字符串")
	var rebuilt := CLIP.records_to_builds(recs, ALIAS)
	assert_eq(int(rebuilt[0].signal_state), HIGH)


# ---------- 纯编解码：健壮性 ----------

func test_decode_invalid_returns_empty() -> void:
	assert_eq(CLIP.decode("").size(), 0, "空串")
	assert_eq(CLIP.decode("   ").size(), 0, "空白")
	assert_eq(CLIP.decode("not json at all").size(), 0, "非 JSON")
	assert_eq(CLIP.decode("{}").size(), 0, "无标记")
	assert_eq(CLIP.decode('{"sw_circuit_clip":2,"builds":[]}').size(), 0, "版本不符")
	assert_eq(CLIP.decode('{"sw_circuit_clip":1}').size(), 0, "缺 builds")
	assert_eq(CLIP.decode('{"sw_circuit_clip":1,"builds":"x"}').size(), 0, "builds 非数组")
	assert_eq(CLIP.decode('[1,2,3]').size(), 0, "顶层非对象")


func test_decode_skips_bad_records() -> void:
	var good := {"def": "非门", "rot": 0, "pos": {"x": 0, "y": 0}, "state": {}}
	var text := JSON.stringify({"sw_circuit_clip": 1, "builds": [good, {"rot": 0}, "junk", {"def": ""}]})
	var recs := CLIP.decode(text)
	assert_eq(recs.size(), 1, "只保留合法记录")
	assert_eq(str(recs[0]["def"]), "非门")


func test_resolve_def_and_alias() -> void:
	var d := CLIP.resolve_def("输出接口", ALIAS)
	assert_not_null(d)
	assert_eq(d.buildName, "输出接口")
	var aliased := CLIP.resolve_def("输出接口move", ALIAS)
	assert_not_null(aliased, "旧定义名走别名回退")
	assert_eq(aliased.buildName, "输出接口")
	assert_null(CLIP.resolve_def("不存在的元件", ALIAS), "未知定义返 null")


func test_records_to_builds_skips_unknown_def() -> void:
	var recs := [{"def": "不存在的元件", "rot": 0, "pos": {"x": 0, "y": 0}, "state": {}}]
	assert_eq(CLIP.records_to_builds(recs, ALIAS).size(), 0, "解析不到定义的记录跳过")


# ---------- 集成：复制写剪贴板 + 粘贴恢复手持 ----------

func _load_two(sys: SWBuildLayerSystem) -> Array:
	var rows := [
		{"pos": {"x": 3 * GRID.x, "y": 5 * GRID.y}, "def": "输出接口", "rot": 3,
			"state": {"io_name": "paste_out", "order": 0}},
		{"pos": {"x": 4 * GRID.x, "y": 5 * GRID.y}, "def": "1bit寄存器", "rot": 0,
			"state": {"q": HIGH, "clk": LOW}},
	]
	harness.build_layer.load_save_data({"builds": rows})
	await get_tree().process_frame
	await get_tree().process_frame
	var builds: Array = []
	for r in rows:
		var b: SWBuildItemDefine = harness.get_build(Vector2i(r["pos"]["x"], r["pos"]["y"]))
		assert_not_null(b, "存档建筑要加载出来")
		builds.append(b)
	return builds


func test_copy_writes_clipboard_and_paste_restores() -> void:
	await _boot()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var hold: SWHoldLayerSystem = harness.layer_manager.holdSystem
	var builds := await _load_two(sys)
	# 读档后接口名以实际为准（未登记的自定义名会被自动编号接管）：保真断言对「源名」
	var expected_name := str(builds[0].get("io_name"))
	for b in builds:
		sys._selected_builds[b] = true

	sys._do_copy()
	# clipboard_set 是同步的：复制后立刻能读到结构化字符串
	var recs := CLIP.decode(CLIP.read_clipboard())
	assert_eq(recs.size(), 2, "复制要把两台建筑写进系统剪贴板")
	await _wait_clip(sys)
	assert_false(hold.is_hold_empty(), "复制仍立即进手持（保留原手感）")

	# 清掉手持，证明粘贴是从剪贴板恢复而非残留
	hold.set_hold_builds([], Vector2i.ZERO)
	assert_true(hold.is_hold_empty())
	sys._do_paste()
	await _wait_clip(sys)
	assert_false(hold.is_hold_empty(), "粘贴要从剪贴板恢复进手持层")
	assert_eq(sys._clip_states.size(), 2, "粘贴重建两台的状态")
	var has_name := false
	var has_q := false
	for st in sys._clip_states.values():
		if str(st.get("io_name", "")) == expected_name:
			has_name = true
		if int(st.get("q", -1)) == HIGH:
			has_q = true
	assert_true(has_name, "粘贴保住接口名（与源建筑一致）")
	assert_true(has_q, "粘贴保住寄存器 Q")


func test_paste_reads_clipboard_not_memory() -> void:
	await _boot()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var hold: SWHoldLayerSystem = harness.layer_manager.holdSystem
	var builds := await _load_two(sys)
	for b in builds:
		sys._selected_builds[b] = true
	sys._do_copy()
	await _wait_clip(sys)

	# 把剪贴板换成「另一份」内容：粘贴必须读剪贴板，而不是内存里上次复制的
	var other := _mk("输入接口", Vector2i(0, 0), 0)
	other.load_state({"io_name": "from_clip", "order": 0})
	CLIP.write_clipboard(CLIP.encode([other], Vector2i.ZERO))
	sys._do_paste()
	await _wait_clip(sys)
	assert_eq(sys._clip_states.size(), 1, "粘贴的是剪贴板里那一台")
	var found := false
	for st in sys._clip_states.values():
		if str(st.get("io_name", "")) == "from_clip":
			found = true
	assert_true(found, "手持内容来自剪贴板而非上次复制的内存")


func test_paste_invalid_clipboard_noop() -> void:
	await _boot()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var hold: SWHoldLayerSystem = harness.layer_manager.holdSystem
	CLIP.write_clipboard("this is not a circuit")
	sys._do_paste()
	await _wait_clip(sys)
	assert_true(hold.is_hold_empty(), "非法剪贴板内容不该恢复出任何东西")
	assert_eq(sys._clip_states.size(), 0)


func test_ctrl_v_key_routes_to_paste() -> void:
	await _boot()
	var sys: SWBuildLayerSystem = harness.layer_manager.buildSystem
	var other := _mk("输入接口", Vector2i(0, 0), 0)
	other.load_state({"io_name": "keyed", "order": 0})
	CLIP.write_clipboard(CLIP.encode([other], Vector2i.ZERO))
	var ev := InputEventKey.new()
	ev.keycode = KEY_V
	ev.ctrl_pressed = true
	ev.pressed = true
	# 无选中也要能粘贴（Ctrl+V 不依赖选中）
	var handled := sys._on_event_key(ev)
	assert_true(handled, "Ctrl+V 要被建筑层接住")
	await _wait_clip(sys)
	assert_false(harness.layer_manager.holdSystem.is_hold_empty(), "Ctrl+V 恢复进手持")