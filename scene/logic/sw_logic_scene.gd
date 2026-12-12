class_name SWLogicScene extends Node
#跨场景会话：从机器人面板「修改电路」过来时，待加载存档名存在这里
const SESSION := preload("res://data/session/sw_session.gd")
#电路文件管理器：新建脚本的类名不在 headless 的全局类缓存里，一律走 preload
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")
@onready var sw_camera_2d: SWCamera2D = $SWCamera2D
@onready var sw_layer_manager: SWLayerManager = $SWLayerManager

var system_manager: SWSystemManager = null
var camera_system: SWCameraSystem = null
var render_system :SWRenderSystem = null
#建筑层系统引用：必须在 _ready 里抓住。SWLayerManager._exit_tree 会把 buildSystem 置空，
#而子节点的 _exit_tree 先于父节点执行，退出时再从 sw_layer_manager.buildSystem 取就是 null
var build_system: SWBuildLayerSystem = null
#引擎内核（事件总线 / 命令分发器 / 模块注册表）：建筑层与手持层模块注册在这里
var engine_kernel: SWSceneKernel = null
#视野是不是已经从存档还原过（open_circuit / load_save_by_name 里的 apply_viewport）。
#_init_camera_view 那次默认缩放在它之后跑，会把还原的偏移和缩放拽回默认档
var _view_from_save: bool = false
#_ready 已经跑过（说明这个场景至少创建完了一遍），之后的 _enter_tree 才是「重新挂进树」。
#分屏壳把右屏 instantiate 完再 add_child：那时 _ready 里的 call_deferred 可能已经空了跑过
var _enter_tree_pending: bool = false

func _init() -> void:
	# 跨场景单例（贴图 / 对象池）统一由 SWSceneParts 初始化，与 SWRobotScene 同口径
	SWSceneParts.ensure_singletons(Callable(self, "_refresh_texture_uniforms"))
	system_manager = SWSystemManager.new()
	camera_system = SWCameraSystem.new()
	render_system = SWRenderSystem.new()

# 纹理扩容/调色板重建后刷新全部共享材质 uniform（遍历 MESH_GROUP）
func _refresh_texture_uniforms() -> void:
	if is_inside_tree():
		get_tree().call_group(SWAtlas.MESH_GROUP, "_resetShaderUniforms")

func _ready() -> void:
	camera_system.enable = true
	camera_system.attach_camera(sw_camera_2d)
	system_manager.add_system(camera_system)
	#system_manager.add_system(render_system)
	for layer in sw_layer_manager.layers:
		sw_camera_2d.addLayerNotify(layer)
	system_manager.start()
	#引擎内核：建筑层/手持层的命令与事件都挂在这里（图层管理器已在这之前建好系统）
	_boot_engine_kernel()
	#图层管理器的 _ready（子节点先跑）已经把建筑层系统建好，这里只是把引用留住
	if sw_layer_manager != null:
		build_system = sw_layer_manager.buildSystem
	# 电路界面开启「子线程 JIT 接管」：带内置时钟元件的电路编译成机器码后由子线程
	# 一直跑，主线程每帧只读状态快照回填显示（见 circuit/sim/sw_jit_runner.gd）。
	# 只在本场景开：机器人场景与测试台默认走主线程路径（「等 N 帧断言第 N 拍」的口径
	# 与子线程自有节拍冲突）。
	if build_system != null and build_system.circuit_control != null:
		build_system.circuit_control.jit_runner_enabled = true
	
	# 性能面板归属：本场景是纯电路编辑器（没有实体层）。不显式声明的话面板按
	# 「归属未知→当机器人场景」处理，会把电路专有的「电线/非门跟随电平」开关藏掉，
	# clk 滑条也会误走机器人节拍器分支（本场景没有 SWRobotTick，写了等于没写）。
	var perf := get_node_or_null("SWPerformanceMonitor")
	if perf != null and perf.has_method("set_scene_kind"):
		perf.set_scene_kind(false)
	# 延后一帧再初始化视野，避免窗口尺寸/相机等信息尚未稳定导致首帧加载不完整
	call_deferred("_init_camera_view")
	# 机器人面板点「修改电路」过来：把目标存档读进来再让玩家改
	call_deferred("_load_pending_save")
	# 场景本身进树了（分屏壳 add_child 之后）：这时候才谈得上读档 / 初始化视野
	_enter_tree_pending = true

#进树后补一次：视野初始化 + 读档。分屏壳是 instantiate 完才 add_child 的，
#_ready 里那两发 call_deferred 有可能在进树前就执行掉（相机 get_viewport() 为 null，
#层管理器 get_tree() 也为 null），这里兜住
func _enter_tree() -> void:
	#_ready 还没跑（第一次进树）：那时上面两件事会由 _ready 里的 call_deferred 发起
	if not _enter_tree_pending:
		return
	_enter_tree_pending = false
	if not _view_from_save:
		call_deferred("_init_camera_view")
	#放到最后：_load_pending_save 里可能 await 一整轮读档
	call_deferred("_load_pending_save")
	
