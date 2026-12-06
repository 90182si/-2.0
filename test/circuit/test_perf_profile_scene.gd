extends GutTest

# 当前场景（2 MCU + 38 LED，user://saves/_robot_scene.json）IO 节拍耗时分布 profiling。
# 只测量、不改运行路径；耗时不断言具体数值（机器噪声不进验收门），只断言「确实跑出了拍」。
# 逐拍记录 6 段耗时 + io_high 内部 p1/p2/p3 三分段，原始数据写 res://_tmp_perf_profile.json
# 供外部画分布图。两套配置各测一遍：
#   default   = 线上默认（批量开，P3/P4 灰度优化全关）
#   optimized = 把已实现的灰度优化全开（原生胶水 + 方向原生 + 方向事件化 + 刷色事件化）
# 跑法：godot --headless --path . res://test/run_single.tscn -- res://test/circuit/test_perf_profile_scene.gd

const SYS := preload("res://entity/sw_entity_layer_system.gd")
var SCENE_PATH = SWTestEnv.save_path("_robot_scene")
const WARMUP: int = 30
const MEASURE: int = 300
const SEGS := ["io_high", "dir_high", "flush_high", "io_low", "dir_low", "flush_low"]


func _has_scene() -> bool:
	return FileAccess.file_exists(SCENE_PATH) and _has_circuits()


# 合成场景只 spawn + bind，不要存档：有 led/mcu 两个电路包就够。
func _has_circuits() -> bool:
	return FileAccess.file_exists(SWTestEnv.save_path("led", ".swcir")) \
			and FileAccess.file_exists(SWTestEnv.save_path("mcu", ".swcir"))


func _load_scene(sys) -> Dictionary:
	var data = JSON.parse_string(FileAccess.get_file_as_string(SCENE_PATH))
	sys.load_from_dict(data)
	return {"leds": data.get("leds", []).size(), "mcus": data.get("mcus", []).size()}


# 一拍 IO 相位序列，返回各分段 µs（含 io_high 内部 p1/p2/p3 增量）。
func _one_beat(sys) -> Dictionary:
	var seg: Dictionary = {}
	var p1a: int = sys.perf_io_p1_us
	var p2a: int = sys.perf_io_p2_us
	var p3a: int = sys.perf_io_p3_us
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
	seg["p1"] = sys.perf_io_p1_us - p1a
	seg["p2"] = sys.perf_io_p2_us - p2a
	seg["p3"] = sys.perf_io_p3_us - p3a
	var total: int = 0
	for k in SEGS:
		total += int(seg[k])
	seg["total"] = total
	return seg


func _measure(cfg: Dictionary) -> Dictionary:
	var sys = SYS.new()
	sys.io_batch_enabled = cfg.get("batch", true)
	sys.io_native_glue_enabled = cfg.get("native_glue", false)
	sys.dir_native_enabled = cfg.get("dir_native", false)
	sys.dir_event_driven_enabled = cfg.get("dir_event", false)
	sys.io_refresh_event_driven_enabled = cfg.get("refresh_event", false)
	sys.dir_wire_enabled = cfg.get("dir_wire", false)
	sys.dir_gather_enabled = cfg.get("dir_gather", false)
	sys.led_color_at_render_enabled = cfg.get("color_render", false)
	sys.io_beat_native_enabled = cfg.get("beat_native", false)
	sys.io_perf_split = true
	var counts := _load_scene(sys)
	for _b in WARMUP:
		_one_beat(sys)
	# 预热后清零累计计数器，只统计测量窗口
	sys.perf_io_p1_us = 0
	sys.perf_io_p2_us = 0
	sys.perf_io_p3_us = 0
	sys.perf_io_refresh_skipped = 0
	sys.perf_dir_skipped = 0
	sys.perf_dir_native_changes = 0
	sys.perf_dir_wire_skipped = 0
	sys.perf_dir_gather_links = 0
	sys.perf_led_color_render = 0
	var beats: Array = []
	var t0: int = Time.get_ticks_usec()
	for _b in MEASURE:
		beats.append(_one_beat(sys))
	var wall_us: int = Time.get_ticks_usec() - t0
	return {
		"config": cfg, "counts": counts, "warmup": WARMUP, "measure": MEASURE,
		"wall_us": wall_us, "beats": beats,
		"counters": {
			"refresh_skipped": sys.perf_io_refresh_skipped,
			"dir_skipped": sys.perf_dir_skipped,
			"dir_native_changes": sys.perf_dir_native_changes,
			"wire_skipped": sys.perf_dir_wire_skipped,
			"gather_links": sys.perf_dir_gather_links,
			"color_render": sys.perf_led_color_render,
			"p1_us": sys.perf_io_p1_us, "p2_us": sys.perf_io_p2_us, "p3_us": sys.perf_io_p3_us,
		},
	}


