class_name SWSession extends RefCounted

# ==========================================================================
# 跨场景会话状态
#
# change_scene_to_file 会把整棵树换掉：SWLayerManager、实体层系统、HUD 全是新实例，
# 但「当前在哪个存档」「从机器人面板点了哪条电路要进去改」这类信息必须跨场景活着。
#
# 用静态变量而不是 autoload：
#   1. 纯逻辑用例只想 preload 一个脚本就能读写，不用起节点
#   2. autoload 要经 project.godot 注册，多一层耦合
# 静态变量只活一个进程：切场景够用，重启游戏就清空（正好是「会话」语义）。
# ==========================================================================

#当前存档名：读档成功 / 保存成功后写入，保存对话框回填它
static var current_save_name: String = ""
#待加载存档：机器人面板点「修改电路」时写入，电路场景起来后取走并清空
static var pending_load_save: String = ""
#新建电路的存档名：机器人面板点「新建电路」时写入，与 pending_load_save 同名。
#电路场景看到这两个名字一致，就**不**去读存档（那个存档本来就不存在），直接空场景开画
static var pending_new_save: String = ""
#新建电路画完之后要绑到哪些台：进分屏前选中实体的 uid 列表。
#存 uid 而不是实体引用：引用跨场景容易失效，uid 由实体系统自己维护、换代也不会错位
static var pending_new_bind: Array = []
#「修改电路」要对着哪台物品：进分屏前选中的那台（uid）。
#只记 uid 不记实体引用：HUD 点头按钮时机器人场景还在，但进了分屏壳以后左屏那份
#实例是搬过去的，用 uid 回查才不会指到一个已经释放的对象上。
#0 = 没指定，壳按「右屏电路/左屏当前选中」自己挑
static var pending_edit_uid: int = 0
#时序图监测信号（HUD 时序面板里玩家自选的接口名）：跨场景保留，空 = 自动模式
#（自动 = 把绑定电路里 move/rotation 之外的输出名全画成额外轨）
static var timing_signals: Array = []
#电路结构被改过的存档名：改完不管有没有保存，退出电路场景时都要把当前结构导出成
#同名 .swcir，机器人场景回来才能按最新电路重绑（玩家不用先点保存）
static var edited_save: String = ""
#结构修改序号：每改一次电路结构 +1。分屏壳轮询它来触发「立即同步到选中物品」，
#不必在建筑系统里反向认识分屏壳（保持单向依赖：场景 → 系统）
static var edited_serial: int = 0
#当前是不是在「机器人 + 电路」并排调试的分屏壳里。
#分屏时两个子场景同时在树里，渲染纹理单例与区块对象池必须只由壳持有一次，
#子场景退出时也不能把共享的对象池清掉（否则先退出的那边会把另一边的池清空）
static var split_mode: bool = false
#联调观测频率（Hz）：时序图与双屏共用，默认 60Hz。
#打开时序图/双屏时把实际 clk 限到该频率以下，关闭后恢复性能面板里的正式设定。
static var timing_observe_hz: float = 60.0
#观测模式占用者（"timing" / "split"）：引用计数，最后一个退出才恢复原速。
#时序图与双屏可能同时开着，关掉一个不能把另一个也恢复掉。
static var _observe_owners: Dictionary = {}
#场景树内部搬迁中：HUD「修改电路」把正在跑的机器人场景从根视口搬进分屏壳的左视口。
#搬迁会触发一次 _exit_tree，但节点并没有销毁、也不会再走 _ready，
#所以图层管理器/图层/场景根在那次退出里都不能做「真退出」的清理
static var relocating_scene: bool = false

#取走待加载存档（取完即清，避免下次切场景又读一遍上次的意图）
static func take_pending_load() -> String:
	var s: String = pending_load_save
	pending_load_save = ""
	return s

#是不是「新建电路」：名字与 pending_load_save 一起写，所以两边必须对得上才算。
#取走即清（只生效一次），避免后面某次「修改电路」被误判成新建
static func take_pending_new(name: String) -> bool:
	if pending_new_save.is_empty() or pending_new_save != name:
		return false
	pending_new_save = ""
	return true

#取走「新建完要绑那些台」的 uid 列表（取完即清）
static func take_pending_new_bind() -> Array:
	var a: Array = pending_new_bind
	pending_new_bind = []
	return a

#记下「修改电路」要对着哪台物品（取完即清）。
#进分屏前选中了物品就必须记住：否则进分屏后右屏开的是电路的默认状态，
#玩家拨开关改的是那条电路的默认值而不是选中的那台，得回左屏再点一次才生效
static func take_pending_edit_uid() -> int:
	var u: int = pending_edit_uid
	pending_edit_uid = 0
	return u

#记「这个存档的电路结构改过」。save_name 为空时退回 current_save_name
static func mark_circuit_edited(save_name: String = "") -> void:
	var n: String = save_name if not save_name.is_empty() else current_save_name
	if not n.is_empty():
		edited_save = n
		edited_serial += 1

#取走「结构改过」标记（取完即清，避免下次退出又重导一遍）
static func take_edited_save() -> String:
	var s: String = edited_save
	edited_save = ""
	return s

#进入观测模式（时序图 / 双屏各报一个 owner）。
#返回当前是否已有其他观测者：调用方仍然要幂等地把限速写到节拍器，
#因为两边可能先后进入，后进入的那次必须把共享频率重新应用一遍。
static func observe_enter(owner: String) -> bool:
	var had: bool = not _observe_owners.is_empty()
	_observe_owners[owner] = true
	return had

#退出观测模式。返回 true = 自己是最后一个观测者，调用方负责恢复原速。
static func observe_exit(owner: String) -> bool:
	_observe_owners.erase(owner)
	return _observe_owners.is_empty()

#当前是否有任何观测者（测试/状态栏用）
static func observe_owner_count() -> int:
	return _observe_owners.size()

#清空会话（测试 after_each 用；也是「新游戏」的语义）
static func reset() -> void:
	current_save_name = ""
	pending_load_save = ""
	pending_new_save = ""
	pending_new_bind = []
	pending_edit_uid = 0
	timing_signals = []
	edited_save = ""
	edited_serial = 0
	split_mode = false
	relocating_scene = false
	timing_observe_hz = 60.0
	_observe_owners = {}
