class_name SWRobotEntity extends RefCounted

# ==========================================================================
# 机器人实体数据（纯数据 + 纯几何，不碰场景树、不碰渲染）
#
# 位置与朝向是**权威状态**，渲染只是跟着它刷：
#   - grid_pos：世界格子坐标（SWCommon.GetGridPos 口径，即 GRID_SIZE 的整数倍）
#   - dir：0..3 朝向，与 SWDefine.dir_to_vec 同序（0=上 1=右 2=下 3=左）
#   - bundle：绑定的 .swcir 电路（可为空 = 没接线，节拍里不会动）
#
# 「越界/被占则不动」的占用判定由实体系统注入 blocked_probe（格子查询外包），
# 这样本文件不依赖任何实体层/建筑表，纯逻辑测试直接 new 就能跑。
# ==========================================================================

var grid_pos: Vector2i = Vector2i.ZERO
var dir: int = 0
# 实体稳定编号（由实体层在放置时分配，恒 > 0）。
# 为什么不用 _entities 下标：数组增删会让下标漂移，而 C++ 的占格镜像要在
# 「跨语言调用之间」记住某格上是哪一台（推箱结果要把箱子 uid 反查回实体）。
# 0 保留给「这格没有实体」，所以分配从 1 开始。
var uid: int = 0
# 实体种类："robot"（跟节拍跑电路）/ "box"（箱子，只占格可被推，没有电路）
# 两种共用这一套类：位置/占格/渲染代理/动画都是同一套代码，
# 区别只在 bundle 恒为 null（箱子自然被节拍跳过）与 kind 判定
var kind: String = "robot":
	set(v):
		kind = v
		is_box = (v == "box")
		is_led = (v == "led")
		is_io = (v == "led" or v == "mcu")
