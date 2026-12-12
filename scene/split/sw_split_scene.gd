class_name SWSplitScene extends Node

# ==========================================================================
# 分屏调试壳：左机器人 / 右电路，两个场景同时在树里各跑各的系统
#
# 由机器人 HUD 的「修改电路」进入。壳做四件事：
#   1. 托管全局单例（渲染纹理 / 区块对象池）：两个子场景的 _init 都是幂等的，
#      这里先建好，两边直接复用；退出时也由这里统一清池
#   2. 手摆两个 SubViewportContainer 的位置（左右各半，中间 8px 分隔条可拖）
#   3. 右屏 = 调试界面：有自己的调试刷新率（live_debug_hz），自动运行时按它自走，
#      左侧节拍只镜数据位；暂停后手动步进才按相位真推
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
#电路文件管理器：应用时按 .swcir 名字重绑、判断文件在不在
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")

#分隔条宽度与左右比例下限/上限（拖到底也不会把某一侧挤没）
const HANDLE_WIDTH: float = 8.0
const MIN_RATIO: float = 0.2
const MAX_RATIO: float = 0.8
#顶栏：距半屏边缘留白 / 状态文字的理想宽度（放不下时按实际可用宽度收窄）
const BAR_MARGIN: float = 8.0
const STATUS_MIN_WIDTH: float = 220.0
#入场/退场动画时长：左机器人界面从全屏缩到左半屏，右电路界面从窗口右边缘滑入
const ANIM_SEC: float = 0.35
#分屏右屏 = 调试界面：它有自己的调试刷新率（右侧性能面板的 clk 滑条读写这个值）。
#60Hz ≈ 一拍一帧。降频的意义：高 clk 的机器人电路用上千赫兹跑，右侧显示本来
#就跟不上子线程状态；调试时把右侧压到肉眼可读的频率，左侧节拍再快也不影响它。
const DEBUG_LIVE_HZ: float = 60.0
#联调观测频率档位（Hz）：与时序图共用 SESSION.timing_observe_hz。
#打开双屏默认进入观测：实际 clk 限到该频率以下，右侧跟着左侧这一拍真实运行。
const OBSERVE_HZ_CHOICES: Array = [60.0, 30.0, 10.0, 5.0, 1.0]
const OBSERVE_OWNER: String = "split"

@onready var _pane_root: Control = $PaneRoot
@onready var _left_pane: SubViewportContainer = $PaneRoot/LeftPane
@onready var _left_view: SubViewport = $PaneRoot/LeftPane/LeftView
@onready var _handle: ColorRect = $PaneRoot/Handle
@onready var _right_pane: SubViewportContainer = $PaneRoot/RightPane
@onready var _right_view: SubViewport = $PaneRoot/RightPane/RightView
#顶栏：默认贴右半屏的右上角，右半屏放不下时退回左半屏右上角（详见 _place_topbar）
@onready var _bar: Control = $TopBar/Bar
@onready var _hbox: HBoxContainer = $TopBar/Bar/HBox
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
#联调观测：打开双屏默认进入，实际 clk 限到 SESSION.timing_observe_hz 以下
var _observe_active: bool = false
var _observe_option: OptionButton = null
#上一次应用给节拍器的观测频率：外部（时序图下拉）改了共享值时在这里补一次
var _observe_applied_hz: float = 0.0
#进双屏前就挂着的「电路改过」标记：观测模式不继承它（否则一进来两边都停），
#先挪到这里，退出时若期间没有新的修改再放回去，保证返回时照常导出。
var _observe_inherited_edited: String = ""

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
#被接管的实体与其原 bundle：接管期间实体跑的是「右屏建筑表当场编译」的 bundle，
#退出时还回原 bundle（.swcir 编译的那份）
var _adopted_entity = null
var _adopted_prev = null
var _adopted_prev_file: String = ""
#接管那一刻这台物品自己的状态（开关电平 + 寄存器）：不保存返回时按它回滚
var _adopted_prev_state: Dictionary = {}
#接管那一刻的「电路改过」序号：返回时拿它和 SESSION.edited_serial 比，
#相等 = 这次分屏里结构没改过（原地续跑），不等 = 要回滚
var _adopt_edited_serial: int = 0
#已经同步过的结构修改序号：同一个序号只重编重绑一次
var _synced_edited_serial: int = 0
#本次分屏里被开关改过的每台物品的旧 live_state（uid -> 状态），不保存返回时回滚
var _rollback_states: Dictionary = {}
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
	#联调观测：打开双屏默认进入（跟时序图同一套限速口径），不是「悄悄停表」
	_build_observe_option()
	_enter_observe()
	#进分屏前的「结构改过」标记不在这里重编：它是进分屏之前那次修改留下的，
	#由 _observe_inherited_edited 兜着（期间没再改才作数），不能触发一次多余的重绑
	_synced_edited_serial = SESSION.edited_serial
	_refresh_status()
	if _adopted_left:
		play_intro()

