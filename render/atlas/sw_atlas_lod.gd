extends RefCounted
# 单个视口的图集 LOD 状态（档位 + 交叉淡化）。
# 分屏时左右两个 SubViewport 各持一份：各自相机按自己的缩放切档，互不影响。
# 全屏场景只有一个根视口，行为与旧全局 SwAtlas.lod_level 完全一致。
# 材质 uniform 只刷「本视口内」的 MESH_GROUP 节点；区块材质已是 local_to_scene，
# 每节点独立，左右不会共用一份 uniform 互相拽。

var viewport: Viewport = null

## 0 = 全分辨率，1..N = 第 N 级 LOD（数值越大越模糊）
var level: int = 0
## 实例 rect 是全分辨率像素，换 LOD 后要除以该缩放
var scale: float = 1.0

## 交叉淡化状态：active 期间材质 srcImg 停旧档、fadeImg 是新档，
## mix 由 tick 从 0 推到 1 后落定（level 在过渡开始时就已是目标档，逻辑冻结语义立即生效）
var _fade_active: bool = false
var _fade_mix: float = 0.0
var _fade_from_tex: Texture2D = null
var _fade_from_scale: float = 1.0
var _fade_to_tex: Texture2D = null
var _fade_to_scale: float = 1.0


func _lod_texture_at(l: int) -> Texture2D:
	if l <= 0 or l > SwAtlas.lod_textures.size():
		return null
	return SwAtlas.lod_textures[l - 1]


func get_texture() -> Texture2D:
	var lod_tex: Texture2D = _lod_texture_at(level)
	return lod_tex if lod_tex != null else SwAtlas.current


func get_rect_scale() -> float:
	return scale if is_lod_active() else 1.0


func is_lod_active() -> bool:
	return _lod_texture_at(level) != null


func is_frame_updates_frozen() -> bool:
	return is_lod_active() and level >= SwAtlas.LOD_FREEZE_FRAMES_LEVEL


## 视觉侧当前采样档：过渡期间材质停旧档（逻辑档 level 已是目标档）
func get_visual_texture() -> Texture2D:
	return _fade_from_tex if _fade_active else get_texture()


func get_visual_scale() -> float:
	return _fade_from_scale if _fade_active else get_rect_scale()


func get_fade_texture() -> Texture2D:
	return _fade_to_tex if _fade_active else null


func get_fade_scale() -> float:
	return _fade_to_scale


func get_fade_mix() -> float:
	return _fade_mix if _fade_active else 0.0


## 切换 LOD：只改材质参数，不动实例缓冲，建筑不会重绘。
## 档位上限为已加载的 LOD 图集数量，缺图时退到能用的最高一级。
func set_lod(want_level: int) -> void:
	var want: int = clampi(want_level, 0, SwAtlas.lod_textures.size())
	while want > 0 and _lod_texture_at(want) == null:
		want -= 1
	if want == level:
		return
	var old_level: int = level
	var old_tex: Texture2D = get_texture()
	var old_scale: float = get_rect_scale()
	level = want
	scale = 1.0
	var lod_tex: Texture2D = _lod_texture_at(level)
	if lod_tex != null and SwAtlas.current != null:
		var w0: int = SwAtlas.current.get_width()
		var w1: int = lod_tex.get_width()
		if w0 > 0 and w1 > 0:
			scale = float(w0) / float(w1)
	# LOD1↔LOD2 之间淡入淡出；涉及全分辨率档（0↔1）仍瞬切。
	# 过渡中再换档：old_* 取逻辑档（上一次目标），等于先落定上次过渡再淡新的，避免三图混叠
	if old_level >= 1 and want >= 1 and old_tex != null and lod_tex != null and old_tex != lod_tex:
		_fade_active = true
		_fade_mix = 0.0
		_fade_from_tex = old_tex
		_fade_from_scale = old_scale
		_fade_to_tex = lod_tex
		_fade_to_scale = scale
	else:
		_fade_active = false
		_fade_mix = 0.0
	apply()
	_notify_draw_managers()


func tick(delta: float) -> void:
	if not _fade_active:
		return
	_fade_mix = minf(1.0, _fade_mix + delta / SwAtlas.LOD_FADE_DURATION)
	if _fade_mix >= 1.0:
		_fade_active = false
		_fade_mix = 0.0
		apply()
	else:
		_apply_mix()


## 换皮肤/重载：回全分辨率、取消淡化（调用方负责 apply + 通知）
func reset() -> void:
	level = 0
	scale = 1.0
	_fade_active = false
	_fade_mix = 0.0


## 只刷本视口内的区块材质：srcImg/atlas_scale 停视觉档，fade 三参带当前 mix
func apply() -> void:
	if viewport == null or not viewport.is_inside_tree():
		return
	var tex: Texture2D = get_visual_texture()
	var sc: float = get_visual_scale()
	var ftex: Texture2D = get_fade_texture()
	if ftex == null:
		ftex = tex
	var fscale: float = get_fade_scale()
	var mix_value: float = get_fade_mix()
	var frozen: float = 1.0 if is_lod_active() else 0.0
	for node in viewport.get_tree().get_nodes_in_group(SwAtlas.MESH_GROUP):
		var ci := node as CanvasItem
		if ci == null or ci.get_viewport() != viewport:
			continue
		var mat := ci.material as ShaderMaterial
		if mat == null:
			continue
		if tex != null and mat.get_shader_parameter("srcImg") != tex:
			mat.set_shader_parameter("srcImg", tex)
		if mat.get_shader_parameter("atlas_scale") != sc:
			mat.set_shader_parameter("atlas_scale", sc)
		if mat.get_shader_parameter("fadeImg") != ftex:
			mat.set_shader_parameter("fadeImg", ftex)
		if mat.get_shader_parameter("fade_scale") != fscale:
			mat.set_shader_parameter("fade_scale", fscale)
		if mat.get_shader_parameter("fade_mix") != mix_value:
			mat.set_shader_parameter("fade_mix", mix_value)
		if mat.get_shader_parameter("signalFrozen") != frozen:
			mat.set_shader_parameter("signalFrozen", frozen)


func _apply_mix() -> void:
	if viewport == null or not viewport.is_inside_tree():
		return
	for node in viewport.get_tree().get_nodes_in_group(SwAtlas.MESH_GROUP):
		var ci := node as CanvasItem
		if ci == null or ci.get_viewport() != viewport:
			continue
		var mat := ci.material as ShaderMaterial
		if mat == null:
			continue
		if mat.get_shader_parameter("fade_mix") != _fade_mix:
			mat.set_shader_parameter("fade_mix", _fade_mix)


## 通知本视口的绘制层：降级冻结颜色补丁 / 回全分辨率补齐 / 手持阴影显隐 / 软缓存失效
func _notify_draw_managers() -> void:
	if viewport == null or not viewport.is_inside_tree():
		return
	for node in viewport.get_tree().get_nodes_in_group("DrawManager"):
		if node is Node and (node as Node).get_viewport() == viewport:
			node.call("on_atlas_lod_changed", level)
