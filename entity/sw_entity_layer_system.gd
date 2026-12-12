class_name SWEntityLayerSystem extends SWLayerSystem

# ==========================================================================
# 实体层系统（机器人场景专用）
#
# 职责（比 SWBuildLayerSystem 裁剪过）：放置、命中、删除、上屏脏标记、统一节拍。
#   - 不做电路重建：机器人跑的是 .swcir 加载出来的 SWCircuitBundle（多电路文件是 SWCircuitSet，
#     接口同名，一拍里所有含接口的电路都跑一遍），与建筑实体无关
#   - 渲染复用 SWBuildManager + SWDrawManager(useName="Entity")：
#     每个机器人挂一个「只画不参与电路」的建筑实例，分区块表、
#     DrawManager 的区块构建/卸载/软缓存全部沿用现成实现
#     （必须是非 preview 实例，原因见 spawn_robot 里的注释）
#   - 位置/朝向的唯一权威是 SWRobotEntity，draw_item 只是跟着它刷
# ==========================================================================

#新建脚本的类名不在 headless 的全局类缓存里，跨文件一律 preload
const ROBOT_ENTITY := preload("res://entity/sw_robot_entity.gd")
const ROBOT_DEFINE: SWBuildDefine = preload("res://res/机器人.tres")
#箱子：只有一个占格实体，不需要电路定义（图集帧与机器人同帧占位，换图只改 .tres 里的 region）
const BOX_DEFINE: SWBuildDefine = preload("res://res/箱子.tres")
#数据链物品：WS2812 灯珠（显示 8 色 + 一根数据线）与主控 MCU（data_out 往右送）
#图集帧：led = (896,128)、mcu = (768,256)，两张都是本次新画进图集的空帧
const LED_DEFINE: SWBuildDefine = preload("res://res/led.tres")
const MCU_DEFINE: SWBuildDefine = preload("res://res/mcu.tres")
#电路输出名 -> 动作（事件接口表；可手动加名字）
const ACTIONS := preload("res://entity/sw_robot_actions.gd")
const CIR_MANAGER := preload("res://circuit/sw_circuit_manager.gd")
#位平面批量求值（上万台一个 bit 一台，见 circuit/sim/sw_bit_batch.gd）
const BIT_GROUP := preload("res://circuit/sim/sw_bit_batch_group.gd")
#机器人场景剪贴板编解码（独立 marker + scene 标识，与电路剪贴板互不认账）
const ROBOT_CLIP := preload("res://entity/sw_robot_clipboard.gd")

#实体种类
const KIND_ROBOT: String = "robot"
const KIND_BOX: String = "box"
#数据链物品：不推进位置、不进机器人动作表，每拍只跑自己的电路（见「数据链物品」region）
const KIND_LED: String = "led"
const KIND_MCU: String = "mcu"

#检测用的 8 方向绝对下标（顺时针，0 北、2 东、4 南、6 西）：
#偶数下标与 SWDefine.SW_Dir 同序（dir*2），斜向是新增的。
#方向码就是这里的下标，**与机器人朝向无关**（检测的是绝对方位）
const DIR8_VECS: Array[Vector2i] = [
	Vector2i(0, -1), Vector2i(1, -1), Vector2i(1, 0), Vector2i(1, 1),
	Vector2i(0, 1), Vector2i(-1, 1), Vector2i(-1, 0), Vector2i(-1, -1),
]

#机器人的 4 个正向（与 SWDefine.dir_to_vec 同序：0 上 1 右 2 下 3 左）。
#为什么不直接调 SWDefine.dir_to_vec：那是 static func + match，每次调用要压栈、
#走一遍分支；而 move_entity 一拍要算上万次目标格（原实现还算了两遍，
#step_forward 内部又调一次 next_cell），改成数组下标取只需一次边界检查
const DIR4_VECS: Array[Vector2i] = [
	Vector2i(0, -1), Vector2i(1, 0), Vector2i(0, 1), Vector2i(-1, 0),
]

#机器人场景状态（摆位/朝向/绑定电路）：去电路场景改完电路回来靠它恢复。
#全局单份：不管有没有读过存档都能存一份，与存档名解耦。
#
#为什么名字不叫 STATE_PATH 而由 state_path() 动态算：
#  历史上这里是 const STATE_PATH = "user://saves/_robot_scene.json"，而 save_state()
#  把默认参数写成 STATE_PATH，于是**默认参数在编译期就被固化成玩家真实存档路径**，
#  测试里设的 DSH_TEST_SAVE_DIR 对它完全无效（SWTestEnv 拼的是一份，系统默认读的是
#  另一份）。后果是跑测试会读进玩家的 126 台实体、写回时又把玩家存档覆盖掉。
#  现在统一走 state_file_name()/state_path()，保存根由 SWSaveManager 决定，
#  测试与正式运行走同一套规则。
const STATE_FILE_NAME: String = "_robot_scene.json"

#某个机器人被单击选中（展示电路绑定面板）
signal entity_selected(entity)
#取消选中（点空地 / 选中的那台被删掉）：面板该跟着收起来
signal selection_cleared()
#框选出来的多选集合变了（含框选结束后只剩一台 / 被减空）：HUD 批量绑定面板跟着刷新
signal selection_multi_changed(entities: Array)
#实体集合发生了变化（增删）
signal entities_changed()

# 超过这个台数后，新放下的实体默认不落时序样本。
# 时序图一次只看一台，几千台时每台每半拍 append + 算位图的代价（实测 34us/台）
# 会直接把帧预算吃光；HUD 观测到哪台就把那台的 trace_active 打开
const TRACE_FULL_LIMIT: int = 1

# 超过这个台数后，新绑电路的机器人改走**位平面批量求值**：
# 同一份 .swcir 的所有机器人共用一套网表，每台只占位平面里的 1 个 bit。
# 逐台 tick 实测 0.085ms/台/拍（已优化过），1 万台一拍照样要 850ms；
# 位平面 1 万实例一遍只要 4.6ms。
#
# 为什么从 128 降到 16：逐台路径每台每拍都要把整份电路求值一遍（实测 9.5us/台·拍），
# 而批量只把「组级 tick」摊给全组 —— 问题是「一份电路一次求值」要 41us，
# 与台数无关：16 台走批量是 2x41us/拍，逐台是 16x2x41us/拍，差 16 倍。
# 实测 16 台 7.6kHz：high 19.3ms -> 11.6ms，low 12.7ms -> 6.4ms，tick 32.5 -> 18.4ms。
#
# 为什么不更低（试过 2）：批量台的 e.bundle 指向共享模板（从不 tick），
# 台数一少就直接撞上「两台机器人必须各自持独立 runtime」这条契约（test_robot_runtime）。
# 16 是「两条用例都是单建 1~2 台」与「批量收益已充分」的交点。
# 语义等价性由 test_robot_batch_scene（128 台逐拍对拍）锁定。
# 代价：台数 >= 16 时 last_detect 不再逐拍刷新（生产无读者，要全表调 detect_around）
const BATCH_MIN: int = 16

# ===== 数据链物品（LED / 主控）的位平面批量 =====
# 机器人的那套位平面组（SWBitBatchGroup）绑死 detect_* / move / rotation 这套接口合同，
# 数据链物品的口是 clk / led_in / data_out / led_out_*，硬塞进去只会每台白跑一遍机器人逻辑。
# 所以单开一套：同一份 .swcir 绑给 >= BATCH_MIN_IO 台时，一台占一位，一次位运算算完所有台。
# 语义等价性由 test_io_batch_parity 逐拍对拍锁定（逐台 bundle vs 批量位）。
const IO_BATCH := preload("res://circuit/sim/sw_io_batch.gd")
const IO_SLOT := preload("res://circuit/sim/sw_io_slot.gd")
# 1 台起步：同一个文件只要有多台，就统一走批量。
# 为什么不再设门槛：批量组的相位末补算会 tick 整组，而逐台只 tick 自己，
# 两条路径在「用数据当时钟」的电路上会差半拍 —— 一部场景里两种模式混用就会出现
# 「绑了 3 台和绑了 5 台波形不一样」。统一走一条路径，行为与台数无关。
const BATCH_MIN_IO: int = 1
# 能关掉批量（排障/对拍用例要拿逐台结果当基准）
var io_batch_enabled: bool = true
# 按电路文件名缓存的数据链批量组
var _io_groups: Dictionary = {}

# ===== P1 自治段快进（默认关，灰度）=====
# 整组 IO 电路一次跳 K 拍（SWGroupFastForward），替代 K 个逐拍半拍循环。
# 只在「纯 IO、无机器人动作、无方向链、无 led_in 邻接耦合、各台输入冻结」的自治段生效；
# 任何一条不满足就返回 false，调用方原样走逐拍路径——默认关时行为与改造前完全一致。
# 耦合链（MCU→LED 每拍输入在变）不在本路径范围，需组合链快进（见计划文档 P2 扩展）。
const IO_FF := preload("res://circuit/sim/sw_group_fast_forward.gd")
var io_fast_forward_enabled: bool = false
# 少于这么多整拍不值得快进（prepare/校验本身有成本，靠跳 K 拍摊薄）
var io_ff_min_beats: int = 64
# 快进累计跳过的整拍数（性能面板/对拍用）
var perf_ff_beats: int = 0

# P2 扩展：耦合链周期快进（MCU→LED 链每拍输入在变，单组快进拒绝；整条链封闭同步
# 必入周期环，录环上快照后「前进 K 拍」=查表回填，O(状态字数) 与 K 无关 → 虚拟 100MHz）。
# 默认关灰度；引擎见 circuit/sim/sw_chain_period_ff.gd。
const CHAIN_FF := preload("res://circuit/sim/sw_chain_period_ff.gd")
var chain_ff_enabled: bool = false
var perf_chain_ff_jumped: int = 0
var chain_ff_last_virtual: int = 0   # 上次 try_chain_fast_forward 里虚拟跳的拍数（其余实跑）
var _chain_ff = null


# 耦合链周期快进是否已入环（入环后跳拍 O(状态字数)，节拍器据此放开单帧拍数上限）。
func chain_ff_in_cycle() -> bool:
	return chain_ff_enabled and _chain_ff != null and _chain_ff.period > 0


# P2 扩展·仿射矩阵幂快进（长移位/纹波链周期指数爆炸、周期检测不可行时的主场景虚拟高频）。
# 整链拍间映射是 GF(2) 仿射 → 增广矩阵快速幂直跳任意 K；常量位剪枝缩小状态维。
const AFFINE_FF := preload("res://circuit/sim/sw_affine_chain_ff.gd")
var affine_ff_enabled: bool = false
var perf_affine_ff_jumped: int = 0
var affine_ff_last_virtual: int = 0
var _affine_ff = null


func try_affine_fast_forward(n_beats: int) -> bool:
	if not affine_ff_enabled or n_beats <= 0:
		return false
	if _affine_ff == null:
		_affine_ff = AFFINE_FF.new()
		_affine_ff.sys = self
	if _affine_ff._last_gen != _dir_gen:
		_affine_ff.reset()
		_affine_ff._last_gen = _dir_gen
	var ok: bool = _affine_ff.advance(n_beats)
	if ok:
		perf_affine_ff_jumped = _affine_ff.perf_jumped
		affine_ff_last_virtual = _affine_ff.last_advance_jumped
	else:
		affine_ff_last_virtual = 0
	return ok


func affine_ff_ready() -> bool:
	return affine_ff_enabled and _affine_ff != null and _affine_ff._ready


# 任一「整段虚拟跳」引擎已就绪（周期环入环 / 仿射矩阵已提取）→ 单帧拍数上限可放开。
func ff_big_jump_ready() -> bool:
	return chain_ff_in_cycle() or affine_ff_ready()

# 整拍原生快路径的启用情况：每个电路文件只报一次（成功/失败都报）。
# 高 clk 掉帧排查第一步就看这一行：enabled=false 时 reason 会说是哪一步拒的
var _beat_logged: Dictionary = {}
# 有「绑定关系变过、还没扫过迁移」的标记：绑定/解绑后置 true，
# step_beat_high 扫一次就置回 false。这样平时一拍不多花时间
var _batch_migrate_pending: bool = false

# 实体渲染代理
var entity_manager: SWBuildManager = null
# 一拍多长（SWRobotTick 每帧写进来）。<=0 表示不知道，用视觉层默认动画时长。
# 滑行/转向动画都会被压到「一拍之内」（见 _anim_dur）：拍间隔比动画短时，
# 每拍重起一次动画 = 视觉永远追不上数据，高 clk 下画面上这台就不在它真实的格子上，
# 看上去像「根本没沿轨道走」。
var beat_period_sec: float = 0.0
# 视觉层的默认动画时长（与 SWEntityVisual.MOVE_SEC / ROTATE_SEC 保持一致）
const MOVE_ANIM_SEC: float = 0.16
const ROTATE_ANIM_SEC: float = 0.20
# 视觉层直连句柄（attach_view 时从图层取到）。
# 为什么不每次都走 view.start_visual_move：图层那层只做转发 + 一次 _ensure_visual
# 有效性判断，一拍上万次就是两万次多余调用。这里只保存引用，用前判一次有效性
var _visual = null
# 是否正在批量执行本拍动作（step_beat_low 的循环内）。
# 循环里每台只往视觉层**登个号**，末尾一次提交；直接从外面调 move_entity /
# rotate_entity（面板 / 测试 / 推箱）不在批量里，每次当场提交，
# 保证「调用返回就能看到动画在跑」
var _in_beat_low: bool = false
# 本拍攒下的滑动登记：行号 + 终点 xy 交错。
# 为什么不逐台调视觉层的 start_move：一台一次跨对象调用 + Vector2 构造，
# 上万台就多 15~30ms/拍；攒好后直接转给批处理（PackedArray 传参零复制）
var _mv_rows := PackedInt32Array()
var _mv_xy := PackedFloat32Array()
# 批量推进深度（>0 = 节拍器正在一帧里连跑多拍）。
# 批内动作照常改数据（位置/朝向/占格表/箱子）——下一拍的检测输入读的就是它，
# 一点不能省；但**不**往视觉层逐格登记：一帧走过 5 格，中间 4 格根本没有显示机会，
# 逐格起滑只会被最后一格覆盖，再叠上每拍一次 flush_render，看着就像「机器人
# 跳过中间指令」。批末按最终格一次落位（见 _flush_batch_visual）。
var _tick_batch: int = 0
# 本批动过 / 转过的台（同一台多拍只记一次）
var _batch_ents: Array = []
var _batch_gen: int = 0        # 本批代号，替代 _batch_seen 的逐台 Dictionary 哈希
# ===== 低相位动作执行整批下沉（GDExtension）=====
# 每拍把要动的台打包（uid / 位置 / 朝向 / 动作位图），一次 C++ 调用完成
# 掩码解码 + 目标格计算 + 占格查询 + 推箱搬移。C++ 持有**权威占格镜像**
# （SWBeatAct），动作路径直接改它；非动作路径（放/删实体）走 _occ_mark 增量同步。
# 没有扩展（或对拍需要）时 force_gdscript_act=true，完全回到逐台 GDScript 执行。
const ACT_ROTATED: int = 1   # 本拍转过（out_dir 有效）
const ACT_MOVED: int = 2     # 本拍真的前进了一格（out_pos 有效，推箱也算）
const ACT_ACTED: int = 4     # 执行了动作（时序图 acted 轨）
const ACT_PUSHED: int = 8    # 本拍推动了箱子（push_* 里有对应事件）
var _beat_act = null
var force_gdscript_act: bool = false
var act_hits: int = 0            # 走原生整批执行的低相位次数（对拍/探针用）
var _next_uid: int = 1
var _uid_map: Dictionary = {}    # uid -> 实体（只有推箱结果需要反查）
var _act_pack_uids := PackedInt64Array()
var _act_pack_pos := PackedInt64Array()
var _act_pack_dirs := PackedByteArray()
var _act_pack_masks := PackedInt32Array()

# ===== 逐台检测码批量下沉（GDExtension，可选）=====
# 每拍把「位置/朝向/组号/bit」打包成平面，一次 C++ 调用完成占格表查询与码组装，
# 结果直接写进各组的 _codes。没有扩展（或对拍需要）时 force_gdscript_detect=true，
# 完全回到下面的 GDScript 内联检测。
# 占格镜像与动作路径共用同一份（SWBeatAct），这里不再自己维护一份。
var _beat_detect = null
# 实测（8kHz 真实场景 / 200 拍定拍基准）：C++ 批量检测比 GDScript 内联检测
# 慢约 12us/拍 —— GDScript 的 Dictionary.get 本身很快，打包实体数据 + 跨语言
# 调用的固定开销反而盖过收益。默认走内联；台数再上一个量级时可打开对比。
var use_native_detect: bool = false
var force_gdscript_detect: bool = false
var _det_pos := PackedInt64Array()
var _det_dirs := PackedByteArray()
var _det_bits := PackedInt32Array()
var _det_gids := PackedInt32Array()
var _det_offsets := PackedInt64Array()   # 8 个 DIR8_VECS * GRID_SIZE，打包成 int64
var _det_sizes := PackedInt32Array()     # 每组 _codes 长度
var _det_masks: Array = []               # 每组方向位图
# 占格表镜像的增量同步：格子 key(x<<32|y) -> (uid << 1) | is_box
# （0 删除该格；-1 清空整表）。只有**非动作路径**（放置/删除/清场）会写这里；
# 动作造成的搬移由 C++ 在 apply 内部直接改镜像，不产生增量。
var _occ_dirty_keys := PackedInt64Array()
var _occ_dirty_vals := PackedInt64Array()
var _occ_needs_full: bool = true         # 原生镜像缺席期间的变更，恢复后全量重灌

#region 掉帧定位埋点
# 一帧 133 拍时「物理步为什么超预算」只能靠分段数据回答：
#   high  = 上升沿（检测码 + 电路求值 + 动作位图）
#   low   = 下降沿（执行动作：移动/转向/推箱）
#   flush = 批末落位（视觉层落位 + flush_render 重建区块）
# 由 SWRobotTick 每 PERF_LOG_FRAMES 帧读一次并清零；不打日志时只是几次 get_ticks_usec
var perf_high_us: int = 0
var perf_low_us: int = 0
var perf_flush_us: int = 0
# TEMP hz probe counters (remove after investigation)
var perf_h_dir_us: int = 0
var perf_h_ents_us: int = 0
var perf_h_grp_us: int = 0
var perf_h_tail_us: int = 0
var perf_l_act_us: int = 0
var perf_l_n_act: int = 0
# TEMP low 相位分段：io=_step_io_low；vis=帧末视觉提交（含 runner poll / 刷色 / flush_visual）
var perf_l_io_us: int = 0
var perf_l_vis_us: int = 0
# 这几帧里累计提交了多少个脏区块。高 clk 下这个数一大（每帧上百）
# 就说明动作没被动画层接管、每拍都在重建烘焙区块——那就是几十毫秒级的开销
var perf_dirty_chunks: int = 0
# 这三段一共走了多少拍 / 多少帧（换算「us/台/拍」用）
var perf_beats: int = 0
#endregion

var _entities: Array = []
# 实体 -> _entities 下标：删除时 O(1) 定位。早先 remove_entity 用 find + remove_at，
# 批量剪切上万台是 O(N²)（每次删都要扫全表 + 搬后半段）
var _ent_idx: Dictionary = {}
# 只含「绑了电路」的实体：高相位热循环遍历它，不再每拍扫全部实体
# （场景里上千台箱子 / 建筑不跑节拍，逐台读 e.bundle 实测占高相位一大半）
var _beat_ents: Array = []
# 与 _beat_ents / _io_ents / _dir_ents 同步的集合镜像：O(1) 查重。
# 早先绑电路用 Array.has 查重，上万台读档/粘贴时是 O(N²)（实测占 22% 的粘贴时间）
var _beat_set: Dictionary = {}
var _io_set: Dictionary = {}
var _dir_set: Dictionary = {}
# 有方向接口（output_<dir>_<n> / input_<dir>_<n>）的实体：每拍要把它们的输出写给邻格。
# 单独一张表：绝大多数机器人只有 move/detect_* 这些系统口，不该每拍都过一遍方向判断
var _dir_ents: Array = []
# 占格表代次：加/删/移动实体就 +1，每台方向链的「邻居」缓存按它校验
var _dir_gen: int = 0
# P3 事件化：方向链整组输出签名缓存（io_batch 组 -> {gen, hi, lo}）。
# 同一相位里整组输出字与上次完全相同、且占格代次没变（无加删/移动/换绑）→
# 该组所有方向口必然「值==上次推的值」，整组跳过逐口读写。默认关（灰度），
# 与逐拍路径逐位等价（见 test_dir_event_driven）。
var _dir_grp_cache: Dictionary = {}
var dir_event_driven_enabled: bool = false
# 排障/验收：本窗口因「整组输出未变」跳过的方向口台次
var perf_dir_skipped: int = 0
# P3 剩余：IO 刷色事件化。整组 LED 颜色输出字与上次完全相同、且占格代次没变 →
# 该组所有 LED 颜色必然不变（_refresh_led_color 内部本就 idx==led_color 早退），
# 整组跳过逐台 3 名掩码读。默认关（灰度），与逐拍路径逐位等价（见 test_io_refresh_event）。
# 只跳刷色，data_out 仍逐台读（p3 推右邻要用，且只 1 名掩码，便宜）。
var _io_refresh_cache: Dictionary = {}
var io_refresh_event_driven_enabled: bool = false
var perf_io_refresh_skipped: int = 0
# P4：IO 组级原生位平面胶水（SWIoBatchGlue，C++）。把 SWIoBatch.tick 的多子电路整拍 +
# 级联/环收敛收进一次跨语言调用（九张平面只 detach 一次，收敛 memcmp 裸指针）。
# 默认关（灰度），与 GDScript 逐子电路 tick 逐位等价（见 test_io_native_glue）。
var io_native_glue_enabled: bool = false
# P5：原生整拍记账（SWIoBatchGlue.tick_beat，C++）。把 _step_io_ents 的 p1「逐台写 clk:
# 组求值」+ p2「读 data_out / led_out×3」以及 _step_io_low 的「clk=0 + 求值」收成
#「每组一次跨语言调用」：126 台从 252 次 set_input + 126 次字典查退成 2 次调用。
# 默认关（灰度），与逐台路径逐位等价（见 test_io_beat_native）。
# 前提：全部 io 台都是批量台（任一不是就整拍回退逐台，绝不混跑）；p3 推 led_in
# 仍留 GDScript（要跨组读左邻本拍 data_out、且必须等所有组算完才能推）。
var io_beat_native_enabled: bool = false
var _io_beat_gen: int = -1         # 建台→组表时的占格代次（_dir_gen 变 → 重建）
var _io_beat_groups: Array = []    # [{g, ents, bits, leds, leds_zero}]，每批量组一项（只含非退役组）
var _io_beat_all_batch: bool = true  # 组表可用（组都 beat_ready；退役组不影响此判定）
# P7 退役组：分屏「选中物品修改电路」会把被接管台的 bundle 换成右侧活电路适配器
# （sw_live_bundle），它不能留在批量表里；但**不能只摘它一台**：批量组共享一整张
# 位平面（SWIoBatch.buf），子线程在跑组 tick 时主线程写同一张平面必然冲突。所以整组
# 退出 P7，由主线程每相位自己跑（组 tick 与逐台路径同源）。场景里同文件的台通常就是
# 一条链/一片逻辑，退役一组的代价远小于全场景回退逐台。
# 空 = 没有退役组（普通场景，零开销）。
var _io_beat_solo: Array = []            # 主线程集：退役组的全部台 + 无批量槽的散台
var _io_beat_solo_set: Dictionary = {}   # 同上（O(1) 判定用）
var _io_beat_solo_grps: Dictionary = {}  # 退役组（io_batch → true）
var perf_io_beat_native: int = 0   # 诊断：本窗口走原生整拍的组次
# P6：整拍 + 实体镜像（SWBeatGlue，C++）。把一相位的六件事收成**一次**跨语言调用：
# 写 clk → 逐组求值 → 读输出 → 方向链推送 → p3 推格 → 脏组回算。
# P5 为止每相位仍是 3~4 次调用 + 3 次平面搬运，且方向链写回 / p3 / 脏台补算都要回到
# GDScript 摸实体字段；本开关把「台→组/位号、名字→平面段、左邻、方向链收发段、
# _lvl 语义镜像、sent」全搬进 C++，GDScript 只按返回值做字段回写 + 刷色 + 样本。
# 默认关（灰度）。前提与 P5 相同：全部 io 台 + 全部方向 link 收发方都是批量台，
# 且方向 link 不写 led_in（否则求值次数会与逐台路径不同）。见 test_beat_full。
var io_beat_full_enabled: bool = false
var _io_full = null              # SWBeatGlue 实例
# 两段式建表：静态半（组/子电路/台→位号/名字→平面段/_lvl 初值）只在「实体集合代次」变时
# 搬一次；动态半（方向链收发段 + p3 左邻）随 _dir_gen 重算。
# 为什么必须拆：整表实建 1586 µs（126 台），而 _dir_gen 在移动/推箱时也递增 —— 不拆的话
# 机器人每走一格就重建一次整表（每拍白烧 1.6 ms），省下的记账成本全还回去。
var _io_full_ent_gen: int = 0      # 实体集合代次：换绑电路 / 增删实体 +1（移动不 +1）
var _io_full_static_gen: int = -1  # 搬静态半时的实体集合代次（失败结论也按这个缓存）
var _io_full_static_ok: bool = false
var _io_full_static: Array = []    # setup 前 8 项 [glues,gsub,subw,ent_group,ent_bit,ent_led,noff,npair]
var _io_full_ent_index: Dictionary = {}          # 实体 instance_id → 台号（动态半解析 link 用）
var _io_full_ent_group: PackedInt32Array = PackedInt32Array()  # 台 → 组（动态半算子电路基底）
var _io_full_gsub: PackedInt32Array = PackedInt32Array()       # 每组子电路起点（同上）
var _io_full_dir_gen: int = -1     # 建动态半时的 _dir_gen（方向链/左邻变了才重算）
var _io_full_gens: PackedInt32Array = PackedInt32Array()  # 每组 gen（组扩容也要重建静态半）
var _io_full_ok: bool = false    # 本 (静态代次, _dir_gen) 是否成功建表（失败结论也缓存）
var _io_full_links: Array = []   # 动态半缓存（后台生成路径用，独立于 P6 的 _io_full_ok）
var _io_full_tables_gen: int = -1  # 算动态半缓存时的 _dir_gen
var _io_full_tables_ok: bool = false
var _io_full_ents: Array = []    # 台号 → 实体（与 C++ 表同序）
var _io_full_groups: Array = []  # 组（与 C++ 表同序），取其 batches 搬平面
var _io_full_words: PackedInt32Array = PackedInt32Array()  # 每子电路字数（校验/缓冲用）
var _io_full_phase_done: bool = false  # 本相位已由整拍做完（dir/flush 不再补）
var _io_full_was_on: bool = false      # 上一相位走的整拍（切回逐台时要回灌 _lvl）
# P7：后台 runner（SWBeatRunner，C++）。数据链整条链搬进子线程**一直跑**，主线程每帧只
# poll 一次快照（颜色 / data_out / _lvl 差额 / 脏台），不再逐台写 clk、读输出、推格。
# 与 P6 的关系：P6 是「主线程每相位一次跨语言调用」，P7 把这份调用整体挪到子线程，
# 主线程连每相位一次都不用出了；P6/P5/逐台路径全部保留作回退。
# 时钟语义：runner 自己发 clk（半拍 = io_runner_half_us），不再跟着机器人节拍 ——
# 这正是「电路在子线程一直跑」的含义；机器人动作电路仍走主线程节拍，两条链互不等待。
var io_beat_runner_enabled: bool = false
# 时序观测模式（HUD 打开时序面板且有观测对象）：数据链从后台 runner 交回主线程逐拍推进。
# 为什么必须停 runner：观测要求「一拍两相各落一条真实样本」，runner 只能给帧快照，
# 跑得比帧快的拍会被折叠成一条 —— 这正是「时序图变量不跟着电路变」的根因之一。
var observe_hold: bool = false
var io_runner_half_us: int = 20000   # 半拍时长（微秒），节拍器每帧按设定拍长同步
var _io_runner = null                # SWBeatRunner 实例
var _io_runner_on: bool = false      # runner 已接管（平面所有权在它手上）
var _io_runner_sync_mode: bool = false  # 只建表不启线程（测试用 step_sync 逐拍推）
var _io_runner_beat: int = 0         # 上次 poll 应用到的拍号（算 beat_ticks 差额）
# runner 实测拍率（Hz，0.25s 窗口）：面板「实际刷新率」读它。
# 为什么要它：P7 之后数据链不跟主线程节拍跑了，节拍器统计的是「调度拍率」——
# 滑条拉到 100MHz 它也报 100MHz，但 runner 的实际拍速受求值成本/等待粒度限制。
# 面板必须显示 runner 真跑掉的拍数，否则就是骗人。0 = runner 未接管（面板回退节拍器口径）。
var io_runner_actual_hz: float = 0.0
# 平面新鲜度（按需交还）：runner 每前进一拍置 true，下次有人真读平面时先 ensure 交还。
# 为什么不再每帧 dump：dump 是 32×9 张平面拷贝（poll 里最贵的一步），而且每帧都要
# 与 runner 的相位锁同步一次。平面只有面板/分屏/时序补样本/存档才读，平时不需要最新。
var _io_planes_stale: bool = false
var _io_runner_hz_beats: int = 0     # 当前窗口内 runner 推进的拍数
var _io_runner_hz_t0: int = 0        # 窗口起点（µs，0 = 未开窗）
var _io_runner_ent_gen: int = -1     # 建表时的实体集合代次（变了要停表重建）
var _io_runner_fail_gen: int = -1    # 建表失败的实体集合代次（同代次不重试，防每帧空转）
var perf_io_runner_us: int = 0       # 诊断：帧末快照应用耗时
# 诊断：poll 内部四段（µs）—— _lvl 差分回灌 / 颜色（native 填充或逐台）/
# data_out 差分 / poll 本体（C++ 差分 + 数组构建 + 跨语言编组）。
# 用来定位 runner_ms 里还剩多少固定记账开销。
var perf_io_runner_lvl_us: int = 0
var perf_io_runner_col_us: int = 0
var perf_io_runner_dout_us: int = 0
var perf_io_runner_poll_us: int = 0
# P7 后台生成（放置后先停跑，子线程建 glue/runner，生成完再统一起步）：
#   放置 → 帧末把「建表结果 + 平面」交给生成线程 → 下一帧轮询，生成完才 start。
#   生成期间又放置：代次 +1 作废旧任务（旧结果到达后按代次丢弃），主线程从不等线程。
#   生成期间 IO 台整体暂停（既不跑旧表、也不触发 P6 同步重建），这正是
#   「生成完毕以后再开始运行」；取消只是逻辑作废，旧任务最多白做一次（µs~ms 级）。
var _io_runner_compiling: bool = false  # 后台生成中（IO 台暂停，等生成完再跑）
var _io_build_thread: Thread = null     # 生成线程（懒建，常驻复用）
var _io_build_mutex: Mutex = null
var _io_build_sem: Semaphore = null
var _io_build_quit: bool = false
var _io_build_gen: int = 0              # 任务代次：提交/取消都 +1，旧代次结果作废
var _io_build_job: Array = []           # 待做 [gen, glue, runner, tables, planes, steadies]
var _io_build_done: Array = []          # 完成 [gen, ok, glue, runner]
# 名字段 6 条的固定序（与 SWBeatGlue 的 noff/k 编号、SWIoBatch.BEAT_NAMES 同源）：
# 0=clk(输入) 1=data_out(输出) 2..4=led_out_0..2(输出) 5=led_in(输入)
var _io_full_names: Array = ["clk", ACTIONS.DATA_OUT_NAME, ACTIONS.LED_OUT_NAMES[0],
		ACTIONS.LED_OUT_NAMES[1], ACTIONS.LED_OUT_NAMES[2], ACTIONS.LED_IN_NAME]
