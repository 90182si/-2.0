extends RefCounted
## 把分屏右侧「编辑中的活电路」包装成实体层认识的 bundle。
##
## 为什么要有它：实体跑的是 .swcir 编译出来的 bundle，右侧电路界面跑的是编辑中的活电路，
## 同一份文件的两套实例。两边各算各的（中间 net、寄存器、反馈环各有一份状态），只要一拍
## 不同步就永久走岔 —— 玩家看到的就是「面板显示输入低电平，可接在同一根线上的灯泡亮着」。
## 分屏打开某条电路后，实体改用这个适配器当 bundle：全工程只剩右侧这一份仿真，
## 机器人界面的每个值都从电路界面来，不再互相镜像。
##
## 接口与 SWCircuitBundle 对齐（实体层用到的那些）：写输入 → 推进 → 读输出，三段式。
## 本质区别只有一处：tick_fast() 不再求值私有 runtime，而是让右侧电路场景算一个相位。

var _sys = null                      # SWBuildLayerSystem（右侧电路场景）
var _pending: Dictionary = {}        # 口名 -> 0/1，攒到下一次 tick_fast 一起写
var _clk: int = 0                    # 最近一次写进来的 clk 电平
var _names_in: Array = []            # 名字缓存（每次 tick_fast 失效：编辑中可能增删口）
var _names_out: Array = []


func _init(sys) -> void:
	_sys = sys


# ===== 输入 =====
func set_input(name: String, level: int) -> void:
	var v: int = 1 if level != 0 else 0
	_pending[name] = v
	if name == "clk":
		_clk = v


# names[i] 写 (code >> (bit_base - i)) & 1：与 SWCircuitBundle.write_input_bits 同口径
func write_input_bits(names: Array, code: int, bit_base: int) -> void:
	for i in names.size():
		set_input(str(names[i]), (code >> (bit_base - i)) & 1)


func input_level(name: String) -> int:
	if _pending.has(name):
		return int(_pending[name])
	if _sys == null:
		return 0
	if name == "clk":
		return _clk
	return _sys.io_port_level(name, false)


func input_names() -> Array:
	if _names_in.is_empty() and _sys != null:
		_names_in = _sys.io_port_names(false)
	return _names_in


func has_input(name: String) -> bool:
	return input_names().has(name)


# ===== 推进 =====
# 整拍快路径的入口：实体层（sw_entity_layer_system.gd 的 step_beat_high/_step_act_native）
# 会先问 beat_ready() 再走 beat_sig_dir/beat_step_high。
# 活电路没有「编好的整拍程序」可导（编辑中的结构随时在变，C++ 那份是按 .swcir 编的），
# 所以这里恒为 false —— 让实体层老老实实走 set_input/tick_fast 逐函数路径。
# 缺了这三个方法会每拍抛一次 Nonexistent function 'beat_ready'，
# 分屏里被接管的物品整拍不动（推箱/电机都不响应），而且错误会被 GUT 记成用例失败
func beat_ready() -> bool:
	return false

func beat_sig_dir() -> int:
	return 0

func beat_step_high(_code: int) -> int:
	return 0


# 一个相位：先把攒下的输入写进口，再按 clk 推右侧电路这一个相位。
# 右侧场景是 external_clock（自己不走挂钟），所以这里推一次它就求值一次；
# 推完立刻读输出就是「本拍刚算出来的结果」，不再有两套状态可岔
func tick_fast() -> void:
	if _sys == null:
		return
	var clk: int = int(_pending.get("clk", _clk))
	_pending.erase("clk")
	for name in _pending.keys():
		_sys.drive_io_input(str(name), int(_pending[name]))
	_pending.clear()
	_names_in = []
	_names_out = []
	#分屏调试默认由右屏执行链按 live_debug_hz 自走（见 _live_frame_sync）。
	#但联调观测模式下，右屏要跟着实体这一拍走：entity_phase_drive = true 时
	#这里每个相位推一次主线程求值，实体读到的输出与右屏显示的才是同一拍的真实状态。
	if bool(_sys.get("live_debug_mode")) and not bool(_sys.get("entity_phase_drive")):
		return
	_sys.step_clock_phase(clk == 1, true)


# ===== 输出 =====
func output_level(name: String) -> int:
	if _sys == null:
		return 0
	return _sys.io_port_level(name, true)


func output_names() -> Array:
	if _names_out.is_empty() and _sys != null:
		_names_out = _sys.io_port_names(true)
	return _names_out


func has_output(name: String) -> bool:
	return output_names().has(name)


# 第 i 位 = names[i] 的输出电平：与 SWCircuitBundle.read_output_bits 同口径
func read_output_bits(names: Array) -> int:
	var m: int = 0
	if _sys == null:
		return 0
	for i in names.size():
		if _sys.io_port_level(str(names[i]), true) != 0:
			m |= 1 << i
	return m


# 时序图 footer 的 Q 摘要：读右侧电路活引擎的锁存数组（不在分屏时回到 bundle 自己那份）
func reg_q_text() -> String:
	if _sys == null:
		return "-"
	return str(_sys.live_reg_text())