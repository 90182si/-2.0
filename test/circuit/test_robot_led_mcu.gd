extends GutTest

# 数据链物品：LED（WS2812 灯珠，8 色）与主控 MCU（data_out 往右送）。
#
# 这两样不是机器人：不进动作表、不进位平面批量、不推进位置，每拍只跑自己那条电路。
# 这里验的是「系统侧」的约定，而不是电路求值本身：
#   1. 3 位 -> 8 色下标的换算（led_out_0 是最高位）
#   2. led_in 取**左边一格**本拍的 data_out（与方向口同拍）；级联仍然是每拍推一格
#   3. 级联：MCU -> LED1 -> LED2，每拍前进一格
#   4. LED/MCU 不进机器人热列表、不能被机器人当空地走进去、检测码是各自的物品码
#   5. 存档能记住 LED/主控
#
# 电路用假 bundle：真电路文件要摆元件、导出 .swcir，测试里没必要；
# 系统每拍只调 set_input / tick_fast / read_output_bits / output_level 四个方法。

const ENTITY_SYSTEM := preload("res://entity/sw_entity_layer_system.gd")
const ACTIONS := preload("res://entity/sw_robot_actions.gd")


# 假电路：LED 模式 = 把 led_in 原样转发到 data_out，并按 led_in 点亮（亮 = 白 7）；
# 主控模式 = 固定输出 mcu_out
class FakeBundle:
	var mode: String = "led"
	var din: int = 0
	var dout: int = 0
	var mcu_out: int = 1
	var led_bits: int = 0
	var clk: int = 0
	var ticks: int = 0

	func set_input(n: String, v: int) -> void:
		if n == "led_in":
			din = 1 if v != 0 else 0
		elif n == "clk":
			clk = 1 if v != 0 else 0

	func tick_fast() -> void:
		ticks += 1
		if mode == "mcu":
			dout = mcu_out
			led_bits = 0
		else:
			dout = din
			led_bits = 7 if din != 0 else 0

	func read_output_bits(_names: Array) -> int:
		return led_bits

	func output_level(n: String) -> int:
		return dout if n == "data_out" else 0

	# 时序图要的三件：输出名清单（自动监测轨）、口的存在性、输入口电平。
	# 少了这三个，实体侧的 _auto_trace_names / _out_mask 拿到空清单 -> 没有额外轨
	func output_names() -> Array:
		return ["data_out"]

	func has_output(n: String) -> bool:
		return n == "data_out"

	func has_input(n: String) -> bool:
		return n == "clk" or n == "led_in"

	func input_level(n: String) -> int:
		if n == "clk":
			return clk
		return din if n == "led_in" else 0


func _w(c: Vector2i) -> Vector2i:
	return c * SWDefine.GRID_SIZE


func _make_io(sys, kind: String, cell: Vector2i, mode: String) -> Array:
	var e = sys.spawn_led(_w(cell)) if kind == "led" else sys.spawn_mcu(_w(cell))
	assert_not_null(e, "%s 没放上 %s" % [kind, str(cell)])
	var fb := FakeBundle.new()
	fb.mode = mode
	e.set_bundle(fb, "fake_" + kind)
	return [e, fb]


# ===== 1. 3 位 -> 颜色下标 =====
func test_color_index_mapping() -> void:
	assert_eq(ACTIONS.LED_COLORS.size(), 8, "8 色调色板必须正好 8 项")
	# led_out_0 是最高位：只有 led_out_0（bit0）时下标是 4
	assert_eq(ACTIONS.led_color_index(0b001), 4, "led_out_0 = 权重 4")
	assert_eq(ACTIONS.led_color_index(0b010), 2, "led_out_1 = 权重 2")
	assert_eq(ACTIONS.led_color_index(0b100), 1, "led_out_2 = 权重 1")
	assert_eq(ACTIONS.led_color_index(0b000), 0, "三位全低 = 灭")
	assert_eq(ACTIONS.led_color_index(0b111), 7, "三位全高 = 白")
	# 反过来：每个下标都有唯一的一组位，且能来回换算
	for i in 8:
		var bits: int = ((i >> 2) & 1) | (((i >> 1) & 1) << 1) | ((i & 1) << 2)
		assert_eq(ACTIONS.led_color_index(bits), i, "下标 %d 的位序应当能来回换算" % i)


