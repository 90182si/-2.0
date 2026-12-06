class_name SWLedColorTexture extends RefCounted

# LED 8 色显示纹理：每台 LED 占一个 texel（RGBA8），shader 按颜色槽 texelFetch 取色。
# 改色 = 写一个 texel（CPU 镜像）+ 帧末一次上传；实例缓冲零写入、区块不重建。
# （旧做法：色值烘进实例 tint，每次变色都要 markColorDirty + 重铺所在区块，
#   288 台 LED 每帧变色就是每帧一次整块重建。）
#
# 布局与信号纹理同构：4096 列网格，行数按槽位翻倍扩容（65536 槽封顶），
# 防 1×65536 长条超 GPU 最大边长；texel_pos(slot) = (slot % COLS, slot / COLS)，
# 公式必须与 shader 内换算逐字一致。
#
# 槽位分配：LED 建筑首次参与渲染时 alloc（从 0 向上）；全量清除/加载时 reset_slots()
# 与 SWSignalTexture.resetFrameSlots 同步调用，slot_gen 自增，组件缓存按 gen 校验失效。
# 颜色单一真源仍是 ACTIONS.LED_COLORS（本类只存颜色，不做索引 -> 颜色映射）。

const COLS: int = 4096
const MAX_SLOTS: int = 65536
const INIT_ROWS: int = 1

static var instance: SWLedColorTexture = null
# 扩容重建纹理后的刷新回调（与 SWStyleTexture/SWSignalTexture 同一份：遍历 MESH_GROUP 重设 uniform）
static var _refresh_cb: Callable = Callable()

var image: Image = null
var texture: ImageTexture = null
var _rows: int = INIT_ROWS
var _next_slot: int = 0
var _dirty: bool = false
# 槽位分配版本：reset 后自增，组件靠它判断缓存槽号是否过期
var slot_gen: int = 0
# 探针：flush 次数 / 写 texel 次数（验收：静止电路 flush 次数为 0）
var dbg_flush_count: int = 0
var dbg_set_count: int = 0


func _init() -> void:
	image = Image.create(COLS, _rows, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.0, 0.0, 0.0, 1.0))
	texture = ImageTexture.create_from_image(image)


# 分配一个颜色槽；耗尽（MAX_SLOTS）返回 -1，调用方退回 tint 烘焙路径
func alloc_slot() -> int:
	if _next_slot >= MAX_SLOTS:
		push_warning("SWLedColorTexture.alloc_slot: 颜色槽耗尽，LED 回退 tint 烘焙")
		return -1
	if _next_slot >= _rows * COLS:
		_grow()
	var s: int = _next_slot
	_next_slot += 1
	return s


# 全量清除/加载时调用（与 SWSignalTexture.resetFrameSlots 同步）：槽整体作废重建。
# 旧组件缓存的槽号靠 slot_gen 失配后重新 alloc。
func reset_slots() -> void:
	_next_slot = 0
	slot_gen += 1
	image.fill(Color(0.0, 0.0, 0.0, 1.0))
	_dirty = true


# 写一个槽的颜色（越界静默忽略：槽耗尽回退路径下组件拿不到槽，绝不越界写）
func set_color(slot: int, c: Color) -> void:
	if slot < 0 or slot >= _next_slot:
		return
	image.set_pixel(slot % COLS, slot / COLS, c)
	_dirty = true
	dbg_set_count += 1


func is_dirty() -> bool:
	return _dirty


# 帧末提交一次上行（没脏零上传）。ImageTexture 只支持整张 update —— 1 行 16KB，
# 颜色每帧都变时也就 16KB/帧，比「每帧重铺实例 + 区块重建」低一个量级。
func flush() -> void:
	if not _dirty or texture == null:
		return
	texture.update(image)
	_dirty = false
	dbg_flush_count += 1


# 取整张 CPU 镜像（P7 颜色上 GPU 用：交给 C++ 在原图副本上填 texel；
# get_data 返回 COW 快照，不写就不影响本图）
func get_buffer() -> PackedByteArray:
	return image.get_data()


# 整张替换（与 get_buffer 配对）：C++ 已在副本上把所有变色台填好，
# 这里只做一次 set_data + 标脏（帧末 flush 一次上行）。
# 返回 false = 尺寸对不上（扩容代次差一拍），调用方丢这一帧、下帧重建映射。
func apply_buffer(buf: PackedByteArray) -> bool:
	if image == null or buf.size() != COLS * _rows * 4:
		return false
	image.set_data(COLS, _rows, false, Image.FORMAT_RGBA8, buf)
	_dirty = true
	return true


# 取一个槽当前颜色（测试/探针用；渲染走 shader 采样）
func get_color(slot: int) -> Color:
	if slot < 0 or slot >= _next_slot:
		return Color(0.0, 0.0, 0.0, 1.0)
	return image.get_pixel(slot % COLS, slot / COLS)


# 行数翻倍扩容（封顶 MAX_SLOTS/COLS 行）。重建后必须刷新共享材质 uniform，
# 否则所有已存在的 MultiMesh 材质还指着旧纹理（尺寸变了 texelFetch 会错行）。
func _grow() -> void:
	var rows: int = mini(_rows * 2, MAX_SLOTS / COLS)
	if rows <= _rows:
		return
	var img2 := Image.create(COLS, rows, false, Image.FORMAT_RGBA8)
	img2.fill(Color(0.0, 0.0, 0.0, 1.0))
	img2.blit_rect(image, Rect2i(0, 0, COLS, _rows), Vector2i.ZERO)
	image = img2
	_rows = rows
	texture = ImageTexture.create_from_image(image)
	_dirty = false
	if _refresh_cb.is_valid():
		_refresh_cb.call()