# 主线程空闲模式（节拍调度不再由主线程执行）
#
# 背景：IO 链已交给 P7 runner 子线程自己跑，场景里没有机器人组时，
# 主线程不该再逐半拍调 step_beat_high/low —— 它只该在渲染帧「取数据 + 刷新物品」。
# 本测试用鸭子类型假系统验证模块层的三条口径：
#   1. main_beat_idle() = true 且拍率不高：advance 只发相位、拍数照记，绝不碰实体层；
#   2. 空闲模式下高拍率：只补发帧末最终电平（不逐沿洪泛信号）；
#   3. main_beat_idle() = false：旧路径原样保留（step_beat_high/low 逐半拍调用）。
extends GutTest

const TICK := preload("res://entity/tick/modules/sw_robot_tick_module.gd")


class FakeSys:
	# _write_beat_period 会按属性名写这两个字段（鸭子类型口径与真实系统一致）
	var beat_period_sec: float = 0.0
	var io_runner_half_us: int = 20000
	var idle: bool = true
	var high: int = 0
	var low: int = 0

	func main_beat_idle() -> bool:
		return idle

	func step_beat_high() -> void:
		high += 1

	func step_beat_low() -> int:
		low += 1
		return 0


func _new_tick(sys) -> SWRobotTickModule:
	var t: SWRobotTickModule = TICK.new()
	t.set_period(0.02)
	t.bind_entity_system(sys)
	t.frame_budget_usec = 0  # 关掉前馈钳制，专测调度口径
	return t


func test_idle_mode_skips_entity_stepping() -> void:
	var sys := FakeSys.new()
	sys.idle = true
	var t := _new_tick(sys)
	# 0.1s / 半拍 0.01s = 10 个半拍 = 5 拍
	var phases: Array = []
	t.set_phase_listener(func(high: bool): phases.append(high))
	t.advance_manual(0.1)
	assert_eq(t.get_beat_count(), 5, "空闲模式拍数要照记（面板/时序口径不变）")
	assert_eq(sys.high, 0, "空闲模式不该调 step_beat_high（那是主线程执行节拍）")
	assert_eq(sys.low, 0, "空闲模式不该调 step_beat_low")
	assert_eq(phases, [true, false, true, false, true, false, true, false, true, false],
			"相位要逐半拍交替发出去（分屏/时序靠它）")


func test_idle_high_rate_emits_only_final_phase() -> void:
	var sys := FakeSys.new()
	sys.idle = true
	var t := _new_tick(sys)
	var phases: Array = []
	t.set_phase_listener(func(high: bool): phases.append(high))
	# 0.5s / 半拍 0.01s = 50 半拍，超过逐沿上限（16）→ 只补发帧末最终电平
	t.advance_manual(0.5)
	assert_eq(t.get_beat_count(), 25, "拍数照记（高拍率也不丢拍）")
	assert_eq(phases, [false], "高拍率只发帧末电平，不逐沿洪泛（主线程不被信号淹没）")
	assert_eq(sys.high + sys.low, 0, "仍不碰实体层")


func test_busy_mode_keeps_old_path() -> void:
	var sys := FakeSys.new()
	sys.idle = false
	var t := _new_tick(sys)
	t.advance_manual(0.1)
	assert_eq(t.get_beat_count(), 5, "非空闲模式拍数口径不变")
	assert_eq(sys.high, 5, "非空闲模式仍要逐半拍推实体层")
	assert_eq(sys.low, 5, "非空闲模式仍要逐半拍推实体层")


func test_idle_mode_does_not_begin_batch() -> void:
	var sys := FakeSys.new()
	sys.idle = true
	var t := _new_tick(sys)
	# 一帧多拍也不该进批量推进（没有主线程动作要攒）
	t.advance_manual(1.0)
	assert_eq(t.get_beat_count(), 50, "1s / 半拍 0.01s = 100 半拍 = 50 拍")
	assert_eq(sys.high + sys.low, 0, "空闲模式任何拍都不该落到实体层")