func _process(_delta: float) -> void:
	#时序图那边可能改了共享观测频率：双屏开着时在这里跟上
	if _observe_active:
		_sync_observe_external_hz()
	check_circuit_edited()
	if right_build != null and bool(right_build.get("live_debug_mode")):
		#单步模式：左侧暂停 → 右屏也停自动推进（手动步进由 _on_phase_changed 推），
		#否则右屏子线程会继续跑、把单步推的那一拍马上顶掉
		right_build.set("live_debug_paused",
				left_tick != null and not bool(left_tick.call("is_running")))
		#分屏调试：数据位（detect_res_*）每帧镜一次。高 clk 时 phase_changed 每秒上万次，
		#挂在那上面镜输入会直接卡死；帧级与调试频率同节奏，下一帧 _live_frame_sync
		#用的就是最新电平。被接管的那台跑的是编译 bundle，不再替右屏写输入，
		#所以这里对「有没有接管」都要镜一遍，右屏显示才跟着左屏走。
		right_build.call("apply_input_levels", _collect_robot_inputs())
		#输出口反过来：右屏显示以**实体那套仿真**为准。右屏活电路和实体的编译 bundle
		#各算各的，不镜的话「时序图高、右侧 output_east_2 低」会一直存在
		var outs: Dictionary = _collect_entity_outputs()
		if outs.is_empty():
			right_build.call("clear_live_outputs")
		else:
			right_build.call("apply_output_levels", outs)

# ===== 联调观测 =====
# 打开双屏默认进入观测：左节拍限到 ≤60Hz（档位与时序图共用），右侧由这一拍驱动。
# 为什么不再让右屏自己按 live_debug_hz 自由跑：无 JIT 时那条兜底路径每帧只求值一次、
# 不翻 clk 沿，寄存器永远等不到上升沿；有 JIT 时又和左侧实体不同源，实体读到的输出
# 与右屏显示可能差几拍。观测模式把两边钉在同一拍上。

#顶栏观测频率下拉：插在「应用到机器人」前面，保持「返回 / 状态 / 观测 / 应用」的顺序
func _build_observe_option() -> void:
	if _hbox == null or _apply_btn == null:
		return
	_observe_option = OptionButton.new()
	_observe_option.name = "ObserveHz"
	_observe_option.custom_minimum_size = Vector2(96, 36)
	_observe_option.add_theme_font_size_override("font_size", 16)
	_observe_option.tooltip_text = "联调观测频率：实际 clk 限制在该频率以下；关闭双屏后恢复原速"
	for hz in OBSERVE_HZ_CHOICES:
		_observe_option.add_item("%dHz" % int(hz))
	_observe_option.selected = _observe_index()
	_observe_option.item_selected.connect(_on_observe_hz_selected)
	_hbox.add_child(_observe_option)
	_hbox.move_child(_observe_option, _apply_btn.get_index())

func _observe_index() -> int:
	for i in OBSERVE_HZ_CHOICES.size():
		if is_equal_approx(float(OBSERVE_HZ_CHOICES[i]), SESSION.timing_observe_hz):
			return i
	return 0

func _on_observe_hz_selected(idx: int) -> void:
	if idx < 0 or idx >= OBSERVE_HZ_CHOICES.size():
		return
	SESSION.timing_observe_hz = float(OBSERVE_HZ_CHOICES[idx])
	if _observe_active:
		_apply_observe_hz()
		_refresh_status()

