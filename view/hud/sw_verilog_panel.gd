extends PanelContainer
# 电路界面右下角的「代码框」：默认把当前电路实时翻译成 Verilog 文本，
# 也可以一键切到 **JIT 机器码汇编**（同一条电路真正在跑的 x64 指令）。
#
# 设计约束（照 SPEC-02 §6.6）：
#   ① 导出器是 L2 服务，只在**玩家刚改完电路**后跑一次，绝不进每 tick 路径。
#      所以这里用的是「脏标记 + 定时器」而不是 _process 里每帧判断。
#   ② 面板只读：改代码不会回写电路，所以文本框 read_only。
#   ③ 导出失败/空电路都要有可读结果，界面不能出现空白框。
#   ④ 面板是屏幕上的「独立窗口」：鼠标/键盘事件一律吃掉，不能漏给下面的电路编辑器
#      （漏下去就是点代码框顺手在电路上删了根线）。事件在 _gui_input 里被吃掉后
#      Godot 会自动 set_input_as_handled()，subviewport/父级都收不到。
#
# 谁喂数据：SWHudLayer 在电路拓扑重建后调 mark_dirty()，本面板防抖一次再取电路快照。
#
# 两种视图（MODE_VERILOG / MODE_ASM）共用同一批电路快照，也共用同一份后台作业：
#   * Verilog：builds → 网表 → 化简 → 出文本；
#   * 汇编：builds → 网表 → gate 程序 → SWCircuitJit 的 17 张表 → 机器码清单。
# 两者都**不占主线程**（WorkerThreadPool），主线程每帧只收一次结果。
# 玩家改电路时旧的那一轮会被作废（导出器带中止检查，算到一半就收工），
# 新的改动立刻重算一次——不发队列、不堆积、也不等旧结果。
# 两个视图各自缓存一份文本，切页不重算；另一个视图在后台被改脏了，切回去时补算。
#
# 汇编页的 set_asm_enabled(true) 只作用在这个临时 JIT 实例上，
# 生产路径（真正在跑的那份 JIT）不开汇编清单，零开销。

const EMITTER := preload("res://circuit/export/sw_verilog_emitter.gd")
# 汇编页的编译链：与生产同口径（builds → 网表 → gate 程序 → JIT 17 张表），
# 另写一份就会变成「显示的不是实际在跑的代码」。
const NETLIST_EXPORT := preload("res://circuit/net/sw_netlist_export.gd")
const GATE_COMPILER := preload("res://circuit/compile/sw_gate_compiler.gd")
# JIT 17 张表的拼装（生产子线程 JIT 用的同一份）。用 preload 而不是全局类名调用：
# 全局类的脚本是**第一次用到时**才加载的，而第一次用到的地方是工作线程，
# 从线程里去拉脚本资源属于不该做的事。这里在面板加载时就在主线程把它载好。
const JIT_RUNNER := preload("res://circuit/sim/sw_jit_runner.gd")

# 两种代码视图
const MODE_VERILOG := "verilog"
const MODE_ASM := "asm"
# 导出跑在 WorkerThreadPool 里：主线程只拍快照 + 收结果，界面不卡
const EXPORT_JOB := preload("res://circuit/export/sw_verilog_job.gd")

# 改完电路到重新导出之间的静默期：拖一根线会触发好几次重建，
# 等手停下来再算，避免中途导出半截电路
const DEBOUNCE_SEC: float = 0.25
const DEFAULT_SIZE := Vector2(420, 300)
const MIN_SIZE := Vector2(240, 140)
# 右下角缩放手柄的边长与判定余量（像素）
const RESIZE_GRIP: float = 16.0
const RESIZE_SLOP: float = 3.0
# 按下后位移小于这个值当作「点击」而不是「拖动」（代码区点一下要能拿到焦点）
const CLICK_SLOP: float = 4.0
# 字号范围（缩放面板时不动字号，只给玩家一个滚轮调字号的入口）
const FONT_MIN: int = 8
const FONT_MAX: int = 32

var _code: TextEdit = null
var _title: Label = null
var _status: Label = null
var _copy_btn: Button = null
var _grip: Control = null
# 鼠标是否停在右下角把手上（只影响把手高亮，不影响命中判定）
var _hover_grip: bool = false

# 拖动 / 缩放状态（位移驱动，见下面的 _pointer_delta）
var _dragging: bool = false
var _resizing: bool = false
# 是否已经开了全局指针兜底（拖动到面板外也要跟手）
var _grabbing: bool = false
# 上一次收到的鼠标位置（用来算位移）与「还没初始化」标记
var _last_pointer: Vector2 = Vector2.ZERO
var _last_pointer_unset: bool = true
# 这一次按下后指针移动过的累计距离（超过阈值就当拖动，不算点击）
var _moved_since_press: float = 0.0
# 当前这个运动事件是否已经被 _gui_input 消化过（防 _input 重复推进位移）。
# 存事件对象本身而不是 bool：只有「同一个对象」才算重复，避免标记悬挂误吞后续事件。
var _motion_consumed: InputEvent = null

# 面板范围内滚轮一律拦下（见 _gui_input 的滚轮分支）
const WHEEL_SCROLL_LINES: int = 3
# 最后一次按下发生在代码区里：松开时若没挪动过，就把焦点给代码框（滚轮/选择可用）
var _press_in_code: bool = false
# 鼠标是否悬停在面板上（_gui_input 收不到事件时靠 _process 兜住光标形状）
var _hover_panel: bool = false
# 悬停巡检：鼠标移出面板后 _gui_input 就不再来事件了，形状会一直停在
# 「斜向缩放」或「抓手」上，看起来像卡住。每帧自己对一下鼠标位置。
var _hover_poll: bool = false

# 电路快照的来源：由 SWHudLayer 注入一个返回 Array 的 Callable（返回全图建筑列表）
var _builds_provider: Callable = Callable()
var _pending: bool = false
var _timer: Timer = null
var _last_text: String = ""
# 后台生成作业。每次「电路变了」都换代重启：正在算的那一轮会被中止回调
# 在下一个检查点收工（见 sw_verilog_emitter.set_abort_check），
# 只留最后一次改动真正跑完（玩家要的语义：不发队列、不堆积）。
var _job: RefCounted = null
# 同步导出（测试 / 退出兜底）用到的 emitter 已不再需要单独字段：
# 每次生成都新建一个实例（见 _generate），同一个实例同一时刻只属于一个线程。

# ---------------- 两种代码视图 ----------------
# 当前视图：MODE_VERILOG / MODE_ASM
var _mode: String = MODE_VERILOG
# 标题栏的切换按钮（文本 = 点它会切到哪一页）
var _mode_btn: Button = null
# 每个视图各自缓存的文本：切页时立刻顶上，不用等重算
var _text_by_mode: Dictionary = {MODE_VERILOG: "", MODE_ASM: ""}
# 每个视图的「元件 dev → 代码行」映射由 Verilog 产物一起下发（汇编页没有这种映射）。
# 必须在主线程存着：悬停定位要在主线程按 dev 号查行号。以前这里是
# 「主线程再同步导出一遍，只为拿行号」——那正是鼠标划过元件时卡一下的原因。
# 映射与当前框里的 Verilog 文本是一批产物（同一个快照算出来的），快照一换就清空。
var _line_by_dev: Dictionary = {}
# 两个视图各自是否已过期（在另一个视图里电路被改过 → 切回去要重算）
var _verilog_stale: bool = true
var _asm_stale: bool = true

