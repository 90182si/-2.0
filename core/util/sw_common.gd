extends Node

# 新建脚本的 class_name 要等编辑器重扫全局类缓存才认得，headless 跑测不重扫，
# 所以组件工厂里一律走 preload，不在工厂里直接写类名
const COMPONENT_EXT_INPUT := preload("res://build/component/sw_build_component_circuit_ext_input.gd")
const COMPONENT_EXT_OUTPUT := preload("res://build/component/sw_build_component_circuit_ext_output.gd")

static var id = 0
static func GenNextBuildId() -> int:
	id += 1
	return id
	
static func GetAngleBySWDir(dir:SWDefine.SW_Dir) -> int:
	match dir:
		SWDefine.SW_Dir.UP:
			return 0
		SWDefine.SW_Dir.DOWN:
			return 180
		SWDefine.SW_Dir.RIGHT:
			return 270
		SWDefine.SW_Dir.LEFT:
			return 90
	return 0

static func GetGlobalPosByViewPos(viewPos: Vector2, viewport: Viewport) -> Vector2:
	var canvas_transform := viewport.get_canvas_transform()
	return canvas_transform.affine_inverse() * viewPos

#自己所属的「场景根」：SubViewport 里就是该 viewport 下的那一棵树，主视口里就是主场景根。
#分屏调试时机器人场景与电路场景同时在树里，按组收集图层/工具按钮/绘制管理器
#必须按它过滤，否则每个系统都会把另一边的节点也收进来（图层系统会被装配两遍）
static func GetSceneRoot(n: Node) -> Node:
	var cur: Node = n
	while cur != null:
		var p: Node = cur.get_parent()
		if p == null or p is Viewport:
			return cur
		cur = p
	return null

#按组收集「同一个场景根下」的节点：分屏安全的 get_tree().get_nodes_in_group
static func GetNodesInGroupInScene(n: Node, group: String) -> Array:
	var out: Array = []
	if n == null or not n.is_inside_tree():
		return out
	var root: Node = GetSceneRoot(n)
	for node in n.get_tree().get_nodes_in_group(group):
		if root == null or node == root or root.is_ancestor_of(node):
			out.append(node)
	return out

#获取某个位置对应网格的起始坐标
static func GetGridPos(worldPos:Vector2i) -> Vector2i:
	var pos1 = Vector2(worldPos)/Vector2(SWDefine.GRID_SIZE)
	var pos = pos1.floor()
	var gridPos:Vector2i = Vector2i(pos)*SWDefine.GRID_SIZE
	return gridPos

static func GetChunkPos(worldPos:Vector2i) -> Vector2i:
	var pos1 = Vector2(worldPos)/(Vector2(SWDefine.GRID_SIZE)*SWDefine.CHUNK_SIZE)
	var pos = pos1.floor()
	var chunkPos:Vector2i = Vector2i(pos)*SWDefine.GRID_SIZE*SWDefine.CHUNK_SIZE
	return chunkPos

#以rotCenter为旋转中心，对srcPos旋转deg度
static func RotationPos(srcPos:Vector2,deg:float,rotCenter:Vector2) -> Vector2:
	if deg == 0.0:
		return srcPos
	return (srcPos - rotCenter).rotated(deg_to_rad(deg)) + rotCenter

static func IsWireBuild(build:SWBuildItemDefine) -> bool:
	if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE \
		or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE_BRIDGE \
		or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE_TUNNEL:
		return true
	return false
	
static func IsWireEndBuild(build:SWBuildItemDefine) -> bool:
	if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.LED:
		return true
	return false
	
static func CreateCompoent(compoentType:SWDefine.BuildCompoentType) -> SWBuildComponent:
	match compoentType:
		SWDefine.BuildCompoentType.CIRCUIT:
			return SWBuildComponentCircuit.new()
		SWDefine.BuildCompoentType.CIRCUIT_WIRE:
			return SWBuildComponentCircuitWire.new()
		SWDefine.BuildCompoentType.CIRCUIT_WIRE_CROSS:
			return SWBuildComponentCircuitWireCross.new()
		SWDefine.BuildCompoentType.CIRCUIT_SOURCE:
			return SWBuildComponentCircuitSource.new()
		SWDefine.BuildCompoentType.CIRCUIT_LED:
			return SWBuildComponentCircuitLed.new()
		SWDefine.BuildCompoentType.CIRCUIT_NOT:
			return SWBuildComponentCircuitNot.new()
		SWDefine.BuildCompoentType.RENDER_ABLE:
			return SWBuildComponentRenderable.new()
		SWDefine.BuildCompoentType.CIRCUIT_WIRE_TUNNEL:
			return SWBuildComponentCircuitTunnel.new()
		SWDefine.BuildCompoentType.CIRCUIT_CLOCK_SIGGEN:
			return SWBuildComponentCircuitClockSiggen.new()
		SWDefine.BuildCompoentType.CIRCUIT_REGISTER:
			return SWBuildComponentCircuitRegister.new()
		SWDefine.BuildCompoentType.CIRCUIT_EXT_INPUT:
			return COMPONENT_EXT_INPUT.new()
		SWDefine.BuildCompoentType.CIRCUIT_EXT_OUTPUT:
			return COMPONENT_EXT_OUTPUT.new()
	return null

