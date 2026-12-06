class_name SWSplitScene extends Node

# ==========================================================================
# 分屏调试壳：左机器人 / 右电路，两个场景同时在树里各跑各的系统
#
# 由机器人 HUD 的「修改电路」进入。壳做四件事：
#   1. 托管全局单例（渲染纹理 / 区块对象池）：两个子场景的 _init 都是幂等的，
#      这里先建好，两边直接复用；退出时也由这里统一清池
#   2. 手摆两个 SubViewportContainer 的位置（左右各半，中间 8px 分隔条可拖）
#   3. 时钟相位锁：机器人每拍的电平写到右侧 clk 口，两边同拍
#   4. 暂停 / 应用：右侧改了电路结构 → 左侧立刻停拍；点「应用到机器人」
#      → 导出同名 .swcir → 左侧按最新电路重绑 → 恢复节拍
#
# 不用 HSplitContainer：它的 min-size 语义会跟「左右各半」打架（子场景里
# 有大量自绘控件，min size 会把分隔条顶住），自己算矩形更好测也更好控
# ==========================================================================

#跨场景会话：读「电路结构改过没有」；分屏标记也在这里（子场景退出时据此不清池）
const SESSION := preload("res://data/session/sw_session.gd")
#机器人接口名的单一来源（detect_res_0..7 的取名与位序都在这里）
const ACTIONS := preload("res://entity/sw_robot_actions.gd")
const ROBOT_SCENE := preload("res://scene/robot/sw_robot_scene.tscn")
const LOGIC_SCENE := preload("res://scene/logic/sw_logic_scene.tscn")
const ROBOT_SCENE_PATH: String = "res://scene/robot/sw_robot_scene.tscn"
#把「编辑中的活电路」包成实体层认识的 bundle：分屏期间实体不再跑自己那份 .swcir
const LIVE_BUNDLE := preload("res://circuit/sim/sw_live_bundle.gd")

#分隔条宽度与左右比例下限/上限（拖到底也不会把某一侧挤没）
const HANDLE_WIDTH: float = 8.0
const MIN_RATIO: float = 0.2
const MAX_RATIO: float = 0.8
#顶栏：距半屏边缘留白 / 状态文字的理想宽度（放不下时按实际可用宽度收窄）
const BAR_MARGIN: float = 8.0
const STATUS_MIN_WIDTH: float = 220.0
#入场/退场动画时长：左机器人界面从全屏缩到左半屏，右电路界面从窗口右边缘滑入
const ANIM_SEC: float = 0.35

@onready var _pane_root: Control = $PaneRoot
@onready var _left_pane: SubViewportContainer = $PaneRoot/LeftPane
@onready var _left_view: SubViewport = $PaneRoot/LeftPane/LeftView
@onready var _handle: ColorRect = $PaneRoot/Handle
@onready var _right_pane: SubViewportContainer = $PaneRoot/RightPane
@onready var _right_view: SubViewport = $PaneRoot/RightPane/RightView
#顶栏：默认贴右半屏的右上角，右半屏放不下时退回左半屏右上角（详见 _place_topbar）
@onready var _bar: Control = $TopBar/Bar
@onready var _back_btn: Button = $TopBar/Bar/HBox/BackBtn
@onready var _status: Label = $TopBar/Bar/HBox/Status
@onready var _apply_btn: Button = $TopBar/Bar/HBox/ApplyBtn

#两个子场景实例（左机器人 / 右电路）
var left_scene: Node = null
var right_scene: Node = null
#左侧节拍器 / 右侧建筑层系统：相位锁与重绑都靠它们
var left_tick: Node = null
var right_build = null
#左侧实体系统：拿「时序图看的那台」机器人本拍的检测码
var left_entity_sys = null

#左半屏宽度（_layout 算好缓存给顶栏用）
var _pane_left_w: float = 0.0
#左侧宽度占比（0.2~0.8）
var ratio: float = 0.5
#左侧是否已因「电路结构改动」停拍
var _paused: bool = false
var _dragging: bool = false

# ===== 入场/退场动画 =====
# _intro 是布局进度：0 = 机器人界面占满全屏、电路界面整块停在窗口右边缘外；
# 1 = 左右各半（最终布局）。只插值三个矩形，不动子场景本身：
# 左视口尺寸随容器走（机器人界面重排，视口缩小到半屏），
# 右视口宽度固定、只平移（电路界面从右边缘滑入／滑出）
#测试可以设 0 直接到位（headless 里等 0.35s 等于白烧二十多帧）
var anim_sec: float = ANIM_SEC
var _intro: float = 1.0
var _anim: Tween = null
var _leaving: bool = false
#左侧场景是外面交过来的（HUD「修改电路」已把正在跑的机器人场景注入）：
#这种路径下不 instantiate 新的、也不 _ready 重来
var _adopted_left: bool = false
#左侧场景已经交还宿主（正常返回路径）：壳的 _exit_tree 不要再做收尾
var _vacated_left: bool = false

# ===== 右屏电路接管 =====
#右侧此刻开着的是哪台实体的电路（切电路 / 退出时据此还回原 bundle）
var _right_entity = null
#被接管的实体与其原 bundle：接管期间实体每一拍的输入输出都从右侧活电路取
var _adopted_entity = null
var _adopted_prev = null
var _adopted_prev_file: String = ""
#开关/按钮拨过（改的是电平不是结构）：退出/应用时要带上新电平导出，但不停拍
var _sources_dirty: bool = false

