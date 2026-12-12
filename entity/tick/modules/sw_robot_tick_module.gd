# ==============================================================================
# 文件：entity/tick/modules/sw_robot_tick_module.gd
# 用途：机器人统一节拍器的**核心实现**（纯逻辑，不依赖场景树）。
#
# 依赖：
#   - core/lifecycle/sw_module.gd          模块生命周期基类
#   - core/lifecycle/sw_module_ids.gd      模块 ID 常量
#   - core/command/sw_command_ids.gd    命令 ID 常量（ROBOT_*）
#   - core/command/sw_command_base.gd   函数式命令
#   - core/event_bus/sw_event_names.gd      事件名（ENTITY_BEAT_PHASE / ENTITY_TICK_STATE_CHANGED）
#   - core/event_bus/sw_payload.gd          事件载荷取值助手
#   - 不依赖场景节点、不依赖 SWEntityLayerSystem 的具体类型（entity_system 是鸭子类型）
#
# 为什么把实现从 Node 里拆出来：
#   原来的 SWRobotTick 是"Node + 全部逻辑"混在一起，节点一旦 _exit_tree 就无法再
#   被纯逻辑测试使用，也无法被"命令系统"单独驱动。拆成两层后：
#     - 本文件 = 时钟算法（可 new 出来直接测，无树依赖）；
#     - entity/tick/sw_robot_tick.gd = Node 外观，负责 per-frame 驱动 + 信号转发，
#       并把所有公开方法原样转发给本模块，保持既有 API 与测试完全不变。
#
# entity_system 为什么是鸭子类型而不是接口：
#   测试（test/circuit/test_robot_runtime.gd:462-630）会注入自己写的假对象，只实现它
#   需要的几个方法。若这里强制 SWIEntityTarget 接口，那批测试会全部编译失败。
#   因此沿用原实现的做法：一切按 has_method()/`"字段" in obj` 探测。
# ==============================================================================
class_name SWRobotTickModule
extends SWModule

# ---------------------------------------------------------------- 常量（对外契约）
## 默认拍周期（秒）。0.02 = 一拍 20ms（半个拍 10ms）。
const DEFAULT_PERIOD_SEC: float = 0.02
## 一帧最多推进多少拍（保护）：卡顿或超高 clk 时不让一帧跑成秒级把编辑器拖死。
## 3000Hz@60fps 只需 50 拍，这里留 5 倍余量；超出部分的时间直接丢掉（宁可降速也不雪崩）。
const MAX_BEATS_PER_FRAME: int = 25600
## 周期快进入环后的单帧拍数上限：入环后「前进 K 拍」= 查表回填 O(状态字数)，与 K 无关。
const MAX_BEATS_PER_FRAME_FF: int = 20000000
## 一帧内跑满这么多拍就进「批量推进」：动作照常逐拍改数据，视觉只在帧末统一刷一次。
const BATCH_MIN_BEATS: int = 2
## 空闲模式下「逐沿发相位」的半拍数上限。超过就只发帧末最终电平：
## 100kHz 下每物理步 3300+ 半拍，逐沿发 = 每秒几十万次信号 + 载荷字典，
## 时序图/分屏根本画不出来，却会把主线程淹掉 —— 这正是要避开的「主线程被节拍拖住」。
const IDLE_PHASE_EXACT_HALVES: int = 16
## 掉帧定位日志开关（排查完改成 false 完全静默）。
const PERF_LOG: bool = true
## 实际刷新率的统计窗口（秒）。
const HZ_WINDOW_SEC: float = 0.25

# ---------------------------------------------------------------- 可配置状态
## 一拍多少秒。
var period_sec: float = DEFAULT_PERIOD_SEC
## 观测模式时钟上限（Hz）。0 = 关闭；>0 时实际 clk 不高于该频率。
## 只抬高「实际推进的半拍」，不改 period_sec —— 性能面板里的用户设定不能被面板开关覆盖。
var observe_hz: float = 0.0
## 单次物理步的时间预算（微秒），超过就自动降频。
var frame_budget_usec: int = 16667
## 降频上限：实际频率最低降到设定的 1/slow_max_scale。
var slow_max_scale: float = 100000.0
## 探针需要把统计窗口拉长（不能是 const，否则 set() 改不动）。
var perf_log_frames: int = 60

# ---------------------------------------------------------------- 运行状态（公开只读）
## 节拍总开关（是否在自动走拍）。对外暴露为只读属性 `enabled`（覆写 SWModule 的同名属性），
## 写入统一走 pause() / resume()——因为"停表"还要顺手清累计时间与频率窗口。
var _running: bool = true
## 累计拍数。
var beat_count: int = 0
## 本节点驱动出的移动次数（排障用）。
var moved_total: int = 0
## 当前降频系数：1.0 = 按设定跑，>1 = 被物理帧预算限速。
var slow_scale: float = 1.0
## 实际跑出来的刷新率（Hz）：窗口内真跑掉的拍数 / 真实时间。
var actual_hz: float = 0.0
## P6 实算 Hz：真正逐相位算出来的拍 / 墙钟，快进跳过的拍不计。
var real_hz: float = 0.0

