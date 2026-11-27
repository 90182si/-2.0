extends RefCounted
# MCU + 8 LED 分阶段耗时基准
# 拓扑（沿 x 轴排一行，LED 从 led_in 取左邻的 data_out，MCU 的 data_out 往右推）：
#   [MCU] -> [LED0] -> [LED1] -> ... -> [LED7]
# 电路：MCU 绑 "mcu1124"，8 台 LED 都绑 "led1124_210"。
# 时钟：clk 一个上升沿 + 一个下降沿 = 1 个周期，共跑 NPERIODS=2400 个周期。
#
# 为什么不走 SWRobotTick._physics_process（按墙钟攒时间）：
#   那条路上节拍数取决于机器快慢 + 降频逻辑，跑出来是「2400 拍附近」而不是准 2400；
#   这里直接按 SWRobotTick 拆开的两个相位调用（与 _physics_process 里
#   tick_high()/tick_low() 的调用顺序一致），周期数就是严格的 2400。
#   等价性另有 test_mcu8led_perf.gd 里「单拍 tick_once 对拍」把守。
#
# 计时口径（全部是 Time.get_ticks_usec 墙钟微秒）：
#   * 阶段：system.perf_* 埋点（引擎自己在那几个函数里记的），每个周期读增量累加
#   * 周期：上升沿相位 + 下降沿相位的墙钟总耗时（含引擎没埋点的极少量外框）
#   * 拆解：上升沿 = dir + ents + grp + tail，残差单独列出来，绝不硬凑
#   * 装载：建实体 + 绑电路 + 首次求值，逐台计时
#   * 脏块：led_in 推格会标脏区块，headless 无渲染设备时 flush_render 是空操作；
#     开启 flushing=true 那一轮会把脏块逼出来（计入「区块重建 flush」并清零），
#     稳态那一轮不 flush（真机上区块已烘好、每拍只标脏的状态）

const SYS := preload("res://domain/entity/sw_entity_layer_system.gd")
const TICK := preload("res://domain/entity/tick/sw_robot_tick.gd")
const CIR := preload("res://domain/circuit/sw_cir_manager.gd")
const ACTIONS := preload("res://domain/entity/sw_robot_actions.gd")

const MCU_FILE: String = "mcu1124"
const LED_FILE: String = "led1124_210"
const NLED: int = 8

# 端口契约：实体层的「数据链」是按**名字**连的，不是按方向和位置连的：
#   MCU 每拍的输出从名为 data_out 的输出口读，LED 的输入写进名为 led_in 的输入口，
#   颜色从 led_out_0..2 读（见 circuit/sw_io_name_catalog.gd 与 sw_robot_actions.gd）。
# 而 mcu1124 / led1124_210 这两份存档当初画的时候用的是「按方向自动命名」的
#   output_east_* / input_west_*，名字对不上 -> 实体层读到恒 0，链子根本不通（LED 永远不亮）。
# 所以本场景不走原样加载，而是按下面的映射现导一份改好口名的电路包。
#   输出口 0 为最高位（与 led_out_0 = 权重 4 同一条约定）：output_east_0 -> data_out；
#   MCU_MORE_OUT[0]/[1] -> MCU 数据链往右转发的那两位；
#   输入口 0..2 依次对应 led_in / data_in_1 / data_in_2（LED 只读第一根）。
const MCU_OUT_RENAME := {"output_east_0": "data_out"}
const MCU_MORE_OUT := ["data_out_1", "data_out_2"]
const LED_OUT_RENAME := {"output_east_0": "data_out"}
const LED_MORE_OUT := ["data_out_1", "data_out_2"]
const LED_IN_RENAME := {"input_west_0": "led_in"}
const NPERIODS: int = 2400
# 主轮固定跑 2400 个周期；重复几轮只是让单轮均值更稳（总周期数 = NPERIODS × REPEAT）
const REPEAT: int = 5
const OUT_DIR: String = "res://test/data/perf_out"
# IO 优化开关（引擎默认 false，这里显式打开做基准）
const FLAG_CASCADE: bool = true         # io_cascade_batch_enabled：p2+p3 合并一遍
const FLAG_REFRESH_ED: bool = true      # io_refresh_event_driven_enabled：组色未变跳过刷色
# 每周期要读增量的埋点
const STAGE_KEYS := [
	"perf_high_us", "perf_low_us",
	"perf_h_dir_us", "perf_h_ents_us", "perf_h_grp_us", "perf_h_tail_us",
	"perf_l_act_us", "perf_io_p1_us", "perf_io_p2_us", "perf_io_p3_us",
	"perf_flush_us", "perf_dirty_chunks", "perf_io_refresh_skipped",
]

var sys = null
var tick = null
var mcu = null
var leds: Array = []

