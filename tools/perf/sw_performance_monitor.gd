class_name SWPerformanceMonitor extends CanvasLayer

@onready var stats_container: PanelContainer = $StatsContainer
@onready var fps_label: Label = $StatsContainer/StatsDisplay/FPSLabel
@onready var memory_label: Label = $StatsContainer/StatsDisplay/MemoryLabel
@onready var object_label: Label = $StatsContainer/StatsDisplay/ObjectLabel
@onready var draw_label: Label = $StatsContainer/StatsDisplay/DrawLabel
@onready var build_count_label: Label = $StatsContainer/StatsDisplay/BuildCountLabel
@onready var chunk_count_label: Label = $StatsContainer/StatsDisplay/ChunkCountLabel
@onready var redraw_chunk_label: Label = $StatsContainer/StatsDisplay/RedrawChunkLabel
@onready var log_btn: Button = $StatsContainer/StatsDisplay/LogBtn
@onready var vsync_check: CheckButton = $StatsContainer/StatsDisplay/VsyncCheck
@onready var map_switch: CheckButton = $StatsContainer/StatsDisplay/MapSwitch
@onready var async_load_check: CheckButton = $StatsContainer/StatsDisplay/AsyncLoadCheck
@onready var hover_info_check: CheckButton = $StatsContainer/StatsDisplay/HoverInfoCheck
@onready var build_info_label: Label = $HBoxContainer/BuildInfoLabel
@onready var build_info_label_box: HBoxContainer = $HBoxContainer
@onready var crash_log_viewer: Node = $CrashLogViewer
@onready var button: Button = $StatsContainer/StatsDisplay/Button
# 统计条目整列：收起态藏起来，只留展开按钮（expandMonitor 统一开关）
@onready var stats_display: Control = $StatsContainer/StatsDisplay

## 非 FPS 的统计刷新间隔（秒），降低每帧更新开销
const STATS_UPDATE_INTERVAL: float = 0.2
## 建筑悬停信息刷新间隔（秒）
const TOOLTIP_UPDATE_INTERVAL: float = 0.1
## 物理帧率实测窗口（微秒）。物理步进与渲染帧率无关，Performance 没有对应监控项，
## 只能对 Engine.get_physics_frames() 做差分；用挂钟而不是累加 delta，避免 time_scale / 暂停影响统计
const PHYS_FPS_WINDOW_USEC: int = 500_000

var _stats_timer: float = 0.0
## 实测物理帧率（帧/秒），-1 表示首个统计窗口还没结束
var _physics_fps: float = -1.0
var _phys_fps_last_usec: int = 0
var _phys_fps_last_frames: int = 0
var _expandMonitor: bool = true
var _map_layer: SWMapLayer = null
var _map_visible_default: bool = true
var _hold_layer: SWHoldLayer = null
var _build_layer: SWBuildLayer = null
var _tooltip_enabled: bool = true
var _tooltip_timer: float = 0.0
# 回填策略开关「电线/非门跟随电平」（对应 SWCircuitControl.backfill_net_signal / backfill_gate_display）：
# 关掉后电线颜色与非门贴图冻结在最后一次写入值，省掉每拍 net 回填与门 dirty 扫描；
# LED / 寄存器 / 开关的显示始终正确刷新。
var _follow_check: CheckButton = null
# 电路时钟开关「电路时钟 tick」（对应 SWBuildLayerSystem.tick_enabled）：
# 关掉后每拍时钟推进整条链不执行，用来分离「电路 tick 吃帧」与「渲染吃帧」。
var _tick_check: CheckButton = null
# LOD 级别一行：图集精度档（SWAtlas）/ 内容简化档（区块烘培）/ 相机缩放档（触发源）
var _lod_label: Label = null
# 视口移动速度一行：世界单位/秒 + 屏幕像素/秒 + 低速通知阈值（每帧刷新，瞬时值即读数）
var _speed_label: Label = null
# 排障按钮「清空实体」：只清实体层自己的机器人/箱子（含批量平面与占格表），
# 建筑、电路、寄存器网表一概不动。逻辑场景没有实体层，按钮点了也不做事
var _clear_ents_btn: Button = null
# 电路 clk 频率滑动条（Hz，完整周期/秒）：机器人场景写 SWRobotTick.period_sec，
# 逻辑场景写 SWBuildLayerSystem.set_clock_hz。两侧都只改推进速度、不碰求值，
# 所以调频不改变电路行为。
# 上限 100MHz：滑动条位置用对数刻度铺开（见 hz_to_slider），
# 线性铺的话 1~60Hz 只占 0.06% 行程，正常速度根本没法微调。
var _clock_hz_slider: HSlider = null
var _clock_hz_label: Label = null
# 实际刷新率一行：节拍器窗口内真跑掉的拍数 / 真实时间。
# 与左边 clk 设定值不同 —— 物理帧预算限速时它会低于设定值，
# 这是「设定 7.6kHz 但实际只跑 3kHz」唯一能一眼看出来的地方
var _actual_hz_label: Label = null
# 这几个开关有的是「整个窗口」的事情（垂直同步、异步加载是 DisplayServer 与
# 全局 DrawManager 的档位），有的是「本场景地图层」的事情（地图显示、建筑信息）。
# 分屏里左右两面板各有一份，所以：
#   - 开关意图按**场景归属**（机器人/电路）分别记在 _opt_state / _val_pending；
#   - 真正生效时只落到本场景自己的对象上（窗口级的就是全窗口那一份）；
#   - 状态回读时再用「属于本场景」的当前值刷新勾选态，不会被对面场景拨歪。
const OPT_VSYNC := "vsync"
const OPT_MAP := "map"
const OPT_ASYNC := "async"
const OPT_HOVER := "hover"
const OPT_TICK := "tick"
const OPT_FOLLOW := "follow"
const OPT_CLOCK_HZ := "clock_hz"
const OPT_SPLIT_PREFIX := "split:"
## 目标值意图（系统/节拍器还没建好时先存着，_process 里补落地）
var _val_pending: Dictionary = {}
## 已经写进全局的唯一开关：只有「全局那一面板」的勾选变化会写它，避免左右两面板互相打架
var _opt_state: Dictionary = {}
# TC 事件内核开关：与时序面板的「TC 事件内核」共用全局旗标 SWDefine.tc_sim_enabled，
# 各 bundle 下一拍懒同步换心。两处勾选态经旗标互相同步（见 _process）
var _tc_kernel_check: CheckButton = null
const CLOCK_HZ_MIN: float = 1.0
# 两侧上限都是 100MHz：机器人场景靠快进（入环查表跳拍）到虚拟 MHz 级；
# 电路场景靠建筑层的单帧预算把批量拍数压进一帧，实际速率看「实际刷新率」行。
const CLOCK_HZ_MAX: float = 100000000.0

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_map_layer = get_parent().get_node_or_null("SWLayerManager/SWMapLayer")
	_hold_layer = get_parent().get_node_or_null("SWLayerManager/SWHoldLayer")
	_build_layer = get_parent().get_node_or_null("SWLayerManager/SWBuildLayer")
	if vsync_check != null:
		vsync_check.toggled.connect(_on_vsync_toggled)
		vsync_check.button_pressed = _is_vsync_enabled()
	if map_switch != null:
		map_switch.toggled.connect(_on_map_switch_toggled)
		if _map_layer != null:
			map_switch.set_pressed_no_signal(_map_visible_default)
	if async_load_check != null:
		async_load_check.toggled.connect(_on_async_load_toggled)
		async_load_check.set_pressed_no_signal(true)  # 默认开启异步加载
	if hover_info_check != null:
		hover_info_check.toggled.connect(_on_hover_info_toggled)
	_build_follow_check()
	_build_tick_check()
	_build_clear_ents_btn()
	_build_lod_label()
	_build_speed_label()
	_build_clock_hz_slider()
	_build_actual_hz_label()
	_build_tc_kernel_check()
	# 面板可能先于父场景装配就绪：此刻 _scene_has_entities 可能是按半成品父节点判的，
	# 场景装配完（分屏壳/测试设好归属）后必须重算一遍，否则电路场景里的实体条目会露出来
	if _scene_has_entities == null:
		call_deferred("_refresh_scene_categories")
	if log_btn != null and crash_log_viewer != null:
		log_btn.pressed.connect(_on_log_btn_pressed)
		crash_log_viewer.visibility_changed.connect(_on_crash_log_viewer_visibility_changed)
		
	# 默认就是展开态：_expandMonitor 初值 true，这里不能调 _on_button_pressed()
	# （它会取反 → 面板一启动就收起，只剩「→」按钮，看起来像「打开以后没有」）
	expandMonitor(_expandMonitor)

