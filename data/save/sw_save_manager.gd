class_name SWSaveManager extends RefCounted

const SAVE_VERSION: int = 1
const SAVE_DIR_NAME: String = "saves"
#同名电路文件（由 SWCircuitManager 导出）的扩展名
const CIRCUIT_EXT: String = ".swcir"
const THUMBNAIL_SIZE: Vector2i = Vector2i(1920, 1080)

# 存档根目录。默认 user://saves；单元测试用环境变量 DSH_TEST_SAVE_DIR 指到项目内
# 的沙箱目录（res://test/data/saves_sandbox/），这样测试不会读写玩家的真实存档。
# 运行时开销：只在首次读一次环境变量（static var 缓存）。
static var _save_dir_cache: String = ""

static func _get_save_dir() -> String:
	if _save_dir_cache.is_empty():
		var override := OS.get_environment("DSH_TEST_SAVE_DIR")
		_save_dir_cache = override if not override.is_empty() else "user://saves"
	return _save_dir_cache

static func _ensure_dir() -> void:
	if not DirAccess.dir_exists_absolute(_get_save_dir()):
		DirAccess.make_dir_recursive_absolute(_get_save_dir())

static func _save_file_path(name: String) -> String:
	return _get_save_dir() + "/" + name + ".json"

static func _thumb_file_path(name: String) -> String:
	return _get_save_dir() + "/" + name + ".png"

static func save_exists(name: String) -> bool:
	return FileAccess.file_exists(_save_file_path(name))

static func list_saves() -> Array[String]:
	_ensure_dir()
	var dir_path: String = _get_save_dir()
	print("[SWSaveManager] list_saves 目录: ", dir_path)
	var dir: DirAccess = DirAccess.open(dir_path)
	var names: Array[String] = []
	if dir == null:
		push_error("[SWSaveManager] 无法打开存档目录: " + dir_path)
		return names
	var err = dir.list_dir_begin()
	if err != OK:
		push_error("[SWSaveManager] list_dir_begin 失败: " + str(err))
		dir.list_dir_end()
		return names
	var file_name: String = dir.get_next()
	while file_name != "":
		print("[SWSaveManager] 发现文件: ", file_name)
		if file_name.ends_with(".json"):
			var dot_pos: int = file_name.rfind(".json")
			var save_name: String = file_name.substr(0, dot_pos)
			names.append(save_name)
		file_name = dir.get_next()
	dir.list_dir_end()
	names.sort()
	print("[SWSaveManager] 找到 ", names.size(), " 个存档: ", str(names))
	return names

static func delete_save(name: String) -> bool:
	var dir: DirAccess = DirAccess.open(_get_save_dir())
	if dir == null:
		push_error("[SWSaveManager] 无法打开存档目录进行删除")
		return false
	var save_file: String = name + ".json"
	var thumb_file: String = name + ".png"
	var ok1: bool = dir.remove(save_file)
	var ok2: bool = dir.remove(thumb_file)
	#同名 .swcir 一起删：否则机器人面板里会留下已经没有存档的电路
	if FileAccess.file_exists(_get_save_dir() + "/" + name + CIRCUIT_EXT):
		dir.remove(name + CIRCUIT_EXT)
	return ok1 == true and ok2 == true

# 存档里的信号电平。GPU LED resolve 下灯泡的 signal_state 不再每拍更新（亮灭由信号纹理算，
# CPU 不遍历灯泡），所以灯泡改为从输入 net 的当前电平现场推导，避免存进旧值。
static func _save_signal_state(build: SWBuildItemDefine) -> int:
	if build is SWBuildLed:
		return (build as SWBuildLed).currentSignal()
	return build.signal_state

