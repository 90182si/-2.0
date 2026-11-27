extends GutTest
# 缩放档 → 图集 LOD 的验收：相机 set_view 的 scale_level 过阈值必须真的换 LOD 纹理。
# 回归背景：ATLAS_PATHS 被裁成单张图后有效下标变 0，而 ATLAS_LOD_PATHS 键还写 3，
# reload() clamp 后查空表 ⇒ lod_textures 空 ⇒ set_lod 永远 0，任何缩放都不换 LOD。
#
# 跑法（只跑这个文件）：
#   godot --headless --path . -s addons/gut/gut_cmdln.gd -gdir=res://test/circuit -gprefix=test_atlas_lod_switch -gexit

const CAM := preload("res://view/camera/sw_camera_2d.gd")


func test_zoom_levels_switch_atlas_lod() -> void:
	assert_true(SwAtlas.get_lod_count() > 0, "LOD 表没挂上：atlas_index 与 ATLAS_LOD_PATHS 键不一致")
	var cam = CAM.new()
	add_child_autofree(cam)
	await wait_frames(2)
	# 最远档：1/4 分辨率 + 冻结图集帧
	cam.set_view(Vector2.ZERO, Vector2(0.02, 0.02), SwDefine.VIEW_LOD2_LEVEL)
	assert_eq(SwAtlas.lod_level, 2, "缩到 VIEW_LOD2_LEVEL 应进 LOD2")
	assert_eq(SwAtlas.get_texture().get_width(), 288, "LOD2 应换 1/4 分辨率图集")
	assert_eq(SwAtlas.lod_scale, 4.0, "rect 缩放应为全分辨率/LOD 宽")
	assert_true(SwAtlas.is_frame_updates_frozen(), "LOD2 应冻结图集帧")
	# 中档：半分辨率 + 冻结连线颜色（不冻帧）
	cam.set_view(Vector2.ZERO, Vector2(0.05, 0.05), SwDefine.VIEW_LOD_LEVEL)
	assert_eq(SwAtlas.lod_level, 1, "缩到 VIEW_LOD_LEVEL 应进 LOD1")
	assert_eq(SwAtlas.get_texture().get_width(), 576, "LOD1 应换半分辨率图集")
	assert_true(SwAtlas.is_lod_active(), "LOD1 应处于降级档（连线颜色冻结）")
	assert_false(SwAtlas.is_frame_updates_frozen(), "LOD1 不该冻结图集帧")
	# 回近档：全分辨率、不冻结
	cam.set_view(Vector2.ZERO, Vector2(1.0, 1.0), 0)
	assert_eq(SwAtlas.lod_level, 0, "回到近档应退 LOD")
	assert_false(SwAtlas.is_lod_active())
	assert_eq(SwAtlas.get_texture().get_width(), 1152)


# ---------- LOD1↔LOD2 交叉淡化：材质停旧档、mix 推满后落定 ----------
func test_lod1_lod2_transition_crossfades() -> void:
	var mat := ShaderMaterial.new()
	mat.shader = load("res://render/sw_grid_draw.gdshader")
	var node := Node2D.new()
	node.material = mat
	add_child_autofree(node)
	node.add_to_group(SwAtlas.MESH_GROUP)
	SwAtlas.set_lod(1)
	await wait_frames(2)
	assert_false(SwAtlas._fade_active, "0→1 应瞬切不淡化")
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0])
	# 1→2：逻辑档立即到目标，视觉停旧档开始混
	SwAtlas.set_lod(2)
	assert_true(SwAtlas._fade_active, "1→2 应进交叉淡化")
	assert_eq(SwAtlas.lod_level, 2, "逻辑档应立即到目标")
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0], "淡化期间 srcImg 应停 LOD1")
	assert_eq(mat.get_shader_parameter("fadeImg"), SwAtlas.lod_textures[1], "新档应挂 fadeImg")
	assert_eq(float(mat.get_shader_parameter("atlas_scale")), 2.0, "旧档用自己的缩放")
	assert_eq(float(mat.get_shader_parameter("fade_scale")), 4.0, "新档用自己的缩放")
	await wait_frames(3)
	var mid: float = float(mat.get_shader_parameter("fade_mix"))
	assert_true(mid > 0.0 and mid < 1.0, "淡化中途 mix 应在 (0,1)，实得 %f" % mid)
	# 淡化期间新区块刷 uniform（共享材质）不能把采样拽到目标档
	var mm = preload("res://render/draw/sw_multi_mesh_instance_2d.gd").new()
	mm.material = mat
	mm._resetShaderUniforms()
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0], "新区块不该打断淡化")
	assert_eq(float(mat.get_shader_parameter("fade_mix")), mid, "新区块应沿用当前 mix")
	mm.free()
	await wait_frames(30)
	assert_false(SwAtlas._fade_active, "淡化应已落定")
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[1], "落定后 srcImg 应换 LOD2")
	assert_eq(float(mat.get_shader_parameter("fade_mix")), 0.0, "落定后 mix 应归零")
	# 2→1 反向同样淡化
	SwAtlas.set_lod(1)
	assert_true(SwAtlas._fade_active, "2→1 应进交叉淡化")
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[1], "反向淡化起点应停 LOD2")
	await wait_frames(30)
	assert_false(SwAtlas._fade_active)
	assert_eq(mat.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0])
	SwAtlas.set_lod(0)
	await wait_frames(2)