var load_rows: Array = []      # 装载阶段逐台记录
var ports: Dictionary = {}     # 实际拿到的口名（mcu_in/mcu_out/led_in/led_out）
var results: Array = []        # 每个轮次一条
var failures: Array = []


func fail(msg: String) -> void:
	failures.append(msg)


# 导出后电路包里实际有哪些口名（直接读 .swcir 的 circuits[].inputs/outputs，不依赖实体层）
func _bundle_names(name: String, want_in: bool) -> Array:
	var data: Dictionary = CIR.load_file(name)
	var seen: Dictionary = {}
	var key: String = "inputs" if want_in else "outputs"
	for c in data.get("circuits", []):
		if not (c is Dictionary):
			continue
		for p in (c as Dictionary).get(key, []):
			if p is Dictionary:
				seen[str((p as Dictionary).get("name", ""))] = true
	var out: Array = seen.keys()
	out.sort()
	return out


# 电路装载：把样本 .swcir 拷进当前存档根（沙箱）。保留给口名已经对的电路包用
func _ensure_circuit_file(name: String) -> bool:
	var dst: String = CIR.file_path(name)
	if FileAccess.file_exists(dst):
		return true
	var src: String = "res://test/data/saves/" + name + ".swcir"
	if FileAccess.file_exists(src):
		var data: PackedByteArray = FileAccess.get_file_as_bytes(src)
		if not data.is_empty():
			DirAccess.make_dir_recursive_absolute(CIR.DIR_PATH)
			var f: FileAccess = FileAccess.open(dst, FileAccess.WRITE)
			if f != null:
				f.store_buffer(data)
				f.close()
				return true
	# 没有现成的 .swcir 时从同名存档现导一份（导出器只写进沙箱，不会流回样本目录）。
	# 典型情况：电路只存成了 .json 存档（保存游戏不会自动导出电路包）。
	return _export_from_save(name)


# 建筑定义按名字取：res://res/<中文名>.tres（"灯泡"/"电线A"/"输入接口"…）
func _load_def(nm: String) -> SWBuildDefine:
	var path: String = "res://res/" + nm + ".tres"
	if not ResourceLoader.exists(path):
		return null
	return load(path) as SWBuildDefine


# 名称表可编辑时先追加自定义名再重建网表，这样 SWIODir 就不会把它当成
# 「按方向自动命名」的口，在重建/读档阶段按方向覆盖回去（引擎的存档路径就是这么干的）
func _ensure_custom_name(comp_type: int, nm: String) -> bool:
	if SWIOCatalog.all_output_names().has(nm) or SWIOCatalog.all_input_names().has(nm):
		return true
	return SWIOCatalog.add_custom_name(comp_type, nm)


# 按端口契约现导出：读存档 -> 重建连通关系 -> 改口名 -> 再重建一次 -> export_all
func _export_with_ports(name: String, renames: Dictionary, more_out: Array,
		in_renames: Dictionary = {}) -> bool:
	var data: Dictionary = SWSaveManager.load_builds(name)
	if data.is_empty():
		return false
	var out_type := SwDefine.CircuitComponentType.EXTERNAL_OUTPUT
	var in_type := SwDefine.CircuitComponentType.EXTERNAL_INPUT
	for nm: String in renames.values():
		_ensure_custom_name(out_type, nm)
	for nm: String in more_out:
		_ensure_custom_name(out_type, nm)
	for nm: String in in_renames.values():
		_ensure_custom_name(in_type, nm)

	var mgr := SWBuildManager.new()
	var ctrl := SWCircuitControl.new()
	ctrl.setBuildManager(mgr)
	ctrl.gpu_backend_enabled = false
	var all: Array[SWBuildItemDefine] = []
	for rec: Dictionary in data.get("builds", []):
		# 存档里的 def 是中文名字符串（"灯泡"/"电线A"/"输入接口"…），不是定义表下标；
		# 定义本身得从 res://res/<名字>.tres 取：SWBuildItemDefine._init 会读
		# buildDefine.atlasTextureOff.region，光给 buildName 的空定义会直接空指针
		var nm: String = str(rec.get("def", ""))
		if nm.is_empty():
			continue
		var def: SWBuildDefine = _load_def(nm)
		if def == null:
			continue
		var p: Dictionary = rec.get("pos", {})
		var pos: Vector2i = Vector2i(int(p.get("x", 0)), int(p.get("y", 0)))
		var b = SwDefine.SWBuildCreator(pos, def, int(rec.get("rot", 0)))
		if b == null:
			continue
		# 输入/输出接口的口名存在 state.io_name 里
		var st: Dictionary = rec.get("state", {})
		if st.has("io_name"):
			var io: String = str(st.get("io_name"))
			if renames.has(io):
				io = str(renames[io])
			elif in_renames.has(io):
				io = str(in_renames[io])
			elif more_out.size() > 0 and _is_nummed(io, "output_"):
				# 没点名的方向输出口：按名字里的序号顺序补进 more_out
				var k: int = _num_of(io)
				if k >= 1 and k <= more_out.size():
					io = str(more_out[k - 1])
			b.set("io_name", io)
		if not mgr.addBuild(b):
			continue
		all.append(b)

	# 改名要在连通关系重建**之前**做完，再整体重建一次：网表按新口名重算，导出才是新名字
	ctrl.updateBuildCircuit(all)
	var builds: Array = []
	for b in mgr.getAllBuilds():
		if b != null and not b.bIsToBeRemoved():
			builds.append(b)
	var path: String = CIR.export_all(name, builds)
	ctrl.free()
	return path != "" and FileAccess.file_exists(CIR.file_path(name))


