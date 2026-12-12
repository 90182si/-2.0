class_name SWCircuitControl extends Node


var buildManager:SWBuildManager = null
var idling:bool = false
var circuits:Dictionary[int,SWDefine.SWCircuitData] = {}
#本轮重建内的邻接缓存：find1 与 createCircuit 共用，避免重复网格查询与临时对象分配
var _neighborsCache:Dictionary[SWBuildItemDefine,Array] = {}
#本轮电平翻转的 net 所覆盖的区块；由调度方取走并合并进重绘列表
var _dirtyChunks:Dictionary[Vector2i,bool] = {}
#本轮翻电平的 net：渲染端按「net -> 实例颜色列」的预摊平索引批量换色，
#比逐根连线调用脚本补丁快一个数量级（连线数量是门的十几倍）
var _dirtyNets:Dictionary[SWNet,bool] = {}
#当前求值轮次：热点里用成员读代替跨类静态访问
var _curEpoch:int = 0

# ========== T1.10 GPU compute 后端（M3 集成） ==========
# 开关：true 时电路求值走 GPU（RenderingDevice 不可用/编译失败自动回退 CPU）
var gpu_backend_enabled: bool = true
# SWCircuitData -> {"prog": SWGateProgram, "engine": SWSignalEvalGPU}
var _gpu_backends: Dictionary = {}
# 每电路一个 local RD + 每拍 submit/sync 的 D3D12 同步开销会吃掉整个后端收益
#（16x 计数器实测：16 个中等电路每拍 ~34ms）；gate 数低于阈值的电路走 CPU 数据驱动更划算
const GPU_MIN_GATES := 20000
# 共享 local RD：所有 GPU 引擎同一设备，才能「多引擎 list → 一次 submit → 一次 sync」
var _shared_rd: RenderingDevice = null
var _rd_probe_done: bool = false
# gate 规模路由的预编译缓存：SWCircuitData -> SWGateProgram
var _compiled_progs: Dictionary = {}
# 化简后 gate 表缓存：SWCircuitData -> SWGateProgram（见 use_simplified_eval）
var _simplified_progs: Dictionary = {}
# 化简器（class_name 在 headless 下可能还没进 class cache，统一用 preload）
const GATE_OPTIMIZER := preload("res://circuit/compile/sw_gate_optimizer.gd")
# 数据驱动 CPU 求值（T1.10 方案 A）：SWCircuitData -> {"prog": SWGateProgram, "engine": SWSignalEvalCPU}
var cpu_backends_enabled: bool = true
var _cpu_backends: Dictionary = {}
#诊断：实际推进了多少个完整 clk 周期（累加，不自动清）。
#注意与「请求拍数」区分：clk_slot 解析不到时会退回逐拍，这里能看出差距。
var dbg_advance_cycles: int = 0
#诊断：最近一次 _expr_advance 是否真的走了批量路径（false = 退回单拍）。
var dbg_batch_applied: bool = false
# 本轮 dispatch 里「被时钟驱动」的电路真正推进了多少个相位（半周期）。
# 实测刷新率只认这个值，不能再用 dbg_batch_applied 推断：那个标志是全局单值，
# 同一 dispatch 里只要有一条 clk_slot<0 的电路（无时钟 / 多时钟）就会把它覆盖成
# false——照它记账，100MHz 会显示成「派发频率×半周期 ≈ 15Hz」，比真实值低两个量级。
var dbg_clk_phases: int = 0

# ========== 子线程 JIT 运行器（电路界面先接线） ==========
# 打开后：有唯一内置时钟元件的电路由 C++ 子线程一直跑机器码（clk 不再被主线程帧率
# 与单帧预算拖累），主线程每帧只读状态快照回填显示。不满足条件的电路逐条回退主线程
# 路径，互不影响。回退：置 false 即完全回旧路径（运行器全部 stop，状态先回填）。
# 默认关：由电路界面（SWLogicScene._ready）打开。机器人场景与测试台默认走主线程路径——
# 子线程有自己的节拍，「等 N 帧后断言第 N 拍」的用例口径会与它冲突。
var jit_runner_enabled: bool = false
#联调观测期间强制挂起 JIT：右屏改为逐相位主线程求值，子线程再跑就会两条状态分叉。
#比临时的 jit_runner_enabled=false 更硬：即使电路重建/场景重设开关，这里也拦住。
var jit_suspended: bool = false
const JIT_RUNNER := preload("res://circuit/sim/sw_jit_runner.gd")
var _jit_runners: Dictionary = {}    # circuit -> SWJitRunner
var _jit_denied: Dictionary = {}     # circuit -> true（本代次不启用；失败结论缓存，不每拍重试）
var dbg_jit_runners: int = 0

# ========== 信号纹理 netId 分配（T2.2） ==========
# 全局累积计数器：只在全量清除/加载时重置，增量更新绝不回退（防其他 net 编号漂移）
var _netIdCounter:int = 0
# netId -> SWNet 的登记表：供全量同步/测试遍历所有已分配 net（旧 id 槽位残留无碍）
var _netById:Array = []

#开始放置建筑物
func beginIdle()->void:
	idling = true
	pass
	
#停止放置建筑物
func endIdle()->void:
	idling = false
	pass
	
func setBuildManager(bManager:SWBuildManager) -> void:
	buildManager = bManager

#有两种情况：
#每次放置一个建筑物，上下左右端口相连的建筑物都需要重新计算
#1.某侧建筑物有circuit，直接从circuit获取所有建筑物
#2.某侧建筑物没有circuit，但是隔着这个建筑物还有建筑物，如何获取？
#总结：不管有没有circuit，都需要加入到retArr,有circuit就把circuit里面所有建筑物加进去，没有就不加
func getNeighborsCached(build:SWBuildItemDefine) -> Array:
	if not _neighborsCache.has(build):
		_neighborsCache[build] = build.getCircuitCompoent().getBuildIOConnectBuildArr(buildManager)
	return _neighborsCache[build]

# find1 的分批累加态：读档时按区间多次调用，结果与一次调用完全一致
# （Dictionary 保持插入顺序，因此 Evaluation 对建筑顺序的敏感性不变）
var _find1BuildMap:Dictionary[SWBuildItemDefine,bool] = {}
var _find1Handled:Dictionary[SWDefine.SWCircuitData,bool] = {}
var _find1Visited:Dictionary[SWBuildItemDefine,bool] = {}

