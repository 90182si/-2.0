extends GutTest
# 性能面板「clk 频率滑动条」与高频档批量推进的接线验收。
#
# 用户要求「性能面板添加设置 clk 频率的滑动条」，随后又要求
# 「clk 频率超过 30 就使用 run_ticks，比如 clk 为 3000，那每次 run_ticks 就是 100」。
# 这里验三件事：
#   1. 面板真的把滑动条的值写到了节拍器 period_sec（机器人场景）——
#      历史上 _get_robot_tick() 只看 get_tree().current_scene，面板被单独实例化时
#      会静默返回 null，表现为「拉滑动条完全没反应」；
#   2. 频率 → 推进节奏的换算：≤30Hz 按相位推进，>30Hz 固定每秒 30 次、每次 hz/30 拍；
#   3. 批量推进真的让电路多走拍（clk slot 解析 + run_ticks 驱动时钟），不是空转。
#
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd
#       -gdir=res://test/circuit -gprefix=test_clock_hz -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const ROBOT_SCENE := "res://scene/robot/sw_robot_scene.tscn"
const LOGIC_SCENE := "res://scene/logic/sw_logic_scene.tscn"
#1 个时钟 + 8 个寄存器的小存档：批量推进要同时有「可驱动的时钟」和「会被锁存的寄存器」
const BATCH_SAVE := "计数器"

func test_slider_writes_robot_period() -> void:
	var s: Node = (load(ROBOT_SCENE) as PackedScene).instantiate()
	add_child_autofree(s)
	await wait_process_frames(3)
	var tick: Node = s.get_node_or_null("SWRobotTick")
	assert_not_null(tick, "场景里没有 SWRobotTick")
	var mon: Node = s.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(mon, "场景里没有 SWPerformanceMonitor")
	mon.call("expandMonitor", true)
	await wait_process_frames(2)

	var row: Node = mon.get_node_or_null("StatsContainer/StatsDisplay/ClockHzRow")
	assert_not_null(row, "面板里没有 ClockHzRow（滑动条没建出来）")
	var slider: HSlider = null
	for c in row.get_children():
		if c is HSlider:
			slider = c
	assert_not_null(slider, "ClockHzRow 里没有 HSlider")

	# 滑动条位置是对数刻度，读数要换算回 Hz 才能跟节拍器比
	# 初值必须反映节拍器当前频率（1 / period_sec），不能是个无关的默认值
	assert_almost_eq(float(mon.call("slider_to_hz", float(slider.value))),
			1.0 / float(tick.get("period_sec")), 0.5,
			"滑动条初值与节拍器实际频率不一致")

	slider.value = float(mon.call("hz_to_slider", 100.0))
	await wait_process_frames(1)
	assert_almost_eq(float(tick.get("period_sec")), 0.01, 0.0005,
			"拉到 100Hz 没写到 period_sec")

	slider.value = float(mon.call("hz_to_slider", 20.0))
	await wait_process_frames(1)
	assert_almost_eq(float(tick.get("period_sec")), 0.05, 0.0005,
			"拉到 20Hz 没写到 period_sec")

func test_build_system_clock_roundtrip() -> void:
	var sys = await _boot_logic_system()
	assert_not_null(sys, "场景里取不到建筑层系统")
	assert_true(sys.has_method("set_clock_hz"), "建筑层系统没有 set_clock_hz")
	assert_true(sys.has_method("get_clock_hz"), "建筑层系统没有 get_clock_hz")
	for hz in [3000.0, 120.0, 60.0, 30.0, 8.0]:
		sys.set_clock_hz(hz)
		assert_almost_eq(sys.get_clock_hz(), hz, 0.5,
				"set_clock_hz(%s) 之后 get_clock_hz 取不回来" % str(hz))

