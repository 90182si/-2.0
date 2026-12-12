class_name SWRobotScene extends Node

# ==========================================================================
# 机器人场景（默认主场景）
#
# 与 SWLogicScene 的关系：地板/相机/层装配完全一样，区别只有两点
#   1. 没有 SWBuildLayer（不放电路元件），换成一个 SWEntityLayer 画机器人
#   2. 多一个 SWRobotTick：按 250ms 一拍驱动所有机器人跑各自绑定的 .swcir 电路
#
#电路场景（sw_logic_scene.tscn）通过机器人 HUD 的「电路场景」按钮进入；
#「修改电路」会进分屏壳（sw_split_scene.tscn）：左右并排，本场景作为左侧实例。
#分屏时本场景与 SWLogicScene 同时活着，各自用自己的系统与相机。
# ==========================================================================

@onready var sw_camera_2d: SWCamera2D = $SWCamera2D
@onready var sw_layer_manager: SWLayerManager = $SWLayerManager
#节拍器按 Node 持有：新脚本的类名不在 headless 全局类缓存里，不能当类型标注用
@onready var sw_robot_tick: Node = $SWRobotTick
#跨场景会话：从电路场景回来时看电路结构是否被改过（决定先停节拍、按最新电路重绑）
const SESSION := preload("res://data/session/sw_session.gd")
#分屏壳（HUD「修改电路」进）：正常路径是把**本实例**交给它，不重新加载
const SPLIT_SCENE_PATH: String = "res://scene/split/sw_split_scene.tscn"
#机器人视野（缩放档+偏移）落盘处：切出/关游戏时写（_exit_tree），回来重载时恢复。
#与实体摆位存档分开：视野是相机的事，实体系统不该知道相机。
#
#为什么在调用时才拼路径：存档根依赖环境变量 DSH_TEST_SAVE_DIR（测试沙箱），
#写成 const 会把玩家真实存档路径固化进默认值，测试里设沙箱对它无效。
#实体摆位状态同理，见 SWEntityLayerSystem.STATE_FILE_NAME 处的说明。
const VIEW_STATE_FILE: String = "_robot_view.json"
#事件名枚举与载荷取值助手：场景根订阅实体层事件、下发命令时用
const EV := preload("res://core/event_bus/sw_event_names.gd")
const SWPayload := preload("res://core/event_bus/sw_payload.gd")
const SWCommandIds := preload("res://core/command/sw_command_ids.gd")
const SWCommandBase := preload("res://core/command/sw_command_base.gd")

var system_manager: SWSystemManager = null
var camera_system: SWCameraSystem = null
var render_system: SWRenderSystem = null

#引擎内核（事件总线 / 命令分发器 / 模块注册表）：子节点（如 SWRobotTick）靠
#"向上找 engine_kernel 属性"接入命令系统，所以它在场景根上必须叫这个名字
var engine_kernel: SWSceneKernel = null

#进分屏前的宿主节点 / 所在的分屏壳：退出时原路搬回去（不重新加载场景）
var _split_host: Node = null
var _split_shell: Node = null

#实体层系统（由 SWLayerManager 按图层名取出；线接在 _ready 里）
var entity_system = null

func _init() -> void:
	#跨场景单例（贴图 / 对象池）统一由 SWSceneParts 初始化：三处场景共用一份逻辑，
	#避免"谁先建谁负责"的时序约定散落在各个场景里
	SWSceneParts.ensure_singletons(Callable(self, "_refresh_texture_uniforms"))
	system_manager = SWSystemManager.new()
	camera_system = SWCameraSystem.new()
	render_system = SWRenderSystem.new()

#纹理扩容/调色板重建后刷新全部共享材质 uniform（遍历 MESH_GROUP）
func _refresh_texture_uniforms() -> void:
	if is_inside_tree():
		get_tree().call_group(SWAtlas.MESH_GROUP, "_resetShaderUniforms")

func _ready() -> void:
	camera_system.enable = true
	camera_system.attach_camera(sw_camera_2d)
	system_manager.add_system(camera_system)
	for layer in sw_layer_manager.layers:
		sw_camera_2d.addLayerNotify(layer)
	system_manager.start()
	#引擎内核：事件总线/命令分发器/模块注册表。实体层连线要在内核就绪之后，
	#这样实体层模块注册的命令一条都不会落到"无处理器"分支
	_boot_engine_kernel()
	#SWLayerManager._ready 先把系统装好，这里才能取到实体层系统并连线
	_wire_entity_layer()
	#去电路场景改完电路回来时，机器人得还在原地（切出时存在 _robot_scene.json）
	_restore_scene_state()
	#延后一帧再初始化视野，避免窗口尺寸/相机尚未稳定导致首帧加载不完整
	call_deferred("_init_camera_view")

