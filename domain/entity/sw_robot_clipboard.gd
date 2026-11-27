extends RefCounted
## 机器人场景复制/粘贴的结构化剪贴板编解码（纯函数，无副作用，可单测）。
## 与电路剪贴板 circuit/sw_circuit_clipboard.gd 同构，但独立 marker + scene 标识：
## 两个场景的剪贴板串互不认账——电路 decode 只认 scene="circuit"，这里只认
## scene="robot"，复制机器人界面内容到电路界面粘贴（或反向）一律解出 []。
##
## 记录口径与机器人场景存档 to_dict 对齐：kind / 格下标相对偏移 / dir / circuit。
## 位置存相对选中中心（格下标），粘贴时以锚点格为中心重建，手感与电路粘贴一致。
##
## 不给 class_name：新建脚本的全局类名要等编辑器重扫缓存才认得，
## 使用方一律 preload 本脚本（与 sw_hold_layer_system.gd 的同款顾虑）。

const MARKER := "sw_robot_clip"
const VERSION := 1
const SCENE := "robot"

const CLIP := preload("res://domain/circuit/sw_circuit_clipboard.gd")

const ROBOT_DEFINE: SWBuildDefine = preload("res://res/机器人.tres")
const BOX_DEFINE: SWBuildDefine = preload("res://res/箱子.tres")
const LED_DEFINE: SWBuildDefine = preload("res://res/led.tres")
const MCU_DEFINE: SWBuildDefine = preload("res://res/mcu.tres")

const KIND_ROBOT: String = "robot"
const KIND_BOX: String = "box"
const KIND_LED: String = "led"
const KIND_MCU: String = "mcu"

## 剪贴板读写复用电路模块的统一入口（含 headless 内存替身 _test_mode）
static func write_clipboard(text: String) -> void:
	CLIP.write_clipboard(text)

static func read_clipboard() -> String:
	return CLIP.read_clipboard()

## 选中实体 → 结构化字符串。center 为选中中心（格下标），pos 存相对偏移。
static func encode(entities: Array, center: Vector2i) -> String:
	var arr: Array = []
	for e in entities:
		if e == null:
			continue
		var rel: Vector2i = e.cell() - center
		arr.append({
			"kind": str(e.kind),
			"pos": {"x": rel.x, "y": rel.y},
			"dir": int(e.dir),
			"circuit": str(e.circuit_file),
		})
	return JSON.stringify({MARKER: VERSION, "scene": SCENE, "entities": arr})

## 字符串 → 记录数组。非法/空/marker 或 scene 不符一律 []，绝不抛错。
## kind 不在四类之内的记录在这里就丢掉：保证 decode 出来的记录与
## records_to_builds / circuits_of 的产物逐条对齐（放置时按索引取绑定电路）。
static func decode(text: String) -> Array:
	if text.strip_edges() == "":
		return []
	# 实例 parse 不 push_error：剪贴板是任意用户文本，非法串静默返回 []
	var j := JSON.new()
	if j.parse(text) != OK:
		return []
	var parsed: Variant = j.data
	if not (parsed is Dictionary):
		return []
	if int(parsed.get(MARKER, 0)) != VERSION:
		return []
	if str(parsed.get("scene", SCENE)) != SCENE:
		return []
	var ents: Variant = parsed.get("entities", null)
	if not (ents is Array):
		return []
	var out: Array = []
	for r in ents:
		if not (r is Dictionary):
			continue
		var k: Variant = r.get("kind", "")
		if not (k is String) or _def_of_kind(str(k)) == null:
			continue
		out.append(r)
	return out

## 记录数组 → 手持模板建筑（相对 pos 换算回世界偏移，未入图）。
## 只取 def/rot/偏移：实体放置走 spawn_*，不需要电路组件状态。
static func records_to_builds(records: Array) -> Array[SWBuildItemDefine]:
	var out: Array[SWBuildItemDefine] = []
	for r in records:
		var def := _def_of_kind(str(r.get("kind", "")))
		if def == null:
			continue
		var p: Dictionary = r.get("pos", {})
		var rel := Vector2i(int(p.get("x", 0)), int(p.get("y", 0)))
		out.append(SwDefine.SWBuildCreator(rel * SwDefine.GRID_SIZE, def, int(r.get("dir", 0))))
	return out

## 与 records_to_builds 逐条对齐的绑定电路文件名（空串=没绑）。
static func circuits_of(records: Array) -> Array[String]:
	var out: Array[String] = []
	for r in records:
		out.append(str(r.get("circuit", "")))
	return out

static func _def_of_kind(kind: String) -> SWBuildDefine:
	match kind:
		KIND_ROBOT: return ROBOT_DEFINE
		KIND_BOX: return BOX_DEFINE
		KIND_LED: return LED_DEFINE
		KIND_MCU: return MCU_DEFINE
	return null