func test_dispatch_rule_above_30hz() -> void:
	var sys = await _boot_logic_system()
	assert_not_null(sys, "场景里取不到建筑层系统")
	# ≤30Hz：按相位推进。一周期两相位，所以间隔是 1/(2·hz)，一次只跑一拍
	sys.set_clock_hz(30.0)
	assert_eq(int(sys.get("clk_gap_usec")), 16667, "30Hz 的推进间隔应当是一周期两相位")
	assert_eq(int(sys.get_cycles_per_step()), 1, "30Hz 不该走批量推进")
	sys.set_clock_hz(10.0)
	assert_eq(int(sys.get("clk_gap_usec")), 50000, "10Hz 的推进间隔应当是 1/(2·10) 秒")
	assert_eq(int(sys.get_cycles_per_step()), 1, "10Hz 不该走批量推进")

	# >30Hz：固定每秒 30 次推进，一次跑 hz/30 拍（用户口径：3000Hz → 每次 100 拍）。
	# 闸门取 32Hz（31250us）而不是 30：帧量化会让 60fps 下 2 帧（33.34ms）刚好踩在
	# 33333us 边缘，一旦有轻微抖动就掉到 3 帧一次（实测只跑到 2400 拍/秒）。
	sys.set_clock_hz(3000.0)
	assert_eq(int(sys.get("clk_gap_usec")), 31250, "高频档闸门应当比 30Hz 密一点，抵掉帧量化")
	assert_eq(int(sys.get_cycles_per_step()), 100, "3000Hz 应当是每次 100 拍")
	sys.set_clock_hz(60.0)
	assert_eq(int(sys.get_cycles_per_step()), 2, "60Hz 应当是每次 2 拍")

	# 上限 100MHz：100000000/30 = 3333333 拍/次（面板滑动条拉到顶就是它）
	sys.set_clock_hz(100000000.0)
	assert_almost_eq(sys.get_clock_hz(), 100000000.0, 0.5, "上限应当是 100MHz")
	assert_eq(int(sys.get_cycles_per_step()), 3333333, "100MHz 应当是每次 3333333 拍")
	# 333 万拍一次跑完会把整帧（甚至几秒）吃完：必须被单帧预算钳住，
	# 实际跑多少由「实际刷新率」读数如实显示
	var clamped: int = int(sys.call("_clamp_cycles", 3333333))
	assert_gt(clamped, 0, "预算钳制不该把拍数压到 0")
	assert_lt(clamped, 3333333, "100MHz 的批量拍数必须被单帧预算钳住（否则界面会冻住）")
	# 还没测过单拍成本时用 256 封顶（之前 4096：大电路 86µs/拍 → 首拍直接卡 350ms）
	assert_eq(clamped, 256, "首拍（未测得单拍成本）应当封顶 256 拍")
	# 预算只钳批量拍：≤30Hz 的单拍路径不能被它改（低频档语义零变化）
	assert_eq(int(sys.call("_clamp_cycles", 1)), 1, "单拍路径不该被预算钳制改动")

	# 非整除的频率不能永远少算：45Hz 摊平后连续 90 次推进的总拍数 ≈ 135
	sys.set_clock_hz(45.0)
	var total: int = 0
	for i in 90:
		total += int(sys.call("_take_cycles"))
	assert_almost_eq(float(total), 135.0, 1.5, "45Hz 摊平后的总拍数不对（零头被丢了）")

func test_actual_hz_window_settles() -> void:
	var sys = await _boot_logic_system()
	assert_not_null(sys, "场景里取不到建筑层系统")
	assert_true(sys.has_method("get_actual_hz"), "建筑层系统没有 get_actual_hz（面板读不到实际刷新率）")
	# 窗口结算直接用假时间戳验：300 个相位（=150 个完整 clk 周期）在 0.5s 内跑完 → 300Hz。
	# 不靠真实挂钟，避免 headless 抖动让读数不稳定
	sys.set("_hz_ticks", 300)
	sys.set("_hz_win_usec", 0)
	sys.set("_actual_hz", 0.0)
	sys.call("_settle_actual_hz", 1000)
	assert_almost_eq(float(sys.get("_actual_hz")), 0.0, 0.001, "首帧只是起窗口，不该出读数")
	sys.call("_settle_actual_hz", 1000 + 500000)
	assert_almost_eq(float(sys.get_actual_hz()), 300.0, 0.5,
			"150 个周期 / 0.5s = 300Hz，窗口结算算错了")
	assert_eq(int(sys.get("_hz_ticks")), 0, "结算后窗口计数要清零，不能累到下个窗口")