#把共享观测频率落到左节拍 / 右屏调试频率上（重复调用幂等）
func _apply_observe_hz() -> void:
	_observe_applied_hz = SESSION.timing_observe_hz
	if left_tick != null and is_instance_valid(left_tick) and left_tick.has_method("set_observe_hz"):
		left_tick.call("set_observe_hz", _observe_applied_hz)
	if right_build != null and is_instance_valid(right_build):
		if right_build.has_method("set_live_debug_hz"):
			right_build.call("set_live_debug_hz", _observe_applied_hz)
		#右屏的推进者恒为它自己的观测节拍（_observe_clock_due）。不能按「有没有接管实体」
		#改回 entity_phase_drive：分屏里右屏是 live_debug_mode，_on_phase_changed 直接早退，
		#没人逐相位推它 —— 置 true 等于把右屏冻住。
		#（玩家看到的就是「观测 60Hz 还在跳，改成 1Hz 之后电路一动不动」：改档位会走到这里）
		right_build.set("entity_phase_drive", false)

#外部（时序图下拉）改了共享值：补应用一次并同步下拉显示
func _sync_observe_external_hz() -> void:
	if not is_equal_approx(_observe_applied_hz, SESSION.timing_observe_hz):
		_apply_observe_hz()
	if _observe_option != null:
		var idx: int = _observe_index()
		if _observe_option.selected != idx:
			_observe_option.selected = idx

func _enter_observe() -> void:
	if _observe_active:
		return
	_observe_active = true
	SESSION.observe_enter(OBSERVE_OWNER)
	#打开双屏默认联调运行：进双屏前的「电路改过 → 暂停」不继承，
	#否则玩家什么都没按，两边就一起停住了。期间再改结构仍按旧逻辑暂停。
	_observe_inherited_edited = SESSION.take_edited_save()
	#打开双屏默认两边都跑：不继承进双屏前的编辑暂停；
	#想看单步可以进来后再按暂停，而不是「一开就冻住」。
	_paused = false
	if left_tick != null and is_instance_valid(left_tick):
		left_tick.call("resume")
	_apply_observe_hz()
	if left_entity_sys != null and is_instance_valid(left_entity_sys) and left_entity_sys.has_method("set_observe_hold"):
		left_entity_sys.call("set_observe_hold", true)
	if right_build != null and is_instance_valid(right_build) and right_build.has_method("set_observe_mode"):
		right_build.call("set_observe_mode", true)
		#被接管的实体跑的是「右屏建筑表当场编译出的 bundle」，不是活电路适配器：
		#右屏不再按实体相位推进（那样会与左屏抢同一份电路状态），改为自己按调试频率走
		right_build.set("entity_phase_drive", false)

func _exit_observe() -> void:
	if not _observe_active:
		return
	_observe_active = false
	var last: bool = SESSION.observe_exit(OBSERVE_OWNER)
	#右屏是分屏自己的：无论时序图还在不在观测，壳一退都退出右屏观测
	if right_build != null and is_instance_valid(right_build):
		right_build.set("entity_phase_drive", false)
		if right_build.has_method("set_observe_mode"):
			right_build.call("set_observe_mode", false)
	#左屏只在最后一个观测者退出时恢复：时序图还开着时不能把它的限速退掉
	if last:
		if left_tick != null and is_instance_valid(left_tick) and left_tick.has_method("set_observe_hz"):
			left_tick.call("set_observe_hz", 0.0)
		if left_entity_sys != null and is_instance_valid(left_entity_sys) and left_entity_sys.has_method("set_observe_hold"):
			left_entity_sys.call("set_observe_hold", false)
	#把进双屏时挪走的「电路改过」标记放回去：期间没再改就照常导出；
	#期间改过则以新标记为准（更近的修改）
	if not _observe_inherited_edited.is_empty():
		if SESSION.edited_save.is_empty():
			SESSION.edited_save = _observe_inherited_edited
		_observe_inherited_edited = ""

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

#右侧改了电路结构：**不再停拍**。右屏建筑表当场在内存里编译成 bundle 换给选中物品，
#两边继续跑；点「应用到机器人」才把新结构导出 .swcir 并同步所有绑同一条电路的物品。
#幂等：同一个修改序号只重编重绑一次。
#单独抽成方法是因为 headless 用例拿不到可靠的 _process 帧，直接调它就能验同一条链路
func check_circuit_edited() -> bool:
	var dirty: bool = not SESSION.edited_save.is_empty()
	if dirty and SESSION.edited_serial != _synced_edited_serial:
		_synced_edited_serial = SESSION.edited_serial
		_resync_adopted()
		_refresh_status()
	return dirty


