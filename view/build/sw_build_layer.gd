class_name SWBuildLayer extends SWLayer

@onready var sw_draw_manager: SWDrawManager = $SWDrawManager

# 图层是否由装配层（SWLayerManager）托管：由 SWLayer._enter_tree 置位。
#
# 设计理由：本图层自己 _ready 就能跑（拖进场景直接能用），但**不能**自己去碰
# 命令系统与事件总线——那是模块的事。只有当装配层把它收进 SWLayerManager、
# 由 SWLayerManager 建好对应的 SWBuildModule 之后，"图层内部发出的信号"才应该
# 转成总线事件。用一个 has_method 能探测的标记位而不是直接引用 SWLayerManager，
# 是为了让 view/build 不依赖 core/manager（保持单向依赖：装配层 -> 图层）。
var managed_by_layer_manager: bool = false

func create_layer_system() -> SWLayerSystem:
	return SWBuildLayerSystem.new()

func _ready() -> void:
	sw_draw_manager.set_name("buildDrawManager")
	sw_draw_manager.setDrawMode(SWDefine.GridDrawMode.ByContent)
	sw_draw_manager.useName = "Content"
	# 内容变化（放置/删除/连线/加载）走 updataChunks 整块重建前，
	# 先把电路求值翻转的 net 电平写进信号纹理，防几何重建后首帧显示旧电平
	sw_draw_manager.signal_sync_cb = _sync_dirty_net_textures
	# 视口变化 → 电路视野裁剪：视野外的电线与非门不刷显示，整条不可见的电路也不求值
	sw_draw_manager.view_rect_cb = _sync_circuit_view_rect
	# 托管模式下把系统的事件信号转成总线事件（详见下方 region 注释）
	#⚠ 不能在这里同步调用：子节点 _ready 先于父节点（SWLayerManager）跑，
	#  此刻 layer_system 还是 null，早装会静默不生效。延后一帧等装配层接上系统。
	call_deferred("_install_module_hooks")


# =========================================================
# 托管模式：把本图层系统的事件信号转成总线事件
# =========================================================
# 与 SWHoldLayer 同一套做法，理由见那边的注释：装配层在本图层 _ready **之后**
# 才建模块，模块来不及连上一个还不存在的系统；由"拥有信号的一端"负责转发，
# 时序天然成立。两边都转会导致事件重复投递，所以用 _layer_bridges_module() 二选一
# （判定规则写在模块里，图层只管"托管了才转"）。
const BUILD_SIGNAL_FORWARDS := preload("res://core/event_bus/sw_build_signal_forward.gd")
const LAYER_MANAGER := preload("res://core/manager/sw_layer_manager.gd")

const SIGNAL_BRIDGE := preload("res://core/event_bus/sw_signal_bridge.gd")
var _hooked_system: SWLayerSystem = null
var _module_hooks: Array = []

## 安装转发（幂等）。
func _install_module_hooks() -> void:
	if not managed_by_layer_manager:
		return
	if _hooked_system != null or layer_system == null:
		return
	_hooked_system = layer_system
	for signal_name: StringName in BUILD_SIGNAL_FORWARDS.LIST:
		if not _hooked_system.has_signal(signal_name):
			continue
		var cb := SIGNAL_BRIDGE.make(_hooked_system, signal_name, Callable(self, "_forward_publish"))
		_hooked_system.connect(signal_name, cb)
		_module_hooks.append({ "signal": signal_name, "callable": cb })

## 卸载转发（图层退出树时，此时系统对象仍有效）。
func _remove_module_hooks() -> void:
	if _hooked_system != null:
		for row: Dictionary in _module_hooks:
			var cb: Callable = row["callable"]
			if _hooked_system.is_connected(row["signal"], cb):
				_hooked_system.disconnect(row["signal"], cb)
	_module_hooks.clear()
	_hooked_system = null

## 统一转发入口：翻译规则在建筑层模块里（唯一实现）。
func _forward_publish(key: StringName, a = null, b = null, c = null) -> void:
	var module = LAYER_MANAGER.find_module_of(self)
	if module != null and module.has_method("_publish_signal"):
		module.call("_publish_signal", key, a, b, c)