# 是不是箱子。为什么单独存一份 bool：动作派发/批量检测每拍要判上万次，
# 字符串 == 每次都要走一遍比较（同长不同内容还得逐字节比），换成 bool 就是一次读
var is_box: bool = false
# 数据链物品（LED / MCU）：不推进位置、不进机器人动作表，每拍只跑自己的电路。
# 跟 is_box 一样存 bool：高相位每台每拍都要判「这台该走哪条路」
var is_io: bool = false
var is_led: bool = false
# LED 当前显示色下标（0..7，见 SWRobotActions.LED_COLORS）。只在该拍真的变色时才写
var led_color: int = 0
# 本拍电路算出的 data_out 电平（0/1）。右边邻居下一拍读它当 led_in
#（存字段而不是每次回调 bundle：一个链上每台每拍都要问，读字段就是一次内存读）
var data_out: int = 0
# 绑定状态变化通知（由实体层注入）：让系统只维护一份「有电路的实体」热列表，
# 高相位不必每拍遍历全部实体（场景里可能上千台箱子/建筑根本不跑节拍）。
# 参数 = (实体, 之前有没有 bundle, 现在有没有 bundle)
var bundle_changed: Callable = Callable()
# 一帧多拍时「本批已登记过动画」的代号：比每台一次 Dictionary 哈希便宜
var batch_seen_gen: int = 0
# 最近一次检测结果：8 项，下标 = **绝对方向**（0 北、2 东、4 南、6 西），值是 8 位检测码
# （bit4..0 物品码、bit7..5 方向码；常量与编解码见 sw_robot_actions.gd）
# ⚠ 只有逐台路径（台数 < BATCH_MIN）会每拍刷它。上万台的批量路径每拍只算电路选中的
# 那一个方向（扫 8 格是 8 次占格查询/台，实测 127ms/拍），要全表请调
# SWEntityLayerSystem.detect_around(e) 现算 —— 存档/HUD 都不读这个字段
var last_detect: Array = []
# 时序图额外轨道：要监测的信号名（push、detect_sig_* 、detect_res_* 、clk ...）。
# 两种来源：
#   - 自动模式（trace_names_manual = false）：绑定电路里除 move/rotation 之外的输出名
#   - 手动模式：玩家在时序面板里用勾选菜单自选的清单
# 名字一变就清波形：旧样本的位图是按旧名字算的，留着会把电平画错轨
const TRACE_CAP: int = 16
var trace_names: Array[String] = []
# 清单是不是玩家自己选的（false = 自动跟绑定电路走）
var trace_names_manual: bool = false
# 与 timing 一一对应的电平位图：第 k 位 = trace_names[k] 本条样本的电平。
# 为什么不用字典：一拍两张、每张十几个名字，字典太贵；位图一个 int 就装下了
var trace_masks: Array = []
# 与 trace_names 一一对应的读法：1 = 输出口、2 = 输入口、0 = 电路里没这个口（恒低）。
# 缓存原因：位图每半拍算一次，原实现每个名字都要 has_output + has_input 各查一次，
# 多电路 bundle 的每次查询还要过索引 —— 几十台机器人时纯属白烧
var _trace_flags: PackedByteArray = PackedByteArray()
# 是否落时序样本：时序图一次只看一台，上万台时每台每半拍都 append + 算位图
# 是完全白烧（实体系统的 TRACE_FULL_LIMIT 只管前几台，HUD 观测到哪台就开哪台）
var trace_active: bool = true
# 时序样本上限（一拍两条，即 160 拍，约 40 秒历史）：
# 不封顶的话挂一晚上会无限长
const TIMING_CAP: int = 320
# 时序图样本：每条 Vector4i(clk, move, rotation, acted)，最新的在末尾。
# 一拍落两条：高相位（clk=1，电路收到时钟沿）+ 低相位（clk=0，拍末回落）。
# 只记高相位的话 clk 轨永远是 1，看不出「0 的那段」，波形也不像时钟。
# 只给界面看，不进存档；acted = 本拍真的动了/转了（输出=1 但被挡住时为 0）
var timing: Array = []
# 采样序号：每条样本 +1。界面靠它判断「有没有新样本」：
# 两拍输出完全一样时，单看末条会漏掉一次滚动
var timing_seq: int = 0
# 拍数（= timing_seq / 2，单独记一份免得界面自己除）
var timing_beats: int = 0
# 本台实际跑过多少个上升沿（与 trace_active 无关）。
# 唯一用途：批量组跨过 BATCH_MIN 时，只把「一拍都没跑过」的台迁进位平面——
# 跑过的台已有寄存器状态，迁进共享模板就等于把它的状态清零
var beat_ticks: int = 0
# .swcir 加载产物（单电路是 SWCircuitBundle，多电路是 SWCircuitSet；接口同名），没绑定电路时为 null
var bundle = null
# 批量求值上下文（上万台时几十台各自 tick 撑不住，改走位平面）。
# 非 null 时：bundle 只是个**共享模板**（只读名字/接口，从不 tick），
# 本台的输入/寄存器状态全在 batch_grp 的第 batch_bit 位上
var batch_grp = null
var batch_bit: int = -1
# 绑定的电路文件名（面板显示 / 存档用，不含扩展名）
var circuit_file: String = ""
# ===== 本物品自己那份电路状态（开关/按钮电平 + 寄存器 Q）=====
# 为什么要有：同一条电路被多台物品绑着时，源电平和寄存器原本是**全体共享**的
# （批量台全写组平面、逐台台共用 bundle 模板），于是电路界面拨一个开关，绑同一
# 条电路的所有物品一起变。现在改成「状态跟着物品走」：
#   - 进电路界面（分屏点选这台）时把它灌进右屏电路；
#   - 右屏拨开关 / 寄存器翻转后写回这里；
#   - 出界面后按它重播到这台自己的仿真上（批量台只写自己那一位）。
# 一次采集的结果都装在这里，没进过界面的台是 null（= 从没被单独改过）
var live_state: Dictionary = {}


# 取本物品的电路状态（没有就建一份空壳）。空壳表示「还没采过，用电路默认值」
func ensure_live_state() -> Dictionary:
	if live_state.is_empty():
		live_state = {
			"src": [],      # Array[PackedInt32Array]：每子电路一份，按源序号；-1 = 不由开关决定
			"regs": [],     # Array[PackedInt32Array]：每子电路一份 stride2 [q, last_clk]
		}
	return live_state