# ---------------- 悬停定位（元件 → 代码行） ----------------
# 上一次生成用的电路快照。**必须在主线程留一份**：dev 号是相对这批建筑算的，
# 悬停时要把建筑换算成 dev，再查 _line_by_dev 里的行号。
var _last_snapshot: Array = []
# 当前高亮的行号（-1 = 没有）
var _focus_line: int = -1
# 已经加过高亮的行（TextEdit 要逐行移除，不能整体清）
var _highlighted: PackedInt32Array = PackedInt32Array()
# 悬停中的元件（-1 = 没有）
var _focus_dev: int = -1
# 想定位到的元件：先把代码刷到最新、再定位。见 _process 里的延迟应用。
var _want_focus_dev: int = -1
# 需要滚到的那一行（-1 = 不用滚）。每帧最多处理一次，避免跟着鼠标抖。
var _want_scroll_line: int = -1
const FOCUS_COLOR := Color(1.0, 0.85, 0.30)
# 最近一次导出的统计，供测试与外部读取
var last_error: String = ""


# 控制结构：面板自己铺成「锚在右下 + 负 offset」。
# 引擎不保证本脚本总是在 _ready 之前被赋名字，所以这里用 is_node_ready() 判一次。
var _laid_out: bool = false
# 浮窗尺寸守卫（见 _notification）
var _ready_done: bool = false
var _keep_size: Vector2 = Vector2.ZERO
var _rescaling: bool = false

func _ready() -> void:
	name = "VerilogPanel"
	mouse_filter = Control.MOUSE_FILTER_STOP
	# 悬停巡检：鼠标滑出面板后 _gui_input 收不到事件，光标形状不会自己复原
	set_process(true)
	# _ready 一定跑在第一次 _notification(NOTIFICATION_RESIZED) 之前，
	# 只有这个标志在，才说明尺寸是外部摆的，不能被下面这次 _lay_out 覆盖。
	_ready_done = true
	if not _laid_out:
		_lay_out()
	_build_children()
	if _job == null:
		_job = EXPORT_JOB.new()
	# 后台结果靠这里每帧收一次；本面板只在树里时才会被推到，开销就是两次原子读
	set_process(true)


# 退出时要把还挂在 WorkerThreadPool 里的任务等回来：
# 不等的话线程可能还在用已经释放的 RefCounted（WorkerThreadPool 会直接报错）。
# **只有这里允许阻塞**——已经在拆树了，卡就卡这一次。
func _exit_tree() -> void:
	_highlighted = PackedInt32Array()
	_focus_line = -1
	if _job != null:
		var id: int = _job.take_task_id()
		if id != EXPORT_JOB.NO_TASK:
			WorkerThreadPool.wait_for_task_completion(id)


# 摆位与初始尺寸。幂等，_ready 与外部调用都能走。
# 默认铺在右下角；外部已经自己摆过位就尊重外部，不去覆盖。
func _lay_out() -> void:
	if _laid_out:
		return
	_laid_out = true
	# 锚点保持默认的左上（全 0）：全 0 时 offset 就是父空间里的真实坐标，
	# 拖动/缩放/读回位置都不用再按锚点换算，少一层出错的地方。
	custom_minimum_size = MIN_SIZE
	# 注意：这里不能因为「size 非 0」就当成外部摆位。
	# 面板是在 _ready 里才建出来的，进树那一刻 Godot 已经给了它一个非零的默认尺寸，
	# 早期的实现据此判定「外部摆过位」→ 直接跳过初始摆位，结果面板停在左上角、
	# 尺寸也不受控（用户实测：拖不动、也缩不了，因为它压在别的面板底下）。
	# 真正的外部摆位判定见 _externally_placed()：只认锚点/offset 被动过。
	if _externally_placed():
		# 外部摆过位（锚定/offset）：尊重外部，并按外部尺寸建立基准，
		# 否则守卫会把内容最小尺寸当成目标、把外部设的尺寸顶掉。
		_keep_size = size
		return
	_apply_rect(_default_rect())


# 默认落在父容器右下角、离右/下边缘 12px。
# 用「左上角 + 尺寸」表达：锚点保持全 0 时 offset 就是父空间的真实坐标，
# 若这里写成负 offset（锚在右下的写法），取值就会和 _parent_size() 打架，
# 拖动/缩放算出来的位置会变成负数（踩过：刚按下就把面板挪到 -6px）。
func _default_rect() -> Rect2:
	var psize: Vector2 = _parent_size()
	var w: float = minf(DEFAULT_SIZE.x, maxf(MIN_SIZE.x, psize.x - 24.0))
	var h: float = minf(DEFAULT_SIZE.y, maxf(MIN_SIZE.y, psize.y - 24.0))
	return Rect2(psize - Vector2(w, h) - Vector2(12.0, 12.0), Vector2(w, h))


# 外部是否已经自己摆好位置了。
# 判据只用「锚点被动过」和「offset 被动过」两条：
#   · 锚点非 0（锚在右下/居中）—— 外部按锚定方式摆的；
#   · offset 不能全 0 —— 外部写过 offset。
# **不能**看 size：面板进树时 Godot 会先给一个默认尺寸，size 非 0 是常态。
func _externally_placed() -> bool:
	var anchored := anchor_left != 0.0 or anchor_top != 0.0 \
		or anchor_right != 0.0 or anchor_bottom != 0.0
	if anchored:
		return true
	if is_zero_approx(offset_left) and is_zero_approx(offset_top) \
		and is_zero_approx(offset_right) and is_zero_approx(offset_bottom):
		# offset 全 0：外面完全没摆过，用默认的右下角摆法
		return false
	# offset 写过，但写成了「左上角贴合」的四零 —— 这也算外部主动摆过位
	return true