func _init() -> void:
	#渲染纹理单例必须先于任何烘焙/补丁创建一个（与两个子场景同口径）。
	#这里是分屏时唯一一次创建：子场景进来时 instance 已经不是空的，直接复用，
	#否则后建的那个会把单例换成自己的实例，先建那边所有材质的 uniform 全指到废纹理
	if SWSignalTexture.instance == null:
		SWStyleTexture.instance = SWStyleTexture.new()
		SWSignalTexture.instance = SWSignalTexture.create_backend()
		SWSignalTexture.instance.init()
	if SWLedColorTexture.instance == null:
		SWLedColorTexture.instance = SWLedColorTexture.new()
	#回调挂在自己身上而不是子场景：分屏期间由壳活着，它一退就是整个分屏结束。
	#（回调本身只做「遍历 MESH_GROUP 重设 uniform」，挂谁都一样，关键是别指向已释放的节点）
	var refresh_cb := _refresh_texture_uniforms
	SWStyleTexture._refresh_cb = refresh_cb
	SWSignalTexture._palette_refresh_cb = refresh_cb
	SWLedColorTexture._refresh_cb = refresh_cb
	#幂等：已预热就直接返回
	SWObjectPool.InitSWChunkDataObject()

#纹理扩容/调色板重建后刷新全部共享材质 uniform（遍历 MESH_GROUP）
func _refresh_texture_uniforms() -> void:
	if is_inside_tree():
		get_tree().call_group(SWAtlas.MESH_GROUP, "_resetShaderUniforms")

func _ready() -> void:
	#两个子场景同时在树里：告诉它们别在 _exit_tree 里清共享对象池
	SESSION.split_mode = true
	_left_pane.stretch = true
	_right_pane.stretch = true
	#两个子 viewport 都要开「内嵌子窗口」：Godot 的 tooltip 与下拉菜单本质是嵌入的 Window，
	#这个开关默认是 false，于是它们会按「独立 OS 窗口」去弹（位置按本半屏坐标算，
	#实际跑到窗口外面去了，看起来就是悬浮提示不显示）
	_left_view.gui_embed_subwindows = true
	_right_view.gui_embed_subwindows = true
	_handle.mouse_filter = Control.MOUSE_FILTER_STOP
	_handle.mouse_default_cursor_shape = Control.CURSOR_HSIZE
	_handle.gui_input.connect(_on_handle_gui_input)
	if _status != null:
		_status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if _back_btn != null:
		_back_btn.pressed.connect(_on_back_pressed)
	if _apply_btn != null:
		_apply_btn.pressed.connect(_on_apply_pressed)
	#合最小宽变了（字体就绪 / 状态文案长短变了）就重摆一次，否则顶栏会停在上一次的位置
	if _bar != null:
		_bar.minimum_size_changed.connect(_place_topbar)
	#窗口尺寸变了要重摆三个矩形（子场景的相机各自跟自己的 viewport 走）
	_pane_root.resized.connect(_layout)
	_spawn_scenes()
	#接管进来的机器人场景先按「左满屏」摆好，再滑到左右各半：
	#玩家看到的是界面展开，而不是整块场景重建后重新加载
	if _adopted_left:
		_intro = 0.0
	_layout()
	_wire_split()
	#「先点物品再点修改电路」这条路：HUD 已经把选中的那台记进会话，
	#这里立刻把右屏对着它 —— 拨开关才改得到选中的那台，不用回左屏再点一次
	_apply_pending_edit_target()
	_refresh_status()
	if _adopted_left:
		play_intro()

func _process(_delta: float) -> void:
	check_circuit_edited()

#把「进分屏前选中的那台」接过来（会话里记的是 uid）。返回真正接上的那台，没有就 null。
#右屏此刻已经是它绑的那条电路时 show_circuit 不会重载电路（不重置寄存器），
#只把这台接管过来 —— 这正是「一进来就对着它」要的效果。
#单独抽成方法：headless 用例可以先改会话再直接调，不用真点按钮
func _apply_pending_edit_target():
	var u: int = SESSION.take_pending_edit_uid()
	if u <= 0 or left_entity_sys == null:
		return null
	if not left_entity_sys.has_method("get_entity_by_uid"):
		return null
	var e = left_entity_sys.call("get_entity_by_uid", u)
	if e == null or not is_instance_valid(e):
		return null
	var f: String = str(e.get("circuit_file"))
	if f.is_empty():
		return null
	#它没被绑定面板/单击选中（分屏后左屏焦点不在它身上）：补一次选中，
	#否则左屏看不出「现在改的是哪台」，玩家还得再点一次才知道
	if left_entity_sys.has_method("get_selected"):
		if left_entity_sys.call("get_selected") != e and left_entity_sys.has_method("set_selected"):
			left_entity_sys.call("set_selected", e)
	show_circuit(f, e)
	return e

#右侧改了电路结构：左侧立刻停拍 + 顶栏提示 + 应用按钮可用。
#幂等：已经停过就不再动，恢复运行由「应用到机器人」负责。
#单独抽成方法是因为 headless 用例拿不到可靠的 _process 帧，直接调它就能验同一条链路
func check_circuit_edited() -> bool:
	if _paused or SESSION.edited_save.is_empty():
		return false
	_paused = true
	if left_tick != null:
		left_tick.call("pause")
	_refresh_status()
	return true

