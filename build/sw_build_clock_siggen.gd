class_name SWBuildClockSiggen extends SWBuildItemDefine

var pressed:bool = false
var curSig:SWDefine.CircuitSignal = SWDefine.CircuitSignal.LOW

#按钮使用专用信号源组件承载电路逻辑
func getCircuitCompoent() -> SWBuildComponentCircuit:
	if _circuitCompoent == null:
		_circuitCompoent = getCompoent(SWDefine.BuildCompoentType.CIRCUIT_CLOCK_SIGGEN) as SWBuildComponentCircuitClockSiggen
		_circuitCompoent.setBuildRef(self)
	return _circuitCompoent

#按钮定义
func onPressed(_pressed:bool) -> void:
	var circuitCompoent := getCircuitCompoent()
	if curSig == SWDefine.CircuitSignal.LOW:
		curSig = SWDefine.CircuitSignal.HIGH
		#getRenderableCompoent().drawRect = buildDefine.atlasTextureOn.region
		circuitCompoent.setPinValue(SWDefine.SW_Dir.UP,curSig)
	else:
		curSig = SWDefine.CircuitSignal.LOW
		#getRenderableCompoent().drawRect = buildDefine.atlasTextureOff.region
		circuitCompoent.setPinValue(SWDefine.SW_Dir.UP,curSig)

##按钮定义
#func onPressed(_pressed:bool) -> void:
	#var circuitCompoent := getCircuitCompoent()
	#pressed = _pressed
	#if pressed == true:
		#getRenderableCompoent().drawRect = buildDefine.atlasTextureOn.region
		#circuitCompoent.setPinValue(SWDefine.SW_Dir.UP,SWDefine.CircuitSignal.HIGH)
	#else:
		#getRenderableCompoent().drawRect = buildDefine.atlasTextureOff.region
		#circuitCompoent.setPinValue(SWDefine.SW_Dir.UP,SWDefine.CircuitSignal.LOW)

func save_state() -> Dictionary:
	return {"pressed": pressed, "cur_sig": int(curSig)}

func load_state(state: Dictionary) -> void:
	pressed = state.get("pressed", false)
	curSig = int(state.get("cur_sig", SWDefine.CircuitSignal.LOW)) as SWDefine.CircuitSignal
	getCircuitCompoent().setPinValue(SWDefine.SW_Dir.UP, curSig)