# ===== 2. led_in 取左边一格、且与本拍同拍 =====
# 早先是「取上一拍」，结果它比方向口（input_west_0）整整慢一拍，
# 同一个源喂过来时两条轨在时序图上对不上；现在两遍扫描，读的是本拍的 data_out
func test_led_reads_left_neighbor_same_beat() -> void:
	var sys = ENTITY_SYSTEM.new()
	var pair: Array = _make_io(sys, "mcu", Vector2i(100, 100), "mcu")
	var mcu = pair[0]
	var led_pair: Array = _make_io(sys, "led", Vector2i(101, 100), "led")
	var led = led_pair[0]
	var lfb: FakeBundle = led_pair[1]

	assert_eq(sys._io_ents.size(), 2, "两个数据链物品都该进 IO 热列表")
	assert_eq(sys._beat_ents.size(), 0, "它们不该进机器人热列表")

	# 第 1 拍：主控把 data_out 拉高，LED 同拍就收到（不再慢一拍）
	sys.step_beat()
	assert_eq(int(mcu.data_out), 1, "主控本拍该把 data_out 拉高")
	assert_eq(lfb.din, 1, "第一拍就该收到左边主控的 data_out")
	assert_eq(int(led.led_color), 7, "led_in 为高时假电路点亮成白")

	# 第 2 拍：数据继续往外转发（级联用）
	sys.step_beat()
	assert_eq(lfb.din, 1, "电平保持")
	assert_eq(int(led.data_out), 1, "LED 自己也要把数据转发出去（级联用）")


# ===== 3. 级联：MCU -> LED1 -> LED2，每拍前进一格 =====
func test_cascade_one_hop_per_beat() -> void:
	var sys = ENTITY_SYSTEM.new()
	var mcu = _make_io(sys, "mcu", Vector2i(200, 200), "mcu")[0]
	var l1: Array = _make_io(sys, "led", Vector2i(201, 200), "led")
	var l2: Array = _make_io(sys, "led", Vector2i(202, 200), "led")
	var led1 = l1[0]
	var led2 = l2[0]

	sys.step_beat() # 1：主控拉高，LED1 同拍亮
	assert_eq(int(led1.led_color), 7, "第 1 拍 LED1 就该亮")
	assert_eq(int(led2.led_color), 0, "第 1 拍数据还没推到 LED2")

	sys.step_beat() # 2：LED1 上一拍的值推给 LED2
	assert_eq(int(led2.led_color), 7, "第 2 拍数据推到 LED2")

	# 主控改回 0：同样每拍往右退一格
	var mfb: FakeBundle = mcu.bundle
	mfb.mcu_out = 0
	sys.step_beat()
	assert_eq(int(led1.led_color), 0, "数据回落之后 LED1 该灭")
	assert_eq(int(led2.led_color), 7, "LED2 还要再过一拍才灭")
	sys.step_beat()
	assert_eq(int(led2.led_color), 0, "下一拍 LED2 也灭")


# ===== 4. 没有左邻居 = 恒 0；右边隔了空格也传不过去 =====
func test_no_left_neighbor_is_low() -> void:
	var sys = ENTITY_SYSTEM.new()
	var l: Array = _make_io(sys, "led", Vector2i(300, 300), "led")
	var led = l[0]
	var fb: FakeBundle = l[1]
	sys.step_beat()
	sys.step_beat()
	assert_eq(fb.din, 0, "左边没东西时 led_in 恒 0")
	assert_eq(int(led.led_color), 0, "没数据就一直灭")

	# 右边隔一格（中间空着）也收不到：数据线只连紧挨着的左边一格
	var mcu = _make_io(sys, "mcu", Vector2i(302, 300), "mcu")[0]
	var far: Array = _make_io(sys, "led", Vector2i(304, 300), "led")
	var ffb: FakeBundle = far[1]
	for i in 4:
		sys.step_beat()
	assert_eq(int(mcu.data_out), 1, "主控在输出")
	assert_eq(ffb.din, 0, "隔了一格的 LED 不该收到任何东西")


