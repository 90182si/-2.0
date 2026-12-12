class_name SWBuildExtOutput extends SWBuildItemDefine

# 外部输出接口建筑（move / rotation 等）
# 四向输入口，只读所连 net 的电平，不驱动任何东西，电路层无视觉行为。
# 名称是实例属性：随存档序列化（save_state / load_state），与元件定义无关。
var io_name:String = "move"
# 上一条写进自采样槽的电平（-1 = 还没写过）：本元件没任何视觉行为，
# 靠「自采样槽」把读数显示在主体上，玩家才看得出这个口当前输出几
var _display_level:int = -1
# 外部实体镜像电平（-1 = 没镜过）：分屏时把这台物品运行时真正的输出写到这里。
# 分屏下实体跑的是编译好的 bundle、右屏跑的是活电路，两套仿真会各算各的；
# 显示必须认「实体那份」才和时序图一致。>=0 时 outputLevel() 直接返回它，
# 本电路自己的求值不再参与这个口的显示（避免同一元件上写出两个值）
var live_level:int = -1

#外部输出接口使用专用组件（汇聚输入语义，不进 LED 分组）
func getCircuitCompoent() -> SWBuildComponentCircuit:
	if _circuitCompoent == null:
		_circuitCompoent = getCompoent(SWDefine.BuildCompoentType.CIRCUIT_EXT_OUTPUT) as SWBuildComponentCircuit
		_circuitCompoent.setBuildRef(self)
	return _circuitCompoent

func rotOnce() -> void:
	#接口可以旋转：朝向决定它在机器人界面「向哪个方向输出」。
	#端子本身四面都能接线（不受旋转影响），旋转改的是名义朝向 + 名字
	super()

# 当前读到的电平（0/1）：分屏接管时认实体镜进来的值，否则只读本电路自己算出来的值。
#
# 分屏下左屏实体跑编译 bundle、右屏活电路各算各的，同一个输出口会出现两个值；
# 时序图看的是实体那份，因此显示也以镜像为准（live_level >= 0 时优先）
func outputLevel() -> int:
	if live_level >= 0:
		return live_level
	var comp := getCircuitCompoent()
	if comp != null and comp.has_method("readLevel"):
		return int(comp.readLevel())
	return 0


# 分屏调试：由机器人界面把这台物品本拍的真实输出电平镜进来（显示用，不参与求值）。
# 顺手把 signal_state / 主体颜色一起改掉：面板里的「信号」一行与灯泡颜色才不会和这里打架
func set_live_level(lv:int) -> void:
	var v:int = 1 if lv != 0 else 0
	if live_level == v and _display_level == v:
		return
	live_level = v
	_display_level = v
	buildStateChanged(SWDefine.CircuitSignal.HIGH if v == 1 else SWDefine.CircuitSignal.LOW)
	getRenderableCompoent().setSelfTintLevel(v == 1)


# 解除镜像（切走观测对象 / 离开分屏）：显示回到本电路自己的求值结果
func clear_live_level() -> void:
	if live_level < 0:
		return
	live_level = -1

# 当前读到几就显示几：把电平写进自采样槽（主体按调色板变色）。
# 电路场景里没有机器人来读这个口，不自己显示的话玩家完全看不出它现在是不是 1
func refresh_display_level() -> bool:
	var lv:int = outputLevel()
	if lv == _display_level:
		return false
	_display_level = lv
	#元件信息面板的「信号」一行读的是 signal_state：不跟着写的话它永远停在
	#上一次的值（加载时是「输入无信号」/旧电平），和灯泡/主体颜色对不上
	buildStateChanged(SWDefine.CircuitSignal.HIGH if lv == 1 else SWDefine.CircuitSignal.LOW)
	getRenderableCompoent().setSelfTintLevel(lv == 1)
	return true

func save_state() -> Dictionary:
	return {"io_name": io_name, "order": port_order}

func load_state(state: Dictionary) -> void:
	var n:String = str(state.get("io_name", ""))
	if n != "":
		io_name = n
	#次序键：新存档直接读；旧存档没有这个字段，就从旧名字里的序号倒推，
	#这样升级前后编号完全一致（不会因为换个排序规则把玩家的口名打乱一次）
	port_order = int(state.get("order", -1))
	if port_order < 0:
		port_order = SWIODirection.name_index(io_name)

func _sub_init() -> void:
	var renderable = getCompoent(SWDefine.BuildCompoentType.RENDER_ABLE) as SWBuildComponentRenderable
	renderable.buildHasAtlas = true
	renderable.buildHasBase = false
	# 与寄存器同一套做法：**贴图不跟着旋转**，只让电线端子转（端子方向由 build_pin 的 pin_dir
	# + rotation 现算）。输出接口只有一个朝上的端子，转 90° 就是换到另一面接线，
	# 但图标本身保持正着 —— 转图会让玩家认不出这是哪个口
	renderable.buildAtlasRotable = false
	# 主体按自采样槽上色：本元件是纯读取点，不这么做在画面上永远是个死图标
	renderable.self_tint = true
	renderable.markRenderPartsDirty()
	# 默认名：按当前朝向自动生成方向名（output_south_0 这种）。
	# 序号先给 0，建筑层放置完成后会按「同类型 + 同方向 + 放置顺序」重排成连续编号。
	# 想当 move / rotation / push 用就在名称面板里手动选 —— 系统名不参与编号，旋转也不改名
	io_name = SWIODirection.auto_name(true, SWIODirection.name_dir(int(rotation)), 0)
