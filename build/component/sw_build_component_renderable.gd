class_name SWBuildComponentRenderable extends SWBuildComponent
	
var buildRef:SWBuildItemDefine = null
var buildHasBase:bool = false
var buildHasAtlas:bool = false
var buildAtlasRotable:bool = true
var drawRect:Rect2

# ========== 渲染部件缓存（平行 PackedArray，替代 Dictionary 数组） ==========
# 原 Dictionary 数组每部件容器开销 ~500 bytes（9 个 string key + 哈希表），
# 16万建筑 × 4 部件 ≈ 350MB 纯容器。改成平行 PackedArray 后每部件仅 ~28 bytes 数据。
# 布局：_partRect[i*4+0..3] = (x,y,w,h)；_partOff[i*2+0..1] = (ox,oy)；
#       _partRot[i] = 0-3；_partLoopTint[i] = 0/1；_partNet[i] = SWNet 引用或 null。
# （原先还有一份 _partPinDir：只写不读，已删除——17 万建筑 × 一个空的 PackedInt32Array
#   光分配头就是十几 MB）
var _partRect: PackedFloat32Array = PackedFloat32Array()
var _partOff: PackedInt32Array = PackedInt32Array()
var _partRot: PackedInt32Array = PackedInt32Array()
var _partLoopTint: PackedByteArray = PackedByteArray()
var _partNet: Array = []
var _geomDirty: bool = true

# ========== 实例数据块缓存 ==========
# 每个部件的 16 个 float 已按 MultiMesh buffer 布局烘培好（含世界坐标、tint、style/net/palette 索引），
# 区块绘制时对整个建筑只需 append_array 一次（一次 C++ memcpy）。
# 上万建筑时这是主要开销：逐实例逐字段的脚本赋值会放大成数百万次数组写入。
# [0]=x.x [1]=y.x [2]=0 [3]=x位移 [4]=x.y [5]=y.y [6]=0 [7]=y位移
# [8..11]=tint（白/选中底色/环路警示；信号色由 shader 从纹理绝对驱动，不再乘进这里）
# [12..15]=[style_id, net_id, palette_id, flags]（图集 rect 改存 styleTex 索引，运行时信号翻转零写入）
const INSTANCE_STRIDE: int = 16

# ========== 缩远简化（LOD）缓存 ==========
# _instanceBlockLod：简化档的实例块（只含主体部件，1 个实例）
# _blockLodValid   ：当前简化档缓存对应的 lod 档位（-1 = 无效，需重烘）
var _instanceBlockLod: PackedFloat32Array = PackedFloat32Array()
var _blockLodValid: int = -1
var _instanceBlock: PackedFloat32Array = PackedFloat32Array()
var _geomValid: bool = false
# 烘培时的输入参数，任一变化都需要重新烘培
var _blockBaseX: float = 0.0
var _blockBaseY: float = 0.0
var _blockGridX: float = 0.0
var _blockGridY: float = 0.0
# 环路状态也参与烘培（loop 警示部件的 net_id 要置 -1 不采样信号），变化需重烘培
var _lastBakeInLoop: bool = false

var _colorDirty: bool = true
var _lastMaskColor: Color = Color(-1.0, -1.0, -1.0, -1.0)  # 哨兵：首帧必刷
var _lastInLoop: bool = false

# 图集帧切换（开关/灯/寄存器等换贴图）：纹理化后帧切换 shader 化——
# 帧对 (off,on) 惰性登记进 styleTex，帧选择电平写入信号纹理「帧槽」，
# 实例缓冲零写入。markAtlasRectDirty 保留为 no-op 兼容旧调用。
var _atlasRectDirty: bool = false
var _atlasPartIndex: int = -1
# 帧状态（LED/寄存器/非门/按钮的亮灭）：信号纹理帧槽索引与当前状态。
# 烘焙时分配帧槽；setFrameState 只写纹理，不再回写实例缓冲。
var _frameSlot: int = -1
var _frameHigh: bool = false

# ========== LED 颜色纹理（8 色显示） ==========
# 色值不再烘进 tint：每台 LED 分配一个颜色槽，shader 从 SWLedColorTexture 采样。
# 实例编码：flags bit1 置位 + palette 位存槽号（LED 主体部件）。
# 槽号与帧槽同模式：懒分配 + slot_gen 版本校验（全量清除/加载后重分配）。
var _led_color_slot: int = -1
var _led_slot_gen: int = -1
# 本次烘焙是否走 LED 颜色纹理：走纹理时 tint 不再乘元件自带色（颜色由 shader 采样）
var _led_tex_active: bool = false