func _input(event: InputEvent) -> void:
	#分隔条拖动：按下收在 Handle 的 gui_input 里，移动/松手在这里处理。
	#不靠 gui_input 收移动是因为鼠标滑出 8px 宽的分隔条后那边就收不到事件了
	if not _dragging:
		return
	if event is InputEventMouseMotion:
		_drag_to_mouse()
		get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
		_dragging = false
		get_viewport().set_input_as_handled()

#region 布局
func _layout() -> void:
	if _pane_root == null:
		return
	var total: float = _pane_root.size.x
	var height: float = _pane_root.size.y
	var handle_w: float = maxf(0.0, minf(HANDLE_WIDTH, total))
	var final_left_w: float = clampf(total * ratio - handle_w * 0.5, 0.0, maxf(0.0, total - handle_w))
	var final_right_x: float = final_left_w + handle_w
	var final_right_w: float = maxf(0.0, total - final_right_x)
	#入场进度插值：起点时左侧占满全宽（与进分屏前的视口尺寸一致，画面不跳）、
	#右侧整块停在窗口右边缘外；k=1 就是平常的左右各半。
	#右侧宽度全程不变（只平移）：电路场景的布局不会跟着动画每帧重排
	var k: float = clampf(_intro, 0.0, 1.0)
	var left_w: float = lerpf(total, final_left_w, k)
	var right_x: float = lerpf(total, final_right_x, k)
	_set_rect(_left_pane, Rect2(0.0, 0.0, left_w, height))
	_set_rect(_handle, Rect2(left_w, 0.0, handle_w, height))
	_pane_left_w = left_w
	_set_rect(_right_pane, Rect2(right_x, 0.0, final_right_w, height))
	#顶栏在动画期间随左半屏右边界左移，同时淡入
	if _bar != null:
		_bar.modulate.a = k
	_place_topbar()

#入场：机器人界面从全屏缩到左半屏，电路界面从窗口右边缘滑进右半屏
func play_intro() -> void:
	if _anim != null:
		_anim.kill()
		_anim = null
	_set_intro(0.0)
	if anim_sec <= 0.0:
		_set_intro(1.0)
		return
	_anim = create_tween()
	_anim.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	_anim.tween_method(_set_intro, 0.0, 1.0, anim_sec)

#退场：反向播完再执行收尾（中途搬节点会黑一下，所以交给回调）
func _play_outro_then(cb: Callable) -> void:
	if _anim != null:
		_anim.kill()
		_anim = null
	if anim_sec <= 0.0:
		_set_intro(0.0)
		cb.call()
		return
	_anim = create_tween()
	_anim.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_IN)
	_anim.tween_method(_set_intro, _intro, 0.0, anim_sec)
	_anim.finished.connect(cb, CONNECT_ONE_SHOT)

func _set_intro(p: float) -> void:
	_intro = clampf(p, 0.0, 1.0)
	_layout()

#顶栏贴**右半屏**的右上角（用户口径 m07127：性能面板要 y 轴顶格，不能被顶栏挤下来）。
#右半屏左上角也有电路侧的性能面板，但它在分屏紧凑档下比左侧窄；顶栏从右边往左长，
#只要右半屏放得下就不与它重叠。放不下时（右半屏被拖得很窄）才退回左半屏右上角，
#并让左侧面板纵向下移让开那一条（见 _wire_split / _attach_right_scene 的 inset 分流）。
#宽度取子控件的合最小宽（Status 固定最小宽 + clip_text，长文案只会被截断）。
#坑：_ready 首帧子控件可能还没量过，直接读合最小宽会得到 0，随后引擎把 size 撑到最小宽——
#按默认 grow 方向向右撑就溢出到窗口外（看起来就是「没挪过去」）。所以先 reset_size 逼它量一次，
#tscn 里又把 grow_horizontal 设成 BEGIN：万一还是晚量到，也是向左长，右边保持贴右
func _place_topbar() -> void:
	if _bar == null:
		return
	_bar.reset_size()
	var total: float = _pane_root.size.x if _pane_root != null else 0.0
	var right_x: float = _right_pane.position.x if _right_pane != null else _pane_left_w
	var right_w: float = maxf(0.0, total - right_x)
	#右半屏放得下整条顶栏（含两侧留白）就贴它的右上角；否则退回左半屏右上角
	var fits_right: bool = right_w >= _bar.size.x + BAR_MARGIN * 2.0
	var pane_x: float = right_x if fits_right else 0.0
	var pane_w: float = right_w if fits_right else _pane_left_w
	#所在半屏被拖很窄时先让状态文字让位（clip_text 会截断），别把顶栏挤到另一半屏去
	if _status != null:
		var chrome: float = maxf(0.0, _bar.size.x - _status.get_combined_minimum_size().x)
		var avail: float = maxf(0.0, pane_w - BAR_MARGIN * 2.0)
		var want: float = clampf(avail - chrome, 0.0, STATUS_MIN_WIDTH)
		if not is_equal_approx(_status.custom_minimum_size.x, want):
			_status.custom_minimum_size.x = want
			_bar.reset_size()
	_bar.position = Vector2(maxf(pane_x, pane_x + pane_w - BAR_MARGIN - _bar.size.x), BAR_MARGIN)
	_sync_topbar_insets(fits_right)

