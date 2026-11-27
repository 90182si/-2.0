extends Node

## 可切换的图集列表：要加皮肤时，把图片路径追加进来即可
const ATLAS_PATHS: Array[String] = [
	"res://atlas/图集4.png"
]

## 低分辨率 LOD 图集：键 = atlas_index，值 = 各级 LOD 的图片路径（下标 0 即 LOD1）。
## 布局必须与全分辨率图集完全一致（整图等比缩小，不能重新排版），
## 这样实例里的 rect 只需按尺寸比例缩放，不用重建任何区块。
const ATLAS_LOD_PATHS: Dictionary = {
	# 键必须等于 reload()  clamp 之后的 atlas_index：ATLAS_PATHS 只剩一张图时
	# 有效下标是 0，键还写 3 会查空表 ⇒ lod_textures 为空 ⇒ set_lod 永远 clamp 回 0，
	# 任何缩放档都不换 LOD（2026-11-24 修复）
	0: [
		"res://atlas/图集4LOD1.png",
		"res://atlas/图集5LOD2.png",
	],
}

## 所有用本图集的 MultiMeshInstance2D 都登记进这个组，换图时统一刷材质参数
const MESH_GROUP := "SWAtlasMesh"

## 从该档位起连图集帧（灯泡/开关/寄存器）也不再更新：降到最远档位时整屏完全静止
const LOD_FREEZE_FRAMES_LEVEL := 2

## LOD1↔LOD2 交叉淡化时长（秒）：过渡期间 shader 按 fade_mix 混合旧/新两档图集，
## 实例缓冲零改动；0↔1 仍瞬切（只有两个降级档之间做淡入淡出）
const LOD_FADE_DURATION := 0.25

## 【运行前改这里】选择用第几张图：0=图集.png，1=图集2.png，2=图集3.png
var atlas_index: int = 0

## 启动时按 atlas_index 载入好的纹理，全项目统一从这里取
var current: Texture2D = null

## 各级低分辨率图集，按档位顺序排列（[0] 即 LOD1）
var lod_textures: Array[Texture2D] = []

## 每视口一份 LOD 状态（分屏左右互不影响）：键 = viewport instance_id。
## 全局只保留皮肤/纹理资源；档位与淡化状态都在 SwAtlasLod 里
const LOD_CTX := preload("res://render/atlas/sw_atlas_lod.gd")
var _lods: Dictionary = {}

## 取（必要时创建）某视口的 LOD 上下文；null 视口退到根视口（全屏/测试口径）
func lod_for(vp: Viewport):
	if vp == null:
		vp = get_tree().root if is_inside_tree() else null
	if vp == null:
		return null
	var id: int = vp.get_instance_id()
	if not _lods.has(id):
		var ctx = LOD_CTX.new()
		ctx.viewport = vp
		_lods[id] = ctx
	return _lods[id]

func _root_lod():
	return lod_for(get_tree().root if is_inside_tree() else null)

## 兼容旧全局口径（全屏场景/测试/监视器默认根视口）：委托根视口上下文
var lod_level: int:
	get:
		var c = _root_lod()
		return c.level if c != null else 0
var lod_scale: float:
	get:
		var c = _root_lod()
		return c.scale if c != null else 1.0
var _fade_active: bool:
	get:
		var c = _root_lod()
		return c._fade_active if c != null else false

func _ready() -> void:
	# 也支持在「项目设置」里加 atlas/index 覆盖，不改代码就能切换
	if ProjectSettings.has_setting("atlas/index"):
		atlas_index = int(ProjectSettings.get_setting("atlas/index"))
	reload()

## 根据 atlas_index 把对应纹理载入到 current，并按顺序载入各级 LOD 图集
func reload() -> void:
	atlas_index = clampi(atlas_index, 0, ATLAS_PATHS.size() - 1)
	var path := ATLAS_PATHS[atlas_index]
	current = load(path)
	if current == null:
		push_error("[SwAtlas] 图集加载失败: " + path)
	lod_textures.clear()
	var lod_paths: Array = ATLAS_LOD_PATHS.get(atlas_index, [])
	for lod_path: String in lod_paths:
		var lod_tex: Texture2D = load(lod_path)
		if lod_tex == null:
			push_error("[SwAtlas] LOD 图集加载失败: " + lod_path)
		lod_textures.append(lod_tex)
	# 换图集时若之前在 LOD 档位，颜色是冻结的：各视口回全分辨率后补齐
	for ctx in _lods.values():
		ctx.reset()
		ctx.apply()
		ctx._notify_draw_managers()

## 已加载的 LOD 档数（LOD1 到 LOD N）
func get_lod_count() -> int:
	return lod_textures.size()

## 以下全局口径均委托根视口上下文（全屏场景/测试）；分屏各侧请走 lod_for(视口)
func get_texture() -> Texture2D:
	var c = _root_lod()
	return c.get_texture() if c != null else current

func get_rect_scale() -> float:
	var c = _root_lod()
	return c.get_rect_scale() if c != null else 1.0

func get_visual_texture() -> Texture2D:
	var c = _root_lod()
	return c.get_visual_texture() if c != null else current

func get_visual_scale() -> float:
	var c = _root_lod()
	return c.get_visual_scale() if c != null else 1.0

func get_fade_texture() -> Texture2D:
	var c = _root_lod()
	return c.get_fade_texture() if c != null else null

func get_fade_scale() -> float:
	var c = _root_lod()
	return c.get_fade_scale() if c != null else 1.0

func get_fade_mix() -> float:
	var c = _root_lod()
	return c.get_fade_mix() if c != null else 0.0

## 是否处于低分辨率档：此时内容层只更新图集帧（灯泡/开关/寄存器），
## 不跟随电路电平换色，省掉高频电路在缩小视角下的颜色回写与上传
func is_lod_active() -> bool:
	var c = _root_lod()
	return c.is_lod_active() if c != null else false

## 冻结整屏：从 LOD_FREEZE_FRAMES_LEVEL 起，连图集帧（灯泡/开关/寄存器）
## 也不再随电路更新，新区块/结构性变更仍按当前状态整块构建
func is_frame_updates_frozen() -> bool:
	var c = _root_lod()
	return c.is_frame_updates_frozen() if c != null else false

func set_lod(level: int) -> void:
	var c = _root_lod()
	if c != null:
		c.set_lod(level)

func _process(delta: float) -> void:
	for ctx in _lods.values():
		ctx.tick(delta)
