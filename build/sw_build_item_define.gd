#建筑物定义
@abstract
class_name SWBuildItemDefine extends RefCounted
var dirty:bool = true
var buildState:SWDefine.SWBuildState = null
var id:int
#接口自动编号的次序键（只有输入/输出接口用；-1 = 不知道，退回按几何位置排）。
#放置时取 id（= 创建顺序）；存档里存下来，读档后原样沿用 —— 否则「保存 → 关掉电路
#界面 → 重新打开」编号会按存档里的建筑顺序重排一遍（玩家看到名字整体错位）。
var port_order:int = -1
var buildAxisPos:Vector2i
var buildDefine:SWBuildDefine
var rotation:SWDefine.SW_Dir = 0:
	set(new_value):
		rotation = new_value
		rotation = posmod(rotation,4)
		#旋转会改变部件朝向，直接失效渲染缓存
		if _renderableCompoent:
			_renderableCompoent.markRenderPartsDirty()
#性能优化：缓存 CIRCUIT 组件引用，避免热点端口判断反复走 getCompoent 字典查找
var _circuitCompoent:SWBuildComponentCircuit = null
var _renderableCompoent:SWBuildComponentRenderable = null
# 电路组件实际类型：用于 getCompoent 判定「是不是同一个组件」，避免多类型共享错实例
var _circuitCompoentType:int = -1
# 同一建筑请求第二种组件时的兵分：正常每种建筑只有一份电路组件，
# 所以这个字典只有在极端情况下才会被分配（空字典不占内存）
var _extraCompoent:Dictionary = {}

# 组件获取（内存优化）：不再为每个建筑分配一个 compoent 字典。
# 17 万建筑 × 一个 2 条目的 Dictionary（~150B）纯容器就是几十 MB，
# 而实际上每个建筑只会用到「一份电路组件 + 一份渲染组件」。
func getCompoent(compoentType:SWDefine.BuildCompoentType) -> SWBuildComponent:
	if compoentType == SWDefine.BuildCompoentType.RENDER_ABLE:
		if _renderableCompoent == null:
			_renderableCompoent = SWCommon.CreateCompoent(compoentType) as SWBuildComponentRenderable
		return _renderableCompoent
	if _circuitCompoent == null:
		_circuitCompoent = SWCommon.CreateCompoent(compoentType) as SWBuildComponentCircuit
		_circuitCompoentType = compoentType
		return _circuitCompoent
	if _circuitCompoentType == compoentType:
		return _circuitCompoent
	# 同一建筑请求第二种电路组件（当前没有这种建筑类型）：退到懒分配字典，不共享错类型
	if not _extraCompoent.has(compoentType):
		_extraCompoent[compoentType] = SWCommon.CreateCompoent(compoentType)
	return _extraCompoent[compoentType]
func getCircuitCompoent() -> SWBuildComponentCircuit:
	if _circuitCompoent == null:
		_circuitCompoent = getCompoent(SWDefine.BuildCompoentType.CIRCUIT) as SWBuildComponentCircuit
		_circuitCompoent.setBuildRef(self)
	return _circuitCompoent
func getRenderableCompoent() -> SWBuildComponentRenderable:
	if _renderableCompoent == null:
		_renderableCompoent = getCompoent(SWDefine.BuildCompoentType.RENDER_ABLE) as SWBuildComponentRenderable
		_renderableCompoent.setBuildRef(self)
	return _renderableCompoent
#转发渲染部件缓存失效；组件尚未创建时无需处理（新建后默认 dirty）
func markRenderPartsDirty() -> void:
	if _renderableCompoent:
		_renderableCompoent.markRenderPartsDirty()

func markColorDirty() -> void:
	if _renderableCompoent:
		_renderableCompoent.markColorDirty()

#换图集帧：只失效 atlas 实例的 rect，不重建部件/几何
func markAtlasRectDirty() -> void:
	if _renderableCompoent:
		_renderableCompoent.markAtlasRectDirty()
		
func rotOnce() -> void:
	rotation += 1
	#端口的世界方向掩码随旋转变化，旋转后必须重算
	if _circuitCompoent:
		_circuitCompoent.invalidateDirMasks()
	
var signal_state:int = SWDefine.CircuitSignal.NONE
var circuit_on:bool = false
# 元件自带的 tint（默认白 = 不影响外观）。给「一个图集帧显示多种颜色」的元件用：
# 图集帧画成中性色，颜色靠渲染时 texture × tint 得到（见 SWEntityVisual._make_tpl）。
# 目前只有 LED 用它显示 8 色；改完要调 markColorDirty() + 重铺实例才生效
var tint_color: Color = Color(1.0, 1.0, 1.0, 1.0)
#var tunnel_pair_id:int = -1
#var tunnel_extra_data:int = 0
var in_loop:bool = false
var circuit:SWDefine.SWCircuitData = null
#手持预览克隆：只用于绘制，不建电路组件，也不参与任何求值/连网
var is_preview:bool = false


func _sub_init() -> void:
	pass
	
func _init(axisPos:Vector2i,buildDef:SWBuildDefine,rot:int = 0,preview:bool = false) -> void:
	id = SWCommon.GenNextBuildId()
	buildState = SWDefine.SWBuildState.new()
	buildAxisPos = axisPos
	buildDefine = buildDef
	is_preview = preview
	if not is_preview:
		getCircuitCompoent().setPortFlag(buildDefine)
	var rotCount:int = rot
	for i in range(rotCount):
		rotOnce()
	var renderable = getRenderableCompoent()
	renderable.buildHasAtlas = true
	renderable.buildHasBase = true
	renderable.drawRect = buildDefine.atlasTextureOff.region
	_sub_init()

func getDirBuild(swBuildManager:SWBuildManager,rot:SWDefine.SW_Dir) -> SWBuildItemDefine:
	var nextPos:Vector2i = buildAxisPos + SWDefine.dir_to_vec(rot)*SWDefine.GRID_SIZE
	var nextBuild:SWBuildItemDefine = swBuildManager.getBuild(nextPos)
	if nextBuild == null:
		return null
	if nextBuild.bIsToBeRemoved():
		return null
	return nextBuild

func onPressed(_pressed:bool) -> void:
	pass


	
func resetBuildState() -> void:
	in_loop = false
	getCircuitCompoent().resetPortState()
	getRenderableCompoent().drawRect = buildDefine.atlasTextureOff.region
	getRenderableCompoent().markRenderPartsDirty()

func buildStateChanged(signalValue:SWDefine.CircuitSignal) -> void:
	signal_state = signalValue

#元件内部状态存档（开关/时钟/寄存器等覆盖），加载时在重建电路前恢复
func save_state() -> Dictionary:
	return {}

func load_state(_state: Dictionary) -> void:
	pass

func setValue(dir:SWDefine.SW_Dir,value:SWDefine.CircuitSignal) -> void:
	pass

func bIsToBeRemoved() -> bool:
	return buildState.state == SWDefine.BuildState.TO_BE_REMOVED

#建筑物放置结束时调用
func on_idled(swBuildManager:SWBuildManager) -> void:
	pass

func on_deleted(swBuildManager:SWBuildManager) -> void:
	pass