## 装配引擎内核：建总线/分发器/注册表，并把本场景的业务模块注册进去后统一启动。
## 为什么内核在场景里而不做 autoload：分屏时左场景会被搬进 SubViewport 反复进出树，
## autoload 的生命周期与场景不一致；放在场景里则"场景活多久，内核活多久"，
## 卸载即停模块，不会留下僵尸订阅。
func _boot_engine_kernel() -> void:
	engine_kernel = SWSceneParts.ensure_kernel(self)
	if engine_kernel == null:
		push_error("[RobotScene] 引擎内核不可用：命令系统与事件总线将全部失效")
		return
	engine_kernel.setup()
	#system_manager 交给内核统一 clear，避免场景与内核两边各管一份
	engine_kernel.system_manager = system_manager
	#装配层建好的业务模块（手持层）先注册再启动
	if sw_layer_manager != null:
		sw_layer_manager.register_modules_to(engine_kernel)
	#业务模块由各自节点在 _ready 里注册（见 SWRobotTick._register_to_engine），
	#顺序无关：注册表 start_all() 会遍历全部已注册模块，晚注册的模块单独 start 即可
	engine_kernel.start()

func _wire_entity_layer() -> void:
	entity_system = sw_layer_manager.get_layer_system("SWEntityLayer")
	if entity_system == null:
		push_warning("[RobotScene] 没找到实体层系统：机器人放置与节拍不可用")
		return
	# 数据链物品（LED/MCU）整拍走 C++（SWBeatGlue）：一个相位只跨一次语言，
	# 写 clk / 组求值 / 读输出 / 推 led_in / 方向链 / 脏台补算全在原生侧完成。
	# 不打开的话每相位要对每台逐次走 GDScript（写 clk、读 data_out、比 led_in），
	# 几十台 MCU+上百颗 LED 时这份记账就是掉帧的主因。
	# 前提（全部是批量 IO 台 + 方向链收发双方都是批量台）不满足时 _io_beat_full
	# 会整相位回退逐台路径，绝不混跑；语义由 test_beat_full 逐拍对拍把关
	# （小链 / 88 台多字 / 双组 / 半途回退 / 增删实体）。
	entity_system.io_beat_full_enabled = true
	# P7：数据链整条链交给后台 runner（SWBeatRunner）**一直跑**：
	# 子线程自己发 clk、求值、推方向链 / p3 推格，主线程每帧只读一次快照
	# （颜色 / data_out / _lvl 差额）。P6 整拍保留作回退（非批量台 / 建表失败）。
	# headless（GUT / 探针）不开：那里没有帧循环，测试又需要「step 一次就推一拍」
	# 的确定性；runner 自身由 test_beat_runner 用 step_sync 逐拍对拍。
	if DisplayServer.get_name() != "headless":
		entity_system.io_beat_runner_enabled = true
	var hold_system: SWHoldLayerSystem = sw_layer_manager.holdSystem
	if hold_system != null:
		#框选机器人交给实体层：手持层那套框选选的是建筑（本场景没有 build system）。
		#不关的话 Ctrl+左键拖会同时出现两圈矩形，Ctrl+右键拖还会落到擦除分支去删机器人
		hold_system.rect_select_enabled = false
		#复制/粘贴：还原出的模板要装进手持预览，所以实体系统还留着这个引用
		#（单向：实体层 -> 手持层，反向没有）
		entity_system.hold_system = hold_system
	#⚠ 这里**不再直连** hold_system 的信号：
	#  hold_idle_builds / hold_remove_builds / hold_cleared 已经由 SWHoldModule 转成
	#  ENTITY_PLACE_REQUESTED / ENTITY_REMOVE_REQUESTED / ENTITY_HOLD_CLEARED 上总线，
	#  由 SWEntityModule 订阅执行。再直连一次就是**双重投递**（放一个机器人出来两个）。
	#  "手持非空时不许框选"那个闸门也改成由命令 ENTITY_SET_BOX_SELECT_GATE 下发，
	#  见下面 _sync_box_select_gate()。
	if sw_robot_tick != null:
		sw_robot_tick.call("bind_entity_system", entity_system)
	_wire_bind_panel()
	_wire_timing_panel()
	_wire_box_select_gate()
	_sync_box_select_gate()


