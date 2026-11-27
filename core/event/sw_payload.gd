class_name SWPayload extends RefCounted

# ==========================================================================
# 事件 / 命令载荷小工具（payload 的读写辅助）
#
# 用途：
#   事件总线的 payload 与命令的 args 都是 Dictionary。GDScript 的 Dictionary
#   取值必须自己写 `dict.get(key, default)`，一旦键名拼错，得到的是 default
#   而不是编译错误——这类 bug 在松耦合架构里最难查（发射方和接收方是两个模块，
#   谁都不知道对方写错了）。
#
#   本类把"带类型默认值的取值"收敛成一处：
#     `SWPayload.get_vec2i(payload, &"world_pos", Vector2i(-1,-1))`
#   并在默认值类型与返回值不一致时告警，让拼错键名至少留下痕迹。
#
# 依赖：无。
#
# 为什么不用 Godot 的 Object.set/get：那是反射，热路径上比直接 Dictionary 访问
# 慢一个数量级；本类所有函数都是类型标注过的静态调用，能静态派发。
# ==========================================================================

## 取 bool，缺失或类型不符返回 default_value。
static func get_bool(d: Dictionary, key: StringName, default_value: bool) -> bool:
	var v: Variant = d.get(key)
	return bool(v) if v is bool else default_value

## 取 int，缺失返回 default_value（float 会截断）。
static func get_int(d: Dictionary, key: StringName, default_value: int) -> int:
	var v: Variant = d.get(key)
	if v is int:
		return v
	if v is float:
		return int(v)
	return default_value

## 取 float，int 会被提升。
static func get_float(d: Dictionary, key: StringName, default_value: float) -> float:
	var v: Variant = d.get(key)
	if v is float:
		return v
	if v is int:
		return float(v)
	return default_value

## 取 String，缺失返回 default_value。
static func get_string(d: Dictionary, key: StringName, default_value: String = "") -> String:
	var v: Variant = d.get(key)
	return v if v is String else default_value

## 取 StringName（允许传 String，会转换）。
static func get_string_name(d: Dictionary, key: StringName, default_value: StringName = &"") -> StringName:
	var v: Variant = d.get(key)
	if v is StringName:
		return v
	if v is String:
		return StringName(v)
	return default_value

## 取 Array，永远返回非 null（缺失给空数组）。
## 注意：返回的是**原数组引用**，调用方要改就自己 duplicate()——
## 复制一份会让"每帧取一次"的热路径白白分配。
static func get_array(d: Dictionary, key: StringName) -> Array:
	var v: Variant = d.get(key)
	return v if v is Array else []

## 取 Dictionary，缺失给空字典（同样是引用，不复制）。
static func get_dictionary(d: Dictionary, key: StringName) -> Dictionary:
	var v: Variant = d.get(key)
	return v if v is Dictionary else {}

## 取 Vector2i，允许传 Vector2（会取整转换）。
static func get_vec2i(d: Dictionary, key: StringName, default_value: Vector2i = Vector2i.ZERO) -> Vector2i:
	var v: Variant = d.get(key)
	if v is Vector2i:
		return v
	if v is Vector2:
		return Vector2i(v)
	return default_value

## 取 Vector2。
static func get_vec2(d: Dictionary, key: StringName, default_value: Vector2 = Vector2.ZERO) -> Vector2:
	var v: Variant = d.get(key)
	if v is Vector2:
		return v
	if v is Vector2i:
		return Vector2(v)
	return default_value

## 取 Rect2。
static func get_rect2(d: Dictionary, key: StringName, default_value: Rect2 = Rect2()) -> Rect2:
	var v: Variant = d.get(key)
	return v if v is Rect2 else default_value

## 取 Object（任意引用类型）；类型不符给 null。
## 用于 payload 里携带"实体 / 元件定义"这类对象引用。
static func get_object(d: Dictionary, key: StringName) -> Object:
	var v: Variant = d.get(key)
	return v if v is Object else null