var perf_io_full_us: int = 0     # 诊断：整拍调用（含平面进出）耗时
# P7 颜色上 GPU：台号 → LED 颜色纹理槽（-1 = 非 LED / 无槽）+ 调色板字节。
# 帧末 poll 只调一次 C++（dump_led_rgba）全量填 RGBA 缓冲，主线程零逐台
# getLedColorSlot/set_pixel（旧路径每帧逐台查组件 + 写 texel，是 poll 第二大项）。
# 槽号由组件懒分配：建表时主动触发 alloc（组件自己按 slot_gen 缓存）。
var _io_led_slots: PackedInt32Array = PackedInt32Array()
var _io_led_slots_ok: bool = false    # 本 (runner 实体代次, slot_gen) 下映射可用（失败也缓存，防空转）
var _io_led_slots_ent_gen: int = -1   # 建表时的 _io_runner_ent_gen（runner 表序的代次）
var _io_led_slots_gen: int = -1       # 建表时的 SWLedColorTexture.slot_gen（清场/读档重置会变）
var _io_led_palette: PackedByteArray = PackedByteArray()  # 颜色下标 → RGBA 字节（8 色 × 4）
# 电平观测者掩码（runner 线程模式）：只有 trace_active 台每帧回灌 _lvl，其余台
# 读取时用 io_lvl_ensure_ent 从最新快照单台兜底 —— 万台场景逐个回灌是 poll 最大项
# （每拍 clk 翻转 × 台数 × 6 口字典写）。掩码在观测集合变化的下一帧 poll 前重建。
var _io_lvl_mask: PackedByteArray = PackedByteArray()
var _io_lvl_mask_dirty: bool = true
# 拍数基线：runner live 期间 beat_ticks 不再每帧逐台 += delta（万台场景 ~5ms/帧），
# 读点走 io_beat_of = base[idx] + _io_runner_beat 懒算；停表时一次性写回字段。
var _io_runner_beat_base: PackedInt64Array = PackedInt64Array()
# 方向链 SoA 原生化（SWDirLinkGlue，C++）：把 _step_dir_links 的「读发送方输出位 +
# 与上次推送值比对 + 收集变更」收进 C++ 持久 SoA（每 link 存 sender 字下标/位号/接收方 id
# + sent 缓存）。每相位只传一小撮发送方输出整字（#组×#名×字数），内循环纯整数抽位比对，
# 变更才回 GDScript 写回（io_slot.set_input + 标脏）。默认关（灰度），与逐 link GDScript
# 路径逐位等价（见 test_dir_native_glue）。仅批量 IO 收发双方都满足时启用，否则整段回退。
var dir_native_enabled: bool = false
var _dir_native_was_on: bool = false  # 上一相位是否走的原生路径（切回时清 sent 镜像）
var _dir_glue = null            # SWDirLinkGlue 实例（懒建）
var _dir_glue_gen: int = -1     # 建表时的占格代次（_dir_gen 变 → 重建）
var _dir_glue_ok: bool = false  # 本代次是否成功建表（含非批量 link → false 回退）
var _dir_link_meta: Array = []  # 每 link [receiver, in_name, sent_arr, idx, sender, io_slot]
var _dir_sender_keys: Array = []  # 每发送方键 [io_batch, out_name, base_word_idx, word_count]
var _dir_words: PackedInt64Array = PackedInt64Array()  # 发送方整字收集缓冲（复用，免每相位分配）
var perf_dir_native_changes: int = 0  # 诊断：原生扫描本窗口收集的变更 link 数
# 诊断：原生方向链三段耗时（µs，仅 io_perf_split 开时计）
var perf_dir_collect_us: int = 0
var perf_dir_scan_us: int = 0
var perf_dir_write_us: int = 0
# 共享 int 连线轮询（GDScript，灰度）：放置期把每条链的 N 个口解析成一组并打包进一个 int，
# 每相位用 cur/last 两个 int 轮询——整链未变（cur==last 且邻居未换）就一次比对跳过全部 N 口，
# 变了才按 cur^last 的变更位写接收方。与逐 link 路径逐位等价（见 test_dir_wire）。默认关。
# 与 dir_native 互斥：两者同开时 native 优先（C++ 更快）；本旗标是纯 GDScript 的等价替代。
var dir_wire_enabled: bool = false
var perf_dir_wire_skipped: int = 0  # 诊断：本窗口因「整链 cur==last」跳过的链次
# 放置期解析接线 + 紧 gather（GDScript，灰度）：把方向链「逐 link 字典解析 + 每写分配 sent 数组
# + 每相位建 5 条平行 Array」换成放置期一次性解析好的扁平 link 表（发送方/接收方的平面基底、
# 字下标、位号、掩码全部预解析），每相位两阶段（先读全部发送方输出位 → 再统一写变更位）直接
# 对批量组 buf 做整数位运算，sent 用扁平 PackedInt32Array（零分配）。保留「先读完再统一写」的
# 一拍纹波语义 + 复用 _flush_io_dirty 补算，与逐 link 路径逐位等价（见 test_dir_gather）。默认关。
# 优先级 native → gather → wire → 逐 link；仅收发双方都是批量 IO 时启用，否则整段回退。
var dir_gather_enabled: bool = true
var perf_dir_gather_links: int = 0  # 诊断：本窗口 gather 实际写回并标脏的变更 link 数
var _g_built: bool = false
var _g_gen: int = -1               # 建表时的占格代次（_dir_gen 变 → 重建）
var _g_ok: bool = false            # 本代次是否全批量 IO（含非批量 link → false 回退）
var _g_grp_gens: Dictionary = {}   # 组 → 建表时 gen（扩容重排平面 → 重建）
var _g_src_grp: Array = []         # 每 link 发送方批量组（SWIoBatch）
var _g_src_fl: Array = []          # 发送方输出平面基底 PackedInt32Array
var _g_src_wi: Array = []          # 发送方字下标 bit>>6
var _g_src_sh: Array = []          # 发送方位号 bit&63
var _g_dst_grp: Array = []         # 接收方批量组
var _g_dst_slot: Array = []        # 接收方 SWIoSlot（维护 _lvl 影子）
var _g_dst_fl: Array = []          # 接收方输入平面基底
var _g_dst_wi: Array = []
var _g_dst_m: Array = []           # 接收方掩码 1<<(bit&63)
var _g_dst_im: Array = []          # ~掩码
var _g_dst_name: Array = []        # 接收方输入口名（_lvl 影子键）
var _g_dst_ent: Array = []         # 接收方实体（标脏用）
var _g_oid: Array = []             # 发送方实体 id（邻居换 → 全位重推）
var _g_sent_val: PackedInt32Array = PackedInt32Array()  # 上次推值（-1 首推必写）
var _g_sent_oid: PackedInt64Array = PackedInt64Array()  # 上次推给的邻居 id（0 首推必写）
var _g_cur: PackedInt32Array = PackedInt32Array()       # 阶段一读取缓冲
# LED 刷色移到渲染帧（灰度）：每拍/每相位不再读 3 位颜色刷 tint，改在 _flush_visual（帧末视觉
# 提交）时从批量组输出字取当前色统一刷一次。高 clk 下一帧多拍只刷一次色（省 p2 的逐台掩码读）。
# led_color 缓存只在渲染帧更新；面板/存档查询（io_state_of）改为查询时懒计算保可观测。
# 与逐拍刷色在「拍末+渲染帧后」逐位等价（见 test_color_render）。默认关。
var led_color_at_render_enabled: bool = true
var perf_led_color_render: int = 0  # 诊断：本窗口渲染帧刷色的 LED 台次
# LED 颜色槽代次（SWLedColorTexture.slot_gen）的上次观测值。
# 颜色纹理是**进程级共享**单例，而电路场景 load/clear 时会调 reset_slots() 把整张纹理
# 归零、槽号从 0 重新发（见 sw_build_layer_system.clear_all_builds）。分屏里两个场景同时活着，
# 那一次 reset 会把机器人场景已烘焙的 LED 实例（palId=旧槽号）指到别人的槽上 ——
# 实机表现就是「点 LED 修改电路再回来，机器人里所有灯珠一直黑」（灭色/别人的色）。
# 这里每帧只比一次整数，代次变了就把机器人这边的槽号重取、颜色重写、区块标脏重烘 palId。
var _led_slot_gen_seen: int = -1
# 级联 p2+p3 合并批量（灰度）：把「读输出/data_out」与「data_out 推右邻 led_in」合成一遍，
# 组掩码（输出 data_out / 输入 led_in）整组只读一次，逐台只做移位；led_in 现值走组输入平面
# 比对（批量台 bundle.input_level 读到的是共享模板 0，逐台比会每拍白写+白补算），真翻才写+标脏。
# 与两遍路径逐位等价（见 test_io_cascade_batch）。实测合并遍在 GDScript 下略慢于两遍
# （循环/分支开销 > 省下的字典查找），故默认关，仅留作可选路径。
var io_cascade_batch_enabled: bool = false
# P4 诊断：_step_io_ents 三遍分段耗时（io_perf_split=true 才计时，默认关零开销）。
# p1=写 clk+组求值，p2=读输出刷色/data_out，p3=data_out 推右邻 led_in。
var io_perf_split: bool = false
var perf_io_p1_us: int = 0
var perf_io_p2_us: int = 0
var perf_io_p3_us: int = 0
# P5 LOD：离屏脏区块延迟重建。仿真照常跑（耦合链状态不能剔），e.led_color / draw_item.tint
# 每拍照常更新；只把「视口外脏区块的重建」推迟到它进视野再做。脏标记保留不丢，进视野即补刷，
# 且 draw_manager 进视野本就用当前内容重铺 => 无回卷旧色风险。默认关（灰度）。
# view rect 由 on_view_rect_changed 捕获（世界像素；区块世界尺寸 = GRID_SIZE*CHUNK_SIZE）。
var lod_render_cull_enabled: bool = false
var _lod_view_rect: Rect2 = Rect2()
var _lod_view_valid: bool = false
var perf_chunks_culled: int = 0
# 数据链物品（LED / MCU）：同样只收「绑了电路」的，但走另一条每拍路径。
# 为什么不并进 _beat_ents：那条路径的每一步都是机器人口径（检测码、动作位图、位平面批量），
# 对 LED/MCU 全是无意义的开销；分开一个列表，机器人热循环里连一次 kind 判断都不用加
var _io_ents: Array = []
# 数据链台数按电路文件的增量计数（判 BATCH_MIN_IO 用）。
# _io_total 原来每台 bind 都全表扫 _io_ents（18432 台读档时是 O(N²)，
# 实测占 74% 的粘贴/读档时间），这里改 O(1) 记账。
# _io_counted_file 是「这台记在哪个文件上」的台账：set_bundle 先改 circuit_file
# 再回调 bundle_changed，回调里拿不到旧文件名，只能自己存。
var _io_file_counts: Dictionary = {}
var _io_counted_file: Dictionary = {}
# 本拍落了上升沿样本、等着在下降沿补低相位样本的 IO 物品。
# 只收 trace_active 的台：时序图一次只看一台，没被观测的台不采样
var _io_trace: Array = []
# 本相位输入被改写（数据链推格 / 方向口写进来）、等着统一补算的台。
# 早先是「写一个就当场 tick 一次」，一台一拍能算出十几次整表求值；
# 改成标脏 + 相位末统一刷一次，语义不变（本相位内可见），求值次数降到 4 次/拍以内
var _io_dirty: Array = []
# 本帧要重刷 tint 的 LED（颜色变了才进来），帧末随视觉刷一次，不到每拍每台上传
var _pending_tint: Array = []
var _beat_scan: int = 0        # 低频全表校验，防止某条路径漏通知
var force_full_scan: bool = false  # 排障/探针用：强制回到「遍历全部实体」的旧口径
#格子占用表：格子世界坐标 -> 实体
var _occupied: Dictionary = {}
#主选（单选与框选共用）：绑定面板的「当前电路」、时序图、光框都看它
var _selected = null
#框选出来的那批台（含主选）。单选点击=替换，Ctrl+拖=追加/移除。
#为什么用 Dictionary 而不是 Array：框选一次可能落几千台，Array.has 是线性的（平方级）
var _sel_set: Dictionary = {}
#框选拖拽状态：起点/当前点（世界坐标）、哪个键、是加还是减
var _box_active: bool = false
var _box_subtract: bool = false
var _box_button: int = MOUSE_BUTTON_LEFT
var _box_from: Vector2 = Vector2.ZERO
var _box_to: Vector2 = Vector2.ZERO
#允许框选的闸门：手持工具（机器人/箱子）时那一笔要拿去放置，不能变成框选。
#由场景根注入 Callable(hold_system, "is_hold_empty")；没注就是一直允许
var _box_gate: Callable = Callable()
#拖拽位移小于这个值（世界像素）就算单击：Ctrl+点一下应当还是点选那一台
const BOX_DRAG_MIN_PX: float = 4.0
#待刷新区块（一次操作里可能改多格，统一提交一次）
var _dirty_chunks: Dictionary[Vector2i, bool] = {}
#移动动画期间/之后由视觉层单独画的实体（已不在分区块表里）。
#这张表是唯一依据：撤下/挂回/删除都得先查它，否则会对同一个建筑删两次（delBuilds 会 assert）。
#⚠ 热路径上**不要**查这张表：一拍一万台都要先问一次「撤了吗」，对象键字典查
#加实例 id 约 600ns/次；实体自己带 render_detached 字段，这里只在撤下/挂回
#这类一次性操作里同步维护，供 is_detached / get_detached_count 这类查询用
var _detached: Dictionary = {}
#上升沿相位读到、等下降沿相位执行的输出：实体与「动作位图」两条**平行数组**（同下标一一对应）。
#一拍内两个相位分属两个时间点，中间必须有地方存「这一拍要做什么」。
#为什么不用 Array[String] 存名字：上千台时每拍要清/插上千项再逐个 has()，
#哈希与字符串比较完全不划算；位图一个 int 装下全部动作，执行时只查置位的位。
#半拍内被删的实体由 step_beat_low 的占格校验兜住（不需要在这里 erase）。
#⚠ 用带类型的 Array[SWRobotEntity]：逐台取出来的是已声明的类型，后面所有
# e.xxx 属性访问才能走成员偏移（Variant 的无类型变量每次都要运行时查属性，
# 低相位两个循环了上万次，实测差一倍）
var _act_ents: Array[SWRobotEntity] = []
var _act_masks := PackedInt32Array()
#批量求值组：电路文件名 -> SWBitBatchGroup（同一份网表只编译一次）
var _groups: Dictionary = {}
#本拍有实体的组（空组不白跑一遍求值）。
#用「组上一拍是否被扫到」的代号标记维护，不用字典：上万台每台一次字典写就是 15ms
var _active_groups: Array = []
var _beat_gen: int = 0
# 此刻正「进着电路界面」的那一台（分屏接管中的台）：别的台的状态下发都要绕开它，
# 因为这一刻它的状态在右屏活电路里，往它身上灌旧值会把玩家刚拨的开关覆盖掉。
# 只有一台在界面上，所以一个引用就够
var _live_entity = null

# 性能面板「打印电路输出」：开着时每拍把每台机器人的输入/输出/寄存器状态打到控制台。
# 默认关：每拍 4 行日志在正常游玩时只是噪声
var debug_print_circuit: bool = false

# 动作表的本地副本：ACTION_KIND_IDS / MOVE_MASK / ROT_MASK 都是 SWRobotActions 的静态变量，
# 跨脚本读一次要走运行时查找；低相位一拍要按位图逐位过表，缓存到成员后就是一次字段读
var _kind_ids: PackedInt32Array = PackedInt32Array()
var _mv_mask: int = 0
var _rt_mask: int = 0

func _init() -> void:
	system_name = &"core.layer.entity"
	run_order = SWDefine.ORDER_LAYER_BUILD
	#移动滑块与选中光框要逐帧推进（场景根 _process 会转调 system_manager.frame）
	receives_frame = true
	entity_manager = SWBuildManager.new()
	_kind_ids = ACTIONS.ACTION_KIND_IDS
	_mv_mask = ACTIONS.MOVE_MASK
	_rt_mask = ACTIONS.ROT_MASK
	# 原生路径都在构造时挂好：不要在节拍器的计时窗口里做一次性初始化，
	# 否则那一帧的尖峰会被自适应限速当成「每拍成本」并触发降频
	_init_act()
	_init_detector()

func frame(delta: float) -> void:
	#静态派发：基类 SWLayer 已经有空的 advance_visual，直接调就行。
	#以前用 has_method + call 逐帧反射，虽然一帧一次，但它把分支形状教给了编译器
	if view != null:
		view.advance_visual(delta)

#系统被注销（场景切换 / 管理器释放）：生成线程还在跑就 join。
#不用 NOTIFICATION_PREDELETE：析构期 self 的方法调用会拿到 null 实例（GDScript 限制）。
func _on_unregister(_manager) -> void:
	_io_build_stop()

func attach_view(v: SWLayer) -> void:
	super.attach_view(v)
	if v != null and v.has_method("attach_entity_manager"):
		v.call("attach_entity_manager", entity_manager)
	#视觉层直连：热路径（一拍上万次）直调它的 start_move，不再经图层转发
	_visual = v.get_visual() if v != null and v.has_method("get_visual") else null

func _get_view() -> SWLayer:
	return view


# P5：捕获视口矩形（世界像素），供 flush_render 剔除离屏脏区块。
# 由 SWEntityLayer.on_view_rect_changed → SWLayer.on_view_rect_changed 转发进来。
# 视口移动后，之前因离屏被推迟的脏区块若进视野，下一次 flush_render 会自然补刷。
func on_view_rect_changed(view_rect: Rect2, speed_vec: Vector2) -> void:
	_lod_view_rect = view_rect
	_lod_view_valid = true
	super.on_view_rect_changed(view_rect, speed_vec)
	#视口变了就兑现「离屏推迟的脏区块进视野自然补刷」：不能等下一次实体活动——
	#开局读档后若没有节拍活动（机器人没绑电路/停拍），推迟的脏区块会一直不上屏，
	#表现就是「重开游戏看不到摆的东西，缩放一下才出来」。
	flush_render()

#region 放置 / 删除
#手持层落子入口（与 SWBuildLayerSystem.on_hold_idle_builds 同签名，可直接连线）。
#builds 是手持模板（定的是「放的什么东西」）：按元件定义名分派机器人/箱子。
#positions 是锚点格（鼠标那一格），不是模板自己的格子：手持旋转会把模板的局部偏移
#buildAxisPos 挪走（旋转是绕模板原点转的），建筑层落子时是「锚点 + 模板偏移」一起用的
#（见 sw_build_layer_system 里 tmpl.buildAxisPos + grid_pos），这里也必须补上：
#不补的话转一次就整体偏一格、转几次偏几格，且预览里已经转好的朝向也丢了
func on_hold_idle_builds(builds: Array, positions: Array, _replace: bool = false) -> void:
	if positions.is_empty():
		return
	#剪贴板组落子（builds>1）：逐模板按「锚点 + 自身偏移」落，绑定电路按索引恢复
	#（_clip_circuits 与粘贴记录序逐条对齐；手持旋转只改 rot 不改序）。
	#单模板连刷走下面原路径：普通工具 _clip_circuits 为空，行为与改造前一致。
	if builds.size() > 1:
		for i in builds.size():
			var b = builds[i]
			if b == null or b.buildDefine == null:
				continue
			var off: Vector2i = b.buildAxisPos
			var dir: int = posmod(int(b.rotation), 4)
			var cir: String = _clip_circuits[i] if i < _clip_circuits.size() else ""
			for p in positions:
				var cell: Vector2i = SWCommon.GetGridPos(Vector2i(p) + off)
				var e = _spawn_kind(cell, _tool_kind([b]), dir)
				if e == null:
					continue
				#spawn_led/spawn_mcu 不收朝向参数：粘贴保真得在这里补回（数据链朝向有用）
				if e.is_io:
					e.dir = dir
				if cir != "":
					bind_circuit(e, cir)
		flush_render()
		return
	var kind: String = _tool_kind(builds)
	var tmpl = builds[0] if not builds.is_empty() else null
	var tmpl_off: Vector2i = Vector2i.ZERO
	var tmpl_dir: int = 0
	if tmpl != null and tmpl.buildDefine != null:
		tmpl_off = tmpl.buildAxisPos
		tmpl_dir = posmod(int(tmpl.rotation), 4)
	for p in positions:
		var cell: Vector2i = SWCommon.GetGridPos(Vector2i(p) + tmpl_off)
		var e = _spawn_kind(cell, kind, tmpl_dir)
		#单条记录的粘贴连刷：唯一那条绑定电路跟着模板走（空数组=普通工具，不绑）
		if e != null and _clip_circuits.size() == 1 and _clip_circuits[0] != "":
			bind_circuit(e, _clip_circuits[0])
	flush_render()

#按种类落一个实体（占格返回 null），组落子与单模板连刷共用
func _spawn_kind(cell: Vector2i, kind: String, dir: int):
	match kind:
		KIND_BOX: return spawn_box(cell)
		KIND_LED: return spawn_led(cell)
		KIND_MCU: return spawn_mcu(cell)
		_: return spawn_robot(cell, dir)

#手持放的是哪一类实体：按元件定义名分派（空手持/其它工具都按机器人处理，保持原行为）
func _tool_kind(builds: Array) -> String:
	if builds.is_empty():
		return KIND_ROBOT
	var tmpl = builds[0]
	if tmpl == null or tmpl.buildDefine == null:
		return KIND_ROBOT
	var nm: String = tmpl.buildDefine.buildName
	if nm == BOX_DEFINE.buildName:
		return KIND_BOX
	if nm == LED_DEFINE.buildName:
		return KIND_LED
	if nm == MCU_DEFINE.buildName:
		return KIND_MCU
	return KIND_ROBOT

#region 复制 / 粘贴（系统剪贴板，带场景标识）
#手持层引用：SWRobotScene._wire_entity_layer 注入（与 hold_idle_builds 信号同源）。
#复制/粘贴要把还原出的模板装进手持预览，复用电路场景那套手持手感。
var hold_system: SWHoldLayerSystem = null
#粘贴携带的绑定电路：与粘贴记录序（=手持模板序）逐条对齐。
#手持清空（hold_cleared）时清掉，防换回普通工具后残值误绑。
var _clip_circuits: Array[String] = []

#Ctrl+C：选中实体序列化成带 scene="robot" 标识的串写剪贴板，同时建手持预览（与电路复制同手感）
func copy_selection() -> bool:
	var ents: Array = get_selected_entities()
	if ents.is_empty():
		return false
	var center := _selection_center(ents)
	var text: String = ROBOT_CLIP.encode(ents, center)
	ROBOT_CLIP.write_clipboard(text)
	_install_clip_hold(ROBOT_CLIP.decode(text))
	clear_selection()
	return true

#Ctrl+X：剪切＝复制＋删除选中。与电路剪切同口径：先序列化写剪贴板再删源
#（encode 只读位置/朝向/绑定，删除后这些就没了）；删除走 remove_entity 统一入口
#（占格/批量槽/方向链/选区/视觉滑动都由它收尾），最后刷一次渲染。
func cut_selection() -> bool:
	var ents: Array = get_selected_entities()
	if ents.is_empty():
		return false
	var center := _selection_center(ents)
	var text: String = ROBOT_CLIP.encode(ents, center)
	ROBOT_CLIP.write_clipboard(text)
	_install_clip_hold(ROBOT_CLIP.decode(text))
	clear_selection()
	var removed := false
	for e in ents:
		if remove_entity(e):
			removed = true
	if removed:
		flush_render()
	return true

#Delete：一键删除选中（不写剪贴板、不建手持，与剪切的区别就在这）。
#与电路层 KEY_DELETE 同口径：不需要 Ctrl 修饰；空选区返回 false 不吃键。
func delete_selection() -> bool:
	var ents: Array = get_selected_entities()
	if ents.is_empty():
		return false
	clear_selection()
	var removed := false
	for e in ents:
		if remove_entity(e):
			removed = true
	if removed:
		flush_render()
	return true

#Ctrl+V：读剪贴板 → decode（电路场景的串 marker/scene 不符，解出 []）→ 手持预览，左键落子
func paste_clipboard() -> bool:
	var recs: Array = ROBOT_CLIP.decode(ROBOT_CLIP.read_clipboard())
	if recs.is_empty():
		return false
	_install_clip_hold(recs)
	return true

func _install_clip_hold(recs: Array) -> void:
	if hold_system == null:
		return
	var builds := ROBOT_CLIP.records_to_builds(recs)
	if builds.is_empty():
		return
	_clip_circuits = ROBOT_CLIP.circuits_of(recs)
	#模板已是相对偏移：center 传 ZERO，set_hold_builds 不再二次减中心
	hold_system.set_hold_builds(builds, Vector2i.ZERO)

#手持被清空（换工具 / 右键清 / ESC）：携带的绑定电路跟着丢
func _on_hold_cleared() -> void:
	_clip_circuits.clear()

#选中中心（格下标）：取平均四舍五入，与电路复制的中心口径一致
func _selection_center(ents: Array) -> Vector2i:
	var sum := Vector2i.ZERO
	for e in ents:
		sum += e.cell()
	var n: int = maxi(ents.size(), 1)
	return Vector2i(roundi(float(sum.x) / n), roundi(float(sum.y) / n))
#endregion

#手持层擦除入口（右键抹格）
func on_hold_remove_builds(positions: Array) -> void:
	var removed := false
	for p in positions:
		var cell: Vector2i = p
		if remove_robot_at(cell):
			removed = true
	if removed:
		flush_render()

#在某一格放一个机器人；这一格已经有实体就不放，返回 null
# set_bundle 的通知：热列表只增/减真正会跑节拍的台
#（数据链物品进 _io_ents，机器人进 _beat_ents，两条路径互不干扰）
func _on_bundle_changed(e, had: bool, has: bool) -> void:
	if has and not had:
		if e.is_io:
			if not _io_set.has(e):
				_io_ents.append(e)
				_io_set[e] = true
		elif not _beat_set.has(e):
			_beat_ents.append(e)
			_beat_set[e] = true
	elif had and not has:
		_io_ents.erase(e)
		_io_set.erase(e)
		_beat_ents.erase(e)
		_beat_set.erase(e)
	# 数据链台数台账：先摘旧账（绑过才记），再按新状态记账
	var old_f: String = str(_io_counted_file.get(e, ""))
	if old_f != "":
		_io_counted_file.erase(e)
		var left: int = int(_io_file_counts.get(old_f, 0)) - 1
		if left <= 0:
			_io_file_counts.erase(old_f)
		else:
			_io_file_counts[old_f] = left
	if has and e.is_io:
		var new_f: String = str(e.circuit_file)
		if new_f != "":
			_io_counted_file[e] = new_f
			_io_file_counts[new_f] = int(_io_file_counts.get(new_f, 0)) + 1
	# 方向口表在 set_bundle 里刚重建过，这里只维护「谁需要参与每拍的方向连接」
	if has and e.has_dir_io:
		if not _dir_set.has(e):
			_dir_ents.append(e)
			_dir_set[e] = true
	else:
		_dir_ents.erase(e)
		_dir_set.erase(e)
	# 换绑电路 → 方向口名字/对位变了：占格代次 +1，强制重建方向链缓存，
	# 同时作废 P3 的整组输出签名缓存（签名按代次校验）
	_dir_gen += 1
	# 实体集合变了（换绑/增删）：整拍静态半（台→组/位号、名字→平面段）要重搬
	_io_full_ent_gen += 1


# 全表校验（每 128 拍一次）：万一有路径绕过 set_bundle 也不会长期走偏
func _rebuild_beat_ents() -> void:
	_beat_ents.clear()
	_io_ents.clear()
	_dir_ents.clear()
	_beat_set.clear()
	_io_set.clear()
	_dir_set.clear()
	_io_file_counts.clear()
	_io_counted_file.clear()
	for e in _entities:
		if e == null or e.bundle == null:
			continue
		if e.is_io:
			_io_ents.append(e)
			_io_set[e] = true
			var f: String = str(e.circuit_file)
			if f != "":
				_io_counted_file[e] = f
				_io_file_counts[f] = int(_io_file_counts.get(f, 0)) + 1
		else:
			_beat_ents.append(e)
			_beat_set[e] = true
		if e.has_dir_io:
			_dir_ents.append(e)
			_dir_set[e] = true


func spawn_robot(world_pos: Vector2i, dir: int = 0):
	return _spawn_entity(world_pos, ROBOT_DEFINE, dir, KIND_ROBOT)

#在某一格放一个箱子（不跟节拍、不绑电路，只占格并可被机器人推动）
func spawn_box(world_pos: Vector2i):
	return _spawn_entity(world_pos, BOX_DEFINE, 0, KIND_BOX)

#在某一格放一个 LED（WS2812 灯珠）：绑电路后每拍按 led_out_0..2 显示 8 色，
#led_in 取左边邻居的 data_out，自己的 data_out 再往右转发（可级联）
func spawn_led(world_pos: Vector2i):
	return _spawn_entity(world_pos, LED_DEFINE, 0, KIND_LED)

#在某一格放一个主控 MCU：绑电路后每拍把电路的 data_out 电平送给右边邻居的 led_in
func spawn_mcu(world_pos: Vector2i):
	return _spawn_entity(world_pos, MCU_DEFINE, 0, KIND_MCU)

#机器人与箱子共用的建实体流程：实体才是位置/占格的权威，draw_item 只是跟着它刷
func _spawn_entity(world_pos: Vector2i, build_def: SWBuildDefine, dir: int, kind: String):
	var cell: Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	if _occupied.has(cell):
		return null
	# 实体集合要变：先让后台 runner 停表。它手上的平面尺寸/台序还是旧的，
	# 而位平面/求值表已经在扩容 —— 不暂停就会让子线程拿旧尺寸去写新表。
	_io_runner_pause()
	var e = ROBOT_ENTITY.new(cell, dir)
	e.bundle_changed = Callable(self, "_on_bundle_changed")
	e.kind = kind
	#前几十台保持采样（小场景波形历史完整），之后的默认关（HUD 观测时再开）。
	#数据链物品不落时序样本：时序面板只看机器人，它们每拍再多算一份位图是纯浪费
	e.trace_active = (not e.is_io) and _entities.size() < TRACE_FULL_LIMIT
	e.blocked_probe = Callable(self, "_cell_blocked")
	#第四个参数必须是 false：is_preview=true 的建筑会被
	#SWBuildComponentRenderable.getInstanceBlock 短路成空实例块（preview 只给 ByHold/HoldShadow
	#直写用），放进 ByContent 图层就一个实例都不生成，表现成「点了没反应 / 放不上去」。
	#机器人与箱子都不进任何电路控制列表，所以「非 preview」也不会参与求值/连网。
	var item: SWBuildItemDefine = SWDefine.SWBuildCreator(cell, build_def, int(e.dir), false)
	e.draw_item = item
	#LED 没绑电路时显示「灭」色：图集帧本身是中性白，颜色由颜色纹理（或兜底 tint）给
	if e.is_led:
		_apply_led_color(e, 0)
	if not entity_manager.addBuild(item):
		return null
	# 稳定 uid：C++ 占格镜像靠它在跨语言调用之间认人（推箱结果要反查箱子）
	e.uid = _next_uid
	_next_uid += 1
	_uid_map[e.uid] = e
	_ent_idx[e] = _entities.size()
	_entities.append(e)
	_occupied[cell] = e
	# 占格变了：方向链的「邻居」缓存整体作废（每台按代次自己重建）
	_dir_gen += 1
	_io_full_ent_gen += 1  # 整拍静态半的台序/位号也变了
	_occ_mark(cell, e)
	_dirty_chunks[SWCommon.GetChunkPos(cell)] = true
	entities_changed.emit()
	return e

func remove_robot_at(world_pos: Vector2i) -> bool:
	var cell: Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	var e = _occupied.get(cell, null)
	if e == null:
		return false
	return remove_entity(e)

func remove_entity(e) -> bool:
	if e == null:
		return false
	var idx: int = int(_ent_idx.get(e, -1))
	# 校验下标确实指向本台：swap-remove 后映射由下面统一维护，正常不会失配
	if idx < 0 or idx >= _entities.size() or _entities[idx] != e:
		return false
	# 实体集合要变：先让后台 runner 停表（同 _spawn_entity，防子线程拿旧表写新平面）
	_io_runner_pause()
	# swap-remove：把末位搬过来补洞，O(1)。顺序无业务含义（寻址全靠 _occupied/_uid_map）
	var tail = _entities[_entities.size() - 1]
	_entities[idx] = tail
	_ent_idx[tail] = idx
	_entities.pop_back()
	_ent_idx.erase(e)
	_beat_ents.erase(e)
	_beat_set.erase(e)
	_io_ents.erase(e)
	_io_set.erase(e)
	_dir_ents.erase(e)
	_dir_set.erase(e)
	# 数据链台数台账：删掉的台不再计入 BATCH_MIN_IO 的判定
	var gone_f: String = str(_io_counted_file.get(e, ""))
	if gone_f != "":
		_io_counted_file.erase(e)
		var left: int = int(_io_file_counts.get(gone_f, 0)) - 1
		if left <= 0:
			_io_file_counts.erase(gone_f)
		else:
			_io_file_counts[gone_f] = left
	_pending_tint.erase(e)
	#批量槽位清空：不回收位置（要搬动上万台的状态），只把那一个 bit 抹成 0
	_release_batch(e)
	#本拍还没走到下降沿相位：不需要在这里搓——step_beat_low 会按占格表校验，
	#已删实体（占格表里已不是它）直接跳过
	if _occupied.get(e.grid_pos, null) == e:
		_occupied.erase(e.grid_pos)
		_occ_mark(e.grid_pos, null)
		# 占格变了：方向链的邻居缓存整体作废
		_dir_gen += 1
		_io_full_ent_gen += 1  # 整拍静态半的台序也变了
	if e.uid > 0:
		_uid_map.erase(e.uid)
	e.alive = false
	#视觉层把还在滑的那条记录抹掉：否则滑完会去 attach 一个已删实体（把死建筑塞回区块表）
	_stop_visual(e)
	var item: SWBuildItemDefine = e.draw_item
	if item != null:
		var old_pos: Vector2i = item.buildAxisPos
		#动画期间已经撤下来了：不能在表里再删一次（delBuilds 删不到会 assert）
		if not _detached.erase(e):
			var arr: Array[SWBuildItemDefine] = [item]
			entity_manager.delBuilds(arr)
		e.render_detached = false
		e.draw_item = null
		_dirty_chunks[SWCommon.GetChunkPos(old_pos)] = true
		_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true
	#被删的这一台要从选区里摘掉：否则批量绑定会带着一个已经不在表里的实体。
	#主选被删就从剩下的里挑一台接着当主选，全没了才发 selection_cleared（面板收起）
	if _sel_set.erase(e) or _selected == e:
		if _selected == e:
			var rest: Array = _sel_set.keys()
			_selected = rest[0] if not rest.is_empty() else null
			if _selected != null:
				var v := _get_view()
				if v != null:
					v.set_visual_glow(_selected, true)
		if _sel_set.is_empty():
			selection_cleared.emit()
		else:
			selection_multi_changed.emit(get_selected_entities())
	entities_changed.emit()
	return true

#清空所有实体（场景切换/重开）
func clear_entities() -> void:
	# 先停后台 runner：它手上还拿着旧场景的平面与胶水，不等它停表就清场会读到半截状态
	if _io_runner_on:
		_io_runner_shutdown()
	# 清场 = 整个运行环境作废：生成线程也一并停掉（下次提交时重开）
	_io_build_stop()
	for chunk: Vector2i in entity_manager.chunkMap.keys():
		_dirty_chunks[chunk] = true
	#先停动画：清空后视觉层再去 attach 就是往已经倒掉的表里塞建筑
	_cancel_visual()
	for en in _entities:
		if en != null:
			en.alive = false
	_detached.clear()
	_act_ents.clear()
	_act_masks.clear()
	_entities.clear()
	_ent_idx.clear()
	_beat_ents.clear()
	_beat_set.clear()
	_io_ents.clear()
	_io_set.clear()
	_dir_ents.clear()
	_dir_set.clear()
	_io_file_counts.clear()
	_io_counted_file.clear()
	_pending_tint.clear()
	_uid_map.clear()
	_next_uid = 1
	_occupied.clear()
	_occ_mark_clear()
	#批量平面整块丢掉：清场后旧位上的寄存器状态对新场景没意义，
	#留着下次放机器人还得从第几万个 bit 往后排
	_groups.clear()
	_active_groups.clear()
	_sel_set.clear()
	_box_active = false
	if _selected != null:
		_selected = null
		selection_cleared.emit()
	entity_manager.clearAllBuilds()
	entities_changed.emit()
#endregion

#region 移动 / 转向
#目标格被别的实体占住
func _cell_blocked(cell: Vector2i) -> bool:
	return _occupied.has(cell)

#按当前朝向前进一格（被挡 => 原地不动，返回 false）
#正前方是箱子时走推箱：箱子前方空闲则箱子先进一格、机器人跟到原箱子格；
#箱子前方被占（墙/另一个箱子/另一台机器人）则整次移动失败，两者都不动。
#注意：位置/占格表在调用的当场就改完了（实体才是权威），变慢的只是**看起来**走过去，
#所以「一拍走一格」的逻辑语义一点没动，测试不用等动画。
func move_entity(e: SWRobotEntity) -> bool:
	if e == null:
		return false
	var from_pos: Vector2i = e.grid_pos
	#目标格一次算出来（原实现算了两次：自己一次 + step_forward 内部一次）
	var to_pos: Vector2i = from_pos + DIR4_VECS[int(e.dir) & 3] * SWDefine.GRID_SIZE
	var other = _occupied.get(to_pos, null)
	if other != null:
		#先推箱：推不动就直接失败，这一步机器人不该迈出去
		if not other.is_box:
			return false
		if not _push_box(other, int(e.dir)):
			return false
	#能进：占用判定就在上面用占格表当场做完（原实现跑到 e.step_forward() 里
	#调一次 blocked_probe 的 Callable，带参数数组装箱，一万台一拍就是一万次动态调用）
	e.grid_pos = to_pos
	_occupied.erase(from_pos)
	_occupied[to_pos] = e
	# 占格变了：方向链的邻居缓存整体作废
	_dir_gen += 1
	# 默认不挂原生镜像时，跳过两次纯空转的函数调用（低相位每台每次移动都要走）
	if _beat_act != null:
		_occ_mark(from_pos, null)
		_occ_mark(to_pos, e)
	_lay_moved(e, from_pos, to_pos)
	return true

#push 事件：只把正前方的箱子推一格，机器人自己不动。
#没有箱子 / 箱子前方被占都返回 false
func push_entity(e: SWRobotEntity) -> bool:
	if e == null:
		return false
	#只看正前方那一格，直接对占格表取，不走 _box_at -> next_cell 两层调用
	var other = _occupied.get(e.grid_pos + DIR4_VECS[int(e.dir) & 3] * SWDefine.GRID_SIZE, null)
	if other == null or not other.is_box:
		return false
	return _push_box(other, int(e.dir))

#某格上的箱子：没有实体或不是箱子都返回 null
func _box_at(cell: Vector2i):
	var other = _occupied.get(cell, null)
	if other != null and other.is_box:
		return other
	return null

