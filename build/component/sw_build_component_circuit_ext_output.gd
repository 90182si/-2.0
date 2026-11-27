class_name SWBuildComponentCircuitExtOutput extends SWBuildComponentCircuit

# 外部输出接口（move/rotation）：只读所连 net 电平，不驱动任何 net。
# 与灯泡的区别：不进 LED 分组、不切图集帧、不写任何渲染状态 —— 它是逻辑读取点。

# 只按**元件定义里的端子**建口：输出接口现在只有一个朝上的端子（与寄存器同一套做法），
# 旋转后由 isPort / portIsInput 里的 posmod(dir - rotation) 换算到世界方向。
# 不再写死四面 —— 四面都建口的话，「这个口朝哪面输出」这件事就没有意义了
func setPortFlag(buildDef:SWBuildDefine) -> void:
	if buildDef == null or buildDef.build_pin == null or buildDef.build_pin.is_empty():
		return
	for p:SWBuildPinDefine in buildDef.build_pin:
		setPinDefine(p.pin_dir, SWDefine.CircuitPinType.INPUT)

# 与灯泡同款的汇聚表达式：把上游驱动表达式拉进表达式图。
# 表达式路径（DAG）要求下游先把上游表达式建出来，否则这条线的上游求值不到
func getBuildExpr() -> void:
	for dir in range(3,-1,-1):
		if pinExprMap.has(dir):
			continue
		if not portIsInput(dir):
			continue
		var net:SWNet = pinNetMap.get(dir,null)
		if not net:
			continue
		pinExprMap[dir] = SWDefine.SWCircuitStruct.new()
		pinExprMap[dir].optFunc = SWCommon.AndValues
		pinExprMap[dir].optFuncName = "SWCommon.AndValues"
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

# 不驱动任何 net、不切任何帧：本元件没有任何视觉行为
func evaluate() -> int:
	return 0

func evalOutput() -> int:
	return 0

# 当前读到的电平（0/1）：任一输入口 net 为高即 1。
# 边界层（.swcir 导出 / 机器人）用它取输出信号
func readLevel() -> int:
	for dir in 4:
		if netBit(dir) == 1:
			return 1
	return 0
