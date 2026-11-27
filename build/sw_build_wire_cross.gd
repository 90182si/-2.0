class_name SWBuildWireCross extends SWBuildWireCom

func _sub_init() -> void:
	var renderable = getCompoent(SWDefine.BuildCompoentType.RENDER_ABLE) as SWBuildComponentRenderable
	renderable.buildHasAtlas = true
	renderable.buildHasBase = false

func getCircuitCompoent() -> SWBuildComponentCircuit:
	if _circuitCompoent == null:
		_circuitCompoent = getCompoent(SWDefine.BuildCompoentType.CIRCUIT_WIRE_CROSS) as SWBuildComponentCircuit
		_circuitCompoent.setBuildRef(self)
	return _circuitCompoent