func _is_frame_build() -> bool:
	return buildRef != null and (buildRef is SWBuildLed or buildRef is SWBuildRegister1Bit \
			or buildRef is SWBuildNot or buildRef is SWBuildButton)

# ========== 自采样槽（接口元件：主体自己点亮自己） ==========
# 外部输入/输出接口的主体没有 net 可采样（输出口是纯读取点，输入口的 net 只挂在端子上），
# 玩家在电路场景里看不出「这个口现在是不是 1」。这里给主体挂一个**虚拟电平槽**当 net 用：
# shader 走非帧分支采样调色板给主体上色（高=亮绿、低=暗绿），实例缓冲零写入。
# 虚拟槽借帧槽空间分配（从 MAX_NETS-1 向下，与 netId 从 0 向上天然隔离），
# 所以它同时能被 set_level 写、被 shader 当 net 采样，而不会撞到真实 net。
# 由建筑在 _sub_init 里置 self_tint = true（默认 false，其余元件行为完全不变）。
var self_tint: bool = false
var _self_tint_net: SWNet = null
# 最近一次收到的电平。槽位是**懒分配**的（要等这个元件第一次烘实例块才拿得到 netId），
# 所以电平必须自己记住：分配槽位时立刻按它补写一次，否则首烘之前写的那次会静默丢掉，
# 之后同值刷新又被「变了才写」挡住 —— 表现就是接口主体颜色一直停在旧电平/上一个元件的残值
var _self_tint_high: bool = false

# 帧状态写入信号纹理帧槽（shader 据此选图集帧 on/off）。烘焙前调用只记录状态，
# 首次烘焙分配帧槽后立即补写，防首帧显示旧电平。
#
# 性能（64x 存档读档卡顿治理）：一次求值里同一组件会被反复触达，而 set_level 每次都要
# 走 SWSignalTextureGPU.instance 单例 getter（很贵）。求值期间把写入交给
# SWCircuitControl.submitFrameState 按拍合并，同一帧槽一拍只写一次。
func setFrameState(high: bool) -> void:
	_frameHigh = high
	if _frameSlot < 0:
		return
	var ctrl := _frameOwner()
	if ctrl != null:
		ctrl.submitFrameState(_frameSlot, high)
		return
	var tex := SWSignalTexture.instance
	if tex != null:
		tex.set_level(_frameSlot, high)

# 找到当前求值轮的电路控制（未在求值中则返回 null，调用方直接写纹理）
func _frameOwner() -> SWCircuitControl:
	if buildRef == null:
		return null
	var cir: SWDefine.SWCircuitData = buildRef.circuit
	if cir == null:
		return null
	return _activeOwner

# 当前正在求值的 SWCircuitControl（求值开始时由控制方设置，结束时清空）。
# 用静态变量而非逐建筑回溯 circuit->owner，省掉每组件一次对象跳转。
static var _activeOwner: SWCircuitControl = null

func markRenderPartsDirty() -> void:
	_geomDirty = true
	_geomValid = false

func markColorDirty() -> void:
	_colorDirty = true
	pass

func _is_led_build() -> bool:
	if buildRef == null:
		return false
	if buildRef is SWBuildLed:
		return true
	# 机器人场景的灯珠用 res/led.tres（buildName="LED"）经 SWBuildCreator 兜底成 SWBuildNone：
	# 它不是帧建筑（图集帧恒 off），但 8 色同样交给颜色纹理
	return buildRef.buildDefine != null and buildRef.buildDefine.buildName == "LED"

# 电线A/电线B 自身线别的调色板；-1 = 跟随 net.paletteId（普通元件引脚 / 桥梁 / 隧道）。
# 同一个 net 可以混接 A 和 B（桥梁/隧道把两段不同线别并成一根），net 只能记一个
# wireGroup.wireName，若直接拿 net.paletteId 上色，后加入线组的线别会盖掉整根 net，
# 于是出现“电线A 和 电线B 颜色一样”。线身必须各按自身线别取色。
func _own_wire_palette() -> int:
	if buildRef == null or not (buildRef is SWBuildWire) or buildRef.buildDefine == null:
		return -1
	var wire_name: String = str(buildRef.buildDefine.buildName)
	if wire_name != "电线A" and wire_name != "电线B":
		return -1
	return SWSignalTexture.palette_id_for(wire_name)

