class_name SWCircuitBundle extends RefCounted

# ==========================================================================
# .swcir 的加载产物：一份**不依赖任何建筑实体**的可运行电路。
#
# 里外两层：
#   外：名称接口（clk / move / rotation → 写入源槽 / 读取 net 槽）
#   里：prog（compile_netlist 的产物）+ SWLogicRuntime（自持状态）
#
# 为什么要它：机器人场景没有电路层，拿不到 SWBuildCompoentCircuit / SWNet；
# 但 SWNetlist → SWGateCompiler.compile_netlist → SWLogicRuntime 这条链本来就只吃整数表，
# 所以「导出一次、离线跑很多次」是免费的。
#
# 槽位约定（与实体路径完全一致，靠 compile_netlist 保证）：
#   - 输入：prog.dev_slots[dev] 就是该源元件的 slot；src_levels 的下标是
#     prog.input_slots.find(slot)，即「第几个源」，与 SWLogicRuntime.set_source(i, lv) 同序
#   - 输出：net 的 slot = prog.net_id_to_slot[netId]；多个端口相连时按 OR 汇聚
#     （与灯泡「任一输入为高即亮」同口径）
# ==========================================================================

# 编译产物与状态机
var netlist: SWNetlist = null
var prog: SWGateProgram = null
var runtime: SWLogicRuntime = null

# ===== TC 事件内核（灰度，见 SwDefine.tc_sim_enabled）=====
# use_tc=true 时 tick / 读写全部走 SWTCSim（门级事件驱动）；旧 runtime 仍建好并
# 同步接收源写入，作为回退基线与对拍参照（切回 use_tc=false 不丢输入状态）。
# 寄存器状态在 enable_tc 切换时从 runtime 搬运（接管边界不倒带）。
const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
var use_tc: bool = false
var tc = null                       # SWTCSim；null = 未启用
var _tc_tick: int = 0
var _tc_prev_nets := PackedInt32Array()
var _tc_prev_leds := PackedInt32Array()
var _tc_prev_q := PackedInt32Array()
# 上一次看到的全局灰度旗标值（懒同步用，见 _tc_sync_flag）
var _tc_flag_seen: bool = false
# 显式 enable_tc 调用后钉住：懒同步不再动它（对拍参照 / 单 bundle 覆盖用）。
# setup 经旗标启用的不钉住，UI 旗标变化照常接管。
var _tc_pinned: bool = false

# name -> 源序号（喂给 SWLogicRuntime.set_source）；-1 = 该接口没接到任何 net
var input_slots: Dictionary = {}
# name -> PackedInt32Array（net slot 列表）；空 = 没读到任何 net
var output_slots: Dictionary = {}

# name -> netlist 里的 dev 下标（排障与存档回放用）
var dev_of_input: Dictionary = {}
var dev_of_output: Dictionary = {}
# 这个 bundle 是否**纯组合**（没有寄存器）：纯组合只要输入没变，重算必然同结果
var _stateless: bool = false
# 输入自上次 tick 以来是否真的变过（纯组合靠它跳过无意义的重算）
var _src_dirty: bool = true
# 上面两个清单的排序缓存（见 input_names / output_names）
var _names_in: Array = []
var _names_out: Array = []
# 电路里有没有组合环路（编译器把环路节点排在最后一层，靠每 tick 迭代收敛）。
# 只在建 program 时扫一次：只有真有环的电路才付「迭代到稳定」的代价。
var _has_loop: bool = false
# 有没有寄存器拿**别的寄存器**的输出当时钟（纹波接法）。
# 只有这种接法才需要「一次 tick 之后把寄存器状态补到不变」，普通同步电路
# 每个时钟沿一拍只锁存一层就够了 —— 不判这个的话每个 tick 都要多算一整遍
var _needs_cascade: bool = false

# 组合环路收敛的最大补算轮数（见 settle()）：一般 2 轮就稳定，留点余量给深环
const SETTLE_CAP: int = 6
# 寄存器级联（纹波接法）补算的轮数上限：位数多的计数器也能一次推完
const CASCADE_CAP: int = 12

# ===== 整拍原生快路径（SWRobotBeat）=====
# 高相位「写检测码 → clk 低拍 → clk 高拍 → 读动作位图」整段下沉到 C++，
# 一拍只跨语言一次。prepare_beat() 建桥，beat_ready() 为 true 时实体层走快路径，
# 否则照旧走 set_input/tick_fast 慢路径（两条路结果必须一致，见 test_robot_beat_parity）。
# use_beat=false 可强制走慢路径（对拍基准 / 排障用）
var use_beat: bool = true
# prepare_beat 的结果说明（成功 "ok(expr-native)"，失败给原因；实体层按文件打印一次）
var beat_reason: String = ""
# SWRobotBeat 实例（原生类，ClassDB 实例化，故不写类型）；null = 没建桥
var _beat = null
# clk / detect_res_i 的源序号缓存：beat 步之后按这些下标把源电平回写 GDScript 侧，
# 避免逐源 get_src_level 的跨语言调用
var _beat_clk_src: int = -1
var _beat_res_src := PackedInt32Array()