# ---------- 分屏独立：两个 SubViewport 各持 LOD 状态，互不影响 ----------
func test_split_viewports_lod_independent() -> void:
	var vp_a := SubViewport.new()
	var vp_b := SubViewport.new()
	add_child_autofree(vp_a)
	add_child_autofree(vp_b)
	var shader: Shader = load("res://render/sw_grid_draw.gdshader")
	var mat_a := ShaderMaterial.new()
	mat_a.shader = shader
	var mat_b := ShaderMaterial.new()
	mat_b.shader = shader
	var na := Node2D.new()
	na.material = mat_a
	vp_a.add_child(na)
	na.add_to_group(SwAtlas.MESH_GROUP)
	var nb := Node2D.new()
	nb.material = mat_b
	vp_b.add_child(nb)
	nb.add_to_group(SwAtlas.MESH_GROUP)
	# 真实区块 _ready 会自刷 uniform；裸 Node2D 替身这里手动刷一次初始档
	SwAtlas.lod_for(vp_a).apply()
	SwAtlas.lod_for(vp_b).apply()
	var cam_a = CAM.new()
	vp_a.add_child(cam_a)
	await wait_frames(2)
	# A 屏缩到最远档：只动 A 的上下文的材质
	cam_a.set_view(Vector2.ZERO, Vector2(0.02, 0.02), SwDefine.VIEW_LOD2_LEVEL)
	var la = SwAtlas.lod_for(vp_a)
	var lb = SwAtlas.lod_for(vp_b)
	assert_eq(la.level, 2, "A 屏应进 LOD2")
	assert_eq(lb.level, 0, "B 屏不该被 A 屏缩放带跑")
	assert_eq(mat_a.get_shader_parameter("srcImg"), SwAtlas.lod_textures[1], "A 材质应换 LOD2")
	assert_eq(mat_b.get_shader_parameter("srcImg"), SwAtlas.current, "B 材质应保持全分辨率")
	assert_eq(float(mat_b.get_shader_parameter("fade_mix")), 0.0, "B 不该混入 A 的淡化")
	# A 屏 2→1 淡化期间 B 完全不受影响
	cam_a.set_view(Vector2.ZERO, Vector2(0.05, 0.05), SwDefine.VIEW_LOD_LEVEL)
	assert_true(la._fade_active, "A 屏 2→1 应淡化")
	assert_false(lb._fade_active, "B 屏不该进入淡化")
	assert_eq(mat_a.get_shader_parameter("srcImg"), SwAtlas.lod_textures[1], "A 淡化停旧档")
	assert_eq(mat_b.get_shader_parameter("srcImg"), SwAtlas.current)
	await wait_frames(30)
	assert_eq(mat_a.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0], "A 落定 LOD1")
	assert_eq(mat_b.get_shader_parameter("srcImg"), SwAtlas.current)
	# B 屏独立缩到最远档：A 停 LOD1 不动
	var cam_b = CAM.new()
	vp_b.add_child(cam_b)
	await wait_frames(2)
	cam_b.set_view(Vector2.ZERO, Vector2(0.02, 0.02), SwDefine.VIEW_LOD2_LEVEL)
	assert_eq(lb.level, 2, "B 屏应进 LOD2")
	assert_eq(la.level, 1, "A 屏应停 LOD1 不被 B 带跑")
	assert_eq(mat_b.get_shader_parameter("srcImg"), SwAtlas.lod_textures[1])
	assert_eq(mat_a.get_shader_parameter("srcImg"), SwAtlas.lod_textures[0])
	la.set_lod(0)
	lb.set_lod(0)
	await wait_frames(2)
