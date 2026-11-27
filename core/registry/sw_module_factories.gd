# ==============================================================================
# 文件：core/registry/sw_module_factories.gd
# 用途：模块脚本工厂。按脚本路径加载并实例化模块，供注册表/引导器做"惰性装配"。
#
# 依赖：无（只用 Godot 的 load/ResourceLoader）
#
# 为什么需要这层工厂（关键设计理由）：
#   1. **规避全局类名缓存的时序问题**：本项目历史约束（见 sw_define.gd / sw_common.gd
#      文件头注释）——新增带 class_name 的脚本后，headless 直接跑测不会重新扫描
#      global class list，导致"类型找不到"。用 `load("res://...")` 按路径取脚本则
#      不依赖类缓存，随时可用。
#   2. **让装配变成数据**：模块列表可以写在配置里（data/config），
#      增删模块不用改引导器代码，这是可扩展性的落点。
#   3. **便于测试替换**：测试可把工厂指向假模块脚本，验证注册表的启停编排逻辑。
#
# 注意：工厂只负责"造对象"，不负责 start()。启停仍由 SWModuleRegistry 统一编排。
# ==============================================================================
class_name SWModuleFactories
extends RefCounted

# 路径缓存：同一个脚本重复 load 会命中 Godot 的资源缓存，这里再缓存一层，
# 避免每帧/每次重建场景时走一次字符串哈希查找。
static var _cache: Dictionary = {}


## 按脚本路径创建一个模块实例。
## @param script_path res:// 路径（必须指向继承 SWModule 的脚本）
## @return 模块实例；失败返回 null（会 push_error，不抛异常）
static func create(script_path: String) -> SWModule:
	var script := load_script(script_path)
	if script == null:
		return null
	var obj: Object = script.new()
	if obj == null:
		push_error("[SWModuleFactories] 实例化失败: %s" % script_path)
		return null
	if not (obj is SWModule):
		push_error("[SWModuleFactories] 脚本不是 SWModule 子类: %s" % script_path)
		return null
	return obj as SWModule


## 加载脚本资源（带缓存）。
## @return Script；失败返回 null
static func load_script(script_path: String) -> Script:
	if _cache.has(script_path):
		return _cache[script_path]
	if not ResourceLoader.exists(script_path):
		push_error("[SWModuleFactories] 脚本不存在: %s" % script_path)
		return null
	var res := load(script_path)
	if not (res is Script):
		push_error("[SWModuleFactories] 不是脚本资源: %s" % script_path)
		return null
	_cache[script_path] = res
	return res


## 按 ID -> 脚本路径的字典批量创建模块（跳过失败项，保证部分失败不影响整体装配）。
## @param manifest { StringName: String }
## @return Array[SWModule]
static func create_from_manifest(manifest: Dictionary) -> Array:
	var out: Array = []
	for mid in manifest.keys():
		var mod := create(String(manifest[mid]))
		if mod != null:
			out.append(mod)
		else:
			push_warning("[SWModuleFactories] 模块 %s 创建失败，已跳过" % mid)
	return out


## 清空脚本缓存（热重载/测试隔离时用）。
static func clear_cache() -> void:
	_cache.clear()