# ins / outs 的元素：{"name": String, "dev": int}
# （.swcir 里解析出来的接口表；dev 是该电路 netlist 里元件表的下标）
# src_levels 的元素：{"dev": int, "level": int}，源元件的初始电平（可省略）
#
# 注意：这是**实例方法**而不是 static —— 新建脚本的 class_name 此刻还不在全局类缓存里，
# 本文件内部也不能按类名 new 自己（会 Identifier not found）。由调用方 preload 后 .new()
func setup_from_netlist(nl: SWNetlist, ins: Array, outs: Array, src_levels: Array = []) -> void:
	netlist = nl
	prog = SWGateCompiler.new().compile_netlist(nl)
	runtime = SWLogicRuntime.new()
	runtime.setup(prog)
	for e in ins:
		var name: String = str(e.get("name", ""))
		var dev: int = int(e.get("dev", -1))
		if name.is_empty() or dev < 0:
			continue
		dev_of_input[name] = dev
		input_slots[name] = _source_index_of(dev)
	# 源初始电平：没有这一段的老文件全部按 0 起（与历史行为一致）
	for e in src_levels:
		set_source_level(int(e.get("dev", -1)), int(e.get("level", 0)))
	for e in outs:
		var oname: String = str(e.get("name", ""))
		var odev: int = int(e.get("dev", -1))
		if oname.is_empty() or odev < 0:
			continue
		dev_of_output[oname] = odev
		output_slots[oname] = _net_slots_of(odev)
	#有没有寄存器决定了能不能走「输入没变就不重算」的快路径
	_stateless = prog.reg_slots.is_empty()
	# 有没有组合环路：有环才需要在每次求值之后迭代到稳定（见 _tick_converged）
	_has_loop = false
	for f in prog.loop_slot_flags:
		if f != 0:
			_has_loop = true
			break
	_needs_cascade = _compute_needs_cascade()
	_src_dirty = true
	# 灰度开关在 setup 时读取：默认旧内核，SwDefine.tc_sim_enabled=true 才换心
	_tc_flag_seen = SwDefine.tc_sim_enabled
	if SwDefine.tc_sim_enabled:
		_set_tc(true)              # 经旗标启用 → 不钉住，UI 旗标变化照常接管


# ===== 接口查询 =====
func has_input(name: String) -> bool:
	return input_slots.has(name)


func has_output(name: String) -> bool:
	return output_slots.has(name)


# 名字清单缓存：每拍都要问一次（实体层收集高电平输出名、算时序额外轨），
# 而 keys()+sort() 是每次都新建数组，没必要；返回的数组**调用方只读、不要改**
func input_names() -> Array:
	if _names_in.is_empty() and not input_slots.is_empty():
		_names_in = input_slots.keys()
		_names_in.sort()
	return _names_in


func output_names() -> Array:
	if _names_out.is_empty() and not output_slots.is_empty():
		_names_out = output_slots.keys()
		_names_out.sort()
	return _names_out


# ===== 命令入 / 结果出 =====
# 写输入电平；名字不存在或该接口没接 net 时静默忽略（面板会先校验接口齐不齐）
func set_input(name: String, level: int) -> void:
	var i: int = int(input_slots.get(name, -1))
	if i < 0:
		return
	var v: int = 1 if level != 0 else 0
	#只有真的变了才置脏：纯组合子电路靠这个跳过「输入没动还重算」
	if runtime.src_levels[i] != v:
		_src_dirty = true
	runtime.set_source(i, v)
	if tc != null:
		tc.set_source(i, v)
	#建过桥就同步原生侧源电平（无论 use_beat 开关）：慢路径写过的输入，
	#切回快路径时 beat 的 src 必须一致，否则 step_high 摊源会摊出旧值
	if _beat != null:
		_beat.set_src(i, v)


# 读回当前写入的输入电平（0/1，调试用）
func input_level(name: String) -> int:
	var i: int = int(input_slots.get(name, -1))
	if i < 0 or i >= runtime.src_levels.size():
		return 0
	return runtime.src_levels[i]


# 按 netlist 的 dev 下标写源电平（读档时灌初值用；不是源的 dev 静默忽略）
func set_source_level(dev: int, level: int) -> void:
	if runtime == null or prog == null:
		return
	_src_dirty = true
	var i: int = _source_index_of(dev)
	runtime.set_source(i, level)
	if tc != null:
		tc.set_source(i, level)
	if _beat != null and i >= 0:
		_beat.set_src(i, level)