#把箱子沿 dir 推进一格；箱子前方被占就失败（只支持单层推箱）。
#走的是与机器人同一套「先改权威状态，再补动画」流程
func _push_box(box, dir: int) -> bool:
	if box == null:
		return false
	var box_from: Vector2i = box.grid_pos
	var box_to: Vector2i = box_from + DIR4_VECS[dir & 3] * SWDefine.GRID_SIZE
	if _occupied.has(box_to):
		return false
	box.grid_pos = box_to
	_occupied.erase(box_from)
	_occupied[box_to] = box
	# 占格变了：方向链的邻居缓存整体作废
	_dir_gen += 1
	if _beat_act != null:
		_occ_mark(box_from, null)
		_occ_mark(box_to, box)
	_lay_moved(box, box_from, box_to)
	return true

#实体已经改完 grid_pos 与占格表，这里只管「看起来怎么过去」与上屏
func _lay_moved(e: SWRobotEntity, from_pos: Vector2i, to_pos: Vector2i) -> void:
	#视觉层能接管就给滑块动画。注意：接管后这台不再回烘焙层，所以只需要 detach 时
	#把旧格子那个区块重建一次；之后每拍都不再碰区块，比「每拍重建两块」省很多。
	#快路径（已接管）在这里完全内联：只读一个行号字段 + 两次 PackedArray append，
	#不进视觉层任何函数（一万台一拍少一万次调用）
	var vis = _visual
	var r: int = -1
	if is_instance_valid(vis):
		r = e.anim_row
		if r < 0 and (e.render_detached or detach_render(e)):
			#首次接管：要撤下烘焙实例 + 生成模板（每台只走这一次）
			r = int(vis.adopt(e, from_pos))
			if r < 0:
				attach_render(e)
	if r >= 0:
		if _tick_batch > 0:
			#批内：只记「这台动过」，终点在批末按 grid_pos 一次算（中间格没有显示机会）
			_mark_batch(e)
			return
		_mv_rows.append(r)
		_mv_xy.append(float(to_pos.x))
		_mv_xy.append(float(to_pos.y))
		if not _in_beat_low:
			_flush_visual()
		return
	#接不了（纯逻辑测试 / 没挂视图）：老口径，两个区块都标脏后原地重新入表
	_dirty_chunks[SWCommon.GetChunkPos(from_pos)] = true
	_dirty_chunks[SWCommon.GetChunkPos(to_pos)] = true
	_reslot(e)

#转向（顺时针 90° × times）
#item.rotation 当场就改成新朝向（几何重烘），动画层播的是一个「从旧朝向转过去」的补角，
#所以转完的静态表现和以前一模一样，只是中间有过渡
func rotate_entity(e, times: int = 1) -> void:
	if e == null:
		return
	var from_dir: int = int(e.dir)
	e.rot90(times)
	if e.draw_item != null:
		e.draw_item.rotation = int(e.dir)
	#批内（一帧多拍）：转成零时长——一帧内转几次都是「帧末已经转完」，
	#中间那几帧补角没有意义，而且会跟下一拍的补角叠错。
	#同时记一笔：原地转模板会重铺它自己的位置，批末要按最新 grid_pos 拉正
	var instant: bool = _tick_batch > 0
	if instant:
		_mark_batch(e)
	#能接管就播动画；接不了（纯逻辑测试 / 没挂视图）就保持瞬切
	if not _start_rotate_anim(e, from_dir, int(e.dir), instant):
		_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true
	elif not _in_beat_low and not instant:
		_flush_visual()

#换格子必须在分区块表里重新入表：区块表按「格子在区块内的下标」存，不能原地改坐标
func _reslot(e) -> void:
	var item: SWBuildItemDefine = e.draw_item
	if item == null:
		return
	var arr: Array[SWBuildItemDefine] = [item]
	entity_manager.delBuilds(arr)
	#delBuilds 会把建筑标成待删除：重新入表前复位，否则后续查询会被当成死建筑
	item.buildState.state = SWDefine.BuildState.IDLE
	item.buildAxisPos = e.grid_pos
	entity_manager.addBuild(item)
#endregion

#region 移动 / 旋转动画
# 为什么要有 detach/attach 这一对：机器人画在 SWDrawManager 的 chunk MultiMesh 里，
# 整块烘焙、位置和朝向都烤死在实例数据里，没法定点插值/插角。所以动画期间把这一台
# 从烘焙层撤下来交给视觉层单独画。
# 注意：滑完/转完**不交还**烘焙层（attach_render 还在，只当备用）。
# 交还要走 addBuild -> 区块重建，而区块重建是分帧的，中间会有一两帧两层都没画这台；
# 选中的那台有光框撑着看不出来，未选中的看上去就是「闪一下瞬移」。
# 代价只是这几台不再享受烘焙层的「内容不变就不重写」，而它们本来每拍都在动。

#问视觉层接不接；接了就由它画，本系统不管了。返回 false = 调用方得自己 _reslot
#静态派发：探测已经不需要了（基类 SWLayer 有空实现，没动画的层直接返回 false）。
#原来每台一次 has_method + 一次 call，一万台一拍就是两万次反射查表
func _start_move_anim(e: SWRobotEntity, from_pos: Vector2i, to_pos: Vector2i) -> bool:
	var vis = _visual
	if not is_instance_valid(vis):
		return false
	if not e.render_detached and not detach_render(e):
		return false
	if not bool(vis.start_move(e, from_pos, to_pos, _anim_dur(MOVE_ANIM_SEC))):
		#视觉层不接（例如没有渲染代理）：立刻挂回去，不能把实体悬在半空
		attach_render(e)
		return false
	return true

func _start_rotate_anim(e: SWRobotEntity, from_dir: int, to_dir: int, instant: bool = false) -> bool:
	var vis = _visual
	if not is_instance_valid(vis):
		return false
	if not e.render_detached and not detach_render(e):
		return false
	#instant：零时长（批内一帧多拍用）。模板已经转到新朝向，补角一归零就是正确朝向
	if not bool(vis.start_rotate(e, from_dir, to_dir,
			0.0 if instant else _anim_dur(ROTATE_ANIM_SEC))):
		attach_render(e)
		return false
	return true

#动画时长不能用默认值：拍间隔比 MOVE_SEC/ROTATE_SEC 短时（高 clk），默认时长会让
#每一拍都重起一次动画，视觉永远播不完、与数据越差越远。压到一拍之内就总能追上。
#留 5% 余量：动画刚好在下一拍到来前 5% 处结束，不会和新一拍撞在一起
func _anim_dur(default_sec: float) -> float:
	if beat_period_sec <= 0.0:
		return default_sec
	return minf(default_sec, beat_period_sec * 0.95)

#把一台从烘焙层撤下来（动画期间由视觉层画）。返回 false = 没代理，撤不了
func detach_render(e: SWRobotEntity) -> bool:
	if e == null or e.draw_item == null:
		return false
	if e.render_detached:
		return true
	var item: SWBuildItemDefine = e.draw_item
	var arr: Array[SWBuildItemDefine] = [item]
	entity_manager.delBuilds(arr)
	#delBuilds 把建筑标成了待删除：动画期间它不在表里，但仍要当活建筑用
	item.buildState.state = SWDefine.BuildState.SELECTED if _in_selection(e) else SWDefine.BuildState.IDLE
	_detached[e] = true
	e.render_detached = true
	#原格子所在区块重建一次，把这台的旧实例从烘焙层抹掉（不抹就是「同时有两个」）
	_dirty_chunks[SWCommon.GetChunkPos(item.buildAxisPos)] = true
	return true

#滑完了把这一台按新格子挂回烘焙层（新位置入表 -> 区块重建）。
#正常运行路径上**不再走这里**（接管后一直留在动画层，避免交接空窗），只在视觉层拒接时备用
func attach_render(e) -> void:
	if e == null:
		return
	_detached.erase(e)
	e.render_detached = false
	var item: SWBuildItemDefine = e.draw_item
	if item == null:
		return
	item.buildState.state = SWDefine.BuildState.SELECTED if _in_selection(e) else SWDefine.BuildState.IDLE
	item.buildAxisPos = e.grid_pos
	entity_manager.addBuild(item)
	_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true
	#动画是帧回调里结束的，不会跟在某次操作后面，得自己提交一次
	flush_render()

func is_detached(e) -> bool:
	return e != null and bool(e.render_detached)

func get_detached_count() -> int:
	return _detached.size()

# 颜色纹理被外部整体重置（电路场景 clear/load）后的自愈：
# 重取每台 LED 的槽号、把当前色写回新槽、标脏所在区块让 palId 重烘。
# 不做的话实例块里的 palId 还是旧槽号，而旧槽号已归零/被别人的灯珠占用 —— 灯珠永黑。
func _led_slots_rebind_if_reset() -> void:
	var lctex = SWLedColorTexture.instance
	if lctex == null:
		return
	if _led_slot_gen_seen == lctex.slot_gen:
		return
	# 首次只是记下代次：那时本场景的实例块都是按当前代次烘的，没有旧槽号可修
	if _led_slot_gen_seen < 0:
		_led_slot_gen_seen = lctex.slot_gen
		return
	_led_slot_gen_seen = lctex.slot_gen
	for e in _io_ents:
		if e == null or not e.alive or not e.is_led:
			continue
		var item = e.draw_item
		if item == null:
			continue
		var comp = item.getRenderableCompoent()
		if comp == null:
			continue
		# getLedColorSlot 在 slot_gen 失配时会重新 alloc（旧槽号已作废）
		var slot: int = int(comp.getLedColorSlot())
		if slot < 0:
			continue
		# 颜色缓存不跟着重置走：按此刻电路真值重算一次写进新槽
		lctex.set_color(slot, ACTIONS.led_color(_led_color_index_now(e)))
		# 实例块里的 palId 是烘进去的，必须作废重烘，否则 shader 仍按旧槽号采样
		comp.markRenderPartsDirty()
		_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true


#把视觉层攒下的登记（滑动批次 / 可见实例数）一次提交
func _flush_visual() -> void:
	# P7 后台 runner：帧末应用子线程快照（颜色 / data_out / _lvl / 拍数），
	# 并在这里做启停与拓扑重建（每帧一次；节拍里一笔台账都不做）。
	# 必须放在刷色与 _pending_tint 上传之前：快照刚变的色才能随本帧一次传完。
	if io_beat_runner_enabled or _io_runner_on:
		_io_runner_frame()
	# 颜色纹理被电路场景 reset_slots() 整体作废过（分屏里共享同一张纹理）→ 先把机器人
	# 这边的槽号/palId/槽色补回来，再走正常的刷色。没有重置时代价只是一次整数比较。
	_led_slots_rebind_if_reset()
	# 刷色移到渲染帧（灰度）：帧末视觉提交时从当前数据统一刷一次 LED 颜色。
	# 放在 _pending_tint 上传之前：本帧刚变的色登记进 _pending_tint，随这一次一起上传。
	if led_color_at_render_enabled:
		refresh_led_colors_at_render()
	# LED 变色：tint 是烘进实例缓冲的，重铺这几台再统一上传一次。
	# 必须放在 view 判空之前：headless（测试/探针）没有 view，攒着不清会一直涨
	if not _pending_tint.is_empty():
		var lv = _visual
		if is_instance_valid(lv) and lv.has_method("refresh_tints"):
			lv.refresh_tints(_pending_tint)
		_pending_tint.clear()
	# LED 颜色纹理：本帧刷过的 texel 一次上行（没脏零上传）。
	# 与上面 _pending_tint 分工：走纹理的台不进 _pending_tint，旧 tint 兜底路径的才进。
	var lctex = SWLedColorTexture.instance
	if lctex != null:
		lctex.flush()
	if view == null:
		return
	var vis = _visual
	if is_instance_valid(vis) and not _mv_rows.is_empty():
		vis.start_moves(_mv_rows, _mv_xy, _anim_dur(MOVE_ANIM_SEC))
	_mv_rows.clear()
	_mv_xy.clear()
	view.flush_visual()


# 渲染帧末（主线程空闲模式专用）：主线程只做「取数据 + 刷新物品」。
# 与节拍解耦：不再由 step_beat_low 在每个半拍里调，而是每渲染帧最多一次 ——
# runner 一帧跨多拍时快照差分已经在 C++ 里合并成最后一次，不必逐拍搬。
func render_frame_poll() -> void:
	# 有机器人组在跑时走旧路径（step_beat_low 里每拍提交视觉），这里不重复提交
	if not main_beat_idle():
		return
	_flush_visual()
	flush_render()

#视觉层彻底不管这一台（删实体时用）：抹掉动画记录与光框，不碰烘焙层表
func _stop_visual(e) -> void:
	if view == null:
		return
	view.release_visual(e)
	#被删的这一台如果正亮着光框，立刻淡出：跟着已删实体继续亮没意义
	view.set_visual_glow(e, false)

func _cancel_visual() -> void:
	if view != null:
		view.cancel_visual()
#endregion

#region 一帧多拍的批量推进
# 节拍器（SWRobotTick）在一帧里要连跑多拍时把本批包起来：
#   批内：逐拍照常求值 + 执行动作（数据必须准，下一拍的检测输入读的就是它）
#   批末：把所有动过的台一次摆到最终格，并且只刷一次渲染
# 为什么不能逐拍刷：一帧里的 5 拍会起 5 次滑行动画（MOVE_SEC=0.16s，一帧根本铺不开），
# 后一次 set_move 直接把前一次的终点覆盖掉 → 中间格全部消失，看起来就是「跳过指令」。
func begin_tick_batch() -> void:
	if _tick_batch == 0:
		_batch_gen += 1
	_tick_batch += 1

func end_tick_batch() -> void:
	if _tick_batch <= 0:
		return
	_tick_batch -= 1
	if _tick_batch > 0:
		return
	_flush_batch_visual()

# 本批里某台动过/转过：只记一笔，不碰视觉层（同一台多拍只算一次）
func _mark_batch(e) -> void:
	if e == null or e.batch_seen_gen == _batch_gen:
		return
	e.batch_seen_gen = _batch_gen
	_batch_ents.append(e)

# 批末落位：按 grid_pos 一次性把台摆到终点（零时长，下一帧直接到位）。
# 没被动画层接管的台不用管，它们的格子在 _dirty_chunks 里，flush_render 会重建区块。
func _flush_batch_visual() -> void:
	var _pf_t0: int = Time.get_ticks_usec()
	var ents: Array = _batch_ents
	_batch_ents = []
	var vis = _visual
	if is_instance_valid(vis) and not ents.is_empty():
		var rows := PackedInt32Array()
		var xy := PackedFloat32Array()
		for e in ents:
			#半拍内被删的台不能再往下走（不能往死实体的动画行里写坐标）
			if e == null or not e.alive:
				continue
			var r: int = int(e.anim_row)
			if r < 0:
				continue
			rows.append(r)
			xy.append(float(e.grid_pos.x))
			xy.append(float(e.grid_pos.y))
		if rows.is_empty():
			pass
		elif vis.has_method("snap_moves"):
			#当场落位：光 start_moves(dur≈0) 要等下一帧 advance 才真正到位，
			#渲染茬在 advance 之前时就会看到「停在半格」（高频下一直在偏移）
			vis.snap_moves(rows, xy)
		else:
			vis.start_moves(rows, xy, 0.0)
	_flush_visual()
	flush_render()
	perf_flush_us += Time.get_ticks_usec() - _pf_t0
#endregion

#region 选中（单击 / Ctrl 框选）
#鼠标左键点到机器人 -> 选中；点到空地 -> 取消选中。
#Ctrl+左键拖 = 框选加选，Ctrl+右键拖 = 框选减选。
#带 Ctrl 的这两笔必须在本层吃掉：不然 Ctrl+右键拖会落到手持层的擦除分支，
#把框里的机器人全删了（手持层那一套框选选的是建筑，机器人场景没有 build system）
func handle_input(event: InputEvent) -> bool:
	if view == null:
		return false
	if event is InputEventKey:
		var ek := event as InputEventKey
		if ek.is_pressed():
			#Delete 不带 Ctrl（与电路层同口径）：一键删选中
			if ek.keycode == KEY_DELETE:
				return delete_selection()
			if ek.ctrl_pressed:
				if ek.keycode == KEY_C:
					return copy_selection()
				if ek.keycode == KEY_X:
					return cut_selection()
				if ek.keycode == KEY_V:
					return paste_clipboard()
		return false
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		#框选进行中：只认「同一个键松开」，中途别的键与滚轮一概吞掉，
		#否则相机缩放 / 放置 / 擦除都会插进这一笔里
		if _box_active:
			if mb.button_index == _box_button and not mb.is_pressed():
				return box_select_end(_event_world(mb.position))
			return true
		if mb.is_pressed() and mb.ctrl_pressed \
				and (mb.button_index == MOUSE_BUTTON_LEFT or mb.button_index == MOUSE_BUTTON_RIGHT):
			#起框选。手上正拿着机器人/箱子时不抢：那一笔是拿去放置的
			return box_select_begin(mb.button_index, _event_world(mb.position))
		if mb.button_index != MOUSE_BUTTON_LEFT or not mb.is_pressed():
			return false
		return select_at(_mouse_grid())
	if event is InputEventMouseMotion and _box_active:
		return box_select_update(_event_world((event as InputEventMouseMotion).position))
	return false

#视口坐标（事件里的 position）-> 世界坐标
func _event_world(view_pos: Vector2) -> Vector2:
	var v := _get_view()
	if v == null:
		return Vector2.ZERO
	var viewport := v.get_viewport()
	if viewport == null:
		return Vector2.ZERO
	return SWCommon.GetGlobalPosByViewPos(view_pos, viewport)

#鼠标位置换算成格子（headless 下拿不到真实鼠标坐标，测试走 select_at）
func _mouse_grid() -> Vector2i:
	var v := _get_view()
	if v == null:
		return Vector2i.ZERO
	var viewport := v.get_viewport()
	if viewport == null:
		return Vector2i.ZERO
	var world_pos = SWCommon.GetGlobalPosByViewPos(viewport.get_mouse_position(), viewport)
	return SWCommon.GetGridPos(Vector2i(world_pos))

#点击某格：命中机器人就选中它，否则取消选中
func select_at(world_pos: Vector2i) -> bool:
	var cell: Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	var e = _occupied.get(cell, null)
	#箱子不绑电路：点它不选中（绑定面板不该弹出来），顺手把已有选中收起
	if e != null and e.is_box:
		clear_selection()
		return false
	if e == null:
		return clear_selection()
	return set_selected(e)

func set_selected(e) -> bool:
	#重复点同一台也要发：面板可能已被用户关掉，再点一下得能重新弹出来
	if _selected == e and _sel_set.size() <= 1 and (e == null or _sel_set.has(e)):
		if e != null:
			entity_selected.emit(e)
		return e != null
	#单选是「替换」语义：框选出来的那一堆要清掉（否则点一下会变成 N+1 台）
	_clear_selection_state()
	if e == null:
		selection_cleared.emit()
		return false
	_sel_set[e] = true
	_selected = e
	_mark_selected(e, true)
	entity_selected.emit(e)
	return true

func clear_selection() -> bool:
	if _selected == null and _sel_set.is_empty():
		return false
	_clear_selection_state()
	selection_cleared.emit()
	return false

#把选区（底色 + 光框 + 主选 + 集合）整块清掉：单选与框选共用
func _clear_selection_state() -> void:
	var v := _get_view()
	if not _sel_set.is_empty():
		var ents: Array = _sel_set.keys()
		for e in ents:
			_set_select_state(e, false)
		_sel_set.clear()
		if v != null:
			v.refresh_visual_tints(ents)
	if _selected != null:
		if v != null:
			v.set_visual_glow(_selected, false)
		_selected = null

#region Ctrl + 拖拽框选
#手持工具（机器人/箱子）时那一笔要拿去放置，框选得让路
func set_box_select_gate(gate: Callable) -> void:
	_box_gate = gate

func _box_allowed() -> bool:
	return not _box_gate.is_valid() or bool(_box_gate.call())

func is_box_selecting() -> bool:
	return _box_active

#当前框选矩形（世界坐标；没在框选时是空矩形）
func get_box_rect() -> Rect2:
	return Rect2(_box_from, _box_to - _box_from).abs() if _box_active else Rect2()

#Ctrl + 左/右键按下：起框选（左 = 加选，右 = 减选）
func box_select_begin(button_index: int, world_pos: Vector2) -> bool:
	if _box_active or not _box_allowed():
		return false
	if button_index != MOUSE_BUTTON_LEFT and button_index != MOUSE_BUTTON_RIGHT:
		return false
	_box_active = true
	_box_button = button_index
	_box_subtract = button_index == MOUSE_BUTTON_RIGHT
	_box_from = world_pos
	_box_to = world_pos
	_push_box_rect()
	return true

func box_select_update(world_pos: Vector2) -> bool:
	if not _box_active:
		return false
	_box_to = world_pos
	_push_box_rect()
	return true

#松手：位移太小当单击（Ctrl+点一下 = 点选那台），否则按矩形加/减选
func box_select_end(world_pos: Vector2) -> bool:
	if not _box_active:
		return false
	_box_to = world_pos
	_box_active = false
	_push_box_rect()
	var rect: Rect2 = Rect2(_box_from, _box_to - _box_from).abs()
	if rect.size.x < BOX_DRAG_MIN_PX and rect.size.y < BOX_DRAG_MIN_PX:
		if _box_button == MOUSE_BUTTON_LEFT:
			return select_at(Vector2i(world_pos))
		return true
	select_rect(rect, _box_subtract)
	return true

func _push_box_rect() -> void:
	var v := _get_view()
	if v == null:
		return
	var r: Rect2 = Rect2(_box_from, _box_to - _box_from).abs() if _box_active else Rect2()
	v.set_box_rect(r, _box_active, _box_subtract)

#把世界矩形里的机器人加进（或移出）选区，返回真正变了几台。
#按实体表逐台判断，不按格子全扫：视野缩到最小时框住的格子数能到几十万，
#而实体最多也就几千个，格子双重循环反而更贵
func select_rect(world_rect: Rect2, subtract: bool = false) -> int:
	var rect: Rect2 = world_rect.abs()
	var g: Vector2 = Vector2(SWDefine.GRID_SIZE)
	#格子范围的闭区间：end 减一兜住「右边界正好压在格线上」的情况
	var c0: Vector2i = Vector2i((rect.position / g).floor())
	var c1: Vector2i = Vector2i(((rect.end - Vector2.ONE) / g).floor())
	var changed: int = 0
	var touched: Array = []
	for e in _entities:
		#箱子不绑电路：框选只认机器人（与单击选中同一口径）
		if e == null or not e.alive or e.is_box:
			continue
		var c: Vector2i = e.cell()
		if c.x < c0.x or c.y < c0.y or c.x > c1.x or c.y > c1.y:
			continue
		if subtract:
			if not _sel_set.has(e):
				continue
			_sel_set.erase(e)
			_set_select_state(e, false)
			if _selected == e:
				var rest: Array = _sel_set.keys()
				_selected = rest[0] if not rest.is_empty() else null
			changed += 1
		else:
			if _sel_set.has(e):
				continue
			_sel_set[e] = true
			_set_select_state(e, true)
			if _selected == null:
				_selected = e
			changed += 1
		touched.append(e)
	if changed == 0:
		return 0
	var v := _get_view()
	if v != null:
		#动画层里那几台的选中色烘在模板 tint 里，得逐台重铺（没接管的台自己会跳过）
		v.refresh_visual_tints(touched)
		#光框只留给主选：视觉层只挂一个，N 台都亮反而看不出主次（底色已经染蓝了）
		v.set_visual_glow(_selected, _selected != null)
	#没接管的台走烘焙层重建，这里当场提交一次：节拍暂停时也能立刻看到选中色
	flush_render()
	#减选减空了：光框淡出、面板收起，别留一个对着空气的面板
	if _selected == null:
		selection_cleared.emit()
	else:
		selection_multi_changed.emit(get_selected_entities())
	return changed
#endregion

#选中高亮：烘焙层改底色（整块重建），视觉层叠一圈光框（收缩 + 呼吸）
#注意顺序：**先**改烘焙状态再通知视觉层。视觉层重写实例时读的就是 buildState.mask_color，
#反过来（先通知后改状态）它拿到的永远是上一态的颜色 ——
#表现就是「取消选中后动画层里那台机器人的底色不变」
func _mark_selected(e, on: bool) -> void:
	_set_select_state(e, on)
	var v := _get_view()
	if v != null:
		#光框不走进烘焙层：单独画才能呼吸/淡出，而且不会每帧重建区块
		v.set_visual_glow(e, on)

#只改底色，不碰光框：框选时 N 台都要染色，但光框只留给主选那一台
func _set_select_state(e, on: bool) -> void:
	if e == null or e.draw_item == null:
		return
	e.draw_item.buildState.state = SWDefine.BuildState.SELECTED if on else SWDefine.BuildState.IDLE
	_dirty_chunks[SWCommon.GetChunkPos(e.draw_item.buildAxisPos)] = true

func get_selected():
	return _selected

#当前选区（框选出来的那批；单选时就是那一台）。HUD 批量绑定用
func get_selected_entities() -> Array:
	return _sel_set.keys()

#这一台在不在选区里（单选与框选同一口径）。撤下/挂回烘焙层时用
func _in_selection(e) -> bool:
	return e != null and _sel_set.has(e)

func get_selection_count() -> int:
	return _sel_set.size()
#endregion

#region 查询
func get_entities() -> Array:
	return _entities

func get_entity_count() -> int:
	return _entities.size()

func get_entity_at(world_pos: Vector2i):
	var cell: Vector2i = SWCommon.GetGridPos(Vector2i(world_pos))
	return _occupied.get(cell, null)

func has_entity_at(world_pos: Vector2i) -> bool:
	return get_entity_at(world_pos) != null
#endregion

#region 8 方向检测（相对方向码 3 位 + 物品码 5 位）
# 编码（详见 sw_robot_actions.gd）：bit7..bit5 = **相对朝向**的方向码
# （0 正前 / 2 正右 / 4 正后 / 6 正左，顺时针 +1），bit4..bit0 = 物品码
# （空 0 / 机器人 1 / 箱子 2，其余值留给以后）。
# 实际看哪里要叠上机器人朝向：abs = posmod(dir * 2 + code, 8)，DIR8_VECS 同序（0 北…7 西北）。
# 例：方向码 6 + 机器人朝西 -> 实际看正南；若那边有箱子，检测码 = 0b11000010
# （口序 res_0=1, res_1=1, res_6=1）。
#
# 两条通道：
#   - 内部接口：detect_around / detect_at / detect_code（测试/AI 可调）
#   - 电路接口：detect_sig_0..2 拼出方向码（相对朝向），机器人把该方向的
#     检测码拆成 8 个 bit 写进 detect_res_0..7
#
# 返回固定 8 项，**下标即方向码**（0 正前、2 正右、4 正后、6 正左）：
# 所以 last_detect[k] 就是电路选 k 时会拿到的码，两边直接对得上。
func detect_around(e) -> Array:
	if e == null:
		return []
	#一次算出格子和朝向偏移，别让 detect_code 每轮重算（e.cell() 是除法）
	var cell: Vector2i = e.cell()
	var facing: int = ACTIONS.facing_dir8(e.dir)
	var out: Array = []
	for d in DIR8_VECS.size():
		out.append(ACTIONS.encode_code(d, _item_code_at(cell + DIR8_VECS[(facing + d) & 7])))
	#调了全量就留一份快照：面板/AI/测试读它不用再扫一遍
	e.last_detect = out
	return out

# 按格子 + 假定朝向北（dir=0）查周围 8 格：这时相对方向码与绝对方向同序，
# 外部不持实体也能用（要别的朝向就传 robot_dir：0 上 / 1 右 / 2 下 / 3 左）
func detect_at(cell: Vector2i, robot_dir: int = 0) -> Array:
	var out: Array = []
	for d in DIR8_VECS.size():
		var a: int = ACTIONS.abs_dir_of(robot_dir, d)
		out.append(ACTIONS.encode_code(d, _item_code_at(cell + DIR8_VECS[a])))
	return out

# 单个方向的检测码（写电路的那份就是它）：方向码原样回填 + 该格物品码
# 方向码是相对的：真正去看的格子 = 机器人朝向叠加 dir_code
func detect_code(e, dir_code: int) -> int:
	if e == null:
		return 0
	var d: int = posmod(dir_code, DIR8_VECS.size())
	var a: int = ACTIONS.abs_dir_of(e.dir, d)
	return ACTIONS.encode_code(d, _item_code_at(e.cell() + DIR8_VECS[a]))

# 格子下标 -> 物品码（空格 0 / 机器人 1 / 箱子 2 / LED 3 / 主控 4）
func _item_code_at(cell: Vector2i) -> int:
	var e = _occupied.get(cell * SWDefine.GRID_SIZE, null)
	if e == null:
		return ACTIONS.ITEM_NONE
	if e.is_box:
		return ACTIONS.ITEM_BOX
	if e.is_io:
		return ACTIONS.ITEM_LED if e.is_led else ACTIONS.ITEM_MCU
	return ACTIONS.ITEM_ROBOT
#endregion

#region 电路绑定
# 给某个机器人绑一条 .swcir（阶段 4）。file_name 传空串 = 解绑。
# 不可用（文件缺失 / 解析失败 / 文件里没有电路）时返回 false；具体原因不在这里算，
# 面板用 SWCircuitManager.summarize 拿（同一个函数，避免两套判定逻辑跑偏）。
func bind_circuit(e, file_name: String) -> bool:
	if e == null:
		return false
	# 换绑要动位平面/台序：先让后台 runner 停表（帧末重建后自动再起）
	_io_runner_pause()
	#换绑/解绑前先把旧槽位清出来（不清的话那块 bit 会带着旧状态继续跑，
	#虽然读不到它，但它会占着平面白烧位运算）
	_release_batch(e)
	_release_io_batch(e)
	if file_name.is_empty():
		#半拍空档里解绑：本拍已经排好的动作一并撤掉，否则低相位还会让它走一格
		_drop_pending_act(e)
		e.set_bundle(null)
		entities_changed.emit()
		return true
	# 数据链物品不进位平面批量：它们的接口合同（led_in / led_out_* / data_out）与机器人
	#（detect_* / move / rotation）不是同一套，塞进同一个位平面组只会白跑一遍机器人逻辑
	var grp = _group_for(file_name) if e.kind == KIND_ROBOT else null
	#+1 是因为这里判的是「加上本台之后」的台数：写 _entities.size() >= BATCH_MIN
	#会让「刚好 BATCH_MIN 台」的场景最后一台走不到批量（实测踩过：16 台设 16 阈值，全走逐台）
	if grp != null and _entities.size() + 1 >= BATCH_MIN:
		e.batch_grp = grp
		e.batch_bit = grp.alloc_bit()
		#共享模板：只用来读接口名（面板/时序图/调试），从不 tick
		e.set_bundle(grp.template, file_name)
	else:
		var io_grp = _io_group_for(file_name) if (e.is_io and io_batch_enabled) else null
		# 判的是「加上本台之后」的台数：读档是逐台 bind 的，写 >= 会让最后那几台之外
		# 的台永远留在逐台路径（机器人那边踩过：阈值 16，结果只有最后 2 台进了批量）
		if io_grp != null and _io_total(file_name) + 1 >= BATCH_MIN_IO:
			var slot = IO_SLOT.new()
			var bit: int = io_grp.alloc_bit()
			# 模板只用来读接口名（面板/时序图/调试），从不 tick
			slot.attach(io_grp, bit, io_grp.subs[0])
			e.io_batch = io_grp
			e.io_slot = slot
			e.set_bundle(slot, file_name)
		else:
			var bundle = CIR_MANAGER.load_bundle(file_name)
			if bundle == null:
				return false
			e.set_bundle(bundle, file_name)
	#换电路了，旧电路的波形对新电路没意义，直接清空
	e.clear_timing()
	#整拍原生快路径：高 clk 下逐台单拍里九成是「名字 -> slot」查表 + 跨语言搬值，
	#把它收进 C++（失败时 beat 为空，两相位自动回退到逐函数路径，语义一致）。
	#批量路径不给：那里的 bundle 是**整组共享的模板**，从来不会被单台 tick，
	#给它建 beat 只会每台白白 instantiate 一个 C++ 对象
	if e.batch_grp == null and not e.is_io and not file_name.is_empty() and e.bundle != null \
			and e.bundle.has_method("prepare_beat"):
		var beat_ok: bool = bool(e.bundle.prepare_beat(ACTIONS.ACTION_NAMES,
				ACTIONS.SIG_DIR_NAMES, ACTIONS.RES_PORT_NAMES))
		# 每个电路文件报一次：不打的话「改完 C++ 没生效」只能靠猜
		if not _beat_logged.has(file_name):
			_beat_logged[file_name] = true
			print("[robot-beat] file=%s enabled=%s reason=%s" % [
					file_name, str(beat_ok), str(e.bundle.beat_reason)])
	elif not e.is_io and not file_name.is_empty() and not _beat_logged.has(file_name):
		#批量组（台数 >= BATCH_MIN）走位平面，压根不建逐台 beat：
		#不报的话上面那行永远不会出现，看不出到底是「没启用」还是「走了批量」
		_beat_logged[file_name] = true
		print("[robot-beat] file=%s batch=%s path=%s" % [file_name,
				str(e.batch_grp != null),
				"shared-plane" if e.batch_grp != null else "no-prepare-beat"])
	#每台机器人各持一份 runtime：同一文件绑给多台互不影响
	entities_changed.emit()
	_batch_migrate_pending = true
	return true

# 把实体从批量平面里摘出来（删机器人 / 换电路 / 解绑）
func _release_batch(e) -> void:
	if e == null or e.batch_grp == null:
		return
	e.batch_grp.clear_bit(e.batch_bit)
	e.batch_grp = null
	e.batch_bit = -1


# 把数据链物品从位平面里摘出来（解绑 / 换电路 / 清场）。
# 不清位的话那块 bit 会带着旧状态继续被算（读不到它，但每拍白烧一遍位运算）
func _release_io_batch(e) -> void:
	if e == null or e.io_slot == null:
		return
	if e.io_batch != null:
		e.io_batch.clear_bit(e.io_slot.bit)
	e.io_slot = null
	e.io_batch = null


# 某个电路文件上已绑的数据链台数（判 BATCH_MIN_IO 用）。
# 走增量计数（见 _io_file_counts），不要再全表扫：绑定是逐台发生的，O(N²) 会吃掉读档的大部分时间
func _io_total(file_name: String) -> int:
	return int(_io_file_counts.get(file_name, 0))


# 取/建某个电路文件的数据链批量组：同一份网表只编译一次。
# 返回 null = 这条电路跑不了批量（原生位平面不可用 / 文件缺失），调用方退回逐台
func _io_group_for(file_name: String):
	var g = _io_groups.get(file_name, null)
	if g != null:
		return g
	var tpl = CIR_MANAGER.load_bundle(file_name)
	if tpl == null:
		return null
	var grp = IO_BATCH.new()
	grp.setup(tpl)
	if not grp.is_usable():
		return null
	# 纹波级联 / 组合环的电路不进批量：位平面的收敛补算（CASCADE_CAP 那几轮）在
	# 这类电路上跑着跑着会把寄存器卡死（实测 mcu11242 跑到第 19 拍 Q 不再变），
	# 表现为「刚打开游戏时数据链物品僵住、时序图额外轨全是平线，进分屏被接管
	#（实体退回散台走逐台 tick）才恢复」。退回逐台 bundle 是已验证正确的路径。
	if grp.needs_settle():
		return null
	grp.native_tick_enabled = io_native_glue_enabled
	_io_groups[file_name] = grp
	return grp

# 把实体从本拍待执行队列里摘掉（解绑用）。
# 一拍分成高/低两个相位、中间隔半拍：玩家正好在这半拍里点「解除绑定」，
# 高相位读到的动作位图就还留在这台身上，低相位会把解绑前决定的那一步执行掉。
# 低相位正在遍历数组时不能改它（真撞上也由 step_beat_low 的 bundle 判空兜底）
func _drop_pending_act(e) -> void:
	if _in_beat_low or _act_ents.is_empty():
		return
	for i in range(_act_ents.size() - 1, -1, -1):
		if _act_ents[i] == e:
			_act_ents.remove_at(i)
			_act_masks.remove_at(i)

