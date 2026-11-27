extends GutTest
# P6 虚拟/实算双频率口径 · SWRobotTick 单测
#
# 验收门：
#   - 没快进时 实算 Hz == 虚拟 Hz（== 既有 actual_hz，语义不变）；
#   - 快进生效时 虚拟 Hz ≫ 实算 Hz（跳过的拍只算虚拟，不算 CPU 实算）；
#   - 恒有 实算 <= 虚拟；暂停两者都清零；get_virtual_hz == get_actual_hz。
#
# 用合成翻转寄存器（D=NOT Q，Tier1 counter）backing 真实 LED 实体（间隔 2 格自治），
# 走真实 SWRobotTick._physics_process + 实体层快进路径，不依赖 user://saves。
#
# 跑法（只跑这个文件，绝不跑全部）：
#   godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_virtual_real_hz.gd

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const IO_SLOT := preload("res://domain/circuit/sim/sw_io_slot.gd")
const TICK := preload("res://domain/entity/tick/sw_robot_tick.gd")
const DIR_Q: int = SwDefine.SW_Dir.RIGHT
const DIR_CLK: int = SwDefine.SW_Dir.UP
const DIR_D: int = SwDefine.SW_Dir.LEFT
const NB: int = 9
const DELTA: float = 0.02     # 每帧 20ms
const FRAMES: int = 13        # 13×0.02=0.26s >= HZ_WINDOW_SEC(0.25)，第 13 帧触发窗口结算


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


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


# 自治 LED 场景（间隔 2 格，无左邻/无方向链），合成翻转寄存器 backing
func _scene() -> Dictionary:
	var sys = SYS.new()
	var g := SWIoBatch.new()
	g.setup(_make_toggle())
	for b in NB:
		var e = sys.call("spawn_led", _w(Vector2i(b * 2, 0)))
		var bit: int = g.alloc_bit()
		var slot = IO_SLOT.new()
		slot.attach(g, bit, g.subs[0])
		e.io_batch = g
		e.io_slot = slot
		e.call("set_bundle", slot, "synthetic_toggle")
		g.apply_reg_state(bit, PackedInt32Array([b % 2, 0]))
	g.tick()
	return {"sys": sys, "g": g}


func _tick(s: Dictionary, ff: bool):
	s["sys"].io_fast_forward_enabled = ff
	var tick = TICK.new()
	tick.call("bind_entity_system", s["sys"])
	tick.period_sec = 0.0001      # 半拍 50µs → delta=20ms 时 n_half=400（偶数）
	tick.frame_budget_usec = 0    # 关前馈钳制，n_half 由 delta 决定
	for _i in FRAMES:
		tick.call("_physics_process", DELTA)
	return tick


# 没快进：实算 == 虚拟（== actual_hz，既有语义不变）
func test_no_ff_real_equals_virtual() -> void:
	var tick = _tick(_scene(), false)
	var v: float = float(tick.call("get_virtual_hz"))
	var r: float = float(tick.call("get_real_hz"))
	assert_gt(v, 0.0, "跑了一段应统计出虚拟频率")
	assert_almost_eq(r, v, v * 0.001 + 0.01, "没快进时实算应等于虚拟")
	assert_almost_eq(float(tick.call("get_actual_hz")), v, 0.001, "actual_hz 语义应保持虚拟口径")
	tick.free()


# 快进生效：虚拟 ≫ 实算（偶数 n_half 全跳，实算≈0）
func test_ff_virtual_exceeds_real() -> void:
	var s: Dictionary = _scene()
	var tick = _tick(s, true)
	assert_gt(int(s["sys"].perf_ff_beats), 0, "应确实走了快进")
	var v: float = float(tick.call("get_virtual_hz"))
	var r: float = float(tick.call("get_real_hz"))
	assert_gt(v, 0.0, "虚拟频率应非零")
	assert_gt(v, r * 10.0 + 1.0, "快进生效时虚拟应远大于实算")
	assert_almost_eq(r, 0.0, 1.0, "偶数半拍全跳，实算应≈0")
	tick.free()


# 不变量：实算 <= 虚拟（任意场景）
func test_real_never_exceeds_virtual() -> void:
	for ff in [false, true]:
		var tick = _tick(_scene(), ff)
		assert_lte(float(tick.call("get_real_hz")),
				float(tick.call("get_virtual_hz")) + 0.001,
				"实算频率绝不能超过虚拟频率（ff=%s）" % str(ff))
		tick.free()


# 暂停：虚拟/实算都清零
func test_pause_clears_both() -> void:
	var tick = _tick(_scene(), true)
	assert_gt(float(tick.call("get_virtual_hz")), 0.0, "暂停前应有频率")
	tick.call("pause")
	assert_eq(float(tick.call("get_virtual_hz")), 0.0, "暂停后虚拟应清零")
	assert_eq(float(tick.call("get_real_hz")), 0.0, "暂停后实算应清零")
	tick.free()


# get_virtual_hz 与 get_actual_hz 同值（向后兼容别名）
func test_virtual_alias_matches_actual() -> void:
	var tick = _tick(_scene(), false)
	assert_almost_eq(float(tick.call("get_virtual_hz")),
			float(tick.call("get_actual_hz")), 0.0001, "虚拟口径应与 actual_hz 一致")
	tick.free()