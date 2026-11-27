extends SceneTree
## 校验重导入后的图集像素：地图深色圆角网格 / 端子白节点+灰 stub / 图标奶油色
func _init() -> void:
	var tex: Texture2D = load("res://atlas/图集4.png")
	var img: Image = tex.get_image()
	prints("map_tile_center", img.get_pixel(16, 16))   # 期望 ≈ (0.10,0.11,0.16)
	prints("map_gap", img.get_pixel(0, 0))            # 期望 ≈ (0.05,0.06,0.11)
	prints("wire_node_center", img.get_pixel(448, 320))  # 期望 ≈ 白 (0.97+)
	prints("wire_stub", img.get_pixel(447, 260))      # 期望 ≈ 0.60 灰
	prints("iconA_node", img.get_pixel(64, 320))      # 期望 ≈ (0.90,0.87,0.80)
	prints("iconB_node", img.get_pixel(576, 320))     # 期望 ≈ (0.80,0.85,0.86)
	var lod: Texture2D = load("res://atlas/图集4LOD1.png")
	prints("lod1_node", lod.get_image().get_pixel(224, 160))
	var lod2: Texture2D = load("res://atlas/图集8LOD2.png")
	prints("lod2_node", lod2.get_image().get_pixel(224, 160))
	quit()