func _calc_stats(m: Dictionary) -> Dictionary:
	var beats: Array = m["beats"]
	var n: int = beats.size()
	var out: Dictionary = {}
	var keys: Array = SEGS.duplicate()
	keys.append_array(["p1", "p2", "p3", "total"])
	for k in keys:
		var vals: Array = []
		for b in beats:
			vals.append(int(b[k]))
		vals.sort()
		var s: int = 0
		for v in vals:
			s += v
		out[k] = {
			"mean_us": float(s) / float(n),
			"p50_us": vals[int(n * 0.50)],
			"p90_us": vals[int(n * 0.90)],
			"p99_us": vals[mini(int(n * 0.99), n - 1)],
			"max_us": vals[n - 1],
			"sum_us": s,
		}
	return out


func test_profile_current_scene() -> void:
	if not _has_scene():
		pass_test("没有 user://saves 的 _robot_scene/led/mcu，跳过 profiling")
		return
	var default_cfg := {"batch": true, "native_glue": false, "dir_native": false,
			"dir_event": false, "refresh_event": false}
	var optimized_cfg := {"batch": true, "native_glue": true, "dir_native": true,
			"dir_event": true, "refresh_event": true}
	# 本次新增的灰度路径（各自单独开，便于归因）+ 与原生方向链的公平对比
	var wire_cfg := {"batch": true, "dir_wire": true}
	var native_cfg := {"batch": true, "dir_native": true}
	var wire_color_cfg := {"batch": true, "dir_wire": true, "color_render": true}
	# 放置期解析接线 + 紧 gather（本次新增）：单独开 + 与渲染帧刷色合开
	var gather_cfg := {"batch": true, "dir_gather": true}
	var gather_color_cfg := {"batch": true, "dir_gather": true, "color_render": true}
	# P5 原生整拍：io 记账（clk 驱动 + 组求值 + 读输出）全部下沉 C++。
	# 与 optimized 的差别就是 p1/p2/p3 的逐台 GDScript 循环是否还在。
	var beat_cfg := {"batch": true, "native_glue": true, "beat_native": true}
	var beat_color_cfg := {"batch": true, "native_glue": true, "beat_native": true, "color_render": true}
	var m_def := _measure(default_cfg)
	var m_opt := _measure(optimized_cfg)
	var m_wire := _measure(wire_cfg)
	var m_native := _measure(native_cfg)
	var m_wc := _measure(wire_color_cfg)
	var m_gather := _measure(gather_cfg)
	var m_gc := _measure(gather_color_cfg)
	var m_beat := _measure(beat_cfg)
	var m_bc := _measure(beat_color_cfg)
	assert_gt(m_def["beats"].size(), 0, "default 配置必须跑出拍")
	assert_gt(m_opt["beats"].size(), 0, "optimized 配置必须跑出拍")
	# 场景台数随用户编辑变化，按实际加载数断言（不写死，避免改场景后假失败）
	var n_mcu: int = int(m_def["counts"]["mcus"])
	var n_led: int = int(m_def["counts"]["leds"])
	#存档文件存在不代表里面有台子（隔离测试目录里可能只有个空壳），没有载荷就没得 profile
	if n_mcu <= 0 or n_led <= 0:
		pass_test("存档里没有 MCU/LED（mcus=%d leds=%d），跳过 profiling" % [n_mcu, n_led])
		return
	assert_gt(n_mcu, 0, "场景应至少有 1 台 MCU")
	assert_gt(n_led, 0, "场景应至少有 1 台 LED")
	var scene_label := "%d MCU + %d LED (_robot_scene.json)" % [n_mcu, n_led]
	var result := {
		"scene": scene_label,
		"default": {"data": m_def, "summary": _calc_stats(m_def)},
		"optimized": {"data": m_opt, "summary": _calc_stats(m_opt)},
		"wire": {"data": m_wire, "summary": _calc_stats(m_wire)},
		"native": {"data": m_native, "summary": _calc_stats(m_native)},
		"wire_color": {"data": m_wc, "summary": _calc_stats(m_wc)},
		"gather": {"data": m_gather, "summary": _calc_stats(m_gather)},
		"gather_color": {"data": m_gc, "summary": _calc_stats(m_gc)},
		"beat_native": {"data": m_beat, "summary": _calc_stats(m_beat)},
		"beat_native_color": {"data": m_bc, "summary": _calc_stats(m_bc)},
	}
	var f := FileAccess.open("res://_tmp_perf_profile.json", FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify(result))
		f.close()
	# 控制台摘要（µs/拍）
	for label in ["default", "optimized", "wire", "native", "wire_color", "gather", "gather_color", "beat_native", "beat_native_color"]:
		var sm: Dictionary = result[label]["summary"]
		var parts: Array = []
		for k in SEGS:
			parts.append("%s=%.1f" % [k, sm[k]["mean_us"]])
		gut.p("[%s] total=%.1fus/拍 p99=%.1f | %s" % [
				label, sm["total"]["mean_us"], sm["total"]["p99_us"], " ".join(parts)])
		gut.p("    io_high 三分段 p1(写clk+组求值)=%.1f p2(读输出刷色)=%.1f p3(推右邻)=%.1f" % [
				sm["p1"]["mean_us"], sm["p2"]["mean_us"], sm["p3"]["mean_us"]])
	pass_test("profiling 已测量并入档 res://_tmp_perf_profile.json（耗时不作验收断言）")