func _build_children() -> void:
	if _code != null:
		return
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.0, 0.0, 0.0, 0.72)
	style.set_corner_radius_all(6)
	style.set_content_margin_all(6)
	add_theme_stylebox_override("panel", style)

	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	# 容器只做排版，鼠标事件继续往上传给面板自己（拖动/缩放都在面板里处理）
	box.mouse_filter = Control.MOUSE_FILTER_PASS
	add_child(box)

	# ---- 标题栏（拖动把手 + 复制 + 折叠） ----
	var bar := HBoxContainer.new()
	bar.mouse_filter = Control.MOUSE_FILTER_PASS
	bar.add_theme_constant_override("separation", 6)
	box.add_child(bar)

	_title = Label.new()
	_title.text = "Verilog"
	_title.tooltip_text = _title_tip()
	_title.add_theme_font_size_override("font_size", 14)
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bar.add_child(_title)

	# 视图切换：Verilog ↔ 汇编（文本显示的是「点它会切到哪一页」）
	_mode_btn = Button.new()
	_mode_btn.text = "汇编"
	_mode_btn.tooltip_text = "切换到 JIT 机器码汇编（当前电路真正执行的 x64 指令）"
	_mode_btn.focus_mode = Control.FOCUS_NONE
	_mode_btn.pressed.connect(toggle_mode)
	bar.add_child(_mode_btn)

	_copy_btn = Button.new()
	_copy_btn.text = "复制"
	_copy_btn.tooltip_text = "把整段代码复制到剪贴板"
	_copy_btn.focus_mode = Control.FOCUS_NONE
	_copy_btn.pressed.connect(_on_copy)
	bar.add_child(_copy_btn)

	var fold := Button.new()
	fold.text = "—"
	fold.tooltip_text = "折叠 / 展开代码框"
	fold.focus_mode = Control.FOCUS_NONE
	fold.pressed.connect(_on_fold)
	bar.add_child(fold)

	# ---- 代码区 ----
	_code = TextEdit.new()
	_code.editable = false
	# PASS 而不是默认的 STOP：代码区占了面板绝大部分面积，
	# STOP 会把悬停/按下全吞在 TextEdit 里，面板收不到 → 代码区上空既没有
	# 拖动光标也没法拖窗口（用户实测「鼠标放上去没反应」就是这个）。
	# PASS 仍让 TextEdit 先拿到事件（滚轮滚屏、拖选文字照旧），
	# 它不接手的（标题栏拖动、右下角缩放）才冒泡给面板。
	_code.mouse_filter = Control.MOUSE_FILTER_PASS
	_code.wrap_mode = TextEdit.LINE_WRAPPING_NONE
	_code.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_code.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_code.custom_minimum_size = Vector2(0, 80)
	_code.add_theme_font_size_override("font_size", 12)
	# 等宽字体：主题默认正文是比例字体，代码不对齐会很难读
	_code.add_theme_font_override("font", _make_mono_font())
	# 代码区自己的内容不该被面板的鼠标处理抢走：悬停在上面时保持箭头
	_code.gui_input.connect(_on_code_gui_input)
	box.add_child(_code)

	# ---- 底部状态行（导出摘要 / 错误） ----
	_status = Label.new()
	_status.text = "等待电路…"
	_status.add_theme_font_size_override("font_size", 11)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(_status)

	# ---- 右下角缩放手柄（纯视觉，判定在 _gui_input 里做） ----
	# 画三道斜线当把手：只靠鼠标形状提示不够，玩家第一眼看不出这里能拖
	_grip = Control.new()
	_grip.name = "ResizeGrip"
	_grip.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_grip.custom_minimum_size = Vector2(RESIZE_GRIP, RESIZE_GRIP)
	_grip.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	_grip.offset_left = -RESIZE_GRIP
	_grip.offset_top = -RESIZE_GRIP
	_grip.offset_right = 0
	_grip.offset_bottom = 0
	_grip.draw.connect(_draw_grip)
	add_child(_grip)

	_timer = Timer.new()
	_timer.one_shot = true
	_timer.wait_time = DEBOUNCE_SEC
	_timer.timeout.connect(_flush)
	add_child(_timer)

	# 拖小的时候内容（标题栏/状态行）会把面板顶回去，得允许它小过内容的最小尺寸
	clip_contents = true


# 写回矩形（父空间坐标；锚点全 0 时就是全局坐标）。
# 拖动与缩放都只改这个矩形，不去碰 anchor——anchor 一动 size 会跟着漂。
func _apply_rect(r: Rect2) -> void:
	# 先记目标尺寸再写 offset：写 offset 会同步触发 NOTIFICATION_RESIZED，
	# 守卫若还拿着旧尺寸会立刻把面板改回去（踩过，表现为拖动/缩放完全没反应）。
	_keep_size = r.size
	_rescaling = true
	offset_left = r.position.x
	offset_top = r.position.y
	offset_right = r.position.x + r.size.x
	offset_bottom = r.position.y + r.size.y
	_rescaling = false


# 把「想要的全局矩形」写回去：减掉父容器原点就是父空间坐标。
func _apply_global_rect(r: Rect2) -> void:
	_apply_rect(Rect2(r.position - _parent_global_rect().position, r.size))


func _parent_global_rect() -> Rect2:
	var p := get_parent()
	if p is Control:
		return (p as Control).get_global_rect()
	return get_viewport_rect()


func _panel_rect() -> Rect2:
	return Rect2(Vector2(offset_left, offset_top), Vector2(offset_right - offset_left, offset_bottom - offset_top))


# 面板是浮窗：尺寸只由自己的拖动决定。
# 父容器（或 content-fit 的摆法）会按内容最小尺寸把 size 顶大，那样缩不小说了算，
# 所以被顶小了就按记录的矩形写回去。
# 注意只纠正「比目标更小」的情况：外部真正在放大（换容器/窗口缩放）时以外部为准。
func _notification(what: int) -> void:
	if what == NOTIFICATION_RESIZED and _ready_done and not _rescaling:
		_enforce_size()
	if what == NOTIFICATION_RESIZED and _grip != null:
		# 把手是锚在右下角的固定尺寸控件，面板变化后要重画斜线
		_grip.queue_redraw()


func _enforce_size() -> void:
	if _keep_size.x <= 0.0 or _keep_size.y <= 0.0:
		# 外部摆位时尺寸可能还在排队，第一次拿到非零尺寸就当成基准记下来
		if size.x > 0.0 and size.y > 0.0:
			_keep_size = size
		return
	if is_equal_approx(size.x, _keep_size.x) and is_equal_approx(size.y, _keep_size.y):
		return
	# 只在「被内容顶小了」时纠正。size 更大时**不能**直接跟随外部：
	# 写 offset 之前容器会先按内容最小尺寸/旧布局把 size 推大一次，
	# 若跟着记下来，外部设的尺寸就会被永久吞掉（踩过：测试里设 300x220 变 1228x668，
	# 面板铺满整块视图，拖动/缩放全被误判）。真正的尺寸变化由 _apply_rect 自己记录。
	if size.x > _keep_size.x + 0.5 or size.y > _keep_size.y + 0.5:
		return
	_rescaling = true
	_apply_global_rect(Rect2(get_global_rect().position, _keep_size))
	_rescaling = false


# 它既可能被摆成「锚在右下」也可能被摆成「左上锚点」，两种都按实际 offset 算
func _parent_size() -> Vector2:
	var p := get_parent()
	if p is Control:
		return (p as Control).size
	return get_viewport_rect().size


# 内容实际占的最小尺寸（含内边距）：缩小到比它还小的话，容器会把面板顶回去，
# 所以这个值和 MIN_SIZE 一起构成缩放下限，保证拖出来的尺寸是能站住的。
func _effective_min_size() -> Vector2:
	var c := get_combined_minimum_size()
	return Vector2(maxf(MIN_SIZE.x, c.x), maxf(MIN_SIZE.y, c.y))


func _make_mono_font() -> SystemFont:
	var mono := SystemFont.new()
	mono.font_names = PackedStringArray(["Consolas", "Cascadia Mono", "DejaVu Sans Mono", "monospace"])
	return mono


# ==========================================================================
# 对外接口
# ==========================================================================
# 注入数据源：provider 返回 Array[SWBuildItemDefine]（全图建筑，导出器会自己筛电路元件）
func set_builds_provider(provider: Callable) -> void:
	_builds_provider = provider


# 电路变了：只是打个脏标记并重置防抖计时，不做任何重活
func mark_dirty() -> void:
	# 还没进树也允许记下脏标记：SWHudLayer 在装配时就可能先喊一声，
	# 那时防抖计时器还没建好，丢掉标记就永远等不到第一次导出。
	_pending = true
	if _timer != null:
		_timer.start(DEBOUNCE_SEC)


# 立刻导出。默认走后台作业（不卡主线程）；wait=true 时等它算完并当场写进代码框
# （测试与「复制前强制刷新」用）。
func refresh_now(wait: bool = false) -> String:
	_pending = false
	if _timer != null:
		_timer.stop()
	return _flush(wait)


func get_code() -> String:
	return _code.text if _code != null else ""


func get_status_text() -> String:
	return _status.text if _status != null else ""


# ==========================================================================
# 悬停定位（元件 → 代码行）
# ==========================================================================
# 高亮某个元件（网表 dev 号）对应的代码行，并把它滚到视野里。
# 内部一律按「行号」工作：同一栋建筑每次重新导出后行号都可能变。
func focus_dev(dev: int) -> void:
	if dev < 0:
		clear_focus()
		return
	if dev == _focus_dev and _focus_line >= 0:
		return
	_focus_dev = dev
	_want_focus_dev = dev
	_apply_focus()


