extends GutTest
# 后台生成（放置 → 子线程建 glue/runner → 生成完再起步）的守卫。
# 验证四件事：
#   1. 放置后不立即跑：先进「生成中」，IO 台整体暂停（beat_ticks 不涨、不走 P6 同步重建）；
#   2. 生成完成后下一帧才起步：安装 glue/runner 并 start，之后快照正常送达；
#   3. 生成途中又放置：旧代次作废、按新表重新生成，最终把新台也装进去；
#   4. 关开关能取消在做的生成，重新打开能再次提交。

const SYS := preload("res://entity/sw_entity_layer_system.gd")


func _w(c: Vector2i) -> Vector2i:
	var gs: Vector2i = SWDefine.GRID_SIZE
	return Vector2i(c.x * gs.x, c.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir")) \
		and FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir"))


func _make() -> Array:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.led_color_at_render_enabled = false
	sys.io_beat_full_enabled = true
	sys.io_beat_runner_enabled = true
	sys.io_runner_half_us = 2000  # 2ms 半拍，等拍快一点
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in 4:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	return [sys, mcu]


# 推一个完整拍（两相位）+ 两段 dir/flush：用来验证「生成中 IO 台确实没跑」
func _beat(sys) -> void:
	sys.call("_step_io_ents")
	sys.call("_step_dir_links", true)
	sys.call("_flush_io_dirty", true)
	sys.call("_step_io_low")
	sys.call("_step_dir_links", false)
	sys.call("_flush_io_dirty", false)


# 驱动帧边界直到生成完成（或超时）。返回 [ok, 帧数]
func _wait_compile(sys, max_ms: int = 3000) -> Array:
	var n: int = 0
	var deadline: int = Time.get_ticks_msec() + max_ms
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_frame")
		n += 1
		if not bool(sys.get("_io_runner_compiling")):
			return [bool(sys.get("_io_runner_on")), n]
		OS.delay_usec(500)
	return [false, n]


func _stop(sys) -> void:
	sys.call("_io_runner_shutdown")
	sys.call("_io_build_stop")


# 1. 放置后先进生成中：不跑、也不同步建 glue
func test_place_holds_until_generated() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var made: Array = _make()
	var sys = made[0]
	var mcu = made[1]
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "放置后应进入后台生成")
	assert_false(bool(sys.get("_io_runner_on")), "生成期间不应接管")
	assert_null(sys.get("_io_full"), "生成期间不建 P6 glue（不跑旧表）")
	# 生成期间推一拍：IO 台必须整个停住
	_beat(sys)
	assert_eq(int(sys.io_beat_of(mcu)), 0, "生成期间 IO 台不跑（beat_ticks 不涨）")
	assert_true(bool(sys.get("_io_full_phase_done")), "生成期间高相位应标记已处理（dir/flush 早退）")
	# 等生成完：安装并起步
	var res := _wait_compile(sys)
	assert_true(bool(res[0]), "生成完成后应接管 runner")
	assert_false(bool(sys.get("_io_runner_compiling")), "生成完成应退出生成中")
	assert_true(bool(sys.get("_io_runner_on")), "runner 应就绪")
	assert_not_null(sys.get("_io_full"), "应安装 glue")
	# 起步后拍数必须自己涨（主线程只 poll 快照）
	var b0: int = int(sys.io_beat_of(mcu))
	var deadline: int = Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_frame")
		if int(sys.io_beat_of(mcu)) > b0:
			break
		OS.delay_usec(1000)
	assert_gt(int(sys.io_beat_of(mcu)), b0, "生成完成后应开始出拍")
	_stop(sys)


# 2. 生成途中又放置：旧任务作废，按新表重新生成，新台也进表
func test_place_during_compile_restarts() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var made: Array = _make()
	var sys = made[0]
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "第一次放置应提交生成")
	var gen0: int = int(sys.get("_io_build_gen"))
	# 生成途中再放一颗 LED（spawn/bind 会让实体集合代次变化）
	var l2 = sys.call("spawn_led", _w(Vector2i(5, 0)))
	assert_not_null(l2, "新 LED 应能放置")
	sys.call("bind_circuit", l2, "led")
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "生成途中放置应仍处于生成中")
	assert_gt(int(sys.get("_io_build_gen")), gen0, "应提交新代次（旧代次作废）")
	var res := _wait_compile(sys)
	assert_true(bool(res[0]), "新代次生成完成后应接管")
	var ents: Array = sys.get("_io_full_ents")
	assert_eq(ents.size(), 6, "新表应包含 1 MCU + 5 LED")
	assert_true(ents.has(l2), "新放置的 LED 必须在表里")
	assert_eq(int(sys.get("_io_runner_ent_gen")), int(sys.get("_io_full_ent_gen")),
			"安装时的实体集合代次应与最新一致")
	_stop(sys)


# 3. 关开关能取消在做的生成；重新打开后再次提交
func test_disable_cancels_and_reenable_submits() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var made: Array = _make()
	var sys = made[0]
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "应先进入生成中")
	sys.io_beat_runner_enabled = false
	sys.call("_io_runner_frame")
	assert_false(bool(sys.get("_io_runner_compiling")), "关开关应取消生成")
	assert_false(bool(sys.get("_io_runner_on")), "关开关后不应接管")
	# 关着的时候走 P6/逐台：拍数正常涨
	var mcu = made[1]
	_beat(sys)
	assert_eq(int(sys.io_beat_of(mcu)), 1, "关掉 runner 后应回退主线程路径")
	# 重新打开 → 再次提交生成
	sys.io_beat_runner_enabled = true
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "重新打开应再次提交生成")
	var res := _wait_compile(sys)
	assert_true(bool(res[0]), "再次生成完成后应接管")
	_stop(sys)


# 4. 稳态运行中放置：停表 → 后台重建 → 继续出拍（实机改动的路径）
func test_mutate_while_running_rebuilds_in_background() -> void:
	if not _has_saves():
		pass_test("没有 test/data/saves 的 led/mcu，跳过")
		return
	var made: Array = _make()
	var sys = made[0]
	var mcu = made[1]
	assert_true(bool(_wait_compile(sys)[0]), "首次生成应接管")
	var b0: int = int(sys.io_beat_of(mcu))
	var deadline: int = Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_frame")
		if int(sys.io_beat_of(mcu)) > b0:
			break
		OS.delay_usec(1000)
	assert_gt(int(sys.io_beat_of(mcu)), b0, "首批应已经跑起来")
	# 运行中放一颗新 LED：spawn/bind 内部会停表，帧末转后台重建
	var l2 = sys.call("spawn_led", _w(Vector2i(5, 0)))
	sys.call("bind_circuit", l2, "led")
	sys.call("_io_runner_frame")
	assert_true(bool(sys.get("_io_runner_compiling")), "运行中放置应转入后台重建")
	assert_false(bool(sys.get("_io_runner_on")), "重建期间 runner 不接管")
	var frozen: int = int(sys.io_beat_of(mcu))
	_beat(sys)
	assert_eq(int(sys.io_beat_of(mcu)), frozen, "重建期间 IO 台暂停")
	var res := _wait_compile(sys)
	assert_true(bool(res[0]), "重建完成后应再次接管")
	assert_true((sys.get("_io_full_ents") as Array).has(l2), "重建后的表应包含新 LED")
	var b1: int = int(sys.io_beat_of(mcu))
	deadline = Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline:
		sys.call("_io_runner_frame")
		if int(sys.io_beat_of(mcu)) > b1:
			break
		OS.delay_usec(1000)
	assert_gt(int(sys.io_beat_of(mcu)), b1, "重建后应继续出拍")
	_stop(sys)