func _process(delta: float) -> void:
	# FPS 与主循环每帧更新
	var fps: float = Performance.get_monitor(Performance.TIME_FPS)
	var process_ms: float = Performance.get_monitor(Performance.TIME_PROCESS) * 1000
	var physics_ms: float = Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000
	_update_physics_fps()

	#物理帧率单独统计：掉帧时一渲染帧会补跑多个物理步、高帧率时一渲染帧可能一步都不跑，
	#渲染 FPS 看不出物理是否落后。显示成「实测/设定」，方便区分设定值与掉速
	var phys_fps_text: String = "--" if _physics_fps < 0.0 else "%.1f" % _physics_fps
	fps_label.text = "FPS: %.1f  PhysFPS: %s/%d  (Process: %.2f ms | Physics: %.2f ms)" % [
		fps, phys_fps_text, Engine.physics_ticks_per_second, process_ms, physics_ms]
	_set_fps_label_color(fps_label, fps)
	_update_speed_label()
	_update_actual_hz_label()
	# TC 开关也可能在时序面板被拨动：经全局旗标同步勾选态（同值赋值不触发 toggled）
	if _tc_kernel_check != null and _tc_kernel_check.button_pressed != SWDefine.tc_sim_enabled:
		_tc_kernel_check.set_pressed_no_signal(SWDefine.tc_sim_enabled)

	# 内存 / 对象 / 渲染 按间隔更新，避免每帧读大量 Monitor
	_stats_timer += delta
	if _stats_timer >= STATS_UPDATE_INTERVAL:
		_stats_timer = 0.0
		_update_memory_label()
		_update_object_label()
		_update_draw_label()
		_update_build_count_label()
		_update_chunk_count_label()
		_update_redraw_chunk_label()
		_update_lod_label()

	# 建筑悬停信息按间隔更新，避免每帧查询与重建文本
	if _tooltip_enabled:
		_tooltip_timer += delta
		if _tooltip_timer >= TOOLTIP_UPDATE_INTERVAL:
			_tooltip_timer = 0.0
			_update_build_tooltip()

	# 时钟开关的待落地意图：SWLayerManager 建好 buildSystem 后补上
	if _val_pending.has(OPT_TICK):
		var sys := _get_build_system()
		if sys != null:
			sys.tick_enabled = bool(_val_pending[OPT_TICK])
			_val_pending.erase(OPT_TICK)
	# 频率滑条的待落地值（系统/节拍器建好后再写）
	if _val_pending.has(OPT_CLOCK_HZ):
		_flush_clock_hz(float(_val_pending[OPT_CLOCK_HZ]))
	_sync_clock_hz_ui()
	# 地图/异步加载：本场景的 DrawManager 可能比面板晚就绪
	if _val_pending.has(_opt_key(OPT_MAP)):
		_set_scene_map_visible(bool(_val_pending[_opt_key(OPT_MAP)]))
	if _val_pending.has(_opt_key(OPT_ASYNC)):
		_set_scene_async_loading(bool(_val_pending[_opt_key(OPT_ASYNC)]))
	# 跟随电平：电路控制可能比面板晚就绪，待落地意图在这里补上
	if _val_pending.has(_opt_key(OPT_FOLLOW)):
		var cc := _get_circuit_control()
		if cc != null:
			cc.set_backfill_enabled(bool(_val_pending[_opt_key(OPT_FOLLOW)]))
			_val_pending.erase(_opt_key(OPT_FOLLOW))
	# 开关勾选态按「属于本场景」的当前值回读刷新（系统建好之后才对得上）
	_sync_option_states()


## 分屏调试壳里右半屏/右侧电路场景用。分两块，互不干扰：
## 1) 场景归属：只收起「与电路场景无关」的条目（清空实体 / 实际刷新率 / clk 滑条）；
## 2) 面板显隐：**默认展开**（分屏里要能直接看到电路侧性能），并往下让开壳的顶栏。
## （早先把整个统计面板收掉了，等于分屏里根本看不到电路侧性能。）
func set_split_mode(on: bool) -> void:
	set_split_compact(on)
	if on:
		call_deferred("_apply_expanded_size")

## 分屏调试壳里右侧（电路）场景用：统计面板照常显示，只把「与电路场景无关」的条目收起来。
## 与 set_split_mode 的区别：那是整个收面板（旧行为），这里是面板留下、条目按场景过滤。
## 无关条目 = 实体层专有：清空实体、电路时钟 tick 的机器人侧读数、实际刷新率（靠机器人节拍器）。
## 隐藏靠 category 标记，_category_visible 把「展开状态」与「本场景是否有意义」分开记，
## 否则收起再展开时 expandMonitor 会把无关条目又全部点亮。
const CAT_ENTITY := "entity"
const CAT_CIRCUIT := "circuit"

## 本场景是否跑机器人实体层：null = 还没判定（按当前父节点现场查），
## 分屏壳会显式 set_scene_kind 定死，避免面板 _ready 早于场景装配时判错
var _scene_has_entities = null
## 分屏右屏：实体层动作（清空实体）在电路场景里没意义，单独收起
var _entity_actions_hidden: bool = false
## 每个被分类条目「本来该不该显示」（只由 expandMonitor 改）
var _cat_want: Dictionary = {}

## 是否处于分屏调试壳右侧（电路场景）。与场景归属分开记：
## 场景归属决定「哪些条目该显示」，这个决定「下次展开时要不要顺手展开」
var _cat_split_compact: bool = false

## 面板当前归属：true = 机器人场景（有实体层），false = 电路场景。
## 只在场景归属明确后才有意义（_scene_has_entities == null 时按现场查）
func _is_entity_scene() -> bool:
	return _scene_has_entity_layer()


## 面板按场景分开记的开关意图（分屏里左右两个面板各管各的场景）：
## 没判出归属前根本不该落开关，所以归属未知时就按单场景（机器人）处理
func _panel_scene_kind() -> String:
	if _scene_has_entities == null:
		return CAT_ENTITY
	return CAT_ENTITY if _scene_has_entity_layer() else CAT_CIRCUIT

## 分屏调试壳里右侧用：统计面板保留且展开，只收起与本场景无关的条目。
## clear_entity_actions：电路场景里「清空实体」这类实体层动作也没意义，一并收起
func set_split_compact(on: bool, clear_entity_actions: bool = true) -> void:
	_cat_split_compact = on
	if on:
		_scene_has_entities = false
		_entity_actions_hidden = clear_entity_actions
	else:
		_scene_has_entities = null
		_entity_actions_hidden = false
	if on and not _expandMonitor:
		_on_button_pressed()
	else:
		_apply_category_visibility()
		_sync_category_raw_visibility()

## 面板归属哪种场景：带实体层（机器人场景）或纯电路场景（逻辑编辑器）
func set_scene_kind(has_entities: bool) -> void:
	_scene_has_entities = has_entities
	# 归属一确定就把滑条初值换成「本场景自己」的频率（机器人节拍器 / 建筑层），
	# 否则电路面板会先按机器人节拍器读一遍、显示成机器人侧的 clk
	if _clock_hz_slider != null:
		var hz: float = _read_clock_hz()
		_clock_hz_slider.set_value_no_signal(hz_to_slider(hz))
		_update_clock_hz_label(hz)
	_apply_category_visibility()

func _scene_has_entity_layer() -> bool:
	if _scene_has_entities != null:
		return bool(_scene_has_entities)
	# 单场景（父节点即主场景根）拿不到实体层不算数：归属未知时按机器人场景处理，
	# 判错了顶多多露两条开关，也好过把机器人场景的开关整组藏掉
	return true

## 条目在当前场景里是否显示：分类条目只有「本场景有意义」时才显示
func _cat_ok(node: Control, want: bool, cat: String) -> bool:
	_cat_want[node] = want
	if cat == CAT_ENTITY and not _scene_has_entity_layer():
		return false
	return want

## 按「展开状态 × 场景相关性」重算一遍分类条目显隐
func _apply_category_visibility() -> void:
	for node in _cat_want.keys():
		var c := node as Control
		if c == null or not is_instance_valid(c):
			continue
		var want: bool = bool(_cat_want[node])
		var tag := _cat_tag_of(c)
		if tag == CAT_ENTITY:
			want = want and _scene_has_entity_layer()
		elif tag == CAT_CIRCUIT:
			# 电路场景专有：机器人场景里没有连线可回填，收起
			want = want and not _scene_has_entity_layer()
		elif tag == CAT_ANY:
			# 两侧各管各的地图与建筑信息：机器人场景要求有实体层，电路场景反过来
			want = want and (_scene_has_entity_layer() == (not _cat_split_compact))
		if _entity_actions_hidden and _clear_ents_btn != null and c == _clear_ents_btn:
			want = false
		# StatsDisplay 是所有分类条的共同父容器：以行为单位改可见时绝不能动它，
		# 否则勾一下「清空实体」的显隐就会把整列统计藏掉（面板看起来「消失」）
		if c != stats_display and c.get_parent() == stats_display:
			want = want and stats_display.visible
		# 以「容器行」为单位设 visible：节点在 HBox/VBox 里时，隐藏整行
		#（与 expandMonitor 的可见性口径一致，隐藏子节点不会留出空行）
		# 但 StatsDisplay 自己那列不在这里动——它由 expandMonitor 统一开关，
		# 分类过滤只管它下面的行，否则会把整块面板连人带按钮一起藏掉
		var target: Control = c
		var parent := c.get_parent()
		if parent is HBoxContainer or parent is VBoxContainer:
			if parent == stats_display:
				# 直接挂在一列统计里的行（如 ClockHzRow / 实际刷新率）：
				# 藏行就是藏它自己，绝不碰父列
				target = c
			else:
				target = parent as Control
		if target.visible != want:
			target.visible = want
		if target != c and c.visible != want:
			c.visible = want


## 分类条目显隐变化会改统计容器的尺寸：展开状态下重算一遍面板大小，
## 否则收起几条后会留一块空白（或反过来把内容挤出去）
func _sync_category_raw_visibility() -> void:
	if stats_container == null:
		return
	stats_container.custom_minimum_size = Vector2.ZERO
	if _expandMonitor:
		call_deferred("_apply_expanded_size")
	else:
		call_deferred("_apply_collapsed_size")

## 分类成员（实体层专有）：清空实体、clk 滑条行
## （逻辑场景的频率走建筑层自己的 set_clock_hz，这里拉滑条会误改机器人侧节拍）。
## 实际刷新率行不在这里：两侧都有读数（机器人读节拍器 / 电路读建筑层），按场景归属分开判。
func _cat_members() -> Array:
	var out: Array = []
	if _clear_ents_btn != null:
		out.append(_clear_ents_btn)
	if _clock_hz_slider != null and _clock_hz_slider.get_parent() is Control:
		var row := _clock_hz_slider.get_parent() as Control
		if row != _actual_hz_label and row != _tc_kernel_check:
			out.append(row)
	return out


## 场景专有条目（垂直同步/异步加载/地图显示/建筑信息/跟随电平）：
## 分屏时按场景收，单场景常显。各自的归属见 _scene_only_tag
func _scene_only_members() -> Array:
	var out: Array = []
	if vsync_check != null:
		out.append(vsync_check)
	if async_load_check != null:
		out.append(async_load_check)
	if map_switch != null:
		out.append(map_switch)
	if hover_info_check != null:
		out.append(hover_info_check)
	if _follow_check != null:
		out.append(_follow_check)
	return out

