class_name SWRobotTick extends Node

# ==========================================================================
# 机器人统一节拍驱动器（Node 外观 / Facade）
#
# 用途：
#   机器人场景唯一的时钟。每 period_sec 一拍，所有机器人同一拍、同一 clk=1 输入
#   各跑各的电路（各持独立 SWLogicRuntime 状态，互不干扰），一拍内先旋转后移动。
#   具体一拍怎么走由 SWEntityLayerSystem.step_beat() 实现（纯逻辑，可脱离节点测）。
#
# 一拍拆成**两个时间点**发出去（上升沿在拍首、下降沿在半拍）：
#   两个相位各落一条时序图样本，红线才会一格一格地走，上升沿和下降沿
#   都能依次流到红线位置。合成一次发的话红线一拍跳两格，看上去永远停在上升沿。
#
# 本文件只做三件事（真正的算法在 entity/tick/modules/sw_robot_tick_module.gd）：
#   1. 作为 Node 挂在场景树上，在 _physics_process 里把 delta 交给模块推进节拍；
#   2. 把模块广播的相位转成 Godot 信号 phase_changed（分屏壳直接 connect 它）；
#   3. 保留全部历史公开 API 与属性，原样转发给模块——既有测试与场景脚本零改动。
#
# 依赖：
#   - entity/tick/modules/sw_robot_tick_module.gd（核心实现，extends SWModule）
#   - core/runtime/sw_engine_bootstrap.gd（可选注入：注入后模块的命令/事件才生效）
#
# 设计理由（为什么用外观而不是直接改造原类）：
#   测试 test/circuit/*.gd 里有 4 处 `const TICK := preload(...).new()` 之后直接调
#   _physics_process / set_period / bind_entity_system；scene/split/sw_split_scene.gd
#   依赖 has_signal("phase_changed")；节点名 SWRobotTick 还被 get_node_or_null 找。
#   一次性把类换成 RefCounted 会同时打断这三类调用方。外观层让"节点形态"与
#   "模块形态"并存：新代码走命令+事件，老代码走转发方法，两边操作同一份状态。
# ==========================================================================

# ---------------------------------------------------------------- 常量（对外契约，值必须与模块一致）
const DEFAULT_PERIOD_SEC: float = 0.02
const MAX_BEATS_PER_FRAME: int = 25600
const MAX_BEATS_PER_FRAME_FF: int = 20000000
const BATCH_MIN_BEATS: int = 2
const PERF_LOG: bool = true
const HZ_WINDOW_SEC: float = 0.25

# 模块脚本路径：用 preload 而不是 class_name，原因见项目既有约定
# （新增 class_name 脚本在 headless 下不重扫全局类缓存，preload 按路径取最稳）
const TICK_MODULE_SCRIPT := preload("res://entity/tick/modules/sw_robot_tick_module.gd")

## 相位事件：分屏调试时让右边的电路场景跟着机器人同拍。
## 壳把本信号接到建筑层系统的 step_clock_phase（写 clk 电平 + 当场求值），
## 右侧的 clk 就不再按挂钟自走。
## pause() 额外发一次 false：机器人停了，右边也该看到 clk 落低。
signal phase_changed(high: bool)

# ---------------------------------------------------------------- 对外属性（与历史 @export 保持一致）
@export var period_sec: float = DEFAULT_PERIOD_SEC:
	get: return _core.period_sec
	set(value): _core.set_period(value)
@export var frame_budget_usec: int = 16667:
	get: return _core.frame_budget_usec
	set(value): _core.frame_budget_usec = value
@export var slow_max_scale: float = 100000.0:
	get: return _core.slow_max_scale
	set(value): _core.slow_max_scale = value
## 统计窗口帧数（探针会改它，故不是 const）。
var PERF_LOG_FRAMES: int = 60:
	get: return _core.perf_log_frames
	set(value): _core.perf_log_frames = value
## 节拍总开关（场景切走/暂停调试时可关）。
var enabled: bool = true:
	get: return _core.enabled
	set(value): _core.enabled = value

## 实体层系统（由场景根注入；未注入时本节点什么都不做）。
## 保持无类型：测试会注入自己的假对象（鸭子类型），见模块文件头说明。
var entity_system = null:
	get: return _core.entity_system
	set(value):
		_core.entity_system = value
		if value != null and _registered:
			_bind_module_to_bootstrap()

## 累计拍数 / 移动次数 / 频率读数（只读转发，排障与面板用）。
var beat_count: int:
	get: return _core.beat_count