# LED 颜色槽（懒分配）。返回 -1 = 非 LED / 渲染单例未建 / 槽耗尽（调用方退回 tint 烘焙）。
# slot_gen 失配说明槽表被全量重置过（清场/读档），旧槽号作废，重新分配。
func getLedColorSlot() -> int:
	if not _is_led_build():
		return -1
	var tex := SWLedColorTexture.instance
	if tex == null:
		return -1
	if _led_color_slot >= 0 and _led_slot_gen == tex.slot_gen:
		return _led_color_slot
	_led_color_slot = tex.alloc_slot()
	_led_slot_gen = tex.slot_gen
	if _led_color_slot >= 0:
		# 新槽先灌当前色：静态 LED 不会再变色，首帧不该黑一下（tint_color 是灭色/上次色）
		tex.set_color(_led_color_slot, buildRef.tint_color)
	return _led_color_slot

# 这台 LED 是否走颜色纹理。预览克隆不进 ByContent 图层（手持层不挂电路、颜色本就不刷），
# 不分配槽，照旧走 tint 白图集，避免每次手持都泄漏一个槽。
func isLedTextureActive() -> bool:
	if not _is_led_build() or buildRef.is_preview:
		return false
	return getLedColorSlot() >= 0

func markAtlasRectDirty() -> void:
	# 图集帧已由 styleTex 索引静态决定：换帧需要改 drawRect 并整块重建（markRenderPartsDirty）。
	# 保留接口兼容旧调用，不再做实例级 rect 回写。
	pass

# 部件数量
func _partCount() -> int:
	return _partRect.size() >> 2

# 兼容旧调用：返回部件数量（外部曾用 getRenderParts().size()）
func getRenderPartCount() -> int:
	_ensureParts()
	return _partCount()

# 确保平行数组已构建（懒触发）
func _ensureParts() -> void:
	if _geomDirty:
		_buildRenderParts()
		_geomDirty = false
		_geomValid = false

# 获取整块实例数据：世界坐标/tint/索引均已烘培，参数未变时零计算直接复用
# applyColor 参数保留兼容旧调用（LOD 冻结改由 shader signalFrozen 处理，不再影响 tint 烘焙）。
#
# lod（缩远简化，见 SWDrawManager.on_view_rect_changed）：
#   0/1 = 满精度，返回全部部件（主体 + 底板 + 端子）
#   2   = 只保留「主体」部件（丢掉底板与端子）
#   3   = 只保留「主体」部件，且跳过纯装饰（信号为空的端子在这里已经没了）
# 缩远时一个建筑格只有几个像素，端子/底板都是亚像素点，丢掉后视觉几乎无损，
# 但实例数能降 2~5 倍 —— 这是「越缩越卡」的主要解法。
# _instanceBlockLod 缓存按 LOD 分档保存，切档时才重烘，同一档内零计算。
func getInstanceBlock(baseX: float, baseY: float, gridX: float, gridY: float,
		maskColor:Color, applyColor:bool = true, lod:int = 0) -> PackedFloat32Array:
	# 手持预览克隆不进 ByContent 图层（它走 ByHold/HoldShadow 的 writeInstances 直写），
	# 直接短路，跳过 _instanceBlock 烘焙与颜色重算，省掉每克隆 300+ bytes 的 PackedFloat32Array
	if buildRef != null and buildRef.is_preview:
		return PackedFloat32Array()
	if not _geomValid or _geomDirty or _blockBaseX != baseX or _blockBaseY != baseY \
			or _blockGridX != gridX or _blockGridY != gridY or buildRef.in_loop != _lastBakeInLoop:
		_bakeGeometry(baseX, baseY, gridX, gridY)
		# 几何重烘后所有 LOD 档缓存都失效
		_blockLodValid = -1
	# tint 只由选中底色与环路警示决定（信号色在 shader 采样），与电平版本/LOD 无关。
	# 必须在取简化档之前染：_bakeSimplified 是从 _instanceBlock 切片的，把它留在 lod 分支之后
	# 就永远不执行 —— 新建筑带着 resize 出来的全 0 tint（alpha=0）上屏，表现为
	# 「缩到 LOD 简化档后复制粘贴的电路完全看不见，放大并重进视野才出来」。
	if _colorDirty or maskColor != _lastMaskColor or buildRef.in_loop != _lastInLoop:
		_applyColors(maskColor)
		_lastMaskColor = maskColor
		_lastInLoop = buildRef.in_loop
		_colorDirty = false
		# 切片里的 tint 跟着过期，作废重切
		_blockLodValid = -1
	# 缩远简化档：只烘「主体」部件
	if lod >= LOD_SIMPLIFY_LEVEL:
		# 先染 tint 再切片：_bakeSimplified 从 _instanceBlock 拷 16 个 float，其中 8..11 是 tint。
		# 染色段原本排在下面这个 return 之后，所以新建筑第一次就以简化档取块时拿到的是
		# resize 出来的全 0 tint（alpha=0），上屏后完全透明 —— 这就是「缩到 LOD 简化档后
		# 复制粘贴的电路永远不显示，放大并重进视野才出来」的根因。
		if _colorDirty or maskColor != _lastMaskColor or buildRef.in_loop != _lastInLoop:
			_applyColors(maskColor)
			_lastMaskColor = maskColor
			_lastInLoop = buildRef.in_loop
			_colorDirty = false
			_blockLodValid = -1
		if _blockLodValid != lod:
			_bakeSimplified(lod)
			_blockLodValid = lod
		return _instanceBlockLod
	return _instanceBlock