# 取/建某个电路文件的批量组：同一份网表只加载一次、表达式只编译一次。
# 返回 null = 这条电路跑不了批量（表达式后端不可用/文件缺失），调用方退回逐台
func _group_for(file_name: String):
	var g = _groups.get(file_name, null)
	if g != null:
		return g
	var tpl = CIR_MANAGER.load_bundle(file_name)
	if tpl == null:
		return null
	var grp = BIT_GROUP.new()
	grp.setup(tpl)
	if not grp.supported:
		return null
	# 字级稳态跳过：输入不变且求值零变化（真不动点）的 64 位字下拍跳过组合求值。
	# 语义已经 test_robot_bit_batch / test_robot_batch_scene 逐拍对拍验证
	grp.set_steady_skip(true)
	grp.prepare(ACTIONS.ACTION_NAMES, ACTIONS.SIG_DIR_NAMES, ACTIONS.RES_PORT_NAMES,
			ACTIONS.DETECT_COUNT - 1)
	_groups[file_name] = grp
	return grp


# 把「同文件、还没跑过任何一拍」的逐台实体迁进位平面组。
# 为什么要迁：BATCH_MIN 的判定发生在 bind_circuit 里，而 bind 是**逐个**发生的——
# 读档 16 台时前 15 台绑的那一刻总数还没到 16，它们会永远留在逐台路径。
# 实测就是这样：阈值设 16，结果 16 台里只有最后 2 台走批量，tick 23ms（全批量是 18ms）。
# 只迁 beat_ticks == 0 的台：跑过的台已有寄存器状态，迁进共享模板等于把它的状态清零
func _migrate_idle_to_batch() -> void:
	if _entities.is_empty() or _groups.is_empty():
		return
	#先按文件数总台数（逐台 + 批量）：判定的口径是「这个文件一共绑了多少台」
	var total: Dictionary = {}
	for e in _beat_ents:
		if e.bundle == null or e.circuit_file.is_empty():
			continue
		total[e.circuit_file] = int(total.get(e.circuit_file, 0)) + 1
	var moved: int = 0
	for e: SWRobotEntity in _beat_ents:
		if e.batch_grp != null or e.bundle == null or io_beat_of(e) > 0:
			continue
		if int(total.get(e.circuit_file, 0)) < BATCH_MIN:
			continue
		var grp = _groups.get(e.circuit_file, null)
		if grp == null:
			continue
		e.batch_grp = grp
		e.batch_bit = grp.alloc_bit()
		#共享模板：只用来读接口名（面板/时序图/调试），从不 tick
		e.set_bundle(grp.template, e.circuit_file)
		moved += 1
	if moved > 0:
		print("[robot-beat] migrated=%d idle ents to batch plane" % moved)

#按最新 .swcir 重绑某个文件的全部机器人（分屏壳的「应用到机器人」走这里）。
#_groups 里缓的是旧网表的批量组，先摘掉它再逐台 bind_circuit：
#摘掉后旧组仍能被 _release_batch 清位（实体自己抓着组引用），新组按新文件重建。
#时序波形顺带清掉（旧电路的波形对新电路没意义）。返回重绑成功的台数
func reload_circuit(file_name: String) -> int:
	if file_name.is_empty():
		return 0
	_groups.erase(file_name)
	_io_groups.erase(file_name)
	var n: int = 0
	for e in _entities:
		if e == null or str(e.circuit_file) != file_name:
			continue
		if bind_circuit(e, file_name):
			#重编出来的 bundle 是「默认/读档状态」起步：每台自己的开关电平/寄存器要接着用
			apply_entity_live_state(e)
			n += 1
	return n


#直接把一份**已编译好的** bundle 绑给一台（不读文件）。
#分屏「结构改完立即同步到选中物品」用：右屏建筑表先在内存里编成 bundle，再换到这台身上。
#保留 io_slot/io_batch 字段：数据链台因此被判成「散台」，由主线程逐相位跑，
#换回原 bundle（还回批量位平面）时状态仍然对得上。
func adopt_bundle(e, bundle, file_name: String) -> bool:
	if e == null or not is_instance_valid(e) or bundle == null:
		return false
	e.set_bundle(bundle, file_name)
	return true


# ===== 每物品独立的电路状态（开关/按钮电平 + 寄存器 Q）=====
# 为什么要有这组函数：同一条电路被多台物品绑着时，状态原本是全体共享的
# （批量台写整组源平面、逐台台共用 bundle 模板），于是电路界面拨一个开关，
# 绑同一条电路的所有物品一起变。现在状态跟着**物品**走：
#   进电路界面 → take_entity_live_state 把它灌进右屏电路
#   → 右屏拨开关/寄存器翻 → collect_entity_live_state 写回这台
#   → 出界面 / 每拍 → apply_entity_live_state 只重播到这台自己
# 批量台只写自己那一位（sw_bit_batch_group.apply_source_bits / apply_reg_bits），
# 所以「改一次只影响选中物品」在两条路径上都成立。

# 读一份源电平快照：每子电路一份 PackedInt32Array，序 = 源序号（导出 input_slots 序）。
# allow_neg = true 时保留 -1（时钟/外部输入，别处不要覆盖它）；
# false 时把 -1 落成 0（进界面灌电路用：右屏自己的时钟/接口会驱动这些源）
static func _norm_src(snaps: Array, allow_neg: bool) -> Array:
	var out: Array = []
	for v in snaps:
		var a := PackedInt32Array()
		if v != null:
			for x in v:
				var lv: int = int(x)
				if lv < 0 and allow_neg:
					a.append(-1)
				else:
					a.append(1 if lv > 0 else 0)
		out.append(a)
	return out


# 取这台物品此刻的电路状态（进电路界面前调，或存档前调）。
# 批量台走组平面逐位读，逐台台走它自己的 bundle
func collect_entity_live_state(e) -> Dictionary:
	if e == null or not is_instance_valid(e):
		return {}
	var res: Dictionary = {"src": [], "regs": []}
	if e.batch_grp != null:
		var bit: int = int(e.batch_bit)
		res["src"] = e.batch_grp.source_snapshot_of_bit(bit)
		res["regs"] = e.batch_grp.reg_snapshot_of_bit(bit)
		return res
	var b = e.bundle
	if b is SWCircuitSet:
		return {"src": _norm_src(b.source_snapshots(), false),
				"regs": b.snapshot_regs()}
	if b is SWCircuitBundle:
		return {"src": _norm_src([b.source_snapshot()], false),
				"regs": [b.snapshot_regs()]}
	return res


# 把这台的状态记进自己身上（右屏拨动/寄存器变化后调）。
# 只做「采」，不下发 —— 下发由 apply_entity_live_state 统一负责，
# 这样「采完再灌」不会和接管中的活电路打架
func capture_entity_live_state(e) -> bool:
	if e == null or not is_instance_valid(e):
		return false
	# 批量台的状态在组平面上 → 按需交还一次（进界面/存档读的必须是此刻真值）
	_io_planes_ensure()
	var st: Dictionary = collect_entity_live_state(e)
	if st.is_empty():
		return false
	e.set("live_state", st)
	return true


# 把「这台此刻的电路状态」从源头上取出来（进界面时用）：
# 批量台的状态在组平面上，逐台台在自己的 bundle 里。接管中的台例外 ——
# 它此刻那份是右屏活电路，不该拿去覆盖右屏
func capture_from_live(e) -> bool:
	return capture_entity_live_state(e)


# 把这台自己的状态灌回它的仿真（只影响这一台）。
# 没有记录（从没进过界面）就什么都不做 —— 让它沿用电路的默认/读档状态
func apply_entity_live_state(e) -> bool:
	if e == null or not is_instance_valid(e):
		return false
	var st: Dictionary = e.get("live_state")
	if st == null or not (st is Dictionary) or (st as Dictionary).is_empty():
		return false
	var srcs: Array = _norm_src((st as Dictionary).get("src", []), true)
	var regs: Array = (st as Dictionary).get("regs", [])
	if e.batch_grp != null:
		var bit: int = int(e.batch_bit)
		if bit < 0:
			return false
		e.batch_grp.apply_source_bits(srcs, bit)
		e.batch_grp.apply_reg_bits(regs, bit)
		return true
	var b = e.bundle
	if b is SWCircuitSet:
		var subs: Array = b.bundles
		for i in mini(srcs.size(), subs.size()):
			subs[i].apply_source_levels(srcs[i])
		b.apply_reg_states(regs)
		return true
	if b is SWCircuitBundle:
		if not srcs.is_empty():
			b.apply_source_levels(srcs[0])
		if not regs.is_empty():
			b.apply_reg_state(regs[0])
		return true
	return false


# 把一台的状态整体交给它（进界面时采集用 / 读档恢复用）
func set_entity_live_state(e, st: Dictionary) -> void:
	if e == null or not is_instance_valid(e):
		return
	e.set("live_state", st)


# 分屏右屏改了开关/按钮电平：不重载电路（重载会重置寄存器），只把每台物品**自己**
# 的状态重播到它自己的仿真上（批量台只写自己那一位、逐台台写自己的 bundle）。
# 这就是「电路状态只影响我选中的物品」：同一条电路绑了多少台都互不干扰。
# 接管中的那台跳过 —— 它此刻直接读右屏活电路，不用重播。
# 保留 file_name 参数：调用方（分屏壳）按电路文件来问，语义是「这条电路上的物品」
func apply_live_sources(file_name: String, _snaps: Array = []) -> int:
	if file_name.is_empty():
		return 0
	var n: int = 0
	for e in _entities:
		if e == null or not e.alive or str(e.circuit_file) != file_name:
			continue
		if e == _live_entity:
			continue
		var lv = e.get("live_state")
		if lv is Dictionary and not (lv as Dictionary).is_empty():
			if apply_entity_live_state(e):
				n += 1
	return n


# 一台被单独改过状态的全路径：采下它此刻的值 → 存进它自己 → 用它自己的值重播。
# 批量台只写自己那一位；没被单独改过的台保持电路默认值。
# 这是「电路状态只影响我选中的物品」在实体层的唯一入口
func retouch_entity_state(e) -> bool:
	if capture_entity_live_state(e):
		return apply_entity_live_state(e)
	return false


# 把右屏刚拨过的开关电平存进被选中物品自己的 live_state。
# 电平从右屏来（那才是「我刚改的」），寄存器沿用物品自己已有的 —— 拨开关不动寄存器
func store_switch_levels(e, snaps: Array) -> bool:
	if e == null or not is_instance_valid(e) or snaps == null or snaps.is_empty():
		return false
	var cur = e.get("live_state")
	var regs: Array = []
	var st: Dictionary = {}
	if cur is Dictionary and not (cur as Dictionary).is_empty():
		regs = (cur as Dictionary).get("regs", [])
		st = (cur as Dictionary).duplicate(true)
	var src: Array = []
	for s in snaps:
		src.append(PackedInt32Array(s))
	st["src"] = src
	st["regs"] = regs
	e.set("live_state", st)
	return true


# 标出「正在电路界面上」的那一台（分屏接管/退出时调，null = 没有在界面上）
func set_live_entity(e) -> void:
	_live_entity = e


func get_live_entity():
	return _live_entity


# 按 uid 反查实体（没有就 null）。跨场景/进分屏后回查某台用：
# 存实体引用会在场景搬迁/重载后指到已释放的对象，uid 由本系统分配、清场时才清
func get_entity_by_uid(u: int):
	if u <= 0:
		return null
	var e = _uid_map.get(u, null)
	if e == null or not is_instance_valid(e):
		return null
	return e


# 把某条电路绑给指定的几台（按 uid 找）。
# 新建电路回来时用：那几台原先一条电路都没绑，reload_circuit 按「已绑同名」筛不到它们。
# 用 uid 而不是实体引用：引用跨场景容易失效，uid 由本系统分配、清场时也会跟着清
func bind_circuit_to_uids(uids: Array, file_name: String) -> int:
	if file_name.is_empty() or uids.is_empty():
		return 0
	_groups.erase(file_name)
	_io_groups.erase(file_name)
	var n: int = 0
	for u in uids:
		var e = _uid_map.get(int(u), null)
		if e == null or not e.alive:
			continue
		if bind_circuit(e, file_name):
			n += 1
	return n

func unbind_circuit(e) -> void:
	if e == null or not e.has_bundle():
		return
	_release_batch(e)
	_release_io_batch(e)
	_drop_pending_act(e)
	e.set_bundle(null)
	entities_changed.emit()

#已经绑上电路的机器人数（排障与测试用）
func get_bound_count() -> int:
	var n: int = 0
	for e in _entities:
		if e.has_bundle():
			n += 1
	return n

#时序图看哪台：优先当前选中的，没选中就取第一台绑了电路的（面板总能有点东西看）
func get_timing_entity():
	if _selected != null:
		return _selected
	for e in _entities:
		if e.has_bundle():
			return e
	return null
#endregion

#region 统一节拍
# 一拍 = 一个完整时钟周期，所有机器人各跑各的电路（各持独立 runtime，互不干扰）。
# 周期内必须跑**两个相位**：
#   低相位 tick：寄存器看到 clk=0（只更新 last_clk，不锁存）
#   高相位 tick：这才是 0→1 上升沿，锁存 D；输出也在这一相位之后才稳定
# 少掉低相位那次 tick（只置 0 不 tick），last_clk 会一直停在 1，
# 计数器/寄存器永远看不到上升沿——电平整拍都是 0，机器人于是不动也不转。
# 同一拍内先旋转后移动，方向按旋转后的朝向。
#
# 一个周期还被拆成**两个时间点**（step_beat_high / step_beat_low），不是一次跑完：
#   上升沿相位（拍首）：锁存、读输出、落高相位样本
#   下降沿相位（半拍后）：clk 回落到 0、执行旋转/移动、落低相位样本
# 拆开是为了时序图：两个相位各落一条样本，红线才会**一格一格**地走，
# 上升沿和下降沿都能依次流到红线位置。一次写两条的话红线一拍跳两格，
# 看上去永远停在上升沿上、下降沿被跳过。
# step_beat() 保留「一拍跑完」的原子口径（测试 / 步进按钮 / 一次性口径走它）。
func step_beat() -> int:
	step_beat_high()
	return step_beat_low()


# 挂接低相位动作执行器。DIR4_VECS * GRID_SIZE 是常量，烘进 offsets 后
# C++ 侧每次动作只剩一次整数加法，不用再乘网格尺寸；动作种类表也一次传过去，
# 掩码解码在 C++ 里按下标取，不再每台过一遍 GDScript 的 match。
func _init_act() -> void:
	if _beat_act != null or force_gdscript_act:
		return
	if not ClassDB.class_exists("SWBeatAct"):
		return
	var offs := PackedInt64Array()
	offs.resize(4)
	for i in 4:
		var v: Vector2i = DIR4_VECS[i] * SWDefine.GRID_SIZE
		offs[i] = (int(v.x) << 32) | (int(v.y) & 0xffffffff)
	var act = ClassDB.instantiate("SWBeatAct")
	if act == null:
		return
	if not bool(act.setup([offs, ACTIONS.ACTION_KIND_IDS,
			ACTIONS.KIND_ROTATE, ACTIONS.KIND_MOVE, ACTIONS.KIND_PUSH])):
		return
	_beat_act = act
	# 冷启动把已有占格表全量灌一次（之后只同步增量）
	_sync_occupied(true)
	_occ_needs_full = false


# 占格表每次变更都记一笔，动作执行/检测前一次性喂给 C++ 的原生镜像。
# e = null 表示这一格空了；否则写 (uid << 1) | is_box。
func _occ_mark(cell: Vector2i, e) -> void:
	# 没有原生消费者时，这里连一次 append 都不做（低相位动作热路径）
	if _beat_act == null:
		return
	_occ_dirty_keys.append((int(cell.x) << 32) | (int(cell.y) & 0xffffffff))
	if e == null:
		_occ_dirty_vals.append(0)
	else:
		_occ_dirty_vals.append((int(e.uid) << 1) | (1 if e.is_box else 0))


func _occ_mark_clear() -> void:
	if _beat_act == null:
		return
	_occ_dirty_keys.append(0)
	_occ_dirty_vals.append(-1)


func _sync_occupied(full: bool) -> void:
	if _beat_act == null:
		return
	if full:
		var keys := PackedInt64Array()
		var vals := PackedInt64Array()
		keys.append(0)
		vals.append(-1)
		for cell: Vector2i in _occupied.keys():
			var o = _occupied[cell]
			if o == null or int(o.uid) <= 0:
				continue
			keys.append((int(cell.x) << 32) | (int(cell.y) & 0xffffffff))
			vals.append((int(o.uid) << 1) | (1 if o.is_box else 0))
		_beat_act.apply_deltas([keys, vals])
	elif not _occ_dirty_keys.is_empty():
		_beat_act.apply_deltas([_occ_dirty_keys, _occ_dirty_vals])
	_occ_dirty_keys.clear()
	_occ_dirty_vals.clear()


func _init_detector() -> void:
	if _beat_detect != null or force_gdscript_detect or not use_native_detect:
		return
	# 占格镜像只有动作路径那一份：没有它就等于没有镜像，检测器无从查格
	if _beat_act == null:
		return
	if not ClassDB.class_exists("SWBeatDetect"):
		return
	var gs: Vector2i = SWDefine.GRID_SIZE
	_det_offsets.resize(8)
	for i in 8:
		var v: Vector2i = DIR8_VECS[i] * gs
		_det_offsets[i] = (int(v.x) << 32) | (int(v.y) & 0xffffffff)
	var det = ClassDB.instantiate("SWBeatDetect")
	if det == null:
		return
	# 共用动作路径那份占格镜像：动作每拍都在改表，两份额外同步比查询本身更贵
	det.set_cell_source(_beat_act)
	_beat_detect = det


# 批量检测器不可用时的兜底：把 GDScript 内联检测重跑一遍（罕见路径）
func _detect_batch_slow(ents: Array) -> void:
	var vecs: Array[Vector2i] = DIR8_VECS
	var gs: Vector2i = SWDefine.GRID_SIZE
	for e: SWRobotEntity in ents:
		var grp = e.batch_grp
		if grp == null:
			continue
		var bit: int = e.batch_bit
		var m: int = grp.dir_mask_by_bit[bit]
		var dir: int = ((m & 1) << 2) | (m & 2) | ((m & 4) >> 2)
		var v: Vector2i = vecs[(int(e.dir) * 2 + dir) & 7]
		var other = _occupied.get(e.grid_pos + v * gs, null)
		var item: int = 0
		if other != null:
			item = ACTIONS.ITEM_BOX if other.is_box else (ACTIONS.ITEM_LED if other.is_led else (ACTIONS.ITEM_MCU if other.is_io else ACTIONS.ITEM_ROBOT))
		grp._codes[bit] = (dir << ACTIONS.ITEM_BITS) | item

#上升沿相位：跑完 0→1 的两次 tick、读输出、落高相位样本。
#**不动作**：旋转/移动要等下降沿相位（action 依赖的输出此刻刚稳定，
#但时序图上「输出有效」这一段应当从上升沿画到下降沿，所以留到低相位执行）。
#region 数据链物品（LED / MCU）
# 两种物品都不是机器人：不推进位置、不进动作表、不进位平面批量，每拍只做一件事——
# 跑自己绑的那条电路，按约定的接口名读结果。
#
# 数据怎么流：
#   MCU.data_out ──→ 右邻 LED 的 led_in ──→ LED 电路 ──→ led_out_0..2 决定显示色
#                                        └─→ data_out ──→ 再往右转发（级联）
# 「左边」= 同一行、左边一格（格子坐标 -GRID_SIZE.x）；没有左邻居时 led_in 恒 0。
#
# 为什么 led_in 与方向口一样是**同拍**：早先取「上一拍」的 data_out 是为了避开
# 「按数组顺序现算现传 -> 传播速度取决于摆放顺序」，结果它比方向口整整慢一拍，
# 同一个 MCU 喂过来时两条轨在时序图上对不上。
# 现在改成两遍：先让每台跑完自己这一拍拿到 data_out，快照后再统一推给右邻，
# 写完补一次组合求值。顺序无关仍然成立，而**级联依旧每拍推一格** ——
# 推出去的是快照（本拍开跑时的值），不是补算之后的值。
# 灯珠按电路里的 led_out_0..2 取显示色；只有真的变色才改 tint（改一次就要重铺一台实例）。
# 每拍走两次：IO 环节一次，方向信号写进来之后再补一次（否则要等下一拍才亮）
func _refresh_led_color(e, b, masks: Dictionary = {}) -> void:
	if e == null or b == null:
		return
	# 批量台优先走整字掩码（masks 是本次遍历共用的缓存字典，_out_bits_masked 会自己填）。
	# 不能先判 masks.is_empty()：级联路径 / 循环首台时 masks 还是空的，先前那样会直接
	# 落到 bundle.read_output_bits —— 批量台的 bundle 是共享模板，读到恒 0，颜色永远灭。
	var bits: int = _out_bits_masked(e, ACTIONS.LED_OUT_NAMES, masks)
	if bits < 0:
		bits = b.read_output_bits(ACTIONS.LED_OUT_NAMES)
	var idx: int = ACTIONS.led_color_index(bits)
	if idx != e.led_color:
		e.led_color = idx
		_apply_led_color(e, idx)


# 渲染帧刷色（led_color_at_render_enabled）：帧末从批量组当前输出字取色，统一刷一次。
# 与逐拍 _refresh_led_color 同口径（同色早退、变色才改 tint），只是触发时机从每拍挪到每帧。
# 一帧多拍时只刷一次（省 p2 的逐台 3 名掩码读）；高 clk 下收益最大。
func refresh_led_colors_at_render() -> void:
	if _io_ents.is_empty():
		return
	# P7：颜色已由子线程算好随快照交上来（_io_runner_poll 里直接改 tint），
	# 这里再逐台读平面是重复劳动。
	if _io_runner_live():
		return
	var masks: Dictionary = {}
	for e: SWRobotEntity in _io_ents:
		if e == null or not e.alive or e.bundle == null or not e.is_led:
			continue
		_refresh_led_color(e, e.bundle, masks)
		perf_led_color_render += 1


# 查询时懒计算当前显示色（不改 tint、不动 led_color 缓存）：刷色移到渲染帧后，
# led_color 缓存只在帧末更新，面板/存档要读「此刻」的色就现算一次，保证可观测不滞后。
func _led_color_index_now(e) -> int:
	if e == null or e.bundle == null:
		return 0
	var bits: int = -1
	if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
		# 批量台的输出在组平面上，而 runner live 时平面是按需交还的：不先 ensure
		# 就会读到上一次 dump 的旧值（面板/存档看到的色比 reality 滞后）。
		_io_planes_ensure()
		var masks: Dictionary = {}
		bits = _out_bits_masked(e, ACTIONS.LED_OUT_NAMES, masks)
	if bits < 0:
		bits = e.bundle.read_output_bits(ACTIONS.LED_OUT_NAMES)
	return ACTIONS.led_color_index(bits)


# 整组一次读出「某个名字在 64 位上的取值」，逐台只做一次移位。
# 返回 -1 表示这台没法走掩码（不是批量台 / 位号越界），调用方自己退回逐台读。
func _out_mask_of(e, name: String, masks: Dictionary) -> int:
	if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
		return -1
	var bit: int = int(e.io_slot.bit)
	if bit < 0 or bit >= 64:
		return -1
	var g = e.io_batch
	var mm = masks.get(g, null)
	if mm == null:
		mm = {}
		masks[g] = mm
	var mv = mm.get(name, null)
	if mv == null:
		mv = g.call("output_mask", name)
		mm[name] = mv
	return int((int(mv) >> bit) & 1)


func _out_level_masked(e, name: String, masks: Dictionary) -> int:
	# P4 hoist：批量台直接取组掩码字典一次 + 一次移位，不再经 _out_mask_of 的
	# 逐次实体校验/字典查找函数调用层（io_p2 热点）。非批量/位越界回退逐口读，语义不变。
	if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
		var bit: int = int(e.io_slot.bit)
		if bit >= 0 and bit < 64:
			var g = e.io_batch
			var mm = masks.get(g, null)
			if mm == null:
				mm = {}
				masks[g] = mm
			var mv = mm.get(name, null)
			if mv == null:
				mv = g.call("output_mask", name)
				mm[name] = mv
			return (int(mv) >> bit) & 1
	if e.bundle == null:
		return 0
	return 1 if int(e.bundle.output_level(name)) != 0 else 0


# 多个输出名按 names 顺序拼成位掩码（与 bundle.read_output_bits 的位序一致）
func _out_bits_masked(e, names: Array, masks: Dictionary) -> int:
	if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
		return -1
	var bit: int = int(e.io_slot.bit)
	if bit < 0 or bit >= 64:
		return -1
	# P4 hoist：组掩码字典只取一次，逐名只做 mm.get + 移位（早先每名都重入
	# _out_mask_of 再校验实体 + 重取 masks[g]，88 台×3 名纯浪费）。
	var g = e.io_batch
	var mm = masks.get(g, null)
	if mm == null:
		mm = {}
		masks[g] = mm
	var m: int = 0
	for i in names.size():
		var nm: String = str(names[i])
		var mv = mm.get(nm, null)
		if mv == null:
			mv = g.call("output_mask", nm)
			mm[nm] = mv
		if (int(mv) >> bit) & 1 != 0:
			m |= 1 << i
	return m


# P1 自治段快进：整组 IO 电路一次跳 n_beats 拍，成功返回 true（调用方跳过逐拍循环）。
# 安全前提（任一不满足即返回 false 回退逐拍，绝不静默算错）：
#   开关开 + 拍数够；无机器人逐拍动作；无方向链；LED 无左邻 data_out 耦合；
#   全部 IO 走批量；每组 SWGroupFastForward.prepare 通过（纯同步、输入冻结、非纹波）。
# 每次现 prepare（不跨帧缓存）：输入可能随玩家操作变，靠 n_beats>=io_ff_min_beats 摊薄成本。
func try_fast_forward_io(n_beats: int) -> bool:
	if not io_fast_forward_enabled or n_beats < io_ff_min_beats:
		return false
	if _io_ents.is_empty():
		return false
	for e in _entities:
		if e != null and not e.is_io and e.bundle != null:
			return false
	if not _dir_ents.is_empty():
		return false
	var left_off: Vector2i = Vector2i(-SWDefine.GRID_SIZE.x, 0)
	var grps: Array = []
	for e in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
			return false
		if e.is_led and _occupied.get(e.grid_pos + left_off, null) != null:
			return false
		if not grps.has(e.io_batch):
			grps.append(e.io_batch)
	if grps.is_empty():
		return false
	var ffs: Array = []
	for g in grps:
		var ff = IO_FF.new()
		if not ff.prepare(g):
			return false
		ffs.append(ff)
	for ff in ffs:
		if not ff.advance(n_beats):
			return false
	perf_ff_beats += n_beats
	# 跳完刷新一次可观测输出（颜色/data_out），与逐拍末低相位同口径
	var masks: Dictionary = {}
	for e in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, e.bundle, masks)
		e.data_out = _out_level_masked(e, ACTIONS.DATA_OUT_NAME, masks)
		e.beat_ticks += n_beats
	return true


# P2 扩展：耦合链周期快进入口。返回 true 表示已精确前进 n_beats 拍（实跑或虚拟跳），
# 调用方 beat_count += n_beats 并跳过逐拍循环；false 表示一拍没动，走逐拍。
# 占格代次变（加删/移动/换绑）→ reset 引擎重新检测。默认关灰度。
func try_chain_fast_forward(n_beats: int) -> bool:
	if not chain_ff_enabled or n_beats <= 0:
		return false
	if _chain_ff == null:
		_chain_ff = CHAIN_FF.new()
		_chain_ff.sys = self
	if _chain_ff._last_gen != _dir_gen:
		_chain_ff.reset()
		_chain_ff._last_gen = _dir_gen
	var ok: bool = _chain_ff.advance(n_beats)
	if ok:
		perf_chain_ff_jumped = _chain_ff.perf_jumped
		chain_ff_last_virtual = _chain_ff.last_advance_jumped
	else:
		chain_ff_last_virtual = 0
	return ok


# 回填快照后刷新可观测输出（颜色/data_out），不含 beat_ticks/trace（虚拟拍另计）。
# 与 _step_io_ents 第二遍的读值逻辑同口径，只是不记拍号/不落样本。
func _chain_refresh_outputs() -> void:
	var masks: Dictionary = {}
	for e in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, e.bundle, masks)
		e.data_out = _out_level_masked(e, ACTIONS.DATA_OUT_NAME, masks)


func _step_io_ents() -> void:
	if _io_ents.is_empty():
		return
	# 本拍要落低相位样本的台（上拍若因为改配置没走到下降沿，残留一次也在这里清掉）
	_io_trace.clear()
	_io_full_phase_done = false
	# 主线程集/退役组表按占格代次重建（分屏接管换了 bundle → _dir_gen 已 +1）
	if _io_beat_gen != _dir_gen:
		_io_beat_build()
	# P7 后台整拍：IO 链已交给子线程一直跑，主线程这半拍不再写 clk / 求值 / 推方向链
	# （那些都在子线程内部的扁平表里做完了）。
	# **不要在这里应用快照**：快照搬运是 O(台数) 的 GDScript 记账（32 MCU + 256 LED
	# 实测 ~0.6ms/次），按相位搬等于每拍搬两次；高 clk 下它会把物理帧预算吃穿，
	# 触发节拍器自动降频 —— 表现就是「clk 调到 1kHz 以上，实际还是卡在一两百 Hz」。
	# 帧末 _io_runner_frame 统一 poll 一次就够：中间拍的 _lvl 差额由 runner 累积，
	# 颜色/data_out 只需要渲染帧的那一份。
	if _io_runner_live():
		# 退役组（分屏接管的活电路所在整组）与散台不归子线程，主线程每相位仍要跑
		_step_io_main_high()
		_io_full_phase_done = true
		return
	# 后台生成中：批量表整体暂停（不跑旧表、也不触发 P6 同步重建），
	# 等生成完的下一帧统一起步 —— 这就是「生成完毕以后再开始运行」。
	# 主线程集照跑：组平面归主线程（runner 已停表交还），编辑中的电路不能冻。
	if _io_runner_compiling:
		_step_io_main_high()
		_io_full_phase_done = true
		return
	# runner 停表（关开关 / 建表失败 / 子线程退出）：平面与 _lvl 交还 GDScript 路径
	if _io_runner_on:
		_io_runner_shutdown()
	# 灰度切回：整拍期间 slot._lvl 没维护，先回灌再走逐台（已在 _io_beat_full 失败分支处理）
	if _io_full_was_on and not io_beat_full_enabled:
		_io_full_sync_back()
	# P6 整拍 + 实体镜像（灰度）：一次调用跑完 写 clk → 逐组求值 → 读输出 →
	# 方向链推送 → p3 推格 → 脏组回算。成功则本相位的 dir/flush 都不再跑。
	# 有主线程集时禁用（C++ 表只含非退役组，退役组得逐台跑，两边不能混）。
	if io_beat_full_enabled and _io_beat_solo.is_empty() and _io_beat_full(true):
		_io_full_phase_done = true
		_io_full_was_on = true
		return
	if _io_full_was_on:
		_io_full_sync_back()
	# P5 原生整拍（灰度，默认关）：p1「逐台写 clk + 组求值」+ p2「读输出刷色/data_out」
	# 合成每组一次 C++ 调用。前提不满足（有非批量台/原生没就绪）时返回 false，
	# 整拍回退到下面的逐台路径 —— 绝不混跑（混跑会让环电路多求值一次）。
	if io_beat_native_enabled and _io_beat_solo.is_empty() and _io_beat_p1p2():
		var t3: int = Time.get_ticks_usec() if io_perf_split else 0
		_io_push_ledin()
		if io_perf_split:
			perf_io_p3_us += Time.get_ticks_usec() - t3
		return
	# 本相位要推进的批量组：同一个组只 tick 一次（整组一次位运算算完所有台）
	var grps: Array = []
	# 第一遍：每台写 clk。批量台只写自己那一位，求值留给组统一做
	var _p_t: int = Time.get_ticks_usec() if io_perf_split else 0
	for e: SWRobotEntity in _io_ents:
		var b = e.bundle
		if b == null:
			continue
		# 一个完整拍 = clk 拉低跑一遍 + 拉高跑一遍（寄存器在上升沿锁存）。
		# clk 拉低那一次求值挪到了低相位（见 _step_io_low）：那样每台恒 2 次求值/拍，
		# 与「有没有被时序图观测」无关 —— 早先在这里补算，会让被观测的那台多算一次。
		b.set_input("clk", 1)
		if e.io_slot != null and e.bundle == e.io_slot:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
		# 组合环路/寄存器级联的收敛已经在 tick_fast() 内部做掉（见 SWCircuitBundle），
		# 这里不再另调 settle：多分组电路（SWCircuitSet）根本不转发它，外面调等于空转
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	if io_perf_split:
		perf_io_p1_us += Time.get_ticks_usec() - _p_t
		_p_t = Time.get_ticks_usec()
	# 第二遍：读本拍结果（批量台读的就是组刚算完的那一位）
	# masks：整组一次读出「某个名字在 64 位上的取值」，逐台只做一次移位 ——
	#   否则每台每个名字都要走一遍「名字 -> 平面下标」的字典查找
	# 级联批量（灰度）：p2+p3 合成一遍，组掩码 hoist、led_in 走组输入平面比对。
	# 有主线程集时回退普通路径（退役组要逐台读输出）。
	if io_cascade_batch_enabled and _io_beat_solo.is_empty():
		_io_p2p3_batch()
		if io_perf_split:
			perf_io_p2_us += Time.get_ticks_usec() - _p_t
			perf_io_p3_us += 0
		return
	var masks: Dictionary = {}
	# P3 剩余：本拍已判定「整组颜色输出未变」的批量组（每组只算一次签名）
	var refresh_stable_grps: Dictionary = {}
	for e: SWRobotEntity in _io_ents:
		var b = e.bundle
		if b == null:
			continue
		# LED 读 3 位颜色；只有真的变色才改 tint（改一次就要重铺一台实例）
		# 刷色移到渲染帧（灰度）：开则本拍不算颜色，留到 _flush_visual 统一刷
		if e.is_led and not led_color_at_render_enabled:
			# P3 剩余事件化：批量台整组颜色输出本拍未变 + 占格代次未变 → 颜色必然
			# 不变，跳过逐台 3 名掩码读（_refresh_led_color 内部本就同色早退，等价）。
			var skip_color: bool = false
			if io_refresh_event_driven_enabled and e.io_slot != null and b == e.io_slot and e.io_batch != null:
				var bit: int = int(e.io_slot.bit)
				if bit >= 0 and bit < 64:
					if not refresh_stable_grps.has(e.io_batch):
						refresh_stable_grps[e.io_batch] = _io_group_refresh_stable(e.io_batch, masks)
					skip_color = bool(refresh_stable_grps[e.io_batch])
			if skip_color:
				perf_io_refresh_skipped += 1
			else:
				_refresh_led_color(e, b, masks)
		# 本拍算出来的 data_out：既留给右邻推格，也记在实体上给存档/面板看
		e.data_out = _out_level_masked(e, ACTIONS.DATA_OUT_NAME, masks)
		e.beat_ticks += 1
		# 上升沿样本。数据链物品没有 move/rotation（两条基础轨恒 0），但 clk 与
		#    data_out 这些轨必须真的落样本 —— 否则时序图永远停在 "no beat yet"、
		#    拍数不涨，等于这两个物品的电路完全不可观测
		if e.trace_active:
			e.push_phase_high(0, 0)
			_io_trace.append(e)
	# 第三遍：本拍的 data_out 往右推一格（写右邻的 led_in）。
	if io_perf_split:
		perf_io_p2_us += Time.get_ticks_usec() - _p_t
		_p_t = Time.get_ticks_usec()
	_io_push_ledin()
	if io_perf_split:
		perf_io_p3_us += Time.get_ticks_usec() - _p_t


