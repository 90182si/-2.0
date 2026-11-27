class_name SWBuildComponentCircuitNot extends SWBuildComponentCircuit

# 非门组件
# 用 NotAndValues 组合输入表达式，求值后取反传播；reCalSignals 会级联下游电线。

func setPortFlag(_buildDef:SWBuildDefine) -> void:
	setPinDefine(SWDefine.SW_Dir.UP,SWDefine.CircuitPinType.OUTPUT)
	setPinDefine(SWDefine.SW_Dir.DOWN,SWDefine.CircuitPinType.INPUT)

func getBuildExpr() -> void:
	#if _buildingExpr:
		#return
	#_buildingExpr = true
	var dir = SWDefine.getAntiDir(buildRef.rotation)
	var net:SWNet = pinNetMap.get(dir,null)
	if not net:
		#_buildingExpr = false
		return
	#该部件的函数是需要线与and
	if not pinExprMap.has(dir):
		pinExprMap[dir] = SWDefine.SWCircuitStruct.new()
		pinExprMap[dir].optFunc = SWCommon.NotAndValues
		pinExprMap[dir].optFuncName = "SWCommon.NotAndValues"
		#把每个条件加到args里面（穿越寄存器的反馈不判环）
		#appendDriverExprs(pinExprMap[dir], net)
		#把每个条件加到args里面
		var drivers = net.getDrivers()
		for driver:Dictionary in drivers:
			var build = driver["build"]
			var pDir = driver["pinDir"]
			build.getCircuitCompoent().getBuildExpr()
			if build.getCircuitCompoent()._buildingExpr:
				build.in_loop = true
				buildRef.in_loop = true
				continue
			var expr = build.getCircuitCompoent().getExpr(pDir)
			if expr != null:
				pinExprMap[dir].args.append(expr)
		_buildingExpr = false

func getExpr(pinDir:SWDefine.SW_Dir) -> SWDefine.SWCircuitStruct:
	#如果这个端口是输出口，返回antiDir方向的表达式
	var antiDir = SWDefine.getAntiDir(pinDir)
	if portIsOutput(pinDir):
		return pinExprMap.get(antiDir,null)
	return null

func getValue(dir:SWDefine.SW_Dir) -> SWDefine.CircuitSignal:
	var value = super.getValue(dir)
	if value == SWDefine.CircuitSignal.HIGH:
		return SWDefine.CircuitSignal.LOW
	elif value == SWDefine.CircuitSignal.LOW:
		return SWDefine.CircuitSignal.HIGH
	return SWDefine.CircuitSignal.NONE

#非门只有一个输入口（参考坐标 DOWN，世界方向随旋转），输出取反
#求值与显示只读一次输入 net：输入电平就是贴图色，输出电平是它取反
func evaluate() -> int:
	var bit:int = netBit(SWDefine.getAntiDir(buildRef.rotation))
	buildRef.buildStateChanged(SWDefine.CircuitSignal.HIGH if bit == 1 else SWDefine.CircuitSignal.LOW)
	return 1 - bit

func evalOutput() -> int:
	return 1 - netBit(SWDefine.getAntiDir(buildRef.rotation))

func reCalSignals() -> void:
	evaluate()