#结构改完立刻同步到选中物品：按右屏当前建筑表重编一份 bundle，换给被接管的那台，
#并把它此刻的开关/寄存器状态接着灌回去（改的是结构，状态不该被清零）。
#没接管任何台（选了批量机器人 / 只是浏览电路）时什么都不做，保存时才统一生效。
func _resync_adopted() -> void:
	if _adopted_entity == null or not is_instance_valid(_adopted_entity):
		return
	if right_build == null or not is_instance_valid(right_build):
		return
	var file_name: String = ""
	if right_scene != null and is_instance_valid(right_scene):
		file_name = str(right_scene.call("get_current_circuit")).get_file().get_basename()
	if file_name.is_empty():
		file_name = _adopted_prev_file
	var st: Dictionary = {}
	if left_entity_sys != null and left_entity_sys.has_method("collect_entity_live_state"):
		st = left_entity_sys.call("collect_entity_live_state", _adopted_entity)
	var b = right_build.call("compile_current_bundle", file_name)
	if b == null or left_entity_sys == null or not left_entity_sys.has_method("adopt_bundle"):
		return
	if not bool(left_entity_sys.call("adopt_bundle", _adopted_entity, b, file_name)):
		return
	if not st.is_empty():
		_adopted_entity.set("live_state", st)
		left_entity_sys.call("apply_entity_live_state", _adopted_entity)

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
#右半屏特例（电路界面）：顶栏默认贴右上角、性能面板在左上角，宽屏下两者左右分开，
#面板应当贴着上边缘显示（用户口径）；只有顶栏横向真的压到面板时才下移。
#表达式面板在 HUD 右上角，与顶栏同侧必重叠：顶栏在右半屏时右 HUD 下移，反之左 HUD 下移。
func _sync_topbar_insets(bar_on_right: bool) -> void:
	var bar_h: float = (_bar.size.y if _bar != null else 0.0) + BAR_MARGIN
	var left_perf := left_scene.get_node_or_null("SWPerformanceMonitor") if left_scene != null else null
	if left_perf != null and left_perf.has_method("set_top_inset"):
		left_perf.call("set_top_inset", 0.0 if bar_on_right else bar_h)
	var right_perf := right_scene.get_node_or_null("SWPerformanceMonitor") if right_scene != null else null
	if right_perf != null and right_perf.has_method("set_top_inset"):
		right_perf.call("set_top_inset", _perf_inset_for(right_perf, _right_pane, bar_h) if bar_on_right else 0.0)
	var left_hud = _hud_of(left_scene)
	if left_hud != null and left_hud.has_method("set_top_right_inset"):
		left_hud.call("set_top_right_inset", 0.0 if bar_on_right else bar_h)
	var right_hud = _hud_of(right_scene)
	if right_hud != null and right_hud.has_method("set_top_right_inset"):
		right_hud.call("set_top_right_inset", bar_h if bar_on_right else 0.0)


## 顶栏要压到面板才下移：比较顶栏左边缘与该半屏性能面板右边缘。
## 面板宽度从性能面板实时取；取不到时按「会压到」保守处理，保持原来的让开行为。
func _perf_inset_for(perf: Node, pane: Control, bar_h: float) -> float:
	if perf == null or pane == null or _bar == null:
		return bar_h
	if not perf.has_method("get_panel_width"):
		return bar_h
	var panel_w: float = float(perf.call("get_panel_width"))
	if panel_w <= 0.0:
		return 0.0
	var panel_right: float = pane.position.x + panel_w
	return bar_h if _bar.position.x < panel_right else 0.0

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
	if right_build != null:
		#右屏是调试界面：时序交给它自己的执行链（JIT 子线程按 live_debug_hz 连续跑 /
		#无 JIT 每帧一拍，见 SWBuildLayerSystem._live_frame_sync）。
		#左侧节拍再高也碰不到它 —— 高 clk 机器人电路用上千赫兹跑，右侧显示本来就跟不上
		right_build.set("live_debug_mode", true)
		#走 setter：带 clamp + set_jit_rate（子线程节拍立即生效），初始 60Hz 一拍一帧
		right_build.call("set_live_debug_hz", DEBUG_LIVE_HZ)
		#换右屏时观测模式要重新挂上：新实例默认没有停 JIT、也没有逐相位驱动标记
		if _observe_active:
			right_build.call("set_live_debug_hz", SESSION.timing_observe_hz)
			right_build.call("set_observe_mode", true)
			#右屏由自己的观测节拍推进（同 _apply_observe_hz 的说明），不交给实体相位
			right_build.set("entity_phase_drive", false)
	_wire_clock_phase()
	_wire_source_signal()
	#右侧是电路编辑器：性能面板留着、各自控制各自的场景，只把「实体层专有」的条目收起
	#（清空实体 / 实际刷新率这些在电路场景里没有意义）；clk 滑条在分屏里保留 ——
	#调试模式下它就是「调试刷新率」（读写 live_debug_hz），调低它让元件状态跟得上显示。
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