func _cat_tag_of(node: Control) -> String:
	# 先认场景专有条目：clk 滑条行既进了实体层分类表，也可能是场景专有项
	for m in _scene_only_members():
		if m == node:
			return _scene_only_tag(m)
	# 再认「本场景自己的时钟」：clk 滑条行 + 实际刷新率行。
	#   单场景（机器人界面 / 单独打开的电路界面）都显示，读写的就是这个场景自己的时钟；
	#   分屏里的**电路那半边保留 clk 滑条** —— 那里是「调试刷新率」（live_debug_hz）：
	#   调低它，右屏元件的状态才跟得上帧刷新（用户口径：双屏电路界面当调试界面用）。
	#   实际刷新率行仍收起：分屏右屏的读数由节拍驱动，不展示（m04891 保持）。
	if node != null and ((_clock_hz_slider != null and node == _clock_hz_slider.get_parent())
			or (_actual_hz_label != null and node == _actual_hz_label)):
		if _cat_split_compact and not _scene_has_entity_layer() \
				and node == _actual_hz_label:
			return CAT_ENTITY
		return ""
	for m in _cat_members():
		if m == node:
			return CAT_ENTITY
	return ""


## 场景专有条目的归属：
##   垂直同步 / 异步加载 —— 只有机器人场景用（电路场景没有地图流式加载，垂直同步在机器人侧调）
##   地图显示 / 建筑信息 —— 两侧都有各自的地图层，各显示各的（CAT_ANY）
##   电线/非门跟随电平 —— 只有电路场景用（机器人场景没有连线回填）
const CAT_ANY := "any"

func _scene_only_tag(node: Control) -> String:
	if node == _follow_check:
		return CAT_CIRCUIT
	if node == vsync_check or node == async_load_check:
		return CAT_ENTITY
	if node == map_switch or node == hover_info_check:
		return CAT_ANY
	return ""


## 场景装配完成后重逢一次归属：父节点现在才是完整的半屏场景。
## 单场景下父节点是主场景根、拿不到实体层，**不能**据此判成电路场景
## （否则机器人场景里垂直同步/异步加载会被整组收起）；判不出来就按机器人场景处理。
## 已有明确归属（分屏壳显式设过）时只按它重算一遍。
func _refresh_scene_categories() -> void:
	if _scene_has_entities == null:
		_scene_has_entities = true
	_apply_category_visibility()


## 分屏壳的顶栏占住了半屏顶部那一条：统计面板整体下移让开。
## stats_container 锚在左上角，改 offset_top 就能整体下滑，面板自己按 min size 往下长
func set_top_inset(px: float) -> void:
	if stats_container == null:
		return
	var top: float = maxf(0.0, px)
	stats_container.offset_top = top
	# 上下 offset 都对齐到 top 会把容器高度压成 0（面板看起来消失），
	# 已展开时立刻按最小尺寸重新撑开
	stats_container.offset_bottom = top
	if _expandMonitor:
		call_deferred("_apply_expanded_size")


## 统计面板当前占用宽度：分屏壳据此判断顶栏会不会横向压到它，
## 压不到就让面板保持贴顶（不再无条件下移）
func get_panel_width() -> float:
	if stats_container == null:
		return 0.0
	# 展开后尺寸是「最小尺寸」撑出来的；还没结算到 size 时用合最小宽兜底，
	# 否则壳会把「宽度 0」当成「顶栏压不到面板」
	var w: float = stats_container.size.x
	if w > 0.0:
		return w
	return stats_container.get_combined_minimum_size().x


## 窗口到期才结算一次，读数滞后约 0.5s，换来不抖动的稳定值
func _update_physics_fps() -> void:
	var now_usec: int = Time.get_ticks_usec()
	var frames: int = Engine.get_physics_frames()
	if _phys_fps_last_usec == 0:
		_phys_fps_last_usec = now_usec
		_phys_fps_last_frames = frames
		return
	var span_usec: int = now_usec - _phys_fps_last_usec
	if span_usec < PHYS_FPS_WINDOW_USEC:
		return
	_physics_fps = float(frames - _phys_fps_last_frames) * 1_000_000.0 / float(span_usec)
	_phys_fps_last_usec = now_usec
	_phys_fps_last_frames = frames


func _set_fps_label_color(label_node: Label, fps: float) -> void:
	if fps >= 55.0:
		label_node.add_theme_color_override("font_color", Color(0.4, 1.0, 0.4))
	elif fps >= 30.0:
		label_node.add_theme_color_override("font_color", Color(1.0, 0.9, 0.3))
	else:
		label_node.add_theme_color_override("font_color", Color(1.0, 0.4, 0.4))


func _update_memory_label() -> void:
	var static_mem: float = Performance.get_monitor(Performance.MEMORY_STATIC)
	var msg_buf: float = Performance.get_monitor(Performance.MEMORY_MESSAGE_BUFFER_MAX)
	var video_mem: float = Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)

	var parts: PackedStringArray = PackedStringArray()
	if static_mem > 0:
		parts.append("Static: %s" % _format_memory(static_mem))
	if msg_buf > 0:
		parts.append("MsgBuf: %s" % _format_memory(msg_buf))
	parts.append("Video: %s" % _format_memory(video_mem))

	memory_label.text = "Memory: " + ", ".join(parts) if parts.size() > 0 else "Memory: N/A"


func _update_object_label() -> void:
	var obj_count: int = int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var node_count: int = int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT))
	var orphan_count: int = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var res_count: int = int(Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT))

	object_label.text = "Objects: %d  Nodes: %d  Resources: %d  Orphans: %d" % [obj_count, node_count, res_count, orphan_count]


func _update_draw_label() -> void:
	var draw_calls: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	var objects_in_frame: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	var primitives: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))

	draw_label.text = "Draw: %d calls  Objects: %d  Primitives: %s" % [draw_calls, objects_in_frame, _format_integer(primitives)]


func _update_build_count_label() -> void:
	if build_count_label == null:
		return
	var build_count: int = 0
	if _build_layer != null and _build_layer.sw_build_manager != null:
		build_count = _build_layer.sw_build_manager.getBuildCount()
	build_count_label.text = "建筑物: %s" % _format_integer(build_count)


func _update_chunk_count_label() -> void:
	if chunk_count_label == null:
		return
	var total: int = 0
	for dm in get_tree().get_nodes_in_group("DrawManager"):
		if dm.has_method("get_visible_chunk_count"):
			total += dm.get_visible_chunk_count()
	chunk_count_label.text = "显示区块: %s" % _format_integer(total)


func _update_redraw_chunk_label() -> void:
	if redraw_chunk_label == null:
		return
	var total: int = 0
	for dm in get_tree().get_nodes_in_group("DrawManager"):
		if dm.has_method("get_redraw_chunks_per_frame"):
			total += dm.get_redraw_chunks_per_frame()
	redraw_chunk_label.text = "每帧重绘区块: %s" % _format_integer(total)


## LOD 三档放一行：缩放档是触发源，图集/内容档是它跨过阈值后的结果
func _update_lod_label() -> void:
	if _lod_label == null:
		return
	var content: int = 0
	if _build_layer != null and _build_layer.sw_draw_manager != null:
		content = _build_layer.sw_draw_manager.content_lod
	var scale_text: String = "--"
	var cam := get_viewport().get_camera_2d() as SWCamera2D
	if cam != null:
		scale_text = str(cam.view_scale_level)
	var lod = SWAtlas.lod_for(get_viewport())
	var atlas_lod: int = lod.level if lod != null else 0
	_lod_label.text = "LOD: 图集 %d  内容 %d  缩放档 %s" % [atlas_lod, content, scale_text]


func _format_memory(bytes: float) -> String:
	if bytes <= 0:
		return "0 B"
	if bytes < 1024:
		return "%d B" % int(bytes)
	if bytes < 1024 * 1024:
		return "%.2f KB" % (bytes / 1024.0)
	if bytes < 1024.0 * 1024.0 * 1024.0:
		return "%.2f MB" % (bytes / (1024.0 * 1024.0))
	return "%.2f GB" % (bytes / (1024.0 * 1024.0 * 1024.0))


func _format_integer(value: int) -> String:
	return str(value)
	if value < 1000:
		return str(value)
	if value < 1_000_000:
		return "%.2fK" % (value / 1000.0)
	return "%.2fM" % (value / 1_000_000.0)


func _on_log_btn_pressed() -> void:
	if crash_log_viewer != null:
		if stats_container != null:
			stats_container.visible = false
		crash_log_viewer.show_and_refresh()


func _on_crash_log_viewer_visibility_changed() -> void:
	if crash_log_viewer != null and not crash_log_viewer.visible and stats_container != null:
		stats_container.visible = true


func _get_window_id() -> int:
	#分屏调试时本节点在 SubViewport 里，而 SubViewport 没有 window id（只有 Window 有）：
	#一律退到根窗口，它才对应真正向 DisplayServer 提交的那个窗口
	var vp := get_viewport()
	if vp is Window:
		return (vp as Window).get_window_id()
	var tree := get_tree()
	if tree != null and tree.root != null:
		return tree.root.get_window_id()
	return 0


func _is_vsync_enabled() -> bool:
	var mode := DisplayServer.window_get_vsync_mode(_get_window_id())
	return mode == DisplayServer.VSYNC_ENABLED or mode == DisplayServer.VSYNC_ADAPTIVE


## 面板开关的选项键：先按场景分开存（分屏里左右两个面板各管各的场景），
## 面板还没判出场景归属时退回通用键
func _opt_key(base: String) -> String:
	return OPT_SPLIT_PREFIX + base if _cat_split_compact else base


## 唯一生效值：已写进后台的以 _opt_state 为准，否则看真实对象
func _opt_value(base: String) -> bool:
	var key := _opt_key(base)
	if _opt_state.has(key):
		return bool(_opt_state[key])
	match base:
		OPT_VSYNC:
			return _is_vsync_enabled()
		OPT_ASYNC:
			return _async_loading_now()
		OPT_FOLLOW:
			var cc := _get_circuit_control()
			return true if cc == null else cc.backfill_net_signal
	return true


