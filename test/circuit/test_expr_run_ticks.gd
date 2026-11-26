extends GutTest
# C++ 侧批量推进（SWExprEval.run_ticks）的等价性对拍。
#
# 用户要求「C++ 侧支持指定一排跑多少次 clk」。这条用例证明 run_ticks(n, clk_slot)
# 与手动「按 clk 当前电平起手、0/1 交替跑 n 个完整周期」的逐位结果完全一致 ——
# 批量接口只省掉跨语言来回，不改变任何时序语义。
#
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd
#       -gdir=res://test/circuit -gprefix=test_expr_run_ticks -gexit

const HARNESS_SCRIPT := preload("res://test/circuit/circuit_test_harness.gd")
const SAVE := "计数器2"

func test_run_ticks_matches_n_clock_cycles() -> void:
	var prog: SWGateProgram = await _load_first_program()
	if prog == null:
		fail_test("存档加载失败，取不到电路")
		return
	var n_in: int = prog.input_slots.size()
	if n_in <= 0:
		pass_test("这条电路没有输入口，跳过时钟驱动对拍")
		return
	var a := _new_ep(prog)
	var b := _new_ep(prog)
	if not a.using_native:
		pass_test("环境里没有原生求值扩展，跳过 run_ticks 对拍")
		return

	# 用第一个输入口当 clk：这里验的是「0/1 交替两相位」的循环写法，
	# 不依赖它是不是真的叫 clk。相位与 C++ 的 run_ticks 一致：第一次 tick 用值数组里
	# 当前的 clk 电平（真实 tick 前时钟元件已经被翻过一次），之后交替。
	# 不能固定从 0 起手：起点 clk=0 时每周期会多一次上升沿，计数器多跳 1。
	var clk: int = prog.input_slots[0]
	var n: int = 5
	var va := _seed(prog)
	var vb := va.duplicate()
	var v0 := va.duplicate()

	var vlo: int = 1 if va[clk] != 0 else 0
	va = a.run_ticks(va, n, clk)
	for _k in n:
		vb[clk] = vlo
		vb = b.tick(vb)
		vb[clk] = 1 - vlo
		vb = b.tick(vb)

	_assert_same(va, vb, "run_ticks(n, clk) 与手动高/低两相位推进不一致")
	assert_eq(a.lock_state, b.lock_state, "批量推进后的寄存器状态与逐拍推进不一致")
	# 防止用例空转：状态必须真的往前走了，否则「两边都没动」也能假通过
	assert_ne(va, v0, "%d 个 clk 周期后电路状态没有变化，这条对拍证明不了什么" % n)

# ---------- 辅助 ----------

func _load_first_program() -> SWGateProgram:
	var harness = HARNESS_SCRIPT.new()
	add_child_autofree(harness)
	await harness.boot_game()
	var data: Dictionary = await harness.load_save(SAVE)
	if data.is_empty():
		return null
	var ctrl = harness.build_layer.layer_system.circuit_control
	var guard := 0
	while guard < 3000 and ctrl._cpu_backends.is_empty():
		guard += 1
		await get_tree().process_frame
	if ctrl._cpu_backends.is_empty():
		return null
	var cid = ctrl._cpu_backends.keys()[0]
	return ctrl._cpu_backends[cid]["prog"]

func _new_ep(prog: SWGateProgram) -> SWExprProgram:
	var b := SWExprBuilder.new()
	b.enable_native = true
	return b.build(prog, [])

# 上电态：所有 slot 先清零，再给输入口铺一层确定的非全零图样。
# 全零会让「什么都没动」也能通过，这里刻意让它有事可做。
func _seed(prog: SWGateProgram) -> PackedInt32Array:
	var vals := PackedInt32Array()
	vals.resize(prog.slot_count)
	vals.fill(0)
	var ins := prog.input_slots
	for i in ins.size():
		vals[ins[i]] = (i * 5 + 1) & 1
	return vals

func _assert_same(a: PackedInt32Array, b: PackedInt32Array, msg: String) -> void:
	assert_eq(a.size(), b.size(), msg + "（长度不同）")
	var diff := 0
	var first := -1
	for i in mini(a.size(), b.size()):
		if a[i] != b[i]:
			diff += 1
			if first < 0:
				first = i
	assert_eq(diff, 0, "%s（%d 处，首个 slot=%d）" % [msg, diff, first])