# ---------------------------------------------------------------- 内部状态
## 实体层系统（鸭子类型）。由 Node 外观或场景根注入。
var entity_system = null:
	set(value):
		if entity_system == value:
			return
		entity_system = value
		# 换绑/解绑后必须**立即**把自动推进闸门摆到正确位置，见 _sync_auto_gate()。
		# 为什么不能等到下一帧：解绑的那一帧里 _running 还停在 true，
		# 若有人在这一帧先 enabled=false 再 enabled=true，就会走成"恢复自动推进"
		# ——那是历史实现里不存在的路径（历史 enabled 是裸字段，没有联动）。
		_sync_auto_gate()
## 半个拍的累计时间余量。
var _acc: float = 0.0
## 下一个事件是不是上升沿相位：一拍两个事件（高/低）交替发。
var _next_is_high: bool = true
# 掉帧定位累计值（perf_log_frames 帧一清）
var _perf_frames: int = 0
var _perf_tick_us: int = 0
var _perf_tick_peak_us: int = 0
## 每个半拍的实测成本（微秒），滑动平均。用于前馈钳制；0 = 还没测过。
var _us_per_half: float = 0.0
var _hz_beats: float = 0.0
var _hz_sec: float = 0.0
var _real_beats: float = 0.0
# 上一次广播出去的电平，用于"只在变化时发事件"，避免高频下事件洪水
var _last_phase_high: bool = false


# ==============================================================================
# region 模块生命周期
# ==============================================================================
func module_id() -> StringName:
	return SWModuleIds.ROBOT_TICK


func module_name() -> String:
	return "机器人节拍器"


func _on_start() -> bool:
	# 注册命令：外部（HUD / 快捷键 / 分屏壳 / 测试）从此通过命令控制时钟，
	# 而不是直接调本模块的 pause()/resume()。
	register_command(SWCommandIds.ROBOT_PAUSE, Callable(self, "_cmd_pause"))
	register_command(SWCommandIds.ROBOT_RESUME, Callable(self, "_cmd_resume"))
	register_command(SWCommandIds.ROBOT_RESET_CLOCK, Callable(self, "_cmd_reset_clock"))
	register_command(SWCommandIds.ROBOT_SET_PERIOD, Callable(self, "_cmd_set_period"))
	register_command(SWCommandIds.ROBOT_STEP_ONCE, Callable(self, "_cmd_step_once"))
	register_command(SWCommandIds.ROBOT_RESET_SPEED, Callable(self, "_cmd_reset_speed"))
	# 模块启动本身就意味着"允许走拍"：pause() 只把开关关掉而不碰 _running，
	# 所以这里必须显式把闸门摆到"开"，否则第一次 start 后永远不发拍。
	# 注意顺序：先设 _running 再设 enabled —— 若先设 _running=false，
	# 基类在 _on_start 期间本就有 "未 RUNNING 不联动" 的保护，但显式顺序更好读。
	_running = true
	enabled = true
	_emit_tick_state()
	return true


func _on_stop() -> void:
	# 停模块 = 停止发拍。不清 beat_count（那是业务数据，停模块不该改变世界状态）。
	_running = false
	_acc = 0.0
	_next_is_high = true
	actual_hz = 0.0
	real_hz = 0.0
	_hz_beats = 0.0
	_real_beats = 0.0
	_hz_sec = 0.0


func _on_enable_changed(value: bool) -> void:
	# 模块级开关的语义（与历史 enabled 字段完全一致）：
	#   关 → 立即暂停；
	#   开 → 若有实体系统则恢复自动走拍；没有系统时保持暂停（见 _sync_auto_gate）。
	#
	# 为什么"开"也要主动恢复：历史上 `enabled` 是唯一的闸门字段，外部代码/测试
	# 的写法是 `tick.enabled = false` … `tick.enabled = true`，他们期望"关掉再打开就继续走"。
	# 早期实现只在关的一侧联动，导致"关→开"之后永久停摆，属于语义倒退。
	# 递归安全：pause() 内的 `enabled = false` 与 resume() 内的 `enabled = true`
	# 走基类幂等短路（值相同直接 return），不会再次进到本函数。
	if value and not _running:
		_sync_auto_gate()
	elif not value and _running:
		pause()


## 依据"当前能否真的走拍"摆放自动推进闸门。
##
## 状态机（两个字段的组合才决定"会不会自己走拍"）：
##   _running = 模块是否被允许推进；enabled = 对外总开关（暂停时为 false）
##
## 没有实体系统时绝不能 resume()：resume() 会顺手把 slow_scale 归 1 并把 enabled
## 置回 true，历史上"没绑系统"只是一个静默的空转，不该有任何副作用。
func _sync_auto_gate() -> void:
	if _running:
		return
	if entity_system != null:
		resume()