# ===== 5. 不抢机器人的路：不进行为列表、挡路、检测码是自己的物品码 =====
func test_io_items_are_obstacles_not_robots() -> void:
	var sys = ENTITY_SYSTEM.new()
	var led = _make_io(sys, "led", Vector2i(400, 400), "led")[0]
	var robot = sys.spawn_robot(_w(Vector2i(400, 401)), 0) # 朝上，正前方就是那盏灯
	assert_not_null(robot, "机器人放不上")
	# 没绑电路，所以不该进机器人热列表（热列表只收「会跑节拍」的台）
	assert_eq(sys._beat_ents.size(), 0, "没绑电路的机器人不进热列表")
	assert_true(sys.move_entity(robot) == false, "LED 占着格，机器人不该走得进去")
	assert_eq(robot.grid_pos, _w(Vector2i(400, 401)), "走不动就得原地不动")

	# 物品码：机器人朝上，正前方（方向码 0）应当是 LED
	assert_eq(sys.detect_code(robot, 0), ACTIONS.encode_code(0, ACTIONS.ITEM_LED),
			"检测到的应当是 LED 物品码")
	# 主控摆在机器人正后方（朝上时的「正后」是下方一格）
	var mcu = _make_io(sys, "mcu", Vector2i(400, 402), "mcu")[0]
	assert_not_null(mcu, "主控放不上")
	assert_eq(sys.detect_code(robot, 0), ACTIONS.encode_code(0, ACTIONS.ITEM_LED),
			"正前仍是 LED")
	assert_eq(sys.detect_code(robot, 4), ACTIONS.encode_code(4, ACTIONS.ITEM_MCU),
			"正后方应当检测到主控")


# ===== 6. 存档记住 LED / 主控 =====
# 渲染层（tint 真的进实例缓冲）依赖 SWStyleTexture 单例，纯逻辑用例跑不了，
# 那条断言放在 test_robot_scene.gd 里（那里场景已经 boot 过）
func test_save_roundtrip() -> void:
	var sys = ENTITY_SYSTEM.new()
	_make_io(sys, "led", Vector2i(500, 500), "led")
	_make_io(sys, "mcu", Vector2i(501, 500), "mcu")
	var data: Dictionary = sys.to_dict()
	# 版本 4 加了每台的 live_state（分屏接管态）；3 是只有 leds/mcus 那版。
	assert_eq(int(data.get("version", 0)), 4, "存档版本应为 4（3 加了 leds/mcus，4 加了 live_state）")
	assert_eq((data.get("leds", []) as Array).size(), 1, "存档里该有一个 LED")
	assert_eq((data.get("mcus", []) as Array).size(), 1, "存档里该有一个主控")
	assert_eq((data.get("robots", []) as Array).size(), 0, "LED/主控不该混进机器人表")

	var sys2 = ENTITY_SYSTEM.new()
	sys2.load_from_dict(data)
	var kinds: Array = []
	for e in sys2._entities:
		kinds.append(str(e.kind))
	assert_has(kinds, "led", "读档后 LED 还在")
	assert_has(kinds, "mcu", "读档后主控还在")
	assert_eq(sys2._entities.size(), 2, "读档不该多建东西")