# 取消高亮
func clear_focus() -> void:
	_want_focus_dev = -1
	if _focus_dev < 0 and _focus_line < 0:
		return
	_focus_dev = -1
	_drop_focus()


# 当前高亮的行号（-1 = 没有高亮）
func get_focus_line() -> int:
	return _focus_line


# 元件 dev → 代码行号（-1 = 这个元件在导出里没有自己的语句行）
# 行映射随产物一起从后台带回（见 _set_mode_text），这里只查表，不做任何计算。
# 汇编页没有「元件 → 行」的对应关系（是机器码，不是逐元件语句）。
func line_of_dev(dev: int) -> int:
	if dev < 0 or _mode != MODE_VERILOG:
		return -1
	return int(_line_by_dev.get(dev, -1))


# 框里这份代码是基于哪一批建筑导出的（悬停定位要按同一批建筑换算 dev 号）
func get_snapshot() -> Array:
	return _last_snapshot.duplicate()


func is_pending() -> bool:
	return _pending


func is_resizing() -> bool:
	return _resizing


func is_dragging() -> bool:
	return _dragging


# 是否开着全局指针兜底（拖动/缩放期间为 true）
func is_grabbing() -> bool:
	return _grabbing


# 面板当前的矩形（测试用）
func get_panel_rect() -> Rect2:
	return _panel_rect()


# ==========================================================================
# 内部
# ==========================================================================
# 电路快照变了：把两份视图都标脏，再让后台算当前这一份。
# **快照必须在主线程拍**：建筑表是主线程的数据，而且数组可能被别处原地修改，
# 所以先 duplicate 一份，线程里只读这份拷贝（不能再碰任何 Node）。
# 返回当前视图的文本（可能是上一轮的旧文本：异步路径不等结果）。
func _flush(wait: bool = false) -> String:
	if not _builds_provider.is_valid():
		_set_status("未接数据源")
		return _mode_text()
	_pending = false
	last_error = ""
	var raw = _builds_provider.call()
	var builds: Array = []
	if raw is Array:
		builds = (raw as Array).duplicate()
	# 留一份给悬停定位用：dev 号是相对这批建筑算的
	_last_snapshot = builds.duplicate()
	# 快照换了：两份视图都过期，行号映射也不能再用（元件可能已增删，旧行号不再可信）。
	# 代码文本先留着不动（不闪空），等后台结果回来再替换。
	_line_by_dev = {}
	_verilog_stale = true
	_asm_stale = true
	if wait:
		# 同步路径：测试与「必须马上有结果」的场合，只现算当前视图那一份。
		return _generate_now(builds, _mode)
	_submit_generate(builds, _mode)
	return _mode_text()


# 把一份活儿丢给后台作业。mode 跟着任务走（bind 在可调用对象上），
# 结果回来时才能知道它属于哪个视图——中途玩家可能又切了页。
func _submit_generate(builds: Array, mode: String) -> void:
	if _job == null:
		return
	# 换代重启：上一轮若还在跑，它会在下一个中止检查点发现代号变了、当场收工；
	# 这里**不等它**——等就把卡顿又搬回主线程了。
	_job.submit(builds, Callable(self, "_generate_in_worker").bind(mode))
	if _mode_text(mode).is_empty():
		# 框里没东西可顶的时候给个提示，否则玩家会以为面板坏了
		_set_status("正在生成…")


# 主线程同步生成（只给测试 / 「必须马上有结果」的场合用）
func _generate_now(builds: Array, mode: String) -> String:
	# 旧任务**只作废、不等**：它发现自己被顶掉会尽快退出，任务号由 _poll_job 回收。
	# 真要死等就又会卡主线程——删元件时就是卡在这里。
	if _job != null:
		_job.supersede()
	var payload: Dictionary = _generate(builds, mode, Callable())
	_accept_payload(payload)
	return str(payload.get("text", ""))


# 后台线程里跑：签名是 (builds, is_stale, mode)——mode 是 _submit_generate 用 bind()
# 追加在最后的。**不能碰 Node / 树 / 信号**，所以真正干活的全在 _generate 里。
func _generate_in_worker(builds: Array, is_stale: Callable, mode: String) -> Dictionary:
	return _generate(builds, mode, is_stale)


# 真正干活的地方：纯数据 → 产物字典。
#   mode：MODE_VERILOG / MODE_ASM
#   is_stale：中止回调（无效 = 不中止）。导出器每几十次循环问一次，
#             玩家改电路时这一轮就能当场停下，不用把整趟算完。
# 每次生成都**新建一个导出器**：同一个实例同时在两个线程里跑会把表达式图搅乱。
# 产物：{mode, text, lines}；lines 是 Verilog 的「dev → 行号」，汇编页为空。
func _generate(builds: Array, mode: String, is_stale: Callable) -> Dictionary:
	if mode == MODE_ASM:
		return {"mode": MODE_ASM, "text": _asm_text(builds, is_stale), "lines": {}}
	var em: RefCounted = EMITTER.new()
	em.set_abort_check(is_stale)
	var text: String = str(em.emit_builds(builds))
	# 被中止时导出器返回空串，这份结果按代号会被整个丢掉（见 sw_verilog_job），
	# 所以这里不用特殊处理；行号映射也跟着作废。
	return {"mode": MODE_VERILOG, "text": text, "lines": _dev_to_line(em.line_map())}


# 导出器给的是「行号 → dev」，面板要反查「dev → 行号」。
# 同一元件有多行（寄存器 always 体 + 接位语句）取最靠上那行。
static func _dev_to_line(by_line: Dictionary) -> Dictionary:
	var by_dev: Dictionary = {}
	for ln in by_line.keys():
		var d: int = int(by_line[ln])
		var l: int = int(ln)
		if not by_dev.has(d) or l < int(by_dev[d]):
			by_dev[d] = l
	return by_dev


# 每帧收一次后台结果（与 _process 里的悬停巡检共用这个 _process）。
# **绝不阻塞**：task 没跑完就先把号留着，下帧再探。
# 之前这里直接 wait_for_task_completion(id)，删元件时会卡到导出跑完——
# 用户反馈「删除元件的时候很卡，要等代码生成完毕才流畅」就是它。
func _poll_job() -> void:
	if _job == null:
		return
	# 先收号：槽位空出来时这里会把攒下的最新一次改动派出去
	_job.reap_if_done()
	if not _job.poll():
		return
	var payload: Dictionary = _job.result_payload()
	var err: String = str(payload.get("error", ""))
	if not err.is_empty():
		last_error = err
		_set_status("生成失败：" + err)
		return
	_accept_payload(payload)


# 把一份产物记进它所属视图的缓存；若正是当前视图，刷到代码框上。
# 产物里带 mode：结果落地前玩家可能已经切了页，不能一律当成 Verilog。
func _accept_payload(payload: Dictionary) -> void:
	var m: String = str(payload.get("mode", MODE_VERILOG))
	_set_mode_text(m, str(payload.get("text", "")), payload.get("lines", {}))


# 把一段生成结果记进它所属视图的缓存；若正是当前视图，刷到代码框上。
# lines 是「dev → 行号」，只有 Verilog 有；它与文本是同一批产物，同时换、同时清。
func _set_mode_text(m: String, text: String, lines: Dictionary = {}) -> void:
	_text_by_mode[m] = text
	if m == MODE_VERILOG:
		_line_by_dev = lines
		_verilog_stale = false
	else:
		_asm_stale = false
	if m != _mode:
		return
	if text.is_empty():
		# 理论上走不到（被中止的那一轮代号对不上、根本进不来），
		# 但真走到这里也不能把框刷成空白（面板硬约束③），只改状态行。
		_set_status("生成结果为空，等下一次改动")
		return
	var status: String = _summary_of(text) if m == MODE_VERILOG else _asm_status(text)
	_apply_text(text, status)