# p3：本拍的 data_out 往右推一格（写右邻的 led_in）。高相位专用，两条路径共用。
# 全部跑完再统一推，所以传播速度与实体数组顺序无关；
# 推的是 p2 刚落的 data_out（不是补算之后的），级联才会「每拍往前一格」。
func _io_push_ledin() -> void:
	if _io_ents.is_empty():
		return
	var left_off: Vector2i = Vector2i(-SWDefine.GRID_SIZE.x, 0)
	for e: SWRobotEntity in _io_ents:
		if not e.is_led or e.bundle == null:
			continue
		var src = _occupied.get(e.grid_pos + left_off, null)
		var din: int = int(src.data_out) if src != null else 0
		if int(e.bundle.input_level(ACTIONS.LED_IN_NAME)) == din:
			continue
		e.bundle.set_input(ACTIONS.LED_IN_NAME, din)
		# 写完不立刻求值，只标脏：本相位末统一刷一次（见 _flush_io_dirty）。
		# 早先每个真的翻了的接收方都补一次整表求值，一台一拍能补十几次
		_mark_io_dirty(e)


# ===== P5 原生整拍记账（io_beat_native_enabled，默认关）=====
# 台→组拓扑表，按 _dir_gen 缓存：批量组 → 成员台、成员位号、是否 LED。
# 这类拓扑只在加删/移动/换绑时变（与方向链同一批递增点），所以跟 _dir_glue 一样按代次缓存
# —— 早先每拍现查 io_slot/io_batch + 数组 has() 去重，126 台就是 126 次字典 + 线性查找。
func _io_beat_build() -> void:
	_io_beat_gen = _dir_gen
	_io_beat_groups = []
	_io_beat_solo = []
	_io_beat_solo_set = {}
	_io_beat_solo_grps = {}
	_io_beat_all_batch = true
	# ① 退役组：有台被外部换了 bundle（分屏接管的活电路适配器）的整组。
	#    散台（io_slot == null）没有组可退役，它本来就走主线程。
	for e: SWRobotEntity in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		if e.io_slot != null and e.io_batch != null and e.bundle != e.io_slot:
			_io_beat_solo_grps[e.io_batch] = true
	# ①.5 传播闭包：退役组的输出要往别的组推时，主线程不能写仍归子线程的表内平面
	#（方向链/数据链都是写接收方的输入口）—— 把那侧的组一并退休，同一条链整段由
	# 主线程推。不传播的话跨组那一格只能冻结：表现就是「分屏一接管某台，它驱动的
	# 整片 LED 全停」。只沿「退役组 → 非退役组」传播；反向（表内 → 退役）是
	# 「读表内平面 + 写退役组」，无冲突，不传播。
	if not _io_beat_solo_grps.is_empty():
		_io_beat_propagate_solo()
	var by_g: Dictionary = {}
	for e: SWRobotEntity in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		# 退役组台 + 散台：不进组表，由主线程逐相位跑
		if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null \
				or _io_beat_solo_grps.has(e.io_batch):
			_io_beat_solo.append(e)
			_io_beat_solo_set[e] = true
			continue
		var g = e.io_batch
		var rec = by_g.get(g, null)
		if rec == null:
			rec = {"g": g, "ents": [], "bits": PackedInt32Array(), "leds": PackedByteArray(), "leds_zero": PackedByteArray()}
			by_g[g] = rec
			_io_beat_groups.append(rec)
		rec["ents"].append(e)
		rec["bits"].append(int(e.io_slot.bit))
		rec["leds"].append(1 if e.is_led else 0)
	for rec in _io_beat_groups:
		var z := PackedByteArray()
		z.resize(rec["ents"].size())
		rec["leds_zero"] = z
		# 胶水/名字平面表提前建：建失败就把本代次整段标成不可用，不等到 p1p2 里半途失败
		if not rec["g"].call("beat_ready"):
			_io_beat_all_batch = false


# 退役组的传播闭包：沿方向链（输出口 → 邻居输入口）与数据链（data_out → 右邻 LED 的
# led_in）把「下游组」一并退休。子线程的组平面只能由它自己写，主线程写表内平面会与
# runner 抢同一张缓冲；要把退役组的信号传进仍在表内的组，那条边就只能冻结 —— 表现
# 就是分屏一接管某台，它驱动的整片 LED 全停。整段链退休后由 _step_io_main_high/low
# 每相位把两侧都推一遍，链路完整（性能代价：编辑期间整片链回主线程，正确性优先）。
# 只在 _io_beat_build（占格代次变化）时跑，稳态零开销。
func _io_beat_propagate_solo() -> void:
	# 台 → 组：只有批量台有共享平面；散台/非批量台的写入不经过组平面，不参与传播
	var grp_of: Dictionary = {}
	for e: SWRobotEntity in _io_ents:
		if e == null or not e.alive or e.bundle == null:
			continue
		if e.io_slot != null and e.io_batch != null:
			grp_of[e] = e.io_batch
	if grp_of.is_empty():
		return
	var right_off: Vector2i = Vector2i(SWDefine.GRID_SIZE.x, 0)
	var grew: bool = true
	while grew:
		grew = false
		for e: SWRobotEntity in _io_ents:
			if e == null or not e.alive or not grp_of.has(e):
				continue
			# 只从退役组出发（新退休的组会进 while 下一轮再扫）
			if not _io_beat_solo_grps.has(grp_of[e]):
				continue
			# 数据链：本台的 data_out 往右推一格写右邻 LED 的 led_in（见 _io_push_ledin）
			var right = _occupied.get(e.grid_pos + right_off, null)
			if right != null and right != e and right.is_led and grp_of.has(right) \
					and not _io_beat_solo_grps.has(grp_of[right]):
				_io_beat_solo_grps[grp_of[right]] = true
				grew = true
			# 方向链：本台输出口 → 四邻里带目录口的邻居输入口
			if not e.has_dir_io:
				continue
			if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
				_build_dir_links(e)
			for ln in e.dir_links:
				var other = ln[0]
				if other == null or not other.alive or not grp_of.has(other):
					continue
				var og = grp_of[other]
				if not _io_beat_solo_grps.has(og):
					_io_beat_solo_grps[og] = true
					grew = true


# ===== P7 主线程集：退役组 + 散台，每相位由主线程自己跑 =====
# 为什么退役组不能交给子线程：组共享一整张位平面，runner 表里只含非退役组；
# 退役组不在表里 → 平面归主线程 → 组 tick 和读写都不会与子线程冲突。
# 散台（io_slot == null）本来就走逐台路径，这里一并处理。
# 普通场景两个函数都不会被调（_io_beat_solo 空）。
func _step_io_main_high() -> void:
	if _io_beat_solo.is_empty():
		return
	var grps: Array = []
	for e: SWRobotEntity in _io_beat_solo:
		var b = e.bundle
		if b == null:
			continue
		b.set_input("clk", 1)
		if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	var masks: Dictionary = {}
	for e: SWRobotEntity in _io_beat_solo:
		var b = e.bundle
		if b == null:
			continue
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, b, masks)
		e.data_out = _out_level_masked(e, ACTIONS.DATA_OUT_NAME, masks)
		e.beat_ticks += 1
		if e.trace_active:
			e.push_phase_high(0, 0)
			_io_trace.append(e)
	_io_push_ledin_main()


# 主线程集的 p3：本拍的 data_out 往右推一格（只写主线程集内的接收方）。
# 跨组那一格（退役组 → 子线程表内台）不能写：会与子线程同时写同一张平面；
# 方向链的跨组方向同样只保留「表内 → 退役」一侧（读平面安全，写退役组安全）。
func _io_push_ledin_main() -> void:
	if _io_beat_solo.is_empty():
		return
	var left_off: Vector2i = Vector2i(-SWDefine.GRID_SIZE.x, 0)
	for e: SWRobotEntity in _io_beat_solo:
		if not e.is_led or e.bundle == null:
			continue
		var src = _occupied.get(e.grid_pos + left_off, null)
		var din: int = int(src.data_out) if src != null else 0
		if int(e.bundle.input_level(ACTIONS.LED_IN_NAME)) == din:
			continue
		e.bundle.set_input(ACTIONS.LED_IN_NAME, din)
		_mark_io_dirty(e)


# 主线程集低相位：clk 落 0 + 就地求值一次（与 _step_io_low 逐台路径同口径），
# 然后把本拍落了高相位样本的台补上低相位样本。
func _step_io_main_low() -> void:
	var grps: Array = []
	for e: SWRobotEntity in _io_beat_solo:
		var b = e.bundle
		if b == null:
			continue
		b.set_input("clk", 0)
		if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	for e: SWRobotEntity in _io_trace:
		if e == null or not e.alive:
			continue
		if e.trace_active:
			e.push_phase_low(0, 0, 0)
	_io_trace.clear()


# 原生整拍 p1+p2：每批量组一次 tick_beat（写 clk + 求值 + 读输出），再逐台回写实体。
# 返回 false = 本拍不能用原生（有非批量台 / 胶水没就绪），调用方整拍回退逐台。
func _io_beat_p1p2() -> bool:
	if _io_beat_gen != _dir_gen:
		_io_beat_build()
	if not _io_beat_all_batch or _io_beat_groups.is_empty():
		return false
	var t0: int = Time.get_ticks_usec() if io_perf_split else 0
	# 阶段一：逐组写 clk + 求值 + 读输出。组间没有输出→输入连接（不同模板互不接线），
	# 所以逐组「写 clk 再求值」安全；组内「先全部写位、再统一求值」由 tick_beat 内部保证。
	var gl: Array = []
	for rec in _io_beat_groups:
		var g = rec["g"]
		g.native_tick_enabled = io_native_glue_enabled
		var ret: PackedInt32Array = g.tick_beat(rec["bits"], rec["leds"], 1)
		if ret.size() != int(rec["ents"].size()) * 2:
			# 预检已保证不会走到这儿（tick_beat 的校验全在写平面之前，失败时平面没被动过）
			push_error("SWIoBatch.tick_beat 高相位失败：平面尺寸/就绪校验没过")
			return false
		gl.append(ret)
		perf_io_beat_native += 1
	if io_perf_split:
		perf_io_p1_us += Time.get_ticks_usec() - t0
		t0 = Time.get_ticks_usec()
	# 阶段二：回写实体（data_out 全部台，颜色只真变了才落 tint）
	for gi in _io_beat_groups.size():
		var rec = _io_beat_groups[gi]
		var ret: PackedInt32Array = gl[gi]
		var ents: Array = rec["ents"]
		for i in ents.size():
			var e: SWRobotEntity = ents[i]
			if e == null or not e.alive:
				continue
			var ci: int = int(ret[i * 2])
			if ci >= 0 and not led_color_at_render_enabled and ci != e.led_color:
				e.led_color = ci
				_apply_led_color(e, ci)
			e.data_out = int(ret[i * 2 + 1])
			e.beat_ticks += 1
			# 上升沿样本（与逐台路径同口径）
			if e.trace_active:
				e.push_phase_high(0, 0)
				_io_trace.append(e)
	if io_perf_split:
		perf_io_p2_us += Time.get_ticks_usec() - t0
	return true


# 原生整拍低相位：clk=0 + 组求值（不读输出不刷色，leds 全 0），返回 false 回退逐台。
func _io_beat_low() -> bool:
	if _io_beat_gen != _dir_gen:
		_io_beat_build()
	if not _io_beat_all_batch or _io_beat_groups.is_empty():
		return false
	for rec in _io_beat_groups:
		var g = rec["g"]
		g.native_tick_enabled = io_native_glue_enabled
		var ret: PackedInt32Array = g.tick_beat(rec["bits"], rec["leds_zero"], 0)
		if ret.is_empty():
			push_error("SWIoBatch.tick_beat 低相位失败：平面尺寸/就绪校验没过")
			return false
		perf_io_beat_native += 1
	return true


# ===== P6 整拍 + 实体镜像（io_beat_full_enabled，默认关）=====
# 建表（两段式：静态半按实体集合代次 + 动态半按 _dir_gen 各自缓存）。
# 返回 false = 本 (实体集合代次, _dir_gen) 不能用整拍，调用方走原路径。
# 表的内容见 SWBeatGlue.setup 注释；这里只负责「从实体/批量组搬出扁平表」。
# 只用每台自己的 io_slot.input_seg/output_seg（与 set_input/output_level 同一份缓存），
# 所以「名字→平面段」的口径天然与逐台路径一致，不存在两套解析。
func _io_full_prepare() -> bool:
	# 静态半：实体集合代次 + 每组 gen 都没变 → 复用上次搬好的表（失败结论一并复用）
	if _io_full_static_gen != _io_full_ent_gen or not _io_full_gens_valid():
		_io_full_static_gen = _io_full_ent_gen
		_io_full_static_ok = _io_full_prepare_static()
		_io_full_dir_gen = -1  # 静态半换了 → 台号/组号含义都可能变，动态半必须重建
		_io_full_tables_gen = -1  # 后台生成路径的动态半缓存一并作废（两边共用静态半）
		_io_full_links = []
	if not _io_full_static_ok:
		_io_full_ok = false
		return false
	# 动态半：方向链 + 左邻只随占格变（移动/推箱/换绑/增删），几十条 link 的量级
	if _io_full_dir_gen != _dir_gen:
		_io_full_dir_gen = _dir_gen
		_io_full_ok = _io_full_prepare_links()
	return _io_full_ok


# 静态半：组 / 子电路 / 台→组/位号 / 名字→平面段 / _lvl 初值。只在实体集合变了时搬一次。
func _io_full_prepare_static() -> bool:
	_io_full = null
	_io_full_static = []
	_io_full_ent_index = {}
	_io_full_ent_group = PackedInt32Array()
	_io_full_gsub = PackedInt32Array()
	_io_full_ents = []
	_io_full_groups = []
	_io_full_gens = PackedInt32Array()
	_io_full_words = PackedInt32Array()
	if not ClassDB.class_exists("SWBeatGlue"):
		return false
	if _io_beat_gen != _dir_gen:
		_io_beat_build()
	if not _io_beat_all_batch or _io_beat_groups.is_empty():
		return false
	var glues: Array = []
	var gsub := PackedInt32Array()
	var subw := PackedInt32Array()
	var ent_group := PackedInt32Array()
	var ent_bit := PackedInt32Array()
	var ent_led := PackedByteArray()
	var noff := PackedInt32Array()
	var npair := PackedInt32Array()
	var ents: Array = []
	var groups: Array = []
	var ent_index: Dictionary = {}  # 实体 instance_id → 台号
	gsub.append(0)
	# ① 组 + 子电路字数 + 台
	for gi in _io_beat_groups.size():
		var rec = _io_beat_groups[gi]
		var g = rec["g"]
		if not g.call("beat_ready"):
			return false
		var glue = g.get("_glue")
		if glue == null or not glue.is_ready():
			return false
		var n_sub: int = g.batches.size()
		if n_sub <= 0:
			return false
		var w: int = int(g.batches[0].words)
		if w <= 0:
			return false
		for bb in g.batches:
			if int(bb.words) != w:
				return false
			subw.append(w)
		gsub.append(gsub[gsub.size() - 1] + n_sub)
		glues.append(glue)
		groups.append(g)
		var sbase: int = gsub[gi]
		for e in rec["ents"]:
			if e == null or not e.alive or e.io_slot == null:
				return false
			ent_index[e.get_instance_id()] = ents.size()
			ents.append(e)
			ent_group.append(gi)
			ent_bit.append(int(e.io_slot.bit))
			ent_led.append(1 if e.is_led else 0)
			# 名字段 6 条：0=clk(输入) 1=data_out(输出) 2..4=led_out_0..2(输出) 5=led_in(输入)
			for k in 6:
				noff.append(npair.size())
				var seg: PackedInt32Array
				var nm: String
				if k == 0:
					nm = "clk"
					seg = e.io_slot.input_seg(nm)
				elif k == 1:
					nm = ACTIONS.DATA_OUT_NAME
					seg = e.io_slot.output_seg(nm)
				elif k < 5:
					nm = ACTIONS.LED_OUT_NAMES[k - 2]
					seg = e.io_slot.output_seg(nm)
				else:
					nm = ACTIONS.LED_IN_NAME
					seg = e.io_slot.input_seg(nm)
				# _lvl 初值不在这里抬：换绑/增减后可能隔几个相位才真建 glue，届时再现场抬
				# （_io_full_read_lvl0），否则静态半的初值会陈旧 → 把没变的口判成变。
				var si: int = 0
				while si + 1 < seg.size():
					npair.append(sbase + int(seg[si]))
					npair.append(int(seg[si + 1]))
					si += 2
	noff.append(npair.size())
	_io_full_static = [glues, gsub, subw, ent_group, ent_bit, ent_led, noff, npair]
	_io_full_ent_index = ent_index
	_io_full_ent_group = ent_group
	_io_full_gsub = gsub
	_io_full_ents = ents
	_io_full_groups = groups
	_io_full_words = subw
	var gens := PackedInt32Array()
	for g in groups:
		gens.append(int(g.gen))
	_io_full_gens = gens
	return true


# 动态半：方向链收发段 + p3 左邻 + 每 link 的 _lvl 初值。只随 _dir_gen 重算（几十条 link）。
# 首次（或静态半刚换）在 C++ 里 setup；之后只 update_links 换这一动半，台/组/名字段不重搬。
func _io_full_prepare_links() -> bool:
	if _io_full_static.size() < 8:
		return false
	var links: Array = _io_full_links_tables()
	if links.is_empty():
		return false
	if _io_full != null:
		return _io_full.update_links(links)
	var glue2 = ClassDB.instantiate("SWBeatGlue")
	if glue2 == null:
		return false
	# setup 布局：[0..7] 静态半、[8..17] 方向链/左邻/dlvl 初值、[18] lvl 初值（现场抬）
	if not glue2.setup(_io_full_static + links + [_io_full_read_lvl0()]):
		return false
	_io_full = glue2
	return true


# 只算动态半（方向链收发段 + p3 左邻 + dlvl 初值），不碰 glue ——
# 后台生成线程拿它和静态半拼成 setup 参数。返回空 = 本代次整拍不可用。
func _io_full_links_tables() -> Array:
	if _io_full_static.size() < 8:
		return []
	if _io_beat_gen != _dir_gen:
		_io_beat_build()
	# 方向口邻居缓存按代次先建（下面的「剩余 link」判定要用）
	for e in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
	# 方向链：有方向口就必须能整段原生（任一非批量 → 整拍不可用）。
	# 必须放在动态半（不能在静态半）：_ensure_dir_glue 重建的 _dir_link_meta 正是
	# lvl_link 回灌用的序号表，两份表的枚举顺序要逐条对齐，而它跟着 _dir_gen 走。
	# 主线程集（退役组/散台）的台与 link 不进 C++ 表（收发由主线程每相位推），
	# 跳过规则与 _ensure_dir_glue 逐条一致，顺序天然对齐。
	var has_links: bool = false
	for e in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io or _io_beat_solo_set.has(e):
			continue
		if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
			return []
		for ln in e.dir_links:
			var other0 = ln[0]
			if other0 == null or not other0.alive or _io_beat_solo_set.has(other0):
				continue
			has_links = true
			break
		if has_links:
			break
	# 有剩余 link 才需要 _ensure_dir_glue 成功（保证 _dir_link_meta 与 dlvl 同序）；
	# 一条都没有时返回空 link 表 —— C++ 接受 L=0，P7 照常能跑。
	if has_links and not _ensure_dir_glue():
		return []
	# ② 方向链（顺序与 _ensure_dir_glue / _step_dir_links 同源：遍历 _dir_ents 的 dir_links）
	var dlvl0 := PackedByteArray()  # 每 link 接收口 的 _lvl 初值
	var dsoff := PackedInt32Array()
	var dspair := PackedInt32Array()
	var dsbit := PackedInt32Array()
	var droff := PackedInt32Array()
	var drpair := PackedInt32Array()
	var drbit := PackedInt32Array()
	var drent := PackedInt32Array()
	var drid := PackedInt64Array()
	dsoff.append(0)
	droff.append(0)
	for e in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		# 主线程集：不在表内（方向口由 _step_dir_links_main_subset 每相位推）
		if _io_beat_solo_set.has(e):
			continue
		if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
			return []
		var sgi: int = int(_io_full_ent_index.get(e.get_instance_id(), -1))
		if sgi < 0:
			return []
		var sbase2: int = int(_io_full_gsub[int(_io_full_ent_group[sgi])])
		var sbit: int = int(e.io_slot.bit)
		for ln in e.dir_links:
			var other = ln[0]
			if other == null or not other.alive:
				continue
			# 跨到主线程集的 link：不进 C++ 表。
			#（退役→表内 会与子线程写同一张平面，冻结；表内→退役 由主线程读平面自己推）
			if _io_beat_solo_set.has(other):
				continue
			if other.io_slot == null or other.bundle != other.io_slot or other.io_batch == null:
				return []
			var in_name: String = str(ln[3])
			# 语义前提：方向 link 不能写 led_in（那个口归 p3 推格，两套 _lvl 合并不了）
			if in_name == ACTIONS.LED_IN_NAME:
				return []
			var rgi: int = int(_io_full_ent_index.get(other.get_instance_id(), -1))
			if rgi < 0:
				return []
			var seg_s: PackedInt32Array = e.io_slot.output_seg(str(ln[2]))
			var si2: int = 0
			while si2 + 1 < seg_s.size():
				dspair.append(sbase2 + int(seg_s[si2]))
				dspair.append(int(seg_s[si2 + 1]))
				si2 += 2
			dsoff.append(dspair.size())
			dsbit.append(sbit)
			var rbase: int = int(_io_full_gsub[int(_io_full_ent_group[rgi])])
			var seg_r: PackedInt32Array = other.io_slot.input_seg(in_name)
			var ri: int = 0
			while ri + 1 < seg_r.size():
				drpair.append(rbase + int(seg_r[ri]))
				drpair.append(int(seg_r[ri + 1]))
				ri += 2
			droff.append(drpair.size())
			drbit.append(int(other.io_slot.bit))
			drent.append(rgi)
			drid.append(int(ln[1]))
			dlvl0.append(int(other.io_slot._lvl.get(in_name, 255)))
	# ③ p3 左邻：只对 LED 台建；左邻不在表里（机器人/箱子/空）→ -1，等价 data_out 恒 0
	var left := PackedInt32Array()
	var left_off: Vector2i = Vector2i(-SWDefine.GRID_SIZE.x, 0)
	for e in _io_full_ents:
		if not e.is_led:
			left.append(-1)
			continue
		var src = _occupied.get(e.grid_pos + left_off, null)
		if src == null:
			left.append(-1)
		else:
			left.append(int(_io_full_ent_index.get(src.get_instance_id(), -1)))
	return [dsoff, dspair, dsbit, droff, drpair, drbit, drent, drid, left, dlvl0]


# 只建表（静态半 + 动态半 + lvl 初值），不创建/不更新 glue —— 供后台生成线程用。
# 缓存口径与 _io_full_prepare 同源：静态半按实体集合代次、动态半按 _dir_gen；
# 静态半重搬时两套 glue/缓存一起作废（台号/组号含义都可能变）。
# 返回空 = 本代次整拍不可用（调用方记 _io_runner_fail_gen 回退 P6/逐台）。
func _io_full_setup_tables() -> Array:
	if _io_full_static_gen != _io_full_ent_gen or not _io_full_gens_valid():
		_io_full_static_gen = _io_full_ent_gen
		_io_full_static_ok = _io_full_prepare_static()
		_io_full_dir_gen = -1
		_io_full_tables_gen = -1
		_io_full_links = []
	if not _io_full_static_ok:
		return []
	if _io_full_tables_gen != _dir_gen:
		_io_full_tables_gen = _dir_gen
		_io_full_links = _io_full_links_tables()
		_io_full_tables_ok = not _io_full_links.is_empty()
	if not _io_full_tables_ok or _io_full_links.is_empty():
		return []
	return _io_full_static + _io_full_links + [_io_full_read_lvl0()]


# 每台×6 个名字的 _lvl 现值（255 = 没写过），只在真建 glue 时抬一次。
# 为什么不在静态半里提前抬：静态半可能先建成而 glue 因方向链不可用而没建，
# 期间走的是逐台路径、_lvl 一直在变；等几个相位后真正 setup 时那份初值就陈旧了，
# 会把「本来没变」的口判成变 → 多标脏 = 环电路多求值一次。
func _io_full_read_lvl0() -> PackedByteArray:
	var names: Array = _io_full_names
	var lv := PackedByteArray()
	lv.resize(_io_full_ents.size() * 6)
	var i: int = 0
	for e in _io_full_ents:
		for k in 6:
			lv[i] = int(e.io_slot._lvl.get(names[k], 255))
			i += 1
	return lv


# 组扩容/重建（batch 数组变了）也要重建整拍表：gen 比一次就够
func _io_full_gens_valid() -> bool:
	if _io_full_gens.size() != _io_full_groups.size():
		return false
	for i in _io_full_groups.size():
		if int(_io_full_groups[i].gen) != int(_io_full_gens[i]):
			return false
	return true


# 灰度切回逐台路径：整拍期间 GDScript 的 slot._lvl 完全没维护，而逐台路径的早退
# （input_level / push_input_raw）全看它。不回灌就会拿陈旧电平做判断：
#   镜像说「已是一样」→ 漏推一拍；镜像说「不一样」→ 重复写 + 多标脏（环多求值一次）。
# 回灌完把整拍表作废：下次再切回整拍时用回灌后的 _lvl 重建，镜像从真值起步。
func _io_full_sync_back() -> void:
	_io_full_was_on = false
	if _io_full == null:
		return
	var st: Array = _io_full.dump_lvl()
	_io_full = null
	_io_full_ok = false
	# 连静态半一起作废：下次切回整拍要重新抬 lvl0（回灌后的真值）与连表
	_io_full_static = []
	_io_full_static_ok = false
	_io_full_static_gen = -1
	_io_full_dir_gen = -1
	_io_full_tables_gen = -1
	_io_full_tables_ok = false
	_io_full_links = []
	_io_full_gens = PackedInt32Array()
	if st.size() < 2:
		return
	var elv: PackedByteArray = st[0]
	var dlv: PackedByteArray = st[1]
	var names: Array = _io_full_names
	var ne: int = _io_full_ents.size()
	for i in ne:
		var e = _io_full_ents[i]
		if e == null or not e.alive or e.io_slot == null:
			continue
		for k in 6:
			var idx: int = i * 6 + k
			if idx >= elv.size():
				break
			var v: int = int(elv[idx])
			if v != 255:
				e.io_slot._lvl[names[k]] = v
	var nl: int = mini(_dir_link_meta.size(), dlv.size())
	for li in nl:
		var v2: int = int(dlv[li])
		if v2 == 255:
			continue
		var meta: Array = _dir_link_meta[li]
		var o = meta[0]
		if o != null and o.alive and o.io_slot != null:
			o.io_slot._lvl[str(meta[1])] = v2


# 一相位整拍：等价「_step_io_ents / _step_io_low + _step_dir_links + _flush_io_dirty」。
# high = 高相位（算颜色全量 / 读 data_out / 涨拍数 / 推 led_in），低相位只补脏台颜色。
# 返回 false = 不可用（建表失败/尺寸没对上），调用方整相位回退逐台，绝不混跑。
func _io_beat_full(high: bool) -> bool:
	if not _io_full_prepare():
		return false
	var t0: int = Time.get_ticks_usec() if io_perf_split else 0
	var n_sub: int = _io_full_words.size()
	var planes: Array = []
	planes.resize(n_sub * 9)
	var steadies := PackedByteArray()
	steadies.resize(n_sub)
	var si: int = 0
	for g in _io_full_groups:
		for bb in g.batches:
			bb.append_planes(planes, steadies, si)
			si += 1
	if si != n_sub:
		return false
	var out: Array = _io_full.beat([planes, steadies, 1 if high else 0, 1 if high else 0])
	if out.size() < 7 or not bool(out[0]):
		return false
	# 接回平面（引用交换，序同拼装）
	si = 0
	for g in _io_full_groups:
		for bb in g.batches:
			bb.take_planes(out[1], si * 9)
			si += 1
	var cols: PackedInt32Array = out[2]
	var douts: PackedByteArray = out[3]
	var dirty: PackedInt32Array = out[4]
	# _lvl 镜像差额回灌：整拍期间 GDScript 的 slot._lvl 不维护，而 input_level()（面板/
	# 时序图输入轨/存档）和早退判据都看它。只回灌「本相位真的变了的」口，不整份拷。
	var lv_e: PackedInt32Array = out[5]
	var lv_l: PackedInt32Array = out[6]
	var j: int = 0
	while j + 1 < lv_e.size():
		var idx: int = int(lv_e[j])
		var e0: SWRobotEntity = _io_full_ents[idx / 6]
		if e0 != null and e0.alive and e0.io_slot != null:
			e0.io_slot._lvl[_io_full_names[idx % 6]] = int(lv_e[j + 1])
		j += 2
	j = 0
	while j + 1 < lv_l.size():
		var li: int = int(lv_l[j])
		if li >= 0 and li < _dir_link_meta.size():
			var meta: Array = _dir_link_meta[li]
			var o0 = meta[0]
			if o0 != null and o0.alive and o0.io_slot != null:
				o0.io_slot._lvl[str(meta[1])] = int(lv_l[j + 1])
		j += 2
	# 实体镜像回写：高相位是「颜色 + data_out + 拍数 + 上升沿样本」，低相位只颜色
	var n: int = _io_full_ents.size()
	var i: int = 0
	while i < n:
		var e: SWRobotEntity = _io_full_ents[i]
		if e != null and e.alive:
			var ci: int = int(cols[i])
			if ci >= 0 and not led_color_at_render_enabled and ci != e.led_color:
				e.led_color = ci
				_apply_led_color(e, ci)
			if high:
				e.data_out = int(douts[i])
				e.beat_ticks += 1
				if e.trace_active:
					e.push_phase_high(0, 0)
					_io_trace.append(e)
		i += 1
	# 脏台补样本（与 _flush_io_dirty 后半段同口径；颜色已在 C++ 里按脏台重读过）
	for di in dirty.size():
		var e2: SWRobotEntity = _io_full_ents[int(dirty[di])]
		if e2 != null and e2.alive:
			_rewrite_io_sample(e2, high)
	if io_perf_split:
		perf_io_full_us += Time.get_ticks_usec() - t0
	perf_io_beat_native += 1
	return true


# ===== P7 后台整拍 runner（io_beat_runner_enabled，默认关）=====
# 与 P6 的分工：P6 是「主线程每相位一次跨语言调用」；P7 把整条数据链搬进子线程，
# **按自己的时钟一直跑**，主线程每帧只 poll 一次快照（颜色 / data_out / _lvl 差额 /
# 脏台样本），不再写 clk、不再逐台读输出、不再推格。
#
# 为什么能一直跑（不用每拍从主线程喂东西）：数据链（MCU/LED）的 clk 由 runner 自己发；
# 接口传递（方向链 + p3 推格 + 组间转发）全在 SWBeatGlue 的扁平表里，组与组之间没有
# 「外部输入」需要主线程每拍注入。所以主线程的机器人节拍再也不用替它们记账 ——
# 32 台 MCU + 256 颗 LED 的每拍 clk/读值/推格，现在是子线程里的一次 C++ 调用。
#
# 边界：
#   * 机器人动作电路不归它管（动作位图必须与主线程动作同步），仍走主线程节拍；
#   * 只在「全部 IO 台 + 全部方向 link 收发方都是批量台」时接管，否则整段回退 P6/逐台；
#   * 拓扑（增删/换绑 IO 台）变化时在帧边界停表 → 重建 glue → 平面/`_lvl` 交还再起步。
#
# 线程安全：子线程只碰 C++ 自己的表与平面缓冲；主线程 poll 拿的是 Packed 拷贝
# （SWBeatRunner 内部互斥锁），平面交还用 dump_planes（相位锁，等这一拍跑完）。
func _io_runner_live() -> bool:
	# 观测模式：runner 必须停表（数据链归主线程逐拍推进），否则样本又变成帧快照
	if observe_hold:
		return false
	if not io_beat_runner_enabled or _io_runner == null or not _io_runner_on:
		return false
	if _io_runner_sync_mode:
		return true
	return bool(_io_runner.is_running())


# 主线程这一拍有没有「必须由主线程推进」的电路：
#   * 机器人组/逐台机器人存在 → 有（动作位图要与主线程动作同拍，属于设计约束）；
#   * IO 链全部批量且已交给 P7 runner（或正在后台生成）→ 没有，主线程不用跑 step_beat_*；
#   * IO 链存在但 runner 不可用（非批量台/开关关）→ 有（回退主线程逐台）。
# 空闲模式下主线程只负责「取数据 + 刷新物品」：渲染帧调一次 render_frame_poll()。
func main_beat_idle() -> bool:
	if not _beat_ents.is_empty():
		return false
	if not _io_ents.is_empty():
		# 观测模式：IO 台必须由主线程逐拍推进（runner 已停表），不能进空闲模式
		if observe_hold:
			return false
		if not (_io_runner_live() or _io_runner_compiling):
			return false
		# runner 托管时主线程仍要逐相位推旁路台（分屏接管的活电路链）——不能进 idle
		if _io_beat_gen != _dir_gen:
			_io_beat_build()
		if not _io_beat_solo.is_empty():
			return false
	return true


# 实体集合/位平面要变时先停子线程（join，最多等一个相位）。
# 只停不交还：平面还是 runner 的，帧末 _io_runner_frame 会 dump/sync_back 后重建再起。
func _io_runner_pause() -> void:
	if _io_runner_on and _io_runner != null and not _io_runner_sync_mode:
		_io_runner.stop()


# ===== 后台生成：放置后先停跑 → 子线程建 glue/runner → 生成完再起步 =====
# 生成线程常驻复用；提交/取消只动代次，主线程从不等待线程 —— 连续放置时旧任务
# 要么还没开跑就被跳过，要么跑完按代次丢弃，代价最多一次白做的 setup（µs~ms 级）。
func _io_build_ensure() -> bool:
	if _io_build_thread != null:
		return true
	_io_build_thread = Thread.new()
	_io_build_mutex = Mutex.new()
	_io_build_sem = Semaphore.new()
	_io_build_quit = false
	_io_build_gen = 0
	_io_build_job = []
	_io_build_done = []
	if _io_build_thread.start(Callable(self, "_io_build_worker")) != OK:
		_io_build_thread = null
		_io_build_mutex = null
		_io_build_sem = null
		return false
	return true


# 生成线程主循环：等任务 → 过期跳过 → setup → 发布（只有仍是最新代次才发布）。
# tables/planes 都是主线程一次构造、之后不再触碰的拷贝，子线程只读；发布经 mutex 同步。
func _io_build_worker() -> void:
	while true:
		_io_build_sem.wait()
		_io_build_mutex.lock()
		if _io_build_quit:
			_io_build_mutex.unlock()
			return
		var job: Array = _io_build_job
		_io_build_job = []
		var gen: int = int(job[0]) if not job.is_empty() else -1
		var stale: bool = gen < 0 or gen != _io_build_gen
		_io_build_mutex.unlock()
		if stale:
			continue
		var glue = job[1]
		var runner = job[2]
		var ok: bool = bool(glue.setup(job[3]))
		if ok:
			ok = bool(runner.setup(glue, job[4], job[5]))
		_io_build_mutex.lock()
		if gen == _io_build_gen:
			_io_build_done = [gen, ok, glue, runner]
		_io_build_mutex.unlock()