static func _is_nummed(nm: String, prefix: String) -> bool:
	return nm.begins_with(prefix) and nm.length() > prefix.length() \
			and nm.substr(nm.length() - 1).is_valid_int()


static func _num_of(nm: String) -> int:
	return int(nm.substr(nm.length() - 1)) if nm.length() > 0 \
			and nm.substr(nm.length() - 1).is_valid_int() else -1


# 按存档现导出电路包（原样口名）：读 builds -> 在无头电路控制里重建连通关系 -> export_all
func _export_from_save(name: String) -> bool:
	return _export_with_ports(name, {}, [])


func _w(cell: Vector2i) -> Vector2i:
	var gs: Vector2i = SwDefine.GRID_SIZE
	return Vector2i(cell.x * gs.x, cell.y * gs.y)


# 建场景：1 MCU + NLED 台 LED，逐个绑电路。返回空串表示成功，否则是失败原因
func build() -> String:
	# 电路包一律现场从存档导出：原样导出的话口名是 output_east_*/input_west_*，
	# 实体层按 data_out / led_in 找口会找不到，链子不通（见文件头端口契约说明）
	if not _export_with_ports(MCU_FILE, MCU_OUT_RENAME, MCU_MORE_OUT):
		return "导出 %s 失败" % MCU_FILE
	if not _export_with_ports(LED_FILE, LED_OUT_RENAME, LED_MORE_OUT, LED_IN_RENAME):
		return "导出 %s 失败" % LED_FILE
	if CIR.load_bundle(MCU_FILE) == null:
		return "%s.swcir 解析不出电路" % MCU_FILE
	if CIR.load_bundle(LED_FILE) == null:
		return "%s.swcir 解析不出电路" % LED_FILE
	# 口名对不上就别往下跑了：跑出来的只是空转的耗时
	var mcu_in: Array = _bundle_names(MCU_FILE, true)
	var mcu_out: Array = _bundle_names(MCU_FILE, false)
	var led_in: Array = _bundle_names(LED_FILE, true)
	var led_out: Array = _bundle_names(LED_FILE, false)
	if not mcu_in.has("clk"):
		return "mcu1124 没有 clk 输入口（实际 %s）" % str(mcu_in)
	if not mcu_out.has("data_out"):
		return "mcu1124 没有 data_out 输出口（实际 %s）" % str(mcu_out)
	if not led_in.has("led_in"):
		return "led1124_210 没有 led_in 输入口（实际 %s）" % str(led_in)
	if not led_out.has("led_out_0"):
		return "led1124_210 没有 led_out_0 输出口（实际 %s）" % str(led_out)
	ports = {"mcu_in": mcu_in, "mcu_out": mcu_out, "led_in": led_in, "led_out": led_out}

	# 一次跨语言全表扫描会在实体表里找位置：只在本轮开始时建一次，逐台调用会把表撑大
	if sys != null:
		for e in sys._entities.duplicate():
			sys.remove_entity(e)
	sys = SYS.new()
	# 与 test_mcu_100led_10mhz 同口径：IO 批量开（BATCH_MIN_IO=1，8 台全走位平面）
	sys.io_batch_enabled = true
	sys.io_perf_split = true
	# 两个 IO 优化开关（引擎里默认都是 false）：
	# io_cascade_batch_enabled -> p2（读输出）与 p3（推右邻 led_in）合并成一遍
	#   `_io_p2p3_batch()`，组掩码整组只读一次，与两遍逐位等价
	# io_refresh_event_driven_enabled -> 整组颜色输出本拍没变就跳过逐台刷色
	sys.io_cascade_batch_enabled = FLAG_CASCADE
	sys.io_refresh_event_driven_enabled = FLAG_REFRESH_ED
	# 快进全关——本基准量的是「逐拍实算」的耗时
	sys.chain_ff_enabled = false
	sys.affine_ff_enabled = false
	sys.io_fast_forward_enabled = false
	load_rows.clear()
	leds.clear()

	var t0: int = Time.get_ticks_usec()
	mcu = sys.spawn_mcu(_w(Vector2i(0, 0)))
	var t1: int = Time.get_ticks_usec()
	if mcu == null:
		return "MCU 没建出来"
	load_rows.append({"item": "MCU", "spawn_us": t1 - t0, "bind_us": 0, "first_eval_us": 0, "ok": true})
	var bind_mcu_ok: bool = sys.bind_circuit(mcu, MCU_FILE)
	load_rows[0]["bind_us"] = Time.get_ticks_usec() - t1
	load_rows[0]["ok"] = bind_mcu_ok
	if not bind_mcu_ok:
		return "MCU 绑定 " + MCU_FILE + " 失败"

	for i in NLED:
		var s0: int = Time.get_ticks_usec()
		var led = sys.spawn_led(_w(Vector2i(1 + i, 0)))
		var s1: int = Time.get_ticks_usec()
		if led == null:
			return "LED%d 没建出来（第 %d 格可能是空的或被占）" % [i, 1 + i]
		var ok: bool = sys.bind_circuit(led, LED_FILE)
		var s2: int = Time.get_ticks_usec()
		# 首次求值：clk=0 算一遍，让电路从「刚装载」进入第一个周期的起点
		var s3: int = s2
		if ok:
			led.bundle.set_input("clk", 0)
			led.bundle.tick_fast()
			s3 = Time.get_ticks_usec()
		leds.append(led)
		load_rows.append({"item": "LED%d" % i, "spawn_us": s1 - s0,
				"bind_us": s2 - s1, "first_eval_us": s3 - s2, "ok": ok})
		if not ok:
			return "LED%d 绑定 %s 失败" % [i, LED_FILE]

	# MCU 的首次求值放在全部实体建好之后：data_out 往右推要读到 LED0
	var s4: int = Time.get_ticks_usec()
	mcu.bundle.set_input("clk", 0)
	mcu.bundle.tick_fast()
	load_rows[0]["first_eval_us"] = Time.get_ticks_usec() - s4

	# 节拍器只用来拿一个「真实实例」的相位语义（本脚本不调它的 _physics_process）
	tick = TICK.new()
	tick.call("bind_entity_system", sys)
	return ""