# 「多拍/帧」测量：量化刷色移到渲染帧（color_render）的解耦收益。
# _one_beat 不含 _flush_visual，所以这里显式按「K 拍仿真 + 1 次渲染」组织一帧：
#   default     ：每拍 p2 都读 3 位刷色（K 次/帧）
#   color_render：每拍 p2 不刷色，帧末渲染统一刷一次（1 次/帧）
# 高 K（高 clk 一帧多拍）下 color_render 应明显省。逐帧记录帧耗时与渲染耗时，
# 折算每拍成本对比。耗时不作验收断言（机器噪声），只断言跑出了帧。
func _measure_frames(cfg: Dictionary, beats_per_frame: int, n_frames: int) -> Dictionary:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.dir_wire_enabled = cfg.get("dir_wire", false)
	sys.dir_gather_enabled = cfg.get("dir_gather", false)
	sys.led_color_at_render_enabled = cfg.get("color_render", false)
	sys.io_perf_split = true
	_load_scene(sys)
	# 预热
	for _f in 8:
		for _k in beats_per_frame:
			_one_beat(sys)
		sys.call("_flush_visual")
	sys.perf_io_p2_us = 0
	sys.perf_led_color_render = 0
	var frames: Array = []
	var t_all: int = Time.get_ticks_usec()
	for _f in n_frames:
		var p2a: int = sys.perf_io_p2_us
		var t0: int = Time.get_ticks_usec()
		for _k in beats_per_frame:
			_one_beat(sys)
		var sim_us: int = Time.get_ticks_usec() - t0
		var tr: int = Time.get_ticks_usec()
		sys.call("_flush_visual")
		var render_us: int = Time.get_ticks_usec() - tr
		frames.append({"frame_us": sim_us + render_us, "sim_us": sim_us,
				"render_us": render_us, "p2_us": sys.perf_io_p2_us - p2a})
	var wall: int = Time.get_ticks_usec() - t_all
	var sum_frame: int = 0
	var sum_render: int = 0
	var sum_p2: int = 0
	for fr in frames:
		sum_frame += int(fr["frame_us"])
		sum_render += int(fr["render_us"])
		sum_p2 += int(fr["p2_us"])
	var nf: int = frames.size()
	return {"config": cfg, "beats_per_frame": beats_per_frame, "n_frames": nf,
			"wall_us": wall, "frames": frames,
			"per_beat_us": float(sum_frame) / float(nf * beats_per_frame),
			"render_per_frame_us": float(sum_render) / float(nf),
			"p2_per_beat_us": float(sum_p2) / float(nf * beats_per_frame),
			"color_render_calls": sys.perf_led_color_render}


