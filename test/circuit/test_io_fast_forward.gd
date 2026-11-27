extends GutTest
# P1 自治段快进 · 实体层集成对拍（重构 P1：try_fast_forward_io + SWRobotTick 接线）
#
# 验收门：在「纯 IO、无机器人、无方向链、无 led_in 邻接耦合、输入冻结」的自治场景里，
# try_fast_forward_io(K) 跳 K 拍后的寄存器状态/灯色，必须与逐拍 _step_io_ents/_step_io_low
# 跑 K 拍**逐位零差异**；不满足自治条件时必须返回 false 回退逐拍（绝不静默算错）。
#
# 用合成翻转寄存器（D=NOT Q，Tier1 counter） backing 真实 LED 实体，走真实实体层路径，
# 不依赖 user://saves（别人机器上也能跑）。耦合链（MCU→LED）不在本路径范围，见计划文档。
#
# 跑法（只跑这个文件，绝不跑全部）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_io_fast_forward.gd

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const IO_SLOT := preload("res://domain/circuit/sim/sw_io_slot.gd")
const TICK := preload("res://domain/entity/tick/sw_robot_tick.gd")
const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const NB: int = 9
const K: int = 100        # >= io_ff_min_beats(64)，逐拍对拍拍数


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


# 单寄存器同步翻转（D=NOT Q，主时钟）→ Tier1 counter；net ID 0 基连续
func _make_toggle() -> SWCircuitBundle:
	var nl := SWNetlist.new()
	var dev_clk: int = nl.add_device(SWNetlist.DEV_SOURCE, 1 << DIR_Q, 0)
	var dev_not: int = nl.add_device(SWNetlist.DEV_NOT, 1 << DIR_Q, 1 << DIR_D)
	var dev_reg: int = nl.add_device(SWNetlist.DEV_REG, 1 << DIR_Q,
			(1 << DIR_CLK) | (1 << DIR_D))
	nl.set_pin(dev_clk, DIR_Q, 0)
	nl.set_pin(dev_not, DIR_D, 2)
	nl.set_pin(dev_not, DIR_Q, 1)
	nl.set_pin(dev_reg, DIR_Q, 2)
	nl.set_reg_pins(dev_reg, 0, 1)
	nl.add_label("clk"); nl.set_role(dev_clk, SWNetlist.ROLE_INPUT, 0)
	nl.add_label("q0"); nl.set_role(dev_reg, SWNetlist.ROLE_OUTPUT, 1)
	var n0: int = nl.add_net(0)
	var n1: int = nl.add_net(1)
	var n2: int = nl.add_net(2)
	nl.add_driver(n0, dev_clk)
	nl.add_driver(n1, dev_not)
	nl.add_driver(n2, dev_reg)
	nl.finalize()
	var b := SWCircuitBundle.new()
	b.setup_from_netlist(nl,
			[{"name": "clk", "dev": dev_clk}],
			[{"name": "q0", "dev": dev_reg}],
			[{"dev": dev_clk, "level": 0}])
	return b


# 造一部 LED 实体场景，每台用合成翻转寄存器 backing。
# spaced=true：每台间隔 2 格（无左邻、无方向邻接）→ 自治；false：紧挨 → 有左邻耦合。
func _scene(spaced: bool) -> Dictionary:
	var sys = SYS.new()
	var g := SWIoBatch.new()
	g.setup(_make_toggle())
	var ents: Array = []
	for b in NB:
		var cell: Vector2i = Vector2i((b * 2) if spaced else b, 0)
		var e = sys.call("spawn_led", _w(cell))
		var bit: int = g.alloc_bit()
		var slot = IO_SLOT.new()
		slot.attach(g, bit, g.subs[0])
		e.io_batch = g
		e.io_slot = slot
		e.call("set_bundle", slot, "synthetic_toggle")
		g.apply_reg_state(bit, PackedInt32Array([b % 2, 0]))
		ents.append(e)
	g.tick()   # 预热一拍到稳态（与组引擎用例同口径）
	return {"sys": sys, "g": g, "ents": ents}


func _one_beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


func _snapshot(s: Dictionary) -> Array:
	var g = s["g"]
	var out: Array = []
	for e in s["ents"]:
		out.append([g.snapshot_regs(int(e.io_slot.bit)), int(e.led_color)])
	return out


# 自治场景：快进 K 拍 == 逐拍 K 拍（寄存器 + 灯色逐位一致）
func test_autonomous_parity() -> void:
	var ref_s: Dictionary = _scene(true)
	var ff_s: Dictionary = _scene(true)
	for _i in K:
		_one_beat(ref_s["sys"])
	ff_s["sys"].io_fast_forward_enabled = true
	var ok: bool = ff_s["sys"].call("try_fast_forward_io", K)
	assert_true(ok, "纯 IO 自治场景应可快进")
	assert_eq(_snapshot(ff_s), _snapshot(ref_s),
			"快进 %d 拍后寄存器+灯色必须与逐拍逐位一致" % K)
	assert_eq(int(ff_s["sys"].perf_ff_beats), K, "perf_ff_beats 应累计跳过的拍数")


# 大 K（100MHz 等效）：经实体层跳百万拍，Q == 闭式 (init+K)&1
func test_autonomous_large_jump() -> void:
	var s: Dictionary = _scene(true)
	s["sys"].io_fast_forward_enabled = true
	var big: int = 1000000
	assert_true(s["sys"].call("try_fast_forward_io", big), "百万拍快进应执行")
	var g = s["g"]
	for b in NB:
		assert_eq(g.batches[0].reg_bit(0, b), (b % 2 + big) & 1,
				"百万拍后第 %d 台 Q 应等于闭式 (init+K)&1" % b)


# 回退开关：默认关时即使自治也拒绝（行为与改造前一致）
func test_disabled_falls_back() -> void:
	var s: Dictionary = _scene(true)
	assert_false(s["sys"].call("try_fast_forward_io", K), "默认关时必须回退逐拍")
	assert_eq(int(s["sys"].perf_ff_beats), 0, "回退时不应累计快进拍数")


# 安全边界：LED 紧挨（有左邻 data_out 耦合）→ 非自治，必须拒绝
func test_coupled_falls_back() -> void:
	var s: Dictionary = _scene(false)
	s["sys"].io_fast_forward_enabled = true
	assert_false(s["sys"].call("try_fast_forward_io", K), "有邻接耦合时必须回退逐拍")


# 安全边界：拍数不够（< io_ff_min_beats）→ 拒绝
func test_below_threshold_falls_back() -> void:
	var s: Dictionary = _scene(true)
	s["sys"].io_fast_forward_enabled = true
	assert_false(s["sys"].call("try_fast_forward_io", 8), "拍数不足时应回退逐拍")


# 节拍器接线：SWRobotTick 一帧多拍时走快进路径，虚拟 beat_count 累计跳过的整拍
func test_robot_tick_uses_fast_forward() -> void:
	var s: Dictionary = _scene(true)
	s["sys"].io_fast_forward_enabled = true
	var tick = TICK.new()
	tick.call("bind_entity_system", s["sys"])
	tick.period_sec = 0.0001          # 半拍 50µs
	tick.frame_budget_usec = 0        # 关掉前馈钳制，让 n_half 由 delta 决定
	# delta=20ms → n_half=400（偶数）→ ff_beats=200 >= 64 → 走快进
	tick.call("_physics_process", 0.02)
	assert_eq(int(s["sys"].perf_ff_beats), 200, "节拍器应经快进跳过 200 整拍")
	assert_eq(int(tick.beat_count), 200, "虚拟 beat_count 应累计快进拍数")
	tick.free()