# 缩远简化档阈值：>= 该值只画主体部件
const LOD_SIMPLIFY_LEVEL: int = 2

# 简化档烘焙：只取「主体」那一件（atlas 部件），没有主体时退回第一件。
# 复用已烘好的 _instanceBlock，按 INSTANCE_STRIDE 切片拷贝，避免重算世界坐标。
func _bakeSimplified(_lod: int) -> void:
	var count: int = _partCount()
	var keep: int = _atlasPartIndex
	if keep < 0 or keep >= count:
		keep = count - 1
	if keep < 0:
		_instanceBlockLod = PackedFloat32Array()
		return
	var start: int = keep * INSTANCE_STRIDE
	if _instanceBlock.size() < start + INSTANCE_STRIDE:
		_instanceBlockLod = PackedFloat32Array()
		return
	_instanceBlockLod = _instanceBlock.slice(start, start + INSTANCE_STRIDE)

# 端子/底座/主体的 tint：maskColor（白/选中）乘环路警示色；信号色由 shader 从调色板纹理绝对驱动，
# 这里不再乘任何绝对色（否则与 signalTex 双重乘法，历史 bug）。
func _applyColors(maskColor: Color) -> void:
	var inLoop: bool = buildRef.in_loop
	var loopColor: Color = SWCommon.GetLoopColor() if inLoop else Color()
	# 元件自带的颜色（LED 的 8 色走这里）。默认白 = 不影响任何现有元件。
	# LED 走颜色纹理时归白：颜色由 shader 从 SWLedColorTexture 采样，tint 只留选中/环路底色。
	var own: Color = buildRef.tint_color
	if _led_tex_active:
		own = Color(1.0, 1.0, 1.0, 1.0)
	var hasOwn: bool = own != Color(1.0, 1.0, 1.0, 1.0)
	var i: int = 8
	var n: int = _partCount()
	for j in n:
		var c: Color = maskColor
		if inLoop and _partLoopTint[j] != 0:
			c = maskColor * loopColor
		if hasOwn:
			c = Color(c.r * own.r, c.g * own.g, c.b * own.b, c.a * own.a)
		_instanceBlock[i + 0] = c.r
		_instanceBlock[i + 1] = c.g
		_instanceBlock[i + 2] = c.b
		_instanceBlock[i + 3] = c.a
		i += INSTANCE_STRIDE

