class_name SWRobotTick extends Node

# ==========================================================================
# 机器人统一节拍驱动器
#
# 机器人场景唯一的时钟：每 PERIOD_SEC 一拍，所有机器人同一拍、同一 clk=1 输入
# 各跑各的电路（各持独立 SWLogicRuntime 状态，互不干扰），一拍内先旋转后移动。
# 具体一拍怎么走由 SWEntityLayerSystem.step_beat() 实现（纯逻辑，可脱离节点测）。
#
# 一拍拆成**两个时间点**发出去（上升沿在拍首、下降沿在半拍）：
# 两个相位各落一条时序图样本，红线才会一格一格地走，上升沿和下降沿
# 都能依次流到红线位置。合成一次发的话红线一拍跳两格，看上去永远停在上升沿。
#
# 为什么在 _physics_process 里累计：SWLogicScene 也是用固定 tick 驱动电路，
# 换成渲染帧会让节拍随帧率抖动；慢帧时按拍补齐但一帧最多补 MAX_STEPS 拍，
# 防止卡顿后一帧里连跳十几格。
# ==========================================================================

const DEFAULT_PERIOD_SEC: float = 0.02
# 一帧最多推进多少拍（保护）：卡顿或超高 clk 时不让一帧跑成秒级把编辑器拖死。
# 3000Hz@60fps 只需 50 拍，这里留 5 倍余量；超出部分的时间直接丢掉（宁可降速也不雪崩）。
const MAX_BEATS_PER_FRAME: int = 25600
# 周期快进入环后的单帧拍数上限：入环后「前进 K 拍」= 查表回填 O(状态字数)，与 K 无关，
# 不再需要按实算成本保护。10MHz@60fps = 166667 拍/帧，20M 留到 GHz 档余量。
# 未入环（检测期/回退）仍用 MAX_BEATS_PER_FRAME + 前馈钳制兜底，不会单帧闷跑。
const MAX_BEATS_PER_FRAME_FF: int = 20000000
# 一帧内跑满这么多拍就进「批量推进」：动作照常逐拍改数据，视觉只在帧末统一刷一次。
# 1 拍/帧的常见速度仍走原来的逐拍路径，滑行动画一点不受影响。
const BATCH_MIN_BEATS: int = 2
# 掉帧定位：每 PERF_LOG_FRAMES 个物理帧打一行，把机器人这条链路摊成
# tick（节拍器自身）/ high（上升沿求值）/ low（下降沿执行）/ flush（批末落位 + 重建区块）四段。
# 高 clk 下 FPS 掉了先看这一行：如果是 high+low 自己就超预算，才谈得上优化求值；
# 如果三者加起来才十几毫秒，那掉帧与机器人无关，往渲染 / 物理步那边查。
# 排查完把 PERF_LOG 改 false 就完全静默（true 时每帧只多两次 get_ticks_usec）
const PERF_LOG: bool = true
# 探针需要把统计窗口拉长（不能是 const，否则 set() 改不动）
var PERF_LOG_FRAMES: int = 60
# 实际刷新率的统计窗口（秒）：按「窗口内真跑掉的拍数 / 真实时间」算。
# 不用单帧算：低频时（一拍 140ms）60fps 下大部分帧 n_half=0，单帧读数会是 0
const HZ_WINDOW_SEC: float = 0.25

#相位事件：分屏调试时让右边的电路场景跟着机器人同拍。
#壳把本信号接到建筑层系统的 step_clock_phase（写 clk 电平 + 当场求值），
#右侧的 clk 就不再按挂钟自走。
#pause() 额外发一次 false：机器人停了，右边也该看到 clk 落低
signal phase_changed(high: bool)

#一拍多少秒（默认 250ms；测试可注入更短的节拍加速断言）
@export var period_sec: float = DEFAULT_PERIOD_SEC
# 单次物理步的时间预算（微秒）。_physics_process 里推进节拍的耗时超过它就自动降频。
# 为什么必须有：tick 一旦超过 16.67ms，Godot 每帧就会补跑多个物理步
#（n × 20ms），直接进死亡螺旋，FPS 掉到个位数。把单步钳在预算内，
# 最坏情况只是 clk 跑不满设定值，但画面不崩；实际值在性能面板上看得到
@export var frame_budget_usec: int = 16667
# 降频上限：实际频率最低降到设定的 1/slow_max_scale。
# 64 是实测定的：100kHz 下要把 tick 落回 15ms 需要 100000/6300 ≈ 16 倍，
# 但每拍成本会随负载浮动（实测 7.6kHz 时 142us/拍，降到 6.3kHz 反而到 200us+），
# 设成 16 时零余量，实测直接卡在「撞上限但还超预算」上掉帧（tick 61ms）
@export var slow_max_scale: float = 100000
#节拍总开关（场景切走/暂停调试时可关）
var enabled: bool = true
#实体层系统（由场景根注入；未注入时本节点什么都不做）
var entity_system = null

