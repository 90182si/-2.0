class_name SWBuildExtInput extends SWBuildItemDefine

# 外部输入接口建筑（clk 等）
# 电平由边界层写入（机器人场景每拍 setLevel），电路层无视觉行为。
# 名称是实例属性：随存档序列化（save_state / load_state），与元件定义无关。
var level:int = 0
var io_name:String = "clk"
# 上一条写进自采样槽的电平（-1 = 还没写过）：接口元件主体要跟着电平变色，
# 但每拍无脑写一次会把整张信号纹理标脏，所以只在变了的时候写
var _display_level:int = -1

#外部输入接口使用专用组件承载电路逻辑（信号源语义，电平取实例字段）
func getCircuitCompoent() -> SWBuildComponentCircuit:
	if _circuitCompoent == null:
		_circuitCompoent = getCompoent(SWDefine.BuildCompoentType.CIRCUIT_EXT_INPUT) as SWBuildComponentCircuit
		_circuitCompoent.setBuildRef(self)
	return _circuitCompoent

func rotOnce() -> void:
	#接口可以旋转：端子朝向决定它在机器人界面「从哪个方向输入」。
	#名字里的方向由建筑层按新朝向重排（系统名如 clk / detect_res_* 会被跳过，旋转只改视觉）
	super()

# 写电平（边界层调用）：只改字段，不碰渲染
func setLevel(value:int) -> void:
	level = 1 if value != 0 else 0

# 元件自身显不显示电平：接口元件没有 net 可采样的主体，靠「自采样槽」自己变色。
# 电路场景里没有机器人来喂电平（build 层每拍自己喂方波），玩家要能看见这个口在输入什么
func refresh_display_level() -> bool:
	if level == _display_level:
		return false
	_display_level = level
	getRenderableCompoent().setSelfTintLevel(level == 1)
	return true

func save_state() -> Dictionary:
	return {"io_name": io_name, "level": level, "order": port_order}

func load_state(state: Dictionary) -> void:
	var n:String = str(state.get("io_name", ""))
	if n != "":
		io_name = n
	setLevel(int(state.get("level", level)))
	#次序键：新存档直接读；旧存档没有这个字段，就从旧名字里的序号倒推，
	#这样升级前后编号完全一致（不会因为换个排序规则把玩家的口名打乱一次）
	port_order = int(state.get("order", -1))
	if port_order < 0:
		port_order = SWIODirection.name_index(io_name)

func _sub_init() -> void:
	var renderable = getCompoent(SWDefine.BuildCompoentType.RENDER_ABLE) as SWBuildComponentRenderable
	renderable.buildHasAtlas = true
	renderable.buildHasBase = false
	# 主体按自采样槽上色（高=亮绿/低=暗绿）：接口元件在电路场景里要靠自己把电平显示出来
	renderable.self_tint = true
	renderable.markRenderPartsDirty()
	# 默认名：按当前朝向自动生成方向名（input_south_0 这种）。
	# 序号先给 0，建筑层放置完成后会按「同类型 + 同方向 + 放置顺序」重排成连续编号。
	# 想当 clk / detect_res_* 用就在名称面板里手动选 —— 系统名不参与编号，旋转也不改名
	io_name = SWIODirection.auto_name(false, SWIODirection.name_dir(int(rotation)), 0)