func test_profile_color_batch() -> void:
	if not _has_scene():
		pass_test("没有 user://saves 的 _robot_scene/led/mcu，跳过")
		return
	var ratios: Array = [1, 8, 32]
	var rows: Array = []
	for k in ratios:
		var md := _measure_frames({"color_render": false}, k, 60)
		var mc := _measure_frames({"color_render": true}, k, 60)
		var mw := _measure_frames({"dir_wire": true, "color_render": true}, k, 60)
		assert_gt(int(md["n_frames"]), 0)
		assert_gt(int(mc["n_frames"]), 0)
		assert_gt(int(mw["n_frames"]), 0)
		rows.append({"beats_per_frame": k, "default": md, "color_render": mc, "wire_color": mw})
		gut.p("[K=%d拍/帧] default %.2fus/拍(p2=%.2f) | color_render %.2fus/拍(p2=%.2f, 渲染%.1fus/帧) | 省 %.1f%%" % [
				k, md["per_beat_us"], md["p2_per_beat_us"],
				mc["per_beat_us"], mc["p2_per_beat_us"], mc["render_per_frame_us"],
				100.0 * (1.0 - mc["per_beat_us"] / md["per_beat_us"])])
		gut.p("        wire+color %.2fus/拍 | 合计省 %.1f%%（方向链共享int + 刷色渲染帧）" % [
				mw["per_beat_us"], 100.0 * (1.0 - mw["per_beat_us"] / md["per_beat_us"])])
	var f := FileAccess.open("res://_tmp_perf_color_batch.json", FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"rows": rows}))
		f.close()
	pass_test("多拍/帧刷色解耦收益已测量入档 res://_tmp_perf_color_batch.json")


# 合成一排（1 MCU + n_led LED）测 gather 随规模的缩放，公平对比 default/native/gather。
# 不加载存档，直接 spawn；n_led<=60 保证 LED 组单字（<64 位），三条路径读位口径一致。
func _measure_row(cfg: Dictionary, n_led: int) -> Dictionary:
	var sys = SYS.new()
	sys.io_batch_enabled = true
	sys.io_native_glue_enabled = cfg.get("native_glue", false)
	sys.dir_native_enabled = cfg.get("dir_native", false)
	sys.dir_wire_enabled = cfg.get("dir_wire", false)
	sys.dir_gather_enabled = cfg.get("dir_gather", false)
	sys.io_beat_native_enabled = cfg.get("beat_native", false)
	sys.io_beat_full_enabled = cfg.get("beat_full", false)
	sys.io_perf_split = true
	var gs: Vector2i = SWDefine.GRID_SIZE
	var mcu = sys.call("spawn_mcu", Vector2i(0, 0))
	sys.call("bind_circuit", mcu, "mcu")
	for i in n_led:
		var l = sys.call("spawn_led", Vector2i((1 + i) * gs.x, 0))
		sys.call("bind_circuit", l, "led")
	for _b in WARMUP:
		_one_beat(sys)
	sys.perf_io_p1_us = 0
	sys.perf_io_p2_us = 0
	sys.perf_io_p3_us = 0
	sys.perf_dir_gather_links = 0
	sys.perf_dir_native_changes = 0
	var beats: Array = []
	var t0: int = Time.get_ticks_usec()
	for _b in MEASURE:
		beats.append(_one_beat(sys))
	return {"config": cfg, "n_led": n_led, "beats": beats,
			"wall_us": Time.get_ticks_usec() - t0,
			"gather_links": sys.perf_dir_gather_links,
			"native_changes": sys.perf_dir_native_changes}