var _acc: float = 0.0
#下一个事件是不是上升沿相位：一拍两个事件（高/低）交替发
var _next_is_high: bool = true
var beat_count: int = 0
#本节点驱动出的移动次数（排障用）
var moved_total: int = 0

# 掉帧定位累计值（PERF_LOG_FRAMES 帧一清）
var _perf_frames: int = 0
var _perf_tick_us: int = 0
var _perf_tick_peak_us: int = 0

# 当前降频系数：1.0 = 按设定跑，>1 = 被物理帧预算限速
var slow_scale: float = 1.0
# 每个半拍的实测成本（微秒），滑动平均。用它做前馈：本帧拍数直接钳在预算内，
# 不等跑完再降 —— 100kHz 起步那一帧 3334 半拍能跑 140ms，那次尖峰在玩家眼里
# 就是一次肉眼可见的卡顿，而它本来是可以算出来的。0 = 还没测过
var _us_per_half: float = 0.0
# 实际跑出来的刷新率（Hz）：窗口内真跑掉的拍数 / 真实时间
var actual_hz: float = 0.0
var _hz_beats: float = 0.0
var _hz_sec: float = 0.0
# P6 虚拟/实算双口径：
#   虚拟 Hz（= actual_hz）= 逻辑上推进了多少拍 / 墙钟，含快进「跳」过去的拍；
#   实算 Hz（real_hz）= 真正逐相位算出来的拍 / 墙钟，快进跳过的拍不计。
# 没快进时两者相等；快进生效时虚拟 ≫ 实算（玩家看到的逻辑频率 vs CPU 真算的频率）。
# actual_hz 语义保持不变（既有面板/测试仍读它），real_hz 是新增的实算口径。
var real_hz: float = 0.0
var _real_beats: float = 0.0

