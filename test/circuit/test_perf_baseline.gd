extends GutTest

# P0 基线基准（不改任何运行路径，只测量）。
# 造 1 台 MCU + N 台 LED（同绑 led.swcir，进同一个位平面组），驱动 IO 相位序列，
# 测每拍墙钟耗时与分段耗时，批量开/关各测一遍，作为后续 P1–P6 每阶段的对照基线。
#
# 依赖 user://saves 下的真实电路（本机存档）：没有就跳过，别在别人机器上红。
# 耗时只打印/入档，**不断言具体数值**（机器噪声不进验收门）；只断言「确实跑出了拍」。
# 结果同时写 res://_tmp_perf_baseline.txt，方便 headless 读取入档。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const N_LEDS: int = 88      # 对齐用户真实存档的 IO 台数规模
const WARMUP: int = 20      # 预热拍（让组迁移/缓存到位），不计入测量
const MEASURE: int = 200    # 测量拍


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


func _has_saves() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


# 一拍 IO 相位序列（与 test_io_batch_parity 同口径），返回各分段 µs。
func _one_beat(sys) -> Dictionary:
	var seg: Dictionary = {}
	var t: int = Time.get_ticks_usec()
	sys.call("_step_io_ents")
	seg["io_high"] = Time.get_ticks_usec() - t
	t = Time.get_ticks_usec()
	sys.call("_step_dir_links", true)
	seg["dir_high"] = Time.get_ticks_usec() - t
	t = Time.get_ticks_usec()
	sys.call("_flush_io_dirty", true)
	seg["flush_high"] = Time.get_ticks_usec() - t
	t = Time.get_ticks_usec()
	sys.call("_step_io_low")
	seg["io_low"] = Time.get_ticks_usec() - t
	t = Time.get_ticks_usec()
	sys.call("_step_dir_links", false)
	seg["dir_low"] = Time.get_ticks_usec() - t
	t = Time.get_ticks_usec()
	sys.call("_flush_io_dirty", false)
	seg["flush_low"] = Time.get_ticks_usec() - t
	return seg


func _measure(batch: bool) -> Dictionary:
	var sys = SYS.new()
	sys.io_batch_enabled = batch
	var mcu = sys.call("spawn_mcu", _w(Vector2i(0, 0)))
	sys.call("bind_circuit", mcu, "mcu")
	for i in N_LEDS:
		var l = sys.call("spawn_led", _w(Vector2i(1 + i, 0)))
		sys.call("bind_circuit", l, "led")
	# 预热
	for _b in WARMUP:
		_one_beat(sys)
	# 测量
	var acc: Dictionary = {}
	var t0: int = Time.get_ticks_usec()
	for _b in MEASURE:
		var seg: Dictionary = _one_beat(sys)
		for k in seg:
			acc[k] = int(acc.get(k, 0)) + int(seg[k])
	var total_us: int = Time.get_ticks_usec() - t0
	var per_beat: float = float(total_us) / float(MEASURE)
	var hz: float = 1000000.0 / per_beat if per_beat > 0.0 else 0.0
	return {
		"batch": batch, "beats": MEASURE, "total_us": total_us,
		"per_beat_us": per_beat, "hz": hz, "seg": acc,
	}


func _fmt(m: Dictionary) -> String:
	var seg: Dictionary = m["seg"]
	var parts: Array = []
	for k in ["io_high", "dir_high", "flush_high", "io_low", "dir_low", "flush_low"]:
		parts.append("%s=%.0f" % [k, float(seg.get(k, 0)) / float(MEASURE)])
	return "batch=%s 每拍=%.0fus 等效=%.1fHz | %s (us/拍)" % [
		str(m["batch"]), m["per_beat_us"], m["hz"], " ".join(parts)]


func test_perf_baseline() -> void:
	if not _has_saves():
		pass_test("没有 user://saves 的 led/mcu，跳过基线")
		return
	var on := _measure(true)
	var off := _measure(false)
	assert_gt(int(on["beats"]), 0, "批量路径必须跑出拍")
	assert_gt(int(off["beats"]), 0, "逐台路径必须跑出拍")
	assert_gt(float(on["per_beat_us"]), 0.0, "每拍耗时必须非零")
	var line_on := _fmt(on)
	var line_off := _fmt(off)
	gut.p(line_on)
	gut.p(line_off)
	var f := FileAccess.open("res://_tmp_perf_baseline.txt", FileAccess.WRITE)
	if f != null:
		f.store_string("P0 BASELINE N_LEDS=%d WARMUP=%d MEASURE=%d\n" % [N_LEDS, WARMUP, MEASURE])
		f.store_string(line_on + "\n")
		f.store_string(line_off + "\n")
		f.close()
	pass_test("基线已测量并入档（耗时不作验收断言）")