# ===== 7. 时序图：IO 物品也得落样本（否则面板永远 "no beat yet"、clk 都不显示） =====
# 这两样物品走的是 _step_io_ents 那条独立路径，曾经只跑电路、一条样本都不落，
# 结果 HUD 打开时序面板只能看到空的 "no beat yet"。这里锁住三件事：
#   1. 没被观测时不采样（一次只看一台，灯带几十个也不能全采）
#   2. 被观测后每拍两条样本（上升沿 + 下降沿），clk 是 1/0 交替的方波
#   3. 自动监测清单收下 data_out，位图跟着电平走
func test_io_entities_emit_timing_samples() -> void:
	var sys = ENTITY_SYSTEM.new()
	var pair: Array = _make_io(sys, "mcu", Vector2i(150, 150), "mcu")
	var mcu = pair[0]

	assert_eq(mcu.trace_names, ["data_out"], "监测清单该自动收下 data_out")
	assert_false(bool(mcu.trace_active), "没被观测的 IO 物品不该采样")
	sys.step_beat()
	assert_eq(int(mcu.timing.size()), 0, "没开采样就不该有样本")

	# HUD 打开时序面板 = 开始观测这台
	mcu.trace_active = true
	sys.step_beat()
	assert_eq(int(mcu.timing_beats), 1, "跑一拍就该记一拍")
	assert_eq(int(mcu.timing.size()), 2, "一拍两条样本（上升沿 + 下降沿）")

	for i in 4:
		sys.step_beat()
	assert_eq(int(mcu.timing_beats), 5, "连跑 5 拍")
	assert_eq(int(mcu.timing.size()), 10, "每拍两条样本")
	for i in 5:
		assert_eq(int(mcu.timing[i * 2].x), 1, "第 %d 拍上升沿样本的 clk 该是高" % i)
		assert_eq(int(mcu.timing[i * 2 + 1].x), 0, "第 %d 拍下降沿样本的 clk 该是低" % i)
		# 数据链物品没有动作：move/rotation 两条基础轨恒 0
		assert_eq(int(mcu.timing[i * 2 + 1].y), 0, "IO 物品不该有 move 轨")
		assert_eq(int(mcu.timing[i * 2 + 1].z), 0, "IO 物品不该有 rotation 轨")
	# data_out 恒 1：每条样本的额外轨第 0 位都该是 1
	for i in 10:
		assert_eq(int(mcu.trace_masks[i]) & 1, 1, "第 %d 条样本的 data_out 轨该是高" % i)

	# 主控改 0 之后，新样本的 data_out 轨要跟着落低
	var fb: FakeBundle = pair[1]
	fb.mcu_out = 0
	sys.step_beat()
	var last: int = int(mcu.trace_masks.size()) - 1
	assert_eq(int(mcu.trace_masks[last]) & 1, 0, "data_out 回落之后位图该是 0")


# ===== 8. 观测对象切换：停掉采样的台不再长样本 =====
func test_io_trace_stops_when_not_watched() -> void:
	var sys = ENTITY_SYSTEM.new()
	var led = _make_io(sys, "led", Vector2i(160, 160), "led")[0]
	led.trace_active = true
	sys.step_beat()
	sys.step_beat()
	assert_eq(int(led.timing_beats), 2, "观测中该正常落样本")
	# HUD 关闭面板：这台不再采样
	led.trace_active = false
	var n: int = int(led.timing.size())
	for i in 3:
		sys.step_beat()
	assert_eq(int(led.timing.size()), n, "停止观测后不该再追加样本")


# ===== 9. MCU（IO 物品）的额外轨也要跟着 clk 翻 =====
# MCU 走的是 _step_io_ents / _step_io_low 那条独立路径（不是机器人的逐台/批量），
# 低相位采样前同样要补一次组合求值，否则 clk 直连的输出永远是高相位那个值。
# 用专门的假电路：out 只在 tick_fast() 之后跟着 clk 变（= 真实组合输出的行为），
# 少了那次求值就会一直读到 1。
class FakeTickBundle:
	var clk: int = 0
	var out_level: int = 0
	func set_input(n: String, v: int) -> void:
		if n == "clk":
			clk = 1 if v != 0 else 0
	func tick_fast() -> void:
		out_level = clk
	func output_names() -> Array:
		return ["output_east_0"]
	func input_names() -> Array:
		return ["clk"]
	func has_output(n: String) -> bool:
		return n == "output_east_0"
	func has_input(n: String) -> bool:
		return n == "clk"
	func output_level(n: String) -> int:
		return out_level if n == "output_east_0" else 0
	func input_level(n: String) -> int:
		return clk if n == "clk" else 0
	func read_output_bits(names: Array) -> int:
		var m: int = 0
		for i in names.size():
			if output_level(str(names[i])) != 0:
				m |= 1 << i
		return m
	func beat_ready() -> bool:
		return false


