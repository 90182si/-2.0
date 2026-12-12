class_name SWBuildComponentCircuitWireCross extends SWBuildComponentCircuit

var v_net:SWNet = null
var h_net:SWNet = null

func setPortFlag(_buildDef:SWBuildDefine) -> void:
	setPinDefine(SWDefine.SW_Dir.UP,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.RIGHT,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.DOWN,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.LEFT,SWDefine.CircuitPinType.WIRE)

func setDriverOrLoader(drivers:Array,loaders:Array) -> void:
	loaders = []
	for driver:Dictionary in drivers:
		var dir = driver["pinDir"]
		if dir == 0 or dir == 2:
			v_net.setNet(drivers,loaders)
		if dir == 1 or dir == 3:
			h_net.setNet(drivers,loaders)
	
func getNet(swBuildManager:SWBuildManager) -> Array:
	if buildRef.bIsToBeRemoved():
		return []
	for pinIndex:int in range(3,-1,-1):
		#如果这个方向的端口不可用 或者 是这个建筑物即将被删除 或者 这个端口是输入口
		if isLinkedPort(pinIndex):
			continue
		#获取开关\按钮方向的建筑物
		var nextBuild:SWBuildItemDefine = buildRef.getDirBuild(swBuildManager,pinIndex)
		if nextBuild == null:
			continue
		var nextBuildCircuitCom:SWBuildComponentCircuit = nextBuild.getCircuitCompoent()
		if nextBuildCircuitCom == null:
			continue
		var antiDir:SWDefine.SW_Dir = SWDefine.getAntiDir(pinIndex)
		#标记两个建筑物相应端口占用
		if SWCommon.IsWireBuild(nextBuild):
			continue
		if nextBuildCircuitCom.portIsInput(antiDir):
			setLinkedPort(pinIndex)
			nextBuildCircuitCom.setLinkedPort(antiDir)
			if pinIndex == 0 or pinIndex == 2:
				v_net.addLoader({"build":nextBuild,"pinDir":antiDir})
			if pinIndex == 1 or pinIndex == 3:
				h_net.addLoader({"build":nextBuild,"pinDir":antiDir})
	return []

func connectWireGroup(swBuildManager:SWBuildManager) -> void:
	var wireBuildwire = buildRef as SWBuildWireCross
	if v_net == null:
		var group_v: Array = getWireGroupBuilds(swBuildManager, buildRef, 0)
		_assign_group(group_v, _pick_net(group_v, h_net))
	if h_net == null:
		var group_h: Array = getWireGroupBuilds(swBuildManager, buildRef, 1)
		_assign_group(group_h, _pick_net(group_h, v_net))

#给一条轴上的线组选 net。正常情况（十字不相交）两轴各建一个；但如果同一条线绕过了桥
#又从另一轴接回桥（等于把桥短接），就必须沿用另一轴已有的 net ——
#否则第二次分配会把这批电线从第一次归好的 net 上「偷」走一半，桥两侧各自求值：
#一侧有驱动、另一侧悬空，玩家看到的就是「电线明明连着，灯泡却不亮」
#
#判据只看成员**当前实际**归属的 net（pinNetMap），不能看 wireGroup.wireBuilds：
#后者从不移除旧成员，拿它判交集会在多条桥相邻时误并两条本来独立的线
func _pick_net(group:Array, other_net:SWNet) -> SWNet:
	if other_net == null:
		return SWNet.new()
	for item:Dictionary in group:
		var b:SWBuildItemDefine = item["build"]
		if b == buildRef:
			continue
		var comp:SWBuildComponentCircuit = b.getCircuitCompoent()
		if comp == null:
			continue
		var backDir:SWDefine.SW_Dir = SWDefine.getAntiDir(item["dir"])
		if comp.pinNetMap.get(backDir, null) == other_net:
			return other_net
	return SWNet.new()

func _assign_group(group:Array, wireNet:SWNet) -> void:
	for wBuildItem:Dictionary in group:
		var wBuild:SWBuildItemDefine = wBuildItem["build"]
		var dir:SWDefine.SW_Dir = wBuildItem["dir"]
		wBuild.getCircuitCompoent().setNet(wireNet,dir)
		wireNet.wireGroup.addWireBuild(wBuild)
	wireNet.buildChunkIndex()

func getValue(_dir:SWDefine.SW_Dir) -> SWDefine.CircuitSignal:
	return SWDefine.CircuitSignal.NONE

func setNet(srcNet:SWNet,dir:SWDefine.SW_Dir) -> void:
	if dir == 0 or dir == 2:
		v_net = srcNet
		pinNetMap[0] = v_net
		pinNetMap[2] = v_net
	elif dir == 1 or dir == 3:
		h_net = srcNet
		pinNetMap[1] = h_net
		pinNetMap[3] = h_net
	invalidateDirMasks()

func setValue(dir:SWDefine.SW_Dir,value:SWDefine.CircuitSignal) -> void:
	buildRef.buildStateChanged(value)
	pass

func initPortState(swBuildManager:SWBuildManager) -> void:
	connectWireGroup(swBuildManager)

func resetPortState() -> void:
	super.resetPortState()
	v_net = null
	h_net = null