#顶栏落在哪一半屏，那一半屏的面板才需要纵向下移让开它；另一半屏保持 y 轴顶格。
#表达式面板在左 HUD 右上角：顶栏在右半屏时它不再被压，恢复 12px 贴边。
func _sync_topbar_insets(bar_on_right: bool) -> void:
	var bar_h: float = (_bar.size.y if _bar != null else 0.0) + BAR_MARGIN
	var left_perf := left_scene.get_node_or_null("SWPerformanceMonitor") if left_scene != null else null
	if left_perf != null and left_perf.has_method("set_top_inset"):
		left_perf.call("set_top_inset", 0.0 if bar_on_right else bar_h)
	var right_perf := right_scene.get_node_or_null("SWPerformanceMonitor") if right_scene != null else null
	if right_perf != null and right_perf.has_method("set_top_inset"):
		right_perf.call("set_top_inset", bar_h if bar_on_right else 0.0)
	var left_hud = _hud_of(left_scene)
	if left_hud != null and left_hud.has_method("set_top_right_inset"):
		left_hud.call("set_top_right_inset", 0.0 if bar_on_right else bar_h)

func _set_rect(c: Control, r: Rect2) -> void:
	if c == null:
		return
	c.position = r.position
	c.size = r.size

func _on_handle_gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		_dragging = true
		_handle.accept_event()

func _drag_to_mouse() -> void:
	var total: float = _pane_root.size.x
	if total <= 1.0:
		return
	#拖分隔条一定是在动画结束后：进度拉满，否则拖完还会被入场插值拉回去
	_intro = 1.0
	#用控件自己的局部鼠标坐标：拖到窗口边缘外也能算对，不用去接窗口坐标变换
	var x: float = _pane_root.get_local_mouse_position().x
	ratio = clampf(x / total, MIN_RATIO, MAX_RATIO)
	_layout()
#endregion

#region 装配
func _spawn_scenes() -> void:
	#左侧：调用方可能已经把「正在跑的机器人场景」交过来（HUD「修改电路」走这条路：
	#不重载机器人界面，机器人/相机/区块/选中状态全部沿用）。
	#没有的话自己起一份（直接进分屏壳的兜底路径，测试也是这条）
	var robot_owned: bool = left_scene == null or not is_instance_valid(left_scene)
	if not robot_owned:
		_adopted_left = true
	else:
		left_scene = ROBOT_SCENE.instantiate()
	left_scene.name = "LeftRobotScene"
	#交付过来的实例目前还挂在别的父节点下：Godot 4 的 add_child 不会自动搬家，
	#必须先摘下来再挂（搬家会触发 _exit_tree，靠 SESSION.relocating_scene 区分于真退出）
	if not robot_owned:
		var old_parent: Node = left_scene.get_parent()
		if old_parent != null:
			old_parent.remove_child(left_scene)
	_left_view.add_child(left_scene)
	right_scene = LOGIC_SCENE.instantiate()
	right_scene.name = "RightLogicScene"
	_right_view.add_child(right_scene)

func _wire_split() -> void:
	#两边各留一份 HUD（工具栏/面板都还要用），只隐掉重复的场景切换入口
	_set_hud_split_mode(left_scene, true)
	left_tick = _scene_call(left_scene, "get_robot_tick")
	left_entity_sys = _scene_call(left_scene, "get_entity_system")
	_attach_right_scene()
	var left_perf := left_scene.get_node_or_null("SWPerformanceMonitor")
	if left_perf != null:
		# 左侧是机器人场景：带实体层，性能面板留下全部条目
		if left_perf.has_method("set_scene_kind"):
			left_perf.call("set_scene_kind", true)
	#顶栏落在哪一半屏由 _place_topbar 决定，inset 分流在那里统一做（_sync_topbar_insets）

#右屏换过实例/首次装配后统一接一遍：HUD 分屏模式、相位锁、开关电平信号、性能面板
func _attach_right_scene() -> void:
	if right_scene == null or not is_instance_valid(right_scene):
		return
	_set_hud_split_mode(right_scene, true)
	right_build = _scene_call(right_scene, "get_build_system")
	_wire_clock_phase()
	_wire_source_signal()
	#右侧是电路编辑器：性能面板留着、各自控制各自的场景，只把「实体层专有」的条目收起
	#（清空实体 / 实际刷新率这些在电路场景里没有意义）；clk 滑条按 m04891 第 2 条在分屏里收起
	#（电路半边由机器人节拍驱动，没有自己的 clk 可调），整屏打开时才显示。
	#仍然不能整块藏这个 CanvasLayer —— 跟随鼠标的建筑信息提示是它的子节点
	var perf := right_scene.get_node_or_null("SWPerformanceMonitor")
	if perf != null:
		#先声明归属：电路场景自己的 _ready 也会声明一次，这里再压一遍防止顺序竞争
		if perf.has_method("set_scene_kind"):
			perf.call("set_scene_kind", false)
		if perf.has_method("set_split_compact"):
			perf.call("set_split_compact", true)
		elif perf.has_method("set_split_mode"):
			perf.call("set_split_mode", true)
		elif perf is CanvasLayer:
			(perf as CanvasLayer).visible = false
	#顶栏 inset 由 _place_topbar/_sync_topbar_insets 按顶栏实际落在哪一半屏统一分流

func _scene_call(scene: Node, method: String):
	if scene == null or not scene.has_method(method):
		return null
	return scene.call(method)

func _hud_of(scene: Node):
	var mgr = scene.get("sw_layer_manager") if scene != null else null
	return mgr.get("hudLayer") if mgr != null else null

func _set_hud_split_mode(scene: Node, on: bool) -> void:
	var hud = _hud_of(scene)
	if hud != null and hud.has_method("set_split_mode"):
		hud.call("set_split_mode", on)