# 当前视图（或指定视图）缓存的文本
func _mode_text(m: String = "") -> String:
	return str(_text_by_mode.get(m if not m.is_empty() else _mode, ""))


# 把一段文本写进代码框（主线程）
func _apply_text(text: String, status: String = "") -> void:
	if text == _last_text:
		return
	_last_text = text
	if _code != null:
		# 保留滚动位置会让「复制」和新旧对照变得别扭，但每次重排到顶在拖线时更晕；
		# 折中：内容变了才重设，且只保留垂直滚动。
		# **注意**：给 TextEdit 赋 text 会把 scroll_vertical 打回 0，
		# 而面板是 0.5s 轮询刷新的——如果每次刷新都把用户滚到的位置冲掉，
		# 观感就是「滚轮滚不动文字」（用户实测反馈）。所以只在确实能恢复时恢复，
		# 并且用一个 frame 之后再设，避开 TextEdit 内部重排把值再改回去。
		var vscroll: int = _code.scroll_vertical
		_code.text = text
		_code.scroll_vertical = vscroll
		# 文本换了，高亮那行要重新贴到新内容上（行号可能整体挪了位置）
		_focus_line = -1
		if _focus_dev >= 0:
			_want_focus_dev = _focus_dev
	_set_status(status if not status.is_empty() else _summary_of(text))


# ---------------- 悬停定位的内部实现 ----------------
# 行号映射现在跟着产物一起从后台回来（_set_mode_text 里换），
# 悬停时只管查表：这里不再重算导出器。
# 以前这里为了拿行号，会在主线程把整份导出**再跑一遍**——鼠标划过一个元件就卡一下，
# 大电路上尤其明显。


# 把当前 _focus_dev 换算成行号并渲染高亮
func _apply_focus() -> void:
	if _code == null:
		return
	var line: int = line_of_dev(_focus_dev)
	if line < 0:
		# 这个元件没有自己的语句行（比如输入/输出接口：名字只在端口表里）。
		# 不去硬指到别的元件的行上，直接不高亮，免得指错。
		_drop_focus()
		return
	if line == _focus_line:
		return
	_focus_line = line
	_want_scroll_line = line
	_highlight_only(line)
	_code.queue_redraw()


# 只加高亮不滚屏（滚屏由 _process 里的更新处理，避免跟着鼠标抖）
func _highlight_only(line: int) -> void:
	for l in _highlighted:
		_code.set_line_background_color(l, Color(0, 0, 0, 0))
	_highlighted = PackedInt32Array()
	if line < 0 or line >= _code.get_line_count():
		return
	_code.set_line_background_color(line, FOCUS_COLOR)
	_highlighted.append(line)


# 清掉高亮
func _drop_focus() -> void:
	_focus_line = -1
	_want_scroll_line = -1
	if _code != null:
		_highlight_only(-1)
		_code.queue_redraw()


# 把某一行滚到视野正中附近
func _scroll_to_line(line: int) -> void:
	if _code == null or line < 0:
		return
	var total: int = _code.get_line_count()
	if line >= total:
		return
	var visible: int = _code.get_visible_line_count()
	# headless / 还没排版时拿不到可视行数，退而求其次用 10 行估一个窗口
	if visible <= 0:
		visible = mini(total, 10)
	# already in view: don't move it
	# 已经在视野里就别动它（否则悬停时画面会跟着跳）
	var first: int = _code.scroll_vertical
	if line >= first and line < first + visible:
		return
	_code.scroll_vertical = clampi(line - visible / 2, 0, maxi(0, total - visible))


# 面板自己滚代码。统一走这个函数，保证滚轮无论落在面板哪一块
# （标题栏、代码区边缘、底部状态行）行为都一样。
# clamp 到 [0, 最大滚动行]：TextEdit 对越界的 scroll_vertical 不会自动纠正。
func _scroll_code(lines: int) -> void:
	if _code == null:
		return
	# 底边：总行数减去一屏能显示的行数。
	# get_visible_line_count() 在 headless / 还没布局好时是 0，
	# 那时直接拿「最后一行」当底边，至少不会把用户卡在某个死位置上。
	var visible: int = _code.get_visible_line_count()
	var top: int = _code.get_line_count() - 1
	if visible > 0:
		top = maxi(0, top - visible + 1)
	var cur: int = _code.scroll_vertical + lines
	_code.scroll_vertical = clampi(cur, 0, maxi(0, top))


# 状态行显示导出器自己给的摘要（导出的最后一行）
func _summary_of(text: String) -> String:
	var lines := text.split("\n")
	for i in range(lines.size() - 1, -1, -1):
		var s: String = lines[i].strip_edges()
		if s.is_empty():
			continue
		if s.begins_with("//"):
			return s.substr(2).strip_edges()
		break
	return "已生成 %d 行" % lines.size()


func _set_status(s: String) -> void:
	if _status != null:
		_status.text = s


func _on_copy() -> void:
	if _code == null:
		return
	DisplayServer.clipboard_set(_code.text)
	_set_status("已复制 %d 行到剪贴板" % _code.text.split("\n").size())


# 折叠只收起代码区与状态行，标题栏留着，否则收起就再也点不开了
var _folded: bool = false

func _on_fold() -> void:
	_folded = not _folded
	if _code != null:
		_code.visible = not _folded
	if _status != null:
		_status.visible = not _folded
	if _grip != null:
		_grip.visible = not _folded
	# 展开时把默认尺寸恢复回来；收起时只按标题栏的高度留一条
	custom_minimum_size = MIN_SIZE if not _folded else Vector2(MIN_SIZE.x, 0)
	if not _folded:
		var r: Rect2 = _panel_rect()
		if r.size.y < MIN_SIZE.y:
			r.size = DEFAULT_SIZE
		_apply_rect(r)


# ==========================================================================
# 视图切换（Verilog ↔ JIT 机器码汇编）
# ==========================================================================
# 当前视图（MODE_VERILOG / MODE_ASM），测试用
func get_mode() -> String:
	return _mode


# 切换视图（也是标题栏按钮的回调）。公开是因为测试要能直接驱动它。
# 切页本身不重算：另一页的文本已在缓存里就直接顶上；缓存过期（在另一页期间
# 电路改过）才丢给后台算一份。**汇编也不再生主线程现编**——它和 Verilog 走同一份作业。
func toggle_mode() -> void:
	_mode = MODE_ASM if _mode == MODE_VERILOG else MODE_VERILOG
	_sync_mode_ui()
	if _mode == MODE_ASM:
		# 用上一次的电路快照，不重新向数据源要（数据源每 0.5s 巡检一次会自己标脏）
		if _last_snapshot.is_empty() and _builds_provider.is_valid():
			var raw = _builds_provider.call()
			if raw is Array:
				_last_snapshot = (raw as Array).duplicate()
		_apply_cached(MODE_ASM, "; 正在生成汇编…")
		if _asm_stale or _mode_text().is_empty():
			_submit_generate(_last_snapshot, MODE_ASM)
	else:
		_apply_cached(MODE_VERILOG, "// 正在生成 Verilog…")
		# 汇编页期间电路改过：走防抖，别拖线时每帧一导
		if _verilog_stale or _mode_text().is_empty():
			mark_dirty()


