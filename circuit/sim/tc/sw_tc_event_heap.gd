class_name SWTCEventHeap extends RefCounted

# ==========================================================================
# TC 风格事件堆（指南 §4.3 SimEventHeap）。
#
# 平铺数组存事件，不存对象：_time/_seq/_net/_value 四条平行数组。
# 比较键 (time, seq) 字典序 —— 同刻事件按入堆顺序执行。入堆顺序由遍历顺序
# 决定，所以内核里一切遍历都按数组下标升序（net/gate/dff 的 id 即下标），
# 不依赖 Dictionary 哈希顺序。这是「存档可复现 / 回放可复现」的唯一保证。
#
# 与指南 pop_min() 返回 [t, net, v] 的差别：这里多返回一个 seq（四元组），
# 因为单 pending 槽 + 惰性删除需要靠 seq 识别被覆盖的旧事件（指南的
# SimNet.pending_seq 正是为此存在；只比 time/value 会误放被取消的毛刺）。
# ==========================================================================

var _time: PackedInt64Array = PackedInt64Array()
var _seq: PackedInt64Array = PackedInt64Array()
var _net: PackedInt32Array = PackedInt32Array()
var _value: PackedInt32Array = PackedInt32Array()

var _seq_counter: int = 0


func size() -> int:
	return _time.size()


func is_empty() -> bool:
	return _time.is_empty()


func clear() -> void:
	_time.clear()
	_seq.clear()
	_net.clear()
	_value.clear()
	_seq_counter = 0


# 入堆，返回本事件的 seq（调用方把它写进 net.pending_seq）
func push(t: int, net_index: int, v: int) -> int:
	var s: int = _seq_counter
	_seq_counter += 1
	var i: int = _time.size()
	_time.append(t)
	_seq.append(s)
	_net.append(net_index)
	_value.append(v)
	_sift_up(i)
	return s


# 堆顶看一眼但不弹出（settle 用它判断「下一事件是否已到时钟沿」，
# 避免弹出再塞回时 seq 被重新分配、破坏同刻事件的确定顺序）
func peek_min() -> Array:
	if _time.is_empty():
		return []
	return [_time[0], _net[0], _value[0], _seq[0]]


# 弹出最小事件 [time, net_index, value, seq]；空堆返回 []
func pop_min() -> Array:
	if _time.is_empty():
		return []
	var out := [_time[0], _net[0], _value[0], _seq[0]]
	var last: int = _time.size() - 1
	_swap(0, last)
	_time.resize(last)
	_seq.resize(last)
	_net.resize(last)
	_value.resize(last)
	if last > 0:
		_sift_down(0)
	return out


# 快照 / 恢复用（确定性回放）
func dump() -> Dictionary:
	return {
		"time": _time.duplicate(),
		"seq": _seq.duplicate(),
		"net": _net.duplicate(),
		"value": _value.duplicate(),
		"seq_counter": _seq_counter,
	}


func load_dump(d: Dictionary) -> void:
	_time = d.get("time", PackedInt64Array())
	_seq = d.get("seq", PackedInt64Array())
	_net = d.get("net", PackedInt32Array())
	_value = d.get("value", PackedInt32Array())
	_seq_counter = int(d.get("seq_counter", 0))


# ===== 内部：标准二叉最小堆 =====
func _less(a: int, b: int) -> bool:
	if _time[a] != _time[b]:
		return _time[a] < _time[b]
	return _seq[a] < _seq[b]


func _swap(a: int, b: int) -> void:
	var t: int = _time[a]; _time[a] = _time[b]; _time[b] = t
	var s: int = _seq[a]; _seq[a] = _seq[b]; _seq[b] = s
	var n: int = _net[a]; _net[a] = _net[b]; _net[b] = n
	var v: int = _value[a]; _value[a] = _value[b]; _value[b] = v


func _sift_up(i: int) -> void:
	while i > 0:
		var p: int = (i - 1) >> 1
		if not _less(i, p):
			break
		_swap(i, p)
		i = p


func _sift_down(i: int) -> void:
	var n: int = _time.size()
	while true:
		var l: int = i * 2 + 1
		if l >= n:
			break
		var r: int = l + 1
		var m: int = l
		if r < n and _less(r, l):
			m = r
		if not _less(m, i):
			break
		_swap(i, m)
		i = m