# 固定逻辑 tick 驱动：时钟元件、电路批处理等 tick 系统靠这里跑
func _physics_process(delta: float) -> void:
	if system_manager != null:
		system_manager.tick(delta)
		
func _process(delta: float) -> void:
	if system_manager:
		system_manager.frame(delta)
		
func _init_camera_view() -> void:
	#视野已经由读档落地过（open_circuit / _load_pending_save 里的 apply_viewport）就别再动：
	#这里那次默认缩放会把还原的偏移和缩放一起拽回默认档，
	#表现就是「打开电路永远跳到默认视角、保存时的视口没还原」
	if _view_from_save:
		return
	#相机还没进树（分屏壳里的右屏是 instantiate 之后才 add_child 的，
	#而 call_deferred 可能在那之前就跑）：等真正进树再做这一遍，
	#否则 get_viewport() 是 null 会抛错
	if not is_inside_tree() or sw_camera_2d == null or not sw_camera_2d.is_inside_tree():
		return
	# 保持原有缩放逻辑，同时在视口尺寸稳定后触发一次完整的视野刷新。
	# 开局这次必须**立即到位**（instant）：要的是那一遍完整刷新，
	# 跑过渡的话首屏区块得等 0.18s 才加载
	sw_camera_2d._on_zoomCom_zoom(Vector2(0,-1), true)

# 消费 SWSession 里的「待加载存档」：成功则顺带记下当前存档名（保存对话框回填用）。
# .swcir 与存档同名，所以机器人面板上的电路文件名就是这里的存档名。
# 必须等进了树再读：读档要挂进度窗（get_tree().root.add_child）并 await process_frame，
# 分屏壳是 instantiate 完才 add_child 的，_ready 里那发 call_deferred 可能赶在进树之前，
# 那时 get_tree() 是 null —— 就是 "Parameter data.tree is null" 那条报错
func _load_pending_save() -> void:
	var name: String = SESSION.take_pending_load()
	if name.is_empty():
		return
	# 没进树就把「待加载」放回去，等 _enter_tree 再来一趟。
	# 放回去而不是直接 return：这个意图是跨场景存着的，丢掉就再也读不出来了
	if not is_inside_tree() or sw_layer_manager == null or not sw_layer_manager.is_inside_tree():
		SESSION.pending_load_save = name
		return
	# 新建电路：这个名字还没有存档，到这里就是要一张白纸。
	# 只把名字记成「当前存档」——后面两件事都靠它取名字：
	#   _mark_circuit_edited 要按存档名打「结构改过」标记，
	#   _export_edited_circuit 要按同一个名字导出 .swcir。
	# 不记的话玩家画了电路、退出时没有标记可导，等于白画。
	if SESSION.take_pending_new(name):
		SESSION.current_save_name = name
		print("[LogicScene] 新建电路: ", name)
		return
	if not SWSaveManager.save_exists(name):
		push_warning("[LogicScene] 要修改的存档不存在: " + name)
		return
	if sw_layer_manager == null:
		push_warning("[LogicScene] 没有 SWLayerManager，无法自动读档")
		return
	await sw_layer_manager.load_save_by_name(name)
	#读档里已经 apply_viewport 过了：记一笔，别再被默认视野初始化覆盖
	_view_from_save = true

func _exit_tree() -> void:
	#分屏期间退出：保存由分屏壳的「应用到机器人」负责。壳没保存就说明是「不保存返回」，
	#这里不能自己把改动偷偷导出（正常返回时壳已清空标记，这里只是兜底兜住异常释放顺序）
	if SESSION.split_mode:
		SESSION.edited_save = ""
	else:
		#先导出再掉单例：导出要读建筑表的当前结构（单独电路场景仍按退出即保存的旧口径）
		_export_edited_circuit()
	#分屏时对象池是与机器人场景共用的，清池交给壳做，
	#这里清掉会把还在跑的那一边的区块数据全抽走
	if not SESSION.split_mode:
		SWObjectPool.ClearSWChunkDataObject()
	#引擎内核停模块（逆序）：建筑层/手持层退订事件、注销命令，防止残留订阅打到已释放对象
	if engine_kernel != null:
		engine_kernel.system_manager = null
		engine_kernel.stop()

#分屏壳取建筑层系统/相机用（导出、读档前需要先问它有没有东西可导）
func get_build_system() -> SWBuildLayerSystem:
	return build_system


## 装配引擎内核：建总线/分发器/注册表并启动已注册模块。
## 与 SWRobotScene 同构（两个场景各有一份内核，分屏时互不干扰）。
func _boot_engine_kernel() -> void:
	engine_kernel = SWSceneParts.ensure_kernel(self)
	if engine_kernel == null:
		push_error("[LogicScene] 引擎内核不可用：命令系统与事件总线将全部失效")
		return
	engine_kernel.setup()
	engine_kernel.system_manager = system_manager
	#把装配层已建好的业务模块（手持层）交给内核注册。
	#必须在 start() 之前：注册表的 start_all() 只启动"当时已注册"的模块
	if sw_layer_manager != null:
		sw_layer_manager.register_modules_to(engine_kernel)
	engine_kernel.start()