# 按源序号整批写源电平（分屏右屏开关/按钮即时同步用）：与 set_input 同口径，
# 置脏 + runtime + tc + 原生 beat 三处都写，下一拍立刻生效。条数对不上按较小者写。
func apply_source_levels(vals: PackedInt32Array) -> void:
	if runtime == null:
		return
	var n: int = mini(vals.size(), runtime.src_levels.size())
	for i in n:
		if vals[i] < 0:
			continue  # -1 = 该源不由右屏开关决定（时钟/外部输入），别碰
		var v: int = 1 if vals[i] != 0 else 0
		if runtime.src_levels[i] != v:
			_src_dirty = true
		runtime.set_source(i, v)
		if tc != null:
			tc.set_source(i, v)
		if _beat != null:
			_beat.set_src(i, v)


# 读回当前全部源电平（序 = 源序号 = 导出 input_slots 序），与 apply_source_levels 对称。
# 给「状态跟着物品走」用：物品自己的开关/按钮电平要能被采集走
func source_snapshot() -> PackedInt32Array:
	if runtime == null:
		return PackedInt32Array()
	return runtime.src_levels.duplicate()


# 寄存器 Q 的一行摘要（排障打印用，高位在后）：没寄存器返回 "-"
func reg_q_text() -> String:
	if tc != null:
		return tc.reg_q_text()
	if runtime == null or runtime.reg_state.is_empty():
		return "-"
	var parts := PackedStringArray()
	var i: int = runtime.reg_state.size() / 2 - 1
	while i >= 0:
		parts.append(str(runtime.reg_state[i * 2]))
		i -= 1
	return "".join(parts)


# ===== 寄存器状态搬运（分屏接管边界用）=====
# 返回 stride2 = [q, last_clk]；last_clk 0=低 1=高 -1=还没对齐
func snapshot_regs() -> PackedInt32Array:
	if tc != null:
		return tc.reg_state_compat()
	if runtime == null:
		return PackedInt32Array()
	return runtime.reg_state.duplicate()


# 按现值续跑：让本电路从另一份仿真停下的那一刻接着算，而不是退回读档初值。
# 不搬这一步，分屏一进一出机器人就会「倒带」（用户看到的「开界面一个结果、关掉又一个」）
func apply_reg_state(st: PackedInt32Array) -> void:
	if runtime == null or st.is_empty():
		return
	#寄存器个数对不上就别硬灌（例如源电路有 3 个寄存器、这份只有 0 个）：
	#两边条数不同说明不是同一条电路的同一份状态，灌进去只会把引擎数组写错位
	if netlist != null and st.size() / 2 != netlist.reg_devs.size():
		return
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	for i in st.size() / 2:
		q.append(st[i * 2])
		lc.append(st[i * 2 + 1])
	runtime.init_reg_state(q, lc)
	_tc_apply_reg_state(st)
	_src_dirty = true


# 从 .swcir 的 regs 段恢复（文件里的 dev 下标 → 本电路寄存器序号）。
# 文件没这段（旧存档）就保持上电值，不报错
func apply_regs(regs: Array) -> void:
	if runtime == null or prog == null or netlist == null or regs.is_empty():
		return
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	for i in netlist.reg_devs.size():
		q.append(0)
		lc.append(-1)
	for rec: Dictionary in regs:
		var dev: int = int(rec.get("dev", -1))
		var idx: int = netlist.reg_devs.find(dev)
		if idx < 0 or idx >= q.size():
			continue
		if int(rec.get("q", SwDefine.CircuitSignal.LOW)) == SwDefine.CircuitSignal.HIGH:
			q[idx] = 1
		var clk: int = int(rec.get("clk", SwDefine.CircuitSignal.LOW))
		if clk == SwDefine.CircuitSignal.HIGH:
			lc[idx] = 1
		elif clk == SwDefine.CircuitSignal.LOW:
			lc[idx] = 0
	runtime.init_reg_state(q, lc)
	if tc != null:
		for i in q.size():
			tc.set_reg_q(i, q[i])
			if lc[i] >= 0:
				tc.set_net_baseline(tc.dffs[i].clk_net, lc[i])


func tick() -> SWSimResult:
	_tc_sync_flag()
	if tc != null:
		return _tc_tick_result()
	_src_dirty = false
	return runtime.tick()