# 取消在做的生成（纯逻辑作废：代次 +1，旧结果到达后没人接）。
func _io_build_cancel() -> void:
	_io_runner_compiling = false
	if _io_build_thread == null:
		return
	_io_build_mutex.lock()
	_io_build_gen += 1
	_io_build_job = []
	_io_build_done = []
	_io_build_mutex.unlock()


# 停掉生成线程（清场 / 释放时用；正常重建只 cancel 不 join）。
func _io_build_stop() -> void:
	if _io_build_thread == null:
		return
	_io_build_cancel()
	_io_build_mutex.lock()
	_io_build_quit = true
	_io_build_mutex.unlock()
	_io_build_sem.post()
	_io_build_thread.wait_to_finish()
	_io_build_thread = null
	_io_build_mutex = null
	_io_build_sem = null
	_io_build_job = []
	_io_build_done = []


# 提交一次后台生成：主线程只做「建表 + 拼平面」（唯一必须主线程的读实体部分），
# glue/runner 的 setup 全在生成线程里跑。失败 → 记 fail_gen 回退 P6/逐台。
func _io_runner_compile_submit() -> void:
	_io_runner_compiling = false
	var tables: Array = []
	if ClassDB.class_exists("SWBeatRunner") and ClassDB.class_exists("SWBeatGlue"):
		tables = _io_full_setup_tables()
	if tables.is_empty():
		_io_runner_fail_gen = _io_full_ent_gen
		return
	var planes: Array = []
	var steadies := PackedByteArray()
	planes.resize(_io_full_words.size() * 9)
	steadies.resize(_io_full_words.size())
	var si: int = 0
	for g in _io_full_groups:
		for bb in g.batches:
			bb.append_planes(planes, steadies, si)
			si += 1
	if si != _io_full_words.size() or not _io_build_ensure():
		_io_runner_fail_gen = _io_full_ent_gen
		return
	var glue = ClassDB.instantiate("SWBeatGlue")
	var runner = ClassDB.instantiate("SWBeatRunner")
	if glue == null or runner == null:
		_io_runner_fail_gen = _io_full_ent_gen
		return
	_io_runner_ent_gen = _io_full_ent_gen
	_io_runner_beat = 0
	_io_runner_sync_mode = false
	_io_runner_on = false
	_io_dirty.clear()
	_io_build_mutex.lock()
	_io_build_gen += 1
	_io_build_job = [_io_build_gen, glue, runner, tables, planes, steadies]
	_io_build_mutex.unlock()
	_io_build_sem.post()
	_io_runner_compiling = true


# 帧末推进后台生成：拓扑又变了就重新提交（旧任务作废），完成则安装并起步。
func _io_runner_frame_compile() -> void:
	if _io_runner_ent_gen != _io_full_ent_gen or not _io_full_gens_valid():
		_io_runner_compile_submit()
		return
	var res: Array = []
	_io_build_mutex.lock()
	if not _io_build_done.is_empty() and int(_io_build_done[0]) == _io_build_gen:
		res = _io_build_done
		_io_build_done = []
	_io_build_mutex.unlock()
	if res.is_empty():
		return
	_io_runner_compiling = false
	if not bool(res[1]):
		_io_runner_fail_gen = _io_full_ent_gen
		return
	_io_full = res[2]
	_io_runner = res[3]
	_io_runner_on = true
	_io_runner_beat = 0
	_io_runner_snapshot_beats()
	_io_lvl_mask_dirty = true   # 台号含义随新表变了，掩码必须重建
	io_runner_actual_hz = 0.0
	_io_runner_hz_beats = 0
	_io_runner_hz_t0 = 0
	_io_planes_stale = false
	_io_dirty.clear()
	if not _io_runner.start(maxi(1, io_runner_half_us)):
		_io_runner_on = false
		_io_runner = null
		_io_full = null
		_io_runner_beat_base = PackedInt64Array()
		_io_runner_fail_gen = _io_full_ent_gen


# 帧边界（_flush_visual）：快照应用 + 启停 + 拓扑重建 + 半拍同步。
# 只在这里做拓扑校验（每帧一次），节拍里不再做任何台账 —— 这正是 P7 要的效果。
# 重建不再同步做：先停表 → 提交后台生成 → 生成完的下一帧才起步（「生成完再运行」）。
func _io_runner_frame() -> void:
	_io_runner_poll()
	_io_runner_hz_settle()
	# 观测模式：runner 停表，数据链由主线程逐拍推进（时序样本才能按拍落地）。
	# 这里每帧兜一次 shutdown：拓扑重建/配置切换可能把 runner 又拉起来。
	if observe_hold:
		if _io_runner_on:
			_io_runner_shutdown()
		if _io_runner_compiling:
			_io_build_cancel()
		return
	if not io_beat_runner_enabled:
		if _io_runner_on:
			_io_runner_shutdown()
		if _io_runner_compiling:
			_io_build_cancel()
		_io_runner_fail_gen = -1
		return
	if _io_runner_compiling:
		_io_runner_frame_compile()
		return
	if _io_runner_on:
		if _io_runner_sync_mode or bool(_io_runner.is_running()):
			# 拓扑校验：只有实体集合代次变了才重建。IO 台本身不会移动；机器人/箱子
			# 移动会让 _dir_gen 递增，但左邻只有落在 IO 台上才进表、方向链只看
			# 带 dir_io 的固定台，所以对 runner 的表内容没有影响，不必停表重连。
			if _io_runner_ent_gen != _io_full_ent_gen or not _io_full_gens_valid():
				if _io_runner_sync_mode:
					_io_runner_restart()
				else:
					# 真线程：停表交还 → 后台重建（生成完再起步，放置后不卡主线程）
					_io_runner_shutdown()
					_io_runner_compile_submit()
				return
			elif not _io_runner_sync_mode:
				var us: int = maxi(1, io_runner_half_us)
				if int(_io_runner.get_half_us()) != us:
					_io_runner.set_half_us(us)
			return
		# 子线程自己退了（建表/尺寸校验没过）：交还状态后回退主线程路径
		_io_runner_shutdown()
	if _io_runner_fail_gen == _io_full_ent_gen:
		return
	# 首次启用 / 失效后重建：同样走后台生成，生成完再起步
	_io_runner_compile_submit()


# 建表 + 交给 runner。run_thread=false 时只 setup 不启线程（测试用 step_sync 推）。
# 返回 false = 本轮不可用（有非批量台 / 原生胶水没就绪），调用方走 P6/逐台。
func _io_runner_start(run_thread: bool) -> bool:
	if not ClassDB.class_exists("SWBeatRunner"):
		return false
	# 同步安装（测试/探针路径）：与后台生成互斥，先作废在做的任务
	_io_build_cancel()
	if not _io_full_prepare():
		return false
	var planes: Array = []
	var steadies := PackedByteArray()
	planes.resize(_io_full_words.size() * 9)
	steadies.resize(_io_full_words.size())
	var si: int = 0
	for g in _io_full_groups:
		for bb in g.batches:
			bb.append_planes(planes, steadies, si)
			si += 1
	if si != _io_full_words.size():
		return false
	if _io_runner == null:
		_io_runner = ClassDB.instantiate("SWBeatRunner")
		if _io_runner == null:
			return false
	if not _io_runner.setup(_io_full, planes, steadies):
		_io_runner = null
		return false
	_io_runner_ent_gen = _io_full_ent_gen
	_io_runner_beat = 0
	io_runner_actual_hz = 0.0
	_io_runner_hz_beats = 0
	_io_runner_hz_t0 = 0
	_io_runner_sync_mode = not run_thread
	_io_runner_on = true
	_io_runner_snapshot_beats()
	_io_lvl_mask_dirty = true   # 台号含义随新表变了，掩码必须重建
	_io_planes_stale = false
	_io_dirty.clear()
	if run_thread and not _io_runner.start(maxi(1, io_runner_half_us)):
		_io_runner_on = false
		_io_runner_beat_base = PackedInt64Array()
		return false
	return true


# 入表拍数基线：live 期间 beat_ticks 不逐台累加，读点按 base+拍号 懒算（io_beat_of）。
# 只在起步时跑一次（O(台数)，低频）。
func _io_runner_snapshot_beats() -> void:
	var n: int = _io_full_ents.size()
	var nb := PackedInt64Array()
	nb.resize(n)
	var i: int = 0
	while i < n:
		var e: SWRobotEntity = _io_full_ents[i]
		if e != null and e.alive:
			nb[i] = int(e.beat_ticks)
		i += 1
	_io_runner_beat_base = nb


# live 期间 beat_ticks 停在入表基线，停表时把懒算值一次性写回字段
# （面板/存档/逐台路径读的是字段）。
func _io_runner_sync_beats() -> void:
	if _io_runner_beat_base.is_empty():
		return
	var n: int = mini(_io_full_ents.size(), _io_runner_beat_base.size())
	var i: int = 0
	var b: int = _io_runner_beat
	while i < n:
		var e: SWRobotEntity = _io_full_ents[i]
		if e != null and e.alive:
			e.beat_ticks = int(_io_runner_beat_base[i]) + b
		i += 1
	_io_runner_beat_base = PackedInt64Array()


# 拓扑变了（增删/换绑实体）：停表 → 重建 glue → 起步。
# 平面与 _lvl 必须先交还 GDScript 路径：新表要按交还后的真值重建，否则镜像初值回退。
func _io_runner_restart() -> void:
	var run_thread: bool = not _io_runner_sync_mode
	_io_runner_shutdown()
	if not _io_runner_start(run_thread):
		_io_runner_fail_gen = _io_full_ent_gen


# 停表并交还状态：
#   平面 → 各组 SWBitBatch（面板/存档/read_output_level/寄存器的读取口径不变）；
#   _lvl → 各台 SWIoSlot（逐台路径的早退判据、面板镜像）；
#   整拍表整体作废（_io_full_sync_back 内部作废静态半，下次按真值重建）。
func _io_runner_shutdown() -> void:
	# 正在后台生成的那一份一并作废：交还/回退后不能留着它在后台白跑
	_io_build_cancel()
	if _io_runner != null:
		_io_runner.stop()
		if _io_runner_on and bool(_io_runner.is_ready()):
			_io_runner_take_planes(_io_runner.dump_planes())
			_io_runner_sync_beats()
			_io_full_sync_back()
	_io_runner = null
	_io_runner_on = false
	_io_runner_sync_mode = false
	_io_runner_beat = 0
	_io_runner_ent_gen = -1
	io_runner_actual_hz = 0.0
	_io_runner_hz_beats = 0
	_io_runner_hz_t0 = 0
	_io_planes_stale = false
	_io_dirty.clear()


# 按需把 runner 的平面交还给 GDScript 侧（bb.buf / reg_q / _wact…），面板/存档读的
# 就是这一份。只有真正要读平面的人调用（读电平、时序补样本、存档）；平时帧末不碰。
# 注意：dump 要拿 C++ 侧相位锁，最多阻塞 runner 一个相位（~几十 µs），换低频可接受。
func _io_planes_ensure() -> void:
	if not _io_planes_stale:
		return
	_io_planes_stale = false
	if _io_runner != null and _io_runner_on:
		_io_runner_take_planes(_io_runner.dump_planes())


# 平面交还（引用交换，序同建表）：runner 的共享内存 → 各组 SWBitBatch。
# 尺寸对得上（绝大多数情况）就整张引用交换；对不上（停表期间批次扩容了）就逐元素
# 把旧段拷回去 —— 绝不能把已扩容的平面换小，求值器的段表是按当前尺寸编的。
func _io_runner_take_planes(planes: Array) -> void:
	if planes.is_empty():
		return
	var si: int = 0
	for g in _io_full_groups:
		for bb in g.batches:
			var base: int = si * 9
			if int(planes[base].size()) == bb.buf.size() \
					and int(planes[base + 6].size()) == bb._wact.size():
				bb.take_planes(planes, base)
			else:
				bb.buf = _io_merge_i64(bb.buf, planes[base])
				bb.d_snap = _io_merge_i64(bb.d_snap, planes[base + 1])
				bb.reg_q = _io_merge_i64(bb.reg_q, planes[base + 2])
				bb.reg_clk = _io_merge_i64(bb.reg_clk, planes[base + 3])
				bb.reg_valid = _io_merge_i64(bb.reg_valid, planes[base + 4])
				bb._wsnap = _io_merge_i64(bb._wsnap, planes[base + 5])
				bb._wact = _io_merge_u8(bb._wact, planes[base + 6])
				bb._wdirty = _io_merge_u8(bb._wdirty, planes[base + 7])
				bb._wchg = _io_merge_u8(bb._wchg, planes[base + 8])
			si += 1


static func _io_merge_i64(dst: PackedInt64Array, src: PackedInt64Array) -> PackedInt64Array:
	var n: int = mini(dst.size(), src.size())
	for i in n:
		dst[i] = src[i]
	return dst


static func _io_merge_u8(dst: PackedByteArray, src: PackedByteArray) -> PackedByteArray:
	var n: int = mini(dst.size(), src.size())
	for i in n:
		dst[i] = src[i]
	return dst


# runner 实测拍率结算（0.25s 窗口，读数不抖）。
# 只统计 runner 真推进的拍：主线程 poll 到的拍号差额已包含它自己跑过的全部拍，
# 即使两帧之间跑了 1000 拍也不会漏。runner 未接管时读数归 0（面板回退节拍器口径）。
func _io_runner_hz_settle() -> void:
	if not _io_runner_live():
		io_runner_actual_hz = 0.0
		_io_runner_hz_beats = 0
		_io_runner_hz_t0 = 0
		return
	var now: int = Time.get_ticks_usec()
	if _io_runner_hz_t0 == 0:
		_io_runner_hz_t0 = now
		_io_runner_hz_beats = 0
		return
	var span: int = now - _io_runner_hz_t0
	if span < 250000:
		return
	io_runner_actual_hz = float(_io_runner_hz_beats) * 1000000.0 / float(span)
	_io_runner_hz_beats = 0
	_io_runner_hz_t0 = now


# 数据链实际拍率（Hz）：面板/排障读它。0 = 后台 runner 未接管。
func io_runner_hz() -> float:
	return io_runner_actual_hz


# ===== P7 颜色上 GPU：台号 → 颜色槽映射 =====
# 返回 false = 本帧退回逐台 _apply_led_color：
#   * 渲染单例不在（headless 测试/探针）—— 颜色本就走 tint 兜底；
#   * 有 is_led 台拿不到槽/组件（非 LED build、槽耗尽）—— 那台的兜底路径不能跳。
# 映射随 runner 实体代次（表序变了）与 slot_gen（清场/读档重置）失效；失败结论也按代次缓存，
# 防止某台永远拿不到槽时每帧重建映射空转。
func _io_led_slots_ensure() -> bool:
	var lctex = SWLedColorTexture.instance
	if lctex == null:
		return false
	var n: int = _io_full_ents.size()
	if _io_led_slots_ent_gen == _io_runner_ent_gen and _io_led_slots_gen == lctex.slot_gen \
			and _io_led_slots.size() == n:
		return _io_led_slots_ok
	_io_led_palette_ensure()
	var slots := PackedInt32Array()
	slots.resize(n)
	var ok: bool = true
	var i: int = 0
	while i < n:
		var e = _io_full_ents[i]
		var sl: int = -1
		if e != null and e.alive and e.is_led:
			var comp = e.draw_item.getRenderableCompoent() if e.draw_item != null else null
			if comp == null:
				ok = false
				break
			sl = int(comp.getLedColorSlot())
			if sl < 0:
				ok = false
				break
		slots[i] = sl
		i += 1
	_io_led_slots_ent_gen = _io_runner_ent_gen
	_io_led_slots_gen = lctex.slot_gen
	_io_led_slots_ok = ok
	_io_led_slots = slots if ok else PackedInt32Array()
	return ok


# 调色板字节：颜色单一真源仍是 ACTIONS.LED_COLORS（这里只做一次 Color -> RGBA8）
func _io_led_palette_ensure() -> void:
	if not _io_led_palette.is_empty():
		return
	var cols: Array = ACTIONS.LED_COLORS
	var b := PackedByteArray()
	b.resize(cols.size() * 4)
	for i in cols.size():
		var c: Color = cols[i]
		b[i * 4] = c.r8
		b[i * 4 + 1] = c.g8
		b[i * 4 + 2] = c.b8
		b[i * 4 + 3] = c.a8
	_io_led_palette = b


# 快照颜色 → 纹理：C++ 按「台号 → 槽」全量填 RGBA（O(台数) 整数比较），
# 主线程只做一次 set_data；没变（changed == 0）时 C++ 原样回传，连拷贝都不做。
func _io_led_upload_colors() -> void:
	var lctex = SWLedColorTexture.instance
	if lctex == null:
		return
	var res: Array = _io_runner.dump_led_rgba(_io_led_slots, _io_led_palette, lctex.get_buffer())
	if res.size() < 2 or int(res[1]) <= 0:
		return
	lctex.apply_buffer(res[0])


# 帧末快照应用：有新拍才干（同一拍重复 poll 返回空）。
# 把 runner 的共享内存（颜色 / data_out / _lvl 差额 / 脏台）一次性搬到实体镜像上。
# 时序观测集合变化（HUD 开/关面板、换观测对象）：下一帧 poll 前重建电平掩码。
func io_lvl_watch_changed() -> void:
	_io_lvl_mask_dirty = true


# 进入/退出时序观测模式（HUD 时序面板打开且有观测对象时调用）。
# 进入 = 让数据链从后台 runner 交还主线程逐拍执行：观测模式下节拍已限到 ≤60Hz，
# 每拍高/低相位各落一条样本，变量读到的就是那一拍的真实电平；
# 退出 = 清掉暂停标记，下一帧 _io_runner_frame 会按原配置重新建表起步。
func set_observe_hold(on: bool) -> void:
	if observe_hold == on:
		return
	observe_hold = on
	if on:
		if _io_runner_compiling:
			_io_build_cancel()
		if _io_runner_on:
			_io_runner_shutdown()
	# 观测期间/前后的建表失败结论不带到另一端：否则退出后 runner 会一直不重建
	_io_runner_fail_gen = -1


# 观测台（trace_active）列表：runner live 时时序样本的推进入口。
# 与 _io_lvl_mask 同一次重建里收集（同一次遍历）；无观测台时为空 → poll 零开销。
var _io_watch_ents: Array = []


# 重建电平观测者掩码（台号 → 1 = trace_active）。只在观测集合变化后跑一次（O(台数)）；
# 新加入观测的台先按最新快照全量灌一次 _lvl —— 它在不在掩码期间的口变化没有逐帧
# 回灌，不灌就会拿加入前的旧值做早退/采样。
func _io_lvl_mask_ensure() -> void:
	if not _io_lvl_mask_dirty:
		return
	_io_lvl_mask_dirty = false
	var n: int = _io_full_ents.size()
	var mask := PackedByteArray()
	mask.resize(n)
	_io_watch_ents.clear()
	var i: int = 0
	while i < n:
		var e: SWRobotEntity = _io_full_ents[i]
		if e != null and e.alive and e.trace_active:
			mask[i] = 1
			_io_watch_ents.append(e)
		i += 1
	_io_lvl_mask = mask
	i = 0
	while i < n:
		if mask[i] != 0:
			io_lvl_ensure_ent(_io_full_ents[i])
		i += 1


# 单台 _lvl 回灌（runner 线程跑动时 _lvl 只对观测台逐帧维护）。读点兜底：
# HUD 面板/read_input_level/时序补样本。回退 false = 不需要或不可用（sync/停表/非表内台）。
func io_lvl_ensure_ent(e) -> bool:
	if e == null or not is_instance_valid(e) or e.io_slot == null:
		return false
	if _io_runner == null or not _io_runner_on or _io_runner_sync_mode:
		return false
	var idx: int = int(_io_full_ent_index.get(e.get_instance_id(), -1))
	if idx < 0:
		return false
	var st: PackedByteArray = _io_runner.get_ent_lvl(idx)
	if st.size() < 6:
		return false
	for k in 6:
		e.io_slot._lvl[_io_full_names[k]] = int(st[k])
	return true


# 本台累计拍数：runner live 期间字段不逐台累加（万台×每帧 = 大头），
# 按「入表基线 + 当前拍号」懒算；停表时 _io_runner_sync_beats 写回字段。
func io_beat_of(e) -> int:
	if e == null or not is_instance_valid(e):
		return 0
	if _io_runner != null and _io_runner_on:
		var idx: int = int(_io_full_ent_index.get(e.get_instance_id(), -1))
		if idx >= 0 and idx < _io_runner_beat_base.size():
			return int(_io_runner_beat_base[idx]) + _io_runner_beat
	return int(e.beat_ticks)


func _io_runner_poll() -> void:
	if _io_runner == null or not _io_runner_on:
		return
	var t0: int = Time.get_ticks_usec()
	# 电平观测者模式：线程跑动时只给 trace 台逐帧回灌 _lvl（读取方靠
	# io_lvl_ensure_ent 单台兜底）；sync 模式（测试对拍）保持全量，口径不变。
	# 颜色走 GPU 纹理时主线程不读 col 差分 → 让 C++ 连构造都不做（need_col=false）。
	var gpu_col: bool = led_color_at_render_enabled and SWLedColorTexture.instance != null \
			and _io_led_slots_ensure()
	var lvl_all: bool = _io_runner_sync_mode
	# 无条件重建（sync 模式也要收集 _io_watch_ents 给时序样本用；mask 在 lvl_all 时
	# 被 C++ 忽略，无害）。dirty 早退在函数内部。
	_io_lvl_mask_ensure()
	var snap: Array = _io_runner.poll(_io_lvl_mask, lvl_all, not gpu_col)
	perf_io_runner_poll_us += Time.get_ticks_usec() - t0
	if snap.size() >= 8:
		# 差分快照（阶段B）：颜色/data_out 都只带「自上次 poll 以来变了的台」。
		# 主线程只处理变化项，不再逐台扫（288 台逐台扫是 poll 里最大的开销）。
		var col_idx: PackedInt32Array = snap[0]
		var col_val: PackedInt32Array = snap[1]
		var dout_idx: PackedInt32Array = snap[2]
		var dout_val: PackedByteArray = snap[3]
		var dirty: PackedInt32Array = snap[4]
		var lv_e: PackedInt32Array = snap[5]
		var lv_l: PackedInt32Array = snap[6]
		var beat: int = int(snap[7])
		var delta: int = beat - _io_runner_beat
		if delta < 0:
			delta = 0
		_io_runner_beat = beat
		# 实测拍率记账：poll 拿到的拍号是「最新累计拍」，中间被跳过的拍也在差额里
		_io_runner_hz_beats += delta
		# 平面按需交还：这里只标记过期，不每帧 dump（32×9 张拷贝是 poll 里最贵的一步）。
		# 真正要读平面的人（面板/分屏读电平、时序补样本、存档）走 _io_planes_ensure()。
		_io_planes_stale = true
		# _lvl 差额回灌（与 _io_beat_full 同口径：只写本拍真的变了的口）
		var t_seg: int = Time.get_ticks_usec()
		var j: int = 0
		while j + 1 < lv_e.size():
			var idx: int = int(lv_e[j])
			var e0: SWRobotEntity = _io_full_ents[idx / 6]
			if e0 != null and e0.alive and e0.io_slot != null:
				e0.io_slot._lvl[_io_full_names[idx % 6]] = int(lv_e[j + 1])
			j += 2
		j = 0
		while j + 1 < lv_l.size():
			var li: int = int(lv_l[j])
			if li >= 0 and li < _dir_link_meta.size():
				var meta: Array = _dir_link_meta[li]
				var o0 = meta[0]
				if o0 != null and o0.alive and o0.io_slot != null:
					o0.io_slot._lvl[str(meta[1])] = int(lv_l[j + 1])
			j += 2
		perf_io_runner_lvl_us += Time.get_ticks_usec() - t_seg
		# 颜色：P7 + 颜色纹理就绪 → C++ 全量填 RGBA（主线程零逐台）；否则逐台。
		# 逐台分支必须保留：headless（无渲染单例）与 led_color_at_render 关的对拍路径
		# 都要逐拍更新 e.led_color（测试读它做基准）。native 路径下 led_color 缓存不维护，
		# 面板/存档走 io_state_of 的懒计算。
		t_seg = Time.get_ticks_usec()
		var k: int = 0
		if gpu_col:
			_io_led_upload_colors()
		else:
			while k < col_idx.size() and k < col_val.size():
				var e: SWRobotEntity = _io_full_ents[col_idx[k]]
				if e != null and e.alive:
					var ci: int = int(col_val[k])
					e.led_color = ci
					_apply_led_color(e, ci)
				k += 1
		perf_io_runner_col_us += Time.get_ticks_usec() - t_seg
		# data_out 同理：只碰变化台
		t_seg = Time.get_ticks_usec()
		k = 0
		while k < dout_idx.size() and k < dout_val.size():
			var e: SWRobotEntity = _io_full_ents[dout_idx[k]]
			if e != null and e.alive:
				e.data_out = int(dout_val[k])
			k += 1
		perf_io_runner_dout_us += Time.get_ticks_usec() - t_seg
		# 时序样本（P7）：live 时高/低相位入口都早退，观测台的拍样本只能在这里补。
		# 每帧最多一对（delta > 1 时中间拍在快照里已折叠，丢中间拍 = 帧采样口径）；
		# push 时的 _out_mask() 会触发一次平面懒 dump（每新拍一次，均摊到帧上很小）；
		# 无观测台时 _io_watch_ents 为空，零开销。
		if delta > 0 and not _io_watch_ents.is_empty():
			# 平面在 runner 手里，补样本前先交还一次：否则 _out_mask() 读到的是
			# 上一次 dump 的旧值，额外轨看起来就是一条不会变的平线
			_io_planes_ensure()
			for e3 in _io_watch_ents:
				if e3 == null or not e3.alive or not e3.trace_active:
					continue
				e3.push_phase_high(0, 0)
				e3.push_phase_low(0, 0, 0)
		# 脏台补样本（颜色子线程已重算过）。trace_active 内联过滤：绝大多数台没在观测，
		# 这层判断免掉每帧几千次函数调用（_rewrite_io_sample 内部第一行是同一个判断）。
		# 补样本要读输入口电平，先按台同步一次 _lvl（掩码切换那一帧也能对上）。
		for di in dirty.size():
			var e2: SWRobotEntity = _io_full_ents[int(dirty[di])]
			if e2 != null and e2.alive and e2.trace_active:
				if not lvl_all:
					io_lvl_ensure_ent(e2)
				_rewrite_io_sample(e2, true)
	perf_io_runner_us += Time.get_ticks_usec() - t0


# 测试/探针：同步推 n 拍并应用快照（不启线程）。返回实际推过的拍数。
func io_runner_step_sync(n: int) -> int:
	if _io_runner == null or not _io_runner_on:
		return 0
	if not _io_runner_sync_mode and bool(_io_runner.is_running()):
		return 0
	var got: int = int(_io_runner.step_sync(n))
	_io_runner_poll()
	return got


# 测试/探针：只建表不启线程，之后用 io_runner_step_sync 逐拍推。
func io_runner_begin_sync() -> bool:
	if _io_runner_on:
		return _io_runner_sync_mode
	return _io_runner_start(false)


# 级联 p2+p3 合并批量遍（io_cascade_batch_enabled）：与「p2 读输出 + p3 推右邻」两遍逐位等价。
# 组输出 data_out 掩码 / 组输入 led_in 掩码各整组只读一次；逐台仅移位 + 左邻查表。
# led_in 现值从组输入平面读（批量台 bundle.input_level 是共享模板 0），真翻才 write_input+标脏，
# 避免每拍白写 + 相位末白补算。读源输出掩码用的是补算前的值，与两遍口径一致。
func _io_p2p3_batch() -> void:
	# 组掩码预计算：每组 data_out 输出字 / led_in 输入字各读一次（整组 64 台共享）
	var dout_mask: Dictionary = {}
	var ledin_mask: Dictionary = {}
	for e: SWRobotEntity in _io_ents:
		if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
			var g = e.io_batch
			if not dout_mask.has(g):
				dout_mask[g] = int(g.call("output_mask", ACTIONS.DATA_OUT_NAME))
				ledin_mask[g] = int(g.call("input_mask", ACTIONS.LED_IN_NAME))
	var masks: Dictionary = {}
	var left_off: Vector2i = Vector2i(-SWDefine.GRID_SIZE.x, 0)
	# 单态缓存：链上绝大多数台同组，组切换时才查字典，逐台只剩移位 + 左邻查表
	var lg = null
	var l_dout: int = 0
	var l_ledin: int = 0
	for e: SWRobotEntity in _io_ents:
		var b = e.bundle
		if b == null:
			continue
		var batch: bool = e.io_slot != null and b == e.io_slot and e.io_batch != null
		var bit: int = int(e.io_slot.bit) if batch else -1
		var usable: bool = batch and bit >= 0 and bit < 64
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, b, masks)
		if usable:
			if e.io_batch != lg:
				lg = e.io_batch
				l_dout = int(dout_mask[lg])
				l_ledin = int(ledin_mask[lg])
			e.data_out = (l_dout >> bit) & 1
		else:
			e.data_out = _out_level_masked(e, ACTIONS.DATA_OUT_NAME, masks)
		e.beat_ticks += 1
		if e.trace_active:
			e.push_phase_high(0, 0)
			_io_trace.append(e)
		if not e.is_led:
			continue
		var src = _occupied.get(e.grid_pos + left_off, null)
		if usable:
			var din: int = 0
			if src != null:
				var sb: int = int(src.io_slot.bit) if (src.io_slot != null and src.bundle == src.io_slot and src.io_batch != null) else -1
				if sb >= 0 and sb < 64:
					var sd: int = l_dout if src.io_batch == lg else int(dout_mask[src.io_batch])
					din = (sd >> sb) & 1
				else:
					din = int(src.data_out)
			if din != ((l_ledin >> bit) & 1):
				e.io_batch.write_input(ACTIONS.LED_IN_NAME, bit, din)
				_mark_io_dirty(e)
		else:
			var din2: int = int(src.data_out) if src != null else 0
			if int(b.input_level(ACTIONS.LED_IN_NAME)) != din2:
				b.set_input(ACTIONS.LED_IN_NAME, din2)
				_mark_io_dirty(e)


# 时序图低相位采样之前，先把 clk=0 的组合结果算出来（**只剩机器人走这条**；
# 数据链物品在 _step_io_low 里已经对所有台统一求值过一次，不再单独补算）。
# 为什么机器人要补：低相位那里只是把 clk 写回 0，没有重新求值，直接读 output_level
# 拿到的还是上升沿那次的值 —— 对组合输出（clk 直连的 output_xxx / detect_sig_*）就是错的。
# 注意：这不是「状态不变」的白算。电路里有反馈环时（编译器把环路节点排在最后一层、
# 靠每 tick 迭代收敛），多求值一次就推进一次环状态，所以只给观测中的台补算，
# 等于观测者改变了被观测电路的行为。要根治得让所有台每拍求值次数一致。
func _recalc_before_low_sample(e) -> void:
	if e == null or not e.alive:
		return
	if e.batch_grp != null or e.bundle == null:
		return
	if e.bundle.has_method("tick_fast"):
		e.bundle.tick_fast()


# 数据链物品的下降沿：clk 回落 + 落低相位样本（拍数 timing_beats 在这里才算完）。
# 必须放在 step_beat_low 的最前面：动作快路径与原生批处理两条分支都会提前 return，
# 放在它们后面会被跳过，时序图的 beats 就永远停在 0
func _step_io_low() -> void:
	# clk 落低要对**所有**数据链物品做，并且当场求值一次。
	# 早先只遍历 _io_trace（= 正在观测的那几台），没被观测的台 clk 会整段低相位
	# 停在高位 —— 同一时刻一台 clk=1、另一台 clk=0，看着就是「两台不同步」。
	# 机器人那边一直是每台都落低（step_beat_low），这里对齐同一口径。
	#
	# 求值也必须对所有台做，而不是「只给观测中的那台补算」：
	#   组合电路按层求值、环路节点被编译器排在最后一层靠每 tick 迭代收敛，
	#   所以**多求值一次就把环往前推一步**。早先只给被观测的台补算，
	#   等于「谁被时序图盯着，谁的电路就跑得不一样」——
	#   表现就是打开时序图选中 MCU 时旁边 LED 的亮灭与没选中时不同。
	# 落低后的求值同时就是低相位样本要读的那份组合值（下一拍高相位不再补算）。
	var grps: Array = []
	# P6 整拍 + 实体镜像（灰度）：低相位同样是「一次调用跑完 clk=0 → 求值 →
	# 方向链 → 脏组回算」，因此这里的 dir/flush 也一并做掉（两者只在
	# step_beat_low 末尾被调，中间夹的机器人动作不影响全批量 IO 台）。
	_io_full_phase_done = false
	# P7 后台整拍：低相位同样归子线程自己跑。快照不在相位里搬（理由见 _step_io_ents：
	# 按相位搬会吃穿物理帧预算，高 clk 被降频），统一留到帧末 _io_runner_frame。
	if _io_runner_live():
		_step_io_main_low()
		_io_full_phase_done = true
		return
	# 后台生成中：与高相位同口径，批量表跳过（dir/flush 靠 _io_full_phase_done 早退），
	# 主线程集照跑（组平面归主线程）
	if _io_runner_compiling:
		_step_io_main_low()
		_io_full_phase_done = true
		return
	if _io_runner_on:
		_io_runner_shutdown()
	if _io_full_was_on and not io_beat_full_enabled:
		_io_full_sync_back()
	if io_beat_full_enabled and _io_beat_solo.is_empty() and _io_beat_full(false):
		_io_full_phase_done = true
		_io_full_was_on = true
		for e: SWRobotEntity in _io_trace:
			if e == null or not e.alive:
				continue
			if e.trace_active:
				e.push_phase_low(0, 0, 0)
		_io_trace.clear()
		return
	if _io_full_was_on:
		_io_full_sync_back()
	# P5 原生低相位（灰度）：clk=0 + 组求值合成每组一次 C++ 调用；
	# 不可用就落到下面的逐台路径（两边都是「每台恒 1 次求值」，绝不多算）。
	if io_beat_native_enabled and _io_beat_solo.is_empty() and _io_beat_low():
		for e: SWRobotEntity in _io_trace:
			if e == null or not e.alive:
				continue
			if e.trace_active:
				e.push_phase_low(0, 0, 0)
		_io_trace.clear()
		return
	for e: SWRobotEntity in _io_ents:
		if e == null or not e.alive:
			continue
		var b = e.bundle
		if b == null:
			continue
		b.set_input("clk", 0)
		if e.io_slot != null and e.bundle == e.io_slot:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
			# 收敛（环路/级联）在 tick_fast 内部，这里不再补 settle
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	# 低相位样本只给本拍落了高相位样本的那几台（_step_io_ents 里按 trace_active 收的）
	for e: SWRobotEntity in _io_trace:
		# 高相位到低相位之间被删掉/清场了：不能再碰（和机器人那边同一条规矩）
		if e == null or not e.alive:
			continue
		if e.trace_active:
			e.push_phase_low(0, 0, 0)
	_io_trace.clear()


# 低相位的对外入口（DES 内核的时钟门控要用）：把 clk 统一落 0 并就地求值一次，
# 这是同步路径的真实语义。DES 只处置 clk 事件时「整拍空闲」永远差这一次求值
# 带来的组合瞬态，同步却会因为这次求值把该台唤醒后多算一次（见 test_des_sparse）。
func step_io_low() -> void:
	_step_io_low()