#手持非空 -> 禁止实体层框选。原来是直接塞 Callable(hold_system,"is_hold_empty")，
#现在改成"监听手持工具变化事件 + 下发一条命令"，实体层不必认识手持层。
#注意只在**状态翻转时**下发（比较 last），否则每次鼠标移动都会排一条命令进队列。
var _last_gate_open: int = -1

## 【为什么要带一个可选形参】本函数既是普通方法（_ready 里直调），
## 又是 SWEventBus 的订阅回调。总线在 emit 时统一用 `callable.callv([payload])`
## 投递，**总是带 1 个实参**；若这里声明成无参函数，事件路径会因"实参过多"失败，
## 而且 GDScript 对 Callable 调用失败不会中断其他逻辑，症状就是"订阅挂了但没声音"。
## 用 `_payload = null` 一个形参同时满足两种调用方式。
func _sync_box_select_gate(_payload: Variant = null) -> void:
	var kernel := engine_kernel
	if kernel == null:
		return
	#⚠ 用 get_dispatcher()/get_event_bus() 而不是读字段：引导器把总线与分发器
	#   藏在私有字段里，只对外给访问器。直接 .bootstrap.event_bus 会抛
	#   "Invalid access to property or key 'event_bus'"——而且是在 _ready 里抛，
	#   整条连线会中断，症状看起来像"模块没接上"，容易误判。
	var disp: SWCommandDispatcher = kernel.get_dispatcher()
	if disp == null:
		return
	var hold: SWHoldLayerSystem = sw_layer_manager.holdSystem
	#没有手持层（理论上不会）时闸门恒开：能框选总比不能框选好。
	var open := 1
	if hold != null:
		open = 1 if bool(hold.call("is_hold_empty")) else 0
	if open == _last_gate_open:
		return
	_last_gate_open = open
	#命令必须包成对象再下发：分发器签名是 dispatch(command: SWCommand, args)。
	#SWCommandBase 正是为这种「转调既有方法」的入口准备的通用命令对象。
	var cmd := SWCommandBase.new(SWCommandIds.ENTITY_SET_BOX_SELECT_GATE,
			"设置实体层框选闸门", { "enabled": open == 1 })
	disp.dispatch(cmd)


## 订阅「手持层工具变化」类事件，一有变化就重算框选闸门。
##
## 【为什么必须订阅、不能只在 _ready 里算一次】
##   老实现是把 `Callable(hold_system, "is_hold_empty")` 直接塞进实体层，实体层每次
##   判定框选时**实时**回问手持层，所以永远是最新状态。改成命令式以后，闸门成了
##   实体层里的一个布尔量，只在 `_sync_box_select_gate()` 被调用时更新——若没人
##   再调它，玩家选完工具闸门仍停在"开"，Ctrl+左键照样起框选，与"手持工具时那一笔
##   留给放置"的规则冲突。
##   这里订阅 HOLD_TOOL_CHANGED / HOLD_CLEARED / ENTITY_HOLD_CLEARED（工具被选中、
##   被 ESC 取消、落子后被清空），覆盖「手持从空变非空」「从非空变空」两个方向。
##   仍是事件驱动：场景根不认识手持层内部，只读它公开的 is_hold_empty()。
func _wire_box_select_gate() -> void:
	var kernel := engine_kernel
	if kernel == null:
		return
	var bus := kernel.get_event_bus()
	if bus == null:
		return
	for topic: StringName in [EV.HOLD_TOOL_CHANGED,
			EV.HOLD_CLEARED, EV.ENTITY_HOLD_CLEARED]:
		_gate_handles.append(bus.on(topic, Callable(self, "_sync_box_select_gate")))


#框选闸门的事件订阅句柄（_exit_tree 里统一退订）
var _gate_handles: Array = []