# 存档 / 显示用：结构固定成两条数组，空壳是空数组（读档时判空即「没有」）
func live_state_to_dict() -> Dictionary:
	if live_state.is_empty():
		return {}
	var src_out: Array = []
	var reg_out: Array = []
	for v in live_state.get("src", []):
		src_out.append(Array(v))
	for v in live_state.get("regs", []):
		reg_out.append(Array(v))
	return {"src": src_out, "regs": reg_out}


func set_live_state_from_dict(d: Dictionary) -> void:
	if d.is_empty():
		live_state = {}
		return
	var src_in: Array = []
	var reg_in: Array = []
	# JSON 数字回来是 float，一律转 int 再装进 PackedInt32Array
	for v in d.get("src", []):
		var a := PackedInt32Array()
		for x in v:
			a.append(int(x))
		src_in.append(a)
	for v in d.get("regs", []):
		var a := PackedInt32Array()
		for x in v:
			a.append(int(x))
		reg_in.append(a)
	live_state = {"src": src_in, "regs": reg_in}
# 渲染代理：一个只画不参与电路的建筑定义克隆（由实体系统创建并维护）
var draw_item: SWBuildItemDefine = null
# 动画层的行号（-1 = 还没被接管）。为什么把行号存在实体上而不是视觉层用
# Dictionary[instance_id] 查：移动每拍要问一万次「这台归哪一行」，
# get_instance_id() + 对象键字典查合计约 600ns/次，一万台就是 6ms/拍；
# 存成字段后就是一次整数读
var anim_row: int = -1
# 是否还在实体层里（删掉/清场后置 false）。
# 为什么不用「查占格表里是不是还是它」：低相位一拍一万台都要验一次，
# 字典查 + Vector2i 哈希约 500ns/次；一个 bool 字段读只要 5ns
var alive: bool = true
# 本相位输入已被改写（数据链推格/方向口写进来）、还没在相位末补算。
# 用实体字段去重而不是在数组里 find()：_io_ents 有几十台，一拍要标几十次
var io_dirty: bool = false
# 方向口「上次推给邻居的值」缓存（按方向分四组，每项 [值, 邻居 instance_id]）。
# 稳态下一个相位里绝大多数端口没变，靠它跳过接收方的整套读写。
# 换电路（_rebuild_dir_io）时清空：端口清单变了，旧缓存会漏推
var dir_sent: Array = []
# 方向链的「邻居」缓存：每项 [邻居实体, 邻居 instance_id, 我的输出名, 邻居的输入名, sent 数组, sent 下标]。
# 稳态下占格表不动（IO 台不移动），每拍就不必再查邻格、再按名字对位；
# 占格表代次（layer._dir_gen）或自己的格子变了才重建。
var dir_links: Array = []
var dir_links_gen: int = -1
var dir_links_pos: Vector2i = Vector2i(-2147483647, -2147483647)
# 共享 int 连线轮询（dir_wire_enabled，灰度）：把每条链（本机某方向 -> 同一邻居）的 N 个口
# 在放置期解析成一组，打包进一个 int 轮询。每项 [邻居, 邻居id, N, 输出名数组, 输入名数组,
# sent数组, last(上次打包值), wire_oid(上次邻居id)]。cur/last 两个 int 比对，整链未变就跳过。
# 与 dir_links 同源同建（_build_dir_links），默认路径不读它。
var dir_wires: Array = []
# 数据链物品进了位平面批量时的两个引用：位平面组（整组一次求值）与自己在里面的那一位。
# 两者都为空 = 走逐台 bundle（台数不足 BATCH_MIN_IO、电路不支持、或分屏接管中被换掉了）。
# 判定「现在是不是批量」的写法是 e.io_slot != null and e.bundle == e.io_slot：
# 分屏接管会把 bundle 换成右侧活电路适配器，那时就不再从位平面读了
var io_batch = null
var io_slot = null
# 是否已从烘焙层撤下（动画层接管后恒 true，不再交还）。
# 同样从 Dictionary 换成 bool：一拍一万台都要先问一次「撤了吗」
var render_detached: bool = false
# 目标格是否不许进（被别的实体占住）：由实体系统注入，空 Callable = 不校验
var blocked_probe: Callable = Callable()

