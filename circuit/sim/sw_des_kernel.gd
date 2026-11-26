class_name SWDesKernel extends RefCounted

# 异步离散事件仿真（DES）内核（物品级）。见 docs/异步离散事件仿真重构计划.md §3。
# 全局事件最小堆按 (虚拟时间 t, seq) 排序；同一 t 内的事件按 seq 顺序处理（delta-cycle），
# 物品输出变化经 link 表传播成下级输入事件（t+prop_delay）。零延迟 + delta 收敛 ≈ 同步 settle。
# 内部求值复用 SWCircuitBundle（语义不变），本内核只管物品间调度。

const DELTA_CAP: int = 256  # 单时刻最多处理事件数（防跨物品反馈环振荡）

var items: Array = []
# "src_idx|out_name" -> [[dst_idx, dst_in_name], ...]
var adj: Dictionary = {}
var prop_delay: int = 0

# 事件 = [t, seq, item_idx, kind, a, b]；kind 0=clk(a=level) 1=input(a=name,b=level)
var _heap: Array = []
var _seq: int = 0
var cur_time: int = -1
var _delta_count: int = 0

# 统计
var events: int = 0
var overflow: int = 0
var max_delta: int = 0


func add_item(item) -> int:
	items.append(item)
	return items.size() - 1


func add_link(src: int, out_name: String, dst: int, in_name: String, delay: int = 0) -> void:
	var key: String = str(src) + "|" + out_name
	if not adj.has(key):
		adj[key] = []
	adj[key].append([dst, in_name, delay])


func schedule(t: int, item_idx: int, kind: int, a, b = 0) -> void:
	_seq += 1
	_push([t, _seq, item_idx, kind, a, b])


# 全局时钟：给一组物品每拍排 clk 上升沿(2b)/下降沿(2b+1)，镜像同步高/低相位。
func schedule_global_clock(idxs: Array, beats: int, start: int = 0) -> void:
	for b in beats:
		var tr: int = start + b * 2
		for idx in idxs:
			schedule(tr, idx, 0, 1)
			schedule(tr + 1, idx, 0, 0)


# D2 独立自时钟：物品按自己的周期振荡（首上升沿=start，之后自续）。配合时钟门控空闲停振。
func start_clock(idx: int, period: int, start: int = 0) -> void:
	items[idx].clock_period = period
	items[idx].gated = false
	items[idx].idle_streak = 0
	schedule(start, idx, 0, 1)


func _less(x: Array, y: Array) -> bool:
	if x[0] != y[0]:
		return x[0] < y[0]
	return x[1] < y[1]


func _push(ev: Array) -> void:
	_heap.append(ev)
	var i: int = _heap.size() - 1
	while i > 0:
		var p: int = (i - 1) >> 1
		if _less(_heap[i], _heap[p]):
			var tmp = _heap[i]; _heap[i] = _heap[p]; _heap[p] = tmp
			i = p
		else:
			break


func _pop() -> Array:
	var top = _heap[0]
	var last = _heap.pop_back()
	if not _heap.is_empty():
		_heap[0] = last
		var i: int = 0
		var n: int = _heap.size()
		while true:
			var l: int = i * 2 + 1
			var r: int = l + 1
			var m: int = i
			if l < n and _less(_heap[l], _heap[m]):
				m = l
			if r < n and _less(_heap[r], _heap[m]):
				m = r
			if m == i:
				break
			var tmp = _heap[i]; _heap[i] = _heap[m]; _heap[m] = tmp
			i = m
	return top


func _propagate(src_idx: int, changed: Array, t: int) -> void:
	for c in changed:
		var key: String = str(src_idx) + "|" + str(c[0])
		var targets = adj.get(key, null)
		if targets == null:
			continue
		var v: int = int(c[1])
		for tg in targets:
			var dst: int = int(tg[0])
			var din: String = str(tg[1])
			var dl: int = int(tg[2])
			var db = items[dst].bundle
			if db != null and db.has_method("input_level") and int(db.input_level(din)) == v:
				continue  # 下级输入已是该值 → 不排冗余事件
			schedule(t + prop_delay + dl, dst, 1, din, v)


# 处理所有 t <= t_end 的事件。按拍采样时逐拍调用 run_until(2b+1)。
func run_until(t_end: int) -> void:
	while not _heap.is_empty():
		if _heap[0][0] > t_end:
			break
		var ev: Array = _pop()
		var t: int = int(ev[0])
		if t != cur_time:
			cur_time = t
			_delta_count = 0
		_delta_count += 1
		if _delta_count > max_delta:
			max_delta = _delta_count
		if _delta_count > DELTA_CAP:
			overflow += 1
			continue  # 振荡保护：丢弃超量同刻事件
		var item = items[int(ev[2])]
		var changed: Array
		var kind: int = int(ev[3])
		if kind == 0:
			var level: int = int(ev[4])
			changed = item.apply_clk(level)
			# D2 自时钟自续 + 时钟门控（仅 clock_period>0 的自时钟物品；全局时钟物品 period=0 不介入）
			var P: int = item.clock_period
			if P > 0:
				var half: int = maxi(P / 2, 1)
				if level == 1:
					item._rise_changed = not changed.is_empty()
					schedule(t + half, int(ev[2]), 0, 0)  # 排本拍下降沿
				else:
					var beat_idle: bool = (not item._rise_changed) and changed.is_empty()
					if beat_idle:
						item.idle_streak += 1
					else:
						item.idle_streak = 0
					if item.idle_streak >= item.gate_threshold:
						item.gated = true  # 空闲超阈值 → 停振（输入事件唤醒）
					if not item.gated:
						schedule(t + half, int(ev[2]), 0, 1)  # 排下一拍上升沿
		else:
			changed = item.apply_input(str(ev[4]), int(ev[5]))
			# 输入事件唤醒被门控的物品：恢复自时钟
			if item.gated:
				item.gated = false
				item.idle_streak = 0
				if item.clock_period > 0:
					schedule(t + 1, int(ev[2]), 0, 1)
		events += 1
		_propagate(int(ev[2]), changed, t)


func pending() -> int:
	return _heap.size()