#时钟相位锁：右侧不再按挂钟自走（external_clock = true），clk 口电平与时钟元件
#全由机器人节拍写，两边就同拍
func _wire_clock_phase() -> void:
	if left_tick == null or right_build == null:
		return
	if not left_tick.has_signal("phase_changed"):
		return
	right_build.external_clock = true
	var cb := Callable(self, "_on_phase_changed")
	#字符串 connect：left_tick 的静态类型是 Node，它的自定义信号在静态检查下看不到
	if not left_tick.is_connected("phase_changed", cb):
		left_tick.connect("phase_changed", cb)

func _on_phase_changed(high: bool) -> void:
	if right_build == null:
		return
	#接管期间右屏由实体的 tick_fast 逐相位推进（sw_live_bundle 里自己调 step_clock_phase）：
	#壳再推一次就是同一相位算两遍 —— 这正是「开界面一个结果、关掉又一个」的来源
	if _adopted_entity != null:
		return
	#先把机器人本拍的输入镜到右侧同名输入接口，再推这一相位：
	#顺序反了的话数据位要等到下一个相位才进求值种子（灯会慢半拍）
	right_build.call("apply_input_levels", _collect_robot_inputs())
	#当场求值：步进时高/低两相位落在同一帧里，若等右侧自己的帧 tick 去消费，
	#它只来得及看到最后一次电平，上升沿那一拍就白跑了
	right_build.call("step_clock_phase", high)

#机器人正在观测的那台的输入口名 → 本拍电平。分屏右侧必须有同样的位，
#否则「左侧时序图看到高、右侧灯泡不亮」。
#名字按实体自己的输入口清单来（input_west_*、detect_res_* 都行），对不上再退回检测码
func _collect_robot_inputs() -> Dictionary:
	var out: Dictionary = {}
	var e = null
	if left_entity_sys != null and left_entity_sys.has_method("get_timing_entity"):
		e = left_entity_sys.call("get_timing_entity")
	if e == null:
		return out
	var b = e.get("bundle")
	if b != null and b.has_method("input_names"):
		var names: Array = b.call("input_names")
		if not names.is_empty():
			for nm in names:
				out[str(nm)] = int(b.call("input_level", str(nm)))
			return out
	if left_entity_sys.has_method("get_detect_code"):
		var code: int = int(left_entity_sys.call("get_detect_code", e))
		for port in ACTIONS.DETECT_COUNT:
			out[ACTIONS.res_name(port)] = (code >> ACTIONS.res_bit(port)) & 1
	return out

func _wire_source_signal() -> void:
	if right_build == null or not right_build.has_signal("source_state_changed"):
		return
	var cb := Callable(self, "_on_source_state_changed")
	if not right_build.is_connected("source_state_changed", cb):
		right_build.connect("source_state_changed", cb)

#开关/按钮拨了一下：变的是电平不是结构 —— 不停拍、也不打「电路已修改」标记。
#但要记一笔，导出时才会带上新电平（导出是按「结构改过」的标记决定导不导的）
func _on_source_state_changed() -> void:
	_sources_dirty = true
	_refresh_status()
	# 点的是哪一台就要改哪一台。以前优先用「被接管的那台」，可左屏能接管的只有少数几台
	#（批量台/没绑电路的不接管），于是选了台没被接管的物品时，开关改的是上一次接管的那台，
	#表现的却是「改了不生效、得再点一次物品」。现在以「左屏此刻选中的那台」为准
	var ent = _current_left_entity()
	if left_entity_sys == null or right_build == null or right_scene == null:
		return
	# 没有任何物品接着右屏这条电路：只改右屏（之后随存档导出），不碰左屏
	if ent == null or not is_instance_valid(ent):
		return
	# 右屏此刻开的不是它绑的那条电路（还没接管/切过电路）：先对齐再写回，
	# 否则会把 A 的开关位置记到 B 名下
	if _adopted_entity != ent and not _entity_follows_circuit():
		return
	# ① 写回**被选中的这台**：开关位置取自右屏（刚拨过，右屏是最新的），
	#    存进它自己的 live_state。批量台不接管，状态在组平面上按位存，只影响它自己
	if left_entity_sys.has_method("store_switch_levels"):
		left_entity_sys.call("store_switch_levels", ent, right_build.call("live_source_snapshot"))
	# ② 批量台（不接管）：把右屏的源电平落到它那一位上。
	#    被接管的那台跳过：它跑的就是右屏活电路，电平已经是新的，再灌一次反而多一拍
	#    （以前这里判的是 _adopted_entity 是否为空 —— 那样「选了别的台」就永远不灌，开关白拨）
	if (_adopted_entity == null or _adopted_entity != ent) \
			and left_entity_sys.has_method("apply_entity_live_state"):
		left_entity_sys.call("apply_entity_live_state", ent)
	# ③ 其余绑同一条电路的物品：重播**它们各自**的状态。
	#    以前这里是把右屏电平推给全体（于是改一台＝改全体），现在每台只认得自己的
	if not left_entity_sys.has_method("apply_live_sources"):
		return
	var cur: String = str(right_scene.call("get_current_circuit"))
	var file: String = cur.get_file().get_basename()
	if file.is_empty():
		return
	left_entity_sys.call("apply_live_sources", file)