# 提取所有 [] 内文本，返回数组
static func get_all_text_in_brackets(input: String) -> Array[String]:
	var regex = RegEx.create_from_string(r"\[(.*?)\:")
	var matches: Array[RegExMatch] = regex.search_all(input)
	var res: Array[String] = []
	for m in matches:
		res.append(m.get_string(1))
	return res

#求值轮次：每次电路重建或信号变化时自增，表达式节点缓存按轮次失效
static var evalEpoch:int = 0
#连线翻转变更戳：任一 net 电平变化时自增并写进该 net.patchStamp，
#区块补丁按它判断「本区块自上次补丁后有哪些连线变了颜色」
static var netPatchStamp:int = 0
static var dbgEvaluated:int = 0
static var dbgQueue:int = 0
static func NextEvalEpoch() -> int:
	evalEpoch += 1
	return evalEpoch

#求值一个表达式节点；同一轮次内共享子树只计算一次，避免重复递归导致的指数级耗时
static func EvalStruct(cirStruct:SWDefine.SWCircuitStruct) -> int:
	if cirStruct == null:
		return 0
	if cirStruct.cachedEpoch == evalEpoch:
		return cirStruct.cachedValue
	var v:int = cirStruct.optFunc.call(cirStruct.args)
	cirStruct.cachedEpoch = evalEpoch
	cirStruct.cachedValue = v
	return v
	
static func AndValues(args: Array) -> int:
	var v:int = 0
	var b:bool = false
	for arg in args:
		if b == false:
			b = true
			v = EvalStruct(arg)
			continue
		v &= EvalStruct(arg)
	return v
	
static func NotAndValues(args: Array) -> int:
	var v:int = 0
	var b:bool = false
	for arg in args:
		if b == false:
			b = true
			v = EvalStruct(arg)
			continue
		v &= EvalStruct(arg)
	return 1-v
	
static func NotValues(args: Array) -> int:
	var arg = null
	if args.size() > 0:
		arg = args[0]
	if arg is SWDefine.SWBuildPinStruct:
		if arg.build.getCircuitCompoent().getValue(arg.dir) == SWDefine.CircuitSignal.HIGH:
			return 0
		return 1
	elif arg is SWDefine.SWCircuitStruct:
		return 1-EvalStruct(arg)
	return 0

static func EqualValues(args: Array) -> int:
	var arg = null
	if args.size() > 0:
		arg = args[0]
	if arg is SWDefine.SWBuildPinStruct:
		if arg.build.getCircuitCompoent().getValue(arg.dir) == SWDefine.CircuitSignal.HIGH:
			return 1
		return 0
	elif arg is SWDefine.SWCircuitStruct:
		return EvalStruct(arg)
	return 0

static func GetWireColor(wireName:String) -> Array[Color]:
	var retArr:Array[Color] = []
	#电线A=玫红系、电线B=薄荷绿系；低电平压暗但保持可辨识（深色网格上不再糊成黑），
	#高电平同色相提亮不荧光，四条线一眼能分开
	match wireName:
		"电线A":
			retArr = [Color(0.5, 0.17, 0.24, 1.0),Color(1.0, 0.44, 0.52, 1.0)]
		"电线B":
			retArr = [Color(0.08, 0.38, 0.3, 1.0),Color(0.26, 0.88, 0.64, 1.0)]
		_:
			retArr = [Color(0.08, 0.38, 0.3, 1.0),Color(0.26, 0.88, 0.64, 1.0)]
	return retArr

# 循环依赖（反馈环）元件与电线的警示色
static func GetLoopColor() -> Color:
	return Color(0.293, 0.001, 0.511, 1.0)