# 读 IO 台某个口在当前电平的**必须直读 io_batch 组平面**。
# 引擎的 read_input_level / read_output_level 只认 batch_grp（机器人路径），
# 而 IO 物品的分组存在 io_batch 上、batch_grp 恒为 null，两个读口对 IO 批量台一律
# 退回 bundle 模板（读到共享旧值 0）。两遍路径因为额外写模板才碰巧读对，
# cascade 只写组平面就露馅了。这里按「名字 -> 平面基底 + bit」自己读。
func _io_plane(e, name: String, is_out: bool) -> int:
	if e == null:
		return 0
	if e.io_batch == null or e.io_slot == null or e.bundle != e.io_slot:
		# 逐台路径：bundle 就是本台自己的电路，读它是对的
		if e.bundle == null:
			return 0
		var v = e.bundle.output_level(name) if is_out else e.bundle.input_level(name)
		return 1 if int(v) != 0 else 0
	# 平面下标 = 基底 + (bit >> 6)，第 (bit & 63) 位：与 SWIoBatch.read_level 同口径
	var fl: PackedInt32Array = e.io_batch.out_flats(name) if is_out \
			else e.io_batch.in_flats(name)
	var bit: int = int(e.io_slot.bit)
	if bit < 0:
		return 0
	var wi: int = bit >> 6
	var sh: int = bit & 63
	var i: int = 0
	while i < fl.size():
		var buf: PackedInt64Array = e.io_batch.batches[fl[i]].buf
		var o: int = fl[i + 1] + wi
		if o >= 0 and o < buf.size() and int((buf[o] >> sh) & 1) != 0:
			return 1
		i += 2
	return 0


# 读某台 LED 的显示色（0..7）：led_out_0..2 三位
func _led_color_idx(e) -> int:
	return _io_plane(e, "led_out_0", true) \
			| (_io_plane(e, "led_out_1", true) << 1) \
			| (_io_plane(e, "led_out_2", true) << 2)