#右屏这条电路现在该对着哪台物品：左屏此刻选中的那台优先，其次是被接管/刚点的那台。
#以前这里只认「被接管的那台」，可左屏能被接管的只有少数几台（批量台/没绑电路的不接管）；
#而「先点物品再点修改电路」这条路进门时谁都还没接管 —— 于是选中的物品没被记住，
#进分屏拨开关改的是那条电路的默认值，得回左屏再点一次才落到物品身上
func _current_left_entity():
	if left_entity_sys != null and left_entity_sys.has_method("get_selected"):
		var sel = left_entity_sys.call("get_selected")
		if sel != null and is_instance_valid(sel):
			return sel
	if _adopted_entity != null and is_instance_valid(_adopted_entity):
		return _adopted_entity
	if _right_entity != null and is_instance_valid(_right_entity):
		return _right_entity
	return null

#右屏此刻展示的电路，是不是「这台物品绑的那条」。
#是才能把右屏的开关位置写回它；不是就别写，免得把 A 的电平记到 B 名下
func _entity_follows_circuit() -> bool:
	if _right_entity == null or not is_instance_valid(_right_entity):
		return false
	if right_scene == null or not is_instance_valid(right_scene):
		return false
	var cur: String = str(right_scene.call("get_current_circuit"))
	if cur.is_empty():
		return false
	var want: String = str(_right_entity.get("circuit_file"))
	if want.is_empty():
		return false
	#右屏给的是路径，实体记的是文件名：两边都取 basename 再比
	return cur.get_file().get_basename() == want.get_file().get_basename()

func _flush_source_dirty() -> void:
	if not _sources_dirty:
		return
	_sources_dirty = false
	SESSION.mark_circuit_edited(SESSION.current_save_name)

#导出右屏当前结构（先把「拨过开关」折进标记），返回 .swcir 路径；没有可导的返回空串
func _export_current_circuit() -> String:
	if right_scene == null or not is_instance_valid(right_scene):
		return ""
	_flush_source_dirty()
	return str(right_scene.call("_export_edited_circuit"))
#endregion

#region 右屏电路接管
#机器人面板点某台 / 选中某台：右屏切到它绑的电路，并把这台的仿真源换成右侧活电路。
#返回是否真的换了电路（右屏已经是这条时返回 false，但仍会把这台接管过来）
func show_circuit(file_name: String, entity = null) -> bool:
	if right_scene == null or not is_instance_valid(right_scene):
		return false
	if file_name.is_empty():
		return false
	if str(right_scene.call("get_current_circuit")) == file_name:
		#已经是这条：不重载（重载会把电路状态清零），只把这台接管过来
		_right_entity = entity
		if entity != null and _adopted_entity != entity:
			_adopt_circuit(entity, file_name)
		elif entity == null:
			#没点具体某台（例如按文件名打开）：不接管谁，状态标记也清掉
			_release_adoption()
		return false
	var ok: bool = _swap_right(file_name, "")
	if ok:
		_right_entity = entity
		if entity != null:
			_adopt_circuit(entity, file_name)
		else:
			_release_adoption()
	return ok

#分屏里点「新建电路」：只把右半屏换成一张空白电路，左屏机器人原地不动
#（HUD 靠 has_method("show_blank_circuit") 找壳；没有这个方法它会退回去整体换场景）
func show_blank_circuit() -> bool:
	if right_scene == null or not is_instance_valid(right_scene):
		return false
	var nm: String = ""
	if left_scene != null and is_instance_valid(left_scene):
		var mgr = left_scene.get("sw_layer_manager")
		var hud = mgr.get("hudLayer") if mgr != null else null
		if hud != null and hud.has_method("next_circuit_name"):
			nm = str(hud.call("next_circuit_name"))
	if nm.is_empty():
		return false
	#右屏原来接着一台实体：换空白电路前先把它还回去，否则它指向一张马上要释放的场景
	_release_adoption()
	if not _swap_right("", nm):
		return false
	_right_entity = null
	_paused = false
	if left_tick != null:
		left_tick.call("resume")
	_refresh_status()
	if _status != null:
		_status.text = "新建电路：" + nm
	return true

#换右屏的电路：新建一个电路场景实例（旧的那份连状态一起扔掉），打开指定存档
func _swap_right(file_name: String, blank_name: String = "") -> bool:
	if _right_view == null:
		return false
	#换电路：旧那条的未保存结构改动直接丢弃（分屏是浏览用法），开关电平标记也清零
	SESSION.edited_save = ""
	_sources_dirty = false
	_release_adoption()
	_release_right()
	var scene: Node = LOGIC_SCENE.instantiate()
	scene.name = "RightLogicScene"
	_right_view.add_child(scene)
	var opened: bool = false
	if file_name.is_empty() and not blank_name.is_empty():
		scene.call("start_blank_circuit", blank_name)
		opened = true
	else:
		opened = bool(scene.call("open_circuit", file_name))
	if not opened:
		_right_view.remove_child(scene)
		scene.queue_free()
		return false
	right_scene = scene
	_attach_right_scene()
	return true

#放掉右屏场景（换电路 / 退出分屏）：先摘信号再释放，别让回调打到已经没的壳上
func _release_right() -> void:
	if right_build != null and right_build.has_signal("source_state_changed"):
		var cb := Callable(self, "_on_source_state_changed")
		if right_build.is_connected("source_state_changed", cb):
			right_build.disconnect("source_state_changed", cb)
	right_build = null
	if right_scene != null and is_instance_valid(right_scene):
		var p: Node = right_scene.get_parent()
		if p != null:
			p.remove_child(right_scene)
		right_scene.queue_free()
	right_scene = null
	_right_entity = null