func find1(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> Array[SWBuildItemDefine]:
	if to < 0 or to > builds.size():
		to = builds.size()
	for i in range(from, to):
		_expandAffected(builds[i])
	var retArr:Array[SWBuildItemDefine] = []
	if to >= builds.size():
		retArr.assign(_find1BuildMap.keys())
		_find1BuildMap.clear()
		_find1Handled.clear()
		_find1Visited.clear()
	return retArr

#从一栋建筑出发，把「会被电路连成一片的东西」整组收进本轮重建集合：
#起点 → 起点所在电路的全员 → 它们的邻居 → 邻居所在电路的全员 → … 收敛到不动点。
#必须收敛：电路一旦被劈成两半（成员分散在多个 circuit 里），只展开一层邻居的电路
#只能覆盖其中一半，另一半继续挂着自己的 circuit，成为 createCircuitRange BFS 里的屏障
#（build.circuit != null 直接 continue），于是永远合并不回来 ——
#现场就是「同一根 net 上的灯泡和开关，hover 出两个电路 id」。
func _expandAffected(start:SWBuildItemDefine) -> void:
	if start == null:
		return
	var queue:Array[SWBuildItemDefine] = [start]
	while not queue.is_empty():
		var build:SWBuildItemDefine = queue.pop_back()
		if build == null or _find1Visited.has(build):
			continue
		_find1Visited[build] = true
		if build.buildState.state != SWDefine.BuildState.TO_BE_REMOVED:
			_find1BuildMap[build] = true
		if build.circuit != null and not _find1Handled.has(build.circuit):
			_find1Handled[build.circuit] = true
			for cBuild:SWBuildItemDefine in build.circuit.buildArr:
				if cBuild == null or _find1Visited.has(cBuild):
					continue
				if cBuild.buildState.state != SWDefine.BuildState.TO_BE_REMOVED:
					_find1BuildMap[cBuild] = true
				queue.append(cBuild)
		for neiBuildItem:Dictionary in getNeighborsCached(build):
			var neiBuild:SWBuildItemDefine = neiBuildItem["build"]
			if neiBuild != null and not _find1Visited.has(neiBuild):
				queue.append(neiBuild)

func clearBuildsCircuitState(builds:Array[SWBuildItemDefine]) -> void:
	var forDelCircuit:Dictionary = resetBuildCircuitState(builds)
	initBuildPortState(builds)
	dropCircuits(forDelCircuit)

# 只重置建筑自身的电路状态；返回需要从 circuits 表里删掉的旧电路
func resetBuildCircuitState(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> Dictionary:
	if to < 0 or to > builds.size():
		to = builds.size()
	var forDelCircuit:Dictionary = {}
	for i in range(from, to):
		var build:SWBuildItemDefine = builds[i]
		build.resetBuildState()
		if build.circuit == null:
			continue
		forDelCircuit[build.circuit] = true
		build.circuit = null
	return forDelCircuit

# 各建筑重新初始化端口（连线类会按 wireGroup 重建 net）
func initBuildPortState(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	for i in range(from, to):
		builds[i].getCircuitCompoent().initPortState(buildManager)

func dropCircuits(forDelCircuit:Dictionary) -> void:
	for circuit:SWDefine.SWCircuitData in forDelCircuit.keys():
		circuits.erase(circuit.circuitID)
		_compiled_progs.erase(circuit)
		_simplified_progs.erase(circuit)
		_cpu_backends.erase(circuit)
		_gpu_backends.erase(circuit)
		_pure_runtimes.erase(circuit)
		_drop_jit_runner(circuit)
		_jit_denied.erase(circuit)

# 删除善后：算「真正需要重建的种子」，而不是把被删的建筑当种子。
# 为什么不能直接拿被删建筑当种子：find1 会对每个种子做一次邻居展开（
# getBuildIOConnectBuildArr 要分配数组 + 写缓存），一次性删 7w 元件就是一个
# 纯白跑的秒级开销（实测 1.4s）；而一整片删除真正的「断口」只有删除区的边界，
# 种子数从 7w 降到周长量级，全删光时直接降到 0。
# 种子 = ① 被删建筑原电路里还活着的成员（与删除区共处一个电路，必须重算）
#        ② 被删建筑的 4 邻里还活着的元件
# 隧道能跨格连到远处的配对端，4 邻看不到，所以隧道单独走完整邻居查询
#（数量少，代价可忽略；漏了它们会把远处那半个电路留成旧拓扑）。
# 删除善后的重建种子 = 「删除区的边界邻居 + 原电路的活成员」。
# 为什么不拿被删建筑本身当种子：一次性删 7w 元件时它们会全部进重建集，白跑一遍
# 完整重建（每栋都要建 net / 表达式 / 分组 / 首轮求值），还会把死建筑重新分回电路。
# 换成边界种子后，整片删除的种子数只有周长量级。
func collectRemoveSeeds(removed:Array[SWBuildItemDefine]) -> Array[SWBuildItemDefine]:
	var state:Dictionary = beginRemoveSeeds()
	collectRemoveSeedsStep(state, removed, 0, removed.size())
	return endRemoveSeeds(state)

# 分帧版本的种子收集：逐个查 4 邻居 + 遍历原电路成员本身就是上百毫秒的主线程工作，
# 所以拆成「建状态 → 按区间喂 → 收尾」三段，供删除善后按时间预算分批调用。
func beginRemoveSeeds() -> Dictionary:
	var seeds:Array[SWBuildItemDefine] = []
	# seen 按建筑对象去重；seenPos 按坐标去重：同一格会被相邻的 4 个被删建筑各查一次
	#（7w 元件 → 28w 次查表，按坐标去重后降到 7w 次）
	# seenCircuit 按电路去重，这是最要紧的一条：一条电路的 buildArr 可能有上万个成员，
	# 7w 个被删元件都挂在同一个电路上时，逐栋扫 buildArr 就是 7w × 上万 = 数十亿次
	#（「删除 7w 元件花了五个小时」的根因就在这里）。每个电路只扫一遍，结果完全一样。
	return {"seeds": seeds, "seen": {}, "seenPos": {}, "seenCircuit": {}}

func collectRemoveSeedsStep(state:Dictionary, removed:Array[SWBuildItemDefine],
		from:int, to:int) -> void:
	var seeds:Array[SWBuildItemDefine] = state["seeds"]
	var seen:Dictionary = state["seen"]
	var seenPos:Dictionary = state["seenPos"]
	var seenCircuit:Dictionary = state["seenCircuit"]
	var end:int = mini(to, removed.size())
	for idx in range(maxi(from, 0), end):
		var build:SWBuildItemDefine = removed[idx]
		if build == null:
			continue
		var cir:SWDefine.SWCircuitData = build.circuit
		# 同一电路只展开一次：它是「整体重算」的粒度，扫多少遍结果都一样
		if cir != null and not seenCircuit.has(cir):
			seenCircuit[cir] = true
			for member:SWBuildItemDefine in cir.buildArr:
				_add_live_member(member, seeds, seen)
		if build is SWBuildWireTunnel:
			for neiBuildItem:Dictionary in getNeighborsCached(build):
				_add_live_member(neiBuildItem["build"], seeds, seen)
			continue
		for dir in 4:
			var nbPos:Vector2i = build.buildAxisPos \
					+ SWDefine.dir_to_vec(dir) * SWDefine.GRID_SIZE
			if seenPos.has(nbPos):
				continue
			seenPos[nbPos] = true
			var nb:SWBuildItemDefine = buildManager.getBuild(nbPos)
			# 从这里取出来的肯定是建筑表里的当前对象，不用再按坐标反查一次
			if nb == null or seen.has(nb) or nb.bIsToBeRemoved():
				continue
			seen[nb] = true
			seeds.append(nb)

func endRemoveSeeds(state:Dictionary) -> Array[SWBuildItemDefine]:
	var seeds:Array[SWBuildItemDefine] = state["seeds"]
	return seeds

# 原电路成员当种子：它们可能已被同批删除（TO_BE_REMOVED）或坐标已换人，必须逐个校验
func _add_live_member(build:SWBuildItemDefine, seeds:Array[SWBuildItemDefine],
		seen:Dictionary) -> void:
	if build == null or seen.has(build) or build.bIsToBeRemoved():
		return
	if buildManager.getBuild(build.buildAxisPos) != build:
		return
	seen[build] = true
	seeds.append(build)

# 被删建筑身上的电路引用要显式摘掉：它们已经不在场，没人会替它们 reset。
# 返回的集合会被调用方 dropCircuits，否则 circuits / 编译产物 / 求值后端
# 会跟着每一批删除一路淤积（删 7w 元件就是几万个泄漏项）。
# 必须在 collectRemoveSeeds + updateBuildCircuit 之后调：
# 重建要靠旧的 circuit 关系把「同电路的活成员」拉进重建集。
func detachRemoved(removed:Array[SWBuildItemDefine]) -> Dictionary:
	var forDel:Dictionary = {}
	for build in removed:
		if build == null:
			continue
		if build.circuit != null:
			forDel[build.circuit] = true
			build.circuit = null
	return forDel

func createNets(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	for i in range(from, to):
		builds[i].getCircuitCompoent().getNet(buildManager)

func resetEmptyWireNet(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	for i in range(from, to):
		var build:SWBuildItemDefine = builds[i]
		if build.buildDefine.circuit_component_type != SWDefine.CircuitComponentType.WIRE:
			continue
		for dir in 4:
			var nextBuild = build.getDirBuild(buildManager,dir)
			if not nextBuild:
				build.getCircuitCompoent().pinNetMap[dir] = null
				build.getCircuitCompoent().invalidateDirMasks()
				continue
			if not nextBuild.getCircuitCompoent().isPort(SWDefine.getAntiDir(dir)):
				build.getCircuitCompoent().pinNetMap[dir] = null
				build.getCircuitCompoent().invalidateDirMasks()
				
func getCircuit(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	#这里wire不用计算
	for i in range(from, to):
		builds[i].getCircuitCompoent().getBuildExpr()

func createCircuit(builds:Array[SWBuildItemDefine]) -> void:
	createCircuitRange(builds)
	evaluateCircuits(builds)

#给 [from,to) 里还没有 circuit 的建筑建电路分组（按区间分批时语义不变：
#已有 circuit 的建筑本来就会被跳过，分组结果只取决于遍历顺序）
func createCircuitRange(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	var buildQueue:Array[SWBuildItemDefine] = []
	for i in range(from, to):
		var buildOne:SWBuildItemDefine = builds[i]
		if buildOne.circuit != null:
			continue
		var visited:Dictionary[SWBuildItemDefine,bool] = {}
		buildQueue.append(buildOne)
		while buildQueue.size() > 0:
			var build:SWBuildItemDefine = buildQueue.pop_back()
			if build.circuit != null:
				continue
			if visited.has(build):
				continue
			visited[build] = true
			var neiBuilds = getNeighborsCached(build)
			for neiBuildItem:Dictionary in neiBuilds:
				var dir = neiBuildItem["dir"]
				var neiBuild:SWBuildItemDefine = neiBuildItem["build"]
				if not SWCommon.IsWireBuild(neiBuild):
					continue
				var circuit = neiBuild.getCircuitCompoent()
				if circuit:
					#dir 是「本栋→邻居」的方向，查邻居自己的 net 得用它的反向口；
					#而桥/隧道的 net 是按物理口存的（隧道只有 rotation+1/+3 两个口有 net），
					#方向差一格就查成 null、BFS 直接断在这里，退化成「取任意一根非空 net」：
					#对电路划分足够，同一座桥的两半本来就该在同一个 circuit 里。
					var net:SWNet = circuit.pinNetMap.get(SWDefine.getAntiDir(dir),null)
					if not net:
						for d in 4:
							var cand:SWNet = circuit.pinNetMap.get(d,null)
							if cand != null:
								net = cand
								break
					if not net:
						continue
					for wireBuild:SWBuildItemDefine in net.wireGroup.wireBuilds.keys():
						if visited.has(wireBuild):
							continue
						#纯电线没有额外的邻居语义，标记即跳过；桥/隧道能跨格跳转
						#（隧道 getDirBuild 会跳到配对端外侧），必须真正入队展开，
						#否则它们下游的元件会漏掉、掉进另一个 circuit
						if wireBuild.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE:
							visited[wireBuild] = true
						else:
							buildQueue.append(wireBuild)
					for nextBuildItem in net.getLoads():
						var nextBuild = nextBuildItem["build"]
						buildQueue.append(nextBuild)
					for driverBuildItem in net.getDrivers():
						var driverBuild = driverBuildItem["build"]
						if driverBuild == null or visited.has(driverBuild):
							continue
						buildQueue.append(driverBuild)
			for neiBuildItem:Dictionary in neiBuilds:
				var neiBuild = neiBuildItem["build"]
				if visited.has(neiBuild):
					continue
				buildQueue.append(neiBuild)
		var buildGroup = visited.keys()
		var cir:SWDefine.SWCircuitData = SWDefine.SWCircuitData.new()
		cir.buildArr = buildGroup
		# 视野裁剪用的包围盒（世界像素）：建组时顺手算一次，
		# 电路一旦建成就不再增删成员（任何编辑都会整批 dropCircuits 重建），所以不会失效。
		var cullMin := Vector2(INF, INF)
		var cullMax := Vector2(-INF, -INF)
		var cellSize := Vector2(SWDefine.GRID_SIZE.x, SWDefine.GRID_SIZE.y)
		for build:SWBuildItemDefine in buildGroup:
			build.circuit = cir
			var bpos := Vector2(build.buildAxisPos)
			cullMin = cullMin.min(bpos)
			cullMax = cullMax.max(bpos + cellSize)
		cir.cullRect = Rect2(cullMin, cullMax - cullMin)
		for build:SWBuildItemDefine in buildGroup:
			if SWCommon.IsWireBuild(build):
				continue
			if build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.BUTTON or build.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.SWITCH:
				continue
			var cirComp := build.getCircuitCompoent()
			var depSeen:Dictionary[SWBuildItemDefine,bool] = {}
			for dir in cirComp.pinNetMap.keys():
				if not build.getCircuitCompoent().portIsInput(dir):
					continue
				var net:SWNet = cirComp.pinNetMap[dir]
				if net == null:
					continue
				for driver:Dictionary in net.getDrivers():
					var depBuild = driver["build"]
					if depBuild == null or depBuild == build or depSeen.has(depBuild):
						continue
					depSeen[depBuild] = true
					if not cir.noticeMap.has(depBuild):
						cir.noticeMap[depBuild] = []
					cir.noticeMap[depBuild].append(build)

func evaluateCircuits(builds:Array[SWBuildItemDefine]) -> void:
	#重建后的首轮求值优先走后端（GPU/CPU 数据驱动）：旧组件链是「逐组件递归解析」，
	#大存档（16x 计数器等）在读档/编辑收尾页能卡出数百 ms 单帧；后端是扁平数组单循环 + 回填，
	#语义一致（寄存器首拍 lastClk<0 只对齐不采样）。全量首轮时 net 都是新建（curSignal=NONE），
	#回填必然按「变化」通知到每个负载，显示刷新覆盖面与旧路径（每元件求值一次）一致
	if (cpu_backends_enabled or gpu_backend_enabled) and _eval_backends(builds, false, 1, true, false):
		return
	#重建后的首轮求值：源先落一次，再让其余元件（浮空门、未接时钟的寄存器）各求值一次，
	#求值时按源输入递归解析上游，一轮足够，不需要反复跑到静止
	_curEpoch = SWCommon.evalEpoch
	_queue.clear()
	_collectingNotify = false
	for build:SWBuildItemDefine in builds:
		if build.bIsToBeRemoved() or SWCommon.IsWireBuild(build):
			continue
		var firstComp:SWBuildComponentCircuit = build.getCircuitCompoent()
		firstComp.refreshDirMasks()
		if firstComp.inDirMask != 0:
			continue
		_compOut(firstComp)
	_drainQueue()
	for build:SWBuildItemDefine in builds:
		if build.bIsToBeRemoved():
			continue
		var comp:SWBuildComponentCircuit = build.getCircuitCompoent()
		if comp.evalMark == _curEpoch:
			continue
		_compOut(comp)
	_drainQueue()

#一轮内每个元件只求值一次：求值时从源输入解析（见 resolveNetSignal），
#所以不需要反复迭代到收敛，也不会把中间电平发布出去（寄存器不会锁存毛刺）
var _queue:Array[SWBuildComponentCircuit] = []
var _notify:Dictionary = {}
var _collectingNotify:bool = false
var _lastQueueSize:int = 0

func _compOut(comp:SWBuildComponentCircuit) -> int:
	if comp.evalMark == _curEpoch:
		return comp.evalOut
	comp.evalMark = _curEpoch
	comp.seenMark = _curEpoch
	var prevOut:int = comp.evalOut
	var prevSig:int = comp.buildRef.signal_state
	#占位用上一轮电平：组合环回读自己的输出时看到的是上一轮值，不会形成无限递归
	comp.evalOut = prevOut
	comp.evalOut = comp.evaluate()
	#只有显示电平或输出电平真的变了才进入重绘列表，否则整块重绘会被无谓拉起
	if _collectingNotify and (comp.evalOut != prevOut or comp.buildRef.signal_state != prevSig):
		_notify[comp] = true
	_publishComp(comp)
	return comp.evalOut

func _drainQueue() -> void:
	var head:int = 0
	while head < _queue.size():
		var comp:SWBuildComponentCircuit = _queue[head]
		head += 1
		if comp.evalMark == _curEpoch:
			continue
		_compOut(comp)
	_lastQueueSize = head
	_queue.clear()

#时序元件没轮到求值前只回读已锁存电平：解析上游不能顺带触发锁存
func _driverOut(comp:SWBuildComponentCircuit) -> int:
	if comp == null:
		return 1
	if comp.isStateful() and comp.evalMark != _curEpoch:
		return comp.evalOutput()
	return _compOut(comp)

#net 最终电平 = 所有驱动门输出的线与（无驱动为低）。
#按轮缓存：同一轮内重复读取不再重算驱动。
func resolveNetSignal(net:SWNet) -> SWDefine.CircuitSignal:
	if net == null:
		return SWDefine.CircuitSignal.NONE
	if net.sigEpoch == _curEpoch:
		return net.curSignal
	if net.resolving:
		return net.curSignal
	net.resolving = true
	var v:int = _netSignal(net)
	net.resolving = false
	net.sigEpoch = _curEpoch
	var sig:SWDefine.CircuitSignal = SWDefine.CircuitSignal.HIGH if v == 1 else SWDefine.CircuitSignal.LOW
	_publishNetSignal(net, sig)
	return net.curSignal
		
#一轮重建的公共前置：新求值轮次 + 清空上一轮的缓存/脏集
func prepareRebuild() -> void:
	#开启新的求值轮次，令上一轮的表达式缓存失效
	SWCommon.NextEvalEpoch()
	_neighborsCache.clear()
	#重建期由调用方按返回的建筑列表整体重绘，这里不保存 net 区块脏集
	_dirtyChunks.clear()
	_dirtyNets.clear()
	_find1BuildMap.clear()
	_find1Handled.clear()
	_find1Visited.clear()

func _filterNonWire(builds:Array[SWBuildItemDefine]) -> Array[SWBuildItemDefine]:
	var arr:Array[SWBuildItemDefine] = []
	for build in builds:
		if not SWCommon.IsWireBuild(build):
			arr.append(build)
	return arr

# T2.2：为一批建筑的全部 net 分配全局唯一 netId（signalBits 纹理 texel 索引）。
# 必须在 createNets 之后、resetEmptyWireNet 之前调用（此时 pinNetMap 已建立、空 net 尚未清除）。
# 按 net 对象引用去重（wireGroup 共享同一个 net 对象）；计数器累积递增不重置，
# 只在全量清除/加载时 resetNetIdCounter()。超过 MAX_NETS 打警告并保持 -1（绝不越界写纹理）。
func _assignNetIds(builds:Array[SWBuildItemDefine]) -> void:
	if builds.is_empty():
		return
	var seen:Dictionary[SWNet,bool] = {}
	var counter:int = _netIdCounter
	var tex:SWSignalTexture = SWSignalTexture.instance
	for build in builds:
		var cir:SWBuildComponentCircuit = build.getCircuitCompoent()
		if cir == null:
			continue
		for net:SWNet in cir.pinNetMap.values():
			if net == null or seen.has(net):
				continue
			seen[net] = true
			if counter >= SWSignalTexture.MAX_NETS:
				push_warning("SWCircuitControl._assignNetIds: net 超过 MAX_NETS(%d)，超出部分保持 -1" % SWSignalTexture.MAX_NETS)
				continue
			net.netId = counter
			counter += 1
			# 调色板索引：跟所有 net 的线别（wireGroup.wireName），shader 用它查低/高绝对色
			var wireName:String = net.wireGroup.wireName if net.wireGroup != null else ""
			net.paletteId = SWSignalTexture.palette_id_for(wireName)
			if _netById.size() <= net.netId:
				_netById.resize(net.netId + 1)
			_netById[net.netId] = net
			# 给 net 先写一次初始电平（求值前的默认值→LOW），防几何重建后首帧读到空 texel
			if tex != null:
				tex.set_level(net.netId, net.curSignal == SWDefine.CircuitSignal.HIGH)
				net.paintedSignal = net.curSignal
	_netIdCounter = counter

# 全量清除/加载时调用：netId 计数整体作废重建（防上一会话的 id 与新 net 冲突）。
func resetNetIdCounter() -> void:
	_netIdCounter = 0
	_netById.clear()

# 全量清图（换存档/清空地图）时调用：把上一份世界的电路与全部编译产物一起释放。
# 只清 circuits 是不够的 —— _compiled_progs/_simplified_progs/_cpu_backends/_gpu_backends
# 都以电路对象为 key，会把整套 gate 表与求值引擎钉在内存里（64x 寄存器存档一套就是
# 几个 PackedArray × slot 数），而且电路的 buildArr 还反引用着上一份世界全部的建筑，
# 不清就会随每次读档一路累加：三份存档 = 三份世界 + 三套程序，这是内存冲到 2GB 的主因。
# 求值引擎（SWSignalEvalGPU/SWSignalTextureGPU）都实现了 NOTIFICATION_PREDELETE 释放 RID，
# 直接丢掉引用即可，不用 free_rid 后重复释放。
func clearAllCircuits() -> void:
	circuits.clear()
	_compiled_progs.clear()
	_simplified_progs.clear()
	_cpu_backends.clear()
	_gpu_backends.clear()
	_pure_runtimes.clear()
	# 子线程运行器必须跟着全量清：旧电路对象丢了，但线程还在跑旧 prog 的机器码
	#（子线程里是裸镜像，不会自己发现电路已移除）。
	_drop_all_jit_runners()
	_neighborsCache.clear()
	_dirtyChunks.clear()
	_dirtyNets.clear()
	_find1BuildMap.clear()
	_find1Handled.clear()
	_find1Visited.clear()
	_queue.clear()
	_notify.clear()
	# 显示侧缓存跟着新世界重建
	_frame_pending.clear()
	_last_slots = PackedInt32Array()
	_led_table = PackedInt32Array()
	_led_dst_slots = PackedInt32Array()
	_led_global_slots = 0
	_led_table_dirty = true
	_display_mark = 0

# 全量同步辅助：把登记过的全部 net 电平刷进信号纹理（加载/清空后校正用，低频）
func syncAllSignalLevels() -> void:
	var tex:SWSignalTexture = SWSignalTexture.instance
	if tex == null:
		return
	for net in _netById:
		if net != null:
			tex.set_level(net.netId, net.curSignal == SWDefine.CircuitSignal.HIGH)
			net.paintedSignal = net.curSignal
	tex.flush()

func updateBuildCircuit(builds:Array[SWBuildItemDefine])->Array[SWBuildItemDefine]:
	if not buildManager:
		return []
	if idling == true:
		return []
	if builds.is_empty():
		return []
	prepareRebuild()
	#查找受影响的所有建筑
	var affectBuilds:Array[SWBuildItemDefine] = find1(builds)
	#将这些受影响的建筑物关联的电路清空
	clearBuildsCircuitState(affectBuilds)
	#每个建筑物创建net
	createNets(affectBuilds)
	#分配 netId（信号纹理索引）：必须在清 net 清除前，保证 pinNetMap 里的 net 都拿到编号
	_assignNetIds(affectBuilds)
	#对wire多余的net进行重置
	resetEmptyWireNet(affectBuilds)
	# netId 分配/空 net 清理完成后统一失效渲染部件：分帧重建让帧期间区块可能
	# 先烘实例块（那时 pinNetMap 为空或 netId 还是 -1），烘完 _geomValid=true 就
	# 不再重烘 ⇒ 电线 net_id 永久停在 -1，颜色静止（帧槽/自采样槽每拍重写照常闪）。
	for b in affectBuilds:
		b.markRenderPartsDirty()
	#net 记录所属电路控制：求值时用它拉取源输入
	bindNetOwner(affectBuilds)
	#方向构建依赖电路
	getCircuit(affectBuilds)
	createCircuit(_filterNonWire(affectBuilds))

	return affectBuilds

#读档专用：阶段顺序与 updateBuildCircuit 完全一致（加载结果对建筑遍历顺序敏感，
#不能跳步也不能重排），只是按时间预算分帧，每批之间让出主线程。
#on_stage.call(stage:int, percent:float)；stage 0..8。
#单批预算：太小会让每帧的等待时间占满（读档总时长翻倍），太大则卡顿明显。
const STAGED_BUDGET_USEC:int = 50000
#预算的最细粒度（每次喂 fn 的建筑数），避免单个超慢批次把预算撑破太多
#（重建端口阶段单建筑可达数百微秒，粒度要小才能守住 50ms 预算）
const STAGED_STEP:int = 64
func updateBuildCircuitStaged(builds:Array[SWBuildItemDefine], tree:SceneTree, on_stage:Callable,
		budget_usec:int = STAGED_BUDGET_USEC, step:int = STAGED_STEP) -> Array[SWBuildItemDefine]:
	if not buildManager or idling or builds.is_empty():
		return []
	prepareRebuild()
	var total:int = builds.size()
	# 1) find1：邻居扩展（累加态，最后一次调用才产出结果）
	var affectBuilds:Array[SWBuildItemDefine] = []
	var i:int = 0
	while i < total:
		var t0:int = Time.get_ticks_usec()
		while i < total:
			var next:int = mini(i + step, total)
			var res:Array[SWBuildItemDefine] = find1(builds, i, next)
			i = next
			if i >= total:
				affectBuilds = res
			if Time.get_ticks_usec() - t0 >= budget_usec:
				break
		on_stage.call(0, float(i) / float(total))
		if i >= total:
			break
		await tree.process_frame
	var affectTotal:int = affectBuilds.size()
	if affectTotal == 0:
		return affectBuilds
	# 2) 重置建筑电路状态
	var forDelCircuit:Dictionary = {}
	await _staged_range(func(from:int, to:int) -> void:
		var part:Dictionary = resetBuildCircuitState(affectBuilds, from, to)
		for c in part:
			forDelCircuit[c] = true, affectTotal, 1, tree, on_stage, budget_usec, step)
	# 3) 重建端口
	await _staged_range(func(from:int, to:int) -> void:
		initBuildPortState(affectBuilds, from, to), affectTotal, 2, tree, on_stage, budget_usec, step)
	dropCircuits(forDelCircuit)
	# 4) 建立 net
	await _staged_range(func(from:int, to:int) -> void:
		createNets(affectBuilds, from, to), affectTotal, 3, tree, on_stage, budget_usec, step)
	# 5) 清理空 net
	await _staged_range(func(from:int, to:int) -> void:
		resetEmptyWireNet(affectBuilds, from, to), affectTotal, 4, tree, on_stage, budget_usec, step)
	# 6) net 挂回电路控制
	await _staged_range(func(from:int, to:int) -> void:
		bindNetOwner(affectBuilds, from, to), affectTotal, 5, tree, on_stage, budget_usec, step)
	# 分配 netId（信号纹理索引）：全量重建最后一批完成后统一分配
	_assignNetIds(affectBuilds)
	# 与 updateBuildCircuit 同口径：netId 落定后失效渲染部件，覆盖「让帧期间先烘」的窗口
	for b in affectBuilds:
		b.markRenderPartsDirty()
	# 7) 元件表达式
	await _staged_range(func(from:int, to:int) -> void:
		getCircuit(affectBuilds, from, to), affectTotal, 6, tree, on_stage, budget_usec, step)
	# 8) 电路分组
	var nonWire:Array[SWBuildItemDefine] = _filterNonWire(affectBuilds)
	await _staged_range(func(from:int, to:int) -> void:
		createCircuitRange(nonWire, from, to), nonWire.size(), 7, tree, on_stage, budget_usec, step)
	# 9) 首轮求值（整体一次，不切分：求值依赖完整拓扑）
	on_stage.call(8, 0.0)
	await tree.process_frame
	evaluateCircuits(nonWire)
	on_stage.call(8, 1.0)
	# 读档完成：释放本轮重建累积的邻接缓存/队列，这些数据下次重建会重算。
	# 不释放会常驻 RAM（6万建筑的邻居 Dictionary 可达数十 MB）。
	_neighborsCache.clear()
	_queue.clear()
	_notify.clear()
	return affectBuilds

#按时间预算跑一个逐建筑阶段，超预算就报进度并让出主线程
func _staged_range(fn:Callable, total:int, stage:int, tree:SceneTree, on_stage:Callable,
		budget_usec:int = STAGED_BUDGET_USEC, step:int = STAGED_STEP) -> void:
	var i:int = 0
	while i < total:
		var t0:int = Time.get_ticks_usec()
		while i < total:
			var next:int = mini(i + step, total)
			fn.call(i, next)
			i = next
			if Time.get_ticks_usec() - t0 >= budget_usec:
				break
		on_stage.call(stage, float(i) / float(total))
		if i < total:
			await tree.process_frame
	
func buildSignalChanged(build:SWBuildItemDefine) -> Array[SWBuildItemDefine]:
	var seeds:Array[SWBuildItemDefine] = [build]
	return buildSignalsChanged(seeds)

#一拍内多个源（多个时钟）合并到同一求值轮次。
#增量驱动：只有输入 net 在本轮翻过电平的门才需要重新求值，
#下游只沿「输出电平真的变了」的边继续展开，因此每拍代价是 O(真实变化的下游规模)。
#cull=true：只有视野内的电线与非门刷显示，视野外且不含寄存器的电路不参与求值（每拍时钟驱动的那一轮）。
#压力测试用）；其他调用（玩家点击/按钮、读档、测试）默认 false，全量刷作为显示基线。
#含寄存器的电路无论可见与否都照算——寄存器状态不能停（见视野裁剪说明）。
#cycles > 1：这一轮连推多个完整 clk 周期（高频时钟档的批量推进，见 _expr_advance）。
#只有「唯一时钟元件驱动的表达式 DAG 电路」能一次跑多拍，其余按 1 拍处理。
func buildSignalsChanged(seeds:Array[SWBuildItemDefine], cull: bool = false,
		want_builds: bool = true, cycles: int = 1) -> Array[SWBuildItemDefine]:
	# 每次 dispatch 重置批量标志：只有 _expr_advance 真走了 run_ticks 才会被置 true，
	# 否则（gate 引擎回退 / 无原生 / clk_slot 解析不到）实测刷新率会沿用上一轮的值。
	dbg_batch_applied = false
	dbg_clk_phases = 0
	# T1.10 GPU 后端：整电路扁平布尔算子并行求值（用户方案）。失败自动回退 CPU 增量路径。
	if cpu_backends_enabled or gpu_backend_enabled:
		var before := _snapshot_reg_states(seeds)
		if _eval_backends(seeds, cull, cycles):
			_settle_register_cascade(seeds, cull, before)
			return _finishNotify(want_builds)
	var epoch:int = SWCommon.NextEvalEpoch()
	_curEpoch = epoch
	_dirtyChunks.clear()
	_dirtyNets.clear()
	_notify.clear()
	_collectingNotify = true
	_queue.clear()
	for seed in seeds:
		if seed.circuit == null:
			continue
		var comp:SWBuildComponentCircuit = seed.getCircuitCompoent()
		if comp.evalMark == epoch:
			continue
		_compOut(comp)
	_drainQueue()
	_collectingNotify = false
	SWCommon.dbgEvaluated = _notify.size()
	SWCommon.dbgQueue = _lastQueueSize
	return _finishNotify(want_builds)

# want_builds=false 时直接清表返回空：时钟 tick 路径不读返回，
# （refresh_signal_chunks 只用 dirty net 与信号纹理），没必要每拍把 _notify 里
# 几百~几千个组件回填成 build 数组——那是一次纯分配 + 纯遍历。
func _finishNotify(want_builds: bool = true) -> Array[SWBuildItemDefine]:
	if not want_builds:
		_notify.clear()
		var none:Array[SWBuildItemDefine] = []
		return none
	# _notify 存的是组件，回填成 build 列表（外部签名保持 Array[SWBuildItemDefine]）。
	# 目前 refresh_signal_chunks 已不依赖内容，仅为兼容旧路径/测试返回。
	var notifyArr:Array[SWBuildItemDefine] = []
	for comp in _notify:
		if comp != null:
			var b:SWBuildItemDefine = comp.buildRef
			if b != null:
				notifyArr.append(b)
	_notify.clear()
	return notifyArr

# 一拍内级联收敛：寄存器拿别的寄存器的 Q 当时钟（级联计数器/分频链）时，
# 本拍刚算出来的 Q 要到下一轮求值才会被下级寄存器看到——同一个时钟沿的进位因此被
# 拖到下一次点击/下一拍才出现，看起来就是「没动它的寄存器自己变了」。
# 这里在同一个求值回合里继续推，直到没有寄存器再变化（上限 SETTLE_LIMIT 轮）。
# D 仍按每轮开始前的快照采样（见组件注释「同步电路必须同时采样」），所以级联只发生在
# 时钟上，不会让数据在移位寄存器里穿多级。
const SETTLE_LIMIT: int = 8

func _circuit_reg_state(circuit) -> PackedInt32Array:
	if _gpu_backends.has(circuit):
		var gb: Dictionary = _gpu_backends[circuit]
		var ge = gb.get("engine")
		if ge != null and ge.has_method("read_reg_state"):
			return ge.read_reg_state()
		return PackedInt32Array()
	if _cpu_backends.has(circuit):
		var cb: Dictionary = _cpu_backends[circuit]
		var expr = cb.get("expr")
		if expr != null:
			return expr.lock_state
		var ce = cb.get("engine")
		if ce != null and ce.has_method("read_reg_state"):
			return ce.read_reg_state()
	return PackedInt32Array()

func _snapshot_reg_states(seeds: Array[SWBuildItemDefine]) -> Array:
	var circuits: Array = []
	for seed in seeds:
		if seed == null or seed.circuit == null:
			continue
		if not circuits.has(seed.circuit):
			circuits.append(seed.circuit)
	var states: Array = []
	for circuit in circuits:
		states.append(_circuit_reg_state(circuit).duplicate())
	return [circuits, states]

func _settle_register_cascade(seeds: Array[SWBuildItemDefine], cull: bool, snap: Array) -> void:
	if snap.is_empty():
		return
	var circuits: Array = snap[0]
	if circuits.is_empty():
		return
	var prev: Array = snap[1]
	for _round in SETTLE_LIMIT:
		var changed := false
		for k in range(circuits.size()):
			var now: PackedInt32Array = _circuit_reg_state(circuits[k])
			var old: PackedInt32Array = prev[k]
			if now.size() != old.size():
				changed = true
			else:
				for i in range(now.size()):
					if now[i] != old[i]:
						changed = true
						break
			prev[k] = now.duplicate()
		if not changed:
			return
		# 级联复跑是「同一拍的补算」，不是新的 clk 周期：不计入实测刷新率
		if not _eval_backends(seeds, cull, 1, false, false):
			return

# 编译走纯数据网表路径（step 1）：true 时 _compiled_prog 先导出 SWNetlist 再编译。
# 已默认打开：test_netlist_compile.gd 在 5 条存档（含 64x寄存器 / 时钟 / 灯组）上
# 逐字段对拍过「老路径 vs 网表路径」，slot 编号 / LED 分组 / 显示表完全一致。
# 关掉它可一键回到老路径（保留两边共存，方便对拍回归）。
var use_netlist_compile: bool = true

# 懒编译：电路 → SWGateProgram（gate 规模路由判据；GPU/CPU 后端共用同一份）
func _compiled_prog(circuit) -> SWGateProgram:
	if _compiled_progs.has(circuit):
		return _compiled_progs[circuit]
	var compiler := SWGateCompiler.new()
	compiler.use_netlist_path = use_netlist_compile
	var prog: SWGateProgram = compiler.compile(circuit.buildArr)
	_compiled_progs[circuit] = prog
	# 新电路意味着新灯泡：GPU LED 表要重建（帧槽此时多半还没烘出来，重建会保持 dirty 等下拍）
	_led_table_dirty = true
	return prog

# 懒化简：电路 → 化简后的 gate 表（SWGateOptimizer 产物）。
# slot 空间与 dst 编号与原 prog 完全一致（回填表直接复用），只是 gates 的 op/srcs 换了。
func _simplified_prog(circuit) -> SWGateProgram:
	if _simplified_progs.has(circuit):
		return _simplified_progs[circuit]
	var simple: SWGateProgram = GATE_OPTIMIZER.new().optimize(_compiled_prog(circuit))
	_simplified_progs[circuit] = simple
	return simple

# 本拍该用哪份 gate 表求值（两份的 slot 空间相同，回填永远用 _compiled_prog 那一份）
func _eval_prog(circuit) -> SWGateProgram:
	return _simplified_prog(circuit) if use_simplified_eval else _compiled_prog(circuit)

# 切换「简化表达式求值」（性能面板的「电路/非门跟随电平」开关驱动）。
# 两份程序不通用（gates 不同），所以已经在跑的后端必须重建；重建是懒的，
# _ensure_cpu_backend / _ensure_gpu_backend 下一拍比对 "simple" 标记自行失效重来。
# 这里刻意不 clear()：否则切换瞬间两套后端全空，静止电路（没有源在翻电平）
# 要等到下一次源变化才重建，期间 _cpu_backends 的统计与诊断会凭空掉干净。
func set_use_simplified_eval(v: bool) -> void:
	if use_simplified_eval == v:
		return
	use_simplified_eval = v

# 化简收益诊断（性能面板/测试用）：gate 条数不变，看有多少条被改写成了更便宜的形式
func get_simplify_stats(circuit) -> Dictionary:
	var raw := _compiled_prog(circuit)
	var opt := GATE_OPTIMIZER.new()
	var simple: SWGateProgram = opt.optimize(raw)
	return {
		"gates": raw.gate_count,
		"optimized": opt.optimized_gates,
		"loop_slots": raw.loop_nets,
		"same": simple.gate_count == raw.gate_count,
	}

# 后端统一入口（每拍首轮同一轮次内完成全部电路）。
# · gate 达阈值的大电路 → GPU：共享 RD 上多引擎录制 list → 一次 submit → 一次 sync → 批量读回
# · 其余电路 → CPU 数据驱动（SWSignalEvalCPU 扁平 gate 单循环）
# 返回 true 表示全部电路已由后端接管；任一 GPU 大电路引擎不可用则整体回退 CPU 路径。
# 两路都无后端的电路落旧组件链
# 诊断计时累加器（微秒，每次 _eval_backends 开头清零）。
# [0]=收集输入段 [1]=net发布回填循环 [2]=engine求值 [3]=回填总计 [4]=notify/LED刷新 [5]=净回读
var dbg_phases: PackedInt64Array = PackedInt64Array()
# 本轮翻转电平的 net 数（每次 _eval_backends 清零）。
var dbg_flip_nets: int = 0
# notify 刷新里单组件 >200us 的次数与最后一个的脚本名（诊断尖峰用）
var dbg_slow_recal: int = 0
var dbg_slow_recal_script: String = ""
# 诊断开关：true 时逐组件采样 reCalSignals 耗时（每拍两次系统调用/组件，日常必须关闭）
var dbg_time_recal: bool = false
# ========== 回填策略开关（完整显示 / 只算三类元件的压测档） ==========
# 默认全开：电线（net 电平）与非门（组合门贴图）都跟随电路每拍刷新。
#
# backfill_net_signal：是否把求值结果写回 net.curSignal。
#   true（默认）→ 连线颜色随信号变化
#   false       → 连线颜色不再随信号变化（信号纹理停在最后一次写入值）
# backfill_gate_display：是否刷新非门（组合门）贴图。
#   true（默认）→ 非门随输入变亮暗
#   false       → 非门停在初始档位不变。
#
# 两项都关掉是 64x 存档的压测配置（全显示 15.4ms vs 只算三类 5.3ms，2.9 倍）。
# 只用于性能对比；正常游戏保持全开，电线与非门才会跟着电路刷新。
# 无论开关如何，LED / 寄存器 / 开关（源）三类元件的**永远正确刷新**。
var backfill_net_signal: bool = true
var backfill_gate_display: bool = true

# ========== 简化表达式求值 ==========
# true：后端用化简后的 gate 表（SWGateOptimizer：双非门抵消、单输入线与直通、
#       AND 去重/常量折叠）求值，少算几步。
# false：用未简化的 gate 表（每一级门都真算一遍）。
# 与 backfill_net_signal 反向联动：性能面板关掉「电路/非门跟随电平」（压测档）
# 时玩家看不见门在动，于是连求值也走简化版；打开时恢复未简化版。
# 两份 prog 的 slot 空间与回填表完全一致，所以切换只影响求值，不影响显示正确性。
var use_simplified_eval: bool = false

# ========== 视野裁剪（产品要求：视野外的电线与非门不刷显示，只计算寄存器） ==========
# 两层裁剪：
#   1. 整条电路与视口不相交：含寄存器的照旧整条求值（Q 是状态，一停下来计数器就断了，
#      而视野外的只计算寄存器就是这个意思），只是不回填任何电线/非门显示。
#      不含寄存器的（纯连线、纯组合）没有状态，看不见时算出来没人读，整条跳过求值。
#   2. 只有一部分在视野里的电路：照旧整条求值（信号必须连着算才不会算错），
#      但回填只显示视野内的电线与非门（见 SWGateProgram.net_view_idx）。
# 寄存器 / LED / 开关（源）三类元件的状态与贴图帧永远全量同步，不参与裁剪；
# 被裁剪的只有「跟随电路刷新」的电线与非门两类显示。
# 只作用于「每拍时钟驱动」的那一轮（buildSignalsChanged(clocks, true)）：
# 读档/重建/玩家点击等一次性轮次一律全量刷，作为显示正确性的基线。
# 这样镜头移回来时纹理/帧槽里至少是一个一致（最多偏旧）的值，不会闪黑线。
var view_cull_enabled: bool = true
# 裁剪矩形（世界像素，由绘制层推进来：已按区块对齐并外扩 unload_margin_chunks 圈）
# 默认无限大 = 不裁剪：相机事件到达前、以及 headless 测试保持完整显示
var _cull_rect: Rect2 = Rect2(-1e9, -1e9, 2e9, 2e9)
# 矩形拆成整数边界：热点里只做 int 比较，避开 Rect2/Vector2 的浮点与类型转换开销
var _cull_x0: int = -1000000000
var _cull_y0: int = -1000000000
var _cull_x1: int = 1000000000
var _cull_y1: int = 1000000000
# 视口变更戳：与各 prog.cull_stamp 比对，决定视野下标表要不要重建
var _cull_stamp: int = 0
# 诊断（每次 _eval_backends 清零）：视野外整条跳过求值的电路数 / 视野外但含寄存器照算的电路数
var dbg_cull_skipped: int = 0
var dbg_cull_stateful: int = 0

# 绘制层在视口变化时推进来（见 SWBuildLayer._sync_circuit_view_rect）
func set_view_rect(rect: Rect2) -> void:
	if rect == _cull_rect:
		return
	_cull_rect = rect
	_cull_x0 = int(rect.position.x)
	_cull_y0 = int(rect.position.y)
	_cull_x1 = int(rect.end.x)
	_cull_y1 = int(rect.end.y)
	_cull_stamp += 1

func get_view_rect() -> Rect2:
	return _cull_rect

# 建筑或区块原点（都是世界像素坐标）是否在视口内
func _pos_in_view(p: Vector2i) -> bool:
	return p.x >= _cull_x0 and p.x < _cull_x1 and p.y >= _cull_y0 and p.y < _cull_y1

# 一根 net 要不要刷显示：它的连线覆盖到的区块有任一个在视口内就算可见。
# chunkPosArr 为空 = 覆盖范围未知（没有连线组的 net，例如门直连负载），保守当作可见
func _net_in_view(net: SWNet) -> bool:
	if net == null:
		return true
	var arr: Array[Vector2i] = net.chunkPosArr
	var n: int = arr.size()
	if n == 0:
		return true
	for k in n:
		if _pos_in_view(arr[k]):
			return true
	return false

# 整条电路是否与视口相交（用建组时算好的包围盒；L 形斜长条会被保守判为可见）
func _circuit_in_view(circuit) -> bool:
	var r: Rect2 = circuit.cullRect
	if r.size.x <= 0.0 or r.size.y <= 0.0:
		return true
	return r.end.x > _cull_x0 and r.position.x < _cull_x1 \
			and r.end.y > _cull_y0 and r.position.y < _cull_y1

# 电路里有没有寄存器（决定视野外能不能整条不算）：寄存器的 Q 是状态，
# 停下来就丢拍；纯连线/纯组合电路没有状态，看不见时算出来没人读。
# prog 是懒编译缓存，这里取一次后的 GPU 路由还要用，不重复编译。
func _circuit_has_register(circuit) -> bool:
	return not _compiled_prog(circuit).reg_slots.is_empty()

# 重建视野下标表：只在「视口变了之后的第一拍」跑一次 O(n) 扫描。
# 同时在扫描中把视野外元件的 prev 哨兵置为 -1：它回到视野内那一拍必然判为「变了」，
# 于是补写正确的电平；视野外期间 curSignal/帧槽保持上一次写进去的值（一致、不闪黑）。
func _refresh_view_index(prog: SWGateProgram) -> void:
	prog.cull_stamp = _cull_stamp
	var net_n: int = prog.net_list.size()
	var nvi := PackedInt32Array()
	nvi.resize(net_n)
	var np: int = 0
	var n_prev: PackedInt32Array = prog.net_prev_bit
	var has_prev: bool = n_prev.size() == net_n
	for i in net_n:
		if _net_in_view(prog.net_list[i]):
			nvi[np] = i
			np += 1
		elif has_prev:
			n_prev[i] = -1
	if np < net_n:
		nvi.resize(np)
	prog.net_view_idx = nvi
	var g_n: int = prog.gate_out_slots.size()
	var gvi := PackedInt32Array()
	gvi.resize(g_n)
	var gp: int = 0
	var g_prev: PackedInt32Array = prog.gate_prev_level
	var has_gprev: bool = g_prev.size() == g_n
	var refs: Array = prog.gate_refresh_comps
	for gi in g_n:
		var rr = refs[gi] if gi < refs.size() else null
		var b: SWBuildItemDefine = rr.buildRef if rr != null else null
		# 取不到建筑位置就保守刷（不能冒「永远不刷」的风险）
		if b == null or _pos_in_view(b.buildAxisPos):
			gvi[gp] = gi
			gp += 1
		elif has_gprev:
			g_prev[gi] = -1
	if gp < g_n:
		gvi.resize(gp)
	prog.gate_view_idx = gvi

# ========== SPEC-05 唯一表达式 DAG（用户方案） ==========
# true：编译期把 (op, srcs) 相同的运算合并成一个「唯一表达式」，每拍只算一次。
#       64x 存档实测：5152 个 gate 压成 178~28242 个唯一表达式（按电路切分后）。
# false：退回原 gate 表逐层求值（等价性已验证，作为回退路径）。
var enable_expr_dag: bool = true

# 诊断：本拍显示刷新里被合并掉的重复 set_level 次数
var dbg_frame_dedup: int = 0
# 最近一次回填使用的 slot 数组（LED 批量匹配读它）
var _last_slots: PackedInt32Array = PackedInt32Array()
# 诊断：LED 批量刷新累计耗时（微秒）
var dbg_led_usec: int = 0
# 诊断：组合门批量刷新累计耗时（微秒）
var dbg_gate_usec: int = 0
# 显示刷新去重标记（每次回填 +1，见 _applyBackendResult）
var _display_mark: int = 0

# ========== GPU LED resolve（灯泡亮灭交给 GPU 算，CPU 不再逐拍遍历） ==========
# 灯泡亮灭 = OR(输入 slot)，语义与 SWBuildComponentCircuitLed.reCalSignals 一致。
# CPU 路径（_refreshLedDisplay）在 64x 存档是 9ms/帧，这里改成：
#   - 编译期已有灯泡分组表（同组 = 输入集合相同，见 SWGateProgram.led_group_*）；
#   - 每条电路在「全局 slot buffer」里分一段固定区间（prog.gpu_slot_base），每拍只把本拍 slots 上抛；
#   - 在 RD 上一次 dispatch（render/sw_signal_led.glsl）按组算完（一组一次 OR，再广播给组内帧槽），
#     与原来的 set_level(frameSlot) 完全同一落地路径（draw shader 不变）。
# use_led_gpu=false 或后端不支持（CPU 后端 / shader 加载失败）时自动回退 CPU 遍历。
var use_led_gpu: bool = true
var _led_table_gen: int = 0
var _led_table_dirty: bool = true
# 组表（stride LED_TABLE_STRIDE，见 _sync_led_gpu_table）
var _led_table: PackedInt32Array = PackedInt32Array()
# 帧槽表：组表里的 dst_off/dst_count 指向这里（连续存放各组的帧槽）
var _led_dst_slots: PackedInt32Array = PackedInt32Array()
var _led_table_us: int = 0
var _led_global_slots: int = 0

# ========== 显示刷新去重（大存档卡顿治理） ==========
# NOT / LED / 寄存器的亮灭刷新最终都落到 SWSignalTexture.set_level(frameSlot, high)。
# 一次求值里同一个组件会被多次触达，导致同一个 frameSlot 被反复写（64x 存档实测
# 每拍 5.6k 次 set_level 只为决定 ~几百个帧槽），但 set_level 还要过
# SWSignalTextureGPU.instance 的 getter，非常贵。
# 这里按「拍」批量收集，同一帧槽只保留最后一次写入，再统一刷到纹理。
# 只对纯显示写入做合并（signal_state 仍在发布点立即写），所以语义不变：
# 同一帧槽在一拍内被多次写时，最终值本来就只取决于最后一次。
var _frame_pending: Dictionary = {}   # frameSlot:int -> bool
var _frame_flush_active: bool = false

# 登记一次帧槽写入（供组件侧调用）；merge=false 时立即写纹理（保持旧行为）
func submitFrameState(frameSlot: int, high: bool) -> void:
	if _frame_flush_active:
		_frame_pending[frameSlot] = high
		dbg_frame_dedup += 1
		return
	var tex: SWSignalTexture = SWSignalTexture.instance
	if tex != null:
		tex.set_level(frameSlot, high)

# 拍末统一刷帧槽（一槽一次），然后清空
func _flushFrameStates() -> void:
	if _frame_pending.is_empty():
		return
	var tex: SWSignalTexture = SWSignalTexture.instance
	if tex == null:
		_frame_pending.clear()
		return
	for slot in _frame_pending:
		tex.set_level(slot, _frame_pending[slot])
	_frame_pending.clear()

func _eval_backends(seeds: Array[SWBuildItemDefine], cull: bool = false,
		cycles: int = 1, clear_dirty: bool = true, count_phases: bool = true) -> bool:
	dbg_phases.resize(6)
	dbg_phases.fill(0)
	dbg_flip_nets = 0
	dbg_cull_skipped = 0
	dbg_cull_stateful = 0
	dbg_slow_recal = 0
	dbg_slow_recal_script = ""
	# 移动中降档：本拍取第几段。同拍内所有电路共用同一段，进度一致且不重复。
	if display_throttled:
		_slice_turn = (_slice_turn + 1) % MOVING_SLICES
	else:
		_slice_turn = 0
	var circuits: Array = []
	for seed in seeds:
		if seed == null or seed.circuit == null:
			continue
		if not seed.circuit in circuits:
			circuits.append(seed.circuit)
	if circuits.is_empty():
		return false
	# 视野裁剪第一层：整条不可见的电路里，只有不含寄存器的才连求值一起跳过；
	# 含寄存器的照旧每拍算（Q 要跟着时钟走），只是不回填电线/非门显示。
	# 含时钟的电路每拍都在种子集合里，镜头移回来下一拍自然接上刷新，不需要补算队列。
	# 全部被筛掉时要返回 true 交给本函数「处理完毕」，
	# 否则调用方会退回旧组件链、把视野外的电路全算一遍。
	if cull and view_cull_enabled:
		var seed_circuits: int = circuits.size()
		var kept: Array = []
		for circuit in circuits:
			if _circuit_in_view(circuit):
				kept.append(circuit)
			elif _circuit_has_register(circuit):
				kept.append(circuit)
				dbg_cull_stateful += 1
			else:
				dbg_cull_skipped += 1
		circuits = kept
		if circuits.is_empty():
			return seed_circuits > 0
	var gpu_circuits: Array = []
	for circuit in circuits:
		# 批量推进（cycles > 1）只走 CPU 表达式路径：GPU 引擎按「一拍一次 dispatch」写死的，
		# 拿它连跑多拍会少算周期。高频档宁愿慢一点，也不能把时钟周期数算错。
		if cycles <= 1 and gpu_backend_enabled \
				and _compiled_prog(circuit).gate_count >= GPU_MIN_GATES:
			gpu_circuits.append(circuit)
	var rd: RenderingDevice = null
	if not gpu_circuits.is_empty():
		rd = _ensure_shared_rd()
		if rd == null:
			gpu_circuits.clear()
		else:
			# 懒建后端；任一电路建不起来就全部落 CPU（避免部分电路已求值状态擕裂）
			# 简化开关变了也要重建：gates 不同，engine 内部缓冲与 prev 基线都不一样
			for circuit in gpu_circuits:
				if not _gpu_backends.has(circuit) \
						or bool(_gpu_backends[circuit].get("simple", false)) != use_simplified_eval:
					_ensure_gpu_backend(circuit)
				if not _gpu_engine_ok(circuit):
					gpu_circuits.clear()
					break
	var epoch:int = SWCommon.NextEvalEpoch()
	_curEpoch = epoch
	# 级联收敛（_settle_register_cascade）会带 clear_dirty=false 复跑本函数补拍：
	# 前几轮翻过的 net 标脏必须保留到拍末。若每轮都清，最后一轮往往没有新翻转
	# （n_prev 已更新），_dirtyNets 空手交给 refresh_signal_chunks → 信号纹理不写 →
	# 电线颜色冻在读档电平；帧槽每轮照写，所以只有电线不变、元件照常闪。
	if clear_dirty:
		_dirtyChunks.clear()
		_dirtyNets.clear()
		_notify.clear()
	_collectingNotify = true
	var handled := 0
	if not gpu_circuits.is_empty():
		for circuit in gpu_circuits:
			var gb: Dictionary = _gpu_backends[circuit]
			gb["engine"].write_sources_batch(_buildInputVals(gb["prog"]))
		for circuit in gpu_circuits:
			_gpu_backends[circuit]["engine"].execute()
		rd.submit()
		rd.sync()
		for circuit in gpu_circuits:
			var gb: Dictionary = _gpu_backends[circuit]
			var engine = gb["engine"]
			engine.end_tick()
			# 回填永远用未简化 prog（两份的 slot 空间与回填扁平表一致，且缓存只维护一份）
			_applyBackendResult(circuit, _compiled_prog(circuit),
					engine.take_readback(), engine.take_reg_state(), cull)
		handled += gpu_circuits.size()
	for circuit in circuits:
		if circuit in gpu_circuits:
			continue
		# 开关切换后需要重建对应后端（表达式 DAG 与 gate 表引擎状态不通用）
		var cb: Dictionary = _ensure_cpu_backend(circuit)
		if cb.is_empty():
			continue
		if enable_expr_dag and cb["expr"] == null:
			_cpu_backends.erase(circuit)
			cb = _ensure_cpu_backend(circuit)
		elif not enable_expr_dag and cb["expr"] != null:
			_cpu_backends.erase(circuit)
			cb = _ensure_cpu_backend(circuit)
		if cb.is_empty():
			continue
		var prog: SWGateProgram = cb["prog"]
		var engine: SWSignalEvalCPU = cb["engine"]
		# 子线程 JIT：活着就只 poll 快照回填，主线程不再花求值时间（clk 也不受单帧预算限制）。
		# poll 可能返回空（首个 chunk 还没发布）——那一拍退回主线程算一次，不能断拍。
		var jr = _jit_runner_for(circuit, cb)
		if jr != null:
			var jr_vals := _buildInputVals(prog)
			jr.submit(jr_vals)
			var snap: Dictionary = jr.poll()
			if not snap.is_empty():
				var jr_cyc: int = int(snap["cycles"])
				dbg_advance_cycles += jr_cyc
				if count_phases:
					dbg_clk_phases += jr_cyc * 2   # 一个整拍 = 两个相位
				_applyBackendResult(circuit, _compiled_prog(circuit),
						snap["slots"], snap["reg_state"], cull)
				handled += 1
				continue
		var _pt0 := Time.get_ticks_usec()
		var vals := _buildInputVals(prog)
		var _pt1 := Time.get_ticks_usec()
		var rb: PackedInt32Array
		var rs: PackedInt32Array
		if cb["expr"] != null:
			# ===== SPEC-05/06：表达式 DAG 求值（优先走 GDExtension 原生实现） ====
			# src 写入 → tick（内部完成快照 → Q/拓扑序求值/锁存/滚动）
			var expr: SWExprProgram = cb["expr"]
			var ev: PackedInt32Array = cb["expr_vals"]
			for i in mini(vals.size(), prog.input_slots.size()):
				ev[prog.input_slots[i]] = vals[i]
			# 注意：原生路径下 tick/run_ticks 返回的是新数组（结果在 C++ 内部缓冲里算出来的）。
			# 必须用返回值；同时把它存回后端，供下拍继续使用。
			var out_ev := _expr_advance(expr, ev, cycles, int(cb.get("clk_slot", -1)), count_phases)
			cb["expr_vals"] = out_ev
			ev = out_ev
			rb = ev
			# 直接取内部锁存数组（读取方只读，不改）。避免每拍 duplicate 一份寄存器状态。
			rs = expr.lock_state
		else:
			# 回退路径：原 gate 表逐层求值
			engine.clear_changed()
			engine.write_sources(vals)
			engine.evaluate()
			rb = engine.readback()
			rs = engine.read_reg_state()
		var _pt2 := Time.get_ticks_usec()
		var _pt3 := Time.get_ticks_usec()
		_applyBackendResult(circuit, _compiled_prog(circuit), rb, rs, cull)
		var _pt4 := Time.get_ticks_usec()
		dbg_phases[0] += _pt1 - _pt0
		dbg_phases[2] += _pt2 - _pt1
		dbg_phases[5] += _pt3 - _pt2
		dbg_phases[3] += _pt4 - _pt3
		handled += 1
	_collectingNotify = false
	SWCommon.dbgEvaluated = _notify.size()
	SWCommon.dbgQueue = 0
	return handled > 0

# 共享 local RD（一次性探测，不可用时不再重试）
func _ensure_shared_rd() -> RenderingDevice:
	if not _rd_probe_done:
		_rd_probe_done = true
		if RenderingServer.get_rendering_device() != null:
			_shared_rd = RenderingServer.create_local_rendering_device()
	return _shared_rd

func _gpu_engine_ok(circuit) -> bool:
	var backend: Dictionary = _gpu_backends.get(circuit, {})
	return not backend.is_empty() and not backend["engine"].is_broken()

# 懒构建：电路 → SWGateProgram + 引擎（缓存；电路结构变化时调用方需 clear_gpu_backend(circuit)）。
# 返回空 Dictionary 表示该电路无 GPU 后端（无 RenderingDevice/编译失败），调用方回退 CPU。
func _ensure_gpu_backend(circuit) -> Dictionary:
	if _gpu_backends.has(circuit):
		var cached: Dictionary = _gpu_backends[circuit]
		# 空 dict 是「无 RenderingDevice/编译失败」的永久标记；否则要校对简化开关
		if cached.is_empty() or bool(cached.get("simple", false)) == use_simplified_eval:
			return cached
		_gpu_backends.erase(circuit)
	# 无 RenderingDevice（headless）直接缓存空 dict，避免每拍重做 setup
	var rd := _ensure_shared_rd()
	if rd == null:
		_gpu_backends[circuit] = {}
		return {}
	var prog := _eval_prog(circuit)
	var engine := SWSignalEvalGPU.new()
	engine.setup(prog, rd)
	if not engine.is_broken():
		# 把 CPU 寄存器当前状态灌入引擎（qState/lastClk 按 reg_slots 序）
		var q := PackedInt32Array()
		var lc := PackedInt32Array()
		for i in prog.reg_slots.size():
			var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
			q.append(1 if reg != null and reg.qState == SWDefine.CircuitSignal.HIGH else 0)
			lc.append(-1 if reg == null or reg.lastClk == SWDefine.CircuitSignal.NONE \
					else (1 if reg.lastClk == SWDefine.CircuitSignal.HIGH else 0))
		engine.init_reg_state(q, lc)
		# 首次创建灌入当前 net 电平 + 寄存器 Q（拍前基线），否则 GPU 以全 0 起算与 CPU 状态不一致。
		var prev_slots := PackedInt32Array()
		prev_slots.resize(prog.slot_count)
		prev_slots.fill(0)
		for net in prog.net_to_slot:
			prev_slots[prog.net_to_slot[net]] = 1 if (net as SWNet).curSignal == SWDefine.CircuitSignal.HIGH else 0
		for i in prog.reg_slots.size():
			var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
			prev_slots[prog.reg_slots[i]] = 1 if reg != null and reg.qState == SWDefine.CircuitSignal.HIGH else 0
		engine.init_prev(prev_slots)
	_pinNetsSynced(prog)
	var backend := {"prog": prog, "engine": engine, "simple": use_simplified_eval}
	_gpu_backends[circuit] = backend
	return backend

# 丢弃该电路全部后端使下次 tick 重编译（包含化简后 prog 缓存）
func clear_gpu_backend(circuit) -> void:
	_gpu_backends.erase(circuit)
	_cpu_backends.erase(circuit)
	_pure_runtimes.erase(circuit)
	_compiled_progs.erase(circuit)
	_simplified_progs.erase(circuit)
	_drop_jit_runner(circuit)
	_jit_denied.erase(circuit)
	# 电路的灯泡集合变了：GPU LED 表下一拍重建
	_led_table_dirty = true

# 丢弃全部 CPU 后端（切换求值策略后需要重建：表达式 DAG 与 gate 表引擎状态不通用）
func clear_cpu_backends() -> void:
	_cpu_backends.clear()
	# 纯逻辑运行时也可能选错引擎（DAG/ gate 表），一并丢掉重建
	_pure_runtimes.clear()
	_drop_all_jit_runners()

# 「电线/非门跟随电平」开关的统一入口（性能面板 toggled 调它）。
# 关闭：连线颜色与非门贴图停在最后一次写入值，求值走简化版（压测档）。
# 打开：除了恢复两个旗标，还必须把冻结期间攒下的显示差补画出来 ——
#   关掉期间后端照算，但 net_prev_bit / gate_prev_level 不更新、display_synced 保持 true，
#   重新打开后增量比较拿「关前旧值」当基准：电平恰好回到旧值的 net/门被判「没变」，
#   纹理永远停在关前那一帧（这就是用户报的「开关失效」）。
#   这里把每条已编译 prog 的 display_synced 置回 false（下一拍走首轮全量刷），
#   并把两张 prev 缓存填 -1 哨兵（与视野裁剪回视野的补写机制同构，见 _refresh_view_index），
#   保证 force 拍里每根 net / 每个门都判「变了」而重写。led_group_prev 不受开关影响，不动。
#   化简/未简化两份 prog 共享这两张缓存的引用（SWGateOptimizer._copy_shared），填一次两份都生效。
func set_backfill_enabled(on: bool) -> void:
	backfill_net_signal = on
	backfill_gate_display = on
	set_use_simplified_eval(not on)
	if on:
		reset_display_caches()
		clear_cpu_backends()

# 把显示侧增量缓存整体作废：下一拍按「首轮」全量补画。
# 只动 backfill 开关管辖的两类（net 电平 / 组合门贴图）；LED 与寄存器永远正确刷新，不碰。
func reset_display_caches() -> void:
	# 兜底：启动时还没建后端、或电路刚重建的 net 可能 sigEpoch 已落后。
	# 冻结期 netBit/signalNow 不再 resolveNetSignal，所以这里先按当前电平把
	# sigEpoch / net_prev_bit 对齐一次，否则冻结期读到的永远是陈旧值。
	# 注意顺序：先 pin（用真实电平写基线），再在下面按常开口径把基线清 -1 全量补画——
	# 所以只在「关」的那一侧 pin，开的那一侧保持原来的全量重置语义。
	if not backfill_net_signal:
		for circuit in _compiled_progs:
			var p: SWGateProgram = _compiled_progs[circuit]
			if p != null:
				_pinNetsSynced(p)
	for circuit in _compiled_progs:
		var prog: SWGateProgram = _compiled_progs[circuit]
		if prog == null:
			continue
		prog.display_synced = false
		if prog.net_prev_bit.size() > 0:
			prog.net_prev_bit.fill(-1)
		if prog.gate_prev_level.size() > 0:
			prog.gate_prev_level.fill(-1)


# ==========================================================================
# 纯逻辑运行时（SimCore：状态自持 + 结果事件 = 边界 I/O）
#
# 与 _eval_backends 的分工：
#   _eval_backends ：在线路径——每拍从实体采样 → 算 → 直接写回实体（帧率优先）
#   本段：解耦路径——实体只在边界处喂一次输入命令 → 纯逻辑跑 → 结果事件交给订阅者。
# 纯逻辑一侧不碰任何组件字段（见 circuit/sim/sw_logic_runtime.gd），
# 适合：离线预跑 / 存档校验 / 无实体单测 / 未来 Verilator 后端接入的对照组。
# 默认不接管在线路径：开关打开前行为零变化。
# ==========================================================================
var _pure_runtimes: Dictionary = {}   # circuit -> SWLogicRuntime


# 懒建某条电路的纯逻辑运行时：第一次把实体侧状态**搬一次**过来，之后状态自持
func _ensure_pure_runtime(circuit) -> SWLogicRuntime:
	if _pure_runtimes.has(circuit):
		return _pure_runtimes[circuit]
	var prog: SWGateProgram = _compiled_prog(circuit)
	var rt := SWLogicRuntime.new()
	rt.setup(prog, enable_expr_dag)
	# 寄存器初值：从组件搬一次（方向就这一次：镜像 → 真值）
	var q := PackedInt32Array()
	var lc := PackedInt32Array()
	for i in prog.reg_slots.size():
		var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		q.append(1 if reg != null and reg.qState == SWDefine.CircuitSignal.HIGH else 0)
		if reg == null or reg.lastClk == SWDefine.CircuitSignal.NONE:
			lc.append(-1)
		else:
			lc.append(1 if reg.lastClk == SWDefine.CircuitSignal.HIGH else 0)
	rt.init_reg_state(q, lc)
	# 拍前基线：当前 net 电平（让第一拍的寄存器采样与旧世界一致）
	var prev := PackedInt32Array()
	prev.resize(prog.slot_count)
	prev.fill(0)
	for net in prog.net_to_slot:
		prev[prog.net_to_slot[net]] = 1 if (net as SWNet).curSignal == SWDefine.CircuitSignal.HIGH else 0
	for i in prog.reg_slots.size():
		prev[prog.reg_slots[i]] = q[i] if i < q.size() else 0
	rt.init_prev(prev)
	_pure_runtimes[circuit] = rt
	return rt


# 纯逻辑跑一拍：源电平只在边界处采一次（set_all_sources = 命令），
# 之后求值 + 状态推进全在运行时内部，实体字段一律不动。
func tick_pure_logic(circuits: Array) -> Array:
	var out: Array = []
	for circuit in circuits:
		var prog: SWGateProgram = _compiled_prog(circuit)
		var rt: SWLogicRuntime = _ensure_pure_runtime(circuit)
		rt.set_all_sources(_buildInputVals(prog))
		out.append(rt.tick())
	return out


# 结果 → 实体（订阅端）：把纯逻辑结果镜像回表现层。
# 直接复用在线路径的回填（net 电平 / 寄存器 / LED / 门），语义与 _eval_backends 一致；
# 差分信息（res.changed_*）供调用方决定要不要刷区块，只刷一部分。
func apply_pure_result(circuit, res: SWSimResult, cull: bool = false) -> void:
	if res == null or res.slot_vals.is_empty():
		return
	_applyBackendResult(circuit, _compiled_prog(circuit), res.slot_vals, res.reg_state, cull)

# ========== 移动中「降档分片」的显示回填 ==========
# 由 SWBuildLayerSystem.tick 每拍根据相机是否在移动设置：
# true 时元件状态照常更新，只是把「一拍扫全表」摊成「MOVING_SLICES 拍扫完」：
# 本拍只比 net / gate 的 1/MOVING_SLICES 段，段号按拍数轮转，几拍内全部跟上。
# 为什么不整段挂起（早期做法，已废）：挂起会让元件显示停在旧值，移动中新进视野的区块
# 干脆停在 off 帧，看起来就是「元件状态被重置」——这是不能接受的。
# 分片没有这个问题：任何元件最多滞后 MOVING_SLICES 拍（60fps 下 ~50ms），而且不丢变化
# （prev 基线是「上次真正画出去的值」，轮到它的那拍必然被判成「变了」）。
# 为什么不直接暂停 tick：暂停会让时钟停摆、寄存器不锁，移动一秒就丢一秒电路时间。
var display_throttled: bool = false
# 移动中分几拍扫完一轮：3 = 每拍只做 1/3 开销，滞后 0~2 拍（~50ms），看不出停顿。
const MOVING_SLICES: int = 3
# 本拍取第几段（_eval_backends 每轮推进一次，同拍内所有电路用同一段，进度一致不重复）
var _slice_turn: int = 0
# 本拍是否分片（display_throttled 且非首轮全量刷）
var _slice_now: bool = false

# 后端求值结果回填（GPU/CPU 数据驱动共用）。按「拍内阶段」拆成 5 段，便于单步计时与排查：
#   1) _applyNetSignals          net 电平回填 + 标脏（值变才标脏；加载后首算与 curSignal 同值时不标脏）
#   2) _syncRegisterStates       寄存器组件状态同步（q + last_clk）
#   3) _refreshFirstRoundDisplay 仅首轮回填（读档/重建后）全量刷显示；其余拍走 4)+5)
#   4) _refreshLedDisplay        灯泡：按组直接判亮灭（一组一次，组内广播）
#   5) _refreshGateDisplay       组合门：只刷「本拍电平变了」的（含兜底显示件）
# 显示刷新不依赖「net 值变化」事件，否则灯泡/门会停在存档值。
func _applyBackendResult(_circuit, prog: SWGateProgram, slots: PackedInt32Array, reg_state: PackedInt32Array, cull: bool = false) -> void:
	#首轮回填（读档/重建后）：resetBuildState 已把贴图重置成 off，且未变化的
	#net/寄存器不进通知集，必须全量刷一次显示（旧路径靠「每元件求值一次」顺带做到）。
	#之后每拍只刷「输入 net 翻过的负载 + 全电路 LED」。
	var force: bool = not prog.display_synced
	prog.display_synced = true
	# 首轮（force）必须全量：那一步会逐元件 reCalSignals，依赖当期准确的可见集与 sigEpoch
	_slice_now = display_throttled and not force
	_last_slots = slots
	# GPU LED resolve：本拍 slot 上抛（每条电路一段固定区间），灯泡亮灭交给主 RD 一次 dispatch。
	# 这里只做数组上传，没有任何逐灯泡遍历；表只在帧槽分配/电路变化时重建。
	var tex: SWSignalTexture = SWSignalTexture.instance
	var gpu_led: bool = use_led_gpu and tex != null and tex.has_led_pass()
	if gpu_led:
		if prog.gpu_slot_base < 0:
			_alloc_gpu_slot_base(prog)
		_sync_led_gpu_table(tex)
		# 上抛长度必须按本电路分到的区间裁（表达式 DAG 的 slot 空间可能比 slot_count 长，
		# 不裁会覆盖下一条电路的区间。
		tex.led_upload_slots(prog.gpu_slot_base, slots, prog.slot_count)
	var _at0 := Time.get_ticks_usec()
	# 视野裁剪：本拍只遍历「视野内」的电线与非门。下标表只在视口变化后的第一拍重建，
	# 而且当表已经覆盖全部元件（缩到很远、整屏都可见）时直接走原来的全量循环，不多一分开销。
	var net_vis: PackedInt32Array = prog.net_view_idx
	var gate_vis: PackedInt32Array = prog.gate_view_idx
	var cull_net: bool = false
	var cull_gate: bool = false
	if cull and view_cull_enabled:
		# 移动中不重建视野下标表：重建要对全部 net + 全部 gate 扫一遍（大存档上万个）。
		# 降档期间拿到的是旧表，所以下面把裁剪关掉、改用「全量 + 分片」——
		# 视野裁剪只是省工作量的优化，分片承担同样的职责且完全不依赖表的时效性。
		# cull_stamp 故意不写回，停下后的第一拍会重扫一次（那是玩家已经不动的时刻）。
		if prog.cull_stamp != _cull_stamp and not _slice_now:
			_refresh_view_index(prog)
			net_vis = prog.net_view_idx
			gate_vis = prog.gate_view_idx
		cull_net = net_vis.size() < prog.net_list.size()
		cull_gate = gate_vis.size() < prog.gate_out_slots.size()
	if _slice_now:
		# 旧表不能拿来分片：被裁掉的那些元件永远轮不到。宁可全量切片，也不能漏元件。
		cull_net = false
		cull_gate = false
	# ---- 回填策略开关（见 backfill_* 声明处的说明；默认全开 = 完整显示）----
	# 步骤 1：net 电平回填 + 标脏。关掉开关时连线颜色停在最后一次写入值。
	# net.sigEpoch 也不再维护，省掉 64x 存档每拍 ~4ms 的 11392 根 net 回填（纯压测用）。
	if backfill_net_signal:
		_applyNetSignals(prog, slots, net_vis, cull_net)
	var _at1 := Time.get_ticks_usec()
	# 步骤 2：寄存器状态同步。
	_syncRegisterStates(prog, reg_state, force)
	# 步骤 2.5：复位（南向 reset 高电平异步清零）。后端（C++/GPU）不认识 reset 脚，
	# 这里在回填后把 reset 高的寄存器 Q 清 0：改 reg_state（expr 路径即内部锁存数组）、
	# 改 Q slot 让本拍 net 回填/LED 上抛看见 0，再回灌 gate/pure 后端防下拍重新锁存回 1。
	var reset_cleared := false
	for i in prog.reg_slots.size():
		var rcomp := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		if rcomp == null:
			continue
		if rcomp.netValue(rcomp._worldDir(rcomp.RESET_REF)) == SWDefine.CircuitSignal.HIGH \
				and reg_state[i * 2] != 0:
			reg_state[i * 2] = 0
			slots[prog.reg_slots[i]] = 0
			reset_cleared = true
	if reset_cleared:
		# 子线程镜像里的 Q 改不到：直接停掉并退回主线程路径（本拍显示已按 reset 处理），
		# 否则下一拍运行器会把 reset 前的 Q 又跑回来，reset 等于没按。
		_drop_jit_runner(_circuit)
		_jit_denied[_circuit] = true
		if backfill_net_signal:
			_applyNetSignals(prog, slots, net_vis, cull_net)
		_syncRegisterStates(prog, reg_state, true)
		if gpu_led:
			tex.led_upload_slots(prog.gpu_slot_base, slots, prog.slot_count)
		var rq := PackedInt32Array()
		var rlc := PackedInt32Array()
		for i in prog.reg_slots.size():
			rq.append(int(reg_state[i * 2]))
			rlc.append(int(reg_state[i * 2 + 1]))
		var cb2: Dictionary = _cpu_backends.get(_circuit, {})
		if not cb2.is_empty():
			if cb2["expr"] != null:
				# Packed 数组 COW：改局部 reg_state 不会写回 expr 内部锁存数组，
				# 必须显式 set_lock_state，否则 reset 撤销后后端仍拿旧 Q=1 回写。
				cb2["expr"].set_lock_state(rq, rlc)
				for i in prog.reg_slots.size():
					cb2["expr_vals"][prog.reg_slots[i]] = int(reg_state[i * 2])
			else:
				cb2["engine"].init_reg_state(rq, rlc)
		elif _gpu_backends.has(_circuit):
			_gpu_backends[_circuit]["engine"].init_reg_state(rq, rlc)
		elif _pure_runtimes.has(_circuit):
			_pure_runtimes[_circuit].init_reg_state(rq, rlc)
	# 显示刷新全程开启帧槽合并：组件在 setFrameState 期间只登记，拍末统一刷一次。
	_frame_pending.clear()
	_frame_flush_active = true
	SWBuildComponentRenderable._activeOwner = self
	if force:
		# 步骤 3：首轮全量刷（帧槽收尾在函数内部完成，本函数直接返回）。
		_refreshFirstRoundDisplay(prog, gpu_led)
		return
	var _at2 := Time.get_ticks_usec()
	# 步骤 4 + 5：增量刷（force 恒为 false：true 已在上面 return；形参保留给全量刷回退分支）。
	if not gpu_led:
		_refreshLedDisplay(prog, force)
	_refreshGateDisplay(prog, gate_vis, cull_gate, force)
	var _at3 := Time.get_ticks_usec()
	# 拍末统一刷帧槽：本拍所有 NOT/LED/寄存器的显示状态合并后每槽只写一次。
	_flushFrameStates()
	_frame_flush_active = false
	SWBuildComponentRenderable._activeOwner = null
	dbg_phases[1] += _at1 - _at0
	dbg_phases[4] += _at3 - _at2

# ========== 回填步骤 1：net 电平回填 + 标脏 ==========
# 走编译期建好的平行数组（net_list / net_slots / net_prev_bit），纯下标访问：
# 原实现遍历 net_to_slot 字典，每根 net 一次哈希查表，64x 存档 11392 根实测 8ms/拍。
# cull_net=true 时只遍历 net_vis：视野外的 net 完全不写（curSignal / sigEpoch / 信号纹理都不动）。
func _applyNetSignals(prog: SWGateProgram, slots: PackedInt32Array,
		net_vis: PackedInt32Array, cull_net: bool) -> void:
	var n_list: Array = prog.net_list
	var n_slots: PackedInt32Array = prog.net_slots
	var n_prev: PackedInt32Array = prog.net_prev_bit
	if cull_net:
		# 视野外的电线：curSignal / sigEpoch / 信号纹理全不写。
		# _refresh_view_index 已把它们在 n_prev 置成 -1，回到视野内那一拍会补写。
		for k in net_vis.size():
			var vi: int = net_vis[k]
			var vnet: SWNet = n_list[vi]
			if vnet == null:
				continue  # 悬空输入私有 net 无实体对象（net_objects 占位 null），无显示可回填
			var vbit: int = slots[n_slots[vi]]
			if n_prev[vi] != vbit:
				n_prev[vi] = vbit
				dbg_flip_nets += 1
				_publishGpuNetSignal(vnet,
						SWDefine.CircuitSignal.HIGH if vbit == 1 else SWDefine.CircuitSignal.LOW)
			else:
				vnet.sigEpoch = _curEpoch
		return
	var net_n: int = n_list.size()
	# 移动中分片：本拍只比较 _slice_turn 段。区间按下标比例切，MOVING_SLICES 拍必然覆盖全表。
	var lo: int = 0
	var hi: int = net_n
	if _slice_now:
		lo = _slice_turn * net_n / MOVING_SLICES
		hi = (_slice_turn + 1) * net_n / MOVING_SLICES
	for i in range(lo, hi):
		var net: SWNet = n_list[i]
		if net == null:
			continue  # 悬空输入私有 net 占位 null，无显示可回填
		var bit: int = slots[n_slots[i]]
		# 翻转判断用 int 缓存（net.curSignal 是类型化枚举属性，读写各一次类型转换）。
		# 同拍 net 只需设 sigEpoch（漏设会让 netBit 判「本轮未解析」而掉回旧组件链）
		if n_prev[i] != bit:
			n_prev[i] = bit
			dbg_flip_nets += 1
			_publishGpuNetSignal(net,
					SWDefine.CircuitSignal.HIGH if bit == 1 else SWDefine.CircuitSignal.LOW)
		else:
			net.sigEpoch = _curEpoch

# ========== 回填步骤 2：寄存器组件状态同步 ==========
# 后端路径寄存器不走 reCalSignals（防重复锁存），Q 翻转时在这里同步刷贴图帧槽。
# 否则 GPU/CPU 数据驱动路径下寄存器显示冻住；首轮（force）无条件刷（Q 没变但贴图已被重置）。
func _syncRegisterStates(prog: SWGateProgram, reg_state: PackedInt32Array, force: bool) -> void:
	for i in prog.reg_slots.size():
		var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		if reg == null:
			continue
		var prev_q: SWDefine.CircuitSignal = reg.qState
		reg.qState = SWDefine.CircuitSignal.HIGH if reg_state[i * 2] == 1 else SWDefine.CircuitSignal.LOW
		reg.lastClk = SWDefine.CircuitSignal.NONE if reg_state[i * 2 + 1] < 0 \
				else (SWDefine.CircuitSignal.HIGH if reg_state[i * 2 + 1] == 1 else SWDefine.CircuitSignal.LOW)
		if force or reg.qState != prev_q:
			reg.buildRef.buildStateChanged(reg.qState)

# ========== 回填步骤 3：首轮（读档/重建后）全量刷显示 ==========
# resetBuildState 已把贴图重置成 off，且未变化的 net / 寄存器不进通知集，所以必须整套重刷一次。
# 仍遵守开关：关掉非门刷新（backfill_gate_display=false）时只刷 LED / 寄存器 / 源等三类元件。
func _refreshFirstRoundDisplay(prog: SWGateProgram, skip_led: bool = false) -> void:
	for comp in prog.all_comps:
		if comp == null or comp.isStateful():
			continue
		# GPU LED resolve 已接管灯泡：这里再走一次 reCalSignals 只会写回旧的 CPU 帧槽。
		if skip_led and comp is SWBuildComponentCircuitLed:
			continue
		if not backfill_gate_display and prog.comp_to_slot.has(comp):
			continue   # 组合门：按开关跳过
		comp.reCalSignals()
	# 帧槽收尾：force 分支直接在 _applyBackendResult 返回，收尾必须在这里做。
	_flushFrameStates()
	_frame_flush_active = false
	SWBuildComponentRenderable._activeOwner = null

# ========== 回填步骤 4：灯泡显示（按组判亮灭，组内广播） ==========
# 热点路径优化（64x 存档读档卡顿治理）：
# 1) 用编译期定死的 prog.led_comps 扁平表遍历，不再对 _notify 里每个组件跑 isStateful()
#    虚调用（原实现 61.4k 次/拍 ≈ 3.25ms）；
# 2) 用 evalMark 去重：同一组件本拍只刷一次（原实现按 _notify 集合本就去重；
#    换成扁平表后必须显式判，否则 LED 会被刷两遍）。
# 3) LED 的 reCalSignals 只是「读 input net → buildStateChanged」，这里直接做，
#    省掉组件层的一次方法套壳（原实现 13.8k 次/拍 ≈ 9ms）；
# 4) 按编译期分好的组遍历：同组灯泡的输入集合完全相同、亮灭必然同步，
#    所以每拍只需「一组一次 OR + 一次比帧」，只有亮灭真的翻了的组才回刷组内灯泡。
#    绝大多数拍几乎没有灯泡翻转，这一步把「逐灯泡 O(N)」降为「逐组 O(G)」。
func _refreshLedDisplay(prog: SWGateProgram, force: bool) -> void:
	# 本拍显示刷新去重标记：用独立自增计数器，不复用 comp.evalMark（那是旧组件链的轮次语义，
	# 后端路径不维护它，混用会让去重失效或误判）。
	_display_mark += 1
	if _display_mark >= 0x3FFFFFFF:
		_display_mark = 1
		# 回绕时清空所有组件的标记，避免撞上上一轮的。
		for c in prog.display_comps:
			if c != null:
				c.evalMark = -1
	var mark: int = _display_mark
	var cur_slots: PackedInt32Array = _last_slots
	var led_start := Time.get_ticks_usec()
	var led_refs: Array = prog.led_refresh_comps
	var led_comps: Array = prog.led_comps
	var g_src: PackedInt32Array = prog.led_group_src_flat
	var g_off: PackedInt32Array = prog.led_group_src_offs
	var g_len: PackedInt32Array = prog.led_group_src_lens
	var g_mem: PackedInt32Array = prog.led_group_members
	var g_moff: PackedInt32Array = prog.led_group_mem_offs
	var g_mlen: PackedInt32Array = prog.led_group_mem_lens
	var g_n: int = prog.led_group_src_offs.size()
	# 首轮强制刷（贴图被重建重置）；之后只刷亮灭真的变了的。
	var g_prev: PackedInt32Array = prog.led_group_prev
	if g_prev.size() != g_n:
		g_prev.resize(g_n)
		g_prev.fill(-1)
	for gi in g_n:
		var off: int = g_off[gi]
		var ln: int = g_len[gi]
		var bit := 0
		# 组的输入数 1~4（编译期已去重），直接比较 slot 值（PackedInt32Array 下标访问最快）
		if ln > 0:
			bit = cur_slots[g_src[off]]
			if ln > 1:
				bit = bit | cur_slots[g_src[off + 1]]
				if ln > 2:
					bit = bit | cur_slots[g_src[off + 2]]
					if ln > 3:
						bit = bit | cur_slots[g_src[off + 3]]
		if not force and g_prev[gi] == bit:
			continue
		g_prev[gi] = bit
		var high: bool = bit != 0
		var sig: SWDefine.CircuitSignal = SWDefine.CircuitSignal.LOW
		if high:
			sig = SWDefine.CircuitSignal.HIGH
		var mo: int = g_moff[gi]
		var mh: int = mo + g_mlen[gi]
		for k in range(mo, mh):
			var li: int = g_mem[k]
			var rr = led_refs[li]
			rr.buildRef.buildStateChanged(sig)
			rr.setFrameState(high)
			led_comps[li].evalMark = mark
	dbg_led_usec += Time.get_ticks_usec() - led_start

# ========== 回填步骤 5：组合门（NOT 等）显示刷新 ==========
# 只按「本拍值变了」刷。NOT 的显示刷新（reCalSignals → evaluate → netBit →
# buildRef.buildStateChanged）是 64x 存档最大的单点开销（3.8k 个非门 × 每次 4 层间接调用）。
# 但它的语义只是「把本拍算出来的电平画到贴图上」，而绝大多数非门一拍内电平根本没变。
# 这里用编译期建好的扁平表（输入 slot / 显示取反标记 / 渲染组件）直接：
#   本拍 ≠ 上拍 才动手；动手时也不进组件层，直接写 signal_state + 帧槽。
func _refreshGateDisplay(prog: SWGateProgram, gate_vis: PackedInt32Array,
		cull_gate: bool, force: bool) -> void:
	var time_recal: bool = dbg_time_recal
	var cur_slots0: PackedInt32Array = _last_slots
	var refs_for_dirty: Array = prog.gate_refresh_comps
	var prev_for_dirty: PackedInt32Array = prog.gate_prev_level
	var mark: int = _display_mark
	if not backfill_gate_display:
		# 压测档：不刷非门贴图，只把兜底显示件刷掉，组合门完全跳过
		for comp in prog.fallback_display_comps:
			if comp != null:
				comp.reCalSignals()
	elif not force:
		var out_slots: PackedInt32Array = prog.gate_out_slots
		var prev: PackedInt32Array = prog.gate_prev_level
		var gcount: int = out_slots.size()
		var dirty: PackedInt32Array = prog.dirty_gate_idx
		dirty.clear()
		var gate_start := Time.get_ticks_usec()
		if cull_gate:
			# 视野外的非门：prev 已被置 -1 且不算 dirty，这一拍不写帧槽也不写 signal_state
			for k in gate_vis.size():
				var cgi: int = gate_vis[k]
				var cnv: int = cur_slots0[out_slots[cgi]]
				if cnv == prev[cgi]:
					continue
				prev[cgi] = cnv
				dirty.append(cgi)
		else:
			# 移动中分片：同 _applyNetSignals，本拍只比较一段，几拍内覆盖全表。
			var lo: int = 0
			var hi: int = gcount
			if _slice_now:
				lo = _slice_turn * gcount / MOVING_SLICES
				hi = (_slice_turn + 1) * gcount / MOVING_SLICES
			for gi in range(lo, hi):
				var os: int = out_slots[gi]
				var nv: int = cur_slots0[os]
				if nv == prev[gi]:
					continue
				prev[gi] = nv
				dirty.append(gi)
		dbg_gate_usec += Time.get_ticks_usec() - gate_start
		# 只刷本拍真的变了电平的组合门：绝大多数拍真正变化的是极少数
		# （64x 存档实测每拍 ~500/13824 个非门翻转，刷全量纯属浪费）
		var dirty_refs := Time.get_ticks_usec()
		var invert: PackedByteArray = prog.gate_display_invert
		for gi in prog.dirty_gate_idx:
			var rr2 = refs_for_dirty[gi]
			# 显示值 = 输出位（非门再取反：它按输入电平选帧）
			var hv: bool = (prev_for_dirty[gi] == 1) != (invert[gi] == 1)
			rr2.buildRef.buildStateChanged(
					SWDefine.CircuitSignal.HIGH if hv else SWDefine.CircuitSignal.LOW)
			rr2.setFrameState(hv)
		dbg_gate_usec += Time.get_ticks_usec() - dirty_refs
		# 兜底：既不是 LED、也不是组合门的显示件（通常只有时钟/按钮等源类，数量极少）。
		for comp in prog.fallback_display_comps:
			if comp != null:
				comp.reCalSignals()
	else:
		# 注：当前调用顺序下不可达（force=true 已在 _applyBackendResult 里提前 return）。
		# _refreshFirstRoundDisplay）。保留以配合 dbg_time_recal 的慢组件诊断。
		for comp in prog.display_comps:
			if comp == null or comp.evalMark == mark:
				continue
			comp.evalMark = mark
			if time_recal:
				var _rt0 := Time.get_ticks_usec()
				comp.reCalSignals()
				var _rt1 := Time.get_ticks_usec()
				if _rt1 - _rt0 > 200:
					dbg_slow_recal += 1
					dbg_slow_recal_script = comp.get_script().resource_path.get_file()
			else:
				comp.reCalSignals()

# ========== GPU LED resolve 接入 ==========
# 每条电路在「全局 slot buffer」里分一段固定区间（gpu_slot_base），局部 slot 下标不变。
# LED 表里的 gs = base + local_slot，dispatch 时直接按 gs 取本拍 slot 值。
# 电路销毁不回收基址（与帧槽分配策略一致），泄漏只表现为全局 buffer 缓慢变长。
func _alloc_gpu_slot_base(prog: SWGateProgram) -> void:
	if prog.gpu_slot_base >= 0:
		return
	prog.gpu_slot_base = _led_global_slots
	_led_global_slots += maxi(prog.slot_count, 1)
	_led_table_dirty = true

# 按需重建并上传全局 LED 组表。
# 表布局（stride 8，与 render/sw_signal_led.glsl 逐字对应）：
#   [src_count, gs0..gs3, dst_off, dst_count, 0]
#     src_count  = 本组输入数（0~4）。
#     gs0..gs3   = 输入 slot 的全局下标（未接的位 = -1）。
#     dst_off    = 本组帧槽段在 _led_dst_slots 里的起点
#     dst_count  = 本组帧槽数（= 已烘焙的组内灯泡数；0 = 表尾填位，shader 跳过）。
# 为什么要分组：一组 = 输入集合完全相同的灯泡（通常就是“多个灯泡接同一根 net”）。
# 它们的亮灭必然相同。逐灯泡一条记录会让同一个 OR 被算 N 遍；这里一组算一次，
# shader 直接把结果广播写到 dst_count 个帧槽。
# 触发：帧槽分配（frame_slot_gen 变化）/ 电路增删 / 新 prog 编译。
# 重建要扫全部灯泡（大存档 ~10ms 一次），而烘焙是分批的（视野内区块才烘），所以这里节流：
# 最多 200ms 重建一次，没烘出来的灯泡直接跳过（它本来也没被渲染），下一次 gen 变化再补上。
const LED_TABLE_REBUILD_US := 200000
const LED_TABLE_STRIDE := 8

# 供渲染层每拍（flush 之前）补一次表同步：烘焙是分批的，帧槽随区块加载陆续补进来。
# 不能只依赖「有电路被求值」这个时机（静止画面里可能一条电路都不跑）。
func sync_led_gpu_table() -> void:
	var tex: SWSignalTexture = SWSignalTexture.instance
	if tex != null and tex.has_led_pass():
		_sync_led_gpu_table(tex)

func _sync_led_gpu_table(tex: SWSignalTexture) -> void:
	if tex.frame_slot_gen != _led_table_gen:
		_led_table_gen = tex.frame_slot_gen
		_led_table_dirty = true
	if not _led_table_dirty:
		return
	# 移动中也要重建：灯泡亮灭完全由这张表决定，表里没有的帧槽在 GPU 端就是常暗的
	# （烘焙时写入的 _frameHigh 默认 false）。早前「移动中延后重建」会让新加载区块的灯泡
	# 灭着等停下，等于元件状态被重置，已回退。尖峰交给下面的 200ms 节流摊掉，不靠跳过。
	var now: int = Time.get_ticks_usec()
	if _led_table_us != 0 and now - _led_table_us < LED_TABLE_REBUILD_US:
		return
	_led_table_us = now
	# 帧槽去重：resetFrameSlots（读档）会把帧槽从头再分配，而上一份世界的电路
	# 可能还留在 _compiled_progs 里（clearAllBuilds 不清 circuits），于是同一个帧槽会被
	# 两条记录同时写；compute 并发写同一 texel 是竞态的，所以每个帧槽只能落在一个组里。
	# 遍历方向反过来（新电路在前）+ 「先占先得」：新世界盖掉旧世界（与旧版后写覆盖同语义）。
	var claimed: Dictionary = {}
	var recs := PackedInt32Array()
	var dsts := PackedInt32Array()
	var progs: Array = _compiled_progs.values()
	for pi in range(progs.size() - 1, -1, -1):
		var p := progs[pi] as SWGateProgram
		if p == null or p.led_comps.is_empty():
			continue
		if p.gpu_slot_base < 0:
			_alloc_gpu_slot_base(p)
		var base: int = p.gpu_slot_base
		var g_n: int = p.led_group_src_offs.size()
		var g_src: PackedInt32Array = p.led_group_src_flat
		var g_off: PackedInt32Array = p.led_group_src_offs
		var g_len: PackedInt32Array = p.led_group_src_lens
		var g_mem: PackedInt32Array = p.led_group_members
		var g_moff: PackedInt32Array = p.led_group_mem_offs
		var g_mlen: PackedInt32Array = p.led_group_mem_lens
		for gi in g_n:
			var dst_off: int = dsts.size()
			var mo: int = g_moff[gi]
			var mh: int = mo + g_mlen[gi]
			for k in range(mo, mh):
				var rc_obj = p.led_refresh_comps[g_mem[k]]
				# 旧世界的渲染组件可能已随建筑释放：is_instance_valid 才是唯一可靠的判据。
				if not is_instance_valid(rc_obj):
					continue
				var fs: int = (rc_obj as SWBuildComponentRenderable)._frameSlot
				# 未烘焙（fs<0）先跳过，下一次 gen 变化补进来；已被别的组占住则丢弃
				if fs < 0 or claimed.has(fs):
					continue
				claimed[fs] = true
				dsts.append(fs)
			var dc: int = dsts.size() - dst_off
			if dc <= 0:
				continue   # 整组都没烘出来：不占一条记录（表尾填位就是 dst_count = 0）
			var src_n: int = mini(g_len[gi], 4)
			var w: int = recs.size()
			recs.resize(w + LED_TABLE_STRIDE)
			recs[w] = src_n
			for k in 4:
				recs[w + 1 + k] = base + g_src[g_off[gi] + k] if k < src_n else -1
			recs[w + 5] = dst_off
			recs[w + 6] = dc
	_led_table = recs
	_led_dst_slots = dsts
	tex.led_set_table(recs, dsts)
	_led_table_dirty = false

# 某条电路当前的寄存器 Q 摘要（分屏接管模式下时序图 footer 用）。
# 格式与 SWCircuitBundle.reg_q_text() 一致：从最后一个寄存器往前拼，没寄存器返回 "-"。
# 只读，不动后端状态：expr 路径直接读 lock_state，其它路径走 read_reg_state()
func reg_q_text_of(circuit) -> String:
	var st := PackedInt32Array()
	var gb: Dictionary = _gpu_backends.get(circuit, {})
	if not gb.is_empty():
		var ge = gb.get("engine", null)
		if ge != null and ge.has_method("read_reg_state"):
			st = ge.read_reg_state()
	var cb: Dictionary = _cpu_backends.get(circuit, {})
	if not cb.is_empty():
		var expr: SWExprProgram = cb.get("expr", null)
		if expr != null:
			st = expr.lock_state
		else:
			var engine: SWSignalEvalCPU = cb.get("engine", null)
			if engine != null:
				st = engine.read_reg_state()
	if st.is_empty():
		return "-"
	var parts := PackedStringArray()
	var i: int = st.size() / 2 - 1
	while i >= 0:
		parts.append(str(st[i * 2]))
		i -= 1
	return "".join(parts)

# ========== 子线程 JIT 运行器 ==========
# 接线点：_eval_backends 的 CPU 分支。运行器活着 → 不再调 expr.tick，
# 而是 poll 一份快照回填（slot 电平 + 寄存器 (q, lc)）。
# 为什么不在 _ensure_cpu_backend 里建：那里会被主线程路径频繁调用（切档/化简开关），
# 建 JIT 要编译机器码（大电路几十毫秒），必须懒建且失败结论缓存。

func has_jit_runners() -> bool:
	return not _jit_runners.is_empty()

func is_jit_driven(circuit) -> bool:
	return circuit != null and _jit_runners.has(circuit)

# tick 每帧调用：把面板设定值同步到子线程节拍（只在值变了才写原子量）。
func set_jit_rate(hz: float) -> void:
	for c in _jit_runners:
		var jr = _jit_runners[c]
		if jr != null:
			jr.set_rate(hz)

# 取得（必要时创建）某电路的子线程运行器。返回 null = 该电路走主线程路径。
func _jit_runner_for(circuit, cb: Dictionary):
	if jit_suspended:
		if not _jit_runners.is_empty():
			_drop_all_jit_runners()
		return null
	if not jit_runner_enabled:
		if not _jit_runners.is_empty():
			_drop_all_jit_runners()
		return null
	if not enable_expr_dag:
		# 表达式 DAG 关掉 = 主线程要自己求值；运行器留着会两条状态分叉（且占着旧 prog）
		if not _jit_runners.is_empty():
			_drop_all_jit_runners()
		return null
	var live = _jit_runners.get(circuit)
	if live != null:
		if live.is_alive():
			return live
		# 子线程自己退了（JIT 失效/异常）：不重试，退回主线程路径
		_jit_runners.erase(circuit)
		dbg_jit_runners = _jit_runners.size()
		_jit_denied[circuit] = true
		return null
	if _jit_denied.has(circuit):
		return null
	var prog: SWGateProgram = cb.get("prog")
	var clk_slot: int = int(cb.get("clk_slot", -1))
	if prog == null or cb.get("expr") == null:
		_jit_denied[circuit] = true
		return null
	# 时钟源两种，相位都由 submit 的双份输入表达（lo/hi 两份只有 clk 位不同）：
	#   1) 内置时钟元件：_resolve_clk_slot 解析出 clk_slot，输入槽里找它；
	#   2) 外部 clk 输入口：寄存器由内部逻辑打拍（ripple/状态机），clk_slot 为 -1，
	#      mcu1124 就是这种 —— 靠 io_name=="clk" 的输入口找下标。
	# 前者也可能直接指向外部口（_resolve_clk_slot 两种都认），所以两种类型都收。
	var clk_idx: int = -1
	if clk_slot >= 0:
		for i in prog.input_comps.size():
			if int(prog.input_slots[i]) == clk_slot:
				clk_idx = i
				if not (prog.input_comps[i] is SWBuildComponentCircuitClockSiggen) \
						and not (prog.input_comps[i] is SWBuildComponentCircuitExtInput):
					_jit_denied[circuit] = true
					return null
				break
	else:
		clk_idx = _find_ext_clk_input(prog)
	if clk_idx < 0:
		_jit_denied[circuit] = true
		return null
	var jr = JIT_RUNNER.new()
	# 接管那一刻从主线程当前状态接着跑：不灌的话 jit.reset_state() 会把寄存器清零，
	# 玩家会看到灯全灭、计数器从头开始（mcu1124 这类状态机电路尤其明显）。
	var seed := {"slots": cb.get("expr_vals", PackedInt32Array()),
			"q": _reg_q_vals(prog), "lc": _reg_clk_vals(prog)}
	if not jr.setup(circuit, prog, clk_idx, seed):
		_jit_denied[circuit] = true
		return null
	_jit_runners[circuit] = jr
	dbg_jit_runners = _jit_runners.size()
	return jr

# 寄存器当前 Q（按 prog.reg_slots 序）：主线程 expr 与 JIT 运行器的共同起点。
func _reg_q_vals(prog: SWGateProgram) -> PackedInt32Array:
	var q := PackedInt32Array()
	for i in prog.reg_slots.size():
		var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		q.append(1 if reg != null and reg.qState == SWDefine.CircuitSignal.HIGH else 0)
	return q

# 寄存器 last_clk（-1 = 还没采过沿）：JIT 的 lclk 区与 expr 的 lock state 同口径。
func _reg_clk_vals(prog: SWGateProgram) -> PackedInt32Array:
	var lc := PackedInt32Array()
	for i in prog.reg_slots.size():
		var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		lc.append(-1 if reg == null or reg.lastClk == SWDefine.CircuitSignal.NONE \
				else (1 if reg.lastClk == SWDefine.CircuitSignal.HIGH else 0))
	return lc

# 外部 clk 输入口在 prog.input_slots 里的下标（-1 = 没有）。
# 只认 io_name=="clk"：detect_res_* 等数据位不是节拍，拿它们时任一时钟会跑飞。
func _find_ext_clk_input(prog: SWGateProgram) -> int:
	for i in prog.input_comps.size():
		var comp = prog.input_comps[i]
		if not (comp is SWBuildComponentCircuitExtInput):
			continue
		var ref = comp.buildRef
		if ref != null and str(ref.get("io_name")) == "clk":
			return i
	return -1

func _drop_jit_runner(circuit) -> void:
	var jr = _jit_runners.get(circuit)
	if jr != null:
		jr.stop()
		_jit_runners.erase(circuit)
		dbg_jit_runners = _jit_runners.size()

# 场景销毁/切场景：子线程必须先 join。C++ 侧析构也有兜底，但那时是 GC 时机、
# 不可控；这里不等回填（下游 net/显示要跟着场景一起丢了）。
func _exit_tree() -> void:
	for c in _jit_runners:
		var jr = _jit_runners[c]
		if jr != null:
			jr.stop()
	_jit_runners.clear()
	_jit_denied.clear()
	dbg_jit_runners = 0

# 外部（分屏手动步进 / 退出调试）要求停下全部子线程并让状态对齐：
# 与 _drop_all_jit_runners 同一套动作，只是把名字给调用方用。
func stop_jit_runners() -> void:
	if _jit_runners.is_empty():
		return
	_drop_all_jit_runners()

func _drop_all_jit_runners() -> void:
	# 先把每条运行器的快照状态搬回 expr 再停：主线程若从「接管前」的旧状态继续，
	# 寄存器和灯会跳回去（看起来像倒退）。
	for c in _jit_runners.keys():
		_rebase_runner_state(c, _cpu_backends.get(c, {}))
	_jit_runners.clear()
	_jit_denied.clear()
	dbg_jit_runners = 0

# 取运行器最近一次快照 → 写回主线程表达式后端（slot 值 + 寄存器 Q/last_clk），然后停线程。
# 槽位空间两边一致（同一份 SWGateProgram），所以可以把 snap.slots 直接当 expr 的值数组用。
# 输入槽下一拍会被 _buildInputVals 重新覆盖，这里照抄无妨。
func _rebase_runner_state(circuit, cb: Dictionary) -> void:
	var jr = _jit_runners.get(circuit)
	if jr == null:
		return
	var snap: Dictionary = jr.poll()
	jr.stop()
	if snap.is_empty() or cb.is_empty():
		return
	var expr: SWExprProgram = cb.get("expr")
	if expr == null:
		return
	var slots: PackedInt32Array = snap.get("slots", PackedInt32Array())
	var ev: PackedInt32Array = cb.get("expr_vals", PackedInt32Array())
	if ev.size() == slots.size():
		for i in slots.size():
			ev[i] = slots[i]
		cb["expr_vals"] = ev
	var rs: PackedInt32Array = snap.get("reg_state", PackedInt32Array())
	var n: int = rs.size() / 2
	if n > 0:
		var q := PackedInt32Array()
		q.resize(n)
		var lc := PackedInt32Array()
		lc.resize(n)
		for i in n:
			q[i] = rs[i * 2]
			lc[i] = rs[i * 2 + 1]
		expr.set_lock_state(q, lc)

# 懒构建：电路 → SWGateProgram + CPU 数据驱动引擎（缓存；结构变化时 clear_gpu_backend 已一并清掉）
func _ensure_cpu_backend(circuit) -> Dictionary:
	if _cpu_backends.has(circuit):
		var cached: Dictionary = _cpu_backends[circuit]
		# 简化开关变了：gates 不同，求值程序必须重建（slot 空间没变，回填不受影响）
		if bool(cached.get("simple", false)) == use_simplified_eval:
			return cached
		_cpu_backends.erase(circuit)
		# 表达式程序要重建：子线程跑的是旧 prog 的机器码，必须停掉重来
		_drop_jit_runner(circuit)
		_jit_denied.erase(circuit)
	var prog := _eval_prog(circuit)
	var engine := SWSignalEvalCPU.new()
	engine.setup(prog)
	# SPEC-05：唯一表达式 DAG（用户方案）。表达式去重后每拍只算唯一表达式，
	# 不再对 gate 重复计算。enable_expr_dag=false 时退回原 gate 表逐层求值。
	var expr: SWExprProgram = null
	var expr_vals := PackedInt32Array()
	if enable_expr_dag:
		expr = SWExprBuilder.new().build(prog, [])
		expr_vals.resize(expr.value_space())
		expr_vals.fill(0)
	# 灌入寄存器当前状态 + 拍前基线（与 GPU ensure 一致，与 JIT 接管的 seed 同源）
	var q := _reg_q_vals(prog)
	var lc := _reg_clk_vals(prog)
	engine.init_reg_state(q, lc)
	var prev_slots := PackedInt32Array()
	prev_slots.resize(prog.slot_count)
	prev_slots.fill(0)
	for net in prog.net_to_slot:
		prev_slots[prog.net_to_slot[net]] = 1 if (net as SWNet).curSignal == SWDefine.CircuitSignal.HIGH else 0
	for i in prog.reg_slots.size():
		var reg := prog.reg_comps[i] as SWBuildComponentCircuitRegister
		prev_slots[prog.reg_slots[i]] = 1 if reg != null and reg.qState == SWDefine.CircuitSignal.HIGH else 0
	engine.init_prev(prev_slots)
	if expr != null:
		expr.set_lock_state(q, lc)
		# 首拍基线与旧引擎对齐：当前 net 电平写进 vals
		for net in prog.net_to_slot:
			expr_vals[prog.net_to_slot[net]] = prev_slots[prog.net_to_slot[net]]
	#「跟随电平」关掉的启动路径：直接把当前 net 电平写成「本轮已解析」。
	# 否则 backfill 关着时 _applyNetSignals 被跳过、sigEpoch 从不更新，
	# netBit/signalNow 的冻结早退会让组件读到 sigEpoch 落后的 curSignal——
	# 开机第一拍就有 net 已翻转（时钟相位推进过），显示会停在错误值上再也补不回来。
	_pinNetsSynced(prog)
	var backend := {"prog": prog, "engine": engine, "expr": expr, "expr_vals": expr_vals,
			"clk_slot": _resolve_clk_slot(prog), "simple": use_simplified_eval}
	_cpu_backends[circuit] = backend
	return backend

# 把当前 net 电平标成「本轮已解析」（不改电平、不标脏、不排负载）。
# 只在「该回填却不回填」的档位（backfill_net_signal=false）的启动路径调用：
# 让冻结早退读到的是正确值而不是 sigEpoch 落后的陈旧值。
func _pinNetsSynced(prog: SWGateProgram) -> void:
	if backfill_net_signal:
		return
	var n_list: Array = prog.net_list
	for i in n_list.size():
		var net: SWNet = n_list[i]
		if net == null:
			continue
		net.sigEpoch = _curEpoch
		# 基线也一起对齐：重新打开跟随时 n_prev 的增量比较才不会把「本来就在这个值」当成没变
		prog.net_prev_bit[i] = 1 if net.curSignal == SWDefine.CircuitSignal.HIGH else 0

# 推进 cycles 个完整 clk 周期，返回新的值数组。
#
# clk_slot >= 0 时由本函数自己驱动时钟。相位与逐拍路径一致：第一次 tick 用 ev 里当前
# 的时钟电平（sys.tick 已把时钟元件翻过一次，_buildInputVals 写进 ev），之后 0/1 交替。
# 原生表达式路径把整段循环留在 C++ 内部（SWExprEval.run_ticks），3000 拍只有 1 次跨语言调用；
# 原生不可用时在这里逐拍循环，语义与 C++ 逐位一致。
func _expr_advance(expr: SWExprProgram, ev: PackedInt32Array, cycles: int,
		clk_slot: int, count_phases: bool = true) -> PackedInt32Array:
	if cycles <= 1 or clk_slot < 0:
		# 没有可驱动的时钟（这条电路有多个时钟元件，或有寄存器由别的口打拍）：
		# 只推进一次。宁可慢，也不要把另一个时钟的寄存器算停在半路。
		dbg_advance_cycles += 1
		dbg_batch_applied = false
		if count_phases and clk_slot >= 0:
			dbg_clk_phases += 1   # 单相位 = 半个 clk 周期
		return expr.tick(ev)
	if expr.using_native:
		var out := expr.run_ticks(ev, cycles, clk_slot)
		if out.size() > 0:
			dbg_advance_cycles += cycles
			dbg_batch_applied = true
			if count_phases:
				dbg_clk_phases += cycles * 2   # cycles 个完整周期（两相位/周期）
			return out
	var v0: int = 1 if ev[clk_slot] != 0 else 0
	for _k in cycles:
		ev[clk_slot] = v0
		ev = expr.tick(ev)
		ev[clk_slot] = 1 - v0
		ev = expr.tick(ev)
	dbg_advance_cycles += cycles
	dbg_batch_applied = true
	if count_phases:
		dbg_clk_phases += cycles * 2
	return ev


# 本电路里「由时钟元件驱动、批量推进时可以自己翻」的那个 slot（-1 = 不能批量推进）。
#
# 只认唯一一个时钟元件：多个时钟的电路，一次 dispatch 只翻一次别的时钟，批量推进会把
# 它们的寄存器拖慢 n 倍——宁可慢也不能把另一个时钟的节拍算错。
#
# 时钟的输出槽是「组件槽」，寄存器读的是 clk 那根 net 的「net 槽」，两者必然不同，
# 不能拿来直接相等比较；真正要看的是那根 net 的写 gate 是不是「单源 AND / ALIAS」
# （= 这根线只有时钟一个驱动者，直接覆写时钟槽与写线等价）。
# 要求「至少有一个寄存器由本时钟直驱」：其它寄存器由电路自己的组合逻辑打拍
# （ripple 进位、串非门等），批量推进时它们跟着完整求值，节拍与逐拍一致，
# 不该也不需替它们翻电平；一次都没直驱任何寄存器时（时钟只接灯泡）批量是纯白跑。
func _resolve_clk_slot(prog: SWGateProgram) -> int:
	var slot: int = -1
	for i in prog.input_comps.size():
		#外部输入接口（io_name=="clk"）与内置时钟元件同属「建筑层每拍翻电平」的方波源：
		#_drive_io_inputs 按 clk_gap_usec 翻 level，批量推进时同样要替它交替写槽，
		#否则 cycles>1 只 tick 一次，输入口供 clk 的电路调高频率无效（定死在闸门频率）。
		var comp = prog.input_comps[i]
		if comp is SWBuildComponentCircuitClockSiggen or comp is SWBuildComponentCircuitExtInput:
			if slot >= 0:
				return -1
			slot = prog.input_slots[i]
	if slot < 0:
		return -1
	# net slot → 写它的 gate 下标（一个 net 只有一条 gate）
	var gate_of: Dictionary = {}
	for gi in prog.gate_count:
		gate_of[prog.gates[gi * SWGateProgram.STRIDE + 1]] = gi
	for ns in prog.reg_clk_slots:
		var gi: int = int(gate_of.get(ns, -1))
		if gi < 0:
			continue
		var b: int = gi * SWGateProgram.STRIDE
		if prog.gates[b + 3] != 1 or prog.gates[b + 4] != slot:
			continue
		var op: int = prog.gates[b]
		if op == SWGateProgram.OP_AND or op == SWGateProgram.OP_ALIAS:
			return slot
	return -1

# 源值：按 input_comps 序读组件当前状态（时钟 curSig / 按钮 pressed）。
# 复用成员数组：以前每拍每电路新建一个 PackedInt32Array，纯分配。
# 安全性：所有调用点都在本拍内立即消费（write_sources_batch 立刻拷进自己的 byte 缓冲；
# expr 路径只读，engine.write_sources 也是拷贝），不存在跨拍持有。
var _input_vals: PackedInt32Array = PackedInt32Array()

func _buildInputVals(prog: SWGateProgram) -> PackedInt32Array:
	var n: int = prog.input_comps.size()
	var vals: PackedInt32Array = _input_vals
	vals.resize(n)
	for i in n:
		var comp = prog.input_comps[i]
		var ref = comp.buildRef
		if comp is SWBuildComponentCircuitClockSiggen:
			var clk := ref as SWBuildClockSiggen
			vals[i] = 1 if clk != null and clk.curSig == SWDefine.CircuitSignal.HIGH else 0
		elif comp is SWBuildComponentCircuitSource:
			# 外部输入接口与按钮同属信号源，但电平来自建筑实例字段（levelOf 自报）
			if comp.has_method("levelOf"):
				vals[i] = int(comp.levelOf())
			else:
				var btn := ref as SWBuildButton
				vals[i] = 1 if btn != null and btn.pressed else 0
		else:
			vals[i] = 0
	return vals

# GPU 回填用标脏：与 _publishNetSignal 的副作用一致，但不把负载排进 CPU 求值队列（GPU 已全量算完）
func _publishGpuNetSignal(net:SWNet, sig:SWDefine.CircuitSignal) -> void:
	if net.curSignal == sig:
		return
	if net.preEpoch != _curEpoch:
		net.preEpoch = _curEpoch
		net.preSignal = net.curSignal
	net.curSignal = sig
	net.changedEpoch = _curEpoch
	# 标记本轮已解析：netBit() 靠 sigEpoch != _curEpoch 判断「本轮未解析」，
	# 漏设会让每次 net 读取触发 resolveNetSignal（旧增量全量重求值），GPU/CPU 数据驱动白算
	net.sigEpoch = _curEpoch
	net.sigVersion += 1
	SWCommon.netPatchStamp += 1
	net.patchStamp = SWCommon.netPatchStamp
	_dirtyNets[net] = true
	for cp:Vector2i in net.chunkPosArr:
		_dirtyChunks[cp] = true
	for load in net._loadComps:
		if load != null:
			_notify[load] = true

#把刚求出的输出电平写回该元件驱动的 net；电平真的变了才标脏连线并展开下游
func _publishComp(comp:SWBuildComponentCircuit) -> void:
	if not comp._dirMaskValid:
		comp.refreshDirMasks()
	var mask:int = comp.outDirMask
	if mask == 0:
		return
	var nets:Array = comp.outNets
	if (mask & 1) != 0:
		_publishOutNet(nets[0], comp)
	if (mask & 2) != 0:
		_publishOutNet(nets[1], comp)
	if (mask & 4) != 0:
		_publishOutNet(nets[2], comp)
	if (mask & 8) != 0:
		_publishOutNet(nets[3], comp)

func _publishOutNet(net:SWNet, comp:SWBuildComponentCircuit) -> void:
	if net == null:
		return
	#单驱动 net 直接用刚算出的电平（0/1）；多驱动 net 才需要重新做线与
	#注意 evalOut 是 0/1，net.curSignal 是 CircuitSignal（LOW=1/HIGH=2），不能混用
	var sig:SWDefine.CircuitSignal
	var drivers:Array = net._driverComps
	if drivers.size() == 1 and drivers[0] == comp:
		sig = SWDefine.CircuitSignal.HIGH if comp.evalOut == 1 else SWDefine.CircuitSignal.LOW
	else:
		sig = SWDefine.CircuitSignal.HIGH if _netSignal(net) == 1 else SWDefine.CircuitSignal.LOW
	net.sigEpoch = _curEpoch
	_publishNetSignal(net, sig)

func _publishNetSignal(net:SWNet, sig:SWDefine.CircuitSignal) -> void:
	if net.curSignal == sig:
		return
	#第一次翻转时记下本拍开始前的电平（时序元件的数据输入取它）
	if net.preEpoch != _curEpoch:
		net.preEpoch = _curEpoch
		net.preSignal = net.curSignal
	net.curSignal = sig
	net.changedEpoch = _curEpoch
	net.sigVersion += 1
	#翻转戳：区块补丁按它判断本区块有哪些连线需要重染（不用逐帧累积 net 集合）
	SWCommon.netPatchStamp += 1
	net.patchStamp = SWCommon.netPatchStamp
	#连线颜色由 net 电平决定：把翻转的 net 交给渲染端批量换色
	#（门/灯/寄存器在上游求值里已进过 notify 列表，无需在这里逐根展开连线）
	_dirtyNets[net] = true
	#按覆盖区块标脏：真正需要重绘的区块：
	for cp:Vector2i in net.chunkPosArr:
		_dirtyChunks[cp] = true
	_queue.append_array(net._loadComps)

#取走本轮被翻转的 net 标脏的区块（调用方负责合并去重）
func takeDirtyChunks() -> Array[Vector2i]:
	var arr:Array[Vector2i] = _dirtyChunks.keys()
	_dirtyChunks.clear()
	return arr

#取走本轮翻转的 net 集合（net -> true；连线换色的批量索引键）
func takeDirtyNets() -> Dictionary:
	var nets:Dictionary = _dirtyNets
	_dirtyNets = {}
	return nets

#net 电平 = 所有驱动门输出的线与（无驱动视为低），返回 0/1 电平。
#驱动门按源输入现算：时序元件只回读已锁存电平，组合元件按需递归解析
func _netSignal(net:SWNet) -> int:
	var comps:Array = net._driverComps
	if comps.is_empty():
		return 0
	for comp:SWBuildComponentCircuit in comps:
		if _driverOut(comp) == 0:
			return 0
	return 1

#把电路控制挂到本轮所有 net 上：元件求值时通过 net.signalNow() 拉取源输入
func bindNetOwner(builds:Array[SWBuildItemDefine], from:int = 0, to:int = -1) -> void:
	if to < 0 or to > builds.size():
		to = builds.size()
	for i in range(from, to):
		var build:SWBuildItemDefine = builds[i]
		var comp:SWBuildComponentCircuit = build.getCircuitCompoent()
		if comp == null:
			continue
		for net in comp.pinNetMap.values():
			if net != null:
				net.circuit = self