func _init(pos: Vector2i = Vector2i.ZERO, d: int = 0) -> void:
	grid_pos = pos
	dir = posmod(d, 4)

# 按当前朝向往前一格（不改状态）。dir_to_vec 给的是单位方向，这里要乘格子边长
func next_cell() -> Vector2i:
	return grid_pos + SWDefine.dir_to_vec(dir) * SWDefine.GRID_SIZE

# 格子下标（grid_pos 除以格子边长）：面板标题与日志里显示这个，直接印 world 坐标不直观
func cell() -> Vector2i:
	return grid_pos / SWDefine.GRID_SIZE

# 这一格能不能进
func can_step() -> bool:
	if not blocked_probe.is_valid():
		return true
	return not bool(blocked_probe.call(next_cell()))

# 前进一格；被挡就原地不动并返回 false
func step_forward() -> bool:
	if not can_step():
		return false
	grid_pos = next_cell()
	return true

# 顺时针转 90°（times 可一次转多格）
func rot90(times: int = 1) -> void:
	dir = posmod(dir + times, 4)

# 绑定/解绑电路（加载在实体系统或面板里做，这里只接管结果）
func set_bundle(b, file_name: String = "") -> void:
	var had: bool = bundle != null
	bundle = b
	circuit_file = file_name if b != null else ""
	_sync_trace_names()
	#名字可能没变但电路换了：读法（输出/输入/没有）得重算
	_rebuild_trace_flags()
	_rebuild_dir_io()
	if bundle_changed.is_valid():
		bundle_changed.call(self, had, b != null)


# ===== 方向接口：output_<dir>_<n> / input_<dir>_<n>（实体之间按方向连线）=====
# 下标 = 名字里的方向（0 北 / 1 东 / 2 南 / 3 西），每项是按序号 i 排好的名字数组。
# 名字方向与「收发给谁」的对应：
#   本机的 output_south_n 发给**南边一格**的邻居，邻居收在 input_north_n 上
# 所以 dir_outs[d] 就该送往 d 方向的邻格，dir_ins[d] 就是本机 d 方向的输入。
var dir_outs: Array = [[], [], [], []]
var dir_ins: Array = [[], [], [], []]
# 本台有没有方向口：没有的话每拍的方向连接阶段整台跳过（绝大多数机器人没有）
var has_dir_io: bool = false
# 批量台的组级解析缓存：名字 -> {flat, offs}。
# 方向口（每拍传信号）与时序额外轨共用 —— 同一个名字解析结果一样，没必要算两遍
var dir_io_cache: Dictionary = {}


# ===== 接口清单缓存（按电路模板对象）=====
# 同一份 .swcir 模板绑给上万台时，trace 清单 / 方向口表各台完全相同，
# 逐台重解析一遍端口名是白费：读档 1.8 万台实测 _rebuild_dir_io 单台 62us、
# _rebuild_trace_flags 17us、_sync_trace_names 11us，合计占读档的 15% 以上。
# key = 模板实例 id；值里持有模板引用 → 对象不会回收、id 不会被复用。
# 超过上限整体清空（正常场景同时活跃的电路模板就几十个）。
static var _iface_cache: Dictionary = {}
const IFACE_CACHE_MAX: int = 128


# 接口清单的来源对象：数据链批量台用共享模板（slot.tpl），
# 其余用 bundle 自身（机器人批量台的 bundle 就是 grp.template）
func _iface_src():
	# 被分屏接管（bundle 换成了活电路）时，接口名要问活电路：slot.tpl 是旧导出的模板，
	# 玩家在分屏里增删接口口后清单就对不上了
	if bundle != null and bundle != io_slot:
		return bundle
	if io_slot != null and io_slot.tpl != null:
		return io_slot.tpl
	return bundle


# 丢掉某份 bundle 的接口清单缓存。分屏退场时必须对「活电路适配器」调一次：
# 缓存会持有它（以及它后面的整份右屏电路世界），不丢的话每次进分屏编辑都留一份旧世界
static func forget_iface_cache(src) -> void:
	if src == null:
		return
	_iface_cache.erase(src.get_instance_id())