#把这台实体的 bundle 换成右侧活电路的适配器：此后它每一拍的输入输出都从电路界面取，
#机器人界面的时序图也跟着读同一份（不再有两套仿真互相镜像）
func _adopt_circuit(entity, file_name: String) -> void:
	_release_adoption()
	if entity == null or not is_instance_valid(entity) or right_build == null:
		return
	#批量台（机器人）走的是另一套 bit 批处理接口，这里不接管
	if entity.get("batch_grp") != null:
		return
	var prev = entity.get("bundle")
	if prev == null or not prev.has_method("output_names"):
		return
	#进界面：先把**这台自己的**状态（开关电平 + 寄存器）采下来，再灌进右屏电路。
	#采集必须在 seed_circuit_regs 之前：那时实体还没被换成活电路
	var st: Dictionary = {}
	if left_entity_sys != null and left_entity_sys.has_method("collect_entity_live_state"):
		st = left_entity_sys.call("collect_entity_live_state", entity)
	#活电路没有那条电路源电平的独立通道（右屏开关就是源电平本身），
	#寄存器则必须先播种，否则右侧从读档值起算、一进去就跳变
	right_build.call("seed_circuit_regs", prev)
	#开关/按钮：右屏的建筑表按存档恢复，这里把「这台物品当初的开关位置」覆盖上去
	if not st.is_empty():
		_apply_entity_switches(right_build, st)
	_adopted_entity = entity
	_adopted_prev = prev
	_adopted_prev_file = str(entity.get("circuit_file"))
	entity.call("set_bundle", LIVE_BUNDLE.new(right_build), file_name)
	if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
		left_entity_sys.call("set_live_entity", entity)

# 把某台物品的开关/按钮电平写进右屏电路（进界面时用）。
# 源序号 → 建筑源的对应关系与 live_source_snapshot 同序（导出 input_slots 序），
# 所以按同一套遍历顺序对着写就行；-1（时钟/外部输入）不动
func _apply_entity_switches(builder, st: Dictionary) -> void:
	if builder == null or not builder.has_method("live_source_snapshot"):
		return
	var srcs: Array = st.get("src", [])
	var groups: Array = builder.call("live_source_snapshot")
	if groups.is_empty():
		return
	#多子电路（SWCircuitSet）时右屏只认第一条：与 live_reg_snapshot / seed 同口径
	var lv: PackedInt32Array = srcs[0] if not srcs.is_empty() else PackedInt32Array()
	if lv.is_empty():
		return
	builder.call("apply_switch_levels", lv)

#出界面：把活电路跑到此刻的寄存器状态交还给实体那份，然后换回原 bundle。
#不搬这一步，关掉电路界面后实体会从读档状态重新开始（用户看到的「关掉又是另一个结果」）
func _release_adoption() -> void:
	if _adopted_entity == null:
		return
	var e = _adopted_entity
	var prev = _adopted_prev
	var st: Dictionary = {}
	var have_st: bool = right_build != null
	if have_st:
		#先在**换回旧 bundle 之前**把活电路的状态采下来：开关位置取建筑表当前值，
		#寄存器取活电路跑到此刻的锁存。这两份就是这台物品以后的初始状态
		var srcs: PackedInt32Array = PackedInt32Array()
		if right_build.has_method("live_source_snapshot"):
			var groups: Array = right_build.call("live_source_snapshot")
			if not groups.is_empty():
				srcs = groups[0]
		if srcs.is_empty():
			have_st = false
		else:
			for i in srcs.size():
				srcs[i] = 1 if srcs[i] > 0 else (0 if srcs[i] == 0 else -1)
			var regs = PackedInt32Array()
			if right_build.has_method("live_reg_snapshot"):
				var live = right_build.call("live_reg_snapshot")
				if live is PackedInt32Array:
					regs = live
			st = {"src": [srcs], "regs": [regs]}
	if prev != null and right_build != null and right_build.has_method("live_reg_snapshot"):
		var live2 = right_build.call("live_reg_snapshot")
		if live2 is PackedInt32Array:
			var s2: PackedInt32Array = live2
			if not s2.is_empty() and prev.has_method("apply_reg_state"):
				prev.call("apply_reg_state", s2)
	if is_instance_valid(e) and prev != null:
		e.call("set_bundle", prev, _adopted_prev_file)
		if have_st:
			e.set("live_state", st)
			#立刻灌回这台自己的仿真：退出界面后开关位置/寄存器都对得上，
			#不再「关掉又是另一个结果」。批量台走单 bit 写，别的台不受影响
			if left_entity_sys != null and left_entity_sys.has_method("apply_entity_live_state"):
				left_entity_sys.call("apply_entity_live_state", e)
	_adopted_entity = null
	_adopted_prev = null
	_adopted_prev_file = ""
	if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
		left_entity_sys.call("set_live_entity", null)
#endregion

#region 暂停 / 应用 / 返回
func _refresh_status() -> void:
	if _apply_btn != null:
		_apply_btn.disabled = not _paused
	if _status == null:
		return
	if _paused:
		_status.text = "电路已修改，机器人已暂停"
	elif _sources_dirty:
		_status.text = "开关已切换，运行中"
	elif _adopted_entity != null:
		_status.text = "机器人跟随电路界面运行"
	else:
		_status.text = "两边同步运行中"

#「应用到机器人」：先存盘（默认名 = 打开电路时那个；没有就弹保存框），
#再按最新结构导出、重绑左侧实体、恢复节拍。存盘失败也继续走绑定：
#绑定用的是导出物，存档只是给绑定面板留一份可再编辑的建筑表
func _on_apply_pressed() -> void:
	if left_scene == null or right_scene == null:
		return
	var mgr = right_scene.get("sw_layer_manager")
	if mgr != null and mgr.has_method("prompt_save_circuit"):
		mgr.call("prompt_save_circuit", Callable(self, "_apply_after_save"))
	else:
		_apply_after_save("")