# 只推进状态、不打包差分结果（机器人每拍跑两次 tick 走它：没人读结果，
# 但 tick() 要扫全部 net/灯泡/寄存器，几十台机器人时是纯浪费）。
# 纯组合（无寄存器）且输入自上次 tick 后没变过 → 直接跳过：
#   一个 .swcir 常带十几条分组（用户实测 17 条），多数是「开关 -> detect_sig_k」
#   这类组合分组；一拍两个相位里只有高相位前写过输入，低相位那次重算必然同结果。
# 寄存器电路不吃这套（时间与锁存要推进），照旧每相位 tick。
func tick_fast() -> void:
	if runtime == null:
		return
	_tc_sync_flag()
	if _stateless and not _src_dirty:
		return
	_src_dirty = false
	if tc != null:
		# 事件驱动收敛：堆空时是 O(1) 早退；纹波 / 组合环由事件链天然推完，
		# 不需要旧内核的 _cascade_regs / _settle_loops 补算。
		# 注意：与旧 tick_fast 同口径——**不滚动差分基线**（旧 _prev_nets 只在
		# _make_result 里更新，首次 tick() 全量报 changed；TC 用空基线复刻该口径）
		tc.settle()
		_apply_reset()
		return
	_tick_converged()
	_apply_reset()


# 一次求值 + 收敛（级联寄存器、组合环路都在这里补完）。
# 放在 tick_fast 内部而不是外面另调 settle()，有两个原因：
#   * SWCircuitSet（多分组电路）根本没转发 settle，外面 call("settle") 对它全是空操作；
#   * 「一次 tick 之后应该是什么值」属于 tick 自己的语义，放在外面迟早有人漏调。
# 两个收敛循环都用 runtime.tick_fast() 裸调，不会再递归回 tick_fast。
func _tick_converged() -> void:
	# 纯组合、无环：一次求值就是最终值，不用前后比对
	if _stateless and not _has_loop:
		runtime.tick_fast()
		return
	# 前后快照：只有真的变了才需要补算。
	# 不做这个判断的话，每个 tick 都至少多算一遍（补算循环要先算一次才能发现「没变」），
	# IO 每拍有 4 次 tick，等于白付一倍算力
	var out_before: int = read_output_bits(output_names()) if _has_loop else 0
	var reg_before: PackedInt32Array = runtime.reg_state.duplicate() if _needs_cascade else PackedInt32Array()
	runtime.tick_fast()
	# 级联寄存器收敛：寄存器拿别的寄存器的 Q 当时钟（纹波接法）时，一次 evaluate
	# 只锁存一层 —— 下级要等下一次求值才翻，输出口就「一个比一个慢半拍」。
	# 这里把寄存器状态补到不变为止（与编辑器侧 _settle_register_cascade 同口径）。
	# 时钟不依赖别的寄存器的电路（普通同步接法）不进这一步：一拍只锁存一层就是对的
	if _needs_cascade and runtime.reg_state != reg_before:
		_cascade_regs()
	# 组合环路：一次求值只把环往前推一环，环路深处的端口会「一张图比一张图慢半拍」。
	# clk 电平没变，所以不会多锁存寄存器；输出没动就不用再推。
	if _has_loop and read_output_bits(output_names()) != out_before:
		_settle_loops()


# 寄存器级联补算：clk 电平没变，只有新涨起来的 clk 沿才会锁存，
# 所以每补一次就把纹波链往前推一级，直到状态不再变（或到 CASCADE_CAP）
func _cascade_regs() -> void:
	var last: PackedInt32Array = runtime.reg_state.duplicate()
	for i in CASCADE_CAP:
		runtime.tick_fast()
		var now: PackedInt32Array = runtime.reg_state.duplicate()
		if now == last:
			return
		last = now


# 复位后处理（南向 reset，高电平异步清零）：每拍求值/收敛之后，
# 凡 reset net 为高的寄存器把 Q 清 0。reset 未接线（dev_reset_net=-1）时整函数 O(reg) 早退，
# 不影响既有电路。清 0 后补一次求值把 Q→输出传播出去（clk 不变不会多锁存）。
func _apply_reset() -> void:
	if netlist == null or netlist.reg_devs.is_empty():
		return
	var any := false
	for dev in netlist.reg_devs:
		if dev >= 0 and dev < netlist.dev_reset_net.size() and netlist.dev_reset_net[dev] >= 0:
			any = true
			break
	if not any:
		return
	if tc != null:
		var cleared := false
		for i in netlist.reg_devs.size():
			var rn: int = netlist.dev_reset_net[netlist.reg_devs[i]]
			if rn < 0:
				continue
			var ni: int = int(netlist.net_id_to_index.get(rn, -1))
			if ni < 0 or ni >= tc.nets.size():
				continue
			if tc.nets[ni].value != 0 and tc.reg_q(i) != 0:
				tc.set_reg_q(i, 0)
				cleared = true
		if cleared:
			tc.settle()
		return
	if runtime == null:
		return
	var st: PackedInt32Array = runtime.reg_state
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	var changed := false
	for i in netlist.reg_devs.size():
		var rn: int = netlist.dev_reset_net[netlist.reg_devs[i]]
		var lv: int = 0
		if rn >= 0:
			var ni: int = int(netlist.net_id_to_index.get(rn, -1))
			if ni >= 0 and ni < runtime.slot_vals.size():
				lv = int(runtime.slot_vals[ni])
		var cur: int = int(st[i * 2]) if i * 2 < st.size() else 0
		if lv != 0 and cur != 0:
			cur = 0
			changed = true
		q.append(cur)
		lc.append(int(st[i * 2 + 1]) if i * 2 + 1 < st.size() else -1)
	if changed:
		runtime.init_reg_state(q, lc)
		runtime.tick_fast()