var moved_total: int:
	get: return _core.moved_total
var slow_scale: float:
	get: return _core.slow_scale
var actual_hz: float:
	get: return _core.actual_hz
var real_hz: float:
	get: return _core.real_hz

# ---------------------------------------------------------------- 内部
## 时钟核心（SWRobotTickModule）。构造期创建，不依赖场景树。
var _core: SWRobotTickModule = null
## 是否已经登记到引擎引导器（只有登记后模块才拿得到事件总线与分发器）。
var _registered: bool = false


func _init() -> void:
	# 核心在构造期建好，但**不在这里自动启动**——启动必须挂到树上之后才做。
	#
	# 原因（一个真实踩过的坑）：模块的 enabled 闸门在暂停时会被置 false，
	# 而"未启动"的模块改了 enabled 也不会联动 _running。若构造期就 start()，
	# 那么"还没挂树 → 先 construct → 挂树 → Godot 在父节点的 NOTIFICATION_CHILD_ENTER_TREE
	# → _ready"这个窗口里，enabled 与 _running 的关系是"半启动态"，
	# 与历史实现（一个裸字段）的时序不一致，边角行为会飘。
	# 统一在 _ready() 里启动，未挂树实例按历史语义默认"在跑"。
	_core = TICK_MODULE_SCRIPT.new()
	_core.set_phase_listener(Callable(self, "_on_core_phase"))


func _ready() -> void:
	# 挂树后启动核心模块：_on_start 会把 enabled / _running 一起摆到"在跑"，
	# 并把 ROBOT_* 六条命令挂到分发器上（若有）。
	# 幂等：模块 start() 对"已在运行"静默成功，场景热重载反复 _ready 不会重复注册。
	if _core.state == SWModuleState.UNINITIALIZED or _core.state == SWModuleState.STOPPED:
		_core.start()
	_register_to_engine()


func _exit_tree() -> void:
	# 离开树：从注册表摘掉并停模块，避免命令打到已离树的节点上。
	_unregister_from_engine()


func _physics_process(delta: float) -> void:
	_core.advance(delta)


# 渲染帧：主线程空闲模式（IO 链在子线程 runner 上跑、没有机器人组要主线程推）时，
# 主线程只做「取数据 + 刷新物品」：poll 一次快照落地 + 提交一次视觉。
# 有机器人组时走旧路径（step_beat_low 里按拍提交），这里直接跳过不重复提交。
func _process(_delta: float) -> void:
	var sys = _core.entity_system
	if sys == null:
		return
	if sys.has_method("main_beat_idle") and bool(sys.main_beat_idle()) \
			and sys.has_method("render_frame_poll"):
		sys.render_frame_poll()


## 测试替身，**仅供既有测试直接调用**（`test/circuit/test_robot_runtime.gd` 有 15 处
## `tick._physics_process(x)` 用来精确喂 delta）。
##
## 为什么必须存在：这些测试 `.new()` 出节点后**不挂进场景树**，Godot 永远不会为此节点
## 调用 `_physics_process`，只能手动调；而手动调传进来的 delta 是"任意帧时长"（0.1 / 1.0 /
## 0.25*(MAX_BEATS_PER_FRAME+40)），用真实时钟 elapsed 去算会污染自适应降频的读数。
##
## 理由还在于：真实引擎回调走的是上面那个 `_physics_process`（由引擎带真实 delta 调用），
## 手动调用直接落到这里不会重复推进——所以"直接给 delta 喂拍"的语义只手动画时成立，
## 且与"按真实耗时做降频判定"两者的目的相反。
func manual_advance(delta: float) -> void:
	_core.advance_manual(delta)


## 兼容别名：保留 `_physics_process` 这一名称，供不挂树的测试直接驱动。
## 注意它与引擎回调同名——Godot 对同名的自定义方法不会额外调用，因此不会双倍推进。
func _physics_process_manual(delta: float) -> void:
	_core.advance(delta)


## 由场景根在装配完成后调用：绑定实体层系统（也可以直接给 entity_system 赋值）。
func bind_entity_system(sys) -> void:
	_core.bind_entity_system(sys)
	if sys != null:
		_bind_module_to_bootstrap()


# ==========================================================================
# region 兼容转发：以下方法与原 SWRobotTick 完全同名同签名，行为由核心模块提供
# ==========================================================================
## 走一拍（高/低两相位都当场发完），返回本拍实际移动的机器人数。
func tick_once() -> int:
	return _core.tick_once()