#分屏右侧当前打开的是哪条电路（= 存档名）。空串 = 空白 / 还没打开任何电路。
#分屏壳用它判断「点的那台是不是已经在右边开着了」，是就不重载
func get_current_circuit() -> String:
	return SESSION.current_save_name

#本场景的相机。**必须优先用场景自带的 $SWCamera2D**：分屏换电路时新场景刚
#add_child，此刻视口里「当前相机」还是上一份场景那台（要到帧末才释放），
#照着 get_camera_2d() 找会把存档视野写到别人的相机上，新场景自己停在默认档。
func _view_camera() -> SWCamera2D:
	if sw_camera_2d != null:
		return sw_camera_2d
	var cam = get_viewport().get_camera_2d() if is_inside_tree() else null
	if cam is SWCamera2D:
		return cam
	return null


# ===== 分屏壳切电路专用入口 =====
# 为什么不用 _load_pending_save + load_save_by_name：那条路是「从机器人面板进来」的一次性流程，
# 里面有进度窗、还会分帧 await（一张小电路也要等好几帧才出来）。分屏里是「点一下就要看到」，
# 这里直接同步读建筑表重建，不弹窗、不等帧。
# 返回是否真的打开了；失败时右屏保持原样。
func open_circuit(file_name: String) -> bool:
	if file_name.is_empty():
		return false
	if build_system == null:
		return false
	#切之前不保存：旧那条的未保存改动直接丢弃（分屏是浏览用法）
	SESSION.edited_save = ""
	var data: Dictionary = SWSaveManager.load_builds(file_name)
	if data.is_empty():
		#只有 .swcir 没有存档（比如新建完还没保存）：给一张白纸，名字照样记成它。
		#不这么兜的话玩家点这类电路会看到右屏一动不动，像按钮坏了
		SESSION.current_save_name = file_name
		print("[LogicScene] 电路没有建筑存档，按空白打开: " + file_name)
		return true
	build_system.load_save_data(data)
	var cam := _view_camera()
	SWSaveManager.apply_viewport(cam, data)
	#当场把这台相机扶成当前：分屏里上一份场景的相机还没死，不抢的话
	#还原好的视野只有当帧生效，下一帧又回到别人那台（默认位置）
	if cam != null and is_inside_tree():
		cam.make_current()
		#_init_camera_view 原本靠那次默认缩放触发「完整视野刷新」；
		#这里视野是还原的、不能再缩一次，就自己补一遍（等视口尺寸定下来再补更稳）
		cam.call_deferred("view_rect_changed")
	#记一笔：这次视野是存档给的，_init_camera_view 别再用默认缩放覆盖
	_view_from_save = not data.get("viewport", {}).is_empty()
	SESSION.current_save_name = file_name
	SESSION.edited_save = ""
	return true


# 分屏壳「新建电路」：空白场景本来就没东西，只需要把名字记成当前存档
#（保存 / 退出导出 / 结构改动标记都按这个名字走）
func start_blank_circuit(save_name: String) -> void:
	SESSION.current_save_name = save_name
	SESSION.edited_save = ""

#tag 退出时导出改过的电路
#玩家改过结构就把**当前**结构写回同名 .swcir：机器人场景回来要按最新电路重绑。
#不能等玩家点保存——「改完直接返回」才是最常见的操作，用户明确定下了这个口径。
#返回导出的 .swcir 路径（空串 = 没导出）：分屏壳的「应用到机器人」也走这一条
func _export_edited_circuit() -> String:
	var save_name: String = SESSION.take_edited_save()
	if save_name.is_empty():
		return ""
	if build_system == null or build_system.build_manager == null:
		return ""
	var builds: Array = []
	for build in build_system.build_manager.getAllBuilds():
		if build != null and not build.bIsToBeRemoved():
			builds.append(build)
	var path: String = CIR_MANAGER.export_all(save_name, builds)
	if path.is_empty():
		print("[LogicScene] 电路结构已改，但没有可导出的接口电路（旧文件已清掉）: " + save_name)
	else:
		print("[LogicScene] 电路结构已改，已导出: " + path)
		# 这条电路是「新建」来的、之前没有存档：补一份建筑表，只写这一次。
		# 不补的话下次从绑定面板点「修改电路」会被「存档不存在」挡住，
		# 而 .swcir 是导出物、读不回元件结构，那条电路就再也改不了了。
		# viewport 传 null：退出阶段抓缩略图既慢又不稳，面板也用不到它
		if not SWSaveManager.save_exists(save_name):
			if SWSaveManager.save_builds(save_name, builds, null, {}):
				print("[LogicScene] 新电路已补存建筑表: " + save_name)
	return path