#单击机器人 -> HUD 电路绑定面板；面板选中文件 -> 回来绑到这台机器人。
#Ctrl+框选 -> 同一个面板，但对着整批台：选一项就整批绑上。
#场景根**不再直连实体系统的选中信号**：实体层模块已经把
#entity_selected/selection_cleared/selection_multi_changed 翻成
#ENTITY_SELECTED / ENTITY_SELECTION_CLEARED / ENTITY_SELECTION_MULTI_CHANGED 上了总线，
#这里改成订阅事件，于是机器人场景根不再 import 实体层的实现。
func _wire_bind_panel() -> void:
	var hud: SWLayer = sw_layer_manager.hudLayer
	if hud == null or not hud.has_method("show_bind_panel"):
		return
	if engine_kernel != null and engine_kernel.get_event_bus() != null:
		var bus: SWEventBus = engine_kernel.get_event_bus()
		_bind_handles.append(bus.on(EV.ENTITY_SELECTED,
				Callable(self, "_on_entity_selected_event").bind(hud)))
		_bind_handles.append(bus.on(EV.ENTITY_SELECTION_CLEARED,
				Callable(self, "_on_selection_cleared_event").bind(hud)))
		_bind_handles.append(bus.on(EV.ENTITY_SELECTION_MULTI_CHANGED,
				Callable(self, "_on_selection_multi_event").bind(hud)))
	#用字符串 connect：hud 的静态类型是 SWLayer，子类自定义信号在静态检查下看不到
	hud.connect("circuit_bind_requested",
			Callable(self, "_on_circuit_bind_requested").bind(entity_system))
	hud.connect("circuit_bind_multi_requested",
			Callable(self, "_on_circuit_bind_multi_requested").bind(entity_system))


## 事件订阅句柄（_exit_tree 时统一退订，避免场景销毁后回调打到尸体上）。
var _bind_handles: Array = []

## ENTITY_SELECTED 的接收端：先弹绑定面板，分屏时再切右屏。
func _on_entity_selected_event(payload: Dictionary, hud) -> void:
	_on_entity_selected(SWPayload.get_object(payload, &"entity"), hud)


## ENTITY_SELECTION_CLEARED 的接收端。
func _on_selection_cleared_event(_payload: Dictionary, hud) -> void:
	if hud != null and hud.has_method("hide_bind_panel"):
		hud.call("hide_bind_panel")


## ENTITY_SELECTION_MULTI_CHANGED 的接收端。
func _on_selection_multi_event(payload: Dictionary, hud) -> void:
	if hud != null and hud.has_method("show_bind_panel_multi"):
		hud.call("show_bind_panel_multi", SWPayload.get_array(payload, &"entities"))

func _on_circuit_bind_requested(entity, file_name: String, target_system) -> void:
	if target_system == null:
		return
	if bool(target_system.bind_circuit(entity, file_name)):
		_ensure_clock_running()


#框选批量绑定：逐台绑（同一个文件走同一套共享网表，第二台起只是分配一个 bit）
func _on_circuit_bind_multi_requested(entities: Array, file_name: String, target_system) -> void:
	if target_system == null or entities.is_empty():
		return
	var any_ok: bool = false
	for e in entities:
		if bool(target_system.bind_circuit(e, file_name)):
			any_ok = true
	if any_ok:
		_ensure_clock_running()


#「绑定电路以后立即运行」：绑定只换数据源，不应该让机器人继续停着。
#玩家可能在之前用暂停看过波形，绑完理应直接接着跑（应用/绑定都是「我要它动」的动作）
func _ensure_clock_running() -> void:
	if sw_robot_tick == null or not is_instance_valid(sw_robot_tick):
		return
	if sw_robot_tick.has_method("resume") and not bool(sw_robot_tick.call("is_running")):
		sw_robot_tick.call("resume")


#单击某台：先弹绑定面板（保持原行为），分屏时再让右半屏切到它绑的电路。
#没绑电路就不切 —— 右屏保持原样，玩家在面板上用「新建电路」开一张新的
func _on_entity_selected(e, hud) -> void:
	if hud != null and hud.has_method("show_bind_panel"):
		hud.call("show_bind_panel", e)
	if not SESSION.split_mode or e == null:
		return
	if _split_shell == null or not is_instance_valid(_split_shell):
		return
	if not _split_shell.has_method("show_circuit"):
		return
	#把实体一起传过去：右侧相位锁要按**这台**的电路输入口镜像电平
	_split_shell.call("show_circuit", str(e.circuit_file), e)

