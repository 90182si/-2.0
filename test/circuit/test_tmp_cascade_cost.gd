extends GutTest

# 临时探针：量化 io_cascade_batch_enabled 下 _refresh_led_color 的真实开销。
# 用完即删。

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const SCENE := preload("res://test/circuit/mcu8led_perf_scene.gd")


func test_tmp_cascade_cost() -> void:
	var sc = SCENE.new()
	var err: String = sc.build()
	var ev: Array = []
	ev.append("build=" + str(err))
	var sys = sc.sys
	var tick = sc.tick
	ev.append("led_color_at_render=" + str(sys.led_color_at_render_enabled))
	ev.append("cascade=" + str(sys.io_cascade_batch_enabled))

	# A：原样跑 2400 拍
	var a: Dictionary = sc.run_round("A", 2400, false)
	ev.append("A p1=%d p2=%d hgrp=%d period=%.1f" % [int(a["stages"]["perf_io_p1_us"]),
			int(a["stages"]["perf_io_p2_us"]), int(a["stages"]["perf_h_grp_us"]),
			float(a["totals"]["period"]) / 2400.0])

	# B：临时把 _io_ents 里 is_led 置 false，跳过 _refresh_led_color 整段
	var saved: Array = []
	for e in sys._io_ents:
		saved.append(e.is_led)
		if e.is_led:
			e.is_led = false
	var b: Dictionary = sc.run_round("B", 2400, false)
	for i in sys._io_ents.size():
		sys._io_ents[i].is_led = saved[i]
	ev.append("B p1=%d p2=%d hgrp=%d period=%.1f" % [int(b["stages"]["perf_io_p1_us"]),
			int(b["stages"]["perf_io_p2_us"]), int(b["stages"]["perf_h_grp_us"]),
			float(b["totals"]["period"]) / 2400.0])

	# C：关 cascade，再跑一遍对照（此时 _refresh_led_color 由 led_color_at_render_enabled 挡住）
	sys.io_cascade_batch_enabled = false
	var c: Dictionary = sc.run_round("C", 2400, false)
	sys.io_cascade_batch_enabled = true
	ev.append("C p1=%d p2=%d p3=%d hgrp=%d period=%.1f" % [int(c["stages"]["perf_io_p1_us"]),
			int(c["stages"]["perf_io_p2_us"]), int(c["stages"]["perf_io_p3_us"]),
			int(c["stages"]["perf_h_grp_us"]), float(c["totals"]["period"]) / 2400.0])
	ev.append("refreshing=%s live_color_at_frame=%s" % [str(sys.call("_io_ents").size() > 0),
			str(sys.led_color_at_render_enabled)])

	assert_eq(" | ".join(ev), "SHOW", "探针输出")