# endregion


# ==============================================================================
# region 命令处理器（签名固定为 func(ctx, command) -> bool）
# ==============================================================================
func _cmd_pause(_ctx: Dictionary, _command: SWCommand) -> bool:
	pause()
	return true


func _cmd_resume(_ctx: Dictionary, _command: SWCommand) -> bool:
	resume()
	return true


func _cmd_reset_clock(_ctx: Dictionary, _command: SWCommand) -> bool:
	reset_clock()
	return true


func _cmd_set_period(ctx: Dictionary, _command: SWCommand) -> bool:
	# args 契约见 SWCommandIds.ROBOT_SET_PERIOD：{ period_sec: float }
	var sec := SWPayload.get_float(ctx.get("args", {}), &"period_sec", period_sec)
	set_period(sec)
	return true


func _cmd_step_once(_ctx: Dictionary, _command: SWCommand) -> bool:
	# 返回 -1 表示没绑实体系统——那属于"命令无法完成"，按失败上报，
	# 让分发器发 COMMAND_FAILED，UI 可以据此提示"机器人场景未就绪"。
	return step_once() >= 0


func _cmd_reset_speed(_ctx: Dictionary, _command: SWCommand) -> bool:
	slow_scale = 1.0
	_us_per_half = 0.0
	return true
# endregion


# ==============================================================================
# region 核心：物理帧推进（从 Node 的 _physics_process 原样迁入）
# ==============================================================================
## 按真实时间增量推进节拍。由 Node 外观在每个 _physics_process 里调用。
## @param delta 距上一个物理帧的秒数
##
## 为什么放在物理帧而不是渲染帧：SWLogicScene 也用固定 tick 驱动电路，
## 换成渲染帧会让节拍随帧率抖动。
func advance(delta: float) -> void:
	# 真实帧：耗时由本函数自己测量，用于自适应降频与前馈钳制
	_advance_impl(delta, -1)


## 手动推进：按墙钟测量本帧耗时（与实时帧同一口径）。
##
## 关于"手动不测耗时"的错误做法（已回退，勿再引入）：曾经让手动推进把耗时按 0 上报，
## 理由是"喂进来的 delta 任意、墙钟极小，降频会误判"。但实测这条路走不通：
##   1) 一旦按 0 上报，`_adapt_speed` 的 `dt_us <= 0` 早退让降频彻底失效，
##      而 `test_tick_actual_hz_drops_when_limited` 恰恰要求超预算就降频；
##   2) 更隐蔽的是 `_us_per_half` 永远停在 0，前馈钳制那一支（`_us_per_half > 0`）
##      永远不生效，等于把节拍器最重要的一道限流闸门悄悄废掉。
## 真正需要防的是「delta 远大于耗时」造成的误判，那一支已经由「硬上限
## MAX_BEATS_PER_FRAME 截断 + 前馈钳制」兜住，不需要伪造耗时。
func advance_manual(delta: float) -> void:
	_advance_impl(delta, -1)