# 静态判断「寄存器时钟是否依赖别的寄存器的输出」：
# 从每个寄存器的 clk net 出发沿驱动者往上走，撞到寄存器就是纹波接法。
# 只做一次（建 program 时），代价与网表规模同阶；省下的是每个 tick 的一整遍求值
func _compute_needs_cascade() -> bool:
	if netlist == null or netlist.reg_devs.is_empty():
		return false
	if netlist.net_driver_offs.size() < 2:
		return false
	var seen: Dictionary = {}
	var stack: Array = []
	for r in netlist.reg_devs:
		if r < 0 or r >= netlist.dev_clk_net.size():
			continue
		var cn: int = int(netlist.dev_clk_net[r])
		if cn >= 0 and cn + 1 < netlist.net_driver_offs.size():
			stack.append(cn)
	while not stack.is_empty():
		var n: int = int(stack.pop_back())
		if seen.has(n):
			continue
		seen[n] = true
		var lo: int = int(netlist.net_driver_offs[n])
		var hi: int = int(netlist.net_driver_offs[n + 1])
		for i in range(lo, hi):
			var d: int = int(netlist.net_driver_flat[i])
			if d < 0 or d >= netlist.dev_kind.size():
				continue
			if int(netlist.dev_kind[d]) == SWNetlist.DEV_REG:
				return true
			# 门的上游 net 继续往上走（源没有上游，走到头自然停）
			for p in 4:
				var pn: int = int(netlist.dev_pins[d * 4 + p])
				if pn >= 0 and pn + 1 < netlist.net_driver_offs.size():
					stack.append(pn)
	return false


# 组合环路迭代到收敛：按输出位图比对，变了就再推一轮，最多 max_iter 次
func _settle_loops(max_iter: int = SETTLE_CAP) -> int:
	if runtime == null:
		return 0
	var names: Array = output_names()
	var last: int = read_output_bits(names)
	for i in max_iter:
		runtime.tick_fast()
		var now: int = read_output_bits(names)
		if now == last:
			return i + 1
		last = now
	return max_iter


# 兼容壳：收敛已经并进 tick_fast()（见 _tick_converged），所以没环时它什么都不做。
# 留着这个名字是因为实体层/编辑器侧还有调用点，删掉会连带一串改动。
func settle(max_iter: int = SETTLE_CAP) -> int:
	if tc != null:
		tc.settle()
		return 0
	if not _has_loop:
		return 0
	return _settle_loops(max_iter)


# ===== 整拍原生快路径（SWRobotBeat 桥接）=====
# 建桥：把本电路的表达式求值器（runtime.expr.native_eval，已 upload）连同
# 输入/输出槽位表交给 SWRobotBeat。共享同一个 SWExprEval 实例 → 寄存器锁存与
# 值缓冲天然一致，慢路径 tick_fast 与快路径 beat_step_high 可以交替走而不走叉。
# 失败返回 false 并写 beat_reason，实体层自动退回慢路径（不影响功能，只影响速度）。
func prepare_beat(action_names: Array, sig_names: Array, res_names: Array) -> bool:
	_beat = null
	beat_reason = ""
	if runtime == null or prog == null:
		beat_reason = "runtime 未建立"
		return false
	if tc != null:
		beat_reason = "TC 事件内核启用，整拍原生桥未接（走慢路径）"
		return false
	# 整拍下沉只挂在「表达式 DAG + 原生求值」这条路上：
	# gate 引擎的寄存器语义不在 C++ 里复刻第二套（见 SWLogicRuntime.is_expr_active 注释）
	if not runtime.is_expr_active():
		beat_reason = "非表达式DAG+原生求值路径"
		return false
	# 组合环路 / 纹波寄存器需要 tick 之后迭代收敛（_tick_converged），
	# 而 SWRobotBeat 一步只跑低/高两拍、不做收敛补算 —— 这类电路走慢路径才正确
	if _has_loop or _needs_cascade:
		beat_reason = "含组合环路/纹波寄存器，整拍不做收敛补算"
		return false
	if not ClassDB.class_exists(&"SWRobotBeat"):
		beat_reason = "SWRobotBeat 未注册（GDExtension 未构建）"
		return false
	var beat = ClassDB.instantiate(&"SWRobotBeat")
	if beat == null:
		beat_reason = "SWRobotBeat 实例化失败"
		return false
	var sig_csr: Array = _beat_csr(sig_names)
	var act_csr: Array = _beat_csr(action_names)
	var res_src := PackedInt32Array()
	for n in res_names:
		res_src.append(int(input_slots.get(str(n), -1)))
	var clk_src: int = int(input_slots.get("clk", -1))
	# 单 Array 传参（多 packed array 形参会坏栈，见 SWExprEval::upload 注释）
	var tables: Array = [
		runtime.expr.native_eval,
		prog.input_slots,
		runtime.src_levels,
		clk_src,
		sig_csr[0], sig_csr[1],
		res_src,
		act_csr[0], act_csr[1],
		prog.slot_count,
	]
	if not beat.setup(tables):
		beat_reason = "SWRobotBeat.setup 失败"
		return false
	# 值缓冲对齐 GDScript 基线（prepare 时通常两边全 0；跑过几拍再重建桥时防御用）
	beat.init_prev(runtime._expr_vals)
	_beat = beat
	_beat_clk_src = clk_src
	_beat_res_src = res_src
	beat_reason = "ok(expr-native)"
	return true