# 切页时把缓存顶上；缓存还是空的就先给一行占位文本（不能是空白框）
func _apply_cached(m: String, placeholder: String) -> void:
	var text: String = _mode_text()
	if text.is_empty():
		_apply_text(placeholder, "正在生成…")
	else:
		_apply_text(text)


# 标题 / 切换按钮的文本都要跟着模式走：按钮显示的是「点它会去哪一页」
func _sync_mode_ui() -> void:
	if _title != null:
		_title.text = "汇编" if _mode == MODE_ASM else "Verilog"
		_title.tooltip_text = _title_tip()
	if _mode_btn != null:
		_mode_btn.text = "Verilog" if _mode == MODE_ASM else "汇编"
		_mode_btn.tooltip_text = "切回 Verilog 代码（当前是汇编视图）" if _mode == MODE_ASM \
				else "切换到 JIT 机器码汇编（当前电路真正执行的 x64 指令）"


func _title_tip() -> String:
	var what: String = "JIT 机器码汇编（x64，当前电路真正在执行的指令）" if _mode == MODE_ASM else "Verilog 代码"
	return "%s（只读，改这里不会影响电路）\n标题栏拖动窗口 · 右下角拖动缩放 · Ctrl+滚轮调字号" % what


# 汇编视图的文本：builds → 网表 → gate 程序 → JIT 的 17 张表 → 机器码清单。
# 全程纯数据（不碰场景树），所以面板把它丢进后台作业跑（见 _generate），
# 大电路上不会再把界面卡住一瞬。
# 注意：
#   · SWCircuitJit 是 GDExtension 类，用 ClassDB 拿而不直接写类名——
#     没加载 gdext 的环境下直接引用会让整个面板脚本解析失败；
#   · 表的口径复用 SWJitRunner.jit_tables（生产子线程 JIT 用的同一份），
#     面板里看到的就是实际在跑的那段机器码；
#   · abort 在阶段之间问一次：改电路时旧的这轮能尽早收工。
#     JIT 编译那一段本身停不下来，但它只占一个工作线程，不卡主线程。
func _asm_text(builds: Array, abort: Callable = Callable()) -> String:
	if builds.is_empty():
		return "; 汇编为空：还没有电路（放下元件后这里会出现机器码）"
	if not ClassDB.class_exists("SWCircuitJit"):
		return "; 汇编不可用：SWCircuitJit 未注册（GDExtension 未加载）"
	if abort.is_valid() and bool(abort.call()):
		return ""
	var nl: SWNetlist = NETLIST_EXPORT.new().export_netlist(builds)
	if nl == null:
		return "; 汇编不可用：网表导出失败"
	if abort.is_valid() and bool(abort.call()):
		return ""
	var prog = GATE_COMPILER.new().compile_netlist(nl)
	if prog == null or int(prog.get("slot_count")) <= 0:
		return "; 汇编为空：电路里没有可编译的门"
	if abort.is_valid() and bool(abort.call()):
		return ""
	var jit = ClassDB.instantiate("SWCircuitJit")
	if jit == null:
		return "; 汇编不可用：SWCircuitJit 实例化失败"
	jit.set_asm_enabled(true)
	var err: int = int(jit.compile(JIT_RUNNER.jit_tables(prog)))
	if err != OK:
		var why: String = str(jit.get_errors()).strip_edges()
		if not why.is_empty():
			why = "\n; " + why.replace("\n", "\n; ")
		return "; 汇编编译失败（错误码 %d）%s" % [err, why]
	var text: String = str(jit.get_asm_listing())
	if text.strip_edges().is_empty():
		return "; 汇编为空：JIT 没有发射任何指令"
	return text


# 汇编视图的状态行：取头部第 2 行的统计（"; 代码 N 字节 · ..."）
func _asm_status(text: String) -> String:
	var lines := text.split("\n")
	for i in mini(lines.size(), 4):
		var s: String = lines[i].strip_edges()
		if s.begins_with(";") and s.contains("·"):
			return s.substr(1).strip_edges()
	return "汇编 %d 行" % lines.size()


# ==========================================================================
# 输入：拖动 / 缩放 / 把事件全吃掉
# ==========================================================================
# 所有落到面板上的输入都进这里。处理完不调 accept_event() 也没关系：
# Control._gui_input 收到事件时引擎已经标记为 handled，不会继续下传。
# 只有「谁都没接」的事件才会掉到 _unhandled_input（电路的快捷键在那里），
# 所以这里必须把面板范围内的键鼠全部拦下，而不是选择性处理。
#
# 注意「拖到面板外面」这件事：Control 的 _gui_input 只在鼠标位于控件内时才收得到事件，
# 所以一拖出界，运动事件就归别的控件了，拖动会卡住不动（用户实测过的现象）。
# 因此按下拖动/缩放后要开 _input 全局兜一层（见 _grab_pointer / _release_pointer）。
func _gui_input(event: InputEvent) -> void:
	# 键盘：面板不吃任何快捷键，但也不能让它漏给电路编辑器
	if event is InputEventKey or event is InputEventShortcut:
		accept_event()
		return

	var mb := event as InputEventMouseButton
	if mb != null:
		# 坐标一律换算成本控件的局部坐标：正式输入路径里已经是局部的，
		# 但直接塞事件（转发/测试）时是全局的，两种都要能认。
		var lp: Vector2 = _button_local(mb)
		_hover_panel = true
		if mb.button_index == MOUSE_BUTTON_LEFT:
			if mb.pressed:
				_press_in_code = _is_on_code(lp)
				_moved_since_press = 0.0
				if _is_on_grip_pos(lp):
					_begin_pointer_grab(true, _pointer_global(mb))
				elif _is_on_title(lp):
					_begin_pointer_grab(false, _pointer_global(mb))
			else:
				_end_pointer_grab()
			accept_event()
			return
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			# 滚轮在这里**一律只做两件事**：Ctrl+滚轮调字号 / 把事件拦下。
			# 滚动本身永远由 TextEdit 自己做（纵向滚动、Shift 横滚、平滑节奏都是
			# 它的原生行为）。用户原话：「请你不要乱改」。
			#
			# 顺序问题很关键：面板是 MOUSE_FILTER_STOP、代码框是 PASS，
			# 所以鼠标在代码区上滚时，事件顺序是
			#   TextEdit 先处理（滚动照常发生）→ 冒泡到这里。
			# 也就是说走到这儿时 TextEdit 已经滚过了，这里只要 accept_event()
			# 截住、不让它再往下传给电路视图即可——**绝不能在这里再滚一次**。
			#
			# 反过来，如果鼠标不在代码区（标题栏/边框），TextEdit 根本收不到事件，
			# 这里也什么都不做：跟任何文本编辑器一致，鼠标不在文本里滚轮不滚文字。
			if _is_zoom_modifier_held() and _is_on_code(_button_local(mb)):
				_zoom_font(1 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else -1)
			accept_event()
			return
		accept_event()
		return

	var mm := event as InputEventMouseMotion
	if mm != null:
		_hover_panel = true
		if _resizing or _dragging:
			# 同一个运动事件会先走 _gui_input、再走 _input（面板内时两条路都通），
			# 两边都推进位移的话面板会跑两倍距离——表现就是「位置不跟鼠标」。
			# 这里记下事件对象，_input 认出是同一个就跳过。
			_advance_pointer(mm)
			_motion_consumed = mm
		else:
			_update_cursor_at(_motion_local(mm))
		accept_event()
		return

	# 触摸屏/笔的拖动也一并吃掉
	accept_event()


