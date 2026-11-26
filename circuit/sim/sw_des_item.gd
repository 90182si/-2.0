class_name SWDesItem extends RefCounted

# 异步离散事件仿真（DES）的物品 agent（物品级，不做门级）。
# 内部仍用 SWCircuitBundle.tick_fast() 整表求值（求值+级联+环收敛语义不变），
# 本类只负责：写输入/clk → 求值 → 与上次输出差分 → 报告变化输出供内核传播。
# 见 docs/异步离散事件仿真重构计划.md §3.3。

var bundle = null
var out_names: Array = []
# 名 → 上次输出电平（差分基准）
var last_out: Dictionary = {}
# 统计：本物品被求值次数（事件驱动收益观测）
var ticks: int = 0
# D2 独立时钟 / 时钟门控：
var clock_period: int = 0      # 自时钟周期（时间单位）；0=由全局时钟驱动
var idle_streak: int = 0       # 连续「整拍无输出变化」计数
var gated: bool = false        # 时钟门控：空闲超阈值后停发自时钟，输入事件唤醒
var gate_threshold: int = 4    # 空闲多少拍后关门
var _rise_changed: bool = false  # 本拍上升沿是否有输出变化（配合下降沿判整拍空闲）


func setup(b, names: Array) -> void:
	bundle = b
	out_names = names.duplicate()
	last_out = {}
	for nm in out_names:
		# -1 哨兵：首个 clk 沿把所有输出判为「变化」→ 强制首推，
		# 镜像同步参考首拍 sent=-1 无条件推所有 link（否则种子输入与上游输出不一致时漏推）。
		last_out[str(nm)] = -1


func _read(nm) -> int:
	if bundle == null:
		return 0
	if bundle.has_method("output_level"):
		return int(bundle.output_level(str(nm)))
	return 0


# 写一个输入口并求值（**静默更新本地状态，不传播**）。
# 同步参考是「时钟沿快照所有输出→统一推一次」，输入变化引起的输出改变要等到
# 下一个时钟沿快照才传播（每拍往前一格），故输入事件只更新状态、不返回变化。
# 输入没变 + 纯组合 → bundle 自身 _stateless/_src_dirty 早退（空闲跳过天然成立）。
func apply_input(nm: String, level: int) -> Array:
	if bundle == null:
		return []
	bundle.set_input(nm, level)
	ticks += 1
	if bundle.has_method("tick_fast"):
		bundle.tick_fast()
	elif bundle.has_method("tick"):
		bundle.tick()
	return []


# clk 沿事件（自时钟/全局时钟驱动）：求值 + 与「上次传播基准」差分 → 返回变化输出供内核传播。
func apply_clk(level: int) -> Array:
	if bundle == null:
		return []
	if bundle.has_input("clk"):
		bundle.set_input("clk", level)
	return _eval_diff()


func _eval_diff() -> Array:
	ticks += 1
	if bundle.has_method("tick_fast"):
		bundle.tick_fast()
	elif bundle.has_method("tick"):
		bundle.tick()
	var changed: Array = []
	for nm in out_names:
		var v: int = _read(nm)
		var key: String = str(nm)
		if int(last_out.get(key, -1)) != v:
			last_out[key] = v
			changed.append([key, v])
	return changed


func output_level(nm: String) -> int:
	return _read(nm)


func reg_q_text() -> String:
	if bundle != null and bundle.has_method("reg_q_text"):
		return bundle.reg_q_text()
	return "-"