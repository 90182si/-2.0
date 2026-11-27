class_name SWBuildToolCatalog extends RefCounted

# ==========================================================================
# 建筑工具目录：工具 ID → SWBuildDefine 资源，以及反向查询
#
# 用途：
#   命令系统用稳定的字符串 ID 指定"玩家拿的是什么工具"（HOLD_SET_TOOL），
#   而真正的行为定义在 res/*.tres（SWBuildDefine）里。本类做这层翻译：
#     - `resolve_tool(tool_id)`：ID → SWBuildDefine（未知 ID 返回 null 并告警）
#     - `tool_id_of(define)`：SWBuildDefine → ID（给日志/回放用）
#     - `all_tool_ids()`：工具栏可枚举（HUD 想动态生成按钮时用得上）
#
# 依赖：SWBuildToolIds（ID 常量）、SWBuildDefine（资源类型）。
#   不依赖任何 View / System：本类是纯数据层，任何模块都能安全引用。
#
# 设计选择：
#   1) 用 `load()` 按路径取资源，不用 `preload`：22 个 .tres 全量 preload 会让
#      每个引用本脚本的地方都把它们打进依赖图，headless 跑纯逻辑测试时白读盘。
#   2) 结果缓存在 static 字典里：.tres 是只读定义资源，运行期不会变，缓存安全。
#      测试若要改元件定义，先调 `clear_cache()`（与 SWModuleFactories 同口径）。
#   3) 资源路径写死在表里而不是按 ID 拼字符串：中文文件名（"按钮.tres"）
#      既不能从 ID 推导，也不该在业务代码里散落字面量。
# ==========================================================================

const IDS := preload("res://domain/build/define/sw_build_tool_ids.gd")

# ID -> res:// 路径。新增元件时在两边（IDS 与本表）同时加一行。
const PATHS := {
	IDS.BUTTON: "res://res/按钮.tres",
	IDS.LED: "res://res/灯泡.tres",
	IDS.NOT: "res://res/非门.tres",
	IDS.WIRE_A: "res://res/电线A.tres",
	IDS.WIRE_B: "res://res/电线B.tres",
	IDS.WIRE_BRIDGE: "res://res/电线桥梁.tres",
	IDS.SWITCH: "res://res/开关.tres",
	IDS.WIRE_TUNNEL: "res://res/电线隧道.tres",
	IDS.CLOCK: "res://res/时钟.tres",
	IDS.REGISTER_1BIT: "res://res/1bit寄存器.tres",
	IDS.EXT_INPUT: "res://res/输入接口.tres",
	IDS.EXT_OUTPUT: "res://res/输出接口.tres",
	IDS.ROBOT: "res://res/机器人.tres",
	IDS.BOX: "res://res/箱子.tres",
	IDS.MCU: "res://res/mcu.tres",
}

# ID -> SWBuildDefine 的解析缓存（null 也会被缓存：不存在的 ID 只告警一次）
static var _cache: Dictionary = {}
# SWBuildDefine 实例 -> ID 的反查表（首次反查时整表装载）
static var _reverse: Dictionary = {}

## 把工具 ID 解析成元件定义。
## 入参 tool_id：SWBuildToolIds 里的常量（StringName / String 均可）。
## 返回：SWBuildDefine；ID 未知或资源缺失时返回 null（并 push_warning）。
static func resolve_tool(tool_id) -> SWBuildDefine:
	var key := StringName(tool_id)
	if _cache.has(key):
		return _cache[key] as SWBuildDefine
	var path: String = PATHS.get(key, "")
	if path.is_empty():
		# 未知 ID 也写进缓存，避免每帧解析时反复刷警告
		_cache[key] = null
		push_warning("[SWBuildToolCatalog] 未知工具 ID: %s" % key)
		return null
	var res := load(path) as SWBuildDefine
	if res == null:
		push_warning("[SWBuildToolCatalog] 元件定义加载失败: %s -> %s" % [key, path])
	_cache[key] = res
	return res

## 反向查询：元件定义对应哪个工具 ID。
## 返回：StringName；未登记的定义返回 &"none"（例如 res/格子.tres 这类非工具资源）。
static func tool_id_of(define: SWBuildDefine) -> StringName:
	if define == null:
		return IDS.NONE
	if _reverse.is_empty():
		_build_reverse()
	return _reverse.get(define, IDS.NONE)

## 工具栏可枚举的全部工具 ID（不含 NONE）。
static func all_tool_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for k in PATHS.keys():
		out.append(k)
	return out

## 清空缓存（测试改资源 / 热重载后调用）。
static func clear_cache() -> void:
	_cache.clear()
	_reverse.clear()

static func _build_reverse() -> void:
	for k in PATHS.keys():
		var res := resolve_tool(k)
		if res != null:
			_reverse[res] = k
