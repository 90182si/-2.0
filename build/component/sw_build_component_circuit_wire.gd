class_name SWBuildComponentCircuitWire extends SWBuildComponentCircuit

var net:SWNet = null

func setPortFlag(_buildDef:SWBuildDefine) -> void:
	setPinDefine(SWDefine.SW_Dir.UP,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.RIGHT,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.DOWN,SWDefine.CircuitPinType.WIRE)
	setPinDefine(SWDefine.SW_Dir.LEFT,SWDefine.CircuitPinType.WIRE)

func setDriverOrLoader(drivers:Array,loaders:Array) -> void:
	loaders = []
	net.setNet(drivers,loaders)
		
#func getDirBuild(swBuildManager:SWBuildManager,rot:SWDefine.SW_Dir) -> SWBuildItemDefine:
	#var nextBuild:SWBuildItemDefine = buildRef.getDirBuild(swBuildManager,rot)
	#if not nextBuild:
		#return null
	#var nextCircuitCom = nextBuild.getCircuitCompoent()
	#if not nextCircuitCom:
		#return null
	#var antiDir:SWDefine.SW_Dir = SWDefine.getAntiDir(rot)
	#if not nextCircuitCom.isPort(antiDir):
		#return null
	#if SWCommon.IsWireBuild(buildRef) or SWCommon.IsWireBuild(nextBuild):
		#return nextBuild
	#if portIsOutput(rot) and nextCircuitCom.portIsInput(antiDir):
		#return nextBuild
	#if portIsInput(rot) and nextCircuitCom.portIsOutput(antiDir):
		#return nextBuild
	#return null

func getNet(swBuildManager:SWBuildManager) -> Array:
	if buildRef.bIsToBeRemoved():
		return []
	for pinIndex:int in range(3,-1,-1):
		#如果这个方向的端口不可用 或者 是这个建筑物即将被删除 或者 这个端口是输入口
		if isLinkedPort(pinIndex):
			continue
		#获取开关\按钮方向的建筑物
		var nextBuild:SWBuildItemDefine = getDirBuild(swBuildManager,pinIndex)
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
			net.addLoader({"build":nextBuild,"pinDir":antiDir})
	return []

func connectWireGroup(swBuildManager:SWBuildManager) -> void:
	if net == null:
		var wireGroupBuilds = getWireGroupBuilds(swBuildManager,buildRef,0)
		var wireNet:SWNet = SWNet.new()
		for wBuildItem:Dictionary in wireGroupBuilds:
			var wBuild = wBuildItem["build"]
			var dir = wBuildItem["dir"]
			wBuild.getCircuitCompoent().setNet(wireNet,dir)
			wireNet.wireGroup.addWireBuild(wBuild)
		wireNet.buildChunkIndex()

func getValue(_dir:SWDefine.SW_Dir) -> SWDefine.CircuitSignal:
	return SWDefine.CircuitSignal.NONE

func setNet(srcNet:SWNet,dir:SWDefine.SW_Dir) -> void:
	net = srcNet
	if srcNet:
		net.wireGroup.wireName = buildRef.buildDefine.buildName
	for pinIndex in range(3,-1,-1):
		pinNetMap[pinIndex] = srcNet
	invalidateDirMasks()
	
func setValue(dir:SWDefine.SW_Dir,value:SWDefine.CircuitSignal) -> void:
	buildRef.buildStateChanged(value)
	pass

func initPortState(swBuildManager:SWBuildManager) -> void:
	connectWireGroup(swBuildManager)

func resetPortState() -> void:
	super.resetPortState()
	setNet(null,0)