# 取/建本台电路模板的接口清单：
# trace 自动清单与位图（_auto_trace_names / _rebuild_trace_flags 的口径）
# 与方向口表（_rebuild_dir_io 的口径）一次算好，同模板的其余台直接复用。
# 返回的 outs/ins 数组是**共享只读**的，调用方不得修改
func _iface_info():
	var src = _iface_src()
	if src == null:
		return null
	var key: int = src.get_instance_id()
	var got = _iface_cache.get(key, null)
	if got != null:
		return got
	var names: Array[String] = []
	_add_trace_names(names, bundle, true)   # 输出
	_add_trace_names(names, bundle, false)  # 输入
	var flags := PackedByteArray()
	flags.resize(names.size())
	for k in names.size():
		flags[k] = _trace_flags_of(names[k])
	var outs: Array = [[], [], [], []]
	var ins: Array = [[], [], [], []]
	if bundle.has_method("output_names"):
		for n in bundle.output_names():
			var po: Dictionary = SWIODirection.parse(str(n))
			if po.is_empty() or not bool(po["is_output"]):
				continue
			(outs[int(po["dir"])] as Array).append(str(n))
	if bundle.has_method("input_names"):
		for n in bundle.input_names():
			var pi: Dictionary = SWIODirection.parse(str(n))
			if pi.is_empty() or bool(pi["is_output"]):
				continue
			(ins[int(pi["dir"])] as Array).append(str(n))
	var has: bool = false
	for d in 4:
		_sort_dir_names(outs[d])
		_sort_dir_names(ins[d])
		has = has or not (outs[d] as Array).is_empty() or not (ins[d] as Array).is_empty()
	var info := {"trace": names, "flags": flags, "outs": outs, "ins": ins,
			"has_dir": has, "src": src}
	if _iface_cache.size() >= IFACE_CACHE_MAX:
		_iface_cache.clear()
	_iface_cache[key] = info
	return info


# 电路换了之后重建方向口表。名字只解析一次，之后每拍只做数组访问
func _rebuild_dir_io() -> void:
	for d in 4:
		dir_outs[d] = []
		dir_ins[d] = []
	has_dir_io = false
	dir_io_cache.clear()
	dir_sent.clear()
	# 端口清单变了：邻居对位缓存整份作废
	dir_links.clear()
	dir_wires.clear()
	dir_links_gen = -1
	dir_links_pos = Vector2i(-2147483647, -2147483647)
	if bundle == null:
		return
	# 同模板的其余台已经算过：挂共享表，但必须拷贝成本台自己的可变数组 ——
	# dir_outs/dir_ins 不是只读的（本函数开头就会逐项清空，_build_dir_links 旁边也当
	# 可变数据用），直接挂引用的话下一次 set_bundle 开头的「逐项清空」会把静态缓存
	# 里的共享表一起清掉：同一模板的所有台方向口集体消失，表现就是
	# 「分屏接管一台后，它驱动的那整片 LED 全停」（缓存 has_dir 还是 true，更难查）
	var info = _iface_info()
	if info != null:
		var o: Array = info["outs"]
		var i: Array = info["ins"]
		for d in 4:
			dir_outs[d] = (o[d] as Array).duplicate()
			dir_ins[d] = (i[d] as Array).duplicate()
		has_dir_io = bool(info["has_dir"])
		return
	if bundle.has_method("output_names"):
		for n in bundle.output_names():
			var p: Dictionary = SWIODirection.parse(str(n))
			if p.is_empty() or not bool(p["is_output"]):
				continue
			(dir_outs[int(p["dir"])] as Array).append(str(n))
	if bundle.has_method("input_names"):
		for n in bundle.input_names():
			var p: Dictionary = SWIODirection.parse(str(n))
			if p.is_empty() or bool(p["is_output"]):
				continue
			(dir_ins[int(p["dir"])] as Array).append(str(n))
	# 方向口按序号排：output_south_2 排在 output_south_10 后面（字符串排序会反）
	for d in 4:
		_sort_dir_names(dir_outs[d])
		_sort_dir_names(dir_ins[d])
		has_dir_io = has_dir_io or not (dir_outs[d] as Array).is_empty() \
				or not (dir_ins[d] as Array).is_empty()


