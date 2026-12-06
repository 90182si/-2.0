extends RefCounted
# 代码框（Verilog / 汇编两种视图）的后台生成作业：一个实例管一根 WorkerThreadPool
# 任务 + 一把互斥锁。
#
# 为什么要单独一个对象：生成（建档 → 排序 → 化简 → 出文本；汇编页还要再过一遍
# gate 编译 + JIT 编译）在几百上千元件的电路上要几十毫秒，放在主线程就是把界面卡住一下。
# 这里把它整体挪到工作线程，主线程每帧只做两件极轻的事：① 看看有没有新结果要收；
# ② 需要时重启任务。
#
# 线程划分（严格遵守）：
#   - 主线程：submit() / poll() / has_task() / take_task_id()
#   - 工作线程：_runner()（只读 _snapshot，产出文本）与 _on_task_finished()
#     （只写 _lock 保护下的字段）
#   - **绝不能**在工作线程里碰 Node / 树 / 场景，包括 Callable 指向的 Node 方法。
#     所以快照由主线程拍好，线程里只是纯数据运算。
#
# 重启语义（玩家要的行为）：「正在算就作废重来」，而不是排队。
# WorkerThreadPool 不支持强行 kill，所以用代号（generation）作废，
# 并且把一枚「中止回调」交到工作线程手里（见 _run）：
#   - 代号变了 → 这一轮启动晚了，直接退出，不白算一遍；
#   - 已经进到建模/排序/化简阶段 → 也在下一个检查点收工（见 sw_verilog_emitter 的
#     set_abort_check），不再把整趟跑完——不然新的一轮要排在它后面，玩家会看到
#     「改了一下，代码过了很久才变」；
#   - 万一是收不了工的阶段（比如 JIT 编译那一段），算完也丢弃（结果代号码对不上）。
# 主线程还要保证「同一帧最多重启一次」：否则每帧一个信号会把任务反复掐掉，
# 永远跑不完（最早的设计就是这么卡死的）。


# 工作线程只写这几个字段，读写都必须在 _lock 里。
# _out_payload 是**产物字典**（面板自己解释，至少带 text；Verilog 还带行号映射），
# 不直接把「一段文本」写死在这里，是因为两种视图（Verilog / 汇编）共用这份作业。
var _lock := Mutex.new()
var _out_payload: Dictionary = {}
var _out_text: String = ""   # = _out_payload["text"]，纯粹给 result_text() 省一次拆包
var _out_gen: int = -1      # 这份结果属于哪一代任务
var _out_seq: int = 0       # 完成序号：主线程靠它判断「有没有新结果」
var _out_error: String = ""

# 主线程状态。
# **必须是列表**：连续改动时被顶掉的旧任务仍挂在池子里，
# 只记最后一个号会让旧任务永远收不回来（内存泄漏 + 结果错位）。
var _gen_counter: int = 0
var _tasks: Array = []
var _done_seq: int = 0

# 待办：有任务在跑时，新的请求只存这里，等它落地后再派发（见 submit）
var _pending_gen: int = -1
var _pending_snap: Array = []
var _pending_runner: Callable = Callable()

# 内部代号，只由主线程写、工作线程只读（用来判断自己那一代是否被顶掉）。
# 快照与回调**不放在这里**——它们随任务走 bind()，见 submit/_run。
var _gen: int = 0

const NO_TASK: int = -1


# 主线程：当前这一代的代号
func gen() -> int:
	return _gen_counter


# 主线程：第 n 代任务是否已经挂着
func has_task() -> bool:
	return not _tasks.is_empty()


# 交出当前最靠后的任务号（调用方据此判断该不该等它结束），然后清空
func take_task_id() -> int:
	var id: int = pending_task_id()
	_tasks = []
	return id


# 主线程：拍一份快照、发一个新的代号。
#
# runner 会被工作线程这样调：runner.call(snapshot, is_stale)
#   - snapshot：主线程拍好的纯数据（工作线程只读）；
#   - is_stale：一枚无参回调，返回 true 就表示「这一轮已被更新的任务顶掉」。
#     导出器会把它注册成中止检查（emitter.set_abort_check），算到一半就能收工。
#   runner 可以再 bind() 别的参数（面板用它把视图名一起带进去），
#   那样签名就是 runner(snapshot, is_stale, 追加参数…)。
#   runner 的返回值应当是一个字典（至少带 text），原样交给 result_payload()。
#
# **同一时刻池子里只挂一个任务**。这是关键约束，别改回去：
# WorkerThreadPool.add_task 要拿池子的全局锁，而导出线程全程持有它，
# 于是「边算边提交」时主线程每次 submit 最坏卡 30 ms（实测），
# 旧任务还会一个接一个排队把整轮导出跑完再丢掉结果（实测堆了 31 个）。
# 现在改成：有任务在跑就只把新快照存成「待办」，等它落地后再派发。
# 这样每次改动对主线程的代价就是「存两个字段」，恒定在微秒级。
func submit(snapshot: Array, runner: Callable) -> void:
	_gen_counter += 1
	_gen = _gen_counter
	# 快照与回调随任务走，不放共享字段（见 _run 的注释）
	_pending_snap = snapshot
	_pending_runner = runner
	_pending_gen = _gen_counter
	if _tasks.is_empty():
		_dispatch()