func test_clock_hz_label_wide_enough_for_100mhz() -> void:
	# 用户反馈：clk 读数显示不全、像被滑动条盖住。根因是标签宽度写死 92px，
	# 装不下「clk 100.00 MHz」（clip_text=true 直接把尾巴裁掉）。
	# 这里用真实布局验收：最长读数所需的像素宽必须 ≤ 标签实际宽度。
	var s: Node = (load(ROBOT_SCENE) as PackedScene).instantiate()
	add_child_autofree(s)
	await wait_process_frames(3)
	var mon: Node = s.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(mon, "场景里没有 SWPerformanceMonitor")
	mon.call("expandMonitor", true)
	await wait_process_frames(2)
	var row: Node = mon.get_node_or_null("StatsContainer/StatsDisplay/ClockHzRow")
	assert_not_null(row, "面板里没有 ClockHzRow")
	if row == null:
		return
	var lbl: Label = null
	var slider: HSlider = null
	for c in row.get_children():
		if c is Label:
			lbl = c
		elif c is HSlider:
			slider = c
	assert_not_null(lbl, "ClockHzRow 里没有读数标签")
	assert_not_null(slider, "ClockHzRow 里没有 HSlider")
	if lbl == null or slider == null:
		return
	# 拉到顶：这就是最长的读数（clk 100.00 MHz）
	slider.value = slider.max_value
	await wait_process_frames(2)
	assert_true(lbl.text.ends_with("MHz"), "100MHz 的读数应当显示 MHz 单位（实际 %s）" % lbl.text)
	var f: Font = lbl.get_theme_font("font")
	if f == null:
		pass_test("headless 取不到主题字体，跳过宽度验收")
		return
	var fs: int = lbl.get_theme_font_size("font_size")
	var need: float = f.get_string_size(lbl.text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
	assert_true(need > 0.0, "量不出读数宽度（字体没加载？）")
	assert_true(float(lbl.size.x) >= need - 1.0,
			"读数「%s」需要 %dpx，标签只有 %dpx —— 会被裁掉" % [lbl.text, need, lbl.size.x])

func test_high_hz_batches_circuit_advance() -> void:
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var data: Dictionary = await harness.load_save(BATCH_SAVE)
	if data.is_empty():
		pass_test("存档 %s 不存在，跳过批量推进验证" % BATCH_SAVE)
		return
	var sys = harness.build_layer.layer_system
	var ctrl = sys.circuit_control
	# headless 视口是空矩形：不关视野裁剪，整条电路会被当成「看不见」而跳过求值
	ctrl.view_cull_enabled = false
	var guard := 0
	while guard < 3000 and ctrl._cpu_backends.is_empty():
		guard += 1
		await get_tree().process_frame
	assert_false(ctrl._cpu_backends.is_empty(), "存档没编译出任何电路后端")
	var clocks: Array[SWBuildItemDefine] = []
	clocks.assign(sys.clockBuildArr.keys())
	assert_gt(clocks.size(), 0, "存档里没有时钟元件，批量推进无从验证")

	# ① clk slot 必须解析出来。这里最容易写错（时钟是组件槽、寄存器读的是 net 槽）：
	#    解析失败时批量会静默退回逐拍，表现就是「拉到 3000Hz 一点没变快」。
	var cid = null
	for k in ctrl._cpu_backends.keys():
		if int(ctrl._cpu_backends[k].get("clk_slot", -1)) > 0:
			cid = k
			break
	assert_not_null(cid, "没有解析出可驱动的 clk slot：批量推进根本没生效（会静默退回逐拍）")
	var cb: Dictionary = ctrl._cpu_backends[cid]
	var expr: SWExprProgram = cb["expr"]
	assert_not_null(expr, "这个电路没有表达式 DAG 后端，批量推进会退回逐拍")
	assert_true(expr.using_native, "没有原生求值扩展，批量推进会退回 GDScript 逐拍循环")

	# ② 批量 n 个完整周期 == 逐拍 2n 次派发（每次翻一次时钟 = 半个周期）。
	#    只断言「状态变了」不够：退回逐拍也会变，这条对拍才能证明拍数真的算对。
	#    n 取 7：这条存档的计数器 4 拍一个循环，7 拍一定离开起点，不会假通过。
	var n: int = 7
	var seeds: Array[SWBuildItemDefine] = clocks.duplicate()
	var ev0: PackedInt32Array = cb["expr_vals"].duplicate()
	var ls0: PackedInt32Array = expr.lock_state.duplicate()
	var q0 := _q_of(ls0)
	# 真实 sys.tick 在求值前会把时钟元件翻一次，这里照做
	clocks[0].onPressed(true)
	ctrl.buildSignalsChanged(seeds, false, false, n)
	var qa := _q_of(expr.lock_state)
	# 回滚到起点
	_restore_lock(expr, ls0)
	cb["expr_vals"] = ev0
	clocks[0].onPressed(true)   # 再翻一次，回到 A 的起跑相位
	for i in n * 2:
		clocks[0].onPressed(true)
		ctrl.buildSignalsChanged(seeds, false, false, 1)
	var qb := _q_of(expr.lock_state)
	assert_eq(qa, qb, "批量 %d 周期的寄存器终态与逐拍 %d 次派发不一致" % [n, n * 2])
	assert_ne(qa, q0, "%d 个 clk 周期后寄存器状态没变，这条对拍证明不了什么" % n)

	# ③ 一次推进 100 拍要真的算 100 拍（不是退回 1 拍后把请求值记成 100）。
	# dbg_advance_cycles 是全场景所有 backend 的推进拍数之和：被批量驱动的时钟电路记 100，
	# 场景里其它 clk_slot<0 的电路各记 1（_expr_advance 对无驱动时钟的电路只推一拍）。
	# 「计数器」存档是多电路场景，故总数 = 100 + 其它电路数（实测 102）。退回逐拍时总数只会
	# 等于电路数（个位数），远小于 100——用 >=100 即可钉死「批量真把 100 拍传下去了」，
	# 寄存器终态对拍（上面 qa==qb）已另行证明逐拍语义一致。
	ctrl.dbg_advance_cycles = 0
	ctrl.buildSignalsChanged(seeds, false, false, 100)
	assert_true(ctrl.dbg_advance_cycles >= 100, "批量入口没把 100 拍传下去（退回逐拍会只记电路数）")
	# 实测刷新率记账：只算「被时钟驱动」的电路推进的相位数。
	# 这条存档有 clk_slot=-1 的电路（探针实测 [604,-1]），它会把 dbg_batch_applied 覆盖成
	# false——旧实现照那个标志记账，100MHz 只剩下 15Hz，比真实值低两个量级。
	assert_eq(int(ctrl.dbg_clk_phases), 200, "批量 100 周期应当记 200 个相位（面板靠它算实际刷新率）")

func test_tc_kernel_check_in_performance_panel() -> void:
	# TC 内核开关要能在性能面板找到（clk 滑条正下方），与时序面板共用同一全局旗标、
	# 勾选态双向同步。用户反馈「在性能面板没找到 TC 事件内核」→ 补这个位置的验收。
	var flag_before: bool = SWDefine.tc_sim_enabled
	var s: Node = (load(ROBOT_SCENE) as PackedScene).instantiate()
	add_child_autofree(s)
	await wait_process_frames(3)
	var mon: Node = s.get_node_or_null("SWPerformanceMonitor")
	assert_not_null(mon, "场景里没有 SWPerformanceMonitor")
	mon.call("expandMonitor", true)
	await wait_process_frames(2)

	var check: CheckButton = mon.get_node_or_null("StatsContainer/StatsDisplay/TcKernelCheck")
	assert_not_null(check, "性能面板里没有 TcKernelCheck（TC 开关没建出来）")
	var box: Node = mon.get_node_or_null("StatsContainer/StatsDisplay")
	var row: Node = box.get_node_or_null("ClockHzRow")
	assert_not_null(row, "面板里没有 ClockHzRow")
	assert_eq(check.get_index(), row.get_index() + 1, "TC 开关应紧跟 clk 滑条那一行下面")
	assert_eq(check.button_pressed, flag_before, "初值应反映当前全局旗标")

	# 拨动 → 写全局旗标
	check.button_pressed = not flag_before
	await wait_process_frames(1)
	assert_eq(SWDefine.tc_sim_enabled, not flag_before, "拨动没写到 SWDefine.tc_sim_enabled")

	# 外部改旗标（模拟在时序面板拨动）→ 面板勾选态经 _process 同步回来
	SWDefine.tc_sim_enabled = flag_before
	await wait_process_frames(2)
	assert_eq(check.button_pressed, flag_before, "外部旗标变化没同步回面板勾选态")

	# 恢复旗标，避免影响其它用例
	SWDefine.tc_sim_enabled = flag_before

# ---------- 辅助 ----------

# 锁存状态里只取 Q（偶数下标；奇数是 last_clk，两条路径收尾相位可能不同）
func _q_of(ls: PackedInt32Array) -> PackedInt32Array:
	var out := PackedInt32Array()
	for i in range(0, ls.size(), 2):
		out.append(ls[i])
	return out

# 把 register 的 q/last_clk 恢复到快照（对拍两路从同一起点跑）
func _restore_lock(expr: SWExprProgram, ls: PackedInt32Array) -> void:
	var n: int = ls.size() / 2
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	q.resize(n)
	lc.resize(n)
	for i in n:
		q[i] = ls[i * 2]
		lc[i] = ls[i * 2 + 1]
	expr.set_lock_state(q, lc)

func _boot_logic_system():
	var s: Node = (load(LOGIC_SCENE) as PackedScene).instantiate()
	add_child_autofree(s)
	await wait_process_frames(3)
	var lm = s.get_node_or_null("SWLayerManager")
	if lm == null:
		return null
	return lm.buildLayer.layer_system
