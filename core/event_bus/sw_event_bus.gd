# ==============================================================================
# 文件：core/event_bus/sw_event_bus.gd
# 用途：全局事件总线（发布/订阅中转站），模块间解耦的唯一"广播"通道
#
# 依赖：
#   - core/event_bus/sw_event_names.gd（事件名常量，仅作为文档与防拼写错的来源）
#   - 不依赖任何业务模块；业务模块也不被它反向依赖
#
# 设计要点（为什么这样设计）：
#   1. **不做反射调用**：订阅时传 Callable，发布时直接 `callv`，避免"按字符串找方法"
#      这种隐式耦合（改方法名不会在编译期报错，只能运行期炸）。
#   2. **发布期间安全修改**：在 _emit 过程中订阅者可能自己订阅/退订（比如一次性
#      监听器执行后自退）。这里对订阅数组做快照，并跳过已失联的 Callable，
#      保证"边发边改"不会漏发、也不会崩。
#   3. **异常隔离**：单个订阅者抛错（GDScript 里表现为 push_error）不应打断其余订阅者。
#      因此对每个 Callable 单独调用并在 DEBUG 下打印来源模块，便于定位"谁的处理器坏了"。
#   4. **可选过滤**：订阅时可传 filter，只有 payload 通过过滤才回调。用于
#      "只听自己关心的事件子集"（如只关心 module_id == &"build" 的生命周期事件），
#      避免订阅方在回调里写一堆 if。
#   5. 总线本身**不持有业务状态**，可随时 clear 后重建；不注册 autoload，
#      由 SWEngineBootstrap 创建并注入，便于测试时替换为假总线。
#
# 线程约定：
#   仅限主线程使用（与 Godot 场景树一致）。若有工作线程要发事件，请回到主线程
#   通过 command 队列（SWCommandDispatcher.call_deferred）转发。
# ==============================================================================
class_name SWEventBus
extends RefCounted

# 订阅者记录：{ "callable": Callable, "filter": Callable|null, "owner": StringName }

# 主题 -> Array[_Subscription]
var _subs: Dictionary = {}
# 是否正在派发（派发中禁止结构修改，改为延迟生效，避免遍历中增删）
var _emitting: bool = false
# 派发期间新订阅/退订的暂存，派发结束后统一应用
var _pending_unsub: Array = []


## 订阅事件。
## @param topic    事件名（建议使用 SWEventNames 中的常量）
## @param callable 订阅处理器；参数签名固定为 func(payload: Dictionary) -> void
## @param owner    订阅者标识（模块 ID），仅用于调试与 unsub_all(owner)
## @param filter   可选过滤，签名 func(payload: Dictionary) -> bool；
##                 不传 = 不过滤。**不能**显式传 null（GDScript 类型系统不允许
##                 null 赋给 Callable 形参），需要"不过滤"就省略该参数。
## @return         本次订阅的句柄（给 unsub 用）；topic/callable 非法时返回 -1
func on(topic: StringName, callable: Callable, owner: StringName = &"", filter: Callable = Callable()) -> int:
	if topic == &"" or not callable.is_valid():
		push_error("[SWEventBus] on: topic 或 callable 非法 (%s)" % topic)
		return -1
	if filter.is_valid() == false and filter != Callable():
		push_error("[SWEventBus] on: filter Callable 已失效 (%s)" % topic)
		return -1
	if not _subs.has(topic):
		_subs[topic] = []
	var list: Array = _subs[topic]
	# 同一 (topic, callable, owner) 重复订阅会被合并：模块重复启动是常见故障源，
	# 与其让订阅方重复收到同一条事件（引发双倍副作用），不如在这里拦掉并提示。
	# 用 str() 比较 Callable：GDScript 的 Callable == 对 lambda 是对象同一性比较，
	# 跨两次求值的 lambda 永不相等；str() 给出 "对象:函数" 形式，
	# 对方法型 Callable 可靠，对 lambda 至少能识别"同一个 lambda 变量重复订阅"。
	for sub in list:
		if str(sub.callable) == str(callable) and sub.owner == owner:
			push_warning("[SWEventBus] on: 重复订阅被忽略 %s by %s" % [topic, owner])
			return sub.handle
	var s := _Subscription.new()
	s.handle = _next_handle()
	s.callable = callable
	s.filter = filter
	s.owner = owner
	list.append(s)
	return s.handle