func test_profile_gather_scaling() -> void:
	if not _has_circuits():
		pass_test("没有 led/mcu 电路包，跳过缩放测量")
		return
	var rows: Array = []
	for n_led in [10, 40, 60]:
		var md := _measure_row({}, n_led)
		var mn := _measure_row({"dir_native": true}, n_led)
		var mg := _measure_row({"dir_gather": true}, n_led)
		var mb := _measure_row({"beat_native": true}, n_led)
		var mc := _measure_row({"dir_native": true, "native_glue": true, "beat_native": true}, n_led)
		var mf := _measure_row({"beat_full": true}, n_led)
		var sd: Dictionary = _calc_stats(md)
		var sn: Dictionary = _calc_stats(mn)
		var sg: Dictionary = _calc_stats(mg)
		var sb: Dictionary = _calc_stats(mb)
		var sc: Dictionary = _calc_stats(mc)
		var sf: Dictionary = _calc_stats(mf)
		var dir_d: float = sd["dir_high"]["mean_us"] + sd["dir_low"]["mean_us"]
		var dir_n: float = sn["dir_high"]["mean_us"] + sn["dir_low"]["mean_us"]
		var dir_g: float = sg["dir_high"]["mean_us"] + sg["dir_low"]["mean_us"]
		assert_gt(int(mg["gather_links"]), 0, "gather 应实际写回（确认批量IO生效）")
		rows.append({"n_led": n_led, "default": sd, "native": sn, "gather": sg,
				"beat_native": sb, "combo": sc, "beat_full": sf})
		gut.p("[规模 %dLED] 方向链µs/拍 default=%.1f native=%.1f gather=%.1f | 整拍 default=%.1f native=%.1f gather=%.1f beat=%.1f | beat vs default 省%.1f%%" % [
				n_led, dir_d, dir_n, dir_g,
				sd["total"]["mean_us"], sn["total"]["mean_us"], sg["total"]["mean_us"], sb["total"]["mean_us"],
				100.0 * (1.0 - sb["total"]["mean_us"] / sd["total"]["mean_us"])])
		gut.p("        beat 分段: io_high=%.1f(p1=%.1f p2=%.1f p3=%.1f) io_low=%.1f" % [
				sb["io_high"]["mean_us"], sb["p1"]["mean_us"], sb["p2"]["mean_us"],
				sb["p3"]["mean_us"], sb["io_low"]["mean_us"]])
		gut.p("        combo(方向原生+原生整拍) 整拍=%.1f (io_high=%.1f io_low=%.1f p1=%.1f p2=%.1f p3=%.1f) | vs default 省%.1f%%" % [
				sc["total"]["mean_us"], sc["io_high"]["mean_us"], sc["io_low"]["mean_us"],
				sc["p1"]["mean_us"], sc["p2"]["mean_us"], sc["p3"]["mean_us"],
				100.0 * (1.0 - sc["total"]["mean_us"] / sd["total"]["mean_us"])])
		gut.p("        beat_full(整拍+实体镜像全下沉) 整拍=%.1f (io_high=%.1f io_low=%.1f dir_high=%.1f dir_low=%.1f) | vs default 省%.1f%% | vs combo 省%.1f%%" % [
				sf["total"]["mean_us"], sf["io_high"]["mean_us"], sf["io_low"]["mean_us"],
				sf["dir_high"]["mean_us"], sf["dir_low"]["mean_us"],
				100.0 * (1.0 - sf["total"]["mean_us"] / sd["total"]["mean_us"]),
				100.0 * (1.0 - sf["total"]["mean_us"] / sc["total"]["mean_us"])])
	var f := FileAccess.open("res://_tmp_perf_gather_scaling.json", FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"rows": rows}))
		f.close()
	pass_test("gather 缩放对比已测量入档 res://_tmp_perf_gather_scaling.json")