# 方向链拓扑表（DES 内核接链用）：[(邻居实体, 本机输出名, 邻居输入名), ...]
# 不做任何去重：同步路径的判重是每个相位的「值==上次推值 且 邻居未换」，由链路
# 之外的 sent 缓存承担；链接表只记拓扑。DES 若按「值相同就不连」筛掉初值 0 的链接，
# 接收方那一口就永远停在默认值上，整条链从第 7 拍起错拍。
func dir_link_table(e: SWRobotEntity) -> Array:
	var out: Array = []
	for ln: Array in e.dir_links:
		var other = ln[0]
		if other == null or not other.alive:
			continue
		out.append([other, str(ln[2]), str(ln[3])])
	return out


# ===== 方向接口：实体之间按方向传信号 =====
# 本机的 output_<dir>_<n> 写给**该方向邻格**实体上的 input_<对置方向>_<n>。
#   例：output_south_0（名字方向=南）→ 南边一格那台的 input_north_0
# 对面缺这个口、或者那格没实体，就直接跳过：一对里少一边不影响另一边照常跑。
#
# 为什么要两阶段：先读完本拍所有输出、再统一写输入，这样本拍谁都读不到本拍刚写的值。
# 一次遍历里边读边写的话，传播速度会取决于实体数组的遍历顺序（先算的邻居先吃到新值），
# 行为不可复现 —— 和 LED 的 data_out 取上一拍是同一个道理。
# P3：判断一个批量 IO 组在「本相位」输出是否与上次完全相同（且占格代次未变）。
# 签名 = 该组所有输出名字的整字 output_mask 数组（一份签名服务整组 64 台）。
# 高/低相位分开缓存：clk 直连的组合输出两相位本就不同，不能拿高相位签名比低相位。
# 代次变了（加删/移动/换绑）→ 缓存作废、返回 false（必须逐口重推，含新台首推）。
func _dir_group_stable(g, high: bool) -> bool:
	var names: Array = g.union_names(true)
	var sig: Array = []
	for nm in names:
		sig.append(g.output_mask(str(nm)))
	var key: String = "hi" if high else "lo"
	var c = _dir_grp_cache.get(g, null)
	if c != null and int(c["gen"]) == _dir_gen:
		if c[key] == sig:
			return true
		c[key] = sig
		return false
	var entry: Dictionary = {"gen": _dir_gen, "hi": [], "lo": []}
	entry[key] = sig
	_dir_grp_cache[g] = entry
	return false


# P3 剩余：整组 LED 颜色输出字本拍是否与上次刷色时完全相同（占格代次未变）。
# 相同 → 该组每台颜色必然不变（_refresh_led_color 内部 idx==led_color 早退），
# 可整组跳过逐台 3 名掩码读。签名只取 LED_OUT_NAMES（颜色），data_out 不参与
# （data_out 仍逐台读，p3 推右邻要用）。masks 复用 p2 的组输出整字缓存。
func _io_group_refresh_stable(g, masks: Dictionary) -> bool:
	var mm = masks.get(g, null)
	if mm == null:
		mm = {}
		masks[g] = mm
	var sig: Array = []
	for nm in ACTIONS.LED_OUT_NAMES:
		var mv = mm.get(nm, null)
		if mv == null:
			mv = g.call("output_mask", str(nm))
			mm[nm] = mv
		sig.append(mv)
	var c = _io_refresh_cache.get(g, null)
	if c != null and int(c["gen"]) == _dir_gen:
		if c["sig"] == sig:
			return true
		c["sig"] = sig
		return false
	_io_refresh_cache[g] = {"gen": _dir_gen, "sig": sig}
	return false


# 方向链 SoA 原生扫描：建/校验 C++ link 表。_dir_gen 变（加删/移动/换绑）→ 重建。
# 仅当所有方向 link 的收发双方都是批量 IO（io_slot/bundle==io_slot/io_batch）才启用；
# 任一非批量 → 返 false 整段回退 GDScript（机器人方向口仍走逐台路径）。
func _ensure_dir_glue() -> bool:
	if _dir_glue != null and _dir_glue_gen == _dir_gen:
		return _dir_glue_ok
	_dir_glue_gen = _dir_gen
	_dir_glue_ok = false
	_dir_link_meta = []
	_dir_sender_keys = []
	if not ClassDB.class_exists("SWDirLinkGlue"):
		_dir_glue = null
		return false
	# 原生分支不再逐台重建方向链，这里先把所有缓存建好
	for e in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
	var swi := PackedInt32Array()
	var sbit := PackedInt32Array()
	var rid := PackedInt64Array()
	var key_map: Dictionary = {}
	var total_words: int = 0
	for e in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		# 主线程集（退役组/散台）不进原生表：它们的收发由 _step_dir_links_main_subset 推。
		# 跳过规则必须与 _io_full_links_tables 逐条一致（两表按同序对齐 lvl）。
		if _io_beat_solo_set.has(e):
			continue
		if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
			_dir_glue = null
			return false
		var sbit_full: int = e.io_slot.bit
		for ln in e.dir_links:
			var other = ln[0]
			if other == null or not other.alive:
				continue
			if _io_beat_solo_set.has(other):
				continue
			if other.io_slot == null or other.bundle != other.io_slot or other.io_batch == null:
				_dir_glue = null
				return false
			var out_name: String = str(ln[2])
			var g = e.io_batch
			var kk: String = str(g.get_instance_id()) + "|" + out_name
			var ki: int = int(key_map.get(kk, -1))
			if ki < 0:
				var ow: PackedInt64Array = g.output_words(out_name)
				var w: int = ow.size()
				if w <= 0:
					_dir_glue = null
					return false
				ki = _dir_sender_keys.size()
				_dir_sender_keys.append([g, out_name, total_words, w])
				key_map[kk] = ki
				total_words += w
			var base: int = int(_dir_sender_keys[ki][2])
			swi.append(base + (sbit_full >> 6))
			sbit.append(sbit_full & 63)
			rid.append(int(ln[1]))
			# meta：[接收方, 输入名, sent 数组, sent 下标, 发送方, 批量 slot]
			# slot 非 null = 写回走 SWIoSlot.push_input_raw 快径（单次类内调用，含「真变没变」判定）；
			# null（或 batch_grp 台）= 回落通用 _write_dir_in。
			var rt = null
			if other.batch_grp == null and other.io_slot != null and other.bundle == other.io_slot:
				rt = other.io_slot
			_dir_link_meta.append([other, str(ln[3]), ln[4], int(ln[5]), e, rt])
	if swi.is_empty():
		_dir_glue = null
		return false
	if _dir_glue == null:
		_dir_glue = ClassDB.instantiate("SWDirLinkGlue")
	if _dir_glue == null or not _dir_glue.setup([swi, sbit, rid]):
		_dir_glue = null
		return false
	_dir_glue_ok = true
	return true


# 每相位收集发送方输出整字（#键×字数，小数组）：键 = (io_batch, 输出名)。
# 直接内联「按字 OR 各子电路段」：不走 SWIoBatch.output_words（那会每键新分配一张数组），
# 写进成员缓冲 _dir_words（字数不变时零分配）供 C++ 抽位。
func _collect_dir_sender_words() -> PackedInt64Array:
	var total: int = 0
	for key in _dir_sender_keys:
		total += int(key[3])
	if _dir_words.size() != total:
		_dir_words.resize(total)
	for key in _dir_sender_keys:
		var g = key[0]
		var base: int = int(key[2])
		var w: int = int(key[3])
		if w <= 0:
			continue
		var fl: PackedInt32Array = g.out_flats(key[1])
		var n: int = fl.size()
		if n == 0:
			continue
		var wi: int = 0
		while wi < w:
			var acc: int = 0
			var i: int = 0
			while i < n:
				var buf: PackedInt64Array = g.batches[fl[i]].buf
				acc |= int(buf[fl[i + 1] + wi])
				i += 2
			_dir_words[base + wi] = acc
			wi += 1
	return _dir_words


# 原生扫描后的写回：与 _step_dir_links 的 Phase2 逐位一致（写前读 → 写 → 写后读 → 标脏）。
# scan 已乐观更新 sent；收发方失效则 reset_sent 回退（下次重推，匹配 GDScript 的 alive 跳过）。
#
# 写回拆两条：
#   快径（meta[5] 非 null，即收发双方都是批量 IO 台）：一次 SWIoSlot.push_input_raw
#     同时完成「电平比对 + 平面位写 + _lvl 同步 + 真变判定」，省掉两次 read_input_level
#     （含 has_method 反射）与 _write_dir_in 的 batch_grp 分支。
#   慢径（机器人方向口等非批量台）：原逐位写法不动。
# sent 不再回写 e.dir_sent：C++ 侧才是权威 sent，GDScript 这份保持陈旧最多导致
# 切回逐 link 路径时多推一次同值（set_input/push_input_raw 内部早退），不会漏推。
func _step_dir_links_native(_high: bool) -> void:
	var t0: int = Time.get_ticks_usec() if io_perf_split else 0
	var words: PackedInt64Array = _collect_dir_sender_words()
	var t1: int = Time.get_ticks_usec() if io_perf_split else 0
	var changed: PackedInt32Array = _dir_glue.scan(words)
	var t2: int = Time.get_ticks_usec() if io_perf_split else 0
	var n: int = changed.size()
	var i: int = 0
	while i < n:
		var li: int = changed[i]
		var lv: int = changed[i + 1]
		i += 2
		var meta: Array = _dir_link_meta[li]
		var sender = meta[4]
		var o = meta[0]
		if sender == null or not sender.alive or o == null or not o.alive:
			_dir_glue.reset_sent(li)
			continue
		var nm: String = meta[1]
		var slot = meta[5]
		if slot != null:
			if slot.push_input_raw(nm, lv):
				_mark_io_dirty(o)
		else:
			var before: int = read_input_level(o, nm)
			_write_dir_in(o, nm, lv)
			if o.bundle != null and int(read_input_level(o, nm)) != before:
				_mark_io_dirty(o)
		perf_dir_native_changes += 1
	if io_perf_split:
		perf_dir_collect_us += t1 - t0
		perf_dir_scan_us += t2 - t1
		perf_dir_write_us += Time.get_ticks_usec() - t2


# ===== 放置期解析接线 + 紧 gather（dir_gather_enabled，灰度）=====
# 是否批量 IO 台（收发双方都必须满足，否则 gather 回退逐 link）。
func _g_is_batch_io(e) -> bool:
	return e != null and e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null


# 组容量代次校验：扩容会重排平面下标，建表时存的基底就失效了 → 重建。
func _g_gens_valid() -> bool:
	for g in _g_grp_gens:
		if g.gen != _g_grp_gens[g]:
			return false
	return true


# 建/重建扁平 link 表。占格代次（_dir_gen）或组容量代次变了才重建；含非批量 link → _g_ok=false 回退。
func _ensure_dir_gather() -> bool:
	if _g_built and _g_gen == _dir_gen and _g_gens_valid():
		return _g_ok
	_g_built = true
	_g_gen = _dir_gen
	_g_ok = true
	_g_grp_gens.clear()
	_g_src_grp.clear(); _g_src_fl.clear(); _g_src_wi.clear(); _g_src_sh.clear()
	_g_dst_grp.clear(); _g_dst_slot.clear(); _g_dst_fl.clear(); _g_dst_wi.clear()
	_g_dst_m.clear(); _g_dst_im.clear(); _g_dst_name.clear(); _g_dst_ent.clear(); _g_oid.clear()
	_g_sent_val = PackedInt32Array(); _g_sent_oid = PackedInt64Array(); _g_cur = PackedInt32Array()
	for e: SWRobotEntity in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
		if not _g_is_batch_io(e):
			_g_ok = false
			return false
		var sg = e.io_batch
		var sslot = e.io_slot
		_g_grp_gens[sg] = sg.gen
		for ln: Array in e.dir_links:
			var other = ln[0]
			if not _g_is_batch_io(other):
				_g_ok = false
				return false
			var dg = other.io_batch
			var dslot = other.io_slot
			_g_grp_gens[dg] = dg.gen
			var sfl: PackedInt32Array = sslot._flats(sslot._out_fl, str(ln[2]), false)
			var dfl: PackedInt32Array = dslot._flats(dslot._in_fl, str(ln[3]), true)
			_g_src_grp.append(sg); _g_src_fl.append(sfl)
			_g_src_wi.append(sslot.bit >> 6); _g_src_sh.append(sslot.bit & 63)
			_g_dst_grp.append(dg); _g_dst_slot.append(dslot); _g_dst_fl.append(dfl)
			_g_dst_wi.append(dslot.bit >> 6)
			var dm: int = 1 << (dslot.bit & 63)
			_g_dst_m.append(dm); _g_dst_im.append(~dm)
			_g_dst_name.append(str(ln[3])); _g_dst_ent.append(other); _g_oid.append(ln[1])
			_g_sent_val.append(-1); _g_sent_oid.append(0); _g_cur.append(0)
	return _g_ok


# 两阶段紧 gather：阶段一读全部发送方输出位（本拍谁都读不到本拍刚写的值），阶段二统一写变更位。
# 与逐 link 路径同口径：值==上次推值且邻居未换 → 跳过；接收方影子真翻才标脏，相位末 _flush_io_dirty 补算。
func _step_dir_links_gather(_high: bool) -> void:
	var n: int = _g_src_grp.size()
	if n == 0:
		return
	# 阶段一：读全部发送方输出位（多平面基底按位 OR，与 output_level/output_words 同口径）
	var i: int = 0
	while i < n:
		var fl: PackedInt32Array = _g_src_fl[i]
		var grp = _g_src_grp[i]
		var wi: int = _g_src_wi[i]
		var sh: int = _g_src_sh[i]
		var v: int = 0
		var k: int = 0
		while k < fl.size():
			var buf: PackedInt64Array = grp.batches[fl[k]].buf
			if int((buf[fl[k + 1] + wi] >> sh) & 1) != 0:
				v = 1
				break
			k += 2
		_g_cur[i] = v
		i += 1
	# 阶段二：统一写变更位（sent 扁平缓存零分配；直接 buf 位运算 + 维护接收方 _lvl 影子）
	i = 0
	while i < n:
		var v2: int = _g_cur[i]
		var oid: int = _g_oid[i]
		if v2 == _g_sent_val[i] and oid == _g_sent_oid[i]:
			i += 1
			continue
		var dslot = _g_dst_slot[i]
		var dname: String = _g_dst_name[i]
		var before: int = int(dslot._lvl.get(dname, 0))
		dslot._lvl[dname] = v2
		var dfl: PackedInt32Array = _g_dst_fl[i]
		var dgrp = _g_dst_grp[i]
		var dwi: int = _g_dst_wi[i]
		var dm: int = _g_dst_m[i]
		var dim: int = _g_dst_im[i]
		var setm: int = dm if v2 != 0 else 0
		var k2: int = 0
		while k2 < dfl.size():
			var dbuf: PackedInt64Array = dgrp.batches[dfl[k2]].buf
			var o: int = dfl[k2 + 1] + dwi
			dbuf[o] = (dbuf[o] & dim) | setm
			k2 += 2
		_g_sent_val[i] = v2
		_g_sent_oid[i] = oid
		if v2 != before:
			_mark_io_dirty(_g_dst_ent[i])
			perf_dir_gather_links += 1
		i += 1


func _step_dir_links(high: bool) -> void:
	# 整拍路径已经把方向链推完了（本相位）：不再扫一遍。
	# 但主线程集（退役组/散台）不在任何 C++ 表里，它们的方向口仍要每相位推。
	if _io_full_phase_done:
		if not _io_beat_solo.is_empty():
			_step_dir_links_main_subset(high)
		return
	if _dir_ents.is_empty():
		return
	# 方向链 SoA 原生扫描（默认关）：批量 IO 收发双方都满足时，读位+比对+收集变更
	# 整段下沉 C++（_step_dir_links_native）；否则走下面的逐 link GDScript 路径。
	if dir_native_enabled and _ensure_dir_glue():
		_dir_native_was_on = true
		_step_dir_links_native(high)
		return
	# 从原生路径切回 GDScript：原生只维护 C++ 侧的 sent，e.dir_sent 这份已陈旧
	# （可能恰好等于当前输出值，但接收方手里的并非那个值）→ 清空让逐 link 路径首推必写。
	if _dir_native_was_on:
		_dir_native_was_on = false
		for e in _dir_ents:
			if e != null and e.alive:
				e.dir_sent = []
	# 放置期解析接线 + 紧 gather（灰度）：扁平 link 表 + 直接 buf 位运算，零分配两阶段传播。
	if dir_gather_enabled and _ensure_dir_gather():
		_step_dir_links_gather(high)
		return
	# 共享 int 连线轮询（灰度）：cur/last 双 int 整链比对，未变跳过、变了按位写回。
	if dir_wire_enabled:
		_step_dir_links_wire(high)
		return
	var tgt: Array = []
	var tname: Array = []
	var tval: Array = []
	# 与 tgt 一一对应：写回之后用来更新「上次推给这个邻居的值」缓存
	var tsent: Array = []
	var tidx: Array = []
	# 稳态下绝大多数端口这一相位压根没变：只读发送方输出做比对，
	# 不碰接收方（省掉一次 input_level 读 + 一次 set_input + 一次再读 + 标脏）
	var masks: Dictionary = {}
	# P3：本相位已判定「整组输出未变」的批量组（每组只算一次签名）
	var stable_grps: Dictionary = {}
	for e: SWRobotEntity in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		# 占格表或自己的格子变了才重建「邻居 -> 端口对位」缓存：
		# IO 台稳态下不动，这一步每拍都没有任何邻格查询
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
		# P3 事件化：批量 IO 台整组输出本相位未变 + 占格代次未变（无加删/移动/换绑）
		# → 该台每个方向口必然「值==上次推的值且邻居未换」，整台跳过逐口读写。
		# 代次未变保证成员/位置/sent 缓存都有效；输出字未变保证每个口的 v 都没变。
		if dir_event_driven_enabled and e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
			if not stable_grps.has(e.io_batch):
				stable_grps[e.io_batch] = _dir_group_stable(e.io_batch, high)
			if stable_grps[e.io_batch]:
				perf_dir_skipped += 1
				continue
		var links: Array = e.dir_links
		var n: int = links.size()
		var k: int = 0
		while k < n:
			var ln: Array = links[k]
			k += 1
			var other = ln[0]
			if other == null or not other.alive:
				continue
			var v: int = _read_out_masked(e, str(ln[2]), masks)
			var sent: Array = ln[4]
			var idx: int = int(ln[5])
			var rec: Array = sent[idx]
			# 值与接收方都没变 → 这一相位不用写
			if int(rec[0]) == v and int(rec[1]) == int(ln[1]):
				continue
			tgt.append(other)
			tname.append(ln[3])
			tval.append(v)
			tsent.append(sent)
			tidx.append(idx)
	for i in tgt.size():
		var o = tgt[i]
		if o == null or not o.alive:
			continue
		var nm: String = str(tname[i])
		var lv: int = int(tval[i])
		var before: int = read_input_level(o, nm)
		_write_dir_in(o, nm, lv)
		# 记下「这个端口已经同步到这个值」（下次同样的值就不用再走上面那串读写）
		var sent: Array = tsent[i]
		var slot: int = int(tidx[i])
		sent[slot] = [lv, o.get_instance_id()]
		# 真的翻了的接收方要补一次求值（批量台也一样：它的组在相位末统一 tick 一次），
		# 否则它这一相位看到的还是写之前的值，和逐台路径差半拍
		if o.bundle != null and int(read_input_level(o, nm)) != before:
			_mark_io_dirty(o)


# 主线程集（退役组/散台）的方向链推送。整拍路径的 C++ 表只含非退役台，主线程
# 这里补推「至少一端在集内」的 link：
#   集内 → 集内：正常推（两端都在主线程）。
#   表内 → 集内：读表面（可能晚一拍）再写集内 —— 读平面不破坏子线程。
#   集内 → 表内：冻结（写运行中平面会与子线程冲突）；回退逐台后 sent 会补推。
# 与 _step_dir_links 同口径两阶段：先读完所有发送方，再统一写，传播不看遍历顺序。
func _step_dir_links_main_subset(high: bool) -> void:
	if _dir_ents.is_empty() or _io_beat_solo.is_empty():
		return
	var masks: Dictionary = {}
	var tgt: Array = []
	var tname: Array = []
	var tval: Array = []
	var tsent: Array = []
	var tidx: Array = []
	for e: SWRobotEntity in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
		var e_main: bool = _io_beat_solo_set.has(e)
		var links: Array = e.dir_links
		var n: int = links.size()
		var k: int = 0
		while k < n:
			var ln: Array = links[k]
			k += 1
			var other = ln[0]
			if other == null or not other.alive:
				continue
			var o_main: bool = _io_beat_solo_set.has(other)
			# 两端都不在主线程集 → 归 C++ 表；集内 → 表内 冻结（见函数头注释）
			if not o_main or (e_main and not o_main):
				continue
			var v: int = _read_out_masked(e, str(ln[2]), masks)
			var sent: Array = ln[4]
			var idx: int = int(ln[5])
			var rec: Array = sent[idx]
			# 值与接收方都没变 → 这一相位不用写
			if int(rec[0]) == v and int(rec[1]) == int(ln[1]):
				continue
			tgt.append(other)
			tname.append(ln[3])
			tval.append(v)
			tsent.append(sent)
			tidx.append(idx)
	for i in tgt.size():
		var o = tgt[i]
		if o == null or not o.alive:
			continue
		var nm: String = str(tname[i])
		var lv: int = int(tval[i])
		var before: int = read_input_level(o, nm)
		_write_dir_in(o, nm, lv)
		var sent: Array = tsent[i]
		var slot: int = int(tidx[i])
		sent[slot] = [lv, o.get_instance_id()]
		if o.bundle != null and int(read_input_level(o, nm)) != before:
			_mark_io_dirty(o)


# 共享 int 连线轮询（dir_wire_enabled）：与逐 link 路径逐位等价，只是把「逐口比对 sent」
# 换成「整链打包成一个 int，cur/last 两个 int 轮询」。整链未变一次比对跳过全部 N 口；
# 变了才按 cur^last 的变更位写接收方（邻居换人则全位重推）。读发送方仍走 _read_out_masked
# （masks 缓存），写接收方仍走 _write_dir_in + 标脏 —— 与逐 link 路径同一套读写，保证对拍零差异。
func _step_dir_links_wire(high: bool) -> void:
	var masks: Dictionary = {}
	for e: SWRobotEntity in _dir_ents:
		if e == null or not e.alive or not e.has_dir_io:
			continue
		if e.dir_links_gen != _dir_gen or e.dir_links_pos != e.grid_pos:
			_build_dir_links(e)
		var wires: Array = e.dir_wires
		for w in wires:
			var other = w[0]
			if other == null or not other.alive:
				continue
			var oid: int = int(w[1])
			var n: int = int(w[2])
			var outs: Array = w[3]
			var ins: Array = w[4]
			var sent: Array = w[5]
			# 把发送方这 N 个口的输出打包进一个 int（位 i = 第 i 个口）
			var cur: int = 0
			for i in n:
				cur |= _read_out_masked(e, str(outs[i]), masks) << i
			var last: int = int(w[6])
			var woid: int = int(w[7])
			# 两个 int 轮询：值与邻居都没变 → 整链跳过（省掉 N 口的接收方读写）
			if cur == last and oid == woid:
				perf_dir_wire_skipped += 1
				continue
			# 变更位：邻居换人（oid 变）则全位重推，否则只推 cur^last 里翻了的位
			var diff: int = (cur ^ last) if oid == woid else ((1 << n) - 1)
			var i: int = 0
			while i < n:
				if ((diff >> i) & 1) != 0:
					var lv: int = (cur >> i) & 1
					var nm: String = str(ins[i])
					var before: int = read_input_level(other, nm)
					_write_dir_in(other, nm, lv)
					sent[i] = [lv, oid]
					if other.bundle != null and int(read_input_level(other, nm)) != before:
						_mark_io_dirty(other)
				i += 1
			w[6] = cur
			w[7] = oid


# 重建一台的方向链缓存：每项 [邻居, 邻居 instance_id, 我的输出名, 邻居的输入名, sent, sent 下标]。
# 只在「占格表代次变了 / 自己挪了格 / 换了电路」时调用，稳态下每拍零成本。
# 另见 dir_link_table：DES 内核要的是拓扑，不需要这里的 sent 判重语义。
func _build_dir_links(e: SWRobotEntity) -> void:
	var links: Array = []
	var wires: Array = []
	for d in 4:
		var outs: Array = e.dir_outs[d]
		if outs.is_empty():
			continue
		var other = _occupied.get(e.grid_pos + DIR4_VECS[d] * SWDefine.GRID_SIZE, null)
		if other == null or not other.alive or not other.has_dir_io:
			continue
		# 邻居收在「对置方向」那一组上：我向南发，它就从北收
		var ins: Array = other.dir_ins[(d + 2) & 3]
		var n: int = mini(outs.size(), ins.size())
		if n <= 0:
			continue
		var oid: int = other.get_instance_id()
		var sent: Array = _dir_sent_of(e, d, n)
		var out_names: Array = []
		var in_names: Array = []
		for i in n:
			var on: String = str(outs[i])
			var inn: String = str(ins[i])
			# 无条件入线：同步路径每相位靠「值==上次推值 且 邻居未换」判重，链接本身不承载
			# 抑制。首拍输出常为 0，与 _dir_sent_of 给新链填的初值 0 撞上；若这里按初值
			# 预筛掉，接收方的同值输入就永远不会被写（它自己的默认值未必是 0），
			# 链从此错拍——同步路径有「首推必写」保证，这里也必须同样无条件。
			links.append([other, oid, on, inn, sent, i])
			out_names.append(on)
			in_names.append(inn)
		# 共享 int 连线：这条链（本机 d 方向 -> 同一邻居）的 N 个口打包成一组。
		# last=-1 / wire_oid=0 保证首推必写（cur 是 0..2^N-1，必 != -1；真实 oid != 0）。
		wires.append([other, oid, n, out_names, in_names, sent, -1, 0])
	e.dir_links = links
	e.dir_wires = wires
	e.dir_links_gen = _dir_gen
	e.dir_links_pos = e.grid_pos


# 方向口「上次推给邻居的值」缓存：[值, 邻居 instance_id] 两条一组，按方向分开存。
# 为什么连 instance_id 一起存：同一格里换了实体（删掉再放一个）必须重推，
# 否则会按旧缓存跳过第一次写入，接收方永远收不到初始电平。
func _dir_sent_of(e: SWRobotEntity, d: int, n: int) -> Array:
	if e.dir_sent.size() < 4:
		e.dir_sent.resize(4)
	# resize 填进来的是 null，所以这里不能用 `var sent: Array =`：类型化赋值遇 null 直接报错
	var sent = e.dir_sent[d]
	if sent != null and sent.size() == n:
		return sent
	var fresh: Array = []
	fresh.resize(n)
	for i in n:
		fresh[i] = [-1, 0]
	e.dir_sent[d] = fresh
	return fresh


# 方向信号/数据链推格是「本拍所有台 tick 完之后」才写的：接收方这一拍的求值已经做过，
# 读到的是**写之前**的值 —— 波形上它就比发送方晚半拍（看着像 input 慢一点点）。
# 早先是「写一个就当场 tick 一次」，一台一拍能被补算十几次；现在只标脏，
# 本相位末 _flush_io_dirty 统一补一次，并在那里把刚落的这条样本的额外轨按新电平重算。
func _mark_io_dirty(e) -> void:
	if e == null or not e.alive or e.bundle == null:
		return
	if e.io_dirty:
		return
	e.io_dirty = true
	_io_dirty.append(e)


# 相位末统一补算：本相位被改过输入的台各 tick 一次。
# high = 本相位是不是高相位（决定「重算哪条样本」）。
# 为什么只补一次够：同一相位里 clk 电平不变，多个输入写进来只有最后一次值有意义，
# 组合结果与「逐个写、逐个算」的最终值相同（中间值没人读）。
func _flush_io_dirty(high: bool) -> void:
	# 整拍路径已经在 C++ 里把脏组回算 + 脏台补色做完了
	if _io_full_phase_done:
		# 主线程集（退役组/散台）不归 C++ 表，它们的脏台补算留在这里
		if not _io_beat_solo.is_empty():
			_flush_io_dirty_main(high)
		return
	if _io_dirty.is_empty():
		return
	# 换一张新数组再遍历：_refresh_led_color 之类若又标脏，留到下一次 flush，不在这里重入
	var list: Array = _io_dirty
	_io_dirty = []
	# 批量台：先把脏台按组归并，每组只求值一次（整组一次位运算）
	var grps: Array = []
	for e in list:
		if e == null or not e.alive:
			continue
		e.io_dirty = false
		var b = e.bundle
		if b == null or not b.has_method("tick_fast"):
			continue
		if e.io_slot != null and e.bundle == e.io_slot:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	for e in list:
		if e == null or not e.alive:
			continue
		var b = e.bundle
		if b == null:
			continue
		# 灯珠的显示色也在这儿补：IO 环节读的同样是写之前的值，不补就要等到下一拍才亮
		# 刷色移到渲染帧（灰度）：开则这里不补色，留到 _flush_visual 统一刷
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, b)
		_rewrite_io_sample(e, high)


# 主线程集的脏台补算：与 _flush_io_dirty 逐行同口径，只处理主线程集内的台
#（退役组平面归主线程，组 tick / 单台 tick_fast 都不会与子线程冲突）。
func _flush_io_dirty_main(high: bool) -> void:
	if _io_dirty.is_empty():
		return
	var list: Array = _io_dirty
	_io_dirty = []
	var grps: Array = []
	for e in list:
		if e == null or not e.alive:
			continue
		e.io_dirty = false
		if not _io_beat_solo_set.has(e):
			continue
		var b = e.bundle
		if b == null or not b.has_method("tick_fast"):
			continue
		if e.io_slot != null and e.bundle == e.io_slot and e.io_batch != null:
			if not grps.has(e.io_batch):
				grps.append(e.io_batch)
		else:
			b.tick_fast()
	for g in grps:
		g.native_tick_enabled = io_native_glue_enabled
		g.tick()
	for e in list:
		if e == null or not e.alive or not _io_beat_solo_set.has(e):
			continue
		var b = e.bundle
		if b == null:
			continue
		if e.is_led and not led_color_at_render_enabled:
			_refresh_led_color(e, b)
		_rewrite_io_sample(e, high)


# 把「本相位刚落的最后一条样本」的额外轨按现在的电平重算。
# 只改相位对得上的那条：高相位样本 x=1、低相位样本 x=0；对不上说明这台本相位没落样本
# （例如刚被切进观测），那条是上一拍的，改了就串拍。
func _rewrite_io_sample(e, high: bool) -> void:
	if not e.trace_active or e.trace_names.is_empty() or e.timing.is_empty():
		return
	if e.trace_masks.is_empty():
		return
	var last: Vector4i = e.timing[e.timing.size() - 1]
	if (last.x == 1) != high:
		return
	# 补样本要按位读组平面（批量台的 bundle 是共享模板）→ 先确保平面新鲜
	_io_planes_ensure()
	e.trace_masks[e.trace_masks.size() - 1] = int(e.call("_out_mask"))


func _read_dir_out(e, name: String) -> int:
	_io_planes_ensure()
	# 批量台：输出在组平面上，按 bit 读（名字 -> flat/offs 的结果按台缓存）
	if e.batch_grp != null:
		var r: Dictionary = _dir_io_resolve(e, name, true)
		if r.is_empty():
			return 0
		return int(e.batch_grp.read_bits(r["flat"], r["offs"], int(e.batch_bit))) & 1
	if e.bundle == null or not e.bundle.has_method("output_level"):
		return 0
	return 1 if int(e.bundle.output_level(name)) != 0 else 0


# 方向信号批量读：同一组里「同一个名字」整组只读一次平面字，之后每台抽自己的那一位。
# masks 是本次调用的临时缓存（组 -> {名字 -> 64 位掩码}），只在一次 _step_dir_links 里有效。
func _read_out_masked(e, name: String, masks: Dictionary) -> int:
	if e.io_slot == null or e.bundle != e.io_slot or e.io_batch == null:
		return _read_dir_out(e, name)
	var bit: int = int(e.io_slot.bit)
	if bit < 0 or bit >= 64:
		return _read_dir_out(e, name)
	var g = e.io_batch
	var mm = masks.get(g, null)
	if mm == null:
		mm = {}
		masks[g] = mm
	var mv = mm.get(name, null)
	if mv == null:
		mv = g.call("output_mask", name)
		mm[name] = mv
	return int((int(mv) >> bit) & 1)


func _write_dir_in(e, name: String, lv: int) -> void:
	if e.batch_grp != null:
		var r: Dictionary = _dir_io_resolve(e, name, false)
		if r.is_empty():
			return
		e.batch_grp.write_bits(r["flat"], r["offs"], int(e.batch_bit), lv, 0)
		return
	if e.bundle != null and e.bundle.has_method("set_input"):
		e.bundle.set_input(name, lv)


# 批量台的单名字解析（组级表按名字查一次就够，之后每拍直接用）
func _dir_io_resolve(e, name: String, is_out: bool) -> Dictionary:
	var key: String = ("o:" if is_out else "i:") + name
	var hit = e.dir_io_cache.get(key, null)
	if hit != null:
		return hit
	if e.batch_grp == null:
		return {}
	var r: Dictionary = e.batch_grp.resolve_outputs([name]) if is_out \
			else e.batch_grp.resolve_inputs([name])
	e.dir_io_cache[key] = r
	return r


# 换 LED 的显示色。
# 渲染单例就绪时走颜色纹理（阶段C）：写一个 texel（帧末 flush 一次上行），
# 实例缓冲零写入、区块不重建 —— 旧路径每次变色都要重铺实例 + 重建所在区块。
# 兜底（无渲染单例：纯逻辑测试/探针）：仍走 tint 烘焙，两条渲染路径都要顾到：
#   - 被动画层接管的台：重铺那一个实例段（_pending_tint -> refresh_tints）
#   - 烘焙区块里的那一份：标脏所在区块，帧末重建
# **两条都要做**，不能二选一：动画层那份是对的，但区块里那份还是上次烘焙的旧色。
# 取消选中会把实体挂回烘焙层，于是「选中时颜色对、一取消选中又变回旧色」。
func _apply_led_color(e, idx: int) -> void:
	if e.draw_item != null and SWLedColorTexture.instance != null:
		var comp = e.draw_item.getRenderableCompoent()
		if comp != null:
			var slot: int = comp.getLedColorSlot()
			if slot >= 0:
				SWLedColorTexture.instance.set_color(slot, ACTIONS.led_color(idx))
				return
	if e.draw_item != null:
		e.draw_item.tint_color = ACTIONS.led_color(idx)
		e.draw_item.markColorDirty()
	_pending_tint.append(e)
	_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true


# 某台实体电路里的输入口名（分屏右侧要按名字逐个镜电平）。
# 批量台的 bundle 是整组共用的模板，但**名字表**是同一份，读名字没问题
func input_port_names(e) -> Array:
	if e == null or not is_instance_valid(e):
		return []
	var b = e.bundle
	if b == null or not b.has_method("input_names"):
		return []
	return b.input_names()


# 某台实体某个输入口的当前电平（分屏右侧镜像用）。
# 批量台的输入在**组平面**上，bundle 只是共享模板、读到的是 0 —— 必须走组平面
func read_input_level(e, name: String) -> int:
	if e == null or not is_instance_valid(e):
		return 0
	_io_planes_ensure()
	if e.batch_grp != null:
		var r: Dictionary = _dir_io_resolve(e, name, false)
		if r.is_empty():
			return 0
		return int(e.batch_grp.read_bits(r["flat"], r["offs"], int(e.batch_bit))) & 1
	# runner live 时 _lvl 只对观测台逐帧回灌，读前按台同步一次（停表/sync 时是空操作）
	io_lvl_ensure_ent(e)
	var b = e.bundle
	if b != null and b.has_method("input_level"):
		return 1 if int(b.input_level(name)) != 0 else 0
	return 0