func _physics_process(delta: float) -> void:
	if not enabled or entity_system == null:
		return
	if delta <= 0.0:
		return
	#节拍秒数配成 0 或负数时不发拍，避免死循环
	if period_sec <= 0.0:
		return
	var _pf_t0: int = Time.get_ticks_usec()
	_acc += delta
	#有效半拍 = 设定半拍 × 降频系数。slow_scale > 1 时一帧跑的拍数按比例减少，
	#相当于把 clk 拉慢（寄存器、动作全部跟着慢，不是丢拍，语义仍然完整）
	var half: float = period_sec * 0.5 * slow_scale
	#这一帧该走多少个半拍。超过上限就截断并把时间丢掉：攒着补只会让卡顿后连跳
	var n_half: int = int(_acc / half)
	#浮点尾差：「正好整拍」的时间常被除成 79.999…（如 0.4 / 0.005），截断就白丢半拍。
	#每帧丢半拍会让高/低相位的配对一路歪下去，高频下表现为动作时有时无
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
	#前馈钳制：按上一帧实测的单拍成本，把本帧拍数直接压进预算。
	#为什么不能只靠反馈（跑爆了再降）：100kHz 稳态下每帧 3334 半拍 = 140ms，
	#降频确实能在下一帧把 slow_scale 拉大，但那一次尖峰已经砸到画面上了。
	#只有测过成本才钳（_us_per_half > 0）：第一帧无从估算，交给下面
	#MAX_BEATS_PER_FRAME 兜底；而从低频切到 100kHz 时成本已经有值，不会尖峰
	if frame_budget_usec > 0 and _us_per_half > 0.0:
		var allow: int = maxi(1, int(float(frame_budget_usec) / _us_per_half))
		if n_half > allow:
			n_half = allow
			_acc = 0.0
			#实际比设定慢了多少倍：同步给 slow_scale，否则动画时长
			#（beat_period_sec）和面板读数都会停在「没降频」上
			var want: float = delta / (period_sec * 0.5)
			slow_scale = maxf(slow_scale, clampf(want / float(n_half), 1.0, slow_max_scale))
	#拍间隔每帧都写（低频 n_half=0 也要写，否则动画时长停在旧频率上）
	_write_beat_period()
	#一帧多拍：动作逐拍执行到数据层（位置/朝向/占格表/箱子），但视觉只在帧末刷一次。
	#不这么做的话一帧里的 8 拍会起 8 次滑行动画 + 8 次重绘，中间那些格被最后一格
	#覆盖掉，看上去就像「跳过中间指令」——实际是视觉丢了，不是电路算错。
	var batch: bool = n_half >= BATCH_MIN_BEATS * 2 \
			and entity_system.has_method("begin_tick_batch")
	if batch:
		entity_system.begin_tick_batch()
	# P1 自治段快进（默认关）：纯 IO 自治场景整组跳 K 拍，跳过逐半拍 GDScript 循环。
	# 不满足自治条件时 try_fast_forward_io 返回 false，原样走下面的逐拍循环。
	# 先判定并执行快进、再结算频率口径：虚拟/实算都用「本帧已确定」的拍数，
	# 避免实算扣减落在窗口结算之后造成一帧 lag（实算虚高）。
	var ff_done: bool = false
	var ff_beats: int = 0
	var ff_virtual: int = 0   # 本帧快进里「虚拟跳」的拍数（其余为实跑）。实算口径只扣它。
	if n_half >= 2 and entity_system.has_method("try_fast_forward_io"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_fast_forward_io(ff_beats)
		if ff_done:
			ff_virtual = ff_beats   # P1 自治快进整段都是虚拟跳
	# P2 扩展·仿射矩阵幂（长移位/纹波链）：周期指数爆炸、周期检测不可行时直跳任意 K。
	# 放在周期快进之前：100LED 这类链周期检测必然超 cap 白跑，仿射提取一次后即整段虚拟跳。
	if not ff_done and n_half >= 2 and entity_system.has_method("try_affine_fast_forward"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_affine_fast_forward(ff_beats)
		if ff_done:
			ff_virtual = int(entity_system.get("affine_ff_last_virtual"))
	# P2 扩展：自治快进不适用（有方向链耦合）时，试耦合链周期快进（默认关）。
	# 短周期闭环（计数器+短移位链）检测入环后整段虚拟跳；长移位链周期指数爆炸，
	# 引擎逐拍累计检测到 detect_cap 仍无环 → 永久 disabled 回退逐拍（检测摊在每帧
	# 的正常拍里，无单帧尖峰；disabled 后每帧直接 false，零额外开销）。
	# 返回 true 表示已精确前进 ff_beats 拍（实跑或虚拟跳），与 P1 同口径走 ff_done 分支。
	if not ff_done and n_half >= 2 and entity_system.has_method("try_chain_fast_forward"):
		ff_beats = n_half / 2
		ff_done = entity_system.try_chain_fast_forward(ff_beats)
		if ff_done:
			# 检测期逐拍实跑（last_advance_jumped=0）不扣实算；入环后查表跳才扣。
			ff_virtual = int(entity_system.get("chain_ff_last_virtual"))
	#实际刷新率：用真跑掉的拍数算，不能用「设定值 / slow_scale」——
	#后者在 n_half 被 MAX_BEATS_PER_FRAME 截断时是个假数字。
	# P6 双口径：虚拟=调度拍数（含快进跳拍）；实算=虚拟−快进虚拟跳拍（检测期实跑不扣）。墙钟每帧都累（含 n_half=0）。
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
		_adapt_speed(Time.get_ticks_usec() - _pf_t0, 0)
		return
	if ff_done:
		beat_count += ff_beats
		_next_is_high = true
		if n_half % 2 == 1:
			# 奇数个半拍：快进停在低相位，补一个上升沿半拍（与逐拍交替口径一致）
			tick_high()
		else:
			phase_changed.emit(false)
		if batch:
			entity_system.end_tick_batch()
		var _ff_dt: int = Time.get_ticks_usec() - _pf_t0
		if PERF_LOG:
			_log_perf(_ff_dt)
		_adapt_speed(_ff_dt, n_half)
		return
	for _i in n_half:
		if _next_is_high:
			_next_is_high = false
			tick_high()
		else:
			_next_is_high = true
			tick_low()
	if batch:
		entity_system.end_tick_batch()
	var _pf_dt: int = Time.get_ticks_usec() - _pf_t0
	if PERF_LOG:
		_log_perf(_pf_dt)
	_adapt_speed(_pf_dt, n_half)

# 物理帧预算自适应：本帧耗时超过 frame_budget_usec 就把有效周期拉长（降频），
# 让后续物理步回到预算内。
# 为什么要它：tick 一旦超过 16.67ms，Godot 每帧就会补跑多个物理步（n × 20ms），
# 直接进死亡螺旋，FPS 掉到个位数——那时就算 clk 设定值再高，实际也跑不动。
# 钳在预算内，最坏只是 clk 跑不满设定值，但画面不崩，而且实际值在性能面板上可见。
# 升降不对称是为了不震荡：超了立即拉大，余量明显（<60% 预算）才 3%/帧 往回收
func _adapt_speed(dt_us: int, n_half: int = 0) -> void:
	if dt_us <= 0 or frame_budget_usec <= 0:
		return
	#每半拍实测成本（滑动平均，单次测量抖动太大）：前馈钳制靠它算下一帧能跑多少拍
	if n_half > 0:
		var per: float = float(dt_us) / float(n_half)
		_us_per_half = per if _us_per_half <= 0.0 else _us_per_half * 0.7 + per * 0.3
	if dt_us > frame_budget_usec:
		#多乘 1.08 留点余量，否则会卡在「刚好超一点点」的边界上每帧来回抖
		var over: float = float(dt_us) / float(frame_budget_usec)
		slow_scale = minf(slow_max_scale, slow_scale * maxf(over, 1.02) * 1.08)
	elif slow_scale > 1.0 and dt_us * 5 < frame_budget_usec * 3:
		slow_scale = maxf(1.0, slow_scale * 0.97)

#把拍间隔告诉实体系统：滑行/转向动画会被压到「一拍之内」。不这么做的话
#拍间隔比动画时长短时每拍都会重起动画，视觉永远追不上数据（高 clk 下机器人
#看着不在它真实的格子上，就像没沿轨道走）
func _write_beat_period() -> void:
	if "beat_period_sec" in entity_system:
		#写「有效拍间隔」而不是设定值：降频后实际拍距变长，
		#动画时长要跟着变，否则动画会在一拍还没走完时就播完（或者来不及播）
		entity_system.beat_period_sec = period_sec * slow_scale

#每 PERF_LOG_FRAMES 个物理帧推一行分段耗时，然后清零。
#口径：tick = 本节点这一段（含全部半拍）；high/low 是实体系统那两相位（含在 tick 内）；
#flush = 批末落位 + flush_render，它发生在 end_tick_batch，算在 tick 内。
#一眼看贵不贵的口径是 tick_ms_avg：超 16.67 就必然掉帧。
func _log_perf(tick_us: int) -> void:
	_perf_frames += 1
	_perf_tick_us += tick_us
	_perf_tick_peak_us = maxi(_perf_tick_peak_us, tick_us)
	if _perf_frames < PERF_LOG_FRAMES:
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
	#us_per_beat = 全部台加起来跑一拍的耗时（除以 ents 就是单台单拍）
	#格式串必须先拼完再取模：`"a" + "b" % arr` 只会格式化 b，前半段的 %d 会原样输出
	print(("[beat-perf] frames=%d beats/frame=%.1f tick_ms_avg=%.2f tick_ms_peak=%.2f "
			+ "high_ms=%.2f low_ms=%.2f flush_ms=%.2f dirty/frame=%.1f ents=%d us_per_beat=%.2f") % [
			_perf_frames, float(beats) / n,
			float(_perf_tick_us) / n / 1000.0, float(_perf_tick_peak_us) / 1000.0,
			float(hi) / n / 1000.0, float(lo) / n / 1000.0, float(fl) / n / 1000.0,
			float(dirty) / n, ents, float(hi + lo) / maxf(1.0, float(beats))])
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

#走一拍：返回本拍实际移动的机器人数。
#一拍两个相位都当场发完（一次跳两格）——只给步进按钮与测试用；
#实时节拍走 tick_high + tick_low，红线才会逐格推进
func tick_once() -> int:
	if entity_system == null:
		return 0
	beat_count += 1
	#一次走完整拍：高相位、低相位依次发出去，右侧的 clk 也会按同样两相位翻
	phase_changed.emit(true)
	var moved: int = entity_system.step_beat()
	phase_changed.emit(false)
	moved_total += moved
	#一拍已经完整跑完（含低相位），下一个事件应当是下一拍的上升沿
	_next_is_high = true
	_acc = 0.0
	return moved

#上升沿相位（拍首）：电路锁存、读输出、落高相位样本。返回本拍是否真的推进了
func tick_high() -> bool:
	if entity_system == null:
		return false
	beat_count += 1
	phase_changed.emit(true)
	entity_system.step_beat_high()
	return true

#下降沿相位（半拍后）：执行本拍动作、落低相位样本。返回本拍实际移动数
func tick_low() -> int:
	if entity_system == null:
		return 0
	phase_changed.emit(false)
	var moved: int = entity_system.step_beat_low()
	moved_total += moved
	return moved

#当前半拍跑了多少（0..1）：时序图用它把最新一格从游标往左「长」出来，
#波形才能连续往左流，而不是每半拍猛跳一格。
#停着的时候返回 1：最后一格是完整的，波形不该缩成一条线
func get_phase_frac() -> float:
	if not enabled or period_sec <= 0.0:
		return 1.0
	return clampf(_acc / (period_sec * 0.5 * slow_scale), 0.0, 1.0)

#暂停：物理帧不再发拍（时序图的「步进」仍能单拍前进）
func pause() -> void:
	enabled = false
	#攒到一半的时间也清掉：恢复后不该立刻补一拍
	_acc = 0.0
	_next_is_high = true
	#停了就没频率可言，面板上该显示 0 而不是停面前的旧值
	actual_hz = 0.0
	_hz_beats = 0.0
	_hz_sec = 0.0
	real_hz = 0.0
	_real_beats = 0.0
	#停拍时补一次低相位：分屏右侧的 clk 不能停在半空
	phase_changed.emit(false)

#恢复自动节拍
func resume() -> void:
	enabled = true
	#重新从满速开始适应：停面前的降频系数已经不代表当前场景了
	slow_scale = 1.0
	reset_clock()

func is_running() -> bool:
	return enabled

#单拍前进（时序图「步进」按钮）：先暂停再走一拍，返回本拍实际移动的机器人数；
#返回 -1 表示没绑实体系统。先暂停是为了让它表现成「走一步然后停住」。
#分屏时这一拍的高/低两个相位会当场把右侧电路各算一次（见 phase_changed）
func step_once() -> int:
	if entity_system == null:
		return -1
	pause()
	return tick_once()

#重开/换绑时把累计时间清掉（避免立刻补一拍）
func reset_clock() -> void:
	_acc = 0.0
	_next_is_high = true

#绑定实体层系统（由场景根调用；单独实例化时也可以手动接）
func bind_entity_system(sys) -> void:
	entity_system = sys
	reset_clock()

func get_beat_count() -> int:
	return beat_count

#当前实际刷新率（Hz）：性能面板显示用。与「设定频率」不同，
#它已经把物理帧预算限速算进去了
func get_actual_hz() -> float:
	return actual_hz

# P6 虚拟频率（Hz）：逻辑上推进的拍率，含快进跳过的拍。与 get_actual_hz 同值
# （actual_hz 历来按「调度拍数」统计，本就是虚拟口径），单独命名供面板双口径显示。
func get_virtual_hz() -> float:
	return actual_hz

# P6 实算频率（Hz）：CPU 真正逐相位算出来的拍率，快进跳过的拍不计。
# 没快进时 == 虚拟；快进生效时 ≪ 虚拟。恒有 real_hz <= virtual_hz。
func get_real_hz() -> float:
	return real_hz

#当前降频倍数（1.0 = 没限速）：面板用它判断要不要标注「限速」
func get_slow_scale() -> float:
	return slow_scale

#临时改节拍（测试加速用）
func set_period(sec: float) -> void:
	period_sec = maxf(0.0, sec)
	_acc = 0.0
	#改频率就重新适应：不重置的话，从 7.6kHz 降到 1Hz 后上一档的降频系数还挂着，
	#实际会先跑成 1/8 频率再 3%/帧 慢慢收回来（玩家会看到“调低了反而更慢”）
	slow_scale = 1.0
