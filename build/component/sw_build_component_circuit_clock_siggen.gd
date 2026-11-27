class_name SWBuildComponentCircuitClockSiggen extends SWBuildComponentCircuit

var pressed:bool = false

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
	var btn := buildRef as SWBuildClockSiggen
	if btn == null:
		return SWDefine.CircuitSignal.NONE
	if dir != buildRef.rotation:
		return SWDefine.CircuitSignal.NONE
	return btn.curSig

#输出电平只取决于时钟自身相位，与上游 net 无关
func evalOutput() -> int:
	var clk := buildRef as SWBuildClockSiggen
	return 1 if clk != null and clk.curSig == SWDefine.CircuitSignal.HIGH else 0

func evaluate() -> int:
	var clk := buildRef as SWBuildClockSiggen
	if clk == null:
		return 0
	buildRef.buildStateChanged(clk.curSig)
	return 1 if clk.curSig == SWDefine.CircuitSignal.HIGH else 0

func reCalSignals() -> void:
	evaluate()