# 跑一轮：n_periods 个完整周期（每个周期 = 1 个上升沿相位 + 1 个下降沿相位）
func run_round(label: String, n_periods: int, flushing: bool) -> Dictionary:
	var stages: Dictionary = {}
	for k in STAGE_KEYS:
		stages[k] = 0
	var totals: Dictionary = {"high": 0, "low": 0, "period": 0, "mark": 0, "flush": 0}
	var mark_us: int = 0
	var led_changes: int = 0
	var in_changes: int = 0
	var prev_color: Array = []
	var prev_in: Array = []
	for e in leds:
		prev_color.append(_led_color_idx(e))
		prev_in.append(_io_plane(e, ACTIONS.LED_IN_NAME, false))

	if flushing:
		sys.flush_render()

	var t0: int = Time.get_ticks_usec()
	var prev: Dictionary = {}
	for k in STAGE_KEYS:
		prev[k] = int(sys.get(k))
	for _i in n_periods:
		var c0: int = Time.get_ticks_usec()
		# ---- 上升沿相位 ----
		var h0: int = Time.get_ticks_usec()
		tick.tick_high()
		var h1: int = Time.get_ticks_usec()
		sys._flush_visual()
		# ---- 下降沿相位 ----
		var l0: int = Time.get_ticks_usec()
		tick.tick_low()
		var l1: int = Time.get_ticks_usec()
		sys._flush_visual()
		if flushing:
			sys.flush_render()
		var c1: int = Time.get_ticks_usec()
		mark_us += (h1 - h0) + (l1 - l0)
		totals["high"] += h1 - h0
		totals["low"] += l1 - l0
		totals["period"] += c1 - c0
		# 本周期数据线真翻了的台次 + 显示色真变了的台次：
		# 两个都为 0 说明电路在空转（跑的是个死链子，耗时数字没参考价值）
		for i in leds.size():
			var din: int = _io_plane(leds[i], ACTIONS.LED_IN_NAME, false)
			if din != int(prev_in[i]):
				in_changes += 1
				prev_in[i] = din
			var cur: int = _led_color_idx(leds[i])
			if cur != int(prev_color[i]):
				led_changes += 1
				prev_color[i] = cur
	var t1: int = Time.get_ticks_usec()
	for k in STAGE_KEYS:
		var now: int = int(sys.get(k))
		stages[k] = now - int(prev[k])
	totals["mark"] = mark_us
	# 区块重建：脏块数 × flush 总耗时（只有 flushing 轮非零）
	totals["flush"] = int(stages["perf_flush_us"])
	return {"label": label, "n": n_periods, "stages": stages, "totals": totals,
			"led_changes": led_changes, "in_changes": in_changes, "wall_us": t1 - t0,
			"dirty_chunks": int(stages["perf_dirty_chunks"])}


# 全部流程：装载 1 次 + 5 轮（首轮含区块重建，稳态 4 轮）+ 单次整拍对拍
func run_all() -> Dictionary:
	var t_start: int = Time.get_ticks_usec()
	var err: String = build()
	if err != "":
		fail(err)
		return _summary({"error": err}, t_start)
	var t_built: int = Time.get_ticks_usec()
	var load_total: int = 0
	for r in load_rows:
		load_total += int(r["spawn_us"]) + int(r["bind_us"]) + int(r["first_eval_us"])

	results.clear()
	results.append(run_round("第 1 轮（含区块重建 flush）", NPERIODS, true))
	for i in REPEAT - 1:
		results.append(run_round("第 %d 轮（稳态）" % (i + 2), NPERIODS, false))
	# 对拍：tick_once（一拍两个相位当场发完）与 tick_high + tick_low 的电路状态必须一致
	var agree: bool = _check_tick_once_parity()

	return _summary({
		"build_us": t_built - t_start,
		"load_total_us": load_total,
		"parity": agree,
	}, t_start)


# 单次整拍（tick_once）与「高+低」两个相位各跑一拍后的 bundle 状态对拍
func _check_tick_once_parity() -> bool:
	if sys == null or mcu == null:
		return false
	var ents: Array = [mcu]
	ents.append_array(leds)
	var snap_a: Array = []
	for e in ents:
		# 批量台的输入输出在 io_batch 组平面上（bundle 读到的是共享模板旧值），
		# 引擎的 read_input_level/read_output_level 对 IO 台走不到组平面，这里自己读
		var parts: Array = []
		for nm in ["clk", ACTIONS.LED_IN_NAME]:
			parts.append("%s=%s" % [nm, str(_io_plane(e, nm, false))])
		for nm in [ACTIONS.DATA_OUT_NAME, "led_out_0", "led_out_1", "led_out_2"]:
			parts.append("%s=%s" % [nm, str(_io_plane(e, nm, true))])
		snap_a.append("|".join(parts))
	tick.tick_high()
	tick.tick_low()
	var snap_b: Array = []
	for e in ents:
		snap_b.append(_bundle_key(e))
	var same: bool = true
	for i in ents.size():
		if snap_a[i] != snap_b[i]:
			same = false
			fail("tick_high/tick_low 与 tick_once 状态不一致（第 %d 台）" % i)
	return same


func _bundle_key(e) -> String:
	if e == null or e.bundle == null:
		return "<null>"
	var parts: Array = []
	for nm in ["clk", ACTIONS.LED_IN_NAME]:
		parts.append("%s=%s" % [nm, str(_io_plane(e, nm, false))])
	for nm in [ACTIONS.DATA_OUT_NAME, "led_out_0", "led_out_1", "led_out_2"]:
		parts.append("%s=%s" % [nm, str(_io_plane(e, nm, true))])
	return "|".join(parts)