func _sort_dir_names(list: Array) -> void:
	if list.size() > 1:
		list.sort_custom(func(a, b):
			return int(SWIODirection.parse(str(a)).get("index", 0)) < \
					int(SWIODirection.parse(str(b)).get("index", 0)))

# 设置要监测的信号清单（时序面板的「添加 / 删除」调它）。
# 传空 = 回到自动模式（把电路里 move/rotation 之外的输出名全画出来）
func set_trace_signals(names) -> void:
	var list: Array[String] = _clean_trace_names(names)
	var manual: bool = not list.is_empty()
	if manual == trace_names_manual and list == trace_names:
		return
	trace_names_manual = manual
	var target: Array[String] = list if manual else _auto_trace_names()
	if target != trace_names:
		trace_names = target
		clear_timing()
	_rebuild_trace_flags()

# 自动模式下的清单：绑定电路里**实际有的**接口名，先输出后输入。
# 为什么输入也要画：时序图是拿来对拍电路行为的，只看输出、再去猜「它为什么变」
# 很费劲；detect_res_* / led_in / input_* 这些输入位本身就是玩家要盯的东西。
# 固定四轨（clk/move/rotation/act）已经在基础轨里了，不再重复画
func _auto_trace_names() -> Array[String]:
	var names: Array[String] = []
	if bundle == null:
		return names
	_add_trace_names(names, bundle, true)   # 输出
	_add_trace_names(names, bundle, false)  # 输入
	return names


func _add_trace_names(out: Array[String], b, is_output: bool) -> void:
	var method: String = "output_names" if is_output else "input_names"
	if not b.has_method(method):
		return
	for n in b.call(method):
		if out.size() >= TRACE_CAP:
			return
		var s: String = str(n)
		if s.is_empty() or out.has(s):
			continue
		# 固定基础轨已经有这四个，不再当额外轨画一遍
		if s == "clk" or s == "move" or s == "rotation" or s == "act":
			continue
		out.append(s)

# 换电路后同步清单：手动模式保留玩家选的（电路里没这名字就是恒低电平，玩家自己删）；
# 自动模式同一模板的清单各台相同，走 _iface_info 的共享结果
func _sync_trace_names() -> void:
	if trace_names_manual:
		return
	var info = _iface_info()
	var tgt: Array[String] = info["trace"] if info != null else _auto_trace_names()
	if tgt == trace_names:
		return
	trace_names = tgt.duplicate()
	clear_timing()

# 过滤信号名：去空 / 去重 / 去掉已经是固定轨的名字（clk/move/rotation/act）/ 封顶 TRACE_CAP
func _clean_trace_names(names) -> Array[String]:
	var out: Array[String] = []
	if names == null:
		return out
	for v in names:
		var s: String = str(v)
		if s.is_empty() or s == "clk" or s == "move" or s == "rotation" or s == "act":
			continue
		if out.has(s):
			continue
		if out.size() >= TRACE_CAP:
			break
		out.append(s)
	return out

func has_bundle() -> bool:
	return bundle != null

# 渲染代理换位置/朝向：坐标由调用方写（分区块表按格子下标存，必须走系统重新入表）
func set_facing(new_dir: int) -> void:
	dir = posmod(new_dir, 4)
	if draw_item != null:
		draw_item.rotation = dir

func describe() -> String:
	return "%s pos=%s dir=%d circuit=%s" % [
		kind, str(grid_pos), dir, circuit_file if not circuit_file.is_empty() else "<none>" ]

# 时序图样本（一拍两条，一条一个时间点）：
#   上升沿相位（clk 0->1，电路刚锁存）：push_phase_high
#   下降沿相位（clk 1->0，半拍后，动作在这一相位执行）：push_phase_low
# 两个相位**分两次落盘**，时序图的红线才会一格一格地走，
# 上升沿和下降沿都能依次流到红线位置；一次写两条的话红线一拍跳两格，
# 看上去永远停在上升沿上、下降沿被跳过。
# move/rotation 两条相同（本拍的输出结果，整拍内不变）；acted 只有低相位那条有值。
#上升沿相位（clk 0->1，电路刚锁存）：只落高相位样本。
#act 此刻必然是 0：动作要到下降沿相位才执行。
func push_phase_high(mv: int, rot: int) -> void:
	_append_timing(Vector4i(1, mv, rot, 0))