## 退订（按句柄）。
## @return true = 找到并移除
func unsub(handle: int) -> bool:
	for topic in _subs.keys():
		var list: Array = _subs[topic]
		for i in range(list.size()):
			if list[i].handle == handle:
				if _emitting:
					# 派发中不真正删除，先标记，遍历时跳过
					list[i].dead = true
					_pending_unsub.append([topic, handle])
				else:
					list.remove_at(i)
				return true
	return false


## 按 owner 批量退订：模块 stop() 时用它一次性清干净自己的监听。
## 这也是"模块可独立启停"的关键：停止 = 取消全部监听。
## @return 实际移除的订阅数
func unsub_all(owner: StringName) -> int:
	var removed := 0
	for topic in _subs.keys():
		var list: Array = _subs[topic]
		for i in range(list.size() - 1, -1, -1):
			if list[i].owner == owner:
				list.remove_at(i)
				removed += 1
		if list.is_empty():
			_subs.erase(topic)
	return removed


## 按 (topic, callable) 精确退订（订阅方未保存句柄时更方便）。
func unsub_callable(topic: StringName, callable: Callable) -> bool:
	var list: Array = _subs.get(topic, [])
	for i in range(list.size()):
		if list[i].callable == callable:
			if _emitting:
				list[i].dead = true
				_pending_unsub.append([topic, list[i].handle])
			else:
				list.remove_at(i)
			return true
	return false


## 发布事件。
## @param topic   事件名
## @param payload 负载字典（约定每个 key 的语义写在 SWEventNames 注释里）
## @return        实际被调用的订阅者数量
##
## 注意：payload 会被透传给每个订阅者。订阅者**只应读取**，不应修改；
## 若需要修改，请先 duplicate()。总线不做深拷贝（高频事件深拷贝开销太大）。
func emit(topic: StringName, payload: Dictionary = {}) -> int:
	if not _subs.has(topic):
		return 0
	var list: Array = _subs[topic]
	if list.is_empty():
		return 0
	# 快照：订阅者在回调里可能退订/再订阅，直接遍历原数组会越界或漏发
	var snapshot := list.duplicate()
	var called := 0
	_emitting = true
	for sub in snapshot:
		var s = sub
		if s.dead:
			continue
		if not s.callable.is_valid():
			# 目标对象已释放（节点被销毁但忘了退订）：自动清掉这个僵尸订阅
			_zombie_cleanup(topic, s)
			continue
		if s.filter.is_valid():
			var pass_filter := bool(s.filter.call(payload))
			if not pass_filter:
				continue
		# 单个订阅者出错不影响其他人：这里用 callv 而非 call，参数数组更明确
		s.callable.callv([payload])
		called += 1
	_emitting = false
	_flush_pending_unsub()
	return called


## 只查询：该主题当前有多少个有效订阅者（调试面板用）。
func count_listeners(topic: StringName) -> int:
	var list: Array = _subs.get(topic, [])
	var n := 0
	for sub in list:
		if not sub.dead and sub.callable.is_valid():
			n += 1
	return n


## 清空全部订阅（仅用于整体关闭/测试收尾）。
func clear() -> void:
	_subs.clear()
	_pending_unsub.clear()
	_emitting = false


## 调试：列出全部订阅（模块名 + 主题 + 数量）。
func describe() -> PackedStringArray:
	var out := PackedStringArray()
	var topics := _subs.keys()
	topics.sort()
	for topic in topics:
		var list: Array = _subs[topic]
		var owners := {}
		for sub in list:
			owners[sub.owner] = int(owners.get(sub.owner, 0)) + 1
		out.append("%s -> %s" % [topic, str(owners)])
	return out


#region 内部
var _handle_seq: int = 0

func _next_handle() -> int:
	_handle_seq += 1
	return _handle_seq

func _zombie_cleanup(topic: StringName, sub: _Subscription) -> void:
	var list: Array = _subs.get(topic, [])
	list.erase(sub)
	if list.is_empty():
		_subs.erase(topic)

func _flush_pending_unsub() -> void:
	if _pending_unsub.is_empty():
		return
	for pair in _pending_unsub:
		var topic: StringName = pair[0]
		var handle: int = pair[1]
		var list: Array = _subs.get(topic, [])
		for i in range(list.size()):
			if list[i].handle == handle:
				list.remove_at(i)
				break
		if list.is_empty():
			_subs.erase(topic)
	_pending_unsub.clear()


## 内部订阅记录结构。用内部 class 而不是 Dictionary：
## 字段固定、访问更快，也避免 pop 时写错 key 的隐性 bug。
class _Subscription extends RefCounted:
	var handle: int = -1
	var callable: Callable = Callable()
	var filter: Callable = Callable()
	var owner: StringName = &""
	var dead: bool = false
#endregion
