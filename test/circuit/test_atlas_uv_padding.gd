extends GutTest
# 图集采样边距（sw_grid_draw.gdshader 的 atlas_uv）契约：
# 采样必须贴住 rect 边界、不把格子画小，且任何 LOD 档下同一 rect 中央采到的是同一张图里的一样东西。
# 回归背景：旧实现按 0.5*sc 像素往里缩（LOD1 缩 1px、LOD2 缩 2px），缩放跨过 VIEW_LOD_LEVEL(-12)
# 切到 LOD 图集后格子边缘被削一圈，看起来像贴图被裁。这里用 CPU 复刻 shader 公式做对拍。

const ATLAS_FULL := "res://atlas/图集4.png"
const ATLAS_LOD1 := "res://atlas/图集4LOD1.png"
const ATLAS_LOD2 := "res://atlas/图集5LOD2.png"
# 与 shader uniform 默认值一致：图集格子之间的空隙（全分辨率像素）
const GUTTER_PX := 1.0

# 三个档位：(图片路径, sc)
var _levels: Array = [
	[ATLAS_FULL, 1.0],
	[ATLAS_LOD1, 2.0],
	[ATLAS_LOD2, 4.0],
]


func _load(path: String) -> Image:
	var img := Image.load_from_file(ProjectSettings.globalize_path(path))
	assert_not_null(img, "图集读不出来: " + path)
	if img != null:
		img.convert(Image.FORMAT_RGBA8)
	return img


# 逐字复刻 shader 的 atlas_uv：贴边 + 半 texel inset + 夹进本格内部空隙
func _uv_of(img: Image, sc: float, rect: Vector4, u: float, v: float) -> Vector2:
	var beginx: float = rect.x / sc
	var beginy: float = rect.y / sc
	var width: float = rect.z / sc
	var height: float = rect.w / sc
	var tw: float = float(img.get_width())
	var th: float = float(img.get_height())
	var inset: float = 0.5 / maxf(maxf(width, height), 1.0)
	var uu: float = clampf(u, inset, 1.0 - inset)
	var vv: float = clampf(v, inset, 1.0 - inset)
	var ox: float = lerpf(beginx, beginx + width, uu) / tw
	var oy: float = lerpf(beginy, beginy + height, vv) / th
	var gutter: float = maxf(minf(GUTTER_PX, minf(width, height) * 0.4), 0.0) / sc
	var lox: float = (beginx + gutter) / tw
	var hix: float = (beginx + width - gutter) / tw
	var loy: float = (beginy + gutter) / th
	var hiy: float = (beginy + height - gutter) / th
	return Vector2(clampf(ox, lox, hix), clampf(oy, loy, hiy))


func _sample(img: Image, sc: float, rect: Vector4, u: float, v: float) -> Color:
	var uv := _uv_of(img, sc, rect, u, v)
	var px: int = clampi(int(floor(uv.x * img.get_width())), 0, img.get_width() - 1)
	var py: int = clampi(int(floor(uv.y * img.get_height())), 0, img.get_height() - 1)
	return img.get_pixel(px, py)


func _diff(a: Color, b: Color) -> float:
	return absf(a.r - b.r) + absf(a.g - b.g) + absf(a.b - b.b) + absf(a.a - b.a)


# 同一 rect 在三个档位下，正中与内圈（5%/95%）必须采到同色：LOD 图集是等比缩图，
# 只要采样框一致，这些点就一一对应。旧实现 LOD2 缩 2px 会在这些点上跑偏。
func test_center_samples_match_across_lod_levels() -> void:
	var rect := Vector4(768, 256, 128, 128)
	var base := _sample(_load(ATLAS_FULL), 1.0, rect, 0.5, 0.5)
	for lv in _levels:
		var img := _load(lv[0])
		var sc: float = lv[1]
		for u in [0.5, 0.2, 0.8]:
			for v in [0.5, 0.2, 0.8]:
				var c := _sample(img, sc, rect, u, v)
				assert_almost_eq(_diff(c, base), 0.0, 0.06,
					"sc=%.0f 在 uv(%.1f,%.1f) 采到的颜色与全分辨率差太多：%s vs %s" % [
						sc, u, v, c.to_html(false), base.to_html(false)])


# 采样不能把格子画小：uv=0 与 uv=1 的采样点必须仍落在 rect 内部（旧实现直接跑到 rect 外一格）
func test_edge_uv_stays_inside_rect() -> void:
	for lv in _levels:
		var img := _load(lv[0])
		var sc: float = lv[1]
		var rect := Vector4(768, 256, 128, 128)
		for u in [0.0, 1.0]:
			var uv := _uv_of(img, sc, rect, u, 0.5)
			var px: float = uv.x * img.get_width()
			var lo: float = rect.x / sc
			var hi: float = (rect.x + rect.z) / sc
			assert_true(px >= lo and px <= hi,
				"sc=%.0f uv=%.0f 采样点 %.1f 跑到 rect[%.1f,%.1f] 外面（格子被画小了）" % [sc, u, px, lo, hi])


# 顶点 uv 落在 rect 边缘时采样点仍在本格内（配合设备像素吸附，格子边界不会被裁掉）
# 注：图集里紧邻的格子内容贴得很近（有些格四周只有 0~1px 空隙），所以贴边采样取到的是
# 本格自己的边缘像素；这里只断言「没越界到隔壁格」，不断言贴边等于中心色。
func test_edge_uv_stays_inside_own_tile() -> void:
	var img := _load(ATLAS_FULL)
	var rect := Vector4(768, 128, 128, 128)
	for u in [0.0, 1.0]:
		for v in [0.0, 1.0]:
			var uv := _uv_of(img, 1.0, rect, u, v)
			var px: float = uv.x * img.get_width()
			var py: float = uv.y * img.get_height()
			assert_true(px >= rect.x and px <= rect.x + rect.z and py >= rect.y and py <= rect.y + rect.w,
				"uv(%.0f,%.0f) 采样点 (%.1f,%.1f) 跑到本格 rect 外面" % [u, v, px, py])