## 记录一次开关变化并立即落到本场景；返回是否真的改到了对象上
func _apply_opt(base: String, on: bool) -> void:
	_opt_state[_opt_key(base)] = on
	_val_pending[_opt_key(base)] = on
	_flush_option(base, on)


func _flush_option(base: String, on: bool) -> void:
	match base:
		OPT_VSYNC:
			DisplayServer.window_set_vsync_mode(
				DisplayServer.VSYNC_ENABLED if on else DisplayServer.VSYNC_DISABLED,
				_get_window_id())
			_val_pending.erase(_opt_key(OPT_VSYNC))
		OPT_MAP:
			_set_scene_map_visible(on)
		OPT_ASYNC:
			_set_scene_async_loading(on)
		OPT_HOVER:
			_apply_tooltip_enabled(on)
		OPT_TICK:
			var sys := _get_build_system()
			if sys != null:
				sys.tick_enabled = on
				_val_pending.erase(_opt_key(OPT_TICK))
		OPT_FOLLOW:
			var cc := _get_circuit_control()
			if cc != null:
				cc.set_backfill_enabled(on)
				_val_pending.erase(_opt_key(OPT_FOLLOW))


## 每帧把勾选态刷成「属于本场景」的当前值（系统建好后才读得到，分屏里也不被对面场景拨歪）
func _sync_option_states() -> void:
	if vsync_check != null:
		var on: bool = _opt_value(OPT_VSYNC)
		if vsync_check.button_pressed != on:
			vsync_check.set_pressed_no_signal(on)
	if async_load_check != null:
		var on_async: bool = _opt_value(OPT_ASYNC)
		if _val_pending.has(_opt_key(OPT_ASYNC)):
			on_async = bool(_val_pending[_opt_key(OPT_ASYNC)])
		if async_load_check.button_pressed != on_async:
			async_load_check.set_pressed_no_signal(on_async)
	if map_switch != null:
		var on_map: bool = _opt_value(OPT_MAP)
		if _val_pending.has(_opt_key(OPT_MAP)):
			on_map = bool(_val_pending[_opt_key(OPT_MAP)])
		if map_switch.button_pressed != on_map:
			map_switch.set_pressed_no_signal(on_map)
	if _tick_check != null:
		var sys := _get_build_system()
		var on_tick: bool = bool(sys.tick_enabled) if sys != null else true
		if _val_pending.has(_opt_key(OPT_TICK)):
			on_tick = bool(_val_pending[_opt_key(OPT_TICK)])
		if _tick_check.button_pressed != on_tick:
			_tick_check.set_pressed_no_signal(on_tick)
	if _follow_check != null:
		var on_follow: bool = _opt_value(OPT_FOLLOW)
		if _val_pending.has(_opt_key(OPT_FOLLOW)):
			on_follow = bool(_val_pending[_opt_key(OPT_FOLLOW)])
		if _follow_check.button_pressed != on_follow:
			_follow_check.set_pressed_no_signal(on_follow)


## 本场景的地图层（分屏里左右各有一份，绝不能用 get_tree 的全局组去扫）
func _get_map_layer() -> SWMapLayer:
	if _map_layer == null:
		var lm := get_parent().get_node_or_null("SWLayerManager")
		if lm != null:
			_map_layer = lm.get_node_or_null("SWMapLayer") as SWMapLayer
	return _map_layer


func _set_scene_map_visible(on: bool) -> bool:
	var ml := _get_map_layer()
	if ml == null:
		return false
	# 新旧两套渲染都按各自入口切，切哪套由地图层自己的旗标决定（同 SWMapLayer.on_view_rect_changed）
	if ml.use_new_render_system:
		_set_layer_visible_recursive(ml.sw_render_node, on)
	else:
		var dm: SWDrawManager = ml.get_node_or_null("SWDrawManager") as SWDrawManager
		if dm != null:
			dm.set_visible(on)
		else:
			_set_layer_visible_recursive(ml, on)
	_val_pending.erase(_opt_key(OPT_MAP))
	return true


func _draw_managers_of_scene() -> Array:
	var out: Array = []
	var ml := _get_map_layer()
	if ml != null:
		var dm: SWDrawManager = ml.get_node_or_null("SWDrawManager") as SWDrawManager
		if dm != null:
			out.append(dm)
	# 本场景内其它 DrawManager（挂在 LayerManager 下的）
	var lm := get_parent().get_node_or_null("SWLayerManager")
	if lm != null:
		for n in lm.find_children("*", "SWDrawManager", true, false):
			if not out.has(n):
				out.append(n)
	return out


func _async_loading_now() -> bool:
	for dm in _draw_managers_of_scene():
		if dm.has_method("is_async_loading"):
			return bool(dm.call("is_async_loading"))
		if dm.get("async_loading") != null:
			return bool(dm.get("async_loading"))
	return true


func _set_scene_async_loading(on: bool) -> bool:
	var any: bool = false
	for dm in _draw_managers_of_scene():
		if dm.has_method("set_async_loading"):
			dm.call("set_async_loading", on)
			any = true
	if any:
		_val_pending.erase(_opt_key(OPT_ASYNC))
	return any


func _on_vsync_toggled(toggled_on: bool) -> void:
	_apply_opt(OPT_VSYNC, toggled_on)


func _on_map_switch_toggled(toggled_on: bool) -> void:
	_apply_opt(OPT_MAP, toggled_on)


func _on_async_load_toggled(toggled_on: bool) -> void:
	_apply_opt(OPT_ASYNC, toggled_on)


func _on_hover_info_toggled(toggled_on: bool) -> void:
	_apply_opt(OPT_HOVER, toggled_on)


func _apply_tooltip_enabled(toggled_on: bool) -> void:
	_tooltip_enabled = toggled_on
	if not toggled_on and build_info_label != null:
		build_info_label.visible = false
	# 表达式面板跟着同一个开关：关掉建筑信息时右上角也不该再冒出表达式
	var lm := get_parent().get_node_or_null("SWLayerManager") as SWLayerManager
	if lm == null or lm.hudSystem == null:
		return
	lm.hudSystem.set_expr_enabled(toggled_on)
	# 重新打开时把当前悬停元件的表达式补推一次：
	# 悬停目标没变时不会发信号，否则得先把鼠标移开再移回来才看得到
	if toggled_on and lm.holdSystem != null:
		lm.hudSystem.on_hover_build_changed(lm.holdSystem.get_hover_build())


## 建筑层系统：时钟开关与电路控制都经它取。
## 延迟到每次要用时再取：面板 _ready 可能早于 LayerManager 建服务
func _get_build_system() -> SWBuildLayerSystem:
	# SWLayerManager 在 _ready 里建系统并缓存，优先用它（面板可能比它先 ready）
	var lm := get_parent().get_node_or_null("SWLayerManager") as SWLayerManager
	if lm != null and lm.buildSystem != null:
		return lm.buildSystem
	if _build_layer == null:
		_build_layer = get_parent().get_node_or_null("SWLayerManager/SWBuildLayer")
	if _build_layer == null or _build_layer.layer_system == null:
		return null
	return _build_layer.layer_system as SWBuildLayerSystem

func _get_circuit_control() -> SWCircuitControl:
	var sys := _get_build_system()
	return null if sys == null else sys.circuit_control


## 面板上的「电线/非门跟随电平」：同时管 net 电平回填与非门贴图刷新
func _build_follow_check() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_follow_check = CheckButton.new()
	_follow_check.text = "电线/非门跟随电平"
	_follow_check.tooltip_text = "关掉可省每拍回填（连线颜色与非门档位会冻结）；LED/寄存器/开关始终正确"
	_follow_check.mouse_filter = Control.MOUSE_FILTER_PASS
	var cc: SWCircuitControl = _get_circuit_control()
	_follow_check.set_pressed_no_signal(true if cc == null else cc.backfill_net_signal)
	if cc != null:
		# 面板初值也要与求值策略对齐（跟随 = 未简化，不跟随 = 简化），
		# 否则默认值一变就会出现「按钮看着没开，却在用不简化式子算」
		cc.set_use_simplified_eval(not cc.backfill_net_signal)
	_follow_check.toggled.connect(_on_follow_toggled)
	box.add_child(_follow_check)


func _on_follow_toggled(toggled_on: bool) -> void:
	# 统一入口（_flush_option 的 OPT_FOLLOW 分支）：写两个回填旗标 + 联动简化求值；
	# 打开时重置显示缓存并清后端，下一拍走首轮全刷，把冻结期间攒下的差补画出来。
	_apply_opt(OPT_FOLLOW, toggled_on)


## 面板上的「电路时钟 tick」：直接开关 SWBuildLayerSystem.tick 是否执行。
## 关掉后整条链（时钟翻转 → 求值 → 回填 → 刷显示）都停在原地，
## 只剩下渲染开销，用来分辨「电路 tick 吃帧」还是「渲染吃帧」。
func _build_tick_check() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_tick_check = CheckButton.new()
	_tick_check.text = "电路时钟 tick"
	_tick_check.tooltip_text = "关掉后每拍时钟推进整条链不执行（时钟不翻、寄存器不锁、不求值、不刷显示）"
	_tick_check.mouse_filter = Control.MOUSE_FILTER_PASS
	var sys := _get_build_system()
	_tick_check.set_pressed_no_signal(true if sys == null else sys.tick_enabled)
	_tick_check.toggled.connect(_on_tick_toggled)
	box.add_child(_tick_check)

func _on_tick_toggled(toggled_on: bool) -> void:
	_apply_opt(OPT_TICK, toggled_on)


# 实体层系统（机器人场景才有；逻辑场景返回 null）
func _get_entity_system():
	var lm := get_parent().get_node_or_null("SWLayerManager") as SWLayerManager
	if lm == null:
		return null
	return lm.get_layer_system("SWEntityLayer")


## 面板上的「清空实体」：一键把实体层的机器人/箱子清场。
## 压测与排障用——放了一堆机器人后想从头再摆，不必逐个擦除或重进场景。
## 只动实体层自己的表（_entities / 占格 / 批量平面），建筑与电路网表不受影响；
## 视觉层先停动画再清，避免清完还去 attach 一个已删实体。
func _build_clear_ents_btn() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_clear_ents_btn = Button.new()
	_clear_ents_btn.text = "清空实体"
	_clear_ents_btn.tooltip_text = "清掉实体层所有机器人/箱子（含批量平面与占格表）。建筑、电路不受影响；切场景时存档会记住清空后的状态"
	_clear_ents_btn.mouse_filter = Control.MOUSE_FILTER_PASS
	_clear_ents_btn.pressed.connect(_on_clear_ents_pressed)
	box.add_child(_clear_ents_btn)


func _on_clear_ents_pressed() -> void:
	var esys = _get_entity_system()
	if esys == null or not esys.has_method("clear_entities"):
		# 逻辑场景没有实体层：按下去没有可清的东西，不要静默失败到让人以为按钮坏了
		print("[PerfMonitor] 本场景没有实体层，清空实体跳过")
		return
	var n: int = 0
	if esys.has_method("get_entity_count"):
		n = int(esys.get_entity_count())
	esys.call("clear_entities")
	print("[PerfMonitor] 已清空实体: %d" % n)


## 面板上的 LOD 一行：图集档 / 内容档 / 相机缩放档
func _build_lod_label() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_lod_label = Label.new()
	_lod_label.mouse_filter = Control.MOUSE_FILTER_PASS
	_lod_label.text = "LOD: -"
	box.add_child(_lod_label)
	#放到 FPS 之后：LOD 是统计读数，不该跟下面一排开关混在一起
	if fps_label != null:
		box.move_child(_lod_label, fps_label.get_index() + 1)


## 面板上的「视口速度」：世界单位/秒与屏幕像素/秒（后者才是「画面滑得多快」的直观量）
func _build_speed_label() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_speed_label = Label.new()
	_speed_label.mouse_filter = Control.MOUSE_FILTER_PASS
	_speed_label.tooltip_text = "低于阈值时不触发 layer 的 on_view_rect_changed（区块格枚举整个跳过）"
	_speed_label.text = "视口速度: -"
	box.add_child(_speed_label)
	#插到 FPS 之后、LOD 之前：都是每帧刷新的读数
	if fps_label != null:
		box.move_child(_speed_label, fps_label.get_index() + 1)


func _update_speed_label() -> void:
	if _speed_label == null:
		return
	var cam := get_viewport().get_camera_2d() as SWCamera2D
	if cam == null:
		_speed_label.text = "视口速度: -"
		return
	#低于阈值 = 当前这帧不会通知 layer，灰度显示以便一眼区分
	var below: bool = cam.view_speed < cam.view_speed_min
	if below:
		_speed_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	else:
		_speed_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
	_speed_label.text = "视口速度: %s (%.0f px/s)  阈值 %s%s" % [
			_format_integer(int(cam.view_speed)), cam.view_speed_px,
			_format_integer(int(cam.view_speed_min)),
			"  已跳过" if below else ""]


## 电路 clk 频率滑动条：拖一下就改推进速度，不重编电路、不重建网表。
## 机器人场景写 SWRobotTick.period_sec（一拍 = 一个完整 clk 周期）；
## 逻辑场景写 SWBuildLayerSystem.set_clock_hz（≤30Hz 逐相位推进；更高时系统自己攒成
## 一次批量推进：3000Hz = 每秒 30 次 × 每次 100 拍，具体拍数看 tooltip）。
##
## 刻度用对数：线性铺到 100MHz 的话 1~60Hz 只占 0.00006% 行程，正常速度根本没法微调。
func _build_clock_hz_slider() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	var row := HBoxContainer.new()
	row.name = "ClockHzRow"
	_clock_hz_slider = HSlider.new()
	_clock_hz_slider.min_value = 0.0
	_clock_hz_slider.max_value = 1.0
	_clock_hz_slider.step = 0.001
	_clock_hz_slider.custom_minimum_size = Vector2(110, 0)
	_clock_hz_slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_clock_hz_slider.tooltip_text = "每秒跑多少个完整时钟周期（clk 低+高算一个）。只改推进速度，不改电路行为"
	_clock_hz_label = Label.new()
	_clock_hz_label.mouse_filter = Control.MOUSE_FILTER_PASS
	_clock_hz_label.clip_text = true
	row.add_child(_clock_hz_label)
	row.add_child(_clock_hz_slider)
	box.add_child(row)
	# 固定宽度：数字位数一变（1Hz → 100MHz）标签就会变宽，把滑动条挤得左右跳。
	# 但固定宽度必须真的够宽 —— 写死 92px 装不下「clk 100.00 MHz」，文字被裁掉半截，
	# 看起来就像被滑块盖住了（用户反馈）。宽度按主题字体现算，字体档变了也不会裁。
	_clock_hz_label.custom_minimum_size = Vector2(_clock_hz_text_width(), 0)
	# 先接信号再赋初值：反过来时首帧那一下 _on_clock_hz_changed 会在连接前丢掉
	_clock_hz_slider.value_changed.connect(_on_clock_hz_changed)
	var hz0: float = _read_clock_hz()
	_clock_hz_slider.set_value_no_signal(hz_to_slider(hz0))
	_update_clock_hz_label(hz0)

## 滑动条位置(0..1) ↔ 频率(Hz) 的对数换算。面板与用例共用同一份公式，避免两边各写一套。
func hz_to_slider(hz: float) -> float:
	return log(clampf(hz, CLOCK_HZ_MIN, CLOCK_HZ_MAX) / CLOCK_HZ_MIN) \
			/ log(CLOCK_HZ_MAX / CLOCK_HZ_MIN)

func slider_to_hz(t: float) -> float:
	return CLOCK_HZ_MIN * pow(CLOCK_HZ_MAX / CLOCK_HZ_MIN, clampf(t, 0.0, 1.0))