#时钟相位（调试模式）：右侧不开挂钟自走（external_clock = true）。
#自动运行时它按自己的调试频率推进（_live_frame_sync）；这里接的相位事件只服务
#「暂停后手动步进」——那时右屏子线程先停，再由主线程真推这一相位。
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
	#分屏调试：自动运行时右屏按自己的调试频率走（JIT 子线程 / 每帧一拍），
	#左侧节拍再高也不逐相位推它 —— 那正是「高 clk 开分屏卡死 + 两边走岔」的来源。
	#相位事件在这里只剩一个用途：左侧暂停时的**手动步进**（单步 / 逐相位键）。
	if bool(right_build.get("live_debug_mode")):
		if left_tick == null or bool(left_tick.call("is_running")):
			return
		#先镜数据位（暂停时帧级镜输入可能还没跑到），再停子线程按相位真推
		right_build.call("apply_input_levels", _collect_robot_inputs())
		#不跑两条状态：单步结果是确定的
		right_build.call("debug_step_phase", high)
		return
	#非调试模式（保底路径）：接管期间右屏由实体的 tick_fast 逐相位推进，
	#壳再推一次就是同一相位算两遍 —— 这正是「开界面一个结果、关掉又一个」的来源
	if _adopted_entity != null:
		return
	right_build.call("apply_input_levels", _collect_robot_inputs())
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

#机器人正在观测的那台的输出口名 → 当前电平（取自它自己的 bundle，也就是时序图的数据源）。
#右屏输出口据此显示：两边是两套仿真，同一个口可能各算各的，显示必须以实体为准
func _collect_entity_outputs() -> Dictionary:
	var out: Dictionary = {}
	var e = null
	if left_entity_sys != null and left_entity_sys.has_method("get_timing_entity"):
		e = left_entity_sys.call("get_timing_entity")
	if (e == null or not is_instance_valid(e)) and left_entity_sys != null \
			and left_entity_sys.has_method("get_selected"):
		e = left_entity_sys.call("get_selected")
	if e == null or not is_instance_valid(e):
		return out
	#批量台（≥ BATCH_MIN）的 bundle 是共享模板、从不 tick，直接读它永远是 0；
	#它们的电平原位在组平面里，这里不镜（右屏保持自己的求值结果）
	if e.get("batch_grp") != null:
		return out
	var b = e.get("bundle")
	if b == null or not b.has_method("output_names") or not b.has_method("output_level"):
		return out
	var names: Array = b.call("output_names")
	if names.is_empty():
		return out
	for nm in names:
		out[str(nm)] = int(b.call("output_level", str(nm)))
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
	#    存进它自己的 live_state。批量台不接管，状态在组平面上按位存，只影响它自己。
	#    先记一份旧状态：不保存返回时要按它回滚
	_record_rollback_state(ent)
	if left_entity_sys.has_method("store_switch_levels"):
		left_entity_sys.call("store_switch_levels", ent, right_build.call("live_source_snapshot"))
	# ② 把这台的源电平落到它自己的仿真上（接管中/批量台都要）。
	#    接管的那台现在跑的是编译 bundle，不再直接读右屏活电路，所以同样要灌一次
	if left_entity_sys.has_method("apply_entity_live_state"):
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