## 节拍推进主体。`cost_usec_override < 0` = 用墙钟实测；否则用给定值。
func _advance_impl(delta: float, cost_usec_override: int) -> void:
	if not _running or not enabled or entity_system == null:
		return
	if delta <= 0.0:
		return
	# 节拍秒数配成 0 或负数时不发拍，避免死循环
	if period_sec <= 0.0:
		return
	var t0: int = Time.get_ticks_usec()
	_acc += delta
	# 有效半拍 = 基础半拍 × 降频系数。基础半拍在观测模式下不低于 1/(2·observe_hz)：
	# 时序图要求「一拍看得见、两相各一条样本」，高频下每帧几百拍既画不出也没有观测意义。
	var half: float = _base_period() * 0.5 * slow_scale
	# 这一帧该走多少个半拍。超过上限就截断并把时间丢掉：攒着补只会让卡顿后连跳
	var n_half: int = int(_acc / half)
	# 浮点尾差：「正好整拍」的时间常被除成 79.999…（如 0.4 / 0.005），截断就白丢半拍。
	# 每帧丢半拍会让高/低相位的配对一路歪下去，高频下表现为动作时有时无
	if float(n_half + 1) * half <= _acc + half * 1e-6:
		n_half += 1
	var cap: int = MAX_BEATS_PER_FRAME
	if entity_system.has_method("ff_big_jump_ready") and entity_system.ff_big_jump_ready():
		cap = MAX_BEATS_PER_FRAME_FF
	if n_half > cap * 2:
		n_half = cap * 2
		_acc = 0.0
	else:
		_acc -= float(n_half) * half
	# 前馈钳制：按上一帧实测的单拍成本，把本帧拍数直接压进预算。
	# 为什么不能只靠反馈（跑爆了再降）：100kHz 稳态下每帧 3334 半拍 = 140ms，
	# 降频确实能在下一帧把 slow_scale 拉大，但那一次尖峰已经砸到画面上了。
	# 只有测过成本才钳（_us_per_half > 0）：第一帧无从估算，交给 MAX_BEATS_PER_FRAME 兜底；
	# 而从低频切到 100kHz 时成本已经有值，不会尖峰
	if frame_budget_usec > 0 and _us_per_half > 0.0:
		var allow: int = maxi(1, int(float(frame_budget_usec) / _us_per_half))
		if n_half > allow:
			n_half = allow
			_acc = 0.0
			# 实际比设定慢了多少倍：同步给 slow_scale，否则动画时长（beat_period_sec）
			# 和面板读数都会停在「没降频」上
			var want: float = delta / (_base_period() * 0.5)
			slow_scale = maxf(slow_scale, clampf(want / float(n_half), 1.0, slow_max_scale))
	# 拍间隔每帧都写（低频 n_half=0 也要写，否则动画时长停在旧频率上）
	_write_beat_period()
	# 主线程空闲模式：IO 链已全部交给 P7 runner 子线程（或正在后台生成），
	# 且没有机器人组要主线程推 —— 主线程不再逐半拍调 step_beat_high/low，
	# 只把相位事件发出去（分屏/时序靠它）、拍数照记；
	# 快照落地与刷物品交给渲染帧（sw_robot_tick._process → render_frame_poll）。
	# 这正是「节拍调度归子线程、主线程只取数据刷新」：runner 按自己的钟跑，
	# 主线程哪怕一帧只来得及出一次画面，拍也不会丢、不会被物理步卡成 1 拍/步。
	var idle: bool = entity_system.has_method("main_beat_idle") \
			and bool(entity_system.main_beat_idle())
	# 一帧多拍：动作逐拍执行到数据层（位置/朝向/占格表/箱子），但视觉只在帧末刷一次。
	# 不这么做的话一帧里的 8 拍会起 8 次滑行动画 + 8 次重绘，中间那些格被最后一格覆盖掉，
	# 看上去就像「跳过中间指令」——实际是视觉丢了，不是电路算错。
	var batch: bool = not idle and n_half >= BATCH_MIN_BEATS * 2 \
			and entity_system.has_method("begin_tick_batch")
	if batch:
		entity_system.begin_tick_batch()
	# ---- 三条快进路径（默认外部可用灰度开关关闭）----
	# 先判定并执行快进、再结算频率口径：虚拟/实算都用「本帧已确定」的拍数，
	# 避免实算扣减落在窗口结算之后造成一帧 lag（实算虚高）。
	var ff_done: bool = false
	var ff_beats: int = 0
	# 本帧快进里「虚拟跳」的拍数（其余为实跑）。实算口径只扣它。
	var ff_virtual: int = 0
	# 观测模式下禁止任何快进：快进会把多拍合成一次推进，时序图就会缺样本，
	# 「每拍两相各一条」这条观测口径必须优先于性能
	var can_ff: bool = observe_hz <= 0.0
	# P1 自治段快进：纯 IO 自治场景整组跳 K 拍，跳过逐半拍 GDScript 循环。
	if can_ff and not idle and n_half >= 2 and entity_system.has_method("try_fast_forward_io"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_fast_forward_io(ff_beats)
		if ff_done:
			ff_virtual = ff_beats
	# P2 扩展·仿射矩阵幂（长移位/纹波链）：周期指数爆炸、周期检测不可行时直跳任意 K。
	# 放在周期快进之前：100LED 这类链周期检测必然超 cap 白跑，仿射提取一次后即整段虚拟跳。
	if can_ff and not idle and not ff_done and n_half >= 2 and entity_system.has_method("try_affine_fast_forward"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_affine_fast_forward(ff_beats)
		if ff_done:
			ff_virtual = int(entity_system.get("affine_ff_last_virtual"))
	# P2 扩展：自治快进不适用（有方向链耦合）时，试耦合链周期快进。
	if can_ff and not idle and not ff_done and n_half >= 2 and entity_system.has_method("try_chain_fast_forward"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_chain_fast_forward(ff_beats)
		if ff_done:
			# 检测期逐拍实跑（last_advance_jumped=0）不扣实算；入环后查表跳才扣。
			ff_virtual = int(entity_system.get("chain_ff_last_virtual"))
	# 实际刷新率：用真跑掉的拍数算，不能用「设定值 / slow_scale」——
	# 后者在 n_half 被 MAX_BEATS_PER_FRAME 截断时是个假数字。
	# P6 双口径：虚拟=调度拍数（含快进跳拍）；实算=虚拟−快进虚拟跳拍。墙钟每帧都累。
	_hz_beats += float(n_half) * 0.5
	_real_beats += float(n_half) * 0.5 - float(ff_virtual)
	_hz_sec += delta
	if _hz_sec >= HZ_WINDOW_SEC:
		actual_hz = _hz_beats / _hz_sec
		real_hz = _real_beats / _hz_sec
		_hz_beats = 0.0
		_real_beats = 0.0
		_hz_sec = 0.0
	if n_half <= 0:
		_adapt_speed(_frame_cost(t0, cost_usec_override), 0)
		return
	if ff_done:
		beat_count += ff_beats
		_next_is_high = true
		if n_half % 2 == 1:
			# 奇数个半拍：快进停在低相位，补一个上升沿半拍（与逐拍交替口径一致）
			tick_high()
		else:
			_emit_phase(false)
		if batch:
			entity_system.end_tick_batch()
		var ff_dt: int = _frame_cost(t0, cost_usec_override)
		if PERF_LOG:
			_log_perf(ff_dt)
		_adapt_speed(ff_dt, n_half)
		return
	if idle and n_half > IDLE_PHASE_EXACT_HALVES:
		# 高拍率空闲：主线程只记账 + 补发帧末最终电平，不进逐半拍循环。
		# 拍数口径与逐拍循环一致（上升沿计拍）：起始为高时 ceil(n/2)，否则 floor(n/2)。
		beat_count += int(float(n_half + (1 if _next_is_high else 0)) * 0.5)
		if n_half % 2 == 1:
			_next_is_high = not _next_is_high
		# 最后一次广播的电平 = 末态的另一侧（上升沿刚发完就轮到下降）
		_emit_phase(not _next_is_high)
	else:
		for _i in n_half:
			if _next_is_high:
				_next_is_high = false
				if idle:
					# 空闲模式：不碰实体层，拍数照记
					beat_count += 1
					_emit_phase(true)
				else:
					tick_high()
			else:
				_next_is_high = true
				if idle:
					_emit_phase(false)
				else:
					tick_low()
	if batch:
		entity_system.end_tick_batch()
	var dt: int = _frame_cost(t0, cost_usec_override)
	if PERF_LOG:
		_log_perf(dt)
	_adapt_speed(dt, n_half)
# endregion


## 本帧 CPU 耗时（微秒）。`override_usec >= 0` 时直接用给定值（手动推进/测试）。
func _frame_cost(t0: int, override_usec: int) -> int:
	if override_usec >= 0:
		return override_usec
	return Time.get_ticks_usec() - t0


# ==============================================================================
# region 单拍 / 单相位推进
# ==============================================================================
## 走一拍：返回本拍实际移动的机器人数。
## 一拍两个相位都当场发完（一次跳两格）——只给步进按钮与测试用；
## 实时节拍走 tick_high + tick_low，红线才会逐格推进。
func tick_once() -> int:
	if entity_system == null:
		return 0
	beat_count += 1
	# 一次走完整拍：高相位、低相位依次发出去，右侧的 clk 也会按同样两相位翻
	_emit_phase(true)
	var moved: int = entity_system.step_beat()
	_emit_phase(false)
	moved_total += moved
	# 一拍已经完整跑完（含低相位），下一个事件应该是下一拍的上升沿
	_next_is_high = true
	_acc = 0.0
	return moved


## 上升沿相位（拍首）：电路锁存、读输出、落高相位样本。
func tick_high() -> bool:
	if entity_system == null:
		return false
	beat_count += 1
	_emit_phase(true)
	entity_system.step_beat_high()
	return true


## 下降沿相位（半拍后）：执行本拍动作、落低相位样本。返回本拍实际移动数。
func tick_low() -> int:
	if entity_system == null:
		return 0
	_emit_phase(false)
	var moved: int = entity_system.step_beat_low()
	moved_total += moved
	return moved


## 当前半拍跑了多少（0..1）：时序图用它把最新一格从游标往左「长」出来。
## 停着的时候返回 1：最后一格是完整的，波形不该缩成一条线。
func get_phase_frac() -> float:
	if not _running or period_sec <= 0.0:
		return 1.0
	return clampf(_acc / (_base_period() * 0.5 * slow_scale), 0.0, 1.0)
# endregion


# ==============================================================================
# region 启停 / 参数
# ==============================================================================
## 暂停：物理帧不再发拍（时序图的「步进」仍能单拍前进）。
func pause() -> void:
	_running = false
	# 暂停同时关掉总开关：历史实现里 enabled 就是"是否在走拍"，
	# 大量既有代码（测试、面板、分屏壳）读的是它。
	# 注意：_on_enable_changed(false) 会再调一次 pause()，那里有幂等短路，
	# 不会造成递归。
	enabled = false
	# 攒到一半的时间也清掉：恢复后不该立刻补一拍
	_acc = 0.0
	_next_is_high = true
	# 停了就没频率可言，面板上该显示 0 而不是停面前的旧值
	actual_hz = 0.0
	_hz_beats = 0.0
	_hz_sec = 0.0
	real_hz = 0.0
	_real_beats = 0.0
	# 停拍时补一次低相位：分屏右侧的 clk 不能停在半空
	_emit_phase(false)
	_emit_tick_state()


## 恢复自动节拍。
func resume() -> void:
	# 恢复同时打开总开关（见 pause() 里的说明）
	enabled = true
	_running = true
	# 重新从满速开始适应：停面前的降频系数已经不代表当前场景了
	slow_scale = 1.0
	reset_clock()
	_emit_tick_state()


func is_running() -> bool:
	return _running


## 单拍前进（时序图「步进」按钮）：先暂停再走一拍，返回本拍实际移动的机器人数；
## 返回 -1 表示没绑实体系统。先暂停是为了让它表现成「走一步然后停住」。
func step_once() -> int:
	if entity_system == null:
		return -1
	pause()
	return tick_once()


## 重开/换绑时把累计时间清掉（避免立刻补一拍）。
func reset_clock() -> void:
	_acc = 0.0
	_next_is_high = true


## 绑定实体层系统（由 Node 外观调用；单独实例化时也可以手动接）。
func bind_entity_system(sys) -> void:
	# 注意赋值顺序：setter 会在赋值那一刻跑 _sync_auto_gate()，
	# 此时必须保证 _running 已经反映了"系统已就绪"的新事实。
	if sys != null:
		_running = true
	entity_system = sys
	reset_clock()


## 临时改节拍（测试加速用）。
## 改频率就重新适应：不重置 slow_scale 的话，从 7.6kHz 降到 1Hz 后上一档的降频系数
## 还挂着，实际会先跑成 1/8 频率再 3%/帧 慢慢收回来（玩家会看到"调低了反而更慢"）。
func set_period(sec: float) -> void:
	period_sec = maxf(0.0, sec)
	_acc = 0.0
	slow_scale = 1.0


## 观测模式：把实际 clk 限制在 hz 以下（0 = 关闭）。由时序面板打开/关闭时调用。
## 只改「实际推进速度」，period_sec 保持玩家在性能面板里的设定，关面板后原速立即回来。
func set_observe_hz(hz: float) -> void:
	var v: float = clampf(hz, 0.0, 60.0)
	if is_equal_approx(v, observe_hz):
		return
	observe_hz = v
	# 换速度就重新适应：不清累计时间会先补一串半拍，也不该带着高频档的降频系数进来
	_acc = 0.0
	slow_scale = 1.0
	_write_beat_period()


func get_observe_hz() -> float:
	return observe_hz


## 实际使用的基础周期（秒）：观测模式开启时不低于 1/observe_hz。
func _base_period() -> float:
	if observe_hz > 0.0:
		return maxf(period_sec, 1.0 / observe_hz)
	return period_sec


## 当前实际 clk 频率（Hz，含观测上限，不含 slow_scale）：面板/测试读数用。
func get_effective_clk_hz() -> float:
	var p: float = _base_period()
	return 1.0 / p if p > 0.0 else 0.0


func get_beat_count() -> int:
	return beat_count


## 当前实际刷新率（Hz）：性能面板显示用。
func get_actual_hz() -> float:
	return actual_hz


## P6 虚拟频率（Hz）：逻辑上推进的拍率，含快进跳过的拍。与 get_actual_hz 同值。
func get_virtual_hz() -> float:
	return actual_hz


## P6 实算频率（Hz）：CPU 真正逐相位算出来的拍率，快进跳过的拍不计。
func get_real_hz() -> float:
	return real_hz


## 当前降频倍数（1.0 = 没限速）：面板用它判断要不要标注「限速」。
func get_slow_scale() -> float:
	return slow_scale


## 数据链实际拍率（Hz）：P7 之后 LED/MCU 归后台 runner 自己跑，不是节拍器的调度拍率。
## 实体系统没有该能力（纯逻辑测试的假对象）或 runner 未接管时返回 0，面板回退本节拍口径。
func get_data_link_hz() -> float:
	if entity_system != null and entity_system.has_method("io_runner_hz"):
		return float(entity_system.call("io_runner_hz"))
	return 0.0


## 有效拍间隔（秒）= 实际基础节拍 × 降频系数。动画时长要跟着它走。
func get_effective_period() -> float:
	return _base_period() * slow_scale
# endregion


# ==============================================================================
# region 内部：速度自适应 / 事件 / 性能日志
# ==============================================================================
## 物理帧预算自适应：本帧耗时超过 frame_budget_usec 就把有效周期拉长（降频）。
## 升降不对称是为了不震荡：超了立即拉大，余量明显（<60% 预算）才 3%/帧 往回收。
##
## 注意 n_half 的两种口径：
##   - 实时帧（advance）：传本帧实际跑掉的半拍数，用来算"每半拍成本"；
##   - 手动推进 / 直接调本函数做探针：n_half = 0，表示"没有拍数可比，别更新单拍成本估计"。
## 早期实现给 n_half 一个默认值 0 且公式里有 `dt_us / n_half`，一旦传 0 会得到 inf，
## slow_scale 直接跳到上限（表现为"一降就停摆"）。这里显式挡住 n_half <= 0 的情况。
func _adapt_speed(dt_us: int, n_half: int = 0) -> void:
	# dt_us <= 0 表示"这一帧的耗时不可知"（手动推进就是这么做的），此时不做降频判定。
	if dt_us <= 0 or frame_budget_usec <= 0:
		return
	# 每半拍实测成本（滑动平均，单次测量抖动太大）：前馈钳制靠它算下一帧能跑多少拍
	if n_half > 0:
		var per: float = float(dt_us) / float(n_half)
		_us_per_half = per if _us_per_half <= 0.0 else _us_per_half * 0.7 + per * 0.3
	if dt_us > frame_budget_usec:
		# 多乘 1.08 留点余量，否则会卡在「刚好超一点点」的边界上每帧来回抖
		var over: float = float(dt_us) / float(frame_budget_usec)
		slow_scale = minf(slow_max_scale, slow_scale * maxf(over, 1.02) * 1.08)
	elif slow_scale > 1.0 and dt_us * 5 < frame_budget_usec * 3:
		slow_scale = maxf(1.0, slow_scale * 0.97)


## 把拍间隔告诉实体系统：滑行/转向动画会被压到「一拍之内」。
## 不这么做的话拍间隔比动画时长短时每拍都会重起动画，视觉永远追不上数据。
func _write_beat_period() -> void:
	if entity_system == null:
		return
	var base: float = _base_period()
	if "beat_period_sec" in entity_system:
		# 写「有效拍间隔」而不是设定值：降频/观测后实际拍距变长，动画时长要跟着变
		entity_system.beat_period_sec = base * slow_scale
	# 数据链后台 runner 的半拍：用**实际基础拍长**（不吃 slow_scale）。
	# 数据链已经不归主线程管了，主线程卡顿降频是机器人动作电路的事，
	# 不该把 LED/MCU 的时钟一起拖慢 —— 这正是「子线程一直跑」的意义。
	if "io_runner_half_us" in entity_system:
		entity_system.io_runner_half_us = maxi(1, int(base * 500000.0))


## 广播相位：既走事件总线（跨模块解耦），也让 Node 外观转发 Godot 信号（兼容旧连接）。
## 为什么还要保留信号：scene/split/sw_split_scene.gd 通过 has_signal("phase_changed")
## + connect 直接连 Node 信号；改成纯事件会让那处代码拿不到节拍。
##
## 性能约定（关键）：跨模块广播只在**电平真的变化**时发生（上升沿/下降沿各一次）。
## 理由：一拍至少两次相位、高频下一帧几百拍，逐相位 emit 会瞬间灌爆事件总线，
## 也会让性能统计里的事件分发占比把节拍开销本身淹没。分屏右侧只需要"clk 现在是什么电平"，
## 重复电平对订阅者没有任何新信息。
## Node 外观的信号转发不受此限：它必须"每相位一次"，时序图靠它逐格推进。
func _emit_phase(high: bool) -> void:
	var changed: bool = _last_phase_high != high
	_last_phase_high = high
	if changed:
		emit_event(SWEventNames.ENTITY_BEAT_PHASE, {
			"high": high,
			"beat": beat_count,
			"slow_scale": slow_scale,
			"period_sec": get_effective_period(),
		})
	# 通知外观转发同名 Godot 信号（外观若不存在则什么也不发生）
	if _phase_listener.is_valid():
		_phase_listener.call(high)


## Node 外观注册的相位回调（用于把事件转成 Godot 信号）。
var _phase_listener: Callable = Callable()

## 由 Node 外观在 _ready 里登记：模块每次广播相位就回调它。
func set_phase_listener(listener: Callable) -> void:
	_phase_listener = listener


## 广播"时钟状态变更"事件（暂停/恢复/改周期时）。
func _emit_tick_state() -> void:
	emit_event(SWEventNames.ENTITY_TICK_STATE_CHANGED, {
		"running": _running,
		"period_sec": period_sec,
		"effective_period_sec": get_effective_period(),
		"slow_scale": slow_scale,
		"beat": beat_count,
	})


## 每 perf_log_frames 个物理帧推一行分段耗时，然后清零。
## 口径：tick = 本模块这一段（含全部半拍）；high/low 是实体系统那两相位（含在 tick 内）；
## flush = 批末落位 + flush_render，它发生在 end_tick_batch，算在 tick 内。
func _log_perf(tick_us: int) -> void:
	_perf_frames += 1
	_perf_tick_us += tick_us
	_perf_tick_peak_us = maxi(_perf_tick_peak_us, tick_us)
	if _perf_frames < perf_log_frames:
		return
	var sys = entity_system
	var hi: int = 0
	var lo: int = 0
	var fl: int = 0
	var beats: int = 0
	var ents: int = 0
	var dirty: int = 0
	if sys != null and "perf_high_us" in sys:
		hi = int(sys.perf_high_us)
		lo = int(sys.perf_low_us)
		fl = int(sys.perf_flush_us)
		beats = int(sys.perf_beats)
		dirty = int(sys.perf_dirty_chunks)
	if sys != null and sys.has_method("get_entity_count"):
		ents = int(sys.get_entity_count())
	var n: float = float(_perf_frames)
	# us_per_beat = 全部台加起来跑一拍的耗时（除以 ents 就是单台单拍）
	# 格式串必须先拼完再取模：`"a" + "b" % arr` 只会格式化 b，前半段的 %d 会原样输出
	# fps/proc_ms：实测帧率与脚本处理总耗时。frame_ms=1000/fps，frame_ms-proc_ms
	# ≈ 引擎侧（渲染提交/GPU 等待）；proc_ms 接近 frame_ms 才是 CPU 脚本瓶颈。
	var fps_now: float = Performance.get_monitor(Performance.TIME_FPS)
	var proc_ms_now: float = Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
	print(("[beat-perf] frames=%d fps=%.0f proc_ms=%.2f beats/frame=%.1f tick_ms_avg=%.2f tick_ms_peak=%.2f "
			+ "high_ms=%.2f low_ms=%.2f flush_ms=%.2f dirty/frame=%.1f ents=%d us_per_beat=%.2f") % [
			_perf_frames, fps_now, proc_ms_now, float(beats) / n,
			float(_perf_tick_us) / n / 1000.0, float(_perf_tick_peak_us) / 1000.0,
			float(hi) / n / 1000.0, float(lo) / n / 1000.0, float(fl) / n / 1000.0,
			float(dirty) / n, ents, float(hi + lo) / maxf(1.0, float(beats))])
	# TEMP 分段（定位 low 相位）：io=_step_io_low / act=动作执行 / vis=帧末视觉（含 runner poll）
	# h_*=高相位四段（dir 方向图 / ents 扫描+检测 / grp 组求值 / tail 方向链+补算）
	if sys != null and "perf_l_io_us" in sys:
		print(("[beat-perf-split] io_ms=%.2f act_ms=%.2f vis_ms=%.2f runner_ms=%.2f "
				+ "h_dir_ms=%.2f h_ents_ms=%.2f h_grp_ms=%.2f h_tail_ms=%.2f "
				+ "led_render/frame=%.0f dir_skip/frame=%.0f "
				+ "r_lvl_ms=%.2f r_col_ms=%.2f r_dout_ms=%.2f r_poll_ms=%.2f") % [
				float(int(sys.perf_l_io_us)) / n / 1000.0,
				float(int(sys.perf_l_act_us)) / n / 1000.0,
				float(int(sys.perf_l_vis_us)) / n / 1000.0,
				float(int(sys.perf_io_runner_us)) / n / 1000.0,
				float(int(sys.perf_h_dir_us)) / n / 1000.0,
				float(int(sys.perf_h_ents_us)) / n / 1000.0,
				float(int(sys.perf_h_grp_us)) / n / 1000.0,
				float(int(sys.perf_h_tail_us)) / n / 1000.0,
				float(int(sys.perf_led_color_render)) / n,
				float(int(sys.perf_dir_skipped)) / n,
				float(int(sys.perf_io_runner_lvl_us)) / n / 1000.0,
				float(int(sys.perf_io_runner_col_us)) / n / 1000.0,
				float(int(sys.perf_io_runner_dout_us)) / n / 1000.0,
				float(int(sys.perf_io_runner_poll_us)) / n / 1000.0])
	_perf_frames = 0
	_perf_tick_us = 0
	_perf_tick_peak_us = 0
	if sys != null and "perf_high_us" in sys:
		sys.perf_high_us = 0
		sys.perf_low_us = 0
		sys.perf_flush_us = 0
		sys.perf_dirty_chunks = 0
		sys.perf_beats = 0
		# 分段埋点与主计数同窗口清零：否则 us/beat 会拿「累计多窗口 / 单窗口拍数」
		if "perf_h_dir_us" in sys:
			sys.perf_h_dir_us = 0
			sys.perf_h_ents_us = 0
			sys.perf_h_grp_us = 0
			sys.perf_h_tail_us = 0
			sys.perf_l_act_us = 0
			sys.perf_l_n_act = 0
		if "perf_l_io_us" in sys:
			sys.perf_l_io_us = 0
			sys.perf_l_vis_us = 0
			sys.perf_io_runner_us = 0
			sys.perf_io_runner_lvl_us = 0
			sys.perf_io_runner_col_us = 0
			sys.perf_io_runner_dout_us = 0
			sys.perf_io_runner_poll_us = 0
			sys.perf_led_color_render = 0
			sys.perf_dir_skipped = 0
# endregion