## 标签定宽的像素值：按「最长的读数」实测字宽（clk 000.00 MHz），随主题字体大小自适应。
## 定宽是为了数字位数变化时滑块不横跳；但必须真的够宽，否则文字被裁掉（看起来像被滑块盖住）。
func _clock_hz_text_width() -> float:
	var f: Font = _clock_hz_label.get_theme_font("font")
	if f == null:
		return 132.0
	var fs: int = _clock_hz_label.get_theme_font_size("font_size")
	return ceilf(f.get_string_size("clk 000.00 MHz", HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x) + 10.0

func _on_clock_hz_changed(t: float) -> void:
	var hz: float = slider_to_hz(t)
	_val_pending[OPT_CLOCK_HZ] = hz
	_flush_clock_hz(hz)
	# 标签必须在这里直接刷新：_flush 只有真写进对象时才会清掉待落地值，
	# 系统还没就绪时标签会一直停在旧频率（看起来「拖了没反应」）
	_update_clock_hz_label(hz)


## 每帧保底：任何路径把频率改了（节拍器自己改周期、建筑层被别处 set_clock_hz、
## 或者待落地值刚生效），滑动条位置与文字都要跟着走，不能只在拖动时更新一次
func _sync_clock_hz_ui() -> void:
	if _clock_hz_slider == null:
		return
	var hz: float
	if _val_pending.has(OPT_CLOCK_HZ):
		hz = float(_val_pending[OPT_CLOCK_HZ])
		_flush_clock_hz(hz)
		# 落地了就以真值为准（可能被系统钳住上限）
		if not _val_pending.has(OPT_CLOCK_HZ):
			hz = _read_clock_hz()
	else:
		hz = _read_clock_hz()
	var t: float = hz_to_slider(hz)
	if absf(_clock_hz_slider.value - t) > 0.0005:
		_clock_hz_slider.set_value_no_signal(t)
	_update_clock_hz_label(hz)


## 频率落地：机器人场景写节拍器，其它场景写建筑层。**按场景归属分流**，
## 不能「有节拍器就写节拍器」—— 分屏里右屏电路面板也得能调自己的 clk。
## 调试模式（live_debug_mode）由建筑层 set_clock_hz 自己转进 set_live_debug_hz，
## 这里不另开分支：保证「一个入口，一个分流点」
func _flush_clock_hz(hz: float) -> void:
	if _is_entity_scene():
		var tick = _get_robot_tick()
		if tick != null:
			tick.call("set_period", 1.0 / maxf(hz, CLOCK_HZ_MIN))
			_val_pending.erase(OPT_CLOCK_HZ)
			return
	var sys := _get_build_system()
	if sys != null and sys.has_method("set_clock_hz"):
		sys.set_clock_hz(hz)
		_val_pending.erase(OPT_CLOCK_HZ)


## 当前生效的 clk 频率（Hz）：机器人节拍器优先，否则建筑层系统。读不到时给 30（逻辑场景默认）。
## 分屏调试（live_debug_mode）读右屏自己的调试频率（live_debug_hz，≤1kHz）——
## 不能读 _clock_hz：那是整屏电路界面的频率，分屏里没在跑。
func _read_clock_hz() -> float:
	# 机器人场景读节拍器，其它场景读建筑层：与 _flush_clock_hz 同一套分流口径
	if _is_entity_scene():
		var tick = _get_robot_tick()
		if tick != null:
			var p: float = float(tick.get("period_sec"))
			if p <= 0.0:
				return CLOCK_HZ_MIN
			return clampf(1.0 / p, CLOCK_HZ_MIN, CLOCK_HZ_MAX)
	var sys := _get_build_system()
	if sys != null and bool(sys.get("live_debug_mode")):
		if sys.has_method("get_live_debug_hz"):
			return clampf(float(sys.call("get_live_debug_hz")), CLOCK_HZ_MIN, 1000.0)
		return clampf(float(sys.get("live_debug_hz")), CLOCK_HZ_MIN, 1000.0)
	if sys != null and sys.has_method("get_clock_hz"):
		var hz: float = clampf(sys.get_clock_hz(), CLOCK_HZ_MIN, CLOCK_HZ_MAX)
		if hz > 0.0:
			return hz
	return 30.0


## 标签只写频率：后面的「N 拍/次」「帧率上限」会把这一行撑宽、把滑块挤歪，
## 拍数信息在 tooltip 里看（或看 FPS 行）就够了。
func _update_clock_hz_label(hz: float) -> void:
	if _clock_hz_label == null:
		return
	# 上千赫换单位：100000 Hz 这个长度会把这一行撑出去；MHz/GHz 档复用 _format_hz
	_clock_hz_label.text = "clk " + _format_hz(hz)
	#「一次跑几拍」这种信息挤在标签里会把行宽撑变、滑块来回跳，改放 tooltip
	if _clock_hz_slider != null:
		var tip := "每秒跑多少个完整时钟周期（clk 低+高算一个）。只改推进速度，不改电路行为"
		var sys := _get_build_system()
		#分屏调试：这里调的是右屏自己的推进频率，与「一次跑几拍」的整屏口径无关
		if sys != null and bool(sys.get("live_debug_mode")):
			tip = "调试刷新率：分屏右屏按这个频率自己推进（JIT 子线程 / 每帧一拍）。\n" \
					+ "调低它，元件状态才跟得上帧刷新"
		elif _get_robot_tick() == null and sys != null and sys.has_method("get_cycles_per_step"):
			var n: int = int(sys.get_cycles_per_step())
			if n > 1:
				tip += "\n当前一次推进 %d 个完整周期" % n
				# 单帧预算会把拍数压小：把「想要多少、真跑多少」摊开，和实际刷新率对得上
				if sys.has_method("get_last_cycles"):
					var ran: int = int(sys.call("get_last_cycles"))
					if ran > 0 and ran < n:
						tip += "（受单帧预算限制，实跑 %d）" % ran
		_clock_hz_slider.tooltip_text = tip


## 面板上的「TC 事件内核」开关：与时序面板的同名开关共用全局旗标 SWDefine.tc_sim_enabled。
## 各 bundle 下一拍懒同步换心（寄存器状态搬运、不倒带）；两处勾选态经旗标互相同步。
## 放在 clk 滑条正下方：调频与换内核都是「电路怎么推进」的设置，找的速度快。
func _build_tc_kernel_check() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_tc_kernel_check = CheckButton.new()
	_tc_kernel_check.name = "TcKernelCheck"
	_tc_kernel_check.text = "TC 事件内核（门级离散事件）"
	_tc_kernel_check.tooltip_text = (
			"把电路仿真内核换成 TC 门级离散事件（真门延迟 / 两相寄存器 / 时序分析 / 如实环振）。"
			+ "\n下一拍生效，寄存器状态搬运不倒带；取消勾选回旧逐拍内核。与时序面板里是同一个开关。")
	_tc_kernel_check.mouse_filter = Control.MOUSE_FILTER_PASS
	_tc_kernel_check.set_pressed_no_signal(SWDefine.tc_sim_enabled)
	_tc_kernel_check.toggled.connect(_on_tc_kernel_toggled)
	box.add_child(_tc_kernel_check)
	#紧跟 clk 滑条那一行下面（实际刷新率行被顺次挤到再下一行）
	var row := box.get_node_or_null("ClockHzRow")
	if row != null:
		box.move_child(_tc_kernel_check, row.get_index() + 1)


func _on_tc_kernel_toggled(toggled_on: bool) -> void:
	SWDefine.tc_sim_enabled = toggled_on


## 面板上的「实际刷新率」：节拍器窗口内真跑掉的拍数 / 真实时间。
## 为什么单独一行而不是接在 clk 标签后面：那一行有滑块，标签变宽会把滑块挤得左右跳。
## 与 clk 设定值对齐看：两者相等说明没限速，实际值偏低说明触发了物理帧预算，
## 且降频倍率会标出来。
func _build_actual_hz_label() -> void:
	var box := get_node_or_null("StatsContainer/StatsDisplay")
	if box == null:
		return
	_actual_hz_label = Label.new()
	_actual_hz_label.mouse_filter = Control.MOUSE_FILTER_PASS
	_actual_hz_label.tooltip_text = (
			"机器人场景：虚拟 = 逻辑上推进的拍率（含快进跳过的拍）；实算 = CPU 真正逐相位算出的拍率。"
			+ "没快进时两者相等。\n电路场景：建筑层按真实时间窗口（0.5s）统计的 clk 周期速率；"
			+ "高频档受单帧预算限制时会低于设定值。\n低于 clk 设定值 = 被限速（慢的是求值，不是设定值错）")
	_actual_hz_label.text = "实际刷新率: -"
	#固定宽度 + 裁切：数字位数变化（1Hz ↔ 3.8GHz）不该把整行挤得左右跳
	_actual_hz_label.custom_minimum_size = Vector2(320, 0)
	_actual_hz_label.clip_text = true
	box.add_child(_actual_hz_label)
	#紧跟在 clk 滑块那一行下面：两者是对照关系
	var row := box.get_node_or_null("ClockHzRow")
	if row != null:
		box.move_child(_actual_hz_label, row.get_index() + 1)


## 实际刷新率刷新。两边都有「真实跑掉多少」的口径，区别只在数据源：
## 机器人场景读节拍器（虚拟/实算双口径）；电路场景读建筑层（它自己在 tick() 里按窗口结算）。
## 两边都取不到（面板被单独实例化 / 系统未就绪）就隐起来。
func _update_actual_hz_label() -> void:
	if _actual_hz_label == null:
		return
	if _is_entity_scene():
		_update_actual_hz_from_tick()
	else:
		_update_actual_hz_from_build()

# 本场景下「实际刷新率」行该不该收：分屏的电路半边没有自己的时钟（与 clk 滑条同一口径，
# 由 _cat_tag_of 统一判定）。_process 每帧都要写 visible，不能绕过分类过滤，否则会把它重新点亮。
func _clock_readout_hidden() -> bool:
	return _cat_tag_of(_actual_hz_label) == CAT_ENTITY

# 机器人场景：节拍器窗口内真跑掉的拍数 / 真实时间
func _update_actual_hz_from_tick() -> void:
	var tick = _get_robot_tick()
	if tick == null or not tick.has_method("get_actual_hz"):
		_actual_hz_label.visible = false
		return
	_actual_hz_label.visible = not _clock_readout_hidden()
	# P7：数据链（LED/MCU）由后台 runner 自己跑，节拍器的「调度拍率」对它不再有意义——
	# 滑条拉到 100MHz 节拍器也报 100MHz，但 runner 的真实拍速受求值成本/等待粒度限制。
	# 有 runner 口径就显示它（并对照设定值标「限速」），没有才回退节拍器口径。
	var tick_running: bool = true
	if tick.has_method("is_running"):
		tick_running = bool(tick.call("is_running"))
	if tick_running and tick.has_method("get_data_link_hz"):
		var link_hz: float = float(tick.call("get_data_link_hz"))
		if link_hz > 0.01:
			var set_hz: float = _read_clock_hz()
			var txt_link := "实际刷新率: %s" % _format_hz(link_hz)
			if set_hz > link_hz * 1.05:
				_actual_hz_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
				var ratio_link: float = set_hz / maxf(link_hz, 0.01)
				txt_link += "  限速 ×%s" % (str(int(round(ratio_link))) if ratio_link >= 100.0 else "%.1f" % ratio_link)
			else:
				_actual_hz_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
			_actual_hz_label.text = txt_link
			return
	var hz: float = float(tick.call("get_actual_hz"))
	var scale: float = 1.0
	if tick.has_method("get_slow_scale"):
		scale = float(tick.call("get_slow_scale"))
	#1.02 而不是 1.0：恢复过程里 slow_scale 会停在 1.0001 这种尾数上，不该标成「限速」
	var limited: bool = scale > 1.02
	if limited:
		_actual_hz_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
	else:
		_actual_hz_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
	# P6 双口径：虚拟（逻辑拍率，含快进跳拍）/ 实算（CPU 真算的拍率）。
	# 没快进时两者相等，只显示一个；快进生效时虚拟≫实算，并列显示让玩家看懂
	# 「逻辑上跑了多快」与「CPU 实际算了多快」的区别。
	var real_hz: float = hz
	if tick.has_method("get_real_hz"):
		real_hz = float(tick.call("get_real_hz"))
	var txt: String
	if hz > real_hz * 1.05 + 0.01:
		txt = "虚拟 %s / 实算 %s" % [_format_hz(hz), _format_hz(real_hz)]
	else:
		txt = "实际刷新率: %s" % _format_hz(hz)
	_actual_hz_label.text = txt + (("  限速 ×%.1f" % scale) if limited else "")

# 电路场景：建筑层按 0.5s 墙钟窗口结算「完整 clk 周期/秒」。
# 没快进的概念：实际低于设定值 = 单帧预算把批量拍数压小了，限速倍数用 设定/实际 算。
func _update_actual_hz_from_build() -> void:
	var sys := _get_build_system()
	if sys == null or not sys.has_method("get_actual_hz"):
		_actual_hz_label.visible = false
		return
	_actual_hz_label.visible = not _clock_readout_hidden()
	var hz: float = float(sys.call("get_actual_hz"))
	if hz <= 0.01:
		# 还没满一个 0.5s 窗口 / 系统暂停：显示占位符而不是一个会让人误会的 0
		_actual_hz_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
		_actual_hz_label.text = "实际刷新率: -"
		return
	var set_hz: float = _read_clock_hz()
	var txt := "实际刷新率: %s" % _format_hz(hz)
	# 5% 以内算达速（窗口量化与帧相位会让读数略低于设定值，不该标成限速）
	if hz < set_hz * 0.95:
		_actual_hz_label.add_theme_color_override("font_color", Color(0.6, 0.6, 0.6))
		# 高频档的倍率可能是几万倍（100MHz vs 几 kHz），小数位纯属噪声
		var ratio: float = set_hz / maxf(hz, 0.01)
		txt += "  限速 ×%s" % (str(int(round(ratio))) if ratio >= 100.0 else "%.1f" % ratio)
	else:
		_actual_hz_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
	_actual_hz_label.text = txt


## 频率文本：上千赫换单位，否则 100000.0 Hz 这个长度会把这一行撑出去。
## P6：快进虚拟频率可达 MHz/GHz（短周期闭环跳 10⁶ 拍），补 MHz/GHz 档。
func _format_hz(hz: float) -> String:
	if hz <= 0.01:
		return "0"
	if hz >= 1000000000.0:
		return "%.2f GHz" % (hz / 1000000000.0)
	if hz >= 1000000.0:
		return "%.2f MHz" % (hz / 1000000.0)
	if hz >= 1000.0:
		return "%.2f kHz" % (hz / 1000.0)
	return "%.1f Hz" % hz


## 机器人节拍器（机器人场景才有；逻辑场景返回 null）。按方法名认，不依赖具体类型
##
## 先看**同层兄弟**（本面板是场景根的子节点，SWRobotTick 也在根下）：
## 用 get_tree().current_scene 取不到时（面板被单独实例化、测试里直接 add_child 场景）
## 会静默失败——拉滑动条看起来一点反应都没有。current_scene 只做兜底。
func _get_robot_tick():
	var parent := get_parent()
	if parent != null:
		var n := parent.get_node_or_null("SWRobotTick")
		if n != null and n.has_method("set_period"):
			return n
	var root := get_tree().current_scene if is_inside_tree() else null
	if root != null:
		var n2 := root.get_node_or_null("SWRobotTick")
		if n2 != null and n2.has_method("set_period"):
			return n2
	return null


## 手持为空且鼠标悬停在建筑物上时，显示建筑物基本信息
func _update_build_tooltip() -> void:
	if build_info_label == null:
		return
	var viewport := get_viewport()
	var mouse_view_pos := viewport.get_mouse_position()
	var show := false
	# 鼠标在统计面板上、正在按住鼠标操作、或手持物品不为空时不显示
	# 收起后 StatsContainer 只有 24x31，但里面那列 StatsDisplay（含按钮）保留整列尺寸，
	# PanelContainer 的鼠标矩形仍是整列：那样鼠标在左上角大片空白里就被当「在面板上」，
	# 地图拖动/建筑悬停全被吃掉。收起时改成只放行按钮那一小块。
	var panel_rect: Rect2 = stats_container.get_global_rect()
	if not _expandMonitor and button != null:
		panel_rect = button.get_global_rect()
	if stats_container != null and stats_container.visible \
			and panel_rect.has_point(mouse_view_pos):
		show = false
	elif Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) \
			or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
		show = false
	elif _hold_layer == null or not _hold_layer.isHoldEmpty():
		show = false
	elif _build_layer == null or _build_layer.sw_build_manager == null:
		show = false
	else:
		var world_pos = SWCommon.GetGlobalPosByViewPos(mouse_view_pos, viewport)
		var grid_pos:Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
		var build:SWBuildItemDefine = _build_layer.sw_build_manager.getBuild(grid_pos)
		if build != null:
			build_info_label.text = _format_build_info(build)
			build_info_label_box.position = _clamp_tooltip_pos(mouse_view_pos)
			show = true
	build_info_label.visible = show