static func save_builds(name: String, builds: Array, viewport: Viewport, karnaugh_map_data: Dictionary = {}) -> bool:
	_ensure_dir()
	var save_path: String = _save_file_path(name)
	print("[SWSaveManager] 保存路径: ", save_path)
	print("[SWSaveManager] 建筑物数量: ", builds.size())
	var data: Dictionary = {}
	data["version"] = SAVE_VERSION
	data["save_name"] = name
	data["timestamp"] = Time.get_unix_time_from_system()
	var builds_arr: Array = []
	for build:SWBuildItemDefine in builds:
		if not build:
			continue
		var b: Dictionary = {}
		b["id"] = build.id
		b["pos"] = {"x": build.buildAxisPos.x, "y": build.buildAxisPos.y}
		b["def"] = build.buildDefine.buildName if build.buildDefine else ""
		b["rot"] = build.rotation
		b["comp_type"] = build.buildDefine.circuit_component_type
		b["circuit_on"] = build.circuit_on
		b["signal_state"] = _save_signal_state(build)
		#元件内部状态（开关按下/时钟电平/寄存器锁存），加载时用于还原
		b["state"] = build.save_state()
		b["tunnel_pair_id"] = build.pairId if build is SWBuildWireTunnel else -1
		b["in_loop"] = build.in_loop
		builds_arr.append(b)
	data["builds"] = builds_arr
	#记录视口信息（缩放与偏移），供加载时恢复相机视野
	var camera: Camera2D = viewport.get_camera_2d() if viewport != null else null
	if camera != null:
		var vp_data: Dictionary = {
			"zoom_x": camera.zoom.x,
			"zoom_y": camera.zoom.y,
			"pos_x": camera.global_position.x,
			"pos_y": camera.global_position.y,
		}
		var swCam := camera as SWCamera2D
		if swCam != null:
			vp_data["view_scale_level"] = swCam.view_scale_level
		data["viewport"] = vp_data
	if not karnaugh_map_data.is_empty():
		data["karnaugh_map"] = karnaugh_map_data
	var json_str: String = JSON.stringify(data, "\t")
	print("[SWSaveManager] JSON 长度: ", json_str.length())
	var file = FileAccess.open(save_path, FileAccess.WRITE)
	if file == null:
		push_error("无法写入存档文件: " + name + " 路径: " + save_path + " 错误: " + str(FileAccess.get_open_error()))
		return false
	file.store_string(json_str)
	file.close()
	print("[SWSaveManager] 文件写入完成, 验证存在: ", FileAccess.file_exists(save_path))
	_capture_thumbnail(name, viewport)
	return true

static func load_builds(name: String) -> Dictionary:
	var file = FileAccess.open(_save_file_path(name), FileAccess.READ)
	if file == null:
		return {}
	var json_str: String = file.get_as_text()
	file.close()
	var json = JSON.new()
	var err = json.parse(json_str)
	if err != OK:
		push_error("存档 JSON 解析失败: " + name)
		return {}
	var data = json.data
	if not data is Dictionary:
		return {}
	var version: int = data.get("version", 0)
	if version != SAVE_VERSION:
		push_error("存档版本不兼容: v%d (当前v%d)".format([version, SAVE_VERSION]))
		return {}
	return data

#从存档数据恢复相机视口（缩放与偏移）；旧存档无 viewport 字段则保持不变
static func apply_viewport(camera: SWCamera2D, data: Dictionary) -> void:
	if camera == null:
		return
	var vp_data: Dictionary = data.get("viewport", {})
	if vp_data.is_empty():
		return
	# 统一走 set_view：相机内部有连续逻辑位置，直接改 zoom/position 会让它脱节
	camera.set_view(
		Vector2(vp_data.get("pos_x", 0.0), vp_data.get("pos_y", 0.0)),
		Vector2(vp_data.get("zoom_x", 1.0), vp_data.get("zoom_y", 1.0)),
		int(vp_data.get("view_scale_level", 0)))

static func get_thumbnail_texture(name: String) -> Texture2D:
	var path: String = _thumb_file_path(name)
	if not FileAccess.file_exists(path):
		return null
	var tex: ImageTexture = ImageTexture.create_from_image(Image.load_from_file(path))
	return tex

static func _capture_thumbnail(name: String, viewport: Viewport) -> void:
	if viewport == null:
		return
	var img = viewport.get_texture().get_image()
	if img == null:
		return
	var tex_img: Image = img.duplicate()
	tex_img.resize(THUMBNAIL_SIZE.x, THUMBNAIL_SIZE.y, Image.INTERPOLATE_BILINEAR)
	var file = FileAccess.open(_thumb_file_path(name), FileAccess.WRITE)
	if file == null:
		return
	var png_buf: PackedByteArray = tex_img.save_png_to_buffer()
	if png_buf:
		file.store_buffer(png_buf)
	file.close()