## 上升沿相位（拍首）。返回本拍是否真的推进了。
func tick_high() -> bool:
	return _core.tick_high()

## 下降沿相位（半拍后）。返回本拍实际移动数。
func tick_low() -> int:
	return _core.tick_low()

## 当前半拍跑了多少（0..1），时序图平滑用。
func get_phase_frac() -> float:
	return _core.get_phase_frac()

## 暂停发拍。
func pause() -> void:
	_core.pause()

## 恢复自动节拍。
func resume() -> void:
	_core.resume()

## 是否在走节拍。
func is_running() -> bool:
	return _core.is_running()

## 单拍前进（先暂停再走一拍）；返回 -1 表示没绑实体系统。
func step_once() -> int:
	return _core.step_once()

## 清空累计时间。
func reset_clock() -> void:
	_core.reset_clock()

func get_beat_count() -> int:
	return _core.get_beat_count()

func get_actual_hz() -> float:
	return _core.get_actual_hz()

func get_virtual_hz() -> float:
	return _core.get_virtual_hz()

func get_real_hz() -> float:
	return _core.get_real_hz()

func get_slow_scale() -> float:
	return _core.get_slow_scale()

## 数据链实际拍率（Hz）：P7 之后 LED/MCU 由后台 runner 自己跑，
## 它不是节拍器的调度拍率。0 = runner 未接管（面板回退节拍器口径）。
func get_data_link_hz() -> float:
	return _core.get_data_link_hz()

## 临时改节拍（测试加速用）。
func set_period(sec: float) -> void:
	_core.set_period(sec)

## 正式 clk 设定（秒）：观测模式下它保持不变，面板显示「原速」用。
func get_period() -> float:
	return _core.period_sec

## 观测模式：把实际 clk 限制在 hz 以下（0 = 关闭）。时序面板打开/关闭时设置。
## 只改实际推进速度，period_sec 仍是性能面板里的用户设定。
func set_observe_hz(hz: float) -> void:
	_core.set_observe_hz(hz)

func get_observe_hz() -> float:
	return _core.observe_hz

## 当前实际 clk 频率（含观测上限）：面板/测试读数用。
func get_effective_clk_hz() -> float:
	return _core.get_effective_clk_hz()

## 有效拍间隔（秒，含观测上限与降频系数）：动画/面板/测试读数用。
func get_effective_period() -> float:
	return _core.get_effective_period()

## 测试/性能自适应钩子：保留原名以便既有测试直接调用。
func _adapt_speed(dt_us: int, n_half: int = 0) -> void:
	_core._adapt_speed(dt_us, n_half)


## 暴露核心模块（只读用途：拿到它才能看状态、或由场景做模块级启停）。
func get_tick_module() -> SWRobotTickModule:
	return _core
# endregion


# ==========================================================================
# region 引擎装配（事件总线 / 命令分发器）
# ==========================================================================
## 把自己登记进场景的引擎引导器。
## 优先用场景根提供的引导器（SWSceneKernel）；没有就自建一个最小装配——
## 这样"单独 instantiate 本节点"的测试路径也至少有可用的总线与分发器。
func _register_to_engine() -> void:
	if _registered:
		return
	var kernel := _find_kernel()
	if kernel != null:
		kernel.register_module(_core)
	else:
		var boot := SWEngineBootstrap.new()
		boot.setup()
		boot.get_registry().register(_core)
		_core.start()
	_registered = true
	_bind_module_to_bootstrap()


## 找到场景里的引擎内核（向上遍历父节点，避免依赖具体场景脚本类型）。
func _find_kernel() -> SWSceneKernel:
	var node: Node = self
	while node != null:
		var found: Variant = node.get("engine_kernel")
		if found is SWSceneKernel:
			return found as SWSceneKernel
		node = node.get_parent()
	return null


## 绑定实体系统后补一次绑定，用于"先注册、后注入 sys"的时序。
func _bind_module_to_bootstrap() -> void:
	if entity_system != null:
		_core.entity_system = entity_system


## 核心模块的相位广播 → Godot 信号（保持既有 connect 可用）。
func _on_core_phase(high: bool) -> void:
	phase_changed.emit(high)


## 从引导器注销（离树时调用）：停模块 + 从注册表移除。
func _unregister_from_engine() -> void:
	if not _registered:
		return
	var kernel := _find_kernel()
	if kernel != null:
		kernel.unregister_module(_core)
	else:
		_core.stop()
	_registered = false
# endregion
