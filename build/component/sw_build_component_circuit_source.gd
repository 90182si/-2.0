class_name SWBuildComponentCircuitSource extends SWBuildComponentCircuit

# 信号源组件（按钮/开关共用）
# 负责构建 EqualValues 表达式，并直接依据 buildRef 的按下状态输出信号。

func setPortFlag(_buildDef:SWBuildDefine) -> void:
	setPinDefine(SWDefine.SW_Dir.UP,SWDefine.CircuitPinType.OUTPUT)

func getBuildExpr() -> void:
	if not pinExprMap.has(buildRef.rotation):
		pinExprMap[buildRef.rotation] = SWDefine.SWCircuitStruct.new()
		pinExprMap[buildRef.rotation].optFunc = SWCommon.EqualValues
		pinExprMap[buildRef.rotation].optFuncName = "SWCommon.EqualValues"
		pinExprMap[buildRef.rotation].args = [SWDefine.SWBuildPinStruct.new(buildRef,buildRef.rotation)]

func getExpr(pinDir:SWDefine.SW_Dir) -> SWDefine.SWCircuitStruct:
	return pinExprMap.get(pinDir,null)

func getValue(dir:SWDefine.SW_Dir) -> SWDefine.CircuitSignal:
	var btn := buildRef as SWBuildButton
	if btn == null:
		return SWDefine.CircuitSignal.NONE
	if dir != buildRef.rotation:
		return SWDefine.CircuitSignal.NONE
	var value = SWDefine.CircuitSignal.HIGH if btn.pressed else SWDefine.CircuitSignal.LOW
	#var net:SWNet = pinNetMap.get(buildRef.rotation, null)
	#if net:
		#net.curSignal = value
		#for load:SWBuildItemDefine in net.wireGroup.wireBuilds:
			#load.getCircuitCompoent().setValue(buildRef.rotation, value)
	return value

#输出电平只取决于自身按下状态，与上游 net 无关
func evaluate() -> int:
	var btn := buildRef as SWBuildButton
	return 1 if btn != null and btn.pressed else 0

func evalOutput() -> int:
	return evaluate()