func _exit_tree() -> void:
	#场景树内部搬迁（分屏接管/返回全屏）：钩子不能拆，重入树不会再走 _ready
	if not SW_SESSION.relocating_scene:
		_remove_module_hooks()
	super._exit_tree()

# 把绘制层的视口范围（区块对齐 + 卸载余量圈）交给电路侧
func _sync_circuit_view_rect() -> void:
	var control := sw_circuit_control
	if control != null:
		control.set_view_rect(sw_draw_manager.get_keep_rect())

# 内容路径的信号纹理同步：消费本轮求值翻转的 net（低频，每次遍历几百个以内）。
# 帧槽（LED/寄存器/非门/按钮亮灭）可能独立标脏：nets 为空但纹理脏时也要 flush。
func _sync_dirty_net_textures() -> void:
	var control := sw_circuit_control
	if control == null:
		return
	var tex:SWSignalTexture = SWSignalTexture.instance
	if tex == null:
		return
	var nets:Dictionary = control.takeDirtyNets()
	for net in nets:
		if net == null or net.netId < 0:
			continue
		if net.curSignal != net.paintedSignal:
			tex.set_level(net.netId, net.curSignal == SWDefine.CircuitSignal.HIGH)
			net.paintedSignal = net.curSignal
	tex.flush()

# 由 SWBuildLayerSystem 在 attach_view 时注入：渲染层需要同一个 build_manager
# 去查 getBuildCountByChunkPos / getBuildsByChunkPos
func attach_build_manager(build_manager:SWBuildManager) -> void:
	sw_draw_manager.setBuildManager(build_manager)
	
# 兜底：万一系统侧没注入（顺序问题 / 单独实例化 / 测试），这里再补一次
func _ensure_build_manager() -> void:
	if sw_draw_manager.sw_build_manager != null:
		return
	var system := layer_system as SWBuildLayerSystem
	if system != null and system.build_manager != null:
		sw_draw_manager.setBuildManager(system.build_manager)
		
func refresh_builds(builds: Array,geomDirty:bool = true) -> void:
	if builds.is_empty():
		return
	var chunk_positions: Array[Vector2i] = []
	var seen: Dictionary[Vector2i, bool] = {}
	for build in builds:
		if build == null:
			continue
		if geomDirty:
			build.markRenderPartsDirty()
		else:
			build.markColorDirty()
		var chunk_pos := SWCommon.GetChunkPos(build.buildAxisPos)
		if not seen.has(chunk_pos):
			seen[chunk_pos] = true
			chunk_positions.append(chunk_pos)
	sw_draw_manager.updataChunks(chunk_positions)
	
func refresh_all() -> void:
	_ensure_build_manager()
	sw_draw_manager.updataAllChunks()
	sw_draw_manager.on_view_rect_changed()

func on_view_rect_changed(viewRect:Rect2,speedVec:Vector2) -> void:
	_ensure_build_manager()
	sw_draw_manager.on_view_rect_changed(viewRect,speedVec)
	super.on_view_rect_changed(viewRect,speedVec)
	
# ---- 迁移期兼容转发：让 CircuitTestHarness / 旧 UI 不改也能跑 ----
var sw_build_manager: SWBuildManager:
	get:
		var system := layer_system as SWBuildLayerSystem
		return system.build_manager if system != null else null
		
var sw_circuit_control: SWCircuitControl:
		get:
			var system := layer_system as SWBuildLayerSystem
			return system.circuit_control if system != null else null
		
func load_save_data(data: Dictionary) -> void:
	var system := layer_system as SWBuildLayerSystem
	if system != null:
		system.load_save_data(data)

func getNotifyChunkPosArr(builds:Array[SWBuildItemDefine], geomDirty:bool = true) -> Array[Vector2i]:
	var system := layer_system as SWBuildLayerSystem
	if system != null:
		return system.getNotifyChunkPosArr(builds,geomDirty)
	return []