func test_mcu_dir_output_track_follows_clk() -> void:
	var sys = ENTITY_SYSTEM.new()
	var e = sys.spawn_mcu(_w(Vector2i(30, 30)))
	assert_not_null(e, "主控没放上")
	var fb := FakeTickBundle.new()
	e.set_bundle(fb, "fake_tick")
	assert_eq(e.trace_names, ["output_east_0"], "额外轨应当是那个输出口")
	e.trace_active = true
	e.clear_timing()

	for i in 4:
		sys.step_beat()

	assert_gte(int(e.trace_masks.size()), 8, "四拍应当八条样本")
	assert_eq(int(e.trace_masks[0]) & 1, 1, "高相位（clk=1）时那个输出该是 1")
	assert_eq(int(e.trace_masks[1]) & 1, 0,
			"低相位（clk 回落）时该是 0 —— 恒 1 说明采样前没重新求值")
	var saw_low: bool = false
	for i in 2:
		if (int(e.trace_masks[i * 2 + 1]) & 1) == 0:
			saw_low = true
	assert_true(saw_low, "偶数拍的低相位也应当读到低电平")


# ===== 10. clk 每台都要同步：没被观测的台也要在低相位落回 0 =====
# 早先 _step_io_low 只遍历「正在观测」的那几台，于是同一时刻
# 被观测的那台 clk=0、没观测的那台 clk=1 —— 看着就是两台不同步。
func test_clk_low_resets_every_io_entity() -> void:
	var sys = ENTITY_SYSTEM.new()
	var mcu = _make_io(sys, "mcu", Vector2i(120, 120), "mcu")[0]
	var led = _make_io(sys, "led", Vector2i(121, 120), "led")[0]

	#只观测灯珠：主控的 trace_active 是 false（用户切过观测对象就是这个状态）
	led.trace_active = true
	led.clear_timing()

	sys.step_beat_high()
	assert_eq(int(mcu.bundle.input_level("clk")), 1, "高相位：主控 clk 该是 1")
	assert_eq(int(led.bundle.input_level("clk")), 1, "高相位：灯珠 clk 该是 1")

	sys.step_beat_low()
	assert_eq(int(mcu.bundle.input_level("clk")), 0,
			"低相位：没被观测的主控 clk 也该落回 0（否则两台不同步）")
	assert_eq(int(led.bundle.input_level("clk")), 0, "低相位：灯珠 clk 该是 0")

	#再走一整拍，确认两台仍然逐拍一起翻
	for i in 3:
		sys.step_beat_high()
		assert_eq(int(mcu.bundle.input_level("clk")), 1)
		assert_eq(int(led.bundle.input_level("clk")), 1)
		sys.step_beat_low()
		assert_eq(int(mcu.bundle.input_level("clk")), 0)
		assert_eq(int(led.bundle.input_level("clk")), 0)


# ===== 11. 换色必须把「烘焙区块」那份也标脏 =====
# 动画层那份是按 tint 现算的，取消选中会挂回烘焙层；区块里那份如果没重建，
# 就会露回上次烘焙的旧颜色（用户看到的「选中时对、一取消选中又熄灭」）
func test_led_color_change_marks_chunk_dirty() -> void:
	var sys = ENTITY_SYSTEM.new()
	var led = sys.spawn_led(_w(Vector2i(40, 40)))
	assert_not_null(led, "灯珠没放上")
	var chunk: Vector2i = SWCommon.GetChunkPos(led.grid_pos)
	sys._dirty_chunks.clear()

	sys._apply_led_color(led, 7)
	assert_true(sys._dirty_chunks.has(chunk), "换色没标脏所在区块（取消选中会露回旧色）")
	assert_eq(led.draw_item.tint_color, SWRobotActions.led_color(7), "实例 tint 没跟着写")

	#注：烘焙实例块由渲染代理在区块重建时才生成，headless 里拿不到；
	#这里只钉住「tint 与所在区块都标了脏」，重建时自然会用新 tint