# 将部件列表烘培成可被 MultiMesh buffer 直接追加的扁平数组
func _bakeGeometry(baseX: float, baseY: float, gridX: float, gridY: float) -> void:
	_ensureParts()
	_led_tex_active = isLedTextureActive()
	var count: int = _partCount()
	if _instanceBlock.size() != count * INSTANCE_STRIDE:
		_instanceBlock.resize(count * INSTANCE_STRIDE)
	var halfX: float = gridX * 0.5
	var halfY: float = gridY * 0.5
	var inLoopNow: bool = buildRef.in_loop
	var styleTex: SWStyleTexture = SWStyleTexture.instance
	# 电线A/电线B 的线身按自身线别上色：同一 net 可能混接 A/B（桥梁/隧道把两段
	# 不同线别并成一根），net 的 paletteId 只能记录其中一个，不能拿它盖掉每段线的本色
	var own_pal: int = _own_wire_palette()
	var i: int = 0
	for partIdx in count:
		var angle: float = deg_to_rad(float(_partRot[partIdx] * 90))
		var c: float = cos(angle)
		var s: float = sin(angle)
		# Transform2D(angle, origin) 的 x=(cos,sin)、y=(-sin,cos)
		_instanceBlock[i + 0] = c
		_instanceBlock[i + 1] = -s
		_instanceBlock[i + 2] = 0.0
		var ox: int = _partOff[partIdx * 2]
		var oy: int = _partOff[partIdx * 2 + 1]
		_instanceBlock[i + 3] = baseX + float(ox) * gridX + halfX
		_instanceBlock[i + 4] = s
		_instanceBlock[i + 5] = c
		_instanceBlock[i + 6] = 0.0
		_instanceBlock[i + 7] = baseY + float(oy) * gridY + halfY
		var styleId: int = -1
		var netId: float = -1.0
		var palId: float = 0.0
		var flags: float = 0.0
		if partIdx == _atlasPartIndex and _is_frame_build():
			# 帧建筑（LED/寄存器/非门/按钮）：帧切换 shader 化。
			# styleTex 登记 (off, on) 帧对；帧选择电平写入信号纹理帧槽，实例缓冲零写入。
			var frameOff: Rect2 = buildRef.buildDefine.atlasTextureOff.region
			var frameOn: Rect2 = frameOff
			if buildRef.buildDefine.atlasTextureOn != null:
				frameOn = buildRef.buildDefine.atlasTextureOn.region
			styleId = styleTex.register_frame(frameOff, frameOn)
			var tex := SWSignalTexture.instance
			if _frameSlot < 0 and tex != null:
				_frameSlot = tex.alloc_frame_slot()
				# 求值可能先于首烘：烘焙时立即把已定状态写入帧槽
				tex.set_level(_frameSlot, _frameHigh)
			if _frameSlot >= 0:
				netId = float(_frameSlot)
			flags = 1.0
			# LED：8 色不走 tint，改走颜色纹理（flags bit1 + palette 位存槽号），
			# 由 shader 帧分支 texelFetch 采样；选中/环路底色仍由实例 tint 乘上去。
			if _led_tex_active:
				palId = float(_led_color_slot)
				flags = 3.0
		else:
			var rect: Rect2
			if partIdx == _atlasPartIndex:
				rect = drawRect
			else:
				rect = Rect2(_partRect[partIdx*4], _partRect[partIdx*4+1],
						_partRect[partIdx*4+2], _partRect[partIdx*4+3])
			# style_id 惰性登记（未登记 rect 自动扩容纹理，绝不出品红哨兵）
			styleId = styleTex.register_rect(rect)
			if partIdx == _atlasPartIndex and _led_tex_active:
				# 非帧 LED（机器人场景灯珠）：8 色只走颜色纹理（flags bit1），palette 位存颜色槽号。
				# 图集帧恒 off，没有帧槽可写。
				palId = float(_led_color_slot)
				flags = 2.0
			else:
				var net: SWNet = _partNet[partIdx]
				if net != null:
					# 环路警示部件不采样信号：net_id=-1 使 shader 跳过调色板，纯 tint 显示
					if not (inLoopNow and _partLoopTint[partIdx] != 0):
						netId = float(net.netId)
						palId = float(own_pal if own_pal >= 0 else net.paletteId)
		_instanceBlock[i + 12] = float(styleId)
		_instanceBlock[i + 13] = netId
		_instanceBlock[i + 14] = palId
		_instanceBlock[i + 15] = flags
		i += INSTANCE_STRIDE
	_blockBaseX = baseX
	_blockBaseY = baseY
	_blockGridX = gridX
	_blockGridY = gridY
	_lastBakeInLoop = inLoopNow
	_geomValid = true
	_colorDirty = true