# 名字清单 → CSR（off[n+1], flat）：第 i 个名字对应 flat[off[i]..off[i+1]) 的 net slot。
# 名字没有输出口时该组为空（读出来恒 0）。PackedInt32Array 是值类型，只能 return 不能 out 参
func _beat_csr(names: Array) -> Array:
	var off := PackedInt32Array()
	var flat := PackedInt32Array()
	for n in names:
		off.append(flat.size())
		var slots = output_slots.get(str(n), null)
		if slots != null:
			for s in slots:
				flat.append(int(s))
	off.append(flat.size())
	return [off, flat]


# 快路径是否可用：建过桥、原生侧就绪、且没被 use_beat=false 关掉
func beat_ready() -> bool:
	return use_beat and _beat != null and _beat.is_ready()


# 读方向码（上一拍的 detect_sig_0..2 输出，sig_0 权 4）；没建桥返回 0
func beat_sig_dir() -> int:
	if _beat == null:
		return 0
	return int(_beat.read_sig_dir())


# 高相位整拍：写检测码 → clk=0 tick → clk=1 tick → 返回动作位图（第 i 位 = action_names[i]）。
# 原生侧直接改了共享 SWExprEval 的值缓冲与锁存态，步后把 GDScript 侧视图拉齐，
# output_level / reg_q_text / 下一次慢路径 tick 读到的都是同一份状态
func beat_step_high(code: int) -> int:
	if _beat == null:
		return 0
	var m: int = int(_beat.step_high(code))
	var vals: PackedInt32Array = _beat.get_values()
	runtime._expr_vals = vals
	runtime.slot_vals = vals
	var ls: PackedInt32Array = _beat.get_lock_state()
	runtime.reg_state = ls
	if runtime.expr != null:
		runtime.expr.lock_state = ls
	# step_high 只动过 res 与 clk 两类源：按已知下标回写（不逐源跨语言读）
	var rn: int = _beat_res_src.size()
	for i in rn:
		var si: int = _beat_res_src[i]
		if si >= 0 and si < runtime.src_levels.size():
			runtime.src_levels[si] = (code >> (rn - 1 - i)) & 1
	if _beat_clk_src >= 0 and _beat_clk_src < runtime.src_levels.size():
		runtime.src_levels[_beat_clk_src] = 1
	runtime.tick_count += 2
	_src_dirty = true
	return m


# 低相位：clk 源拉低（不 tick）。与慢路径 set_input("clk",0) 同口径：
# 值缓冲保持高相位结果，下一次 tick / beat_step_high 自然覆盖
func beat_step_low() -> void:
	if _beat == null:
		return
	_beat.step_low()
	if _beat_clk_src >= 0 and _beat_clk_src < runtime.src_levels.size():
		runtime.src_levels[_beat_clk_src] = 0
	_src_dirty = true


# 读输出电平（0/1）：所连 net 任一为高即 1
func output_level(name: String) -> int:
	var slots = output_slots.get(name, null)
	if slots == null:
		return 0
	if tc != null:
		for s in slots:
			if tc.net_value(int(s)) != 0:
				return 1
		return 0
	var vals: PackedInt32Array = runtime.slot_vals
	for s in slots:
		if s >= 0 and s < vals.size() and vals[s] != 0:
			return 1
	return 0