# ==========================================================================
# 拖动 / 缩放：按「鼠标位移」驱动，而不是「鼠标绝对位置」
# ==========================================================================
# 为什么不直接用绝对位置：同一个事件里的 position 可能是窗口坐标，也可能是控件局部坐标
# （正式输入 vs 测试/转发），两者在某些布局下无法区分——面板铺满屏幕时，
# 窗口坐标 (54,50) 与局部坐标 (14,10)+(40,40) 完全重合，猜错就整个跳一下。
# 位移没这个问题：本地 delta 之外，我们用「上次位置 + 本帧收到的事件」推指针走到哪，
# 只要面板移动量 = 指针移动量，抓取点就恒定跟手，与坐标解释方式无关。
func _pointer_delta(e: InputEventMouse) -> Vector2:
	# 坐标系必须固定：_gui_input 给的 position 是**控件局部**坐标，
	# 而 _input 给的是**窗口**坐标，两者差一个面板原点。
	# 早先直接用 e.position 会把两种坐标混进同一个 _last_pointer 基线，
	# 于是每次「哪条路处理了」切换都会凭空多出一个面板原点的位移——
	# 表现正是「移动量是对的，但整体往右下固定偏一段，松手后鼠标不在抓取点上」。
	# 现在统一换算成窗口坐标，谁处理都一样。
	var p: Vector2 = _pointer_global(e)
	if _last_pointer_unset:
		# 刚按下：基线就是按下的位置，第一次运动才算位移
		_last_pointer = p
		_last_pointer_unset = false
		return Vector2.ZERO
	var d: Vector2 = p - _last_pointer
	_last_pointer = p
	return d


# 把任意鼠标事件的 position 换算成「窗口坐标」，与事件来自哪条路径无关。
# global_position 默认是 (0,0)，说明调用方只填了 position（测试/手工构造的事件）：
# 那时 _gui_input 的 position 是局部坐标，补上面板原点就是窗口坐标。
func _pointer_global(e: InputEventMouse) -> Vector2:
	if e.global_position != Vector2.ZERO:
		return e.global_position
	return e.position + get_global_rect().position


# 网络/平台可能不带 relative，那就用位置差；带了就用它（更可靠）
func _begin_pointer_grab(resizing: bool, press_pos: Vector2) -> void:
	_resizing = resizing
	_dragging = not resizing
	if _grabbing:
		_last_pointer = press_pos
		_last_pointer_unset = false
		return
	_grabbing = true
	# 位移基线 = 按下的那个点（同一个坐标系），第一次运动事件就能算出真实位移
	_last_pointer = press_pos
	_last_pointer_unset = false
	# 只开 _input 兜底，**不要**去改 Input.mouse_mode：
	# 捕获鼠标是为 3D FPS 视角设计的，一旦切到 CAPTURED，光标会被锁死在窗口中心、
	# 拖动直接失去意义（而且退出时若有异常回不到 VISIBLE，玩家鼠标就没了）。
	# 2D 里只要在 _input 里继续收运动事件就足够——鼠标出窗口时的位置由平台给出，
	# 出界后钳制规则会兜住。
	set_process_input(true)


func _end_pointer_grab() -> void:
	var was_moving: bool = _resizing or _dragging
	_resizing = false
	_dragging = false
	_last_pointer_unset = true
	if _grabbing:
		_grabbing = false
		set_process_input(false)
	# 在代码区按下、又没挪过：这一下算「点进代码框」，把焦点给它，
	# 否则只读代码框既不能滚轮滚屏也不能拖选（PASS 让面板先看到了事件）。
	if was_moving and _press_in_code and _moved_since_press < CLICK_SLOP:
		if _code != null:
			_code.grab_focus()
	_press_in_code = false
	_moved_since_press = 0.0


# 全局兜底：只在拖动/缩放期间工作。鼠标在面板外面时，_gui_input 收不到事件，这里接住。
func _input(event: InputEvent) -> void:
	if not (_resizing or _dragging):
		set_process_input(false)
		return
	var mb := event as InputEventMouseButton
	if mb != null and mb.button_index == MOUSE_BUTTON_LEFT and not mb.pressed:
		_end_pointer_grab()
		return
	var mm := event as InputEventMouseMotion
	if mm != null:
		# 同一个运动事件会先走 _gui_input、再走 _input（鼠标在面板内时两条路都通）。
		# 但有一种情况 _input 根本收不到该事件（面板内但被别的控件吃掉），
		# 那时 _gui_input 留下的标记会一直挂着，把出界后的第一条运动误吞掉。
		# 所以标记里带上事件本身，只认「同一个对象」。
		if _motion_consumed == mm:
			_motion_consumed = null
			get_viewport().set_input_as_handled()
			return
		_motion_consumed = null
		_advance_pointer(mm)
		get_viewport().set_input_as_handled()


func _apply_pointer(delta: Vector2) -> void:
	if _resizing:
		_do_resize_by(delta)
	elif _dragging:
		_do_drag_by(delta)


# 把事件换算成「本次位移」并应用
func _advance_pointer(e: InputEventMouse) -> void:
	var d: Vector2 = _pointer_delta(e)
	# 累计移动量：松开时用它区分「点一下」和「拖走了」（见 _end_pointer_grab）
	_moved_since_press += d.length()
	_apply_pointer(d)


# 缩放：入参是「本次鼠标位移」。只改右下角，左上角固定，
# 所以新尺寸 = 起始尺寸 + 位移。
func _do_resize_by(delta: Vector2) -> void:
	# 上限不看父容器大小：面板可能挂在 64x64 的占位节点下（测试、小组件预览），
	# 那样会把缩放钉死在最小值。真正越界由 _do_drag_by 的位置钳制兜住。
	var lo: Vector2 = _effective_min_size()
	var cur: Rect2 = _panel_rect()
	var new_size: Vector2 = Vector2(
		maxf(lo.x, cur.size.x + delta.x),
		maxf(lo.y, cur.size.y + delta.y)
	)
	# 右下角把手不动：左上角位置保持，只改宽高
	_apply_rect(Rect2(cur.position, new_size))


func _do_drag_by(delta: Vector2) -> void:
	var cur: Rect2 = _panel_rect()
	var target: Vector2 = cur.position + delta
	var parent: Vector2 = _parent_size()
	# 允许拖到面板一部分出界，但不能整块拖丢：
	# 水平方向至少留 40px 在父区域内，垂直方向不允许拖到上边界以上（标题栏要能点）。
	target.x = clampf(target.x, -cur.size.x + 40.0, maxf(0.0, parent.x - 40.0))
	target.y = clampf(target.y, 0.0, maxf(0.0, parent.y - 24.0))
	_apply_rect(Rect2(target, cur.size))


# 父容器在父空间里占的矩形（锚点全 0 时父空间原点就是父容器左上角）
func _parent_size_rect() -> Rect2:
	return Rect2(Vector2.ZERO, _parent_size())


# 每帧对一次真实鼠标位置。只在「刚才还在面板上、现在不在了」时复原形状，
# 免得和别的控件抢 mouse_default_cursor_shape（外层的设置要立刻生效）。
func _process(_delta: float) -> void:
	# 后台导出结果每帧收一次（极轻：两次原子读 + 一个 mutex）
	_poll_job()
	# 悬停定位：滚屏放在这里做，保证「代码刷到最新」之后才滚（见 _apply_focus）
	if _want_focus_dev >= 0:
		var d: int = _want_focus_dev
		_want_focus_dev = -1
		if d == _focus_dev:
			_apply_focus()
	if _want_scroll_line >= 0:
		var l: int = _want_scroll_line
		_want_scroll_line = -1
		_scroll_to_line(l)
	var inside: bool = get_global_rect().has_point(get_global_mouse_position())
	if inside == _hover_panel:
		return
	_hover_panel = inside
	if not inside:
		_hover_grip = false
		mouse_default_cursor_shape = CURSOR_ARROW
		if _grip != null:
			_grip.queue_redraw()