# 将本建筑的部件直接写入目标缓冲区（不做跨帧缓存，供手持/阴影等图层使用，避免多线程争用烘培缓存）
# 返回实际写入的实例数量
func writeInstances(target: PackedFloat32Array, startInstance: int, baseX: float, baseY: float, gridX: float, gridY: float, color: Color, maxInstances: int) -> int:
	_ensureParts()
	var halfX: float = gridX * 0.5
	var halfY: float = gridY * 0.5
	var inLoop: bool = buildRef.in_loop
	var loopColor: Color = SWCommon.GetLoopColor() if inLoop else Color()
	var styleTex: SWStyleTexture = SWStyleTexture.instance
	var written: int = 0
	var n: int = _partCount()
	# 与 _bakeGeometry 同口径：电线A/B 按自身线别取色
	var own_pal: int = _own_wire_palette()
	for j in n:
		if startInstance + written >= maxInstances:
			break
		var idx: int = (startInstance + written) * INSTANCE_STRIDE
		var angle: float = deg_to_rad(float(_partRot[j] * 90))
		var c: float = cos(angle)
		var s: float = sin(angle)
		target[idx + 0] = c
		target[idx + 1] = -s
		target[idx + 2] = 0.0
		var ox: int = _partOff[j * 2]
		var oy: int = _partOff[j * 2 + 1]
		target[idx + 3] = baseX + float(ox) * gridX + halfX
		target[idx + 4] = s
		target[idx + 5] = c
		target[idx + 6] = 0.0
		target[idx + 7] = baseY + float(oy) * gridY + halfY
		var col: Color = color
		if inLoop and _partLoopTint[j] != 0:
			col = color * loopColor
		#手持电线预览不挂电路、没有 net 可采样，palette 分支用不上：
		#直接把线别低电平色乘进 tint，否则电线A/B 预览都是图集白，分不清手里拿的是哪种
		if own_pal >= 0:
			col *= SWCommon.GetWireColor(str(buildRef.buildDefine.buildName))[0]
		target[idx + 8] = col.r
		target[idx + 9] = col.g
		target[idx + 10] = col.b
		target[idx + 11] = col.a
		var styleId: int = -1
		var netId: float = -1.0
		var palId: float = 0.0
		var flags: float = 0.0
		if j == _atlasPartIndex and _is_frame_build():
			# 帧建筑：帧对 + 帧槽（与 _bakeGeometry 一致）
			var frameOff: Rect2 = buildRef.buildDefine.atlasTextureOff.region
			var frameOn: Rect2 = frameOff
			if buildRef.buildDefine.atlasTextureOn != null:
				frameOn = buildRef.buildDefine.atlasTextureOn.region
			styleId = styleTex.register_frame(frameOff, frameOn)
			var tex := SWSignalTexture.instance
			if _frameSlot < 0 and tex != null:
				_frameSlot = tex.alloc_frame_slot()
				tex.set_level(_frameSlot, _frameHigh)
			if _frameSlot >= 0:
				netId = float(_frameSlot)
			flags = 1.0
			# LED 颜色纹理（与 _bakeGeometry 一致；预览不分配槽，走 tint）
			if isLedTextureActive():
				palId = float(_led_color_slot)
				flags = 3.0
		else:
			var rect: Rect2
			if j == _atlasPartIndex:
				rect = drawRect
			else:
				rect = Rect2(_partRect[j*4], _partRect[j*4+1],
						_partRect[j*4+2], _partRect[j*4+3])
			styleId = styleTex.register_rect(rect)
			if j == _atlasPartIndex and isLedTextureActive():
				# 非帧 LED（机器人场景灯珠）：与 _bakeGeometry 一致
				palId = float(_led_color_slot)
				flags = 2.0
			else:
				var net: SWNet = _partNet[j]
				if net != null:
					if not (inLoop and _partLoopTint[j] != 0):
						netId = float(net.netId)
						palId = float(own_pal if own_pal >= 0 else net.paletteId)
		target[idx + 12] = float(styleId)
		target[idx + 13] = netId
		target[idx + 14] = palId
		target[idx + 15] = flags
		written += 1
	return written

func setBuildRef(build:SWBuildItemDefine) -> void:
	buildRef = build