# 主线程：把「待办」派出去。调用前必须保证 _tasks 是空的。
func _dispatch() -> void:
	if _pending_gen < 0:
		return
	var my_gen: int = _pending_gen
	var snap: Array = _pending_snap
	var runner: Callable = _pending_runner
	_pending_gen = -1
	_pending_snap = []
	_pending_runner = Callable()
	var job: Callable = Callable(self, "_run").bind(my_gen, snap, runner)
	_tasks.append(WorkerThreadPool.add_task(job, true, "VerilogExport"))


# 工作线程入口。三个参数全部由 bind() 在派任务时固定，
# 不在线程里回头读任何主线程会改的字段（见 submit 的注释）。
func _run(task_gen: int, snap: Array, runner: Callable) -> void:
	# 代号**由调用方在派任务时就绑好**，不能在里面对着 _gen 现读：
	# 线程真正开跑时 _gen 可能已经翻了好几代，现读会把自己的轮次误判成「已被顶掉」，
	# 于是每一轮都空转退出、一个结果都落不下来（踩过：连续改 60 帧后代码框永远停在「等待电路…」）。
	var my_gen: int = task_gen
	var payload: Dictionary = {}
	var done: bool = false
	# 排到队时先看一眼代号：已经作废的这轮干脆不干，省掉一整次导出
	if not _superseded(my_gen) and runner.is_valid():
		# 中止回调绑定本轮的代号：线程里每次问的都是「我这一代还算数吗」
		var is_stale: Callable = Callable(self, "_superseded").bind(my_gen)
		var result: Variant = runner.call(snap, is_stale)
		payload = result if result is Dictionary else {"text": str(result)}
		done = true
	# 只有「真的算完了、而且代号没变」才落结果。
	# 被作废的那一轮什么都不写——否则它会用空串覆盖掉别人的结果，
	# 代码框会闪一下变空（_seq 一变 poll 就会取走）。
	if not done or _superseded(my_gen):
		return
	_lock.lock()
	_out_payload = payload
	_out_text = str(payload.get("text", ""))
	_out_error = str(payload.get("error", ""))
	_out_gen = my_gen
	_out_seq += 1
	_lock.unlock()


# 这一代是不是已经被更新的任务顶掉了
func _superseded(my_gen: int) -> bool:
	# _gen 只由主线程在 submit 里写。这里读到旧值最多让作废晚一轮，
	# 真正的结果还会在 poll() 里按代号再筛一次，不会出错。
	return my_gen != _gen


# 主线程：作废当前这一代，但**不派新任务**。
# 在跑的那一轮算完会发现代号变了，自己把结果丢掉。
func supersede() -> void:
	_gen_counter += 1
	_gen = _gen_counter


# 主线程：回收已经跑完的任务号，并顺手把「待办」派出去。**绝不等待**。
# WorkerThreadPool.wait_for_task_completion 即便任务已完成，也要走一次
# 与工作线程的同步，实测最坏能把主线程卡 79 ms（踩过）。
# 自从改成「同一时刻只挂一个任务」，这里最多只有一两个号，开销可以忽略。
# 返回 true 表示这次摘掉了至少一个。
func reap_if_done() -> bool:
	var kept: Array = []
	var reaped: bool = false
	for id in _tasks:
		if WorkerThreadPool.is_task_completed(id):
			reaped = true
		else:
			kept.append(id)
	_tasks = kept
	# 上一轮腾出槽位了，把攒下的最新一次改动派出去
	if _tasks.is_empty() and _pending_gen >= 0:
		_dispatch()
	return reaped


# 主线程：还在跑的任务号（退出时兜底用，正常帧里不调用）
func pending_tasks() -> Array:
	return _tasks.duplicate()


func pending_task_id() -> int:
	if _tasks.is_empty():
		return NO_TASK
	return int(_tasks[_tasks.size() - 1])


# 主线程：有没有属于「当前这一代」的新结果。有就返回 true 并记下已收序号。
func poll() -> bool:
	_lock.lock()
	var ok: bool = _out_seq > _done_seq and _out_gen == _gen
	if ok:
		_done_seq = _out_seq
	_lock.unlock()
	return ok


# 主线程：取最近一次属于当前代号的结果（poll 返回 true 之后调用）
func result_text() -> String:
	_lock.lock()
	var t: String = _out_text
	_lock.unlock()
	return t


# 主线程：取整份产物（text / lines / 视图名…）。
# 深拷贝一份再交出去：工作线程已经收工，但两边共用一个 Dictionary 实例
# 总归容易踩「谁在读谁在写」的怀疑，这里多花的一次拷贝只有几千项。
func result_payload() -> Dictionary:
	_lock.lock()
	var p: Dictionary = _out_payload.duplicate(true)
	_lock.unlock()
	return p


func result_error() -> String:
	_lock.lock()
	var e: String = _out_error
	_lock.unlock()
	return e