func _format_build_info(build: SWBuildItemDefine) -> String:
	var lines:PackedStringArray = []
	if build.buildDefine:
		lines.append("名称: %s" % build.buildDefine.buildName)
	#接口元件的名字是实例属性（可在 HUD 里改），光看元件定义名分不出 move / rotation
	var _ct:int = build.buildDefine.circuit_component_type if build.buildDefine else 0
	if _ct == SWDefine.CircuitComponentType.EXTERNAL_INPUT \
			or _ct == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		lines.append("接口名: %s" % str(build.get("io_name")))
		lines.append(_port_wiring_text(build))
	lines.append("ID: %d" % build.id)
	lines.append("位置: (%d, %d)" % [build.buildAxisPos.x, build.buildAxisPos.y])
	lines.append("朝向: %s" % _dir_to_text(build.rotation))
	lines.append("类型: %s" % _comp_type_to_text(build.buildDefine.circuit_component_type))
	lines.append("信号: %s" % _build_signal_text(build))
	#1bit 寄存器：两个逻辑输入脚从图标上看不出区别，这里逐个列出方向与实时电平
	if _ct == SWDefine.CircuitComponentType.ONE_BIT_REGISTER:
		var port_text: String = SWExprDescribe.describe_register_ports(build)
		if not port_text.is_empty():
			for port_line: String in port_text.split("\n"):
				lines.append("端口: %s" % port_line)
	#输出接口在分屏里会被「实体镜像」接管（live_level >= 0 时 outputLevel() 直接返回镜像值），
	#而上面「端子」那行读的是本电路 net 的本地电平。两份仿真一旦不同步，同一个框里就会
	#出现「端子: net X (高)」+「信号: 输入低电平」这种自相矛盾 —— 这里把两份值摊开写明来源
	if _ct == SWDefine.CircuitComponentType.EXTERNAL_OUTPUT:
		var live = build.get("live_level")
		if live != null and int(live) >= 0:
			var comp = build.getCircuitCompoent()
			var local_lv: int = -1
			if comp != null and comp.has_method("readLevel"):
				local_lv = int(comp.call("readLevel"))
			lines.append("电平来源: 实体镜像 %d / 本地 %d" % [int(live), local_lv])
	#灯泡：悬空引脚与「接在低电平线上」在 signal_state 上是同一个 LOW，光看「信号」
	#分不出是没接上还是真接到了低电平，这里补一行引脚摘要（悬空方向 + 驱动数）
	if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.LED:
		lines.append(_format_pin_summary(build))
	lines.append("电路: %s" % _circuit_to_text(build.circuit))
	#分阶段重建/孤立电线时 net 可能还没建出来，取组名要先判空
	if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE:
		var wireBuild:SWBuildWire = build as SWBuildWire
		var wireNet:SWNet = wireBuild.getCircuitCompoent().net
		lines.append("WireGroup: %s" % _wire_group_to_text(wireNet.wireGroup if wireNet != null else null))
	elif build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE_BRIDGE:
		var wireBuild:SWBuildWireCross = build as SWBuildWireCross
		var vNet:SWNet = wireBuild.getCircuitCompoent().v_net
		var hNet:SWNet = wireBuild.getCircuitCompoent().h_net
		lines.append("VerticalWireGroup: %s" % _wire_group_to_text(vNet.wireGroup if vNet != null else null))
		lines.append("HorizontalWireGroup: %s" % _wire_group_to_text(hNet.wireGroup if hNet != null else null))
	if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE_TUNNEL:
		var tunnelBuild:SWBuildWireTunnel = build as SWBuildWireTunnel
		lines.append("Tunnel PairId: %d" % tunnelBuild.pairId)
	if build.circuit_on:
		lines.append("电路: 通电")
	return "\n".join(lines)


## 负载（灯泡）引脚摘要：悬空引脚不会产生 net，回填时按 0 处理，
## 所以 tooltip 的「信号」对「悬空」和「接到低电平」都显示低电平；
## 这里把「已连接几个方向 / 高低分布 / 驱动数 / 哪些方向悬空」摊开，接线断点一眼可见。
func _format_pin_summary(build: SWBuildItemDefine) -> String:
	var comp := build.getCircuitCompoent() as SWBuildComponentCircuit
	if comp == null:
		return "引脚: 组件未创建"
	var linked: int = 0
	var high: int = 0
	var low: int = 0
	var drivers: int = 0
	var empty_dirs: PackedStringArray = PackedStringArray()
	for d in 4:
		var net: SWNet = comp.pinNetMap.get(d, null)
		if net == null:
			empty_dirs.append(_dir_to_text(d))
			continue
		linked += 1
		drivers += net.getDrivers().size()
		if net.curSignal == SWDefine.CircuitSignal.HIGH:
			high += 1
		else:
			low += 1
	var text := "引脚: 已连接 %d/4  高 %d / 低 %d  驱动 %d" % [linked, high, low, drivers]
	if not empty_dirs.is_empty():
		text += "  悬空(未接): %s" % ",".join(empty_dirs)
	return text


## 接口元件的接线自检：端子朝哪面、接的是哪根 net、那根 net 现在什么电平。
## 「信号」只说明读到的值；读成低的时候必须能区分「端子悬空」和「真的接在低电平线上」，
## 否则玩家会把接线问题当成电路问题（端子朝左、线却从上下进来，就是这种）
func _port_wiring_text(build: SWBuildItemDefine) -> String:
	var pins = build.buildDefine.build_pin if build.buildDefine != null else null
	if pins == null or pins.is_empty():
		return "端子: -"
	var pin: SWBuildPinDefine = pins[0]
	#元件里的 pin_dir 是本地朝向，世界方向要加上旋转
	var world_dir: int = posmod(int(pin.pin_dir) + int(build.rotation), 4)
	var comp = build.getCircuitCompoent()
	var net: SWNet = null
	if comp != null and comp.pinNetMap != null:
		net = comp.pinNetMap.get(world_dir, null)
	if net == null:
		return "端子: %s  线: 悬空（这一面没有线）" % _dir_to_text(world_dir)
	return "端子: %s  线: net %d (%s)" % [_dir_to_text(world_dir), net.netId,
			"高" if net.curSignal == SWDefine.CircuitSignal.HIGH else "低"]


func _dir_to_text(dir: int) -> String:
	match dir:
		SWDefine.SW_Dir.UP: return "上"
		SWDefine.SW_Dir.RIGHT: return "右"
		SWDefine.SW_Dir.DOWN: return "下"
		SWDefine.SW_Dir.LEFT: return "左"
	return "未知"