# 批量读：返回位图，第 i 位 = names[i] 的输出电平。
# 机器人每拍要读 move/rotation/push（开时序时还有十几条监测轨），
# 逐个 output_level 就是 N 次函数调用 + N 次「名字 -> slot」查表，这里一次循环搞定
func read_output_bits(names: Array) -> int:
	var m: int = 0
	if runtime == null:
		return 0
	if tc != null:
		for i in names.size():
			var tslots = output_slots.get(str(names[i]), null)
			if tslots == null:
				continue
			for s in tslots:
				if tc.net_value(int(s)) != 0:
					m |= 1 << i
					break
		return m
	var vals: PackedInt32Array = runtime.slot_vals
	var n: int = vals.size()
	for i in names.size():
		var slots = output_slots.get(str(names[i]), null)
		if slots == null:
			continue
		for s in slots:
			if s >= 0 and s < n and vals[s] != 0:
				m |= 1 << i
				break
	return m


# 批量写位：names[i] 对应的输入口写 (code >> (bit_base - i)) & 1。
# 机器人每拍要写 8 个 detect_res 口（编号小的在左 = 高位），
# 改成一次循环比 8 次 set_input 省掉一大半函数调用与查表
func write_input_bits(names: Array, code: int, bit_base: int) -> void:
	if runtime == null:
		return
	var levels: PackedInt32Array = runtime.src_levels
	var n: int = levels.size()
	for i in names.size():
		var s: int = int(input_slots.get(str(names[i]), -1))
		if s < 0 or s >= n:
			continue
		var v: int = (code >> (bit_base - i)) & 1
		if levels[s] != v:
			levels[s] = v
			_src_dirty = true
			if tc != null:
				tc.set_source(s, v)
		# 同步原生侧源电平（慢路径写检测码时也要让 beat.src 保持一致，见 set_input 注释）
		if _beat != null:
			_beat.set_src(s, v)


# 复位到上电态（换了绑定电路 / 重新开始时用）
func reset() -> void:
	_src_dirty = true
	if runtime != null:
		runtime.reset()
	if tc != null:
		tc.setup(netlist)          # 与 runtime.reset 同口径：源全 0 / Q=0 / 未对齐
		_tc_tick = 0
		_tc_prev_nets = PackedInt32Array()
		_tc_prev_leds = PackedInt32Array()
		_tc_prev_q = PackedInt32Array()
	# 原生侧同步清零（src / 值缓冲 / 锁存态）；锁存态与 runtime.reset 推下去的一致
	if _beat != null:
		_beat.reset()


func describe() -> String:
	return "bundle in=%s out=%s %s" % [
		str(input_names()), str(output_names()),
		netlist.describe() if netlist != null else "netlist=null"]


# ===== TC 内核切换与结果打包 =====
# 全局灰度旗标懒同步：UI 只改 SwDefine.tc_sim_enabled，各 bundle 在下一次 tick
# 察觉旗标变化就自动换心（UI 不必枚举活 bundle）。只对「旗标变化」反应，不与
# use_tc 比对——显式 enable_tc(true) 的单 bundle 覆盖（对拍测试用）不会被回退。
func _tc_sync_flag() -> void:
	var flag: bool = SwDefine.tc_sim_enabled
	if flag == _tc_flag_seen:
		return
	_tc_flag_seen = flag
	if _tc_pinned:
		return                     # 显式覆盖的 bundle 不受旗标变化影响
	_set_tc(flag)


# 即时切换（显式调用 = 钉住，旗标懒同步不再动它；对拍参照 / 单 bundle 覆盖用）。
# 启用时从旧 runtime 搬源电平与寄存器现值（接管不倒带）；
# 关闭时把 TC 状态搬回旧 runtime（寄存器不倒带）。
func enable_tc(on: bool) -> void:
	_tc_pinned = true
	_set_tc(on)


func _set_tc(on: bool) -> void:
	if on == use_tc and (tc != null) == on:
		return
	use_tc = on
	if not on:
		if tc != null and runtime != null and netlist != null:
			# 切回旧内核也把状态搬回去（不倒带）：Q + clk 对齐 + 拍前基线。
			# 不搬的话旧 runtime 的寄存器停在启用 TC 之前（双写只同步源电平），
			# 回退瞬间计数器会倒回几拍。
			var q := PackedInt32Array()
			var lc := PackedInt32Array()
			for f in tc.dffs:
				q.append(f.q)
				lc.append(tc.nets[f.clk_net].value)
			runtime.init_reg_state(q, lc)
			var base := PackedInt32Array()
			for ni in netlist.net_count():
				base.append(tc.nets[ni].value)
			runtime.init_prev(base)
		tc = null
		return
	if netlist == null or runtime == null:
		return
	tc = TCSim.new()
	# quiet 建拓扑：不排上电种子事件（clk 初值=1 会在 t=0 造出假上升沿，
	# 把刚搬来的寄存器冲掉）。状态全部直写搬运：
	tc.setup(netlist, [], [], true)
	# 1) 全 net 基线 = 旧内核当前收敛值（纯直写，不触发沿）
	var old_vals: PackedInt32Array = runtime.slot_vals
	for ni in netlist.net_count():
		tc.set_net_baseline(ni, int(old_vals[ni]) if ni < old_vals.size() else 0, false)
	# 2) 源电平 / 寄存器 Q 数据直写（不提交，避免提交顺序在线与 net 上造毛刺）
	var st: PackedInt32Array = runtime.reg_state
	for i in mini(st.size() / 2, tc.dffs.size()):
		tc.dffs[i].q = 1 if st[i * 2] != 0 else 0
	for i in mini(runtime.src_levels.size(), tc.src_levels.size()):
		tc.src_levels[i] = runtime.src_levels[i]
	# 3) 一次性提交：源/DFF net 直写真值（无假沿）+ 门按延迟提交
	tc.commit_all_initial()
	_tc_tick = runtime.tick_count
	_tc_prev_nets = PackedInt32Array()
	_tc_prev_leds = PackedInt32Array()
	_tc_prev_q = PackedInt32Array()
	_src_dirty = true