#记一份「拨开关之前」的物品状态（同一台只记第一次）。
#不保存返回时按它回滚：结构改动本来就不落到左屏，开关电平却会当场写进 live_state。
func _record_rollback_state(e) -> void:
	if e == null or not is_instance_valid(e):
		return
	var uid: int = int(e.get("uid"))
	if _rollback_states.has(uid):
		return
	var cur = e.get("live_state")
	if cur is Dictionary:
		_rollback_states[uid] = (cur as Dictionary).duplicate(true)
	else:
		_rollback_states[uid] = {}

#右屏这条电路现在该对着哪台物品：左屏此刻选中的那台优先，其次是被接管/刚点的那台。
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
	#换电路前先把上一台交还：释放时要读「右屏活电路当前值」，
	#必须在右屏切走之前读，否则会把新电路的状态写进上一台
	if entity != _adopted_entity:
		_release_adoption()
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

#把这台实体的 bundle 换成「右屏建筑表当场编译」的那份：与绑 .swcir 时**同一种仿真**，
#时序图逐拍一致；右屏只负责编辑与显示，不再作为这台实体每一拍的仿真源。
func _adopt_circuit(entity, file_name: String) -> void:
	_release_adoption()
	if entity == null or not is_instance_valid(entity) or right_build == null:
		return
	#批量机器人走的是另一套 bit 批处理接口，这里不接管
	if entity.get("batch_grp") != null:
		return
	var prev = entity.get("bundle")
	if prev == null or not prev.has_method("output_names"):
		return
	#进界面：先采下**这台自己的**状态（开关电平 + 寄存器）。
	#采集必须在换 bundle 之前：那时实体还带着它自己跑到此刻的值
	var st: Dictionary = {}
	if left_entity_sys != null and left_entity_sys.has_method("collect_entity_live_state"):
		st = left_entity_sys.call("collect_entity_live_state", entity)
	#右屏是给人看的编辑界面：寄存器播种 + 把开关位置覆盖上去，画面才与这台一致
	right_build.call("seed_circuit_regs", prev)
	if not st.is_empty():
		_apply_entity_switches(right_build, st)
	#当场编译：结构改了由 check_circuit_edited → _resync_adopted 重编重绑
	var compiled = right_build.call("compile_current_bundle", file_name)
	if compiled == null:
		return
	_adopted_entity = entity
	_adopted_prev = prev
	_adopted_prev_file = str(entity.get("circuit_file"))
	_adopted_prev_state = st.duplicate(true)
	_adopt_edited_serial = SESSION.edited_serial
	if left_entity_sys != null and left_entity_sys.has_method("adopt_bundle"):
		left_entity_sys.call("adopt_bundle", entity, compiled, file_name)
	#编译 bundle 不靠右屏逐相位驱动（那是活电路适配器的做法），右屏按自己的调试频率走
	right_build.set("entity_phase_drive", false)
	if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
		left_entity_sys.call("set_live_entity", entity)
	#把这台自己跑到此刻的状态灌进新 bundle：接管前后寄存器/开关值连续
	if not st.is_empty():
		entity.set("live_state", st)
		left_entity_sys.call("apply_entity_live_state", entity)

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