# 某台实体某个输出口的当前电平（分屏右侧镜像用）。
# 批量台的输出同样在组平面上，bundle 读到的是共享模板的旧值
func read_output_level(e, name: String) -> int:
	_io_planes_ensure()
	return _read_dir_out(e, name)


# 供面板/测试查询：某个 IO 物品当前的 data_out 与显示色
func io_state_of(e) -> Dictionary:
	if e == null or not e.is_io:
		return {}
	# 刷色移到渲染帧后 led_color 缓存只在帧末更新：查询时懒计算保「此刻」可观测
	var color: int = -1
	if e.is_led:
		color = _led_color_index_now(e) if led_color_at_render_enabled else int(e.led_color)
	return {"kind": e.kind, "data_out": int(e.data_out),
			"led_color": color,
			"circuit": str(e.circuit_file)}
#endregion


func step_beat_high() -> void:
	var _pf_t0: int = Time.get_ticks_usec()
	_act_ents.clear()
	_act_masks.clear()
	_active_groups.clear()
	var _tmp_h0: int = _pf_t0
	#方向位图必须在开拍**之前**刷新：批量检测读的就是上一拍的 sig 电平。
	#这里刷全部组而不是「本拍活跃的组」：活跃集合要扫完实体才知道，
	#而刷一次是词级转置（每 64 台一个 64 位字，整组约 3ms），空组 next_bit=0 直接空转
	if not _groups.is_empty():
		#台数刚跨过阈值：先把还留在逐台路径上的空转台迁进位平面
		if _batch_migrate_pending:
			_batch_migrate_pending = false
			_migrate_idle_to_batch()
		for grp in _groups.values():
			grp.refresh_dir_masks()
	_init_detector()
	_beat_scan += 1
	if _beat_scan >= 128:
		_beat_scan = 0
		_rebuild_beat_ents()
	# 把本拍之前（低相位动作/玩家摆位）的占格表变化同步进 C++ 镜像
	if _beat_act != null:
		_sync_occupied(_occ_needs_full)
		_occ_needs_full = false
	else:
		# 原生镜像缺席期间的变更无法增量补齐，恢复后全量重灌
		_occ_needs_full = true
		_occ_dirty_keys.clear()
		_occ_dirty_vals.clear()
	_beat_gen += 1
	var gen: int = _beat_gen
	perf_h_dir_us += Time.get_ticks_usec() - _tmp_h0
	var _tmp_h1: int = Time.get_ticks_usec()
	#走批量的实体：它们的 tick 必须等**整组输入都写完**才跑（一组一次 tick 顶几千台）
	var batch_ents: Array = []
	var vecs: Array[Vector2i] = DIR8_VECS
	var gs: Vector2i = SWDefine.GRID_SIZE
	# 批量检测：GDScript 只打包每台的位置/朝向/组号/bit，占格查询与码组装交给 C++
	var glist: Array = _groups.values()
	var use_det: bool = _beat_detect != null and not glist.is_empty()
	var scan: Array = _entities if force_full_scan else _beat_ents
	var det_k: int = 0
	if use_det:
		for gi in glist.size():
			glist[gi].detect_id = gi
		_det_sizes.resize(glist.size())
		_det_masks.resize(glist.size())
		var cap: int = scan.size()
		if _det_pos.size() < cap:
			_det_pos.resize(cap)
			_det_dirs.resize(cap)
			_det_bits.resize(cap)
			_det_gids.resize(cap)
		for gi in glist.size():
			_det_sizes[gi] = glist[gi]._codes.size()
			_det_masks[gi] = glist[gi].dir_mask_by_bit
	for e: SWRobotEntity in scan:
		if e.bundle == null:
			continue
		#数据链物品（LED/主控）走自己的每拍路径：force_full_scan 扫的是 _entities，
		#不挡住就会把它们当机器人去算检测码、进动作队列
		if e.is_io:
			continue
		var grp = e.batch_grp
		if grp != null:
			if use_det:
				var p: Vector2i = e.grid_pos
				_det_pos[det_k] = (int(p.x) << 32) | (int(p.y) & 0xffffffff)
				_det_dirs[det_k] = int(e.dir)
				_det_bits[det_k] = e.batch_bit
				_det_gids[det_k] = grp.detect_id
				det_k += 1
			else:
				#内联批量检测：只算电路选中的**那一个方向**。
				#8 次占格查询 × 上万台 = 8 万次字典查，而写进电路的只有一个方向的码。
				#代价：批量实体的 last_detect 不再逐拍刷新（存档/HUD 都不读它）
				var bit: int = e.batch_bit
				var m: int = grp.dir_mask_by_bit[bit]
				var dcode: int = ((m & 1) << 2) | (m & 2) | ((m & 4) >> 2)
				var v: Vector2i = vecs[(int(e.dir) * 2 + dcode) & 7]
				var other = _occupied.get(e.grid_pos + v * gs, null)
				var item: int = 0
				if other != null:
					item = ACTIONS.ITEM_BOX if other.is_box else (ACTIONS.ITEM_LED if other.is_led else (ACTIONS.ITEM_MCU if other.is_io else ACTIONS.ITEM_ROBOT))
				grp._codes[bit] = (dcode << ACTIONS.ITEM_BITS) | item
			if grp.touch_gen != gen:
				grp.touch_gen = gen
				_active_groups.append(grp)
			batch_ents.append(e)
			continue
		#整拍原生快路径：检测码 -> 两次 tick -> 动作位图 全在 C++ 内部走完，
		#每台每拍只跨一次语言（原来要跨 9 次：2 次 set_input + 2 次 tick_fast
		#+ 9 次「名字 -> slot」查表 + 2 次整表拷回）。语义与下面逐函数路径逐位一致。
		#debug_print_circuit 时强制走慢路径：排障日志扫的是全部输出名 + Q 串
		#整个 _beat_high 在这里内联：16 台 3.4kHz 时它是 904 次/帧，
		#原来每轮要过 _beat_high -> detect_code -> e.cell() -> _item_code_at
		#-> abs_dir_of -> encode_code 共五层，现在只剩三个 bundle 方法（下面三行）。
		#为什么不直接拿 e.bundle.beat 句柄：多电路文件时 bundle 是 SWCircuitSet，
		#它没有 beat 字段（每个子电路各持一个），只能走它转发的 beat_* 方法
		if not debug_print_circuit and e.bundle.beat_ready():
			var dir: int = e.bundle.beat_sig_dir()
			#内联 detect_code：abs_dir_of(dir,d) = (posmod(dir,4)*2+d)&7，dir 恒为 0..3
			var a: int = ((int(e.dir) & 3) * 2 + dir) & 7
			var other = _occupied.get(e.grid_pos + DIR8_VECS[a] * SWDefine.GRID_SIZE, null)
			var item: int = 0
			if other != null:
				item = ACTIONS.ITEM_BOX if other.is_box else (ACTIONS.ITEM_LED if other.is_led else (ACTIONS.ITEM_MCU if other.is_io else ACTIONS.ITEM_ROBOT))
			var bm: int = e.bundle.beat_step_high(ACTIONS.encode_code(dir, item))
			if e.trace_active:
				e.push_phase_high(1 if (bm & ACTIONS.MOVE_MASK) != 0 else 0,
						1 if (bm & ACTIONS.ROT_MASK) != 0 else 0)
			#只在这条逐台分支累加：批量台的 beat_ticks 没人读（batch_grp != null 直跳过），
			#而批量循环里每台每拍都 += 1 在万台场景下就是 50ms/帧
			e.beat_ticks += 1
			_act_ents.append(e)
			_act_masks.append(bm)
			continue
		#先按上一拍的 detect_sig_* 选方向、把 8 位检测码写进输入口：
		#同一拍的电平与上升沿锁存就都能立刻用上这个结果
		_write_detect_inputs(e)
		e.bundle.set_input("clk", 0)
		e.bundle.tick_fast()
		e.bundle.set_input("clk", 1)
		e.bundle.tick_fast()
		_finish_high(e)
	#一次跨语言调用：占格查询结果直接写进各组 codes 平面（失败才回退到逐台内联）
	if use_det and det_k > 0:
		var dout: Array = _beat_detect.detect_codes([0, _det_pos, _det_dirs,
				_det_bits, _det_gids, _det_masks, _det_offsets, 0, glist.size(),
				_det_sizes, ACTIONS.ITEM_BITS, ACTIONS.ITEM_ROBOT, ACTIONS.ITEM_BOX, det_k])
		if dout.size() == glist.size():
			for gi in glist.size():
				glist[gi]._codes = dout[gi]
		else:
			_detect_batch_slow(batch_ents)
	#批量组：先 clk=0 跑一遍（让 last_clk 归零），再抬到 1 跑上升沿
	perf_h_ents_us += Time.get_ticks_usec() - _tmp_h1
	var _tmp_h2: int = Time.get_ticks_usec()
	#数据链物品（LED / MCU）：只跑自己的电路，和机器人互不影响
	_step_io_ents()
	if not batch_ents.is_empty():
		#整组高相位：flush 检测码 / clk 两次填充 / 所有子电路两次整拍 / 动作位图转置
		#全在 C++ 里一次跑完（grp 内部自带 GDScript 兜底）
		var bit_base: int = ACTIONS.DETECT_COUNT - 1
		for grp in _active_groups:
			grp.step_high(bit_base)
		#收起尾：批量台只有「本拍真有事」才进低相位队列（没动作的台低相位本来也无事可做，
		#它们的 clk 是整组平面控制的、不需要单台回落）。上万台时这能省掉一整轮遍历
		var mv: int = ACTIONS.MOVE_MASK
		var rt: int = ACTIONS.ROT_MASK
		for e: SWRobotEntity in batch_ents:
			var grp = e.batch_grp
			var mask: int = grp.act_mask_by_bit[e.batch_bit]
			if e.trace_active:
				e.push_phase_high(1 if (mask & mv) != 0 else 0, 1 if (mask & rt) != 0 else 0)
				_act_ents.append(e)
				_act_masks.append(mask)
			elif mask != 0:
				_act_ents.append(e)
				_act_masks.append(mask)
	perf_h_grp_us += Time.get_ticks_usec() - _tmp_h2
	#方向接口：本拍输出写给邻格输入。必须排在**所有 tick 之后**，
	#否则先被写的邻居可能在同拍就用上新值（传播速度取决于遍历顺序）
	_step_dir_links(true)
	# 本相位被改过输入的台统一补算一次（写的时候只标脏）
	_flush_io_dirty(true)
	var _tmp_h3: int = Time.get_ticks_usec()
	perf_high_us += Time.get_ticks_usec() - _pf_t0
	perf_h_tail_us += Time.get_ticks_usec() - _tmp_h3
	perf_beats += 1

# 上升沿相位的整拍原生路径：读方向码 -> 算检测码 -> C++ 里跑完两次 tick -> 动作位图。
# 只算电路选中那一个方向：last_detect 全表是「面板/AI/测试」的契约，
# 生产路径上一个读者都没有（批量路径早就不逐拍刷它了）。
# 8 格全扫实测 6.5us/台/拍（占整拍三分之一），只算一个方向只需 ~0.8us，
# 而电路每拍最多也只用得好一个方向。要全表就调 detect_around(e) 现算（它会写回 last_detect）
#⚠ step_beat_high 的逐台快路径已经把本函数整个内联进循环（每帧 904 次调用太贵）；
#此函数保留给测试/诊断直接调，改这里的逻辑时两边要同步
func _beat_high(e) -> int:
	var dir: int = e.bundle.beat_sig_dir()
	var a: int = ((int(e.dir) & 3) * 2 + dir) & 7
	var other = _occupied.get(e.grid_pos + DIR8_VECS[a] * SWDefine.GRID_SIZE, null)
	var item: int = 0
	if other != null:
		item = ACTIONS.ITEM_BOX if other.is_box else (ACTIONS.ITEM_LED if other.is_led else (ACTIONS.ITEM_MCU if other.is_io else ACTIONS.ITEM_ROBOT))
	return e.bundle.beat_step_high(ACTIONS.encode_code(dir, item))


#上升沿相位对**一台**的收尾（原生路径）：位图已经由 C++ 算好，不用再读输出。
#逐台与批量两条路径只差在「位图从哪读」。
#⚠ 逐台快路径已把这三行内联到 step_beat_high 的循环里（每帧 904 次调用太贵）；
#此函数保留给批量路径复用和测试直接调，别删
func _finish_high_mask(e, mask: int) -> void:
	#clk 停在 1 直到下降沿相位（那里才回落）。只记高相位的样本
	if e.trace_active:
		e.push_phase_high(1 if (mask & ACTIONS.MOVE_MASK) != 0 else 0,
				1 if (mask & ACTIONS.ROT_MASK) != 0 else 0)
	_act_ents.append(e)
	_act_masks.append(mask)


#上升沿相位对**一台**的收尾：读动作位图、落高相位样本、记下这拍要做什么。
#逐台与批量两条路径只差在「位图从哪读」
func _finish_high(e) -> void:
	#一次批量读：位图第 i 位 = ACTION_NAMES[i] 的电平
	var mask: int = e.bundle.read_output_bits(ACTIONS.ACTION_NAMES)
	if debug_print_circuit:
		#排障口径：额外把**所有**输出名扫一遍（含 TABLE 里没登记的中间信号）。
		#打印口径：本拍确实写进去的 clk / 电平为 1 的输出名 / 寄存器 Q 串（高位在后）。
		#计数器"不动"时先看这里：Q 不推进 = 时钟沿没到，Q 推进而输出恒 0 = 电路逻辑问题。
		#日志保持 ASCII：Windows 控制台是 GBK，中文会乱码且没法 grep
		var act_names: Array = []
		for name in e.bundle.output_names():
			if e.bundle.output_level(str(name)) != 0:
				act_names.append(str(name))
		print("[robot-circuit] cell=%s file=%s clk=%d act=%s Q=%s" % [
				str(e.cell()), str(e.circuit_file), e.bundle.input_level("clk"),
				str(act_names), e.bundle.reg_q_text()])
	#clk 停在 1 直到下降沿相位（那里才回落）。只记高相位的样本
	if e.trace_active:
		e.push_phase_high(1 if (mask & ACTIONS.MOVE_MASK) != 0 else 0,
				1 if (mask & ACTIONS.ROT_MASK) != 0 else 0)
	_act_ents.append(e)
	_act_masks.append(mask)

#下降沿相位：clk 回落到 0、执行上升沿相位读到的输出、落低相位样本。
#返回本拍实际移动数
func step_beat_low() -> int:
	var _pf_t0: int = Time.get_ticks_usec()
	var moved: int = 0
	_in_beat_low = true
	# 数据链物品的下降沿（LED/MCU 的 clk 回落 + 低相位样本）。
	# 放最前面：下面两条动作快路径都会提前 return，放后面就永远走不到
	_step_io_low()
	var _tmp_l0: int = Time.get_ticks_usec()
	perf_l_io_us += _tmp_l0 - _pf_t0
	var n_act: int = _act_ents.size()
	#整批原生快路径：一次跨语言调用完成掩码解码 / 目标格 / 占格查询 / 推箱搬移，
	#GDScript 只按结果做实体字段写回 + 视觉登记。失败（-1）原样落到下面的逐台路径。
	if n_act > 0 and _beat_act != null and not force_gdscript_act \
			and _act_masks.size() == n_act:
		var done: int = _step_act_native(n_act)
		if done >= 0:
			_act_ents.clear()
			_act_masks.clear()
			act_hits += 1
			perf_l_act_us += Time.get_ticks_usec() - _tmp_l0
			perf_l_n_act += 1
			#低相位也要把方向信号推一遍：接线是根导线，发送方 clk=0 之后输出变了，
			#接收方这一相位读到的必须跟着变（否则时序图上 input 会和 output 差半拍）
			_step_dir_links(false)
			_flush_io_dirty(false)
			_in_beat_low = false
			if _tick_batch == 0:
				var _tv0: int = Time.get_ticks_usec()
				_flush_visual()
				flush_render()
				perf_l_vis_us += Time.get_ticks_usec() - _tv0
			perf_low_us += Time.get_ticks_usec() - _pf_t0
			return done
	var ids: PackedInt32Array = _kind_ids
	var kn: int = ids.size()
	var mv: int = _mv_mask
	var rt: int = _rt_mask
	for i in _act_ents.size():
		var e: SWRobotEntity = _act_ents[i]
		#高相位到低相位之间这台被删/被清场了：不能再动它（会把死实体塞回占格表）。
		#只查一个 bool 字段：原实现每台一次占格表字典查（Vector2i 哈希），实测 10ms/拍
		if e == null or not e.alive:
			continue
		var mask: int = _act_masks[i]
		#批量的 clk 整组共用一个平面，这里不能单台写（会把整组拨回 0，
		#而那些已经轮到下一拍的台会丢上升沿）；下一拍高相位本来就会重写一次。
		#bundle 判空：高相位到低相位之间隔了半拍，玩家可能在这期间解绑这台
		#（外面若没来得及把实体从 _act_ents 摘掉，这里也不能对着 null 调方法）
		if e.batch_grp == null and e.bundle != null:
			if e.bundle.beat_ready():
				e.bundle.beat_step_low()
			else:
				e.bundle.set_input("clk", 0)
		var acted: int = 0
		#按 SWRobotActions.TABLE 的顺序执行：顺序即同一拍内多个事件同时为 1 时的先后。
		#mask == 0（绝大多数拍）直接跳过，不看表
		if mask != 0:
			for r in kn:
				if (mask & (1 << r)) == 0:
					continue
				#动作 id 是整数：以前这里取字符串再逐个 ==，一万台一拍几万次字符串比较
				var k: int = ids[r]
				if k == ACTIONS.KIND_ROTATE:
					rotate_entity(e, 1)
					acted = 1
				elif k == ACTIONS.KIND_MOVE:
					if move_entity(e):
						moved += 1
						acted = 1
				elif k == ACTIONS.KIND_PUSH:
					if push_entity(e):
						acted = 1
		#时序图两条轨仍只认 move/rotation 的**输出电平**（被挡住时 mv=1 但 acted=0）
		if e.trace_active:
			_recalc_before_low_sample(e)
			e.push_phase_low(1 if (mask & mv) != 0 else 0, 1 if (mask & rt) != 0 else 0, acted)
	_act_ents.clear()
	_act_masks.clear()
	#低相位收尾同样把方向信号推一遍（与上面快路径同一口径）：
	#发送方这一相位的输出变了，接收方的低相位样本要按新电平重算
	_step_dir_links(false)
	_flush_io_dirty(false)
	_in_beat_low = false
	perf_l_act_us += Time.get_ticks_usec() - _tmp_l0
	perf_l_n_act += 1
	#本拍攒下的滑动登记一次提交（逐台起滑在一万台规模下要多 30ms）
	#批内不刷：一帧多拍时留到批末统一落位，否则每拍一次重绘 + 一次起滑覆盖
	if _tick_batch == 0:
		var _tv1: int = Time.get_ticks_usec()
		_flush_visual()
		flush_render()
		perf_l_vis_us += Time.get_ticks_usec() - _tv1
	perf_low_us += Time.get_ticks_usec() - _pf_t0
	return moved


#格子打包值 -> Vector2i。低 32 位是补码（格子坐标可以是负数），必须按符号还原
static func _unpack_cell(v: int) -> Vector2i:
	var y: int = v & 0xffffffff
	if y >= 0x80000000:
		y -= 0x100000000
	return Vector2i(v >> 32, y)


#低相位整批原生执行。返回真正前进的台数；-1 = 本拍不可用（调用方走 GDScript 兜底）。
#顺序约定：
#   1) 先逐台把 clk 回落（与折回路径第一句一致；step_low 幂等，回退时重调无害）
#   2) 一次跨语言调用跑完所有动作（掩码解码 / 目标格 / 占格查询 / 推箱）
#   3) 两遍写回：先把所有「要离开的格」腾空，再统一写新格
#为什么写回要分两遍：同一拍里 A 走进 B 刚腾出的格、或机器人跟进被推箱子的原格时，
#逐台 erase+write 会互相抹掉（B 的旧格被 A 的新格覆盖后再 erase 就把 A 删了）。
func _step_act_native(n: int) -> int:
	#高相位之后玩家可能又放过/删过实体：动作前先把这些增量灌进镜像
	if not _occ_dirty_keys.is_empty():
		_sync_occupied(false)
	var ents: Array = _act_ents
	var mask_arr: PackedInt32Array = _act_masks
	if _act_pack_uids.size() < n:
		_act_pack_uids.resize(n)
		_act_pack_pos.resize(n)
		_act_pack_dirs.resize(n)
		_act_pack_masks.resize(n)
	var uids: PackedInt64Array = _act_pack_uids
	var pos: PackedInt64Array = _act_pack_pos
	var dirs: PackedByteArray = _act_pack_dirs
	var mks: PackedInt32Array = _act_pack_masks
	for i in n:
		var e = ents[i]
		if e == null or not e.alive:
			uids[i] = 0
			pos[i] = 0
			dirs[i] = 0
			mks[i] = 0
			continue
		#批量的 clk 是整组平面控制的（下一拍高相位重写），只有逐台台要单独回落
		if e.batch_grp == null and e.bundle != null:
			if e.bundle.beat_ready():
				e.bundle.beat_step_low()
			else:
				e.bundle.set_input("clk", 0)
		var u: int = int(e.uid)
		if u <= 0:
			#外部直接 new 的实体没进占格镜像：整拍退回 GDScript
			return -1
		var p: Vector2i = e.grid_pos
		uids[i] = u
		pos[i] = (int(p.x) << 32) | (int(p.y) & 0xffffffff)
		dirs[i] = int(e.dir) & 3
		mks[i] = int(mask_arr[i])
	var out: Array = _beat_act.apply([n, uids, pos, dirs, mks])
	if out.size() < 9 or not bool(out[0]):
		return -1
	var out_pos: PackedInt64Array = out[1]
	var out_dir: PackedByteArray = out[2]
	var flags: PackedByteArray = out[3]
	var push_uid: PackedInt64Array = out[6]
	var push_from: PackedInt64Array = out[7]
	var push_to: PackedInt64Array = out[8]
	var occ: Dictionary = _occupied
	var uid_map: Dictionary = _uid_map
	# 同一个箱子可能被连推两次（两台先后推同一格）：C++ 的事件是逐段的
	# （A->B、B->C），写回只需要「首个起点」和「最后终点」，否则 B 会留下幽灵占格
	var box_from: Dictionary = {}
	var box_to: Dictionary = {}
	for pi in push_uid.size():
		var u: int = push_uid[pi]
		if not box_from.has(u):
			box_from[u] = push_from[pi]
		box_to[u] = push_to[pi]
	#---- 第 1 遍：腾空所有要走 / 被推走的格 ----
	for i in n:
		if (int(flags[i]) & ACT_MOVED) == 0:
			continue
		var e = ents[i]
		if e != null and e.alive:
			occ.erase(e.grid_pos)
	for u in box_from.keys():
		var box = uid_map.get(u, null)
		if box != null and box.alive:
			occ.erase(_unpack_cell(box_from[u]))
	#---- 第 2 遍：写回朝向 / 新格 / 视觉登记 / 时序样本 ----
	var instant: bool = _tick_batch > 0
	var mv: int = _mv_mask
	var rt: int = _rt_mask
	for i in n:
		var e = ents[i]
		if e == null or not e.alive:
			continue
		var f: int = int(flags[i])
		if (f & ACT_ROTATED) != 0:
			var from_dir: int = int(e.dir)
			var nd: int = int(out_dir[i])
			e.dir = nd
			if e.draw_item != null:
				e.draw_item.rotation = nd
			if instant:
				_mark_batch(e)
			if not _start_rotate_anim(e, from_dir, nd, instant):
				_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true
		if (f & ACT_MOVED) != 0:
			var from_pos: Vector2i = e.grid_pos
			var to_pos: Vector2i = _unpack_cell(out_pos[i])
			e.grid_pos = to_pos
			occ[to_pos] = e
			_lay_moved(e, from_pos, to_pos)
		#时序图两条轨仍只认 move/rotation 的**输出电平**（被挡住时电平=1 但 acted=0）
		if e.trace_active:
			_recalc_before_low_sample(e)
			var mask: int = int(mask_arr[i])
			e.push_phase_low(1 if (mask & mv) != 0 else 0,
					1 if (mask & rt) != 0 else 0, 1 if (f & ACT_ACTED) != 0 else 0)
	for u in box_to.keys():
		var box = uid_map.get(u, null)
		if box == null or not box.alive:
			continue
		var bfrom: Vector2i = box.grid_pos
		var bto: Vector2i = _unpack_cell(box_to[u])
		box.grid_pos = bto
		occ[bto] = box
		_lay_moved(box, bfrom, bto)
	return int(out[5])


#把**上一拍电路给的方向码**的检测码写进 detect_res_0..7。
# 方向码来自 detect_sig_0..2（编号小的口在左：权重 4/2/1），拼出 0..7 的
#   **相对朝向**方向码（0 正前 / 2 正右 / 4 正后 / 6 正左）；
#   三根全低 = 方向码 0（正前，即机器人当前朝的那一格）—— 没有「不上报」这一态，
#   所以机器人每拍都会回填一个方向的检测结果。
# detect_sig_3..7 是保留位，写了也不参与。
# 写回的口序同样「编号小的在左」：res_0..2 = 方向码（4/2/1，原样回示），
#   res_3..7 = 物品码（16/8/4/2/1，例：00111 = 物品码 7）。
#读的是「上一拍」的输出：此刻电路还没跑本拍的 tick，slot 里就是上一拍的结果。
func _write_detect_inputs(e) -> void:
	if e == null or e.bundle == null:
		return
	var dir: int = _read_sig_dir(e)
	#8 个方向一次扫完：既拿到电路选的那一位（要回写的 res 口），
	#也顺手刷新面板/AI/测试看的全表（原来先 detect_code 再 detect_around，同一格子扫两遍）
	var around: Array = detect_around(e)
	var code: int = int(around[posmod(dir, around.size())])
	#一次循环写 8 个口：编号小的在左（res_0 = 最高位，bit_base = DETECT_COUNT - 1）
	if e.batch_grp != null:
		#批量：先存进组里，等整组输入凑齐再一次性摊到位平面
		e.batch_grp.set_res_code(e.batch_bit, code)
	else:
		e.bundle.write_input_bits(ACTIONS.RES_PORT_NAMES, code, ACTIONS.DETECT_COUNT - 1)
	#内部接口也同步刷一份：面板/AI/测试不跑电路也能看到这拍的检测结果
	e.last_detect = around

#某台机器人本拍写进电路的检测码（8 位：bit7..bit0 = detect_res_0..7）。
#批量路径下 e.bundle 只是共享模板、输入槽不随本台更新，真正的值在组里那份 code 上；
#逐台路径直接按口读回来。分屏壳用它把两边的输入位对齐（否则右侧永远看不到高电平）
func get_detect_code(e) -> int:
	if e == null or e.bundle == null:
		return 0
	if e.batch_grp != null:
		return int(e.batch_grp.get_res_code(e.batch_bit))
	var code:int = 0
	for port in ACTIONS.DETECT_COUNT:
		if e.bundle.input_level(ACTIONS.res_name(port)) != 0:
			code |= 1 << ACTIONS.res_bit(port)
	return code

#把 detect_sig_0..2 拼成方向码（0..7，相对朝向）。
# 编号小的口是高位：sig_0=4、sig_1=2、sig_2=1，所以「110」= 6 = 正左（自己坐标系）；
# 保留位（sig_3..7）不参与，三根全低就是方向码 0（正前）。
func _read_sig_dir(e) -> int:
	#一次批量读三根方向位（原来 3 次 output_level + 3 次名字查）
	var bits: int = e.bundle.read_output_bits(ACTIONS.SIG_DIR_NAMES)
	var dir: int = 0
	for i in ACTIONS.SIG_DIR_COUNT:
		if (bits & (1 << i)) != 0:
			dir |= ACTIONS.sig_weight(i)
	return dir
#endregion

#region 上屏
#把本轮累积的脏区块交给实体层重建（没有视图时只清标记：纯逻辑测试不依赖场景）
func flush_render() -> void:
	if _dirty_chunks.is_empty():
		return
	var chunks: Array[Vector2i] = []
	if lod_render_cull_enabled and _lod_view_valid:
		# P5：只重建与视口（外扩一个区块防 pop-in）相交的脏区块；离屏的留在 _dirty_chunks
		# 里推迟，进视野后下一次 flush 自然补刷。脏标记不丢 => 无回卷旧色。
		var cw: float = float(SWDefine.GRID_SIZE.x * SWDefine.CHUNK_SIZE)
		var vr: Rect2 = _lod_view_rect.grow(cw)
		var deferred: Dictionary[Vector2i, bool] = {}
		for k in _dirty_chunks.keys():
			var cr := Rect2(Vector2(k), Vector2(cw, cw))
			if vr.intersects(cr):
				chunks.append(k)
			else:
				deferred[k] = true
				perf_chunks_culled += 1
		_dirty_chunks = deferred
	else:
		for k in _dirty_chunks.keys():
			chunks.append(k)
		_dirty_chunks.clear()
	perf_dirty_chunks += chunks.size()
	var v := _get_view()
	if v != null and v.has_method("refresh_chunks"):
		v.call("refresh_chunks", chunks)

#开局兜底：把所有实体所在区块标脏重建一次。读档可能发生在视口矩形生效之前
#（那次 flush 被离屏剔除推迟），也可能区块先按空内容烘好；只在开局调一次，
#不在热路径上，保证「重开游戏立刻看到上次摆的东西」。
func refresh_all_render() -> void:
	for e in _entities:
		_dirty_chunks[SWCommon.GetChunkPos(e.grid_pos)] = true
	flush_render()
#endregion

#region 场景状态存取
#切出机器人场景时把「摆了哪些机器人、朝向、绑的哪条电路」存下来，
#回来时整表重建。只存摆位不存电路状态：bundle 是 .swcir 加载出来的，
#重存一遍反而会把玩家刚在电路场景改好的网表盖回旧的。
func to_dict() -> Dictionary:
	# 存档要读批量台平面里的开关/寄存器真值 → 按需交还一次（平时帧末不 dump）
	_io_planes_ensure()
	var robots: Array = []
	var boxes: Array = []
	var leds: Array = []
	var mcus: Array = []
	#存盘前先把「正在界面上」的那台采集回来，否则它的开关/寄存器改动会丢
	if _live_entity != null and is_instance_valid(_live_entity):
		capture_entity_live_state(_live_entity)
	for e in _entities:
		var c: Vector2i = e.cell()
		#箱子只有摆位（不跟节拍、没朝向、没电路），单独一张表
		if e.kind == KIND_BOX:
			boxes.append({"x": c.x, "y": c.y})
			continue
		#数据链物品没有朝向：只有摆位 + 绑的电路（显示色/data_out 都是每拍算出来的，不存）
		if e.kind == KIND_LED:
			leds.append({"x": c.x, "y": c.y, "circuit": str(e.circuit_file),
					"state": e.call("live_state_to_dict")})
			continue
		if e.kind == KIND_MCU:
			mcus.append({"x": c.x, "y": c.y, "circuit": str(e.circuit_file),
					"state": e.call("live_state_to_dict")})
			continue
		robots.append({
			"x": c.x, "y": c.y,
			"dir": int(e.dir),
			"circuit": str(e.circuit_file),
			"state": e.call("live_state_to_dict")})
	return {"version": 4, "robots": robots, "boxes": boxes, "leds": leds, "mcus": mcus}

#按 to_dict 重建；返回真正建出来的机器人数（被删掉的电路文件会解绑但仍保留机器人）
#先建箱子再建机器人：正常存档两者不会重叠；真撞上了后建的（机器人）会被占格挡掉，
#不为此做位置迁移——那种存档本来就不该存在
func load_from_dict(data: Dictionary) -> int:
	clear_entities()
	#旧存档（version 1）没有 boxes 字段，缺省当空数组
	for b in data.get("boxes", []):
		#JSON 数字回来是 float，统一 int() 一下
		spawn_box(Vector2i(int(b.get("x", 0)), int(b.get("y", 0))) * SWDefine.GRID_SIZE)
	#数据链物品（version 3 才有的字段）：先摆再绑，绑失败就留着未绑定的那一台
	for l in data.get("leds", []):
		var el = spawn_led(Vector2i(int(l.get("x", 0)), int(l.get("y", 0))) * SWDefine.GRID_SIZE)
		if el == null:
			continue
		var lf: String = str(l.get("circuit", ""))
		#读档值先记到身上，再绑：bind_circuit 建好仿真后才谈得上灌
		if not lf.is_empty():
			bind_circuit(el, lf)
			_restore_live_state(el, l.get("state", null))
	for m in data.get("mcus", []):
		var em = spawn_mcu(Vector2i(int(m.get("x", 0)), int(m.get("y", 0))) * SWDefine.GRID_SIZE)
		if em == null:
			continue
		var mf: String = str(m.get("circuit", ""))
		if not mf.is_empty():
			bind_circuit(em, mf)
			_restore_live_state(em, m.get("state", null))
	var n: int = 0
	for r in data.get("robots", []):
		#JSON 数字回来是 float，统一 int() 一下
		var cell := Vector2i(int(r.get("x", 0)), int(r.get("y", 0)))
		var e = spawn_robot(cell * SWDefine.GRID_SIZE, int(r.get("dir", 0)))
		if e == null:
			continue
		n += 1
		var f: String = str(r.get("circuit", ""))
		#文件被删了/改坏了就保持未绑定：机器人还在，只是不跟拍，比整台消失好
		if not f.is_empty():
			bind_circuit(e, f)
			_restore_live_state(e, r.get("state", null))
	flush_render()
	return n


# 读档恢复一台物品自己的电路状态，并立刻灌进它的仿真。
# version < 4 的存档没有 state 字段（那时开关/寄存器是全体共享的）：保持空壳，
# 行为退回「用电路默认值」—— 旧存档照常能读，只是没有按台隔离的历史状态可还原
func _restore_live_state(e, d) -> void:
	if e == null or not is_instance_valid(e) or not (d is Dictionary) or (d as Dictionary).is_empty():
		return
	e.call("set_live_state_from_dict", d)
	apply_entity_live_state(e)

## 当前存档根下的场景状态文件全路径。
##
## 为什么在调用时才拼（而不是 const）：存档根依赖环境变量 DSH_TEST_SAVE_DIR，
## 只有运行时才确定；见文件头 STATE_FILE_NAME 处的说明。
static func state_path() -> String:
	return SWSaveManager._get_save_dir().path_join(STATE_FILE_NAME)


func save_state(path: String = "") -> bool:
	var target: String = path if not path.is_empty() else state_path()
	_ensure_state_dir(target)
	var f := FileAccess.open(target, FileAccess.WRITE)
	if f == null:
		push_warning("[EntityLayer] 场景状态写不进去: " + target)
		return false
	f.store_string(JSON.stringify(to_dict(), "\t"))
	f.close()
	return true

#取不到文件/格式不对都当「没有状态」，不能把现有实体清空以后再报错
func load_state(path: String = "") -> int:
	var target: String = path if not path.is_empty() else state_path()
	if not FileAccess.file_exists(target):
		return 0
	var data = JSON.parse_string(FileAccess.get_file_as_string(target))
	if typeof(data) != TYPE_DICTIONARY:
		push_warning("[EntityLayer] 场景状态文件坏了，忽略: " + target)
		return 0
	return load_from_dict(data)

static func _ensure_state_dir(target: String) -> void:
	var base: String = target.get_base_dir()
	if not DirAccess.dir_exists_absolute(base):
		DirAccess.make_dir_recursive_absolute(base)
#endregion