# 寄存器状态搬运的 TC 侧（apply_reg_state 调用）：Q 直写 + clk 基线对齐
func _tc_apply_reg_state(st: PackedInt32Array) -> void:
	if tc == null:
		return
	for i in mini(st.size() / 2, tc.dffs.size()):
		tc.set_reg_q(i, st[i * 2])
		var lc: int = st[i * 2 + 1]
		if lc >= 0:
			tc.set_net_baseline(tc.dffs[i].clk_net, lc)


# tick() 差分打包（TC 侧）。基线口径与旧 _make_result 完全一致：
# _tc_prev_* 只在这里滚动；tick_fast 不碰它 → 首次 tick() 基线为空，
# 全量报 changed（旧内核 fill(-1) 哨兵的等价行为，灰度对拍零差异）。


# TC 侧的 tick()：settle 收敛后打包 SWSimResult（与旧 runtime.tick 同形）。
# slot_vals 的 net slot 段 = TC net 值；comp slot 段按 prog.dev_slots 回填门 / 寄存器
# 提交值（>4 驱动折出的 synthetic AND 中间槽不回填，灰度期罕见接法，读 net slot 不受影响）。
func _tc_tick_result() -> SWSimResult:
	_src_dirty = false
	tc.settle()
	_tc_tick += 1
	var res := SWSimResult.new()
	res.tick = _tc_tick
	var net_n: int = netlist.net_count()
	var vals := PackedInt32Array()
	vals.resize(prog.slot_count)
	for ni in net_n:
		vals[ni] = tc.nets[ni].value
	for g in tc.gates:
		var gs: int = prog.dev_slots[g.dev]
		if gs >= net_n and gs < vals.size():
			vals[gs] = maxi(0, g._last_out)
	for f in tc.dffs:
		var fs: int = prog.dev_slots[f.dev]
		if fs >= net_n and fs < vals.size():
			vals[fs] = f.q
	res.slot_vals = vals
	res.net_levels = vals.slice(0, net_n)
	var leds := PackedInt32Array()
	for li in tc.led_inputs.size():
		leds.append(tc.led_level(li))
	res.led_levels = leds
	var rq := PackedInt32Array()
	for f in tc.dffs:
		rq.append(f.q)
	res.reg_q = rq
	res.reg_state = tc.reg_state_compat()
	for ni in net_n:
		if ni >= _tc_prev_nets.size() or _tc_prev_nets[ni] != res.net_levels[ni]:
			res.changed_nets.append(ni)
	for li in leds.size():
		if li >= _tc_prev_leds.size() or _tc_prev_leds[li] != leds[li]:
			res.changed_led_groups.append(li)
	for i in rq.size():
		if i >= _tc_prev_q.size() or _tc_prev_q[i] != rq[i]:
			res.changed_regs.append(i)
	res.any_change = not (res.changed_nets.is_empty() and res.changed_led_groups.is_empty() and res.changed_regs.is_empty())
	_tc_prev_nets = res.net_levels.duplicate()
	_tc_prev_leds = leds.duplicate()
	_tc_prev_q = rq.duplicate()
	return res


# ===== 内部 =====
# dev → 源序号（src_levels 的下标）；不是「驱动了 net 的源」返回 -1
func _source_index_of(dev: int) -> int:
	if prog == null or dev < 0 or dev >= prog.dev_slots.size():
		return -1
	var slot: int = prog.dev_slots[dev]
	if slot < 0:
		return -1
	return prog.input_slots.find(slot)


# dev 所连 net → net slot 列表（不在本电路里的 net 直接跳过）
func _net_slots_of(dev: int) -> PackedInt32Array:
	var out := PackedInt32Array()
	if prog == null or netlist == null:
		return out
	for nid in netlist.nets_of(dev):
		var s: int = int(prog.net_id_to_slot.get(nid, -1))
		if s >= 0:
			out.append(s)
	return out
