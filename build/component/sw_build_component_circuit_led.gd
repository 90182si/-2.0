class_name SWBuildComponentCircuitLed extends SWBuildComponentCircuit

# 灯泡（汇聚型输入）组件
# 把所有输入方向 net 上的驱动表达式用 AndValues 组合，求值后传播给电线，
# 只要任一方向为 HIGH 即点亮。

func setPortFlag(_buildDef:SWBuildDefine) -> void:
	setPinDefine(SWDefine.SW_Dir.UP,SWDefine.CircuitPinType.INPUT)
	setPinDefine(SWDefine.SW_Dir.RIGHT,SWDefine.CircuitPinType.INPUT)
	setPinDefine(SWDefine.SW_Dir.DOWN,SWDefine.CircuitPinType.INPUT)
	setPinDefine(SWDefine.SW_Dir.LEFT,SWDefine.CircuitPinType.INPUT)

func getBuildExpr() -> void:
	for dir in range(3,-1,-1):
		#如果已经存在了就不计算
		if pinExprMap.has(dir):
			continue
		#如果不是输入口
		if not portIsInput(dir):
			continue
		var net:SWNet = pinNetMap.get(dir,null)
		if not net:
			continue
		#该部件的函数是需要线与and
		pinExprMap[dir] = SWDefine.SWCircuitStruct.new()
		pinExprMap[dir].optFunc = SWCommon.AndValues
		pinExprMap[dir].optFuncName = "SWCommon.AndValues"
		#把每个条件加到args里面
		#获取net的驱动端口们（穿越寄存器的反馈不判环）
		#appendDriverExprs(pinExprMap[dir], net)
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
			if expr:
				pinExprMap[dir].args.append(expr)

func getValue(dir:SWDefine.SW_Dir) -> SWDefine.CircuitSignal:
	return super.getValue(dir)

func reCalSignals() -> void:
	var lit:bool = false
	for dir in 4:
		if netBit(dir) == 1:
			lit = true
			break
	buildRef.buildStateChanged(SWDefine.CircuitSignal.HIGH if lit else SWDefine.CircuitSignal.LOW)