#时序图看哪台：实体系统自己挑（优先选中的，其次第一台绑了电路的）。
#HUD 不持有实体系统，只拿一个取实体的 Callable（与绑定面板同一套信号隔离做法）
func _wire_timing_panel() -> void:
	var hud: SWLayer = sw_layer_manager.hudLayer
	if hud == null or not hud.has_method("set_timing_provider"):
		return
	hud.call("set_timing_provider", Callable(entity_system, "get_timing_entity"))
	#时序面板上的运行/暂停/步进：同样只给一个取节拍器的 Callable，HUD 不持有它
	if hud.has_method("set_tick_provider"):
		hud.call("set_tick_provider", Callable(self, "_get_robot_tick"))

func _get_robot_tick() -> Node:
	return sw_robot_tick

#分屏壳取实体系统 / 节拍器用（壳要协调「改电路→暂停」与「应用→重绑」）
func get_entity_system():
	return entity_system

func get_robot_tick() -> Node:
	return sw_robot_tick

#region 分屏接管（HUD「修改电路」）
# 进分屏：把**本实例**交给壳搬进左视口，机器人/相机/区块/选中状态全部沿用。
# 原来是 change_scene_to_file，整棵场景重建（重读存档、重算区块、界面闪一下）。
# 返回 false = 没进成，调用方退回整体换场景。
# 坑：搬父节点会触发一次 _exit_tree，但它不是真退出（重入树也不会再走 _ready），
# 所以 SWLayerManager / SWLayer / 本场景在那次退出里都靠 SESSION.relocating_scene 跳过清理
func enter_split_mode() -> bool:
	if SESSION.split_mode or not is_inside_tree():
		return false
	var host: Node = get_parent()
	if host == null:
		return false
	var packed: PackedScene = load(SPLIT_SCENE_PATH)
	if packed == null:
		push_warning("[RobotScene] 分屏壳加载失败: " + SPLIT_SCENE_PATH)
		return false
	var shell: Node = packed.instantiate()
	#壳的 _ready 在下面 add_child 时同步跑：先把它要接管的实例注入好，
	#它就不会再 instantiate 一份新的机器人场景
	shell.set("left_scene", self)
	_split_host = host
	_split_shell = shell
	SESSION.split_mode = true
	SESSION.relocating_scene = true
	host.add_child(shell)
	SESSION.relocating_scene = false
	if host == get_tree().root:
		get_tree().current_scene = shell
	#换到左视口后要重新成为该视口的当前相机
	call_deferred("_refresh_camera_after_move")
	return true

# 退出分屏：壳反过来调它，把本实例搬回原来的宿主节点。不重建、不读存档
func return_from_split() -> void:
	if not is_inside_tree():
		return
	var tree := get_tree()
	SESSION.relocating_scene = true
	var p: Node = get_parent()
	if p != null:
		p.remove_child(self)
	var host: Node = _split_host if is_instance_valid(_split_host) else tree.root
	host.add_child(self)
	SESSION.relocating_scene = false
	if host == tree.root:
		tree.current_scene = self
	_split_host = null
	_split_shell = null
	call_deferred("_refresh_camera_after_move")

# 搬进/搬出子视口后相机要重新接手：Camera2D 的 current 是按视口算的，
# 换了视口不重新 make_current，新视口里就没有相机（画面全黑/不动）
func _refresh_camera_after_move() -> void:
	if sw_camera_2d == null or not is_inside_tree():
		return
	sw_camera_2d.make_current()
	#可见范围的整体尺寸变了（全屏→半屏，或反之），让各层重算一次区块
	sw_camera_2d.call("view_rect_changed")
#endregion

#region 场景状态（切出记录 / 返回重载）
#摆位、朝向、绑的电路都存在实体系统自己身上，这里只负责在切场景的时机把它落盘
func _save_scene_state() -> void:
	if entity_system != null and entity_system.has_method("save_state"):
		entity_system.save_state()
	_save_camera_view()

#视野落盘：缩放档 + zoom + 连续逻辑偏移（吸附前的精确位置）。
#切场景（change_scene_to_file 释放本场景）与关游戏（树拆解）都走 _exit_tree ⇒ 都存
func _save_camera_view() -> void:
	if sw_camera_2d == null:
		return
	var target: String = view_state_path()
	var d: Dictionary = {
		"version": 1,
		"level": sw_camera_2d.view_scale_level,
		"zoom": [sw_camera_2d.zoom.x, sw_camera_2d.zoom.y],
		"pos": [sw_camera_2d._logic_pos.x, sw_camera_2d._logic_pos.y],
	}
	var f: FileAccess = FileAccess.open(target, FileAccess.WRITE)
	if f == null:
		push_warning("[RobotScene] 视野存档写不了: " + target)
		return
	f.store_string(JSON.stringify(d))
	f.close()