func _comp_type_to_text(comp_type: int) -> String:
	match comp_type:
		SWDefine.CircuitComponentType.BUTTON: return "按钮"
		SWDefine.CircuitComponentType.SWITCH: return "开关"
		SWDefine.CircuitComponentType.LED: return "灯泡"
		SWDefine.CircuitComponentType.WIRE: return "电线"
		SWDefine.CircuitComponentType.WIRE_STRAIGHT: return "直线电线"
		SWDefine.CircuitComponentType.WIRE_BENT: return "弯头电线"
		SWDefine.CircuitComponentType.WIRE_BRIDGE: return "桥梁电线"
		SWDefine.CircuitComponentType.NOT_GATE: return "非门"
		SWDefine.CircuitComponentType.WIRE_TUNNEL: return "隧道电线"
		SWDefine.CircuitComponentType.CLOCK: return "时钟"
		SWDefine.CircuitComponentType.ONE_BIT_REGISTER: return "1bit寄存器"
		SWDefine.CircuitComponentType.AND_GATE: return "与门"
		SWDefine.CircuitComponentType.EXTERNAL_INPUT: return "外部输入接口"
		SWDefine.CircuitComponentType.EXTERNAL_OUTPUT: return "外部输出接口"
	return "无"


func _signal_to_text(signal_value: int) -> String:
	match signal_value:
		SWDefine.CircuitSignal.LOW: return "输入低电平"
		SWDefine.CircuitSignal.HIGH: return "输入高电平"
	return "输入无信号"


## 电线类元件的「信号」不能读 signal_state：仿真只把电平写进 net.curSignal
## （CPU/GPU 两内核都维护，连线颜色同口径），电线组件的 setValue 无人调用，
## signal_state 恒为 NONE —— 直接读就是「悬浮电线永远显示输入无信号」。
## 桥梁有竖/横两根独立 net，摊开写；其余元件仍走 signal_state。
func _build_signal_text(build: SWBuildItemDefine) -> String:
	var comp := build.getCircuitCompoent()
	if comp is SWBuildComponentCircuitWireCross:
		var cross := comp as SWBuildComponentCircuitWireCross
		return "竖 %s / 横 %s" % [_net_signal_text(cross.v_net), _net_signal_text(cross.h_net)]
	if comp is SWBuildComponentCircuitTunnel:
		return _net_signal_text((comp as SWBuildComponentCircuitTunnel).net)
	if comp is SWBuildComponentCircuitWire:
		return _net_signal_text((comp as SWBuildComponentCircuitWire).net)
	return _signal_to_text(build.signal_state)


func _net_signal_text(net: SWNet) -> String:
	if net == null:
		return "无信号（未连网）"
	match net.curSignal:
		SWDefine.CircuitSignal.HIGH: return "高电平"
		SWDefine.CircuitSignal.LOW: return "低电平"
	return "无信号（无驱动）"

func _circuit_to_text(circuit: SWDefine.SWCircuitData) -> String:
	if circuit:
		return str(circuit.circuitID)
	return "无电路"

func _wire_group_to_text(wiregroup:SWDefine.SWWireGroup) -> String:
	if wiregroup:
		return str(wiregroup.wireGroupID)
	return "无WireGroup"

## 提示框跟随鼠标，超出视口边缘时翻转到另一侧
func _clamp_tooltip_pos(mouse_pos: Vector2) -> Vector2:
	var offset := Vector2(16, 16)
	var pos := mouse_pos + offset
	var vp_size := get_viewport().get_visible_rect().size
	var label_size := build_info_label.get_combined_minimum_size()
	if pos.x + label_size.x > vp_size.x:
		pos.x = mouse_pos.x - label_size.x - 8
	if pos.y + label_size.y > vp_size.y:
		pos.y = mouse_pos.y - label_size.y - 8
	return pos


func _set_layer_visible_recursive(node: Node, is_visible: bool) -> void:
	if node is ColorRect:
		return
	if node is CanvasItem:
		(node as CanvasItem).visible = is_visible
	for child in node.get_children():
		if child is Node:
			_set_layer_visible_recursive(child, is_visible)


# 收起态的面板尺寸（只留展开按钮那一块）。
# 为什么不是 24x31：PanelContainer 的 stylebox 是二十来像素的边距，
# 24 宽会把按钮整个挤到面板外（面板看起来只剩一条空条、没有「→」）。
const COLLAPSED_SIZE := Vector2(52, 34)


func expandMonitor(expand: bool) -> void:
	# 收起态只留「→」小按钮：StatsDisplay 整列要跟着一起藏，
	# 否则收起后只剩按钮、展开后按钮与条目一起消失（面板等于看不见）
	if stats_display != null:
		stats_display.visible = expand
	fps_label.visible = expand
	memory_label.visible = expand
	object_label.visible = expand
	draw_label.visible = expand
	if build_count_label != null:
		build_count_label.visible = expand
	if chunk_count_label != null:
		chunk_count_label.visible = expand
	if redraw_chunk_label != null:
		redraw_chunk_label.visible = expand
	log_btn.visible = expand
	# 场景专有开关（垂直同步/异步加载/地图显示/建筑信息/跟随电平）：同样记「想要」，
	# 由分类过滤决定本场景是否显示，而不是无脑跟着展开全亮
	for node in _scene_only_members():
		var c := node as Control
		if c != null:
			_cat_ok(c, expand, "")
	# 分类条目（实体层专有）记「想要」而不是直接写 visible：
	# 纯电路场景里它们必须始终藏着，收起再展开也不能被点亮
	if _clear_ents_btn != null:
		_cat_ok(_clear_ents_btn, expand, CAT_ENTITY)
	# 实际刷新率行：两侧都有读数（机器人读节拍器 / 电路读建筑层），只按「本场景有没有」判，
	# 分屏电路那半边在 _cat_tag_of 里单独收起
	if _actual_hz_label != null:
		_cat_ok(_actual_hz_label, expand, "")
	# clk 滑条行：单场景里两侧各管各的推进速度（机器人写 SWRobotTick，电路写建筑层
	# set_clock_hz）都显示；分屏里电路那半边由机器人节拍驱动，没有自己的 clk（见 _cat_tag_of）
	if _clock_hz_slider != null and _clock_hz_slider.get_parent() is Control:
		_cat_ok(_clock_hz_slider.get_parent() as Control, expand, "")
	if not expand and build_info_label != null:
		build_info_label.visible = false
	if _speed_label != null:
		_speed_label.visible = expand
	if _tc_kernel_check != null:
		_tc_kernel_check.visible = expand
	_apply_category_visibility()
	if stats_container != null:
		stats_container.custom_minimum_size = Vector2.ZERO
		if expand:
			call_deferred("_apply_expanded_size")
		else:
			call_deferred("_apply_collapsed_size")
	if button != null:
		button.text = "→" if not expand else "←"
		# 收起态：那一列统计整体不显示，按钮若还按整列宽去排，会被排到屏幕右侧看不见；
		# 这里把按钮压成按钮自身尺寸（godot 的 Button 会按文字重算最小尺寸）
		button.custom_minimum_size = Vector2.ZERO
		if not expand and button.size_flags_horizontal != Control.SIZE_SHRINK_END:
			button.size_flags_horizontal = Control.SIZE_SHRINK_END
		if expand and button.size_flags_horizontal != Control.SIZE_SHRINK_BEGIN:
			button.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN


func _apply_collapsed_size() -> void:
	if stats_container == null:
		return
	# 只收容器、不收内容：整列统计仍然全部布局（按钮排在它平常那一行），
	# 容器用 clip_contents 只露出左上角那一块。
	# 为什么不能收内容：这列是 VBox，Item 关闭可见性后不占槽位，
	# 按钮会被排到最顶上、又整颗被 stylebox 边距/角标裁掉 —— 面板看起来「没有了」
	stats_container.clip_contents = true
	stats_container.offset_right = stats_container.offset_left + COLLAPSED_SIZE.x
	stats_container.offset_bottom = stats_container.offset_top + COLLAPSED_SIZE.y
	stats_container.size = COLLAPSED_SIZE
	# PanelContainer 只按最小尺寸撑开子节点、不会帮它收缩回容器大小，
	# 而子节点一旦自己被改小，PanelContainer 下一帧又会按它的最小尺寸重新撑回去。
	# 所以这里不动布局，只把内容整体挪到左上角、统一 clip：
	# 按钮原本排在整列最右边那颗圆角角标上（会被裁掉），挪到 0,0 才看得见
	if stats_display != null:
		stats_display.position = Vector2.ZERO
		# 整列保持隐藏（它一显示，VBox 就会按可见条目把按钮排到列尾）
	if button != null:
		# 但 VBox 里的子节点一旦不可见就不画，所以按钮在这里临时脱离这一列：
		# 直接由 StatsContainer 排到左上角，收起态才有那颗「→」可点。
		# 展开时再挂回列里（见 _apply_expanded_size）
		if button.get_parent() == stats_display:
			stats_display.remove_child(button)
			stats_container.add_child(button)
		button.visible = true
		button.custom_minimum_size = COLLAPSED_SIZE
		button.size = COLLAPSED_SIZE
		button.position = Vector2.ZERO


func _apply_expanded_size() -> void:
	if stats_container == null or not _expandMonitor:
		return
	stats_container.clip_contents = false
	# 收起态按钮临时挂到容器上当「→」用，展开时挂回统计列的最上面
	if button != null and stats_display != null and button.get_parent() == stats_container:
		stats_container.remove_child(button)
		stats_display.add_child(button)
		stats_display.move_child(button, 0)
		button.custom_minimum_size = Vector2.ZERO
	# 统计行是分批挂上来的（clk 滑条 / TC 开关 / 实际刷新率都在统计列建好之后才加）：
	# 子列的最小尺寸缓存不刷新的话，面板会停在「只有前几行」那次的高度，
	# 后加的行就画到面板外面（被底部工具栏盖住，看起来像丢了）
	if stats_display != null:
		stats_display.update_minimum_size()
	var want: Vector2 = stats_container.get_combined_minimum_size()
	# 锚左上角的 Control 改尺寸必须连带改 offset_right/offset_bottom：
	# 只写 size 的话，容器下一帧布局会按旧 offset 把它裁回去（面板只剩第一行）
	stats_container.offset_right = stats_container.offset_left + want.x
	stats_container.offset_bottom = stats_container.offset_top + want.y
	stats_container.size = want


func _on_button_pressed() -> void:
	_expandMonitor = not _expandMonitor
	expandMonitor(_expandMonitor)