#出界面：换回原 bundle。
#discard=false（应用/换台）：把右屏活电路跑到此刻的寄存器/开关状态交还给实体；
#discard=true（不保存返回）：这次分屏里没改过东西就**原地续跑**（同一份仿真接着跑，
#返回值了行为不可能变）；改过才丢弃改动、按接管那一刻的状态还原。
func _release_adoption(discard: bool = false) -> void:
	#先撤掉右屏输出口镜像：交还实体后显示要回到右屏自己的求值结果，
	#不然会一直停在最后一帧镜进去的电平上
	if right_build != null and is_instance_valid(right_build) and right_build.has_method("clear_live_outputs"):
		right_build.call("clear_live_outputs")
	if _adopted_entity == null:
		return
	var e = _adopted_entity
	#没改过任何东西：别换回接管前那份 bundle，也别回灌接管那一刻的状态。
	#换回旧实例等于把电路倒回进分屏的瞬间，长周期信号会出现「分屏里在跳、返回后不跳」
	#（用户看到的 output_east_2 消失就是这个）。原地续跑时行为与时序天然一致。
	if discard and is_instance_valid(e) \
			and SESSION.edited_serial == _adopt_edited_serial and not _sources_dirty:
		#把此刻真值记到物品身上，之后读档/重载电路从这份接着跑
		if left_entity_sys != null and left_entity_sys.has_method("capture_entity_live_state"):
			left_entity_sys.call("capture_entity_live_state", e)
		_adopted_entity = null
		_adopted_prev = null
		_adopted_prev_file = ""
		_adopted_prev_state = {}
		if right_build != null and is_instance_valid(right_build):
			right_build.set("entity_phase_drive", false)
		if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
			left_entity_sys.call("set_live_entity", null)
		return
	var prev = _adopted_prev
	var st: Dictionary = {}
	if discard:
		st = _adopted_prev_state.duplicate(true)
	else:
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
		#只有「应用/换台」才把右屏活电路此刻的寄存器写回原 bundle；
		#discard（改过又不保存）必须严格按接管那一刻还原，不能被右屏当前值覆盖
		if not discard and prev != null and right_build != null and right_build.has_method("live_reg_snapshot"):
			var live2 = right_build.call("live_reg_snapshot")
			if live2 is PackedInt32Array:
				var s2: PackedInt32Array = live2
				if not s2.is_empty() and prev.has_method("apply_reg_state"):
					prev.call("apply_reg_state", s2)
	if is_instance_valid(e) and prev != null:
		# 换回旧 bundle 前先把当前适配器留住：它的接口清单缓存条目要在退场后丢掉
		#（缓存持有旧对象 → 不丢就是每次进分屏留一份世界）
		var cur_b = e.get("bundle")
		e.call("set_bundle", prev, _adopted_prev_file)
		SWRobotEntity.forget_iface_cache(cur_b)
		if not st.is_empty():
			e.set("live_state", st)
			#立刻灌回这台自己的仿真：退出界面后开关位置/寄存器都对得上，
			#不再「关掉又是另一个结果」。批量台走单 bit 写，别的台不受影响
			if left_entity_sys != null and left_entity_sys.has_method("apply_entity_live_state"):
				left_entity_sys.call("apply_entity_live_state", e)
	_adopted_entity = null
	_adopted_prev = null
	_adopted_prev_file = ""
	_adopted_prev_state = {}
	#交还实体后右屏回到自走/单步：不再按实体相位驱动
	if right_build != null and is_instance_valid(right_build):
		right_build.set("entity_phase_drive", false)
	if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
		left_entity_sys.call("set_live_entity", null)
#endregion

#region 暂停 / 应用 / 返回
func _refresh_status() -> void:
	var dirty: bool = not SESSION.edited_save.is_empty()
	if _apply_btn != null:
		#有未保存的改动（结构或开关电平）就可点：应用 = 保存并同步所有绑这条电路的物品
		_apply_btn.disabled = not dirty and not _sources_dirty
	if _status == null:
		return
	if dirty:
		_status.text = "电路已修改（运行中），点「应用到机器人」保存并同步"
	elif _sources_dirty:
		_status.text = "开关已切换（运行中），点「应用到机器人」保存"
	elif _observe_active:
		_status.text = "联调观测 · clk≤%dHz · 机器人跟随电路运行" % int(SESSION.timing_observe_hz)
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
	#1) 把当前结构导出成同名 .swcir。
	#注意：走「先存盘」这条路时 save_circuit_now 已经把 .swcir 导出并清掉标记了，
	#这里再导一次会拿到空串 —— 不能因此就当成「没有可导出的电路」提前返回，
	#否则左侧实体根本不会按新结构重绑（旧实现有活电路兜着才看不出来）
	var path: String = _export_current_circuit()
	var file_name: String = ""
	if not path.is_empty():
		file_name = path.get_file().get_basename()
	else:
		if not _saved_name.is_empty() and CIR_MANAGER.file_exists(_saved_name):
			file_name = _saved_name
		else:
			file_name = str(right_scene.call("get_current_circuit")).get_file().get_basename()
		if file_name.is_empty() or not CIR_MANAGER.file_exists(file_name):
			if _status != null:
				_status.text = "没有可导出的接口电路"
			return
	#2) 按最新电路重绑左侧实体（.swcir 与存档同名，实体绑的就是这个名字）
	var bound: int = 0
	var sys = _scene_call(left_scene, "get_entity_system")
	if sys != null and sys.has_method("reload_circuit"):
		bound = int(sys.call("reload_circuit", file_name))
	#重绑会把实体换回「按 .swcir 编译的那份」，接管中的那台必须再接管回来。
	#关键：先把旧的接管记录清掉，让 _adopt_circuit 把**刚重绑的新 bundle**记成新的 prev；
	#否则退出分屏时会被还原成编辑前那份（表现就是「保存了等于没保存」）
	if _right_entity != null and is_instance_valid(_right_entity) and _adopted_entity != null:
		var keep = _right_entity
		var file_now: String = str(right_scene.call("get_current_circuit")).get_file().get_basename()
		_adopted_entity = null
		_adopted_prev = null
		_adopted_prev_file = ""
		_adopted_prev_state = {}
		if left_entity_sys != null and left_entity_sys.has_method("set_live_entity"):
			left_entity_sys.call("set_live_entity", null)
		_adopt_circuit(keep, file_now)
	#保存后这次分屏里的改动已经落到文件：回滚记录与同步序号一并作废
	_rollback_states.clear()
	_synced_edited_serial = SESSION.edited_serial
	#3) 恢复节拍（现在改结构本身就不停拍，这里兜底手动暂停过的情况）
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