# 主体要采样的 net：自采样元件返回虚拟电平槽，其余（含手持预览克隆）返回 null 走纯 tint
func _atlas_sample_net() -> SWNet:
	if not self_tint or buildRef == null or buildRef.is_preview:
		return null
	if _self_tint_net != null:
		return _self_tint_net
	var tex: SWSignalTexture = SWSignalTexture.instance
	if tex == null:
		# 纯逻辑用例里没有渲染单例：按普通元件画，别炸
		return null
	_self_tint_net = SWNet.new()
	_self_tint_net.netId = tex.alloc_frame_slot()
	# 颜色口径与默认线别一致：低=暗绿、高=亮绿（SWCommon.GetWireColor）
	_self_tint_net.paletteId = SWSignalTexture.palette_id_for("")
	# 槽位是刚分配的：槽里现在还是 0（或回收前的残值），把已知电平立刻补写进去，
	# 别等下一次「电平变了」—— 静态为 1 的口永远不会再有下一次（见 _self_tint_high 注释）
	if _self_tint_net.netId >= 0:
		tex.set_level(_self_tint_net.netId, _self_tint_high)
	return _self_tint_net

# 把当前电平写进自采样槽。调用方（build 层每拍）已经做过「变了才写」的比对：
# set_level 会整张信号纹理标脏，没必要重复写同一个值。
# 槽位还没分配（元件还没烘过实例块）时先记在 _self_tint_high，等 _atlas_sample_net 分配时补写
func setSelfTintLevel(high: bool) -> void:
	_self_tint_high = high
	if _self_tint_net == null or _self_tint_net.netId < 0:
		return
	var tex: SWSignalTexture = SWSignalTexture.instance
	if tex != null:
		tex.set_level(_self_tint_net.netId, high)

# 自采样槽的纹理下标（-1 = 还没分配/本元件不需要）；测试与排障用
func getSelfTintSlot() -> int:
	return _self_tint_net.netId if _self_tint_net != null else -1

# 追加一个部件到平行数组
func _appendPart(rect: Rect2, offset: Vector2i, rotation: int, loopTint: bool, net: SWNet) -> void:
	_partRect.append(rect.position.x)
	_partRect.append(rect.position.y)
	_partRect.append(rect.size.x)
	_partRect.append(rect.size.y)
	_partOff.append(offset.x)
	_partOff.append(offset.y)
	_partRot.append(rotation)
	_partLoopTint.append(1 if loopTint else 0)
	_partNet.append(net)

func _buildRenderParts() -> void:
	# 清空旧平行数组
	_partRect.resize(0)
	_partOff.resize(0)
	_partRot.resize(0)
	_partLoopTint.resize(0)
	_partNet.resize(0)

	if buildHasBase:
		#非门等符号在图集中为黑色像素，乘法混色无法变红；改染可着色的灰色底板
		_appendPart(buildRef.buildDefine.atlasBuildBase.region, Vector2i.ZERO, 0, true, null)
	if buildRef.buildDefine and buildRef.buildDefine.build_pin.size() > 0:
		#预览建筑不挂电路：所有端口都按无 net 处理，也不去取电路组件
		var cir: SWBuildComponentCircuit = null
		if not buildRef.is_preview:
			cir = buildRef.getCircuitCompoent()
		var wire:bool = false
		if buildRef.buildDefine.circuit_component_type == SWDefine.CircuitComponentType.WIRE:
			var pinShowCount = 4
			for pinDir in 4:
				var net0:SWNet = cir.pinNetMap.get(pinDir,null) if cir != null else null
				if not net0:
					pinShowCount -= 1
			if buildRef.buildState.state != SWDefine.BuildState.HOLDING and pinShowCount!=0:
				wire = true
		for p:SWBuildPinDefine in buildRef.buildDefine.build_pin:
			var net:SWNet = cir.pinNetMap.get(posmod(p.pin_dir+buildRef.rotation,4),null) if cir != null else null
			if net == null and wire:
				continue
			# 世界方向已烘进 rotation，烘焙时现取 net
			_appendPart(p.wire_pin.region, p.cell_offset,
					posmod(p.pin_dir+buildRef.rotation,4), true, net)
	if buildHasAtlas:
		var rot: int = buildRef.rotation if buildAtlasRotable else 0
		_appendPart(drawRect, Vector2i.ZERO, rot, false, _atlas_sample_net())
		_atlasPartIndex = _partCount() - 1
	else:
		_atlasPartIndex = -1