func _apply_after_save(_saved_name: String = "") -> void:
	if left_scene == null or right_scene == null:
		return
	#1) 把当前结构导出成同名 .swcir（空串 = 没有可导出的接口电路）
	var path: String = _export_current_circuit()
	if path.is_empty():
		if _status != null:
			_status.text = "没有可导出的接口电路"
		return
	#2) 按最新电路重绑左侧实体（.swcir 与存档同名，实体绑的就是这个名字）
	var bound: int = 0
	var sys = _scene_call(left_scene, "get_entity_system")
	if sys != null and sys.has_method("reload_circuit"):
		var file_name: String = path.get_file().get_basename()
		bound = int(sys.call("reload_circuit", file_name))
	#重绑会把实体换回「按 .swcir 编译的那份」，接管中的那台必须再接管回来，
	#否则界面上看的是活电路、机器人其实已经在跑另一份副本
	if _right_entity != null and is_instance_valid(_right_entity) and _adopted_entity != null:
		var keep = _right_entity
		var file_now: String = str(right_scene.call("get_current_circuit"))
		_adopt_circuit(keep, file_now)
	#3) 恢复节拍
	_paused = false
	if left_tick != null:
		left_tick.call("resume")
	_refresh_status()
	if _status != null:
		_status.text = "已应用：重绑 %d 台机器人" % bound

func _on_back_pressed() -> void:
	if _leaving or not is_inside_tree():
		return
	#这里**不要**清 SESSION.split_mode：两个子场景的 _exit_tree 还要靠它跳过清池，
	#等机器人场景交还出去、壳要退的时候再复位。
	#先播退场动画（机器人界面放大回全屏、电路界面滑出窗口右侧），再搬节点
	_leaving = true
	_play_outro_then(_vacate_left_scene)

#正常返回：把机器人场景原路交还宿主（不重建、不读存档），然后释放壳与右侧电路。
#动画播完之后才调它
func _vacate_left_scene() -> void:
	if left_scene == null or not is_instance_valid(left_scene):
		_release_adoption()
		_vacated_left = true
		SESSION.split_mode = false
		queue_free()
		return
	#0) 先解除接管：把活电路跑到的寄存器状态交还给实体那份。
	#必须在 reload_circuit 之前做：reload 会整批换掉实体的 bundle，那时再回写就没对象了
	_release_adoption()
	#1) 右边改了电路又直接返回：先按当前结构导出同名 .swcir，再让左侧按最新电路重绑。
	#原来是靠「重载机器人场景 → 读状态 → 重绑」补救的，现在不重载了就必须当场做，
	#否则机器人会拿着旧电路接着跑
	var path: String = _export_current_circuit()
	if not path.is_empty() and left_entity_sys != null and left_entity_sys.has_method("reload_circuit"):
		left_entity_sys.call("reload_circuit", path.get_file().get_basename())
	#2) 因为改电路被暂停过的话恢复运行
	if _paused and left_tick != null:
		left_tick.call("resume")
	_paused = false
	#3) 左侧 HUD/性能面板在进分屏时被改过（藏了场景切换入口、整体让开了顶栏那一条）：
	#机器人场景是原样留下来的，这些改动必须显式撤掉，否则回到全屏后按钮还是隐的
	_set_hud_split_mode(left_scene, false)
	var left_perf := left_scene.get_node_or_null("SWPerformanceMonitor")
	if left_perf != null and left_perf.has_method("set_top_inset"):
		left_perf.call("set_top_inset", 0.0)
	var right_perf := right_scene.get_node_or_null("SWPerformanceMonitor") if right_scene != null else null
	if right_perf != null and right_perf.has_method("set_top_inset"):
		right_perf.call("set_top_inset", 0.0)
	var left_hud = _hud_of(left_scene)
	if left_hud != null and left_hud.has_method("set_top_right_inset"):
		left_hud.call("set_top_right_inset", 0.0)
	#4) 交还机器人场景：只换父节点，实例不重建
	left_scene.call("return_from_split")
	_vacated_left = true
	#5) 机器人场景还活着、还在用共享对象池：这里不能清池
	SESSION.split_mode = false
	queue_free()

func _exit_tree() -> void:
	#正常返回路径：机器人场景已经交还宿主，收尾都在 _vacate_left_scene 做完了
	if _vacated_left:
		return
	#接管中的那台先还回自己的 bundle（非正常退出时也要还，否则它指向一个正在释放的右屏）
	_release_adoption()
	#退出顺序不要依赖引擎（父子的 _exit_tree 先后不一定）：这里先显式把两个子场景的
	#收尾跑完：存机器人状态 + 导出改过的电路。两只都是幂等的（导出会 get 走标记），
	#子场景自己的 _exit_tree 再跑一遍也是空转
	if left_scene != null and is_instance_valid(left_scene):
		left_scene.call("_save_scene_state")
	if right_scene != null and is_instance_valid(right_scene):
		right_scene.call("_export_edited_circuit")
	#子场景还没退的话，它们这时已经不需要共享单例了：先复位标记，
	#它们自己的 _exit_tree 再清池就是一次空转
	SESSION.split_mode = false
	SWObjectPool.ClearSWChunkDataObject()
#endregion