#不保存返回：把这次分屏里的改动全部丢弃。
#   - 什么都没改：原地续跑（不换 bundle、不回灌状态），返回后行为与时序完全连续
#   - 结构：接管的那台换回接管前的 bundle（右屏改的结构只活在内存里，本来就没写文件）
#   - 开关：按进分屏时的旧 live_state 还原到每台物品
#   - 标记：清掉 edited_save，右屏退出时不会自行导出 .swcir
func _discard_unsaved_edits() -> void:
	SESSION.edited_save = ""
	_observe_inherited_edited = ""
	#先交还接管（要看「这次有没有拨过开关」决定是原地续跑还是回滚），再清标记
	_release_adoption(true)
	_sources_dirty = false
	#开关电平的旧值还原（包含被接管的那台；上面已经还原一次，以旧快照为准）
	if left_entity_sys != null and left_entity_sys.has_method("get_entity_by_uid"):
		for uid in _rollback_states.keys():
			var e = left_entity_sys.call("get_entity_by_uid", int(uid))
			if e == null or not is_instance_valid(e):
				continue
			var old = _rollback_states[uid]
			if old is Dictionary:
				e.set("live_state", (old as Dictionary).duplicate(true))
				if left_entity_sys.has_method("apply_entity_live_state"):
					left_entity_sys.call("apply_entity_live_state", e)
	_rollback_states.clear()
	_synced_edited_serial = SESSION.edited_serial

#正常返回：把机器人场景原路交还宿主（不重建、不读存档），然后释放壳与右侧电路。
#动画播完之后才调它
func _vacate_left_scene() -> void:
	#先退出联调观测：恢复性能面板里的正式 clk，并把右屏从逐相位驱动摘掉
	_exit_observe()
	if left_scene == null or not is_instance_valid(left_scene):
		_release_adoption()
		_vacated_left = true
		SESSION.split_mode = false
		queue_free()
		return
	#0) 不保存返回 = 回滚：丢弃右屏这次的结构/开关改动，恢复接管前的电路与状态。
	#    **不导出 .swcir**（保存才导出）：先清 edited_save，右屏 _exit_tree 就不会再导一遍
	_discard_unsaved_edits()
	#1) 因为改电路被暂停过（旧逻辑/手动暂停）的话恢复运行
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
	#非正常退出也要退出观测：否则左侧节拍会一直停在 60Hz、IO runner 也交不回去
	_exit_observe()
	#非正常退出也不保存：接管中的那台换回原 bundle，未保存的改动一并丢弃
	_discard_unsaved_edits()
	#退出顺序不要依赖引擎（父子的 _exit_tree 先后不一定）：这里先显式把机器人子场景的
	#收尾跑完：存机器人状态。右屏**不导出**（不保存的改动按回滚处理）
	if left_scene != null and is_instance_valid(left_scene):
		left_scene.call("_save_scene_state")
	#子场景还没退的话，它们这时已经不需要共享单例了：先复位标记，
	#它们自己的 _exit_tree 再清池就是一次空转
	SESSION.split_mode = false
	SWObjectPool.ClearSWChunkDataObject()
#endregion