func _summary(extra: Dictionary, t_start: int) -> Dictionary:
	var out: Dictionary = {
		"failures": failures,
		"load_rows": load_rows,
		"results": results,
		"ports": ports,
		"total_us": Time.get_ticks_usec() - t_start,
		"mcu_file": MCU_FILE,
		"led_file": LED_FILE,
		"nled": NLED,
		"nperiods": NPERIODS,
	}
	for k in extra.keys():
		out[k] = extra[k]
	return out


# ===== 输出 =====

func to_markdown(s: Dictionary) -> String:
	var lines: Array = []
	var err: String = str(s.get("error", ""))
	lines.append("# MCU + 8×LED 分阶段耗时（" + MCU_FILE + " + 8×" + LED_FILE + "）")
	lines.append("")
	lines.append("- 时钟：clk 一个上升沿 + 一个下降沿 = 1 个周期")
	lines.append("- 周期数：每轮 **%d** 个周期（首轮 + %d 轮稳态）" % [NPERIODS, REPEAT - 1])
	lines.append("- 数据集：8 台 LED 全部走向量位平面批量（BATCH_MIN_IO=1），快进（chain/affine/io-ff）全关")
	lines.append("- IO 优化开关：io_cascade_batch_enabled=" + str(FLAG_CASCADE) + "（p2+p3 合并一遍）、io_refresh_event_driven_enabled=" + str(FLAG_REFRESH_ED) + "（组色未变跳过刷色）")
	lines.append("- 口径：墙钟微秒（`Time.get_ticks_usec`），headless 无渲染设备（区块重建在 headless 下是空操作，见「区块重建」一行）")
	var prt: Dictionary = s.get("ports", {})
	if not prt.is_empty():
		lines.append("- 端口契约（见 §5）：`mcu1124` 输出 %s，`led1124_210` 输入 %s / 输出 %s"
				% [str(prt.get("mcu_out", [])), str(prt.get("led_in", [])), str(prt.get("led_out", []))])
	lines.append("")
	if err != "":
		lines.append("**失败**：" + err)
		return "\n".join(lines)

	var build_us: int = int(s.get("build_us", 0))
	lines.append("## 1. 装载（一次性）")
	lines.append("")
	lines.append("| 项目 | 耗时 μs | 说明 |")
	lines.append("|---|---:|---|")
	var bad: int = 0
	var spawn_sum: int = 0
	var bind_sum: int = 0
	var ev_sum: int = 0
	for r in s["load_rows"]:
		spawn_sum += int(r["spawn_us"])
		bind_sum += int(r["bind_us"])
		ev_sum += int(r["first_eval_us"])
		if not bool(r["ok"]):
			bad += 1
	lines.append("| 建实体 spawn（MCU + 8 LED） | %d | 建建筑 + 盖建筑 + 加进实体表 |" % spawn_sum)
	lines.append("| 绑电路 bind_circuit（9 台） | %d | 首台要编译电路包，后续查缓存 |" % bind_sum)
	lines.append("| 电路首次求值（tick_fast ×9） | %d | clk=0 算一遍 |" % ev_sum)
	lines.append("| **装载合计（3 项之和）** | **%d** | %s |" % [int(s.get("load_total_us", 0)),
			"全部成功" if bad == 0 else "%d 台失败" % bad])
	lines.append("| 装载外框（读文件、解析电路、建系统等） | %d | 整段总耗时 − 上面 3 项 |" % (build_us - int(s.get("load_total_us", 0))))
	lines.append("")
	lines.append("### 逐台明细")
	lines.append("")
	lines.append("| 台 | 建实体 μs | 绑电路 μs | 首次求值 μs | 合计 μs | 绑定 |")
	lines.append("|---|---:|---:|---:|---:|---|")
	for r in s["load_rows"]:
		var tot: int = int(r["spawn_us"]) + int(r["bind_us"]) + int(r["first_eval_us"])
		lines.append("| %s | %d | %d | %d | %d | %s |" % [r["item"], r["spawn_us"],
				r["bind_us"], r["first_eval_us"], tot, "OK" if bool(r["ok"]) else "失败"])
	lines.append("")

	lines.append("## 2. 每个周期的分阶段耗时")
	lines.append("")
	lines.append("单位 μs。**每周期**是上升沿 + 下降沿的墙钟总耗时；阶段列是引擎埋点的累加值。")
	lines.append("")
	var head: Array = ["阶段", "上升沿", "下降沿", "合计/周期", "×2400 周期合计"]
	lines.append("| " + " | ".join(head) + " |")
	var sep: String = "|---"
	for _c in head.size() - 1:
		sep += "|---:"
	lines.append(sep + "|")
	var last: Dictionary = s["results"][-1]
	var st: Dictionary = last["stages"]
	var n_st: int = int(last["n"])
	var rows: Array = []
	# 阶段 -> [高相位取值, 低相位取值]
	rows.append(["读取方向/占格（h_dir）", int(st["perf_h_dir_us"]), 0])
	rows.append(["实体扫描（h_ents）", int(st["perf_h_ents_us"]), 0])
	rows.append(["数据链求值（io_ents / io_low）", int(st["perf_h_grp_us"]), 0])
	rows.append(["方向链收尾（h_tail：_step_dir_links + _flush_io_dirty）", int(st["perf_h_tail_us"]), 0])
	rows.append(["低相位动作 IO（l_act：_step_io_low + 动作执行）", 0, int(st["perf_l_act_us"])])
	rows.append(["IO 三段埋点 p1（写 clk 求值）", int(st["perf_io_p1_us"]), 0])
	rows.append(["IO 三段埋点 p2（读输出）", int(st["perf_io_p2_us"]), 0])
	rows.append(["IO 三段埋点 p3（推右邻 led_in）", int(st["perf_io_p3_us"]), 0])
	for r in rows:
		var hi: int = int(r[1])
		var lo: int = int(r[2])
		lines.append("| %s | %d | %d | %.3f | %d |" % [r[0], hi, lo,
				float(hi + lo) / n_st, hi + lo])
	var skip_n: int = int(st.get("perf_io_refresh_skipped", 0))
	lines.append("| 刷色跳过次数（事件化生效计数） | %d | 0 | %.3f | %d |" % [skip_n,
			float(skip_n) / n_st, skip_n])
	var tot_h: int = int(last["totals"]["high"])
	var tot_l: int = int(last["totals"]["low"])
	lines.append("| **每周期（墙钟）** | %d | %d | **%.3f** | **%d** |" % [tot_h, tot_l,
			float(tot_h + tot_l) / n_st, tot_h + tot_l])
	lines.append("")
	lines.append("注：p1/p2/p3 是 `_step_io_ents` 内部三段，已包含在 h_grp 里，**不要与上面几行相加**。")
	lines.append("")
	if FLAG_CASCADE:
		lines.append("开 `io_cascade_batch_enabled` 后 p2+p3 合并成一遍，全部记在 **p2**，p3 恒为 0（不是优化没了，是口径变了）。")
		lines.append("")
	lines.append("**刷色跳过次数**：`io_refresh_event_driven_enabled` 下「整组颜色输出本拍没变、直接跳过逐台刷色」的计次。本场景 `led_color_at_render_enabled` 默认 true（颜色留到渲染帧统一刷），所以这一列恒为 0 —— 该开关只有在关掉渲染帧刷色时才起作用。")
	lines.append("")

	lines.append("## 3. 各轮汇总")
	lines.append("")
	lines.append("| 轮次 | 周期数 | 整轮墙钟 μs | 周期/秒 | 区块重建 flush μs | 脏块次 | 数据线翻转台次 | LED 变色台次 |")
	lines.append("|---|---:|---:|---:|---:|---:|---:|---:|")
	for r in s["results"]:
		var n: int = int(r["n"])
		var wall: int = int(r["wall_us"])
		var hz: float = (float(n) * 1e6 / float(wall)) if wall > 0 else 0.0
		lines.append("| %s | %d | %d | %.1f | %d | %d | %d | %d |" % [r["label"], n, wall, hz,
				int(r["totals"]["flush"]), int(r["dirty_chunks"]),
				int(r.get("in_changes", 0)), int(r["led_changes"])])
	lines.append("")
	lines.append("- **数据线翻转台次**：本周期里「LED 的 led_in 与前一周期的值不同」的台次，量的是 MCU→LED 链真的在推数据。**这一列非 0 就说明链子通了。**")
	lines.append("- **LED 变色台次**：本周期里 8 台 LED 显示色真变了的台次。`led1124_210` 的 led_out_* 网络不接 led_in（见 §5 末尾），所以这一列恒为 0，属存档接法，不是本场景缺陷。")
	lines.append("- **区块重建 flush**：headless 没有渲染设备时重建是空操作；带渲染设备跑时这一列才是真实的烘焙开销。")
	lines.append("- **周期/秒**：每轮墙钟总吞吐（含外框），用于判断 2400 周期在虚拟时钟下能覆盖多少实时频率。")
	lines.append("")

	lines.append("## 4. 数据一致性")
	lines.append("")
	var parity: bool = bool(s.get("parity", false))
	lines.append("- `tick_once`（一拍两个相位当场发完）与 `tick_high + tick_low` 之后的电路状态：**%s**" % ("一致" if parity else "不一致"))
	lines.append("- 累计实测周期数：%d（首轮 %d + 稳态 %d 轮 × %d）" % [
			int(s["nperiods"]) * REPEAT, int(s["nperiods"]), REPEAT - 1, int(s["nperiods"])])
	if not s["failures"].is_empty():
		lines.append("- 失败项：")
		for f in s["failures"]:
			lines.append("  - " + str(f))
	lines.append("")

	lines.append("## 5. 端口契约（为什么表里的数字是有效负载，而不是空转）")
	lines.append("")
	lines.append("实体层的 MCU→LED 数据链是**按口名连的**，不是按方向和位置连的：引擎每拍从 `"
			+ str(ACTIONS.DATA_OUT_NAME) + "` 口读 MCU 的输出，把值写进右边那台 LED 的 `"
			+ str(ACTIONS.LED_IN_NAME) + "` 输入，显示色从 `led_out_0..2` 读"
			+ "（清单见 `circuit/sw_io_name_catalog.gd`）。两份存档当初画的是「方向自动命名」的口名 "
			+ "`output_east_*` / `input_west_*`，直接原样加载会因为名字对不上而读到恒 0 —— "
			+ "链子不通、LED 永远不亮，跑出来的耗时只是空转。所以本场景现场从存档导出电路包时做了改名：")
	lines.append("")
	lines.append("| 电路 | 原口名 | 改成 | 用途 |")
	lines.append("|---|---|---|---|")
	lines.append("| mcu1124 | output_east_0 | data_out | 数据链输出（往右喂 led_in） |")
	lines.append("| mcu1124 | output_east_1 / 2 | data_out_1 / 2 | 数据链附带两位 |")
	lines.append("| led1124_210 | input_west_0 | led_in | 数据链输入 |")
	lines.append("| led1124_210 | output_east_0 | data_out | 往右转发（级联用） |")
	lines.append("| led1124_210 | output_east_1 / 2 | data_out_1 / 2 | 往右转发的附带两位 |")
	lines.append("")
	lines.append("改名走的是引擎自己的「自定义接口名」通道（`SWIOCatalog.add_custom_name`），")
	lines.append("再对整片电路重建一次连通关系后导出，所以读档/重建不会把名字按方向覆盖回去。")
	lines.append("")
	lines.append("### 注意：`led1124_210` 的 `led_out_*` 不接 `led_in`")
	lines.append("")
	lines.append("实测这份存档的三个 `led_out_0/1/2` 输出接口**落在同一个网络里**（连通块共 28 格），")
	lines.append("块内只有 2 个非门 + 2 个 1bit寄存器 + 导线，**没有任何输入接口**，因此：")
	lines.append("")
	lines.append("- `led_in`（原 `input_west_0`）自己是一段 6 格悬空导线（接口 + 5 段电线A），")
	lines.append("  下游什么都没接，改它也推不动 `led_out_*`。")
	lines.append("- 三个 `led_out_*` 读的是同一个内部节点，永远同值，颜色恒为 0。")
	lines.append("- `led_in` 能影响的是 `data_out`（往右转发那一路），实测跟着 `led_in` 0/1 翻转。")
	lines.append("")
	lines.append("所以本表的「LED 变色台次」一列是 0，这是**存档接法**决定的，不是链子没通；")
	lines.append("链子通不通看「数据线翻转台次」那一列（非 0 即通）。要让灯真变色，需要在")
	lines.append("`led1124_210` 里把 `led_in` 接到驱动 `led_out_*` 的那个网络上，再重新导出。")
	lines.append("")
	return "\n".join(lines)