## 视野存档的完整路径（按当前存档根动态拼，见 VIEW_STATE_FILE 处说明）。
static func view_state_path() -> String:
	return SWSaveManager._get_save_dir().path_join(VIEW_STATE_FILE)


#读回视野：格式不对/文件不在就返回 false，走默认开局视野
func _restore_camera_view() -> bool:
	var target: String = view_state_path()
	if sw_camera_2d == null or not FileAccess.file_exists(target):
		return false
	var f: FileAccess = FileAccess.open(target, FileAccess.READ)
	if f == null:
		return false
	var parsed: Variant = JSON.parse_string(f.get_as_text())
	f.close()
	if not (parsed is Dictionary):
		return false
	var pos: Variant = parsed.get("pos", null)
	var zm: Variant = parsed.get("zoom", null)
	var lv: Variant = parsed.get("level", null)
	if not (pos is Array) or pos.size() != 2 or not (zm is Array) or zm.size() != 2:
		return false
	if not (lv is float or lv is int):
		return false
	for v in pos + zm:
		if not (v is float or v is int):
			return false
	sw_camera_2d.set_view(Vector2(pos[0], pos[1]), Vector2(zm[0], zm[1]), int(lv))
	return true

func _restore_scene_state() -> void:
	if entity_system == null or not entity_system.has_method("load_state"):
		return
	#电路场景里改过电路结构：先停节拍。
	#load_state 会逐台重新 bind_circuit（重新读最新的 .swcir），要是在半拍中间换掉电路，
	#机器人会带着上一拍的动作跑下一条电路。用户口径：改了电路就先停机器人，重载完再继续
	var edited: String = SESSION.take_edited_save()
	if not edited.is_empty() and sw_robot_tick != null:
		sw_robot_tick.call("pause")
	var n: int = entity_system.load_state()
	if n > 0:
		print("[RobotScene] 恢复机器人: ", n)
	if not edited.is_empty() and sw_robot_tick != null:
		sw_robot_tick.call("resume")
		print("[RobotScene] 电路结构已改，已按最新电路重绑并继续运行: ", edited)
#endregion

func _physics_process(delta: float) -> void:
	if system_manager != null:
		system_manager.tick(delta)

func _process(delta: float) -> void:
	if system_manager:
		system_manager.frame(delta)

func _init_camera_view() -> void:
	#上次切出/关游戏时的视野优先：set_view 自带完整视野刷新（区块+LOD），恢复成功就不走默认开局
	if not _restore_camera_view():
		#与电路场景一致：视口尺寸稳定后触发一次完整视野刷新（开局立即到位，不跑过渡）
		sw_camera_2d._on_zoomCom_zoom(Vector2(0,-1), true)
	#开局兜底：读档的脏区块可能在视口生效前被离屏推迟，这里按最终视野补刷一次，
	#保证重开游戏立刻看到上次摆的机器人/箱子/灯，不用缩放一下才出来
	if entity_system != null and entity_system.has_method("refresh_all_render"):
		entity_system.refresh_all_render()

func _exit_tree() -> void:
	#场景树内部搬迁（进分屏 / 退回全屏）：节点没死，不能存盘也不能清共享池。
	#注意子节点的 _exit_tree 比父节点先跑，所以这里实体系统还在：
	#SWLayerManager 只是把 systems_by_view 表清了，我们手上的引用依然有效
	if SESSION.relocating_scene:
		return
	_save_scene_state()
	#分屏时对象池是与另一个场景共用的，清池交给壳在自己最后一个退出时做，
	#这里清掉会把还在跑的那一边的区块数据全抽走
	if not SESSION.split_mode:
		SWObjectPool.ClearSWChunkDataObject()
	#引擎内核停模块（逆序）：各模块退订事件、注销命令，避免残留订阅打到本场景已释放的对象。
	#放在存盘之后：存盘可能还要读实体系统的状态
	if engine_kernel != null:
		#本场景根自己的事件订阅也要一并退掉（持有的是句柄，不依赖总线是否还活着）
		var bus: SWEventBus = engine_kernel.get_event_bus()
		if bus != null:
			for handle: int in _bind_handles:
				bus.unsub(handle)
			for handle: int in _gate_handles:
				bus.unsub(handle)
		_bind_handles.clear()
		_gate_handles.clear()
		engine_kernel.system_manager = null
		engine_kernel.stop()