#下降沿相位（clk 1->0，拍末回落）：落低相位样本，拍数在这里才算完。
func push_phase_low(mv: int, rot: int, acted: int) -> void:
	_append_timing(Vector4i(0, mv, rot, acted))
	timing_beats += 1

#一拍两条一起写：两条的 move/rotation/acted 完全相同。
#仅供测试 / 一次性口径；实时节拍走 push_phase_high + push_phase_low（分两个时间点），
#这样红线才会逐格推进（一次写两条则一拍跳两格，看着像下降沿被跳过）。
func push_beat(mv: int, rot: int, acted: int) -> void:
	_append_timing(Vector4i(1, mv, rot, acted))
	_append_timing(Vector4i(0, mv, rot, acted))
	timing_beats += 1

# 直接写一条样本（clk = 本拍写入的电平）：底层接口，仅供测试/特殊场景
func push_timing(clk: int, mv: int, rot: int, acted: int) -> void:
	_append_timing(Vector4i(clk, mv, rot, acted))

func _append_timing(sample: Vector4i) -> void:
	if not trace_active:
		return
	timing.append(sample)
	#额外轨道与本条样本一起落位：位图在第 k 位记 trace_names[k] 的电平（没额外轨就是 0）
	trace_masks.append(_out_mask() if not trace_names.is_empty() else 0)
	timing_seq += 1
	#超出上限就丢最老的一条（320 条的 O(n) 位移，一拍才一次，可以忽略）
	if timing.size() > TIMING_CAP:
		timing.pop_front()
		if not trace_masks.is_empty():
			trace_masks.pop_front()

#当前时刻某个监测信号的读法（1 = 输出口、2 = 输入口、0 = 电路里没这个口）
func _trace_flags_of(name: String) -> int:
	if bundle == null:
		return 0
	if bundle.has_output(name):
		return 1
	if bundle.has_input(name):
		return 2
	return 0

#重建读法缓存（换电路 / 换清单时各调一次）
func _rebuild_trace_flags() -> void:
	# 自动模式的清单没变：位图直接复用模板缓存（同模板上千台不必各自重算）
	if not trace_names_manual:
		var info = _iface_info()
		if info != null and (info["trace"] as Array) == trace_names:
			_trace_flags = (info["flags"] as PackedByteArray).duplicate()
			return
	_trace_flags = PackedByteArray()
	_trace_flags.resize(trace_names.size())
	for k in trace_names.size():
		_trace_flags[k] = _trace_flags_of(trace_names[k])

#当前时刻额外轨道的电平位图：第 k 位 = trace_names[k]
func _out_mask() -> int:
	var m: int = 0
	if bundle == null:
		return 0
	var cnt: int = mini(trace_names.size(), _trace_flags.size())
	for k in cnt:
		var f: int = _trace_flags[k]
		var lv: int = 0
		if f == 1:
			lv = _trace_level(true, trace_names[k])
		elif f == 2:
			lv = _trace_level(false, trace_names[k])
		if lv != 0:
			m |= 1 << k
	return m


# 读一个额外轨的电平。
# 批量台（>= BATCH_MIN）的 bundle 是**共享模板**、从不 tick，直接读它永远是 0；
# 它们的电平在组平面的那一个 bit 上，只能按 [batch, slot] 解析后读位。
# 解析结果按 (读法, 名字) 缓存：每拍只做一次组内数组访问
func _trace_level(is_output: bool, name: String) -> int:
	if batch_grp != null:
		var key: String = ("o:" if is_output else "i:") + name
		var r = dir_io_cache.get(key, null)
		if r == null:
			r = batch_grp.resolve_outputs([name]) if is_output \
					else batch_grp.resolve_inputs([name])
			dir_io_cache[key] = r
		return int(batch_grp.read_bits(r["flat"], r["offs"], int(batch_bit))) & 1
	if is_output:
		return 1 if int(bundle.output_level(name)) != 0 else 0
	return 1 if int(bundle.input_level(name)) != 0 else 0

func clear_timing() -> void:
	timing.clear()
	trace_masks.clear()
	timing_seq = 0
	timing_beats = 0
