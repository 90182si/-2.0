class_name SWSceneParts extends RefCounted

# ==============================================================================
# 文件：core/runtime/sw_scene_parts.gd
# 用途：场景公共部件装配器。把三个场景（机器人 / 逻辑 / 分屏）原先各自在 `_init()` 里
#       手写的"跨场景单例初始化"与"引擎内核定位"收敛到一处。
#
# 依赖：
#   - core/runtime/sw_scene_kernel.gd（场景内核）
#   - render/texture/sw_style_texture.gd、sw_signal_texture.gd（共享贴图单例）
#   - core/resource/sw_object_pool.gd（SWObjectPool，autoload）
#   - data/session/sw_session.gd（分屏搬家的全局标记）
#
# 为什么不把这些塞进 SWSceneKernel：
#   内核的生命周期是"节点在树上"，而对象池/贴图单例是**进程级**资源：分屏搬家
#   （SWRobotScene.enter_split_mode 把场景从树上摘下来再挂回 SubViewport）时节点会
#   _exit_tree，但单例不能跟着重建。职责不同，故分两层：
#     内核 = 场景内装配根；本类 = 跨场景单例的开关。
# ==============================================================================

const SESSION := preload("res://data/session/sw_session.gd")

## 单例是否已建过（进程级只建一次，切场景不重建）。
static var _singletons_ready: bool = false


## 场景构造期调用：确保共享贴图单例与对象池就绪（幂等）。
## @param refresh_callback 贴图参数变化时的回调（场景提供，因为刷新要访问它自己的渲染系统）。
## 实现要点（照搬原 SWRobotScene._init 的顺序与理由）：
##   1. 单例必须先于任何烘焙/补丁创建；分屏壳里两个场景同时在树里，
##      只由最先创建的那个建一次，后来的直接复用——否则后建者会把单例换成自己的实例，
##      先建那边所有材质的 uniform 全指到废纹理。
##   2. 刷新回调**总是**重挂到自己身上：单例可能是壳或另一个场景建的，而回调绑的是
##      创建者，那一方退出后回调就失效（再多建几个 mesh 也不会重设 uniform）。
static func ensure_singletons(refresh_callback: Callable) -> void:
	if SWSignalTexture.instance == null:
		SWStyleTexture.instance = SWStyleTexture.new()
		SWSignalTexture.instance = SWSignalTexture.create_backend()
		SWSignalTexture.instance.init()
	if SWLedColorTexture.instance == null:
		SWLedColorTexture.instance = SWLedColorTexture.new()
	if refresh_callback.is_valid():
		SWStyleTexture._refresh_cb = refresh_callback
		SWSignalTexture._palette_refresh_cb = refresh_callback
		SWLedColorTexture._refresh_cb = refresh_callback
	# 幂等：已预热就直接返回
	SWObjectPool.InitSWChunkDataObject()
	_singletons_ready = true


## 场景销毁时调用：清空对象池。
## 分屏搬家 / 分屏模式期间**不能**清：另一个视口还在用同一批资源。
static func release_singletons_if_idle() -> void:
	if SESSION.relocating_scene or SESSION.split_mode:
		return
	SWObjectPool.ClearSWChunkDataObject()
	_singletons_ready = false


## 从场景根向下找引擎内核节点（找不到返回 null，调用方自建）。
## 为什么按节点名找：分屏场景里的左场景是运行期 instantiate 进来的，
## 按名字找比要求每个场景脚本都暴露 getter 更不容易漏。
static func find_kernel(root: Node) -> SWSceneKernel:
	if root == null:
		return null
	var node: Node = root.get_node_or_null(String(SWSceneKernel.NODE_NAME))
	return node as SWSceneKernel


## 确保场景内存在内核并已完成 setup，返回它。
## 入参 root：场景根节点；缺失时自动补建并挂到 root 下（幂等）。
static func ensure_kernel(root: Node) -> SWSceneKernel:
	var kernel := find_kernel(root)
	if kernel == null:
		if root == null:
			return null
		var script: Script = load("res://core/runtime/sw_scene_kernel.gd")
		kernel = script.new() as SWSceneKernel
		kernel.name = SWSceneKernel.NODE_NAME
		root.add_child(kernel)
	kernel.setup()
	return kernel
