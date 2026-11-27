class_name SWHudLayerSystem extends SWLayerSystem

signal tool_selected(build_define:SWBuildDefine)
signal save_requested()
signal load_requested()
#接口元件改名 / 旋转：HUD 面板只发信号，由场景根接到建筑层（HUD 不直接碰建筑表）
signal io_name_changed(build)
signal io_rotate_requested(build)

func _init() -> void:
	system_name = &"core.layer.hud"
	run_order = SwDefine.ORDER_LAYER_HUD
	
func attach_view(v:SWLayer) -> void:
	super.attach_view(v)
	var hudLayer := v as SWHudLayer
	if hudLayer:
		hudLayer.selTool.connect(func(define:SWBuildDefine):
			if enable:
				tool_selected.emit(define))
		hudLayer.save_requested.connect(func():
			if enable:
				self.save_requested.emit())
		hudLayer.load_requested.connect(func():
			if enable:
				self.load_requested.emit())
		#接口面板的两条：改名与旋转都要由建筑层重建电路，这里只做转发
		hudLayer.io_name_changed.connect(func(b):
			if enable:
				self.io_name_changed.emit(b))
		hudLayer.io_rotate_requested.connect(func(b):
			if enable:
				self.io_rotate_requested.emit(b))

#悬浮元件变了：把它的表达式推给右上角面板（build 为 null 就收起来）
func on_hover_build_changed(build:SWBuildItemDefine) -> void:
	var hudLayer := view as SWHudLayer
	if hudLayer == null or not enable:
		return
	hudLayer.show_build_expr(build)

#「建筑信息」开关同时控制右上角表达式面板的显隐
func set_expr_enabled(enabled:bool) -> void:
	var hudLayer := view as SWHudLayer
	if hudLayer == null:
		return
	hudLayer.set_expr_enabled(enabled)

#左键点到接口元件：弹出名称编辑面板（面板直接改实例上的 io_name）
func show_io_name_panel(build:SWBuildItemDefine) -> void:
	var hudLayer := view as SWHudLayer
	if hudLayer == null or not enable:
		return
	hudLayer.show_io_name_panel(build)

func hide_io_name_panel() -> void:
	var hudLayer := view as SWHudLayer
	if hudLayer == null:
		return
	hudLayer.hide_io_name_panel()