# 鼠标形状：右下角把手 → 斜向缩放；标题栏 → 抓手；其余 → 箭头。
# 这条反馈是「能不能拖」的唯一提示，所以进面板范围就要立刻变，不能等按下。
func _update_cursor_at(local: Vector2) -> void:
	var on_grip: bool = _is_on_grip_pos(local)
	if on_grip != _hover_grip:
		_hover_grip = on_grip
		if _grip != null:
			_grip.queue_redraw()
	if on_grip:
		mouse_default_cursor_shape = CURSOR_FDIAGSIZE
	elif _is_on_title(local):
		mouse_default_cursor_shape = CURSOR_DRAG
	else:
		mouse_default_cursor_shape = CURSOR_ARROW


# 右下角把手的三道斜线（跟随面板尺寸变化，Control 会自己重画）
func _draw_grip() -> void:
	if _grip == null or _folded:
		return
	var sz: Vector2 = _grip.size
	var col: Color = Color(1.0, 1.0, 1.0, 0.35 if not (_resizing or _hover_grip) else 0.85)
	var step: float = 5.0
	var i: int = 1
	while i <= 3:
		var d: float = float(i) * step
		if d < sz.x and d < sz.y:
			_grip.draw_line(Vector2(sz.x - d, sz.y - 2.0), Vector2(sz.x - 2.0, sz.y - d), col, 1.5)
		i += 1


# 代码区的 gui_input 信号。**不要在这里改滚动位置**：
# TextEdit 自己已经处理过这个事件（滚动、Shift 横滚都是它的原生行为），
# 我们再动一下就等于滚两次、或者把 Shift 横滚覆盖掉。
#
# 唯一要做的是「拦下不往下传」：TextEdit 的 _gui_input 处理完事件后并不会自动
# 标 handled，事件会继续冒到面板、再冒到背后的电路视图（缩放/平移地图）——
# 这正是用户最初反馈的「滚动文字的时候连界面也缩放」。
#
# 顺序很重要：这个信号是 TextEdit 的 gui_input **处理之后**才发出的，
# 所以在这里**绝对不要** set_input_as_handled()：它会立刻中止当前事件的
# 分发，而 TextEdit 的滚动动作就排在这个信号之后执行——实测直接喂 5 次滚轮
# 到代码框外层，scroll_vertical 从 15 掉回 0（文字完全不动）。
# 拦下不往下传改由面板 _gui_input 做：TextEdit 是 MOUSE_FILTER_PASS，
# 滚轮事件滚完照常冒泡到面板，那里 accept_event() 一样挡住后面的电路视图，
# 而且时机在 TextEdit 处理完滚动之后，不会把滚动一起打死。
func _on_code_gui_input(event: InputEvent) -> void:
	var mb := event as InputEventMouseButton
	if mb != null:
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP or mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			# Ctrl+滚轮：面板特有的调字号功能，其余情况一律让 TextEdit 说了算。
			# mb.pressed 也要判断——滚轮抬起事件单独来一次，滚动只该响应按下。
			if mb.pressed and _is_zoom_modifier_held():
				_zoom_font(1 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else -1)
			return
	if event is InputEventMouseMotion:
		_hover_panel = true
		_hover_grip = false
		mouse_default_cursor_shape = CURSOR_ARROW


# 鼠标是不是停在代码框里（按下时用来决定松开后要不要把焦点还给代码框）
func _is_on_code(local: Vector2) -> bool:
	if _code == null:
		return false
	var origin: Vector2 = _code.get_global_rect().position - get_global_rect().position
	return Rect2(origin, _code.size).has_point(local)


func _is_on_grip_pos(local: Vector2) -> bool:
	return local.x >= size.x - RESIZE_GRIP - RESIZE_SLOP \
		and local.y >= size.y - RESIZE_GRIP - RESIZE_SLOP


# 鼠标按钮事件的「面板局部坐标」。
# 按钮事件同时带 position（正式路径=局部）与 global_position（窗口坐标），
# 先用 global_position 判：它能落在面板的全局矩形里，就减偏移得到局部坐标；
# 否则退回 position 当局部坐标用（直接塞事件、global_position 没填的情况）。
# 踩过的坑：只靠 position 的数值范围猜坐标制不行——面板贴在 (40,40) 时，
# 全局点 (54,50) 与局部点 (54,50) 都对同一块面板成立，猜错了右下角把手
# 就永远命不中（鼠标放上去没光标、也拖不动）。
func _button_local(mb: InputEventMouseButton) -> Vector2:
	return _mouse_local(mb, mb.position)


# 运动事件同理（拖动/缩放本身走位移，这里只服务光标形状）
func _motion_local(mm: InputEventMouseMotion) -> Vector2:
	return _mouse_local(mm, mm.position)


func _mouse_local(e: InputEventMouse, fallback: Vector2) -> Vector2:
	var gr: Rect2 = get_global_rect()
	# 全局坐标解释优先：global_position 在正式输入里是准确的窗口坐标
	var gp: Vector2 = e.global_position
	if gr.has_point(gp):
		return gp - gr.position
	# 退回局部解释
	var p: Vector2 = e.position
	if p.x >= -1.0 and p.y >= -1.0 and p.x <= size.x + 1.0 and p.y <= size.y + 1.0:
		return p
	return fallback - gr.position


# 鼠标位置换算成「父空间坐标」（面板锚点全 0，父空间原点 = 父容器左上角）。
# 注意：拖动/缩放已改成位移驱动（_pointer_delta），不再依赖绝对坐标。
func _drag_global_of(e: InputEventMouse) -> Vector2:
	return e.position - _parent_global_rect().position


# 面板内容（VBox）在面板局部坐标里的左上角：= 面板样式的内边距
func _box_origin() -> Vector2:
	var sb: StyleBox = get_theme_stylebox("panel")
	if sb != null:
		return Vector2(sb.get_margin(SIDE_LEFT), sb.get_margin(SIDE_TOP))
	return Vector2.ZERO


# 缩放修饰键：Windows/Linux 是 Ctrl，macOS 上是 Cmd（Godot 里 Cmd 映射为 META）。
# 不读 Input.is_key_pressed(KEY_CTRL) 单键——那样 Ctrl+Shift 之类组合也会误触发。
func _is_zoom_modifier_held() -> bool:
	if OS.has_feature("macos"):
		return Input.is_key_pressed(KEY_META)
	return Input.is_key_pressed(KEY_CTRL)


func _zoom_font(step: int) -> void:
	if _code == null:
		return
	var fs: int = int(_code.get_theme_font_size("font_size"))
	fs = clampi(fs + step * 2, FONT_MIN, FONT_MAX)
	_code.add_theme_font_size_override("font_size", fs)
	if _status != null:
		_status.add_theme_font_size_override("font_size", maxi(9, fs - 1))


# 标题栏矩形（面板局部坐标）：标题栏是面板的第一行，从面板左上角起算
# 「内边距 + 标题行高度」。不用 title.global_position 反推——被容器压住时那个值不一定同步。
func _is_on_title(local: Vector2) -> bool:
	if _title == null:
		return false
	var w: float = maxf(_title.size.x, _title.get_combined_minimum_size().x)
	var h: float = _title.size.y if _title.size.y > 0.0 else _title.get_combined_minimum_size().y
	if w <= 0.0 or h <= 0.0:
		return false
	var top: float = _box_origin().y
	return local.y >= top and local.y <= top + h and local.x >= 0.0 and local.x <= size.x
