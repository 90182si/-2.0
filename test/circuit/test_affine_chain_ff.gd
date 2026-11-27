extends GutTest

# P2 扩展 · 耦合链组合仿射矩阵幂快进（SWAffineChainFF）的数学正确性 + 安全守卫。
#
# 关键实测结论（_tmp_affprobe 诊断）：真实 led.swcir / mcu.swcir 的「整拍映射」是
# **非线性**的——即便孤立单台 LED（无耦合、input_west 恒 0）叠加性 f(e0⊕e1)==f(e0)⊕f(e1)⊕z
# 也失败（11/15 基向量对破坏）；MCU ripple 进位含 AND、LED 输出耦合含 AND。单电路
# SWFastForward 的 tier2 分类只验「clk 冻结、单 tick、寄存器次态对 Q 仿射」，不覆盖
# 两相位整拍 + 数据时钟 + 输出→邻居耦合的非线性。故组合仿射矩阵幂**不适用真实主场景**，
# 引擎的叠加性抽检守卫必须把它拒掉（disabled 回退逐拍），绝不能静默算错。
#
# 本套件证明两件事：
#   ① 矩阵幂数学本身正确（手工构造已知 GF(2) 仿射映射，_state_after 对拍逐拍迭代）；
#   ② 安全守卫正确（真实非线性链被拒、机器人动作被拒、状态维超限被拒）。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const AFF := preload("res://domain/circuit/sim/sw_affine_chain_ff.gd")


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _scene(nled: int):
	var sys = SYS.new()
	sys.io_batch_enabled = true
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in nled:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	return [sys, mcu]


# ---- ① 矩阵幂数学：手工 GF(2) 线性映射 s0'=s1, s1'=s2, s2'=s0⊕s1（dim=3, z=0）----
# 增广矩阵 M（4 行，awords=1）：row0=bit1, row1=bit2, row2=bit0|bit1, row3=bit3。
func _manual(s: int, n: int) -> int:
	for i in n:
		var s0: int = s & 1
		var s1: int = (s >> 1) & 1
		var s2: int = (s >> 2) & 1
		s = (s1) | (s2 << 1) | ((s0 ^ s1) << 2)
	return s


func _mk_math_engine():
	var eng = AFF.new()
	eng.dim = 3
	eng._words = 1
	eng._awords = 1
	var M: Array = []
	for row in [2, 4, 3, 8]:
		var r := PackedInt64Array()
		r.resize(1)
		r[0] = row
		M.append(r)
	eng._powers = [M]
	eng._ready = true
	return eng


func _s0arr(s: int) -> PackedInt64Array:
	var a := PackedInt64Array()
	a.resize(1)
	a[0] = s
	return a


func test_matrix_power_matches_iteration() -> void:
	var eng = _mk_math_engine()
	for s0 in [0, 1, 5, 7]:
		for n in [0, 1, 2, 3, 5, 10, 100, 1000]:
			var pred: PackedInt64Array = eng._state_after(_s0arr(s0), n)
			assert_eq(int(pred[0]), _manual(s0, n),
					"矩阵幂 s0=%d n=%d 应等于逐拍迭代" % [s0, n])
	pass_test("dim=3 线性映射 4×8 组 (s0,n) 矩阵幂与逐拍迭代逐位一致")


func test_matrix_power_homomorphism_and_large_jump() -> void:
	var eng = _mk_math_engine()
	var s0: int = 5
	var a: int = 1000
	var b: int = 2345
	var via_ab: PackedInt64Array = eng._state_after(eng._state_after(_s0arr(s0), a), b)
	var direct: PackedInt64Array = eng._state_after(_s0arr(s0), a + b)
	assert_eq(str(via_ab), str(direct), "矩阵幂应满足 homomorphism f(a+b)=f(b)∘f(a)")
	# 百万拍大跳：与「按周期归约后的逐拍迭代」一致（dim3 线性映射周期整除 7）
	var big: int = 1000000
	var pred: PackedInt64Array = eng._state_after(_s0arr(s0), big)
	# 用 homomorphism 把 big 拆成可迭代的小段验证落点
	var ref: int = s0
	var rem: int = big
	while rem > 0:
		var step: int = mini(rem, 1000)
		ref = _manual(ref, step)
		rem -= step
	assert_eq(int(pred[0]), ref, "百万拍大跳落点应与分段逐拍迭代一致")
	pass_test("homomorphism + 百万拍大跳落点正确")


func test_mat_mul_associative() -> void:
	var eng = _mk_math_engine()
	var M: Array = eng._powers[0]
	var M2: Array = eng._mat_mul(M, M)
	var M3a: Array = eng._mat_mul(M2, M)
	var M3b: Array = eng._mat_mul(M, M2)
	assert_eq(str(M3a), str(M3b), "GF(2) 矩阵乘应满足结合律")
	# M^3 作用在 s0 上应等于迭代 3 次
	var v := PackedInt64Array()
	v.resize(1)
	v[0] = 5 | (1 << 3)
	var out: PackedInt64Array = eng._mat_vec(M3a, v)
	assert_eq(int(out[0]) & 7, _manual(5, 3), "M^3·v 应等于迭代 3 次")
	pass_test("矩阵乘结合律 + M^3 作用正确")


# ---- ② 安全守卫：真实非线性链必须被拒（disabled 回退），绝不静默算错 ----
func test_guard_rejects_nonaffine_real_chain() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(4)
	var sys = sc[0]
	var eng = AFF.new()
	eng.sys = sys
	eng.enabled = true
	assert_false(eng.advance(1), "真实 MCU→LED 链非线性，应被叠加性守卫拒绝")
	assert_true(eng.disabled, "非仿射应置 disabled 回退逐拍")
	assert_true(eng.fail_reason.contains("not affine"),
			"fail_reason 应说明非仿射（实际=%s）" % eng.fail_reason)
	pass_test("真实非线性链被守卫拒绝（reason=%s）" % eng.fail_reason)


func test_robot_falls_back() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(2)
	var sys = sc[0]
	var rob = sys.call("spawn_mcu", _w(Vector2i(0, 5)))
	sys.call("bind_circuit", rob, "mcu")
	rob.is_io = false
	var eng = AFF.new()
	eng.sys = sys
	assert_false(eng.advance(100), "有机器人动作应拒绝")


func test_dim_limit_falls_back() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过")
		return
	var sc = _scene(4)
	var sys = sc[0]
	var eng = AFF.new()
	eng.sys = sys
	eng.max_dim = 1
	assert_false(eng.advance(10), "状态维超限应拒绝")
	assert_true(eng.disabled, "超限应置 disabled")
