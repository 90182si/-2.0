extends GutTest
# 整拍原生（SWRobotBeat）与逐函数路径的**逐拍对拍**。
#
# 同一份电路建两份独立 bundle（各持 runtime / 寄存器状态）：
#   A = use_beat=false，走原来的 set_input + tick_fast + read_output_bits
#   B = use_beat=true，走 SWRobotBeat 的整拍原生实现
# 每拍给相同的检测码，逐拍比对：
#   - 方向码（读的是上一拍输出）
#   - 动作位图
#   - 寄存器 Q 串
# 用带寄存器的真实电路，所以同时覆盖「锁存的时钟相位」一致性
# （这是最容易差半拍的地方：低相位必须 tick 一次把 last_clk 归零）。
#
# 跑法：godot --headless --path . -s addons/gut/gut_cmdln.gd
#       -gdir=res://test/circuit -gprefix test_robot_beat_parity -gexit

const CIR_MANAGER := preload("res://domain/circuit/sw_cir_manager.gd")
const ACTIONS := preload("res://domain/entity/sw_robot_actions.gd")

const CIRCUIT := "机器人测试3"
const STEPS := 300


# 递归关掉整拍原生（SWCircuitSet 是多电路复合包，要逐条关）
func _no_beat(b) -> void:
	if b == null:
		return
	if b.get("bundles") != null:
		for c in b.bundles:
			_no_beat(c)
		return
	b.use_beat = false


# 老路径的上升沿相位：写 8 个 res 口 -> clk 0/1 各 tick 一次 -> 读动作位图
func _old_high(b, code: int) -> int:
	b.write_input_bits(ACTIONS.RES_PORT_NAMES, code, ACTIONS.DETECT_COUNT - 1)
	b.set_input("clk", 0)
	b.tick_fast()
	b.set_input("clk", 1)
	b.tick_fast()
	return int(b.read_output_bits(ACTIONS.ACTION_NAMES))


# 老路径的方向码（与实体层 _read_sig_dir 同口径）
func _old_sig_dir(b) -> int:
	var bits: int = int(b.read_output_bits(ACTIONS.SIG_DIR_NAMES))
	var dir: int = 0
	for i in ACTIONS.SIG_DIR_COUNT:
		if (bits & (1 << i)) != 0:
			dir |= ACTIONS.sig_weight(i)
	return dir


func test_beat_parity() -> void:
	if not ClassDB.class_exists(&"SWRobotBeat"):
		pending("SWRobotBeat 未编进 GDExtension，跳过对拍")
		return
	var a = CIR_MANAGER.load_bundle(CIRCUIT)
	var b = CIR_MANAGER.load_bundle(CIRCUIT)
	assert_not_null(a, "A 加载失败")
	assert_not_null(b, "B 加载失败")
	if a == null or b == null:
		return
	_no_beat(a)
	var ok: bool = bool(b.prepare_beat(ACTIONS.ACTION_NAMES, ACTIONS.SIG_DIR_NAMES,
			ACTIONS.RES_PORT_NAMES))
	assert_true(ok, "B 应该能走整拍原生（电路要走表达式 DAG + 原生求值）")
	assert_true(bool(b.beat_ready()), "beat_ready 应为 true")
	if not ok:
		return

	var dirs_a := PackedInt32Array()
	var dirs_b := PackedInt32Array()
	var masks_a := PackedInt32Array()
	var masks_b := PackedInt32Array()
	var qs_a := PackedStringArray()
	var qs_b := PackedStringArray()
	var first_bad: int = -1
	for step in STEPS:
		#确定的伪输入：每 7 拍换一次检测码，让 8 个方向的 res 位都轮着翻转
		var code: int = (step / 7) % 256
		#方向码必须在 step 之前读：它读的是**上一拍**的输出
		dirs_a.append(_old_sig_dir(a))
		dirs_b.append(int(b.beat_sig_dir()))
		masks_a.append(_old_high(a, code))
		masks_b.append(int(b.beat_step_high(code)))
		#低相位：clk 回落到 0（老路径只写电平、不 tick）
		a.set_input("clk", 0)
		b.beat_step_low()
		qs_a.append(str(a.reg_q_text()))
		qs_b.append(str(b.reg_q_text()))
		if first_bad < 0 and (dirs_a[step] != dirs_b[step] \
				or masks_a[step] != masks_b[step] or qs_a[step] != qs_b[step]):
			first_bad = step

	gut.p("PARITY steps=%d first_bad=%d" % [STEPS, first_bad])
	gut.p("PARITY dir_a=%s" % str(dirs_a.slice(0, 12)))
	gut.p("PARITY dir_b=%s" % str(dirs_b.slice(0, 12)))
	gut.p("PARITY mask_a=%s" % str(masks_a.slice(0, 12)))
	gut.p("PARITY mask_b=%s" % str(masks_b.slice(0, 12)))
	gut.p("PARITY q_a=%s" % str(qs_a.slice(0, 6)))
	gut.p("PARITY q_b=%s" % str(qs_b.slice(0, 6)))

	#先把「这条电路到底有没有在动」证出来，否则两边都是全 0 也会'通过'
	var nz: int = 0
	var nrot: int = 0
	for m in masks_a:
		if m != 0:
			nz += 1
		if (m & ACTIONS.ROT_MASK) != 0:
			nrot += 1
	assert_gt(nz, 0, "300 拍里一个动作都没有，对拍没有意义")
	assert_gt(nrot, 0, "300 拍里一次转向都没有，方向码没接进电路")

	assert_eq(first_bad, -1, "第一个分歧的拍号（-1 = 全程逐位一致）")
	assert_eq(dirs_a, dirs_b, "方向码逐步一致")
	assert_eq(masks_a, masks_b, "动作位图逐步一致")
	assert_eq(str(qs_a), str(qs_b), "寄存器 Q 逐步一致")


# 反向验证：把检测码整字节取反喂给原生路径，动作位图必须被改变。
# 否则说明「对拍一致」只是因为检测码根本没影响输出（测试本身失效）。
func test_code_actually_drives_circuit() -> void:
	if not ClassDB.class_exists(&"SWRobotBeat"):
		pending("SWRobotBeat 未编进 GDExtension，跳过")
		return
	var b = CIR_MANAGER.load_bundle(CIRCUIT)
	assert_not_null(b, "加载失败")
	if b == null:
		return
	if not bool(b.prepare_beat(ACTIONS.ACTION_NAMES, ACTIONS.SIG_DIR_NAMES,
			ACTIONS.RES_PORT_NAMES)):
		pending("该电路走不了整拍原生，跳过")
		return
	var diff: int = 0
	for step in 64:
		var code: int = (step / 7) % 256
		var m0: int = int(b.beat_step_high(code))
		b.beat_step_low()
		var m1: int = int(b.beat_step_high(code ^ 0xFF))
		b.beat_step_low()
		if m0 != m1:
			diff += 1
	gut.p("REVERSE differ_beats=%d / 64" % diff)
	assert_gt(diff, 0, "翻转检测码一个都没改变输出：检测通道没接进这条电路，对拍无效")