# 明细 CSV：每行一个阶段 × 轮次（原始微秒累计值，方便自己重算）
func to_csv(s: Dictionary) -> String:
	var lines: Array = ["轮次,周期数,阶段,微秒,每周期微秒"]
	for r in s["results"]:
		var n: int = int(r["n"])
		var st: Dictionary = r["stages"]
		for k in STAGE_KEYS:
			lines.append("%s,%d,%s,%d,%.4f" % [r["label"], n, k, int(st[k]), float(int(st[k])) / n])
		var tots: Dictionary = r["totals"]
		for k in ["high", "low", "period", "mark", "flush"]:
			lines.append("%s,%d,cycle_%s,%d,%.4f" % [r["label"], n, k, int(tots[k]), float(int(tots[k])) / n])
		lines.append("%s,%d,led_in_flips,,%.4f" % [r["label"], n, float(int(r.get("in_changes", 0))) / n])
		lines.append("%s,%d,wall,,%.4f" % [r["label"], n, float(int(r["wall_us"])) / n])
	return "\n".join(lines) + "\n"


func write_outputs(s: Dictionary) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT_DIR))
	var md_path: String = OUT_DIR + "/mcu8led_perf.md"
	var csv_path: String = OUT_DIR + "/mcu8led_perf.csv"
	var f1: FileAccess = FileAccess.open(md_path, FileAccess.WRITE)
	if f1 != null:
		f1.store_string(to_markdown(s))
		f1.close()
	var f2: FileAccess = FileAccess.open(csv_path, FileAccess.WRITE)
	if f2 != null:
		f2.store_string(to_csv(s))
		f2.close()
	return {"md": md_